// Edge cases for ChallengeWatcher (client/src/watcher.ts) with a fake ChainOps: no node, no network.
// Covers duplicate logs, out-of-order logs, a log that disappears in a reorg, RPC errors followed by a retry, and a
// restart from a saved block. Each test checks that every challenge is answered once (no double proveUnexecutable)
// and that no Challenged log is skipped.
import { test } from "node:test";
import assert from "node:assert/strict";
import type { Hex } from "viem";
import { ChallengeWatcher, type ChainOps, type ChallengeEvent, type ChallengeStatus } from "../src/watcher.js";
import { EMPTY_PULL, Mode, ZERO } from "../src/types.js";

const ME = "0x00000000000000000000000000000000000000aa" as const;
const hex32 = (n: number) => `0x${n.toString(16).padStart(64, "0")}` as Hex;
const ev = (n: number, block: bigint, tx = 1000 + n): ChallengeEvent => ({
  digest: hex32(n),
  relayer: ME,
  withdrawal: { stealth: ZERO, token: ZERO, amount: 1n, recipient: ZERO, maxFee: 1n, nonce: BigInt(n), notBefore: 0n, deadline: 10n ** 10n, exclusiveRelayer: ZERO, exclusiveUntil: 0n },
  stealthSig: "0x",
  pull: { ...EMPTY_PULL, mode: Mode.PERMIT },
  blockNumber: block,
  txHash: hex32(tx),
});

/**
 * In-memory chain. `logs` is the canonical log set; `status` per digest follows what was sent, so a challenge that was
 * rebutted reads as rebutted afterwards (as on a real registry). challengedAt 0 means "no challenge on chain".
 */
type Chain = ChainOps & {
  head: bigint;
  t: bigint;
  logs: ChallengeEvent[];
  sent: Hex[];
  ranges: [bigint, bigint][];
  state: Map<Hex, ChallengeStatus>;
};
function chain(logs: ChallengeEvent[] = [], head = 100n): Chain {
  const c: Chain = {
    head,
    t: 10_000n,
    logs,
    sent: [],
    ranges: [],
    state: new Map(),
    blockNumber: async () => c.head,
    challengedLogs: async (from, to) => {
      c.ranges.push([from, to]);
      return c.logs.filter((e) => e.blockNumber >= from && e.blockNumber <= to);
    },
    status: async (e) => c.state.get(e.digest) ?? { executed: false, rebutted: false, challengedAt: c.logs.some((l) => l.digest === e.digest) ? c.t : 0n },
    now: async () => c.t,
    // Same shape as viemOps: challengedAt + CHALLENGE_WINDOW_MAX + LATE_GRACE.
    giveUpAt: async (_e, at) => at + 3_720n,
    maxFeePerGas: async () => 10n ** 9n,
    estimateProve: async () => 100_000n,
    sendProve: async (e) => {
      c.sent.push(e.digest);
      c.state.set(e.digest, { executed: false, rebutted: true, challengedAt: c.t });
      return hex32(5000 + c.sent.length);
    },
    waitReceipt: async () => "success",
  };
  return c;
}
const cfg = (c: Chain, extra = {}) => ({
  sleep: async (ms: number) => void (c.t += BigInt(Math.ceil(ms / 1000))),
  log: () => {},
  random: () => 0.5,
  ...extra,
});
/** Each digest was proven exactly once. */
const sentOnce = (c: Chain, digests: Hex[]) => assert.deepEqual([...c.sent].sort(), [...digests].sort());

test("duplicate logs in one response and across overlapping scans: one job, one proveUnexecutable", async () => {
  const a = ev(1, 95n);
  const c = chain([a, a, ev(2, 96n)]);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  assert.equal((await w.scanOnce()).length, 2, "the duplicate in the same response is not a second job");
  // A node that serves the same log again in a later range (overlap, flaky RPC): still no second job.
  const inner = c.challengedLogs;
  c.challengedLogs = async (from, to) => [...(await inner(from, to)), a];
  c.head = 101n;
  assert.equal((await w.scanOnce()).length, 0);
  const out = await w.drain();
  assert.equal(out.size, 2);
  assert.deepEqual([...out.values()], ["rebutted", "rebutted"]);
  sentOnce(c, [hex32(1), hex32(2)]);
});

test("same digest in two different Challenged txs (re-challenge after rebuttal): two jobs, each answered once", async () => {
  const first = ev(3, 90n, 3001);
  const again = ev(3, 98n, 3002);
  const c = chain([first, again]);
  // The second challenge is only open again after the first was rebutted; model it as a fresh open challenge.
  let reads = 0;
  c.status = async (e) => {
    if (e.txHash === again.txHash && reads++ === 0) return { executed: false, rebutted: false, challengedAt: c.t };
    return c.state.get(e.digest) ?? { executed: false, rebutted: false, challengedAt: c.t };
  };
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 20n }));
  assert.equal((await w.scanOnce()).length, 2);
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(first)), "rebutted");
  assert.equal(w.outcomes.get(ChallengeWatcher.key(again)), "rebutted");
  assert.deepEqual(c.sent, [hex32(3), hex32(3)], "one proveUnexecutable per Challenged tx");
});

test("out-of-order logs inside a range and across chunks: every challenge handled once", async () => {
  const logs = [ev(10, 99n), ev(11, 61n), ev(12, 85n), ev(13, 70n), ev(14, 62n)];
  const c = chain(logs);
  const inner = c.challengedLogs;
  c.challengedLogs = async (from, to) => (await inner(from, to)).reverse(); // node returns newest first
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 40n, chunkBlocks: 15n }));
  const started = await w.scanOnce();
  assert.deepEqual(c.ranges, [[60n, 74n], [75n, 89n], [90n, 100n]], "contiguous ranges, no gap");
  assert.equal(started.length, logs.length);
  await w.drain();
  sentOnce(c, logs.map((e) => e.digest));
});

test("log removed by a reorg before the job reads state: nothing is sent, the job closes", async () => {
  const gone = ev(20, 99n);
  const c = chain([gone]);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  // The reorg lands right after getLogs returned the log: the chain no longer has the challenge.
  const inner = c.challengedLogs;
  c.challengedLogs = async (from, to) => {
    const r = await inner(from, to);
    c.logs = c.logs.filter((e) => e !== gone);
    return r;
  };
  assert.equal((await w.scanOnce()).length, 1);
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(gone)), "expired");
  assert.equal(c.sent.length, 0, "no proveUnexecutable for a challenge that is not on chain");
});

test("log removed by a reorg after the rebuttal was sent: not sent again on later scans", async () => {
  const x = ev(21, 98n);
  const c = chain([x]);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w.scanOnce();
  await w.drain();
  sentOnce(c, [x.digest]);
  c.logs = [];
  c.head = 103n;
  assert.equal((await w.scanOnce()).length, 0);
  await w.drain();
  sentOnce(c, [x.digest]);
});

test("getLogs fails on a middle chunk: the failed range is retried, earlier chunks are not re-reported", async () => {
  const logs = [ev(30, 62n), ev(31, 80n), ev(32, 95n)];
  const c = chain(logs);
  const inner = c.challengedLogs;
  let failAt: bigint | undefined = 75n;
  c.challengedLogs = async (from, to) => {
    if (from === failAt) {
      failAt = undefined;
      c.ranges.push([from, -1n]);
      throw new Error("429 too many requests");
    }
    return inner(from, to);
  };
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 40n, chunkBlocks: 15n }));
  const k1 = await w.scanOnce().catch(() => undefined);
  assert.equal(k1, undefined, "scanOnce throws on the failed chunk");
  assert.equal((await w.drain()).size, 1, "the chunk before the failure was handled");
  const k2 = await w.scanOnce();
  assert.deepEqual(c.ranges.map(([a]) => a), [60n, 75n, 75n, 90n], "retry starts at the failed chunk, not at the lookback start");
  assert.equal(k2.length, 2);
  await w.drain();
  sentOnce(c, logs.map((e) => e.digest));
});

test("blockNumber fails, then recovers in the start/stop loop: the challenge is still answered once", async () => {
  const x = ev(33, 99n);
  const c = chain([x]);
  let n = 0;
  const bn = c.blockNumber;
  c.blockNumber = async () => {
    if (n++ < 3) throw new Error("fetch failed");
    return bn();
  };
  const w = new ChallengeWatcher(c, { ...cfg(c, { lookbackBlocks: 10n }), sleep: () => new Promise((r) => setTimeout(r, 1)) });
  w.start();
  for (let i = 0; i < 400 && w.outcomes.size === 0; i++) await new Promise((r) => setTimeout(r, 5));
  await w.stop();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(x)), "rebutted");
  sentOnce(c, [x.digest]);
});

test("sendProve throws after broadcasting (RPC timeout): retry re-reads state and does not send twice", async () => {
  const x = ev(34, 99n);
  const c = chain([x]);
  const send = c.sendProve;
  let first = true;
  c.sendProve = async (e, gas, fee) => {
    await send(e, gas, fee); // the tx reached the chain...
    if (first) {
      first = false;
      throw new Error("request timed out"); // ...but the client never got the hash
    }
    return hex32(1);
  };
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w.scanOnce();
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(x)), "rebutted");
  sentOnce(c, [x.digest]);
});

test("waitReceipt throws on a mined rebuttal: retry sees it rebutted, no second send", async () => {
  const x = ev(35, 99n);
  const c = chain([x]);
  let n = 0;
  c.waitReceipt = async () => {
    if (n++ === 0) throw new Error("socket hang up");
    return "success";
  };
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w.scanOnce();
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(x)), "rebutted");
  sentOnce(c, [x.digest]);
});

test("restart from a saved block: logs after the saved block are picked up, answered ones are not re-sent", async () => {
  const before = ev(40, 95n);
  const c = chain([before]);
  const w1 = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w1.scanOnce();
  await w1.drain();
  await w1.stop();
  sentOnce(c, [before.digest]);
  // The caller saved the last block it knows was scanned. The watcher has no start-block option, so the restart
  // expresses it through lookbackBlocks = head - saved (this is how a caller resumes today).
  const saved = 100n;
  // While the watcher was down: two new challenges, one in the very next block.
  const gap1 = ev(41, 101n);
  const gap2 = ev(42, 140n);
  c.logs.push(gap1, gap2);
  c.head = 150n;
  c.ranges = [];
  const w2 = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: c.head - saved - 1n }));
  const started = await w2.scanOnce();
  assert.equal(c.ranges[0][0], saved + 1n, "resumes at the block after the saved one");
  assert.equal(started.length, 2);
  await w2.drain();
  sentOnce(c, [before.digest, gap1.digest, gap2.digest]);
});

test("restart with an overlapping lookback: an already rebutted challenge is seen again but nothing is re-sent", async () => {
  const x = ev(43, 95n);
  const c = chain([x]);
  const w1 = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w1.scanOnce();
  await w1.drain();
  await w1.stop();
  c.head = 110n;
  const w2 = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 50n }));
  assert.equal((await w2.scanOnce()).length, 1, "a new process does not remember old jobs");
  await w2.drain();
  assert.equal(w2.outcomes.get(ChallengeWatcher.key(x)), "rebutted");
  sentOnce(c, [x.digest]);
});

test("getLogs answered by a node one block behind: the challenge in the skipped block is found on the next scan", async () => {
  const x = ev(50, 100n);
  const c = chain([x]);
  const inner = c.challengedLogs;
  let nodeHead = 99n; // eth_blockNumber said 100, but this node has no block 100 yet and answers with an empty list
  c.challengedLogs = async (from, to) => (await inner(from, to)).filter((e) => e.blockNumber <= nodeHead);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  assert.equal((await w.scanOnce()).length, 0);
  nodeHead = 101n;
  c.head = 101n;
  assert.equal((await w.scanOnce()).length, 1);
  await w.drain();
  sentOnce(c, [x.digest]);
});

test("reorg puts a Challenged tx into an already scanned block: it is found on the next scan", async () => {
  const c = chain([]);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  assert.equal((await w.scanOnce()).length, 0);
  const x = ev(51, 99n);
  c.logs = [x];
  c.head = 101n;
  assert.equal((await w.scanOnce()).length, 1);
  await w.drain();
  sentOnce(c, [x.digest]);
});

test("rescan depth: the last rescanBlocks are read again, never below the first scanned block", async () => {
  const c = chain([]);
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 5n, rescanBlocks: 8n }));
  await w.scanOnce();
  c.head = 101n;
  await w.scanOnce();
  c.head = 120n;
  await w.scanOnce();
  c.head = 118n; // a node that is behind does not move the cursor back
  await w.scanOnce();
  await w.scanOnce();
  assert.deepEqual(c.ranges, [[95n, 100n], [95n, 101n], [95n, 120n], [113n, 118n], [113n, 118n]]);
});

test("state read from a node that does not have the challenge yet (challengedAt 0): waits, then answers", async () => {
  const x = ev(52, 100n);
  const c = chain([x]);
  c.t = 1_800_000_000n; // real timestamps: 0 + window + grace is far in the past
  const inner = c.status;
  let reads = 0;
  c.status = async (e) => (reads++ < 2 ? { executed: false, rebutted: false, challengedAt: 0n } : inner(e));
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w.scanOnce();
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(x)), "rebutted");
  sentOnce(c, [x.digest]);
});

test("challenge that never appears in state (orphaned): closes as expired after one full window, nothing sent", async () => {
  const x = ev(53, 100n);
  const c = chain([x]);
  c.t = 1_800_000_000n;
  c.status = async () => ({ executed: false, rebutted: false, challengedAt: 0n });
  const w = new ChallengeWatcher(c, cfg(c, { lookbackBlocks: 10n }));
  await w.scanOnce();
  await w.drain();
  assert.equal(w.outcomes.get(ChallengeWatcher.key(x)), "expired");
  assert.ok(c.t > 1_800_000_000n + 3_720n);
  assert.equal(c.sent.length, 0);
});
