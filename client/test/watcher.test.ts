import { test } from "node:test";
import assert from "node:assert/strict";
import type { Hex } from "viem";
import { ChallengeWatcher, revertName, type ChainOps, type ChallengeEvent } from "../src/watcher.js";
import { EMPTY_PULL, Mode, ZERO } from "../src/types.js";

const ME = "0x00000000000000000000000000000000000000aa" as const;
const ev = (n: number, block = 10n): ChallengeEvent => ({
  digest: `0x${n.toString(16).padStart(64, "0")}` as Hex,
  relayer: ME,
  withdrawal: { stealth: ZERO, token: ZERO, amount: 1n, recipient: ZERO, maxFee: 1n, nonce: BigInt(n), notBefore: 0n, deadline: 10n ** 10n, exclusiveRelayer: ZERO, exclusiveUntil: 0n },
  stealthSig: "0x",
  pull: { ...EMPTY_PULL, mode: Mode.PERMIT },
  blockNumber: block,
  txHash: `0x${(1000 + n).toString(16).padStart(64, "0")}` as Hex,
});
const revert = (name: string) => Object.assign(new Error(`The contract function "proveUnexecutable" reverted. Error: ${name}()`), {});

type Fake = ChainOps & { sent: { gas: bigint; fee: bigint }[]; executed: number; t: bigint; calls: Record<string, number> };
function fake(over: Partial<ChainOps> & { logs?: ChallengeEvent[] } = {}): Fake {
  const f: Fake = {
    sent: [],
    executed: 0,
    t: 1_000n,
    calls: {},
    blockNumber: async () => 100n,
    challengedLogs: async (from, to) => (over.logs ?? []).filter((e) => e.blockNumber >= from && e.blockNumber <= to),
    status: async () => ({ executed: false, rebutted: false, challengedAt: 1_000n }),
    now: async () => f.t,
    giveUpAt: async (_e, at) => at + 3_720n,
    maxFeePerGas: async () => 10n ** 9n,
    estimateProve: async () => 100_000n,
    sendProve: async (_e, gas, fee) => {
      f.sent.push({ gas, fee });
      return "0x01";
    },
    waitReceipt: async () => "success",
    ...over,
  } as Fake;
  return f;
}
const cfg = (f: Fake, extra = {}) => ({ sleep: async (ms: number) => void (f.t += BigInt(Math.ceil(ms / 1000))), log: () => {}, random: () => 0.5, ...extra });

test("revertName reads custom error names", () => {
  assert.equal(revertName(revert("StillExecutable")), "StillExecutable");
  assert.equal(revertName(revert("ProbeGas")), "ProbeGas");
  assert.equal(revertName(new Error("fetch failed")), undefined);
});

test("unexecutable challenge: proveUnexecutable sent once with headroom, outcome rebutted", async () => {
  const f = fake();
  const w = new ChallengeWatcher(f, cfg(f));
  assert.equal(await w.handle(ev(1)), "rebutted");
  assert.deepEqual(f.sent, [{ gas: 150_000n, fee: 10n ** 9n }]);
});

test("already executed or already rebutted: nothing is sent", async () => {
  for (const st of [{ executed: true, rebutted: false }, { executed: false, rebutted: true }]) {
    const f = fake({ status: async () => ({ ...st, challengedAt: 1_000n }) });
    const o = await new ChallengeWatcher(f, cfg(f)).handle(ev(1));
    assert.equal(o, st.executed ? "executed" : "rebutted");
    assert.equal(f.sent.length, 0);
  }
});

test("still executable: relays the withdrawal itself instead of rebutting", async () => {
  const f = fake({ estimateProve: async () => { throw revert("StillExecutable"); } });
  f.execute = async () => { f.executed++; return "0x02"; };
  assert.equal(await new ChallengeWatcher(f, cfg(f)).handle(ev(1)), "executed");
  assert.equal(f.executed, 1);
  assert.equal(f.sent.length, 0);
});

test("still executable without execute: keeps re-checking, rebuts once it stops being executable", async () => {
  let n = 0;
  const f = fake({ estimateProve: async () => { if (n++ < 3) throw revert("StillExecutable"); return 90_000n; } });
  assert.equal(await new ChallengeWatcher(f, cfg(f, { executeWhenExecutable: false })).handle(ev(1)), "rebutted");
  assert.equal(n, 4);
  assert.equal(f.sent.length, 1);
});

test("on-chain revert (probe gas guard): retries with doubled gas, capped by maxGas", async () => {
  let r = 0;
  const f = fake({ waitReceipt: async () => (r++ < 2 ? "reverted" : "success") });
  assert.equal(await new ChallengeWatcher(f, cfg(f, { maxGas: 500_000n })).handle(ev(1)), "rebutted");
  assert.deepEqual(f.sent.map((s) => s.gas), [150_000n, 300_000n, 500_000n]);
});

test("ProbeGas in the estimate bumps gas for the next send", async () => {
  let n = 0;
  const f = fake({ estimateProve: async () => { if (n++ === 0) throw revert("ProbeGas"); return 100_000n; } });
  assert.equal(await new ChallengeWatcher(f, cfg(f)).handle(ev(1)), "rebutted");
  assert.deepEqual(f.sent.map((s) => s.gas), [300_000n]);
});

test("transient RPC errors back off and recover", async () => {
  let n = 0;
  const slept: number[] = [];
  const f = fake({ status: async () => { if (n++ < 3) throw new Error("fetch failed"); return { executed: false, rebutted: false, challengedAt: 1_000n }; } });
  const w = new ChallengeWatcher(f, { ...cfg(f), sleep: async (ms: number) => void slept.push(ms), backoffBaseMs: 1000, backoffMaxMs: 3000 });
  assert.equal(await w.handle(ev(1)), "rebutted");
  assert.deepEqual(slept, [750, 1500, 2250]); // 1s, 2s, 3s (capped) with jitter 0.5 -> 75%
});

test("gas price above cap waits; inside the urgent window the higher cap applies", async () => {
  const f = fake({ maxFeePerGas: async () => 100n * 10n ** 9n });
  const w = new ChallengeWatcher(f, cfg(f, { maxFeePerGasCap: 50n * 10n ** 9n, urgentMaxFeePerGasCap: 200n * 10n ** 9n, urgentSec: 600n, backoffBaseMs: 60_000, backoffMaxMs: 600_000 }));
  assert.equal(await w.handle(ev(1)), "rebutted");
  assert.equal(f.sent.length, 1);
  assert.ok(f.t >= 1_000n + 3_720n - 600n, "sent only inside the urgent window");
});

test("gas price above even the urgent cap until the deadline: expired, nothing sent", async () => {
  const f = fake({ maxFeePerGas: async () => 10n ** 12n });
  assert.equal(await new ChallengeWatcher(f, cfg(f, { backoffBaseMs: 60_000, backoffMaxMs: 600_000 })).handle(ev(1)), "expired");
  assert.equal(f.sent.length, 0);
});

test("estimate above maxGas: never sends", async () => {
  const f = fake({ estimateProve: async () => 5_000_000n });
  assert.equal(await new ChallengeWatcher(f, cfg(f, { backoffBaseMs: 60_000, backoffMaxMs: 600_000 })).handle(ev(1)), "expired");
  assert.equal(f.sent.length, 0);
});

test("fatal reverts stop immediately", async () => {
  for (const name of ["NotRegistered", "ChallengeMismatch"]) {
    const f = fake({ estimateProve: async () => { throw revert(name); } });
    assert.equal(await new ChallengeWatcher(f, cfg(f)).handle(ev(1)), "fatal");
  }
  const f = fake({ estimateProve: async () => { throw revert("AlreadyExecuted"); } });
  assert.equal(await new ChallengeWatcher(f, cfg(f)).handle(ev(1)), "executed");
});

test("scan: lookback, chunking, one job per Challenged tx even when seen twice", async () => {
  const ranges: [bigint, bigint][] = [];
  let head = 100n;
  const logs = [ev(1, 5n), ev(2, 60n), ev(3, 99n)];
  const f = fake({ logs, blockNumber: async () => head });
  const inner = f.challengedLogs;
  f.challengedLogs = async (a, b) => { ranges.push([a, b]); return inner(a, b); };
  const w = new ChallengeWatcher(f, cfg(f, { lookbackBlocks: 50n, chunkBlocks: 20n }));
  assert.equal((await w.scanOnce()).length, 2, "block 5 is outside the lookback");
  assert.deepEqual(ranges, [[50n, 69n], [70n, 89n], [90n, 100n]]);
  head = 101n;
  assert.equal((await w.scanOnce()).length, 0);
  assert.deepEqual(ranges.slice(3), [[69n, 88n], [89n, 101n]], "the last 32 blocks are read again");
  const out = await w.drain();
  assert.deepEqual([...out.values()], ["rebutted", "rebutted"]);
});

test("scan: a failed getLogs range is retried, not skipped", async () => {
  let fail = true;
  const f = fake({ logs: [ev(7, 95n)] });
  const inner = f.challengedLogs;
  f.challengedLogs = async (a, b) => { if (fail) { fail = false; throw new Error("rate limited"); } return inner(a, b); };
  const w = new ChallengeWatcher(f, cfg(f, { lookbackBlocks: 10n }));
  await assert.rejects(w.scanOnce());
  assert.equal((await w.scanOnce()).length, 1);
  await w.drain();
});

test("start/stop loop survives scan errors", async () => {
  let n = 0;
  const f = fake({ blockNumber: async () => { if (n++ < 2) throw new Error("down"); return 100n; }, logs: [ev(9, 99n)] });
  const w = new ChallengeWatcher(f, { ...cfg(f), sleep: async () => new Promise((r) => setTimeout(r, 1)) });
  w.start();
  for (let i = 0; i < 200 && w.outcomes.size === 0; i++) await new Promise((r) => setTimeout(r, 5));
  await w.stop();
  assert.equal([...w.outcomes.values()][0], "rebutted");
});

test("MED-01: concurrent challenges serialize sendProve() transactions to avoid EOA nonce collisions", async () => {
  let inFlight = 0;
  let maxInFlight = 0;
  const f = fake({
    logs: [ev(10, 95n), ev(11, 96n), ev(12, 97n)],
    sendProve: async () => {
      inFlight++;
      maxInFlight = Math.max(maxInFlight, inFlight);
      await new Promise((r) => setTimeout(r, 15));
      inFlight--;
      return ("0x" + "ab".repeat(32)) as Hex;
    },
  });
  const w = new ChallengeWatcher(f, cfg(f, { lookbackBlocks: 10n }));
  assert.equal((await w.scanOnce()).length, 3);
  const out = await w.drain();
  assert.deepEqual([...out.values()], ["rebutted", "rebutted", "rebutted"]);
  assert.equal(maxInFlight, 1, "sendProve must run single-flight across concurrent challenges");
});
