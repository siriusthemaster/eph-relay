import { test } from "node:test";
import assert from "node:assert/strict";
import type { Hex } from "viem";
import { ChallengeWatcher, type ChainOps, type ChallengeEvent } from "../src/watcher.js";
import { EMPTY_PULL, Mode, ZERO } from "../src/types.js";

const ME = "0x00000000000000000000000000000000000000aa" as const;
const ev = (n: number, block: bigint): ChallengeEvent => ({
  digest: `0x${n.toString(16).padStart(64, "0")}` as Hex,
  relayer: ME,
  withdrawal: { stealth: ZERO, token: ZERO, amount: 1n, recipient: ZERO, maxFee: 1n, nonce: BigInt(n), notBefore: 0n, deadline: 10n ** 10n, exclusiveRelayer: ZERO, exclusiveUntil: 0n },
  stealthSig: "0x",
  pull: { ...EMPTY_PULL, mode: Mode.PERMIT },
  blockNumber: block,
  txHash: `0x${(1000 + n).toString(16).padStart(64, "0")}` as Hex,
});

/** Offline chain: head and logs are set by the test, every rebuttal succeeds, each range read is recorded. */
type Fake = ChainOps & { head: bigint; logs: ChallengeEvent[]; ranges: [bigint, bigint][]; sent: Hex[] };
function fake(logs: ChallengeEvent[], head: bigint): Fake {
  const f: Fake = {
    head,
    logs,
    ranges: [],
    sent: [],
    blockNumber: async () => f.head,
    challengedLogs: async (from, to) => {
      f.ranges.push([from, to]);
      return f.logs.filter((e) => e.blockNumber >= from && e.blockNumber <= to);
    },
    status: async () => ({ executed: false, rebutted: false, challengedAt: 1_000n }),
    now: async () => 1_000n,
    giveUpAt: async (_e, at) => at + 3_720n,
    maxFeePerGas: async () => 10n ** 9n,
    estimateProve: async () => 100_000n,
    sendProve: async (e) => {
      f.sent.push(e.digest);
      return "0x01";
    },
    waitReceipt: async () => "success",
  };
  return f;
}
const cfg = (extra = {}) => ({ sleep: async () => {}, log: () => {}, random: () => 0.5, ...extra });

test("startBlock: first scan starts there, lookbackBlocks is ignored", async () => {
  const f = fake([ev(1, 5n), ev(2, 30n), ev(3, 99n)], 100n);
  const w = new ChallengeWatcher(f, cfg({ startBlock: 10n, lookbackBlocks: 5n, chunkBlocks: 50n }));
  assert.equal(w.nextBlock, undefined);
  assert.equal(w.resumeBlock(), undefined);
  assert.equal((await w.scanOnce()).length, 2, "block 5 is below startBlock");
  assert.deepEqual(f.ranges, [[10n, 59n], [60n, 100n]]);
  await w.drain();
});

test("startBlock 0 and startBlock equal to head are accepted", async () => {
  const f0 = fake([ev(1, 0n)], 3n);
  const w0 = new ChallengeWatcher(f0, cfg({ startBlock: 0n }));
  assert.equal((await w0.scanOnce()).length, 1);
  assert.deepEqual(f0.ranges, [[0n, 3n]]);
  const fh = fake([ev(2, 100n)], 100n);
  const wh = new ChallengeWatcher(fh, cfg({ startBlock: 100n }));
  assert.equal((await wh.scanOnce()).length, 1);
  assert.equal(wh.nextBlock, 101n);
  await Promise.all([w0.drain(), wh.drain()]);
});

test("startBlock above head: scan throws, cursor stays unset, scanning begins once head reaches it", async () => {
  const f = fake([ev(1, 120n)], 100n);
  const w = new ChallengeWatcher(f, cfg({ startBlock: 120n }));
  await assert.rejects(w.scanOnce(), /startBlock 120 is above head 100/);
  assert.equal(w.nextBlock, undefined);
  assert.equal(f.ranges.length, 0);
  f.head = 120n;
  assert.equal((await w.scanOnce()).length, 1);
  assert.deepEqual(f.ranges, [[120n, 120n]]);
  await w.drain();
});

test("negative startBlock is rejected", () => {
  const f = fake([], 100n);
  assert.throws(() => new ChallengeWatcher(f, cfg({ startBlock: -1n })), /startBlock must be >= 0/);
});

test("nextBlock advances chunk by chunk and follows the head", async () => {
  const f = fake([], 100n);
  const w = new ChallengeWatcher(f, cfg({ startBlock: 41n, chunkBlocks: 20n }));
  const seen: (bigint | undefined)[] = [];
  const inner = f.challengedLogs;
  f.challengedLogs = async (a, b) => {
    seen.push(w.nextBlock);
    return inner(a, b);
  };
  await w.scanOnce();
  assert.deepEqual(f.ranges, [[41n, 60n], [61n, 80n], [81n, 100n]]);
  assert.deepEqual(seen, [41n, 61n, 81n], "cursor moves to the next chunk only after a range is read");
  assert.equal(w.nextBlock, 101n);
  await w.scanOnce();
  assert.equal(w.nextBlock, 101n, "no new block, no move");
  f.head = 107n;
  await w.scanOnce();
  assert.deepEqual(f.ranges.at(-1), [101n, 107n]);
  assert.equal(w.nextBlock, 108n);
});

test("a failed range leaves the cursor at that range", async () => {
  const f = fake([ev(1, 70n)], 100n);
  const w = new ChallengeWatcher(f, cfg({ startBlock: 41n, chunkBlocks: 20n }));
  const inner = f.challengedLogs;
  let fail = true;
  f.challengedLogs = async (a, b) => {
    if (a === 61n && fail) {
      fail = false;
      throw new Error("rate limited");
    }
    return inner(a, b);
  };
  await assert.rejects(w.scanOnce());
  assert.equal(w.nextBlock, 61n);
  assert.equal((await w.scanOnce()).length, 1);
  assert.equal(w.nextBlock, 101n);
  await w.drain();
});

test("restart from a saved cursor: every log handled exactly once, none skipped", async () => {
  // Logs on the chunk edges and on the block the first run stopped at.
  const logs = [ev(1, 50n), ev(2, 69n), ev(3, 70n), ev(4, 100n), ev(5, 101n), ev(6, 130n)];
  const f = fake(logs, 100n);
  const a = new ChallengeWatcher(f, cfg({ startBlock: 50n, chunkBlocks: 20n }));
  await a.scanOnce();
  await a.drain();
  const saved = a.resumeBlock();
  assert.equal(saved, 101n);
  assert.equal(saved, a.nextBlock, "no open job: resume point is the cursor");
  await a.stop();

  f.head = 140n;
  const b = new ChallengeWatcher(f, cfg({ startBlock: saved, chunkBlocks: 20n }));
  await b.scanOnce();
  await b.drain();
  const digests = f.sent.map((d) => Number(BigInt(d)));
  assert.deepEqual(digests.sort(), [1, 2, 3, 4, 5, 6]);
  assert.equal(new Set(f.sent).size, f.sent.length, "no log reported twice");
});

test("resumeBlock stays at a challenge whose job was still open at stop, so the restart answers it", async () => {
  const f = fake([ev(1, 60n), ev(2, 80n)], 100n);
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let failed = false;
  f.status = async (e) => {
    // Job 2 hits a transient error and is backing off when the first run stops.
    if (e.digest === ev(2, 0n).digest && !failed) {
      failed = true;
      throw new Error("timeout");
    }
    return { executed: false, rebutted: false, challengedAt: 1_000n };
  };
  const a = new ChallengeWatcher(f, cfg({ startBlock: 50n, sleep: () => gate }));
  await a.scanOnce();
  await new Promise((r) => setTimeout(r, 0));
  const stopping = a.stop();
  release();
  await stopping;
  assert.equal(a.nextBlock, 101n);
  assert.equal(a.resumeBlock(), 80n);
  assert.deepEqual(f.sent, [ev(1, 0n).digest]);

  const b = new ChallengeWatcher(f, cfg({ startBlock: a.resumeBlock() }));
  assert.equal((await b.scanOnce()).length, 1);
  await b.drain();
  assert.deepEqual(f.sent, [ev(1, 0n).digest, ev(2, 0n).digest]);
});
