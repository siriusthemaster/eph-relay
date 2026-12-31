import { type Address, type Hex, type PublicClient, TransactionNotFoundError } from "viem";
import { artifact } from "./abi.js";
import type { Relayer, TxSlot } from "./relayer.js";
import { revertName } from "./revert.js";
import { requireRpcArray, requireRpcBigInt, requireRpcBoolean } from "./rpcGuard.js";
import type { Pull, Withdrawal } from "./types.js";

export { revertName };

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
  /**
   * When an earlier answer to this challenge is still unmined, both senders replace it at its nonce instead of queueing a
   * second tx behind it. `maxFeePerGasCap` bounds the fee of a replacement; above it they throw and the watcher retries.
   */
  sendProve(ev: ChallengeEvent, gas: bigint, maxFeePerGas: bigint, maxFeePerGasCap?: bigint): Promise<Hex>;
  waitReceipt(hash: Hex): Promise<"success" | "reverted">;
  /** Optional honest answer: relay the challenged withdrawal itself (it was executable when posted). */
  execute?(ev: ChallengeEvent, maxFeePerGasCap?: bigint): Promise<Hex>;
}

export type WatcherLog = (level: "info" | "warn" | "error", msg: string, data?: Record<string, unknown>) => void;

export type WatcherConfig = {
  /** Poll interval for new blocks and for re-checking an open challenge. */
  pollMs: number;
  /** Blocks scanned back on start. Default covers CHALLENGE_WINDOW_MAX (1 h) + LATE_GRACE on mainnet twice over. */
  lookbackBlocks: bigint;
  /**
   * Newest blocks read again on every scan. A node behind the reported head answers getLogs with an empty list instead
   * of an error, and a reorg can move a Challenged tx into a block that was already scanned; either would hide a
   * challenge for good if each block were read once. Repeated logs are dropped by key().
   */
  rescanBlocks: bigint;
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
  sleep: (ms: number) => Promise<void>;
  random: () => number;
};

export const DEFAULT_WATCHER_CONFIG: WatcherConfig = {
  pollMs: 4_000,
  lookbackBlocks: 600n,
  rescanBlocks: 32n,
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
  sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
  random: Math.random,
};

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
  private txChain: Promise<unknown> = Promise.resolve();

  /** Serializes on-chain writes (sendProve / execute) so concurrent challenge jobs never collide on EOA nonces. */
  private enqueueTx<T>(fn: () => Promise<T>): Promise<T> {
    const p = this.txChain.catch(() => undefined).then(fn);
    this.txChain = p;
    return p;
  }
  readonly outcomes = new Map<string, Outcome>();
  private stopped = false;
  private loop?: Promise<void>;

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
    const first = this.next;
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
          this.cfg.log(o === "rebutted" || o === "executed" ? "info" : "error", `challenge closed: ${o}`, { digest: ev.digest });
          return o;
        });
        this.jobs.set(k, p);
        started.push(k);
      }
      this.next = to + 1n;
    }
    // Only after a complete scan: a failed range must be retried from where it failed.
    const back = head + 1n - this.cfg.rescanBlocks;
    this.next = back > first ? back : first;
    return started;
  }

  /** Wait for every job started so far. */
  async drain(): Promise<Map<string, Outcome>> {
    await Promise.all(this.jobs.values());
    return this.outcomes;
  }

  start(): void {
    if (this.loop) return;
    this.stopped = false;
    this.loop = (async () => {
      let fails = 0;
      while (!this.stopped) {
        try {
          await this.scanOnce();
          fails = 0;
          await this.cfg.sleep(this.cfg.pollMs);
        } catch (e) {
          fails++;
          this.cfg.log("warn", "scan failed, backing off", { attempt: fails, error: short(e) });
          await this.cfg.sleep(this.backoff(fails));
        }
      }
    })();
  }

  async stop(): Promise<void> {
    this.stopped = true;
    await this.loop;
    this.loop = undefined;
    await Promise.allSettled(this.jobs.values());
  }

  /** Answer one challenge. Never throws; returns how it ended. */
  async handle(ev: ChallengeEvent): Promise<Outcome> {
    let attempt = 0;
    let bump = 1n;
    let giveUpAt: bigint | undefined;
    let unseenUntil: bigint | undefined;
    for (;;) {
      if (this.stopped) return "stopped";
      try {
        const st = await this.ops.status(ev);
        if (st.executed) return "executed";
        if (st.rebutted) return "rebutted";
        if (st.challengedAt === 0n) {
          // We hold the event, so the node that answered is behind it, or a reorg dropped it and may mine it again.
          // 0 is not a time: a deadline computed from it is long past and would close a live challenge as expired.
          const seen = await this.ops.now();
          unseenUntil ??= await this.ops.giveUpAt(ev, seen);
          if (seen > unseenUntil) return "expired";
          await this.cfg.sleep(this.cfg.pollMs);
          continue;
        }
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
              const status = await this.enqueueTx(async () => {
                const h = await this.ops.execute!(ev, this.cfg.urgentMaxFeePerGasCap);
                return { h, s: await this.ops.waitReceipt(h) };
              });
              if (status.s === "success") return "executed";
              this.cfg.log("warn", "relay of challenged withdrawal reverted, re-checking", { tx: status.h });
            }
            await this.cfg.sleep(this.cfg.pollMs); // re-check: it becomes provable the moment it stops being executable
            continue;
          }
          if (name === "ProbeGas") {
            bump *= 2n;
            await this.cfg.sleep(this.cfg.pollMs);
            continue;
          }
          throw e; // transient
        }

        const want = (est * (100n + this.cfg.gasHeadroomPct) * bump) / 100n;
        const gas = want > this.cfg.maxGas ? this.cfg.maxGas : want;
        if (est > this.cfg.maxGas) {
          this.cfg.log("error", "estimate above maxGas cap, not sending", { est: est.toString(), cap: this.cfg.maxGas.toString() });
          attempt++;
          await this.cfg.sleep(this.backoff(attempt));
          continue;
        }
        const fee = await this.ops.maxFeePerGas();
        const urgent = giveUpAt - now <= this.cfg.urgentSec;
        const cap = urgent ? this.cfg.urgentMaxFeePerGasCap : this.cfg.maxFeePerGasCap;
        if (fee > cap) {
          this.cfg.log("warn", "gas price above cap, waiting", { fee: fee.toString(), cap: cap.toString(), urgent });
          attempt++;
          await this.cfg.sleep(this.backoff(attempt));
          continue;
        }
        const { hash, status } = await this.enqueueTx(async () => {
          const h = await this.ops.sendProve(ev, gas, fee, cap);
          this.cfg.log("info", "proveUnexecutable sent", { tx: h, gas: gas.toString() });
          return { hash: h, status: await this.ops.waitReceipt(h) };
        });
        if (status === "success") return "rebutted";
        // Most likely the probe gas guard (ProbeGas) or a race; double the gas, up to the cap.
        this.cfg.log("warn", "proveUnexecutable reverted on-chain, retrying with more gas", { tx: hash });
        bump *= 2n;
        attempt++;
        await this.cfg.sleep(this.backoff(attempt));
      } catch (e) {
        attempt++;
        this.cfg.log("warn", "transient error, backing off", { attempt, error: short(e) });
        await this.cfg.sleep(this.backoff(attempt));
      }
    }
  }
}

function short(e: unknown): string {
  return String((e as any)?.shortMessage ?? (e as any)?.message ?? e).slice(0, 200);
}

const challengedEvent = (REG as readonly any[]).find((x) => x.type === "event" && x.name === "Challenged");

/** Nodes accept a same-nonce replacement only if both fees rise by at least 10% (geth default). 12.5%, rounded up. */
const bumped = (fee: bigint) => (fee * 9n + 7n) / 8n;
const maxOf = (a: bigint, b: bigint) => (a > b ? a : b);

/** ChainOps on a real node for this Relayer. `params` is the RelayerParams address. */
export function viemOps(relayer: Relayer, params: Address, opts: { onExecutable?: boolean } = {}): ChainOps {
  const pub = relayer.pub as PublicClient;
  const reg = relayer.cfg.registry;
  const me = relayer.address;
  const args = (ev: ChallengeEvent) => [me, ev.withdrawal, ev.stealthSig, ev.pull] as const;
  /** Last answer broadcast per challenge, kept so that a retry can replace it while it is unmined. */
  const last = new Map<string, TxSlot & { hash: Hex }>();

  /** True while `prev` still holds its nonce: not mined, and not dropped with the nonce given to another tx. */
  async function holdsNonce(prev: TxSlot & { hash: Hex }, pending: number): Promise<boolean> {
    if (prev.nonce < (await pub.getTransactionCount({ address: me, blockTag: "latest" }))) return false;
    if (pending <= prev.nonce) return true; // this node dropped it; another node may still hold it, so keep the bump
    try {
      await pub.getTransaction({ hash: prev.hash });
      return true;
    } catch (e) {
      if (e instanceof TransactionNotFoundError) return false; // the nonce belongs to some other tx: do not evict that
      throw e;
    }
  }

  /**
   * Broadcast an answer. A fee spike can leave the previous answer unmined. The wallet would give the retry the next
   * pending nonce, and that tx cannot be mined before the stuck one whatever it pays, so the window would run out.
   */
  async function answer(ev: ChallengeEvent, maxFeePerGas: bigint, tip: bigint, cap: bigint | undefined, send: (slot: TxSlot) => Promise<Hex>): Promise<Hex> {
    const key = ChallengeWatcher.key(ev);
    const prev = last.get(key);
    const pending = await pub.getTransactionCount({ address: me, blockTag: "pending" });
    let slot: TxSlot = { nonce: pending, maxFeePerGas, maxPriorityFeePerGas: tip };
    if (prev && (await holdsNonce(prev, pending))) {
      slot = { nonce: prev.nonce, maxFeePerGas: maxOf(maxFeePerGas, bumped(prev.maxFeePerGas)), maxPriorityFeePerGas: maxOf(tip, bumped(prev.maxPriorityFeePerGas)) };
      if (cap !== undefined && slot.maxFeePerGas > cap) throw new Error(`replacement of ${prev.hash} needs maxFeePerGas ${slot.maxFeePerGas}, above the cap ${cap}`);
    }
    if (slot.maxPriorityFeePerGas > slot.maxFeePerGas) slot.maxPriorityFeePerGas = slot.maxFeePerGas;
    const hash = await send(slot);
    last.set(key, { ...slot, hash }); // only once accepted: a tx that never left must not claim a nonce
    return hash;
  }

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
    // "latest" explicitly: without a tag some nodes estimate on the pending state, where our own unmined rebuttal has
    // already landed. The registry then answers StillExecutable and the stuck rebuttal would never be replaced.
    estimateProve: (ev) =>
      pub.estimateContractGas({ address: reg, abi: REG, functionName: "proveUnexecutable", args: args(ev), account: relayer.wallet.account, blockTag: "latest" } as never),
    async sendProve(ev, gas, maxFeePerGas, cap) {
      const fees = await pub.estimateFeesPerGas();
      return answer(ev, maxFeePerGas, fees.maxPriorityFeePerGas!, cap, (slot) =>
        relayer.wallet.writeContract({ address: reg, abi: REG, functionName: "proveUnexecutable", args: args(ev), gas, ...slot } as never),
      );
    },
    async waitReceipt(hash) {
      return (await pub.waitForTransactionReceipt({ hash })).status;
    },
  };
  if (opts.onExecutable !== false) {
    ops.execute = async (ev, cap) => {
      const fees = await pub.estimateFeesPerGas();
      return answer(ev, requireRpcBigInt(fees?.maxFeePerGas, "estimateFeesPerGas.maxFeePerGas"), fees.maxPriorityFeePerGas!, cap, (slot) =>
        relayer.submit({ withdrawal: ev.withdrawal, stealthSig: ev.stealthSig, pull: ev.pull }, relayer.challengeFee(ev.withdrawal), slot),
      );
    };
  }
  return ops;
}
