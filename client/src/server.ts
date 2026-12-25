import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { timingSafeEqual } from "node:crypto";
import type { Address, Hex } from "viem";
import type { RelayRequest, RelayerConfig } from "./relayer.js";
import { matchRoute } from "./route.js";
import { BadRequest, parseRelayRequest } from "./schema.js";
import { Telemetry, type Outcome } from "./telemetry.js";
import { Mode, NO_SPONSOR, type Receipt } from "./types.js";
import { StatusLine, type RecoveryProbe } from "./statusLine.js";

/** The slice of Relayer the server uses (the real Relayer satisfies it; tests pass a stub). */
export interface RelayerLike {
  readonly address: Address;
  readonly cfg: RelayerConfig;
  readonly chainId: number;
  validate(req: RelayRequest, nowSec: bigint): Promise<{ fee: bigint; gas: bigint }>;
  simulate(req: RelayRequest, fee: bigint): Promise<void>;
  submit(req: RelayRequest, fee: bigint): Promise<Hex>;
  receipt(w: RelayRequest["withdrawal"], nowSec: bigint): Promise<{ receipt: Receipt; signature: Hex }>;
  digest(w: RelayRequest["withdrawal"]): Hex;
  /** Current fee caps from the node, in wei. */
  maxFeePerGas(): Promise<bigint>;
  balance(): Promise<bigint>;
  /**
   * V1-REL-01 hardening: wait for the mined receipt of a relay tx and report what actually happened on chain.
   * Optional so stubs and old adapters keep working; without it the server cannot tell a revert from a success.
   */
  confirm?(txHash: Hex, req: RelayRequest, timeoutMs: number): Promise<RelayOutcome>;
  /** RELAY-01 rebuttal for a receipted withdrawal that can no longer execute. Throws if it is still executable. */
  proveUnexecutable?(req: RelayRequest): Promise<Hex>;
  /** C-217 recovery read: the forwarder executed this digest (executedAt != 0). Optional, like confirm. */
  executed?(digest: Hex): Promise<boolean>;
  /** C-217 recovery read: what the node knows about a tx hash (`missing`: no receipt and not in the pool). */
  txState?(hash: Hex): Promise<"success" | "reverted" | "pending" | "missing">;
}

/** What the chain says about one relay tx. */
export type RelayOutcome = {
  status: "success" | "reverted";
  /** A Withdrawn event from our forwarder with this withdrawal digest is in the receipt. */
  executed: boolean;
  /** Sum of ERC-20 Transfer logs of withdrawal.token to the relayer in this receipt. */
  feeReceived: bigint;
};

/** Stable error codes, in the style of the 0xbow relayer fixes (privacy-pools-core PR 142). */
export const ERR = {
  REVERTED: "TRANSACTION_REVERTED",
  NOT_EXECUTED: "WITHDRAWAL_NOT_EXECUTED",
  FEE_NOT_RECEIVED: "RELAY_FEE_NOT_RECEIVED",
  IN_FLIGHT: "REQUEST_IN_FLIGHT",
  AMOUNT_LOW: "AMOUNT_LOW",
} as const;

export type ServerConfig = {
  dryRun: boolean;
  /** Reject when the simulated gas is above this. */
  maxGas: bigint;
  /** Reject (503) while the network max fee per gas is above this, wei. */
  maxFeePerGasCap: bigint;
  /** Reject when the relayer fee exceeds this share of the amount, bps (sanity cap on top of the signed maxFee). */
  maxFeeBps: bigint;
  maxBodyBytes: number;
  rateLimit: { max: number; windowMs: number };
  /** If set, POST /relay needs `Authorization: Bearer <key>`. */
  apiKey?: string;
  /** If set, only these tokens are relayed (lowercased addresses). */
  tokenAllowlist?: Set<string>;
  /** Trust X-Forwarded-For (only behind your own reverse proxy / tunnel). */
  trustProxy: boolean;
  corsOrigin?: string;
  /** How long a live relay waits for its mined receipt before answering, ms. Only used when the relayer has confirm(). */
  confirmTimeoutMs: number;
};

export const DEFAULTS: Omit<ServerConfig, "dryRun"> = {
  maxGas: 1_500_000n,
  maxFeePerGasCap: 50_000_000_000n,
  maxFeeBps: 500n,
  maxBodyBytes: 16 * 1024,
  rateLimit: { max: 20, windowMs: 60_000 },
  trustProxy: false,
  confirmTimeoutMs: 90_000,
};

export type Counters = {
  accepted: number; submitted: number; failed: number; rejected: number; rateLimited: number; dryRun: number;
  /** Mined but reverted, or mined without our Withdrawn event. */
  reverted: number;
  /** Mined and executed, but the fee transfer to the relayer was below the quoted fee. */
  feeShort: number;
  /** Sent, but no receipt within confirmTimeoutMs (still pending, outcome unknown). */
  unconfirmed: number;
};

export class RelayServer {
  readonly counters: Counters = { accepted: 0, submitted: 0, failed: 0, rejected: 0, rateLimited: 0, dryRun: 0, reverted: 0, feeShort: 0, unconfirmed: 0 };
  readonly startedAt = Date.now();
  private hits = new Map<string, number[]>();
  private seen = new Map<string, number>(); // withdrawal digest and stealth+nonce key -> unix ms, dedupe
  /**
   * In-flight lock on (chainId, stealth, nonce), taken before the first await. The forwarder accepts each
   * (stealth, nonce) once, so this is our nullifier: two concurrent requests for the same nonce (even with a
   * different fee cap or deadline, so a different digest) can never both reach validate, receipt and submit.
   */
  private inflight = new Set<string>();
  private chain: Promise<any> = Promise.resolve(); // serialises live sends (one nonce at a time)
  private server?: Server;

  constructor(
    readonly relayer: RelayerLike,
    readonly cfg: ServerConfig,
    readonly now: () => number = Date.now,
    /** Latency and outcome telemetry, kept apart. No sink by default; scripts/serve.ts passes stderrSink. */
    readonly telemetry: Telemetry = new Telemetry(),
    /**
     * C-217: one forward-only status line per relay (kind `sweep` for an EIP-7702 delegate pull, `relay` otherwise),
     * keyed by withdrawal digest, clock in unix seconds from `now`. Stuck checks and recovery run only on requests and
     * status reads, never on a timer. Not passed: nothing changes.
     */
    readonly status?: StatusLine,
  ) {}

  /** Nonce key of each tracked digest, so recovery can release the dedupe lock of a dropped relay. */
  private nonceKeys = new Map<string, string>();

  private nowSec(): number {
    return Math.floor(this.now() / 1000);
  }

  /**
   * Event-driven stuck-relay recovery (C-217): runs on POST /relay and GET /status only. Needs the optional
   * executed and txState reads. A dropped or reverted relay whose withdrawal can still execute gets its dedupe
   * lock released, so the client may post the same request again; an executed one is moved to done.
   */
  private async recoverStuck(): Promise<void> {
    const r = this.relayer;
    if (!this.status || !r.executed || !r.txState) return;
    const probe: RecoveryProbe = { executed: (id) => r.executed!(id as Hex), tx: (h) => r.txState!(h as Hex) };
    try {
      for (const x of await this.status.recover(this.nowSec(), probe)) {
        if (x.action !== "retryable" && x.action !== "reverted") continue;
        this.seen.delete(x.id);
        const k = this.nonceKeys.get(x.id);
        if (k) this.seen.delete(k);
      }
    } catch {
      /* RPC down: try again on the next event */
    }
  }

  listen(port: number, host = "127.0.0.1"): Promise<Server> {
    this.server = createServer((req, res) => void this.handle(req, res));
    this.server.requestTimeout = 15_000;
    this.server.headersTimeout = 10_000;
    this.server.keepAliveTimeout = 5_000;
    return new Promise((ok, fail) => {
      this.server!.once("error", fail);
      this.server!.listen(port, host, () => ok(this.server!));
    });
  }

  async close(): Promise<void> {
    await new Promise<void>((r) => (this.server ? this.server.close(() => r()) : r()));
    await this.chain.catch(() => undefined);
  }

  private json(res: ServerResponse, code: number, body: unknown) {
    const s = JSON.stringify(body, (_k, v) => (typeof v === "bigint" ? v.toString() : v));
    res.writeHead(code, {
      "content-type": "application/json",
      "content-length": Buffer.byteLength(s),
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
      ...(this.cfg.corsOrigin ? { "access-control-allow-origin": this.cfg.corsOrigin, vary: "origin" } : {}),
    });
    res.end(s);
  }

  private ip(req: IncomingMessage): string {
    if (this.cfg.trustProxy) {
      const xff = req.headers["x-forwarded-for"];
      const first = (Array.isArray(xff) ? xff[0] : xff)?.split(",")[0]?.trim();
      if (first) return first;
    }
    return req.socket.remoteAddress ?? "unknown";
  }

  private limited(ip: string): boolean {
    const t = this.now();
    const { max, windowMs } = this.cfg.rateLimit;
    const arr = (this.hits.get(ip) ?? []).filter((x) => t - x < windowMs);
    if (arr.length >= max) {
      this.hits.set(ip, arr);
      return true;
    }
    arr.push(t);
    this.hits.set(ip, arr);
    if (this.hits.size > 10_000) for (const [k, v] of this.hits) if (!v.some((x) => t - x < windowMs)) this.hits.delete(k);
    return false;
  }

  private authorized(req: IncomingMessage): boolean {
    if (!this.cfg.apiKey) return true;
    const h = req.headers.authorization ?? "";
    const got = Buffer.from(h.startsWith("Bearer ") ? h.slice(7) : "");
    const want = Buffer.from(this.cfg.apiKey);
    return got.length === want.length && timingSafeEqual(got, want);
  }

  private readBody(req: IncomingMessage): Promise<unknown> {
    return new Promise((ok, fail) => {
      const len = Number(req.headers["content-length"] ?? 0);
      if (len > this.cfg.maxBodyBytes) return fail(Object.assign(new Error("body too large"), { code: 413 }));
      const chunks: Buffer[] = [];
      let size = 0;
      req.on("data", (c: Buffer) => {
        size += c.length;
        if (size > this.cfg.maxBodyBytes) {
          fail(Object.assign(new Error("body too large"), { code: 413 }));
          req.destroy();
          return;
        }
        chunks.push(c);
      });
      req.on("end", () => {
        try {
          ok(JSON.parse(Buffer.concat(chunks).toString("utf8")));
        } catch {
          fail(new BadRequest("invalid JSON"));
        }
      });
      req.on("error", fail);
    });
  }

  async handle(req: IncomingMessage, res: ServerResponse): Promise<void> {
    try {
      // Exact match on the raw target: nothing is normalised or decoded before routing (see route.ts).
      const route = matchRoute(req.url);
      if (!route.ok) return this.json(res, route.status, { ok: false, error: route.error });
      const pathname = route.path;
      if (req.method === "OPTIONS" && this.cfg.corsOrigin) {
        res.writeHead(204, {
          "access-control-allow-origin": this.cfg.corsOrigin,
          "access-control-allow-methods": "GET, POST, OPTIONS",
          "access-control-allow-headers": "content-type, authorization",
          "access-control-max-age": "600",
        });
        return void res.end();
      }
      if (req.method === "GET" && pathname === "/health") {
        return this.json(res, 200, {
          ok: true,
          chainId: this.relayer.chainId,
          relayer: this.relayer.address,
          contracts: { forwarder: this.relayer.cfg.forwarder, registry: this.relayer.cfg.registry, tank: this.relayer.cfg.tank },
          uptimeSec: Math.floor((this.now() - this.startedAt) / 1000),
        });
      }
      if (req.method === "GET" && pathname === "/status") {
        let balanceWei: string | null = null;
        try {
          balanceWei = (await this.relayer.balance()).toString();
        } catch {
          /* RPC down: still report the rest */
        }
        if (this.status) {
          this.status.onHealthRead(balanceWei !== null, this.nowSec());
          await this.recoverStuck();
        }
        return this.json(res, 200, {
          ok: true,
          dryRun: this.cfg.dryRun,
          chainId: this.relayer.chainId,
          relayer: this.relayer.address,
          balanceWei,
          config: {
            minFeeBps: this.relayer.cfg.minFeeBps,
            maxFeeBps: this.cfg.maxFeeBps,
            maxGas: this.cfg.maxGas,
            maxFeePerGasCap: this.cfg.maxFeePerGasCap,
            maxBodyBytes: this.cfg.maxBodyBytes,
            rateLimit: this.cfg.rateLimit,
            receiptWindowSec: this.relayer.cfg.receiptWindow,
            authRequired: !!this.cfg.apiKey,
            tokenAllowlist: this.cfg.tokenAllowlist ? [...this.cfg.tokenAllowlist] : null,
          },
          counters: this.counters,
          telemetry: this.telemetry.snapshot(),
          // Counts only: digests of pending withdrawals are not shown to anyone who can read /status.
          ...(this.status ? { statusLine: this.status.counts() } : {}),
          uptimeSec: Math.floor((this.now() - this.startedAt) / 1000),
        });
      }
      if (pathname === "/relay") {
        if (req.method !== "POST") return this.json(res, 405, { ok: false, error: "use POST" });
        // One outcome code per request, and the total latency, recorded on separate channels.
        const t0 = this.telemetry.clock();
        let recorded = false;
        const outcome = (o: Outcome) => {
          if (recorded) return;
          recorded = true;
          this.telemetry.outcome(o);
        };
        try {
          return await this.relay(req, res, outcome);
        } catch (e) {
          outcome("internal_error");
          throw e;
        } finally {
          outcome("unknown");
          this.telemetry.latency("total", this.telemetry.clock() - t0);
        }
      }
      return this.json(res, 404, { ok: false, error: "not found" });
    } catch (e) {
      this.json(res, 500, { ok: false, error: "internal error" });
      // The error text can carry request data, so only its class name is logged.
      console.error("[relay-server] internal error", errClass(e));
    }
  }

  private async relay(req: IncomingMessage, res: ServerResponse, outcome: (o: Outcome) => void) {
    if (this.status) {
      this.status.onRequest(this.nowSec());
      await this.recoverStuck();
    }
    if (this.limited(this.ip(req))) {
      this.counters.rateLimited++;
      outcome("rate_limited");
      res.setHeader("retry-after", String(Math.ceil(this.cfg.rateLimit.windowMs / 1000)));
      return this.json(res, 429, { ok: false, error: "rate limited" });
    }
    if (!this.authorized(req)) {
      outcome("unauthorized");
      return this.json(res, 401, { ok: false, error: "unauthorized" });
    }
    if (!String(req.headers["content-type"] ?? "").toLowerCase().startsWith("application/json")) {
      outcome("unsupported_media_type");
      return this.json(res, 415, { ok: false, error: "content-type must be application/json" });
    }
    let rr: RelayRequest;
    try {
      rr = parseRelayRequest(await this.readBody(req));
    } catch (e) {
      this.counters.rejected++;
      const code = (e as { code?: number }).code === 413 ? 413 : 400;
      outcome(code === 413 ? "body_too_large" : "bad_request");
      return this.json(res, code, { ok: false, error: (e as Error).message });
    }
    const w = rr.withdrawal;
    const reject = (code: number, error: string, o: Outcome) => {
      this.counters.rejected++;
      outcome(o);
      return this.json(res, code, { ok: false, error });
    };

    // Policy checks that need no RPC.
    const nowSec = BigInt(Math.floor(this.now() / 1000));
    if (nowSec > w.deadline) return reject(422, "expired", "expired");
    if (nowSec < w.notBefore) return reject(425, "notBefore not reached", "not_before");
    const me = this.relayer.address.toLowerCase();
    if (w.exclusiveRelayer.toLowerCase() !== "0x0000000000000000000000000000000000000000" && w.exclusiveRelayer.toLowerCase() !== me && nowSec < w.exclusiveUntil) {
      return reject(422, "exclusive to another relayer", "exclusive_other_relayer");
    }
    if (this.cfg.tokenAllowlist && !this.cfg.tokenAllowlist.has(w.token.toLowerCase())) return reject(422, "token not allowed", "token_not_allowed");
    if (w.maxFee * 10_000n > w.amount * this.cfg.maxFeeBps) return reject(422, `maxFee above ${this.cfg.maxFeeBps} bps of amount`, "max_fee_bps");
    const digest = this.relayer.digest(w);
    const nonceKey = `${this.relayer.chainId}:${w.stealth.toLowerCase()}:${w.nonce}`;
    const recent = (k: string) => {
      const t = this.seen.get(k);
      return t !== undefined && this.now() - t < 10 * 60_000;
    };
    if (recent(digest) || recent(nonceKey)) return reject(409, "duplicate request", "duplicate");
    if (this.inflight.has(nonceKey)) return reject(409, ERR.IN_FLIGHT, "in_flight");
    this.inflight.add(nonceKey);
    try {
      return await this.relayLocked(res, rr, digest, nonceKey, nowSec, reject, outcome);
    } finally {
      this.inflight.delete(nonceKey);
    }
  }

  private async relayLocked(
    res: ServerResponse,
    rr: RelayRequest,
    digest: Hex,
    nonceKey: string,
    nowSec: bigint,
    reject: (code: number, error: string, o: Outcome) => void,
    outcome: (o: Outcome) => void,
  ) {
    const w = rr.withdrawal;

    // Validation + simulation (estimateGas and eth_call). Nothing is broadcast here.
    let fee: bigint, gas: bigint;
    const v0 = this.telemetry.clock();
    try {
      if ((await this.relayer.maxFeePerGas()) > this.cfg.maxFeePerGasCap) {
        this.counters.rejected++;
        outcome("gas_price_high");
        res.setHeader("retry-after", "30");
        return this.json(res, 503, { ok: false, error: "network gas price above relayer cap, retry later" });
      }
      ({ fee, gas } = await this.relayer.validate(rr, nowSec));
      if (gas > this.cfg.maxGas) return reject(422, `gas ${gas} above cap ${this.cfg.maxGas}`, "gas_cap");
      const sponsored = !!rr.sponsor && rr.sponsor.integrator !== NO_SPONSOR.integrator;
      if (!sponsored && fee > w.maxFee) return reject(422, "fee above signed maxFee", "fee_above_signed_max");
      // A relayer with a fee floor never works for free: an amount so small the fee rounds to 0 is refused.
      if (!sponsored && fee === 0n && this.relayer.cfg.minFeeBps > 0n) return reject(422, `${ERR.AMOUNT_LOW}: fee rounds to 0`, "amount_low");
      if (fee * 10_000n > w.amount * this.cfg.maxFeeBps) return reject(422, "fee above relayer cap", "fee_above_relayer_cap");
      await this.relayer.simulate(rr, fee);
    } catch (e) {
      return reject(422, `rejected: ${shortErr(e)}`, "validation_failed");
    } finally {
      this.telemetry.latency("validate", this.telemetry.clock() - v0);
    }
    this.counters.accepted++;
    const line = this.cfg.dryRun ? undefined : this.status; // a dry run never reaches the chain: nothing to track
    if (line) {
      line.begin(rr.pull.mode === Mode.DELEGATE ? "sweep" : "relay", digest, this.nowSec(), "request");
      line.advance(digest, "requested", this.nowSec(), "request");
      this.nonceKeys.set(digest, nonceKey);
    }
    this.seen.set(digest, this.now());
    this.seen.set(nonceKey, this.now());
    if (this.seen.size > 5_000) for (const [k, t] of this.seen) if (this.now() - t > 10 * 60_000) this.seen.delete(k);

    if (this.cfg.dryRun) {
      this.counters.dryRun++;
      outcome("dry_run");
      return this.json(res, 200, { ok: true, dryRun: true, fee, gas, withdrawal: digest });
    }

    // Live: sign a receipt, then send one transaction at a time.
    try {
      const result: { receipt: Receipt; signature: Hex; txHash: Hex } = await (this.chain = this.chain.catch(() => undefined).then(async () => {
        return this.telemetry.time("submit", async () => {
          const { receipt, signature } = await this.relayer.receipt(w, nowSec);
          const txHash = await this.relayer.submit(rr, fee);
          return { receipt, signature, txHash };
        });
      }));
      this.counters.submitted++;
      line?.submitted(digest, result.txHash, this.nowSec(), "request");
      const sent = { fee, gas, withdrawal: digest, txHash: result.txHash, receipt: result.receipt, receiptSignature: result.signature };
      if (!this.relayer.confirm) {
        outcome("sent");
        return this.json(res, 200, { ok: true, dryRun: false, confirmed: false, ...sent });
      }
      const confirm = this.relayer.confirm.bind(this.relayer);

      // V1-REL-01: a mined receipt is not a success. viem's waitForTransactionReceipt returns reverted receipts
      // normally, so check status, check our Withdrawn event, and check that the fee really arrived.
      let out: RelayOutcome;
      try {
        out = await this.telemetry.time("confirm", () => confirm(result.txHash, rr, this.cfg.confirmTimeoutMs));
      } catch {
        this.counters.unconfirmed++;
        line?.onReceiptTimeout(digest, this.nowSec());
        outcome("unconfirmed");
        return this.json(res, 202, { ok: true, dryRun: false, confirmed: false, pending: true, ...sent });
      }
      if (out.status !== "success" || !out.executed) {
        this.counters.reverted++;
        const code = out.status !== "success" ? ERR.REVERTED : ERR.NOT_EXECUTED;
        // We signed a Receipt, so the bond is on the line. Post the RELAY-01 rebuttal if the withdrawal can no
        // longer execute; if it still can, unblock the nonce so the client may retry and we can honour the receipt.
        let rebuttalTx: Hex | undefined;
        let stillExecutable = false;
        if (this.relayer.proveUnexecutable) {
          try {
            rebuttalTx = await this.relayer.proveUnexecutable(rr);
          } catch (e) {
            stillExecutable = /StillExecutable|Executable\(\)/.test(shortErr(e));
            // No tx hash and no error text: a tx hash resolves to the stealth address on chain.
            console.error("[relay-server] rebuttal not sent", stillExecutable ? "still executable" : errClass(e));
          }
        }
        if (stillExecutable) {
          this.seen.delete(digest);
          this.seen.delete(nonceKey);
          // The withdrawal is still open: stuck and retryable, not failed (forward only, no step back to requested).
          line?.onReceiptTimeout(digest, this.nowSec());
        } else {
          line?.advance(digest, "failed", this.nowSec(), "request", code);
        }
        outcome(code === ERR.REVERTED ? "reverted" : "not_executed");
        return this.json(res, 502, { ok: false, error: code, retryable: stillExecutable, rebuttalTx, ...sent });
      }
      const sponsored = !!rr.sponsor && rr.sponsor.integrator !== NO_SPONSOR.integrator;
      if (!sponsored && out.feeReceived < fee) {
        this.counters.feeShort++;
        line?.advance(digest, "included", this.nowSec(), "request", result.txHash);
        line?.advance(digest, "done", this.nowSec(), "request", ERR.FEE_NOT_RECEIVED);
        outcome("fee_short");
        return this.json(res, 200, { ok: true, dryRun: false, confirmed: true, warning: ERR.FEE_NOT_RECEIVED, ...sent });
      }
      line?.advance(digest, "included", this.nowSec(), "request", result.txHash);
      line?.advance(digest, "done", this.nowSec(), "request");
      outcome("confirmed");
      return this.json(res, 200, { ok: true, dryRun: false, confirmed: true, ...sent });
    } catch (e) {
      this.counters.failed++;
      // Nothing reached the chain and the dedupe lock is released, so the client may retry: the line stays where it
      // is (requested, or stuck after an earlier attempt) and is not marked failed.
      outcome("submit_failed");
      this.seen.delete(digest);
      this.seen.delete(nonceKey);
      return this.json(res, 502, { ok: false, error: `submit failed: ${shortErr(e)}` });
    }
  }
}

/** Error class name only (for logs): never the message, which can echo calldata, addresses or signatures. */
function errClass(e: unknown): string {
  const n = (e as { name?: unknown })?.name;
  return typeof n === "string" && /^[A-Za-z][A-Za-z0-9]{0,63}$/.test(n) ? n : "Error";
}

function shortErr(e: unknown): string {
  const x = e as { shortMessage?: string; message?: string };
  return (x.shortMessage ?? x.message ?? "error").split("\n")[0]!.slice(0, 300);
}

/** Adapts the real Relayer to RelayerLike. */
export function fromRelayer(r: import("./relayer.js").Relayer): RelayerLike {
  return {
    address: r.address,
    cfg: r.cfg,
    chainId: r.wallet.chain.id,
    validate: (q, n) => r.validate(q, n),
    simulate: (q, f) => r.simulate(q, f),
    submit: (q, f) => r.submit(q, f),
    receipt: (w, n) => r.receipt(w, n),
    digest: (w) => r.digest(w),
    maxFeePerGas: async () => (await r.pub.estimateFeesPerGas()).maxFeePerGas,
    balance: () => r.pub.getBalance({ address: r.address }),
    confirm: (h, q, t) => r.confirm(h, q, t),
    proveUnexecutable: (q) => r.proveUnexecutable(q),
    executed: (d) => r.executed(d),
    txState: (h) => r.txState(h),
  };
}
