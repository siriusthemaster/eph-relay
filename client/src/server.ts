import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { timingSafeEqual } from "node:crypto";
import type { Address, Hex } from "viem";
import {
  RelayJobStore,
  canTransition,
  deserializeReceipt,
  deserializeRelayRequest,
  serializeReceipt,
  type PersistedRelayJob,
} from "./jobStore.js";
import { pullHashOf, type RelayRequest, type RelayerConfig } from "./relayer.js";
import { isTransportError, revertName } from "./revert.js";
import { matchRoute } from "./route.js";
import { BadRequest, parseRelayRequest } from "./schema.js";
import { NO_SPONSOR, type Receipt } from "./types.js";

/** The slice of Relayer the server uses (the real Relayer satisfies it; tests pass a stub). */
export interface RelayerLike {
  readonly address: Address;
  readonly cfg: RelayerConfig;
  readonly chainId: number;
  validate(req: RelayRequest, nowSec: bigint): Promise<{ fee: bigint; gas: bigint }>;
  simulate(req: RelayRequest, fee: bigint): Promise<void>;
  submit(req: RelayRequest, fee: bigint): Promise<Hex>;
  /** HIGH-01: pullHash = pullHashOf(stealthSig, pull) of the request being receipted. */
  receipt(w: RelayRequest["withdrawal"], nowSec: bigint, pullHash: Hex): Promise<{ receipt: Receipt; signature: Hex }>;
  digest(w: RelayRequest["withdrawal"]): Hex;
  /** Current fee caps from the node, in wei. */
  maxFeePerGas(): Promise<bigint>;
  balance(): Promise<bigint>;
  /**
   * V1-REL-01 hardening: wait for the mined receipt of a relay tx and report what actually happened on chain.
   * Optional so stubs and old adapters keep working; without it the server cannot tell a revert from a success.
   */
  confirm?(txHash: Hex, req: RelayRequest, timeoutMs: number): Promise<RelayOutcome>;
  /** True only when the node answers that it does not know this tx (dropped from the mempool). Throws if it gives no answer. */
  isDropped?(txHash: Hex): Promise<boolean>;
  /** RELAY-01 rebuttal for a challenged withdrawal that can no longer execute. Throws if it is still executable. */
  proveUnexecutable?(req: RelayRequest): Promise<Hex>;
  /**
   * HIGH-01 rebuttal for a signed Receipt whose committed (stealthSig, pull) can no longer execute, even when the
   * stealth balance is intact and no challenge is open (proveUnexecutable reverts StillExecutable in that case).
   */
  proveReceiptUnexecutable?(receipt: Receipt, receiptSignature: Hex, req: RelayRequest): Promise<Hex>;
  /** Latest block the node reports. Optional so older adapters keep working; GET /health then reports null. */
  blockNumber?(): Promise<bigint>;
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
  /** Separate rate limit for unknown/malformed /status?id=... polls. Defaults to rateLimit. */
  unknownStatusRateLimit?: { max: number; windowMs: number };
  /** Optional path to persist active relay jobs atomically to disk across restarts. */
  jobStorePath?: string;
  /** Optional pre-configured job store instance. */
  jobStore?: RelayJobStore;
  /** If set, POST /relay needs `Authorization: Bearer <key>`. */
  apiKey?: string;
  /** If set, only these tokens are relayed (lowercased addresses). */
  tokenAllowlist?: Set<string>;
  /** Trust X-Forwarded-For (only behind your own reverse proxy / tunnel). */
  trustProxy: boolean;
  corsOrigin?: string;
  /** How long a live relay waits for its mined receipt before answering, ms. Only used when the relayer has confirm(). */
  confirmTimeoutMs: number;
  /** TTL for caching relayer.balance() on GET /status, ms (prevents RPC amplification). */
  statusBalanceCacheMs?: number;
  /** Public version string reported by GET /health. Defaults to "2.1". */
  version?: string;
  /** TTL for caching the block number read by GET /health, ms. Defaults to 12 s so polling does not amplify RPC load. */
  healthBlockCacheMs?: number;
  /** Longest GET /health waits for the block number, ms. Defaults to 2 s; a slower node never delays the answer further. */
  healthBlockTimeoutMs?: number;
};

export const DEFAULTS: Omit<ServerConfig, "dryRun"> = {
  maxGas: 1_500_000n,
  maxFeePerGasCap: 50_000_000_000n,
  maxFeeBps: 500n,
  maxBodyBytes: 16 * 1024,
  rateLimit: { max: 20, windowMs: 60_000 },
  trustProxy: false,
  confirmTimeoutMs: 90_000,
  statusBalanceCacheMs: 15_000,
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

export type RecoverySummary = {
  recovered: number;
  confirmed: number;
  reverted: number;
  failed: number;
  /** Outcome still unknown (no receipt yet, or the RPC did not answer). The job stays in flight for the next recover(). */
  pending: number;
};

/** How long a repeated request waits for the receipt of the transaction already sent for it, ms. */
const SETTLE_TIMEOUT_MS = 5_000;

const HEX32_RE = /^0x[0-9a-fA-F]{64}$/u;

/** Browser origins allowed to read GET /health. Read-only and public, so no credentials are involved. */
export const HEALTH_CORS_ORIGINS: ReadonlySet<string> = new Set(["https://eph.money", "https://www.eph.money"]);
export const HEALTH_VERSION = "2.1";

export class RelayServer {
  readonly counters: Counters = { accepted: 0, submitted: 0, failed: 0, rejected: 0, rateLimited: 0, dryRun: 0, reverted: 0, feeShort: 0, unconfirmed: 0 };
  readonly startedAt = Date.now();
  readonly jobs: RelayJobStore;
  private hits = new Map<string, number[]>();
  private unknownStatusHits = new Map<string, number[]>();
  private seen = new Map<string, number>(); // withdrawal digest and stealth+nonce key -> unix ms, dedupe
  /**
   * In-flight lock on (chainId, stealth, nonce), taken before the first await. The forwarder accepts each
   * (stealth, nonce) once, so this is our nullifier: two concurrent requests for the same nonce (even with a
   * different fee cap or deadline, so a different digest) can never both reach validate, receipt and submit.
   */
  private inflight = new Set<string>();
  private chain: Promise<any> = Promise.resolve(); // serialises live sends (one nonce at a time)
  private cachedBalance: { value: bigint; at: number } | null = null;
  private cachedBlock: { value: number | null; at: number } | null = null;
  private blockRead: Promise<number | null> | null = null;
  private server?: Server;

  constructor(
    readonly relayer: RelayerLike,
    readonly cfg: ServerConfig,
    readonly now: () => number = Date.now,
  ) {
    this.jobs = cfg.jobStore ?? new RelayJobStore({ filePath: cfg.jobStorePath, now });
    // Hydrate dedupe cache from persisted non-failed jobs so restarts cannot double-submit.
    for (const job of this.jobs.list()) {
      if (job.status !== "failed") {
        this.seen.set(job.id, job.updatedAt);
        this.seen.set(job.nonceKey, job.updatedAt);
      }
    }
  }

  /**
   * Idempotent startup recovery for jobs persisted before a process crash/restart (modeled on z0r0z/tacit 57c6641).
   * - `submitted` jobs (txHash on disk) are confirmed on-chain without re-broadcasting.
   * - `broadcasting` jobs (crashed before txHash saved) are simulated first: if still executable, broadcast once
   *   and confirmed; if nonce already used on-chain, marked `confirmed`; otherwise marked `failed` (zero phantom rows).
   * - A job whose outcome is unknown (confirm timed out, RPC unreachable) is never marked `failed`: that would drop
   *   the persisted request and signed Receipt, and unlock the nonce, while its transaction may still be mined.
   */
  async recover(): Promise<RecoverySummary> {
    const summary: RecoverySummary = { recovered: 0, confirmed: 0, reverted: 0, failed: 0, pending: 0 };
    const pending = this.jobs.inFlight();
    for (const job of pending) {
      summary.recovered++;
      this.seen.set(job.id, this.now());
      this.seen.set(job.nonceKey, this.now());

      if (!job.request) {
        this.jobs.transition(job.id, "failed", { error: "missing persisted request payload" });
        summary.failed++;
        continue;
      }

      const rr = deserializeRelayRequest(job.request);
      const fee = BigInt(job.fee);

      if (job.status === "submitted" && job.txHash) {
        if (!this.relayer.confirm) {
          summary.pending++;
          continue;
        }
        try {
          const out = await this.relayer.confirm(job.txHash, rr, this.cfg.confirmTimeoutMs);
          if (out.status === "success" && out.executed) {
            this.jobs.transition(job.id, "confirmed");
            summary.confirmed++;
          } else {
            const code = out.status !== "success" ? ERR.REVERTED : ERR.NOT_EXECUTED;
            // HIGH-01: the signed Receipt survived the restart on disk; rebut it before the job turns terminal.
            const rb = await this.rebutSignedReceipt(job, rr);
            this.jobs.transition(job.id, "reverted", { error: code, retryable: rb.stillExecutable });
            summary.reverted++;
          }
        } catch (e) {
          summary.pending++;
          console.error("[relay-server] recover confirm pending", job.txHash, shortErr(e));
        }
        continue;
      }

      if (job.status === "broadcasting") {
        // Check on-chain state before broadcasting so we never double-submit an already-executed withdrawal.
        let canSubmit = false;
        try {
          await this.relayer.simulate(rr, fee);
          canSubmit = true;
        } catch (e) {
          const name = revertName(e);
          const msg = shortErr(e);
          if (name === "AlreadyExecuted" || name === "NonceUsed" || /nonce\s*used|already\s*executed/i.test(msg)) {
            this.jobs.transition(job.id, "confirmed");
            summary.confirmed++;
          } else if (isTransportError(e)) {
            summary.pending++;
            console.error("[relay-server] recover simulate unanswered", job.id, msg);
          } else {
            // HIGH-01: a Receipt may already have been signed (and handed out) before the crash.
            if (job.receipt && job.receiptSignature) await this.rebutSignedReceipt(job, rr);
            this.jobs.transition(job.id, "failed", { error: `recovery rejected: ${msg}` });
            this.seen.delete(job.id);
            this.seen.delete(job.nonceKey);
            summary.failed++;
          }
        }

        if (!canSubmit) continue;

        let txHash: Hex;
        try {
          txHash = await (this.chain = this.chain.catch(() => undefined).then(() => this.relayer.submit(rr, fee)));
        } catch (e) {
          if (isTransportError(e)) {
            // The node may have accepted the transaction before the connection broke.
            summary.pending++;
            console.error("[relay-server] recover submit unanswered", job.id, shortErr(e));
            continue;
          }
          this.jobs.transition(job.id, "failed", { error: `recovery submit failed: ${shortErr(e)}` });
          this.seen.delete(job.id);
          this.seen.delete(job.nonceKey);
          summary.failed++;
          continue;
        }
        this.jobs.transition(job.id, "submitted", { txHash });
        this.counters.submitted++;
        if (!this.relayer.confirm) {
          summary.pending++;
          continue;
        }
        try {
          const out = await this.relayer.confirm(txHash, rr, this.cfg.confirmTimeoutMs);
          if (out.status === "success" && out.executed) {
            this.jobs.transition(job.id, "confirmed");
            summary.confirmed++;
          } else {
            const code = out.status !== "success" ? ERR.REVERTED : ERR.NOT_EXECUTED;
            const rb = await this.rebutSignedReceipt(this.jobs.get(job.id) ?? job, rr);
            this.jobs.transition(job.id, "reverted", { error: code, retryable: rb.stillExecutable });
            summary.reverted++;
          }
        } catch (e) {
          // Broadcast but not mined in time: same as the live path (202 pending), keep `submitted`.
          summary.pending++;
          console.error("[relay-server] recover confirm pending", txHash, shortErr(e));
        }
      }
    }
    return summary;
  }

  /**
   * HIGH-01 rebuttal path. Prefers proveReceiptUnexecutable with the Receipt exactly as signed. Falls back to
   * proveUnexecutable only when the adapter has no receipt rebuttal, or when the persisted Receipt predates
   * pullHash (a zero pullHash can never match, so the receipt call would only revert ChallengeMismatch).
   */
  private async rebutReceipt(
    receipt: Receipt | undefined,
    receiptSignature: Hex | undefined,
    rr: RelayRequest,
    label: string,
  ): Promise<{ rebuttalTx?: Hex; stillExecutable: boolean }> {
    let rebuttalTx: Hex | undefined;
    let stillExecutable = false;
    const useReceipt = !!this.relayer.proveReceiptUnexecutable && !!receipt?.pullHash && !/^0x0{64}$/.test(receipt.pullHash) && !!receiptSignature;
    if (!useReceipt && !this.relayer.proveUnexecutable) return { rebuttalTx, stillExecutable };
    try {
      // MED-01: serialize rebuttal tx through this.chain so it cannot collide with submit() EOA nonces.
      rebuttalTx = await (this.chain = this.chain.catch(() => undefined).then(() =>
        useReceipt
          ? this.relayer.proveReceiptUnexecutable!(receipt!, receiptSignature!, rr)
          : this.relayer.proveUnexecutable!(rr),
      ));
    } catch (e) {
      const name = revertName(e);
      stillExecutable = name === "StillExecutable";
      console.error("[relay-server] rebuttal not sent", label, name ?? shortErr(e));
    }
    return { rebuttalTx, stillExecutable };
  }

  /** Rebuilds the signed Receipt of a persisted job (recomputing pullHash for files written before it was stored). */
  private async rebutSignedReceipt(job: PersistedRelayJob, rr: RelayRequest) {
    // Only a Receipt persisted with its pullHash can be rebutted with proveReceiptUnexecutable: the signature covers
    // pullHash, so a Receipt signed before this fix (pullHash = 0, or not stored) must not be rewritten.
    const receipt = job.receipt ? deserializeReceipt(job.receipt) : undefined;
    return this.rebutReceipt(receipt, job.receiptSignature, rr, job.txHash ?? job.id);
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
      const cf = req.headers["cf-connecting-ip"];
      const cfIp = (Array.isArray(cf) ? cf[0] : cf)?.trim();
      if (cfIp) return cfIp;
      const xff = req.headers["x-forwarded-for"];
      const raw = Array.isArray(xff) ? xff[xff.length - 1] : xff;
      if (raw) {
        const parts = raw.split(",").map((s) => s.trim()).filter(Boolean);
        // Rightmost hop is appended by the trusted reverse proxy; leftmost entries are client-forgeable.
        const last = parts[parts.length - 1];
        if (last) return last;
      }
    }
    return req.socket.remoteAddress ?? "unknown";
  }

  private checkWindow(bucket: Map<string, number[]>, ip: string, limit: { max: number; windowMs: number }): boolean {
    const t = this.now();
    const { max, windowMs } = limit;
    const arr = (bucket.get(ip) ?? []).filter((x) => t - x < windowMs);
    if (arr.length >= max) {
      bucket.set(ip, arr);
      return true;
    }
    arr.push(t);
    if (!bucket.has(ip) && bucket.size >= 10_000) {
      for (const [k, v] of bucket) if (!v.some((x) => t - x < windowMs)) bucket.delete(k);
      while (bucket.size >= 10_000) {
        const oldest = bucket.keys().next().value;
        if (oldest === undefined) break;
        bucket.delete(oldest);
      }
    }
    bucket.set(ip, arr);
    return false;
  }

  private limited(ip: string): boolean {
    return this.checkWindow(this.hits, ip, this.cfg.rateLimit);
  }

  private unknownStatusLimited(ip: string): boolean {
    return this.checkWindow(this.unknownStatusHits, ip, this.cfg.unknownStatusRateLimit ?? this.cfg.rateLimit);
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

  private jobView(job: PersistedRelayJob) {
    return {
      ok: true,
      id: job.id,
      status: job.status,
      txHash: job.txHash ?? null,
      fee: job.fee,
      gas: job.gas,
      error: job.error ?? null,
      createdAt: job.createdAt,
      updatedAt: job.updatedAt,
    };
  }

  private healthCors(req: IncomingMessage): Record<string, string> {
    const origin = req.headers.origin;
    if (typeof origin === "string" && HEALTH_CORS_ORIGINS.has(origin)) {
      return { "access-control-allow-origin": origin, vary: "origin" };
    }
    if (this.cfg.corsOrigin) return { "access-control-allow-origin": this.cfg.corsOrigin, vary: "origin" };
    return {};
  }

  private healthJson(req: IncomingMessage, res: ServerResponse, code: number, body: unknown, extra: Record<string, string> = {}) {
    const s = JSON.stringify(body);
    res.writeHead(code, {
      "content-type": "application/json",
      "content-length": Buffer.byteLength(s),
      // Short shared cache keeps repeated reads off the process and the RPC.
      "cache-control": code === 200 ? "public, max-age=15" : "no-store",
      "x-content-type-options": "nosniff",
      ...this.healthCors(req),
      ...extra,
    });
    res.end(s);
  }

  private async lastBlockSeen(): Promise<number | null> {
    const ttl = this.cfg.healthBlockCacheMs ?? 12_000;
    const now = this.now();
    if (this.cachedBlock && now - this.cachedBlock.at < ttl) return this.cachedBlock.value;
    if (!this.relayer.blockNumber) return null;
    if (!this.blockRead) {
      this.blockRead = (async () => {
        try {
          const n = await this.relayer.blockNumber!();
          const v = typeof n === "bigint" && n >= 0n && n <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(n) : null;
          this.cachedBlock = { value: v, at: this.now() };
          return v;
        } catch {
          // Keep the last good value if there is one, and retry after the TTL.
          const v = this.cachedBlock?.value ?? null;
          this.cachedBlock = { value: v, at: this.now() };
          return v;
        } finally {
          this.blockRead = null;
        }
      })();
    }
    // A node that accepts the connection but never answers holds this read for viem's full timeout and retries
    // (about 40 s). Answer with the last good value instead; the read keeps running and fills the cache if it succeeds.
    let timer: NodeJS.Timeout | undefined;
    const timedOut = new Promise<number | null>((ok) => {
      timer = setTimeout(() => ok(this.cachedBlock?.value ?? null), this.cfg.healthBlockTimeoutMs ?? 2_000);
    });
    try {
      return await Promise.race([this.blockRead, timedOut]);
    } finally {
      clearTimeout(timer);
    }
  }

  private lastSuccessfulRelayAt(): string | null {
    let latest = 0;
    for (const job of this.jobs.list()) {
      if (job.status === "confirmed" && Number.isFinite(job.updatedAt) && job.updatedAt > latest) latest = job.updatedAt;
    }
    return latest > 0 ? new Date(latest).toISOString() : null;
  }

  private async health(req: IncomingMessage, res: ServerResponse) {
    if (req.method === "OPTIONS") {
      res.writeHead(204, {
        ...this.healthCors(req),
        "access-control-allow-methods": "GET, HEAD, OPTIONS",
        "access-control-max-age": "600",
        "cache-control": "no-store",
      });
      return void res.end();
    }
    if (req.method !== "GET" && req.method !== "HEAD") {
      return this.healthJson(req, res, 404, { ok: false, error: "not found" });
    }
    const lastBlockSeen = await this.lastBlockSeen();
    const body = {
      ok: true,
      version: this.cfg.version ?? HEALTH_VERSION,
      chainId: this.relayer.chainId,
      registry: this.relayer.cfg.registry,
      lastBlockSeen,
      lastSuccessfulRelayAt: this.lastSuccessfulRelayAt(),
      uptimeSeconds: Math.max(0, Math.floor((this.now() - this.startedAt) / 1000)),
      // Kept for existing clients of the earlier /health response.
      relayer: this.relayer.address,
      contracts: { forwarder: this.relayer.cfg.forwarder, registry: this.relayer.cfg.registry, tank: this.relayer.cfg.tank },
      uptimeSec: Math.max(0, Math.floor((this.now() - this.startedAt) / 1000)),
    };
    if (req.method === "HEAD") {
      const s = JSON.stringify(body);
      res.writeHead(200, {
        "content-type": "application/json",
        "content-length": Buffer.byteLength(s),
        "cache-control": "public, max-age=15",
        "x-content-type-options": "nosniff",
        ...this.healthCors(req),
      });
      return void res.end();
    }
    return this.healthJson(req, res, 200, body);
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
      if (pathname === "/health") {
        return await this.health(req, res);
      }
      if (req.method === "GET" && pathname === "/status") {
        const qIdx = req.url?.indexOf("?") ?? -1;
        if (qIdx >= 0) {
          const params = new URLSearchParams(req.url!.slice(qIdx + 1));
          if (params.has("id")) {
            const rawId = params.get("id") ?? "";
            if (!HEX32_RE.test(rawId)) {
              if (this.unknownStatusLimited(this.ip(req))) {
                this.counters.rateLimited++;
                const lim = this.cfg.unknownStatusRateLimit ?? this.cfg.rateLimit;
                res.setHeader("retry-after", String(Math.ceil(lim.windowMs / 1000)));
                return this.json(res, 429, { ok: false, error: "rate limited" });
              }
              return this.json(res, 400, { ok: false, error: "invalid relay id" });
            }
            const job = this.jobs.get(rawId as Hex);
            if (job) {
              // Known relay ID: passive status polling is exempt from caller's rate-limit quota (z0r0z/tacit 7bacc0a).
              return this.json(res, 200, this.jobView(job));
            }
            // Unknown / spam relay ID: remains bounded by rate limiting.
            if (this.unknownStatusLimited(this.ip(req))) {
              this.counters.rateLimited++;
              const lim = this.cfg.unknownStatusRateLimit ?? this.cfg.rateLimit;
              res.setHeader("retry-after", String(Math.ceil(lim.windowMs / 1000)));
              return this.json(res, 429, { ok: false, error: "rate limited" });
            }
            return this.json(res, 404, { ok: false, error: "unknown relay id" });
          }
        }
        if (this.limited(this.ip(req))) {
          this.counters.rateLimited++;
          res.setHeader("retry-after", String(Math.ceil(this.cfg.rateLimit.windowMs / 1000)));
          return this.json(res, 429, { ok: false, error: "rate limited" });
        }
        let balanceWei: string | null = null;
        const ttl = this.cfg.statusBalanceCacheMs ?? DEFAULTS.statusBalanceCacheMs ?? 15_000;
        const nowMs = this.now();
        if (this.cachedBalance && nowMs - this.cachedBalance.at < ttl) {
          balanceWei = this.cachedBalance.value.toString();
        } else {
          try {
            const bal = await this.relayer.balance();
            this.cachedBalance = { value: bal, at: nowMs };
            balanceWei = bal.toString();
          } catch {
            /* RPC down: still report the rest */
          }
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
          uptimeSec: Math.floor((this.now() - this.startedAt) / 1000),
        });
      }
      if (pathname === "/relay") {
        if (req.method !== "POST") return this.json(res, 405, { ok: false, error: "use POST" });
        return await this.relay(req, res);
      }
      return this.json(res, 404, { ok: false, error: "not found" });
    } catch (e) {
      this.json(res, 500, { ok: false, error: "internal error" });
      console.error("[relay-server]", (e as Error).message);
    }
  }

  private async relay(req: IncomingMessage, res: ServerResponse) {
    if (this.limited(this.ip(req))) {
      this.counters.rateLimited++;
      res.setHeader("retry-after", String(Math.ceil(this.cfg.rateLimit.windowMs / 1000)));
      return this.json(res, 429, { ok: false, error: "rate limited" });
    }
    if (!this.authorized(req)) return this.json(res, 401, { ok: false, error: "unauthorized" });
    if (!String(req.headers["content-type"] ?? "").toLowerCase().startsWith("application/json")) {
      return this.json(res, 415, { ok: false, error: "content-type must be application/json" });
    }
    let rr: RelayRequest;
    try {
      rr = parseRelayRequest(await this.readBody(req));
    } catch (e) {
      this.counters.rejected++;
      const code = (e as { code?: number }).code === 413 ? 413 : 400;
      return this.json(res, code, { ok: false, error: (e as Error).message });
    }
    const w = rr.withdrawal;
    const reject = (code: number, error: string) => {
      this.counters.rejected++;
      return this.json(res, code, { ok: false, error });
    };

    // Policy checks that need no RPC.
    const nowSec = BigInt(Math.floor(this.now() / 1000));
    if (nowSec > w.deadline) return reject(422, "expired");
    if (nowSec < w.notBefore) return reject(425, "notBefore not reached");
    const me = this.relayer.address.toLowerCase();
    if (w.exclusiveRelayer.toLowerCase() !== "0x0000000000000000000000000000000000000000" && w.exclusiveRelayer.toLowerCase() !== me && nowSec < w.exclusiveUntil) {
      return reject(422, "exclusive to another relayer");
    }
    if (this.cfg.tokenAllowlist && !this.cfg.tokenAllowlist.has(w.token.toLowerCase())) return reject(422, "token not allowed");
    if (w.maxFee * 10_000n > w.amount * this.cfg.maxFeeBps) return reject(422, `maxFee above ${this.cfg.maxFeeBps} bps of amount`);
    const digest = this.relayer.digest(w);
    const nonceKey = `${this.relayer.chainId}:${w.stealth.toLowerCase()}:${w.nonce}`;
    const recent = (k: string) => {
      const t = this.seen.get(k);
      return t !== undefined && this.now() - t < 10 * 60_000;
    };
    if (recent(digest) || recent(nonceKey)) return reject(409, "duplicate request");
    if (this.inflight.has(nonceKey)) return reject(409, ERR.IN_FLIGHT);
    this.inflight.add(nonceKey);
    try {
      return await this.relayLocked(res, rr, digest, nonceKey, nowSec, reject);
    } finally {
      this.inflight.delete(nonceKey);
    }
  }

  /**
   * The 10 minute dedupe window can end while a sent transaction is still unmined, or was mined after the 202 answer.
   * Settle such a job before its withdrawal is accepted again: signing a second Receipt for it would promise a relay
   * that the job store then refuses to broadcast. Returns "open" when the outcome is still unknown.
   */
  private async settleSubmitted(job: PersistedRelayJob): Promise<"open" | "executed" | "closed"> {
    const txHash = job.txHash;
    if (!txHash || !job.request) return "open";
    const rr = deserializeRelayRequest(job.request);
    try {
      if (await this.relayer.isDropped?.(txHash)) {
        this.jobs.transition(job.id, "failed", { error: "transaction dropped" });
        return "closed";
      }
      if (!this.relayer.confirm) return "open";
      const out = await this.relayer.confirm(txHash, rr, Math.min(this.cfg.confirmTimeoutMs, SETTLE_TIMEOUT_MS));
      if (out.status === "success" && out.executed) {
        this.jobs.transition(job.id, "confirmed");
        return "executed";
      }
      this.counters.reverted++;
      const { stillExecutable } = await this.rebutSignedReceipt(job, rr);
      this.jobs.transition(job.id, "reverted", {
        error: out.status !== "success" ? ERR.REVERTED : ERR.NOT_EXECUTED,
        retryable: stillExecutable,
      });
      return "closed";
    } catch (e) {
      console.error("[relay-server] still unconfirmed", txHash, shortErr(e));
      return "open";
    }
  }

  private async relayLocked(
    res: ServerResponse,
    rr: RelayRequest,
    digest: Hex,
    nonceKey: string,
    nowSec: bigint,
    reject: (code: number, error: string) => void,
  ) {
    const w = rr.withdrawal;

    for (const job of this.jobs.submittedFor(digest, nonceKey)) {
      const state = await this.settleSubmitted(job);
      if (state === "open") return reject(409, ERR.IN_FLIGHT);
      if (state === "executed") return reject(409, "duplicate request");
    }

    // Validation + simulation (estimateGas and eth_call). Nothing is broadcast here.
    let fee: bigint, gas: bigint;
    try {
      if ((await this.relayer.maxFeePerGas()) > this.cfg.maxFeePerGasCap) {
        this.counters.rejected++;
        res.setHeader("retry-after", "30");
        return this.json(res, 503, { ok: false, error: "network gas price above relayer cap, retry later" });
      }
      ({ fee, gas } = await this.relayer.validate(rr, nowSec));
      if (gas > this.cfg.maxGas) return reject(422, `gas ${gas} above cap ${this.cfg.maxGas}`);
      const sponsored = !!rr.sponsor && rr.sponsor.integrator !== NO_SPONSOR.integrator;
      if (!sponsored && fee > w.maxFee) return reject(422, "fee above signed maxFee");
      // A relayer with a fee floor never works for free: an amount so small the fee rounds to 0 is refused.
      if (!sponsored && fee === 0n && this.relayer.cfg.minFeeBps > 0n) return reject(422, `${ERR.AMOUNT_LOW}: fee rounds to 0`);
      if (fee * 10_000n > w.amount * this.cfg.maxFeeBps) return reject(422, "fee above relayer cap");
      await this.relayer.simulate(rr, fee);
    } catch (e) {
      return reject(422, `rejected: ${shortErr(e)}`);
    }
    this.counters.accepted++;
    this.seen.set(digest, this.now());
    this.seen.set(nonceKey, this.now());
    if (this.seen.size > 5_000) for (const [k, t] of this.seen) if (this.now() - t > 10 * 60_000) this.seen.delete(k);

    if (this.cfg.dryRun) {
      this.counters.dryRun++;
      return this.json(res, 200, { ok: true, dryRun: true, fee, gas, withdrawal: digest });
    }

    // Persist accepted state atomically before entering the broadcast queue.
    const job = this.jobs.recordAccepted({ id: digest, nonceKey, fee, gas, request: rr });
    // Never sign a Receipt for a job that can no longer be broadcast (for example already confirmed).
    if (!canTransition(job.status, "submitted")) return reject(409, "duplicate request");

    // Live: sign a receipt, persist intent BEFORE broadcast, then send one transaction at a time.
    let signed: { receipt: Receipt; signature: Hex } | undefined;
    try {
      const result: { receipt: Receipt; signature: Hex; txHash: Hex } = await (this.chain = this.chain.catch(() => undefined).then(async () => {
        // HIGH-01: commit to the exact (stealthSig, pull) in the Receipt, so proveReceiptUnexecutable can match it.
        const { receipt, signature } = await this.relayer.receipt(w, nowSec, pullHashOf(rr.stealthSig, rr.pull));
        signed = { receipt, signature };
        // Atomic disk write BEFORE broadcast so a crash/restart never strands an in-flight relay.
        this.jobs.transition(digest, "broadcasting", {
          receipt: serializeReceipt(receipt),
          receiptSignature: signature,
        });
        const txHash = await this.relayer.submit(rr, fee);
        this.jobs.transition(digest, "submitted", { txHash });
        return { receipt, signature, txHash };
      }));
      this.counters.submitted++;
      const sent = { fee, gas, withdrawal: digest, txHash: result.txHash, receipt: result.receipt, receiptSignature: result.signature };
      if (!this.relayer.confirm) return this.json(res, 200, { ok: true, dryRun: false, confirmed: false, ...sent });

      // V1-REL-01: a mined receipt is not a success. viem's waitForTransactionReceipt returns reverted receipts
      // normally, so check status, check our Withdrawn event, and check that the fee really arrived.
      let out: RelayOutcome;
      try {
        out = await this.relayer.confirm(result.txHash, rr, this.cfg.confirmTimeoutMs);
      } catch (e) {
        this.counters.unconfirmed++;
        console.error("[relay-server] unconfirmed", result.txHash, shortErr(e));
        return this.json(res, 202, { ok: true, dryRun: false, confirmed: false, pending: true, ...sent });
      }
      if (out.status !== "success" || !out.executed) {
        this.counters.reverted++;
        const code = out.status !== "success" ? ERR.REVERTED : ERR.NOT_EXECUTED;
        // We signed a Receipt, so the bond is on the line. Post the RELAY-01 rebuttal if the withdrawal can no
        // longer execute; if it still can, unblock the nonce so the client may retry and we can honour the receipt.
        const { rebuttalTx, stillExecutable } = await this.rebutReceipt(result.receipt, result.signature, rr, result.txHash);
        this.jobs.transition(digest, "reverted", { error: code, retryable: stillExecutable });
        if (stillExecutable) {
          this.seen.delete(digest);
          this.seen.delete(nonceKey);
        }
        console.error("[relay-server]", code, result.txHash);
        return this.json(res, 502, { ok: false, error: code, retryable: stillExecutable, rebuttalTx, ...sent });
      }
      this.jobs.transition(digest, "confirmed");
      const sponsored = !!rr.sponsor && rr.sponsor.integrator !== NO_SPONSOR.integrator;
      if (!sponsored && out.feeReceived < fee) {
        this.counters.feeShort++;
        console.error("[relay-server]", ERR.FEE_NOT_RECEIVED, result.txHash, String(out.feeReceived), "<", String(fee));
        return this.json(res, 200, { ok: true, dryRun: false, confirmed: true, warning: ERR.FEE_NOT_RECEIVED, ...sent });
      }
      return this.json(res, 200, { ok: true, dryRun: false, confirmed: true, ...sent });
    } catch (e) {
      this.counters.failed++;
      // HIGH-01: the Receipt was signed before submit. If submit failed because the pull no longer works (for example
      // estimateGas reverts), rebut the signed Receipt now, before the job turns terminal and drops the request.
      let rebuttalTx: Hex | undefined;
      if (signed) {
        ({ rebuttalTx } = await this.rebutReceipt(signed.receipt, signed.signature, rr, digest));
      }
      // Transition to failed so zero phantom pending rows remain on disk.
      try {
        this.jobs.transition(digest, "failed", { error: shortErr(e) });
      } catch {
        /* already terminal */
      }
      this.seen.delete(digest);
      this.seen.delete(nonceKey);
      return this.json(res, 502, { ok: false, error: `submit failed: ${shortErr(e)}`, ...(signed ? { receipt: signed.receipt, receiptSignature: signed.signature, rebuttalTx } : {}) });
    }
  }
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
    receipt: (w, n, pullHash) => r.receipt(w, n, pullHash),
    digest: (w) => r.digest(w),
    maxFeePerGas: async () => (await r.pub.estimateFeesPerGas()).maxFeePerGas,
    balance: () => r.pub.getBalance({ address: r.address }),
    blockNumber: async () => r.pub.getBlockNumber({ cacheTime: 0 }),
    confirm: (h, q, t) => r.confirm(h, q, t),
    isDropped: (h) => r.isDropped(h),
    proveUnexecutable: (q) => r.proveUnexecutable(q),
    proveReceiptUnexecutable: (rc, sig, q) => r.proveReceiptUnexecutable(rc, sig, q),
  };
}
