import { BaseError, ContractFunctionRevertedError, type Address, type Hex, type PublicClient } from "viem";
import { artifact } from "./abi.js";
import type { Relayer } from "./relayer.js";
import { requireRpcArray, requireRpcBigInt, requireRpcBoolean } from "./rpcGuard.js";
import type { Pull, Withdrawal } from "./types.js";

const REG = artifact("RelayerRegistry.sol").abi;
const FWD = artifact("StealthForwarder.sol").abi;
const PARAMS = artifact("RelayerParams.sol").abi;
/** RelayerParams.Param indices used here (must match the Solidity enum order). */
const P_LATE_GRACE = 2;
const P_CHALLENGE_WINDOW_MAX = 13;

/** One Challenged event addressed to this relayer. Everything needed for proveUnexecutable is in the event. */
export type ChallengeEvent = {
  digest: Hex;
  relayer: Address;
  withdrawal: Withdrawal;
  stealthSig: Hex;
  pull: Pull;
  blockNumber: bigint;
  txHash: Hex;
};

export type ChallengeStatus = { executed: boolean; rebutted: boolean; challengedAt: bigint };

export type Outcome = "rebutted" | "executed" | "expired" | "fatal" | "stopped";

/**
 * Chain access the watcher needs. viemOps() wires it to a real node; tests pass a fake so the state machine is
 * covered without a chain. Every method may throw a transient RPC error; the watcher retries those with backoff.
 */
export interface ChainOps {
  blockNumber(): Promise<bigint>;
  /** Challenged logs for our relayer in [from, to] (inclusive). */
  challengedLogs(from: bigint, to: bigint): Promise<ChallengeEvent[]>;
  status(ev: ChallengeEvent): Promise<ChallengeStatus>;
  /** Latest block timestamp, seconds. */
  now(): Promise<bigint>;
  /** Upper bound on the rebuttal deadline: challengedAt + CHALLENGE_WINDOW_MAX + LATE_GRACE. */
  giveUpAt(ev: ChallengeEvent, challengedAt: bigint): Promise<bigint>;
  /** maxFeePerGas the node suggests now. */
  maxFeePerGas(): Promise<bigint>;
  /** Gas estimate for proveUnexecutable. Throws a revert (StillExecutable, ProbeGas, ...) when it would fail. */
  estimateProve(ev: ChallengeEvent): Promise<bigint>;
  sendProve(ev: ChallengeEvent, gas: bigint, maxFeePerGas: bigint): Promise<Hex>;
  waitReceipt(hash: Hex): Promise<"success" | "reverted">;
  /** Optional honest answer: relay the challenged withdrawal itself (it was executable when posted). */
  execute?(ev: ChallengeEvent): Promise<Hex>;
  /**
   * Optional new-block subscription. When present, start() wakes the scan loop and any open challenge waiting for a
   * state change as soon as a block arrives, instead of waiting out pollMs. pollMs stays as the fallback if the
   * subscription stalls. Returns an unsubscribe function.
   */
  onBlock?(cb: (blockNumber: bigint) => void): () => void;
}

/** Outcome observer. May be async: a thrown error or a rejected promise is logged and never reaches the watcher. */
export type OutcomeListener = (key: string, outcome: Outcome) => void | Promise<void>;

export type WatcherLog = (level: "info" | "warn" | "error", msg: string, data?: Record<string, unknown>) => void;

export type WatcherConfig = {
  /** Fallback interval for new blocks and for re-checking an open challenge when no block event arrives first. */
  pollMs: number;
  /** Blocks scanned back on start. Default covers CHALLENGE_WINDOW_MAX (1 h) + LATE_GRACE on mainnet twice over. */
  lookbackBlocks: bigint;
  /** Largest block range per getLogs call (public RPCs cap this). */
  chunkBlocks: bigint;
  /** Gas safety: never send proveUnexecutable with a higher gas limit than this. */
  maxGas: bigint;
  /** Added on top of the estimate, percent. The registry's probe gas guard needs real headroom. */
  gasHeadroomPct: bigint;
  /** Gas price safety: do not pay more than this per gas while there is time left... */
  maxFeePerGasCap: bigint;
  /** ...and not more than this inside the last urgentSec before the deadline (a slash costs far more). */
  urgentMaxFeePerGasCap: bigint;
  urgentSec: bigint;
  /** Exponential backoff for transient errors. */
  backoffBaseMs: number;
  backoffMaxMs: number;
  /** When the withdrawal is still executable, relay it ourselves (needs ops.execute). Default true. */
  executeWhenExecutable: boolean;
  log: WatcherLog;
  /**
   * Wait `ms`. The watcher passes an AbortSignal it fires when a block event or stop() ends the wait early; an
   * implementation should then clear its timer and resolve, so no superseded timer stays armed.
   */
  sleep: (ms: number, signal?: AbortSignal) => Promise<void>;
  random: () => number;
};

export const DEFAULT_WATCHER_CONFIG: WatcherConfig = {
  pollMs: 4_000,
  lookbackBlocks: 600n,
  chunkBlocks: 500n,
  maxGas: 2_000_000n,
  gasHeadroomPct: 50n,
  maxFeePerGasCap: 50_000_000_000n, // 50 gwei
  urgentMaxFeePerGasCap: 300_000_000_000n, // 300 gwei
  urgentSec: 600n,
  backoffBaseMs: 1_000,
  backoffMaxMs: 60_000,
  executeWhenExecutable: true,
  log: (level, msg, data) => console[level === "info" ? "log" : level](`[challenge-watcher] ${msg}`, data ?? ""),
  sleep: (ms, signal) =>
    new Promise<void>((resolve) => {
      if (signal?.aborted) return resolve();
      const done = () => {
        clearTimeout(t);
        signal?.removeEventListener("abort", done);
        resolve();
      };
      const t = setTimeout(done, ms);
      signal?.addEventListener("abort", done, { once: true });
    }),
  random: Math.random,
};

/** Name of the custom error a viem call reverted with, if any. */
export function revertName(e: unknown): string | undefined {
  if (e instanceof BaseError) {
    const r = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    if (r?.data?.errorName) return r.data.errorName;
  }
  const m = /\b(StillExecutable|ProbeGas|AlreadyExecuted|NotRegistered|ChallengeMismatch)\b/.exec(String((e as any)?.message ?? e));
  return m?.[1];
}

/** Errors after which retrying the rebuttal can never help. */
const FATAL = new Set(["NotRegistered", "ChallengeMismatch"]);

/**
 * Daemon that watches RelayerRegistry.Challenged for this relayer and answers every challenge before its window
 * ends: if the withdrawal can no longer execute (stealth drained, permit or delegation revoked) it posts
 * proveUnexecutable, so the bond cannot be slashed; while it is still executable it relays the withdrawal itself
 * (the honest answer). Transient RPC failures are retried with capped exponential backoff and jitter, never past
 * the deadline. Gas limit and gas price are capped; the price cap is raised only close to the deadline.
 */
export class ChallengeWatcher {
  readonly cfg: WatcherConfig;
  private next = -1n;
  private readonly jobs = new Map<string, Promise<Outcome>>();
  readonly outcomes = new Map<string, Outcome>();
  private stopped = false;
  private loop?: Promise<void>;
  private unsubscribe?: () => void;
  /**
   * Count of block events seen. A waiter records it before its async work and resolves at once if it moved, so a block
   * that arrives while a scan or a status/estimate call is in flight is never lost.
   */
  private blockSeq = 0;
  /** Pending waits: `block` ones end on the next block event; every one ends on stop(). */
  private readonly waiters = new Set<{ block: boolean; fin: () => void }>();
  private readonly outcomeListeners = new Set<OutcomeListener>();

  constructor(readonly ops: ChainOps, cfg: Partial<WatcherConfig> = {}) {
    this.cfg = { ...DEFAULT_WATCHER_CONFIG, ...cfg };
  }

  static key(ev: Pick<ChallengeEvent, "digest" | "relayer" | "txHash">) {
    // A rebutted challenge may be posted again later; each Challenged tx is its own job.
    return `${ev.digest.toLowerCase()}:${ev.relayer.toLowerCase()}:${ev.txHash.toLowerCase()}`;
  }

  backoff(attempt: number): number {
    const exp = Math.min(this.cfg.backoffMaxMs, this.cfg.backoffBaseMs * 2 ** Math.max(0, attempt - 1));
    return Math.round(exp / 2 + (exp / 2) * this.cfg.random());
  }

  /** One scan step: read new blocks, start a job for each new challenge. Returns the jobs started. */
  async scanOnce(): Promise<string[]> {
    const head = await this.ops.blockNumber();
    if (this.next < 0n) this.next = head > this.cfg.lookbackBlocks ? head - this.cfg.lookbackBlocks : 0n;
    const started: string[] = [];
    while (this.next <= head) {
      const to = this.next + this.cfg.chunkBlocks - 1n < head ? this.next + this.cfg.chunkBlocks - 1n : head;
      const logs = await this.ops.challengedLogs(this.next, to); // throws -> same range is retried next tick
      for (const ev of logs) {
        const k = ChallengeWatcher.key(ev);
        if (this.jobs.has(k)) continue;
        this.cfg.log("warn", "challenge received", { digest: ev.digest, tx: ev.txHash, block: ev.blockNumber.toString() });
        const p = this.handle(ev).then((o) => {
          this.outcomes.set(k, o);
          this.emitOutcome(k, o);
          this.cfg.log(o === "rebutted" || o === "executed" ? "info" : "error", `challenge closed: ${o}`, { digest: ev.digest });
          return o;
        });
        this.jobs.set(k, p);
        started.push(k);
      }
      this.next = to + 1n;
    }
    return started;
  }

  /** Wait for every job started so far. */
  async drain(): Promise<Map<string, Outcome>> {
    await Promise.all(this.jobs.values());
    return this.outcomes;
  }

  /**
   * Call every outcome listener. A throwing listener is logged and skipped: it never fails the job or starves the rest.
   * An async listener's rejected promise is caught and logged the same way, so it never becomes an unhandled rejection.
   */
  private emitOutcome(k: string, o: Outcome): void {
    const failed = (e: unknown) => {
      try {
        this.cfg.log("error", "outcome listener threw", { key: k, error: short(e) });
      } catch {
        // A failing logger must not turn an observer bug into a job failure or an unhandled rejection.
      }
    };
    for (const l of [...this.outcomeListeners]) {
      try {
        const r: unknown = l(k, o);
        if (r !== null && typeof r === "object" && typeof (r as PromiseLike<unknown>).then === "function") {
          (r as PromiseLike<unknown>).then(undefined, failed);
        }
      } catch (e) {
        failed(e);
      }
    }
  }

  /** Subscribe to closed challenges. Sync or async listeners; failures are logged, never propagated. Returns an unsubscribe function. */
  onOutcome(listener: OutcomeListener): () => void {
    this.outcomeListeners.add(listener);
    return () => void this.outcomeListeners.delete(listener);
  }

  /**
   * Resolves when the challenge `key` closes (or, without a key, when any challenge closes). Resolves at once if it
   * already has. Event-driven: callers never need to poll `outcomes`.
   */
  waitForOutcome(key?: string): Promise<[string, Outcome]> {
    if (key !== undefined) {
      const o = this.outcomes.get(key);
      if (o) return Promise.resolve([key, o]);
    } else {
      const first = this.outcomes.entries().next();
      if (!first.done) return Promise.resolve(first.value);
    }
    return new Promise((resolve) => {
      const off = this.onOutcome((k, o) => {
        if (key !== undefined && k !== key) return;
        off();
        resolve([k, o]);
      });
    });
  }

  /** Signal a new block: wakes the scan loop and every handler waiting to re-check state. */
  notifyBlock(): void {
    this.blockSeq++;
    for (const w of [...this.waiters]) if (w.block) w.fin();
  }

  /**
   * Wait `ms`, ending early on stop() and, when `since` is given, on any block event after the blockSeq value `since`
   * (at once if one already arrived). The underlying sleep is aborted when the wait ends early, so its timer is
   * cleared rather than left armed.
   */
  private pause(ms: number, since?: number): Promise<void> {
    if (this.stopped) return Promise.resolve();
    if (since !== undefined && this.blockSeq !== since) return Promise.resolve();
    return new Promise((resolve) => {
      const ac = new AbortController();
      const w = {
        block: since !== undefined,
        fin: () => {
          if (!this.waiters.delete(w)) return;
          ac.abort();
          resolve();
        },
      };
      this.waiters.add(w);
      this.cfg.sleep(ms, ac.signal).then(w.fin, w.fin);
    });
  }

  start(): void {
    if (this.loop) return;
    this.stopped = false;
    try {
      this.unsubscribe = this.ops.onBlock?.(() => this.notifyBlock());
    } catch (e) {
      // The subscription is an optimisation: without it the loop still runs on pollMs.
      this.unsubscribe = undefined;
      this.cfg.log("warn", "block subscription failed, polling every pollMs", { error: short(e) });
    }
    this.loop = (async () => {
      let fails = 0;
      while (!this.stopped) {
        const seq = this.blockSeq; // read before the scan: a block during the scan triggers an immediate rescan
        try {
          await this.scanOnce();
          fails = 0;
          await this.pause(this.cfg.pollMs, seq);
        } catch (e) {
          fails++;
          this.cfg.log("warn", "scan failed, backing off", { attempt: fails, error: short(e) });
          await this.pause(this.backoff(fails));
        }
      }
    })();
  }

  async stop(): Promise<void> {
    this.stopped = true;
    const unsubscribe = this.unsubscribe;
    this.unsubscribe = undefined;
    try {
      unsubscribe?.();
    } catch (e) {
      // Shutdown still wakes waiters, cancels timers and awaits every job below.
      this.cfg.log("warn", "block unsubscribe failed", { error: short(e) });
    }
    for (const w of [...this.waiters]) w.fin(); // wake the loop and every waiting handler, and cancel their timers
    await this.loop;
    this.loop = undefined;
    await Promise.allSettled(this.jobs.values());
  }

  /** Answer one challenge. Never throws; returns how it ended. */
  async handle(ev: ChallengeEvent): Promise<Outcome> {
    let attempt = 0;
    let bump = 1n;
    let giveUpAt: bigint | undefined;
    for (;;) {
      if (this.stopped) return "stopped";
      const seq = this.blockSeq; // read before the RPC calls: a block that lands during them is not missed
      try {
        const st = await this.ops.status(ev);
        if (st.executed) return "executed";
        if (st.rebutted) return "rebutted";
        giveUpAt ??= await this.ops.giveUpAt(ev, st.challengedAt);
        const now = await this.ops.now();
        if (now > giveUpAt) return "expired";

        let est: bigint;
        try {
          est = await this.ops.estimateProve(ev);
        } catch (e) {
          const name = revertName(e);
          if (name === "AlreadyExecuted") return "executed";
          if (name && FATAL.has(name)) {
            this.cfg.log("error", `proveUnexecutable can never pass: ${name}`, { digest: ev.digest });
            return "fatal";
          }
          if (name === "StillExecutable") {
            if (this.cfg.executeWhenExecutable && this.ops.execute) {
              const h = await this.ops.execute(ev);
              if ((await this.ops.waitReceipt(h)) === "success") return "executed";
              this.cfg.log("warn", "relay of challenged withdrawal reverted, re-checking", { tx: h });
            }
            await this.pause(this.cfg.pollMs, seq); // re-check on the next block: it becomes provable once it stops being executable
            continue;
          }
          if (name === "ProbeGas") {
            bump *= 2n;
            await this.pause(this.cfg.pollMs, seq);
            continue;
          }
          throw e; // transient
        }

        const want = (est * (100n + this.cfg.gasHeadroomPct) * bump) / 100n;
        const gas = want > this.cfg.maxGas ? this.cfg.maxGas : want;
        if (est > this.cfg.maxGas) {
          this.cfg.log("error", "estimate above maxGas cap, not sending", { est: est.toString(), cap: this.cfg.maxGas.toString() });
          attempt++;
          await this.pause(this.backoff(attempt));
          continue;
        }
        const fee = await this.ops.maxFeePerGas();
        const urgent = giveUpAt - now <= this.cfg.urgentSec;
        const cap = urgent ? this.cfg.urgentMaxFeePerGasCap : this.cfg.maxFeePerGasCap;
        if (fee > cap) {
          this.cfg.log("warn", "gas price above cap, waiting", { fee: fee.toString(), cap: cap.toString(), urgent });
          attempt++;
          await this.pause(this.backoff(attempt));
          continue;
        }
        const hash = await this.ops.sendProve(ev, gas, fee);
        this.cfg.log("info", "proveUnexecutable sent", { tx: hash, gas: gas.toString() });
        if ((await this.ops.waitReceipt(hash)) === "success") return "rebutted";
        // Most likely the probe gas guard (ProbeGas) or a race; double the gas, up to the cap.
        this.cfg.log("warn", "proveUnexecutable reverted on-chain, retrying with more gas", { tx: hash });
        bump *= 2n;
        attempt++;
        await this.pause(this.backoff(attempt));
      } catch (e) {
        attempt++;
        this.cfg.log("warn", "transient error, backing off", { attempt, error: short(e) });
        await this.pause(this.backoff(attempt));
      }
    }
  }
}

/**
 * Error text for logs. Never throws: a thrown or rejected value can be anything, including an object with no
 * prototype or a hostile toString, and a log line must never become a second failure.
 */
function short(e: unknown): string {
  try {
    return String((e as any)?.shortMessage ?? (e as any)?.message ?? e).slice(0, 200);
  } catch {
    try {
      return Object.prototype.toString.call(e);
    } catch {
      return "unprintable error";
    }
  }
}

const challengedEvent = (REG as readonly any[]).find((x) => x.type === "event" && x.name === "Challenged");

/** ChainOps on a real node for this Relayer. `params` is the RelayerParams address. */
export function viemOps(relayer: Relayer, params: Address, opts: { onExecutable?: boolean } = {}): ChainOps {
  const pub = relayer.pub as PublicClient;
  const reg = relayer.cfg.registry;
  const me = relayer.address;
  const args = (ev: ChallengeEvent) => [me, ev.withdrawal, ev.stealthSig, ev.pull] as const;
  const ops: ChainOps = {
    // cacheTime 0: viem caches getBlockNumber for one polling interval (4 s). A stale head makes the scan skip the newest
    // blocks for that long, so a fresh Challenged event would be seen up to a full poll late, or missed by a one-shot scan.
    blockNumber: async () => requireRpcBigInt(await pub.getBlockNumber({ cacheTime: 0 }), "eth_blockNumber"),
    async challengedLogs(fromBlock, toBlock) {
      const logs = requireRpcArray<any>(
        await pub.getLogs({ address: reg, event: challengedEvent, args: { relayer: me }, fromBlock, toBlock, strict: true } as never),
        "eth_getLogs",
      );
      return logs.map((l) => ({
        digest: l.args.withdrawal as Hex,
        relayer: l.args.relayer as Address,
        withdrawal: l.args.w as Withdrawal,
        stealthSig: l.args.stealthSig as Hex,
        pull: l.args.pull as Pull,
        blockNumber: l.blockNumber as bigint,
        txHash: l.transactionHash as Hex,
      }));
    },
    async status(ev) {
      const [executedAt, rebutted, challengedAt] = await Promise.all([
        pub.readContract({ address: relayer.cfg.forwarder, abi: FWD, functionName: "executedAt", args: [ev.digest] } as never) as Promise<bigint>,
        pub.readContract({ address: reg, abi: REG, functionName: "challengeRebutted", args: [ev.digest, me] } as never) as Promise<boolean>,
        pub.readContract({ address: reg, abi: REG, functionName: "challengedAt", args: [ev.digest, me] } as never) as Promise<bigint>,
      ]);
      const exec = requireRpcBigInt(executedAt, "executedAt");
      const reb = requireRpcBoolean(rebutted, "challengeRebutted");
      const chAt = requireRpcBigInt(challengedAt, "challengedAt");
      return { executed: exec !== 0n, rebutted: reb, challengedAt: chAt };
    },
    async now() {
      const block = await pub.getBlock();
      return requireRpcBigInt(block?.timestamp, "eth_getBlockByNumber.timestamp");
    },
    async giveUpAt(_ev, challengedAt) {
      const [max, grace] = await Promise.all(
        [P_CHALLENGE_WINDOW_MAX, P_LATE_GRACE].map((p) => pub.readContract({ address: params, abi: PARAMS, functionName: "get", args: [p] } as never) as Promise<bigint>),
      );
      return challengedAt + requireRpcBigInt(max, "RelayerParams.CHALLENGE_WINDOW_MAX") + requireRpcBigInt(grace, "RelayerParams.LATE_GRACE");
    },
    async maxFeePerGas() {
      const fees = await pub.estimateFeesPerGas();
      return requireRpcBigInt(fees?.maxFeePerGas, "estimateFeesPerGas.maxFeePerGas");
    },
    estimateProve: (ev) =>
      pub.estimateContractGas({ address: reg, abi: REG, functionName: "proveUnexecutable", args: args(ev), account: relayer.wallet.account } as never),
    async sendProve(ev, gas, maxFeePerGas) {
      const fees = await pub.estimateFeesPerGas();
      const tip = fees.maxPriorityFeePerGas! < maxFeePerGas ? fees.maxPriorityFeePerGas! : maxFeePerGas;
      return relayer.wallet.writeContract({ address: reg, abi: REG, functionName: "proveUnexecutable", args: args(ev), gas, maxFeePerGas, maxPriorityFeePerGas: tip } as never);
    },
    async waitReceipt(hash) {
      return (await pub.waitForTransactionReceipt({ hash })).status;
    },
    // eth_subscribe("newHeads") on a WebSocket transport, viem's block poller on HTTP. Errors are ignored: the
    // watcher falls back to pollMs, so a dropped subscription delays an answer but never loses one.
    onBlock: (cb) => pub.watchBlockNumber({ onBlockNumber: (n) => cb(n), onError: () => {}, emitMissed: false }),
  };
  if (opts.onExecutable !== false) {
    ops.execute = async (ev) => relayer.submit({ withdrawal: ev.withdrawal, stealthSig: ev.stealthSig, pull: ev.pull }, relayer.quoteFee(ev.withdrawal));
  }
  return ops;
}
