import { test } from "node:test";
import assert from "node:assert/strict";
import type { Hex } from "viem";
import { ChallengeWatcher, DEFAULT_WATCHER_CONFIG, revertName, type ChainOps, type ChallengeEvent } from "../src/watcher.js";
import { EMPTY_PULL, Mode, ZERO } from "../src/types.js";
import { DEADLINE, within } from "./support/deadline.js";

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
  assert.deepEqual(ranges.at(-1), [101n, 101n]);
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

test("start/stop loop survives scan errors", DEADLINE, async () => {
  let n = 0;
  const f = fake({ blockNumber: async () => { if (n++ < 2) throw new Error("down"); return 100n; }, logs: [ev(9, 99n)] });
  // setImmediate yields to the event loop without any wall-clock wait; the outcome is awaited as an event, bounded.
  const w = new ChallengeWatcher(f, { ...cfg(f), sleep: () => new Promise<void>((r) => setImmediate(r)) });
  w.start();
  try {
    const [, o] = await within(w.waitForOutcome(), 5_000, "the challenge outcome");
    assert.equal(o, "rebutted");
  } finally {
    await w.stop();
  }
});

test("event-driven: a new block wakes the scan loop, the poll timer never fires, stop() does not wait for it", DEADLINE, async () => {
  let head = 100n;
  const logs = [ev(20, 99n)];
  let emit!: (n: bigint) => void;
  let unsubscribed = 0;
  const f = fake({ blockNumber: async () => head, logs });
  f.onBlock = (cb) => { emit = cb; return () => void unsubscribed++; };
  const timers: number[] = [];
  // The fallback poll timer never resolves: anything the watcher sees after the first scan came from a block event.
  const w = new ChallengeWatcher(f, { ...cfg(f), pollMs: 4_000, sleep: (ms: number) => { timers.push(ms); return new Promise<void>(() => {}); } });
  w.start();
  try {
    assert.equal((await within(w.waitForOutcome(ChallengeWatcher.key(logs[0])), 5_000, "first outcome"))[1], "rebutted");
    const late = ev(21, 101n);
    logs.push(late);
    head = 101n;
    emit(101n);
    assert.equal((await within(w.waitForOutcome(ChallengeWatcher.key(late)), 5_000, "outcome after the block event"))[1], "rebutted");
    assert.ok(timers.every((ms) => ms === 4_000), "only the fallback poll timer was armed");
  } finally {
    await within(w.stop(), 5_000, "stop()"); // would hang if stop() waited for the never-resolving poll timer
  }
  assert.equal(unsubscribed, 1);
  assert.equal(f.sent.length, 2);
});

test("event-driven: a still-executable challenge is re-checked on the next block, not after pollMs", DEADLINE, async () => {
  let executable = true;
  const f = fake({ estimateProve: async () => { if (executable) throw revert("StillExecutable"); return 90_000n; } });
  const w = new ChallengeWatcher(f, { ...cfg(f), executeWhenExecutable: false, sleep: () => new Promise<void>(() => {}) });
  const p = w.handle(ev(22));
  await new Promise<void>((r) => setImmediate(r));
  assert.equal(f.sent.length, 0, "nothing sent while executable");
  executable = false;
  w.notifyBlock();
  assert.equal(await within(p, 5_000, "the rebuttal"), "rebutted");
  assert.equal(f.sent.length, 1);
});

test("waitForOutcome resolves at once for an outcome that already exists", async () => {
  const f = fake({ logs: [ev(23, 99n)] });
  const w = new ChallengeWatcher(f, cfg(f));
  await w.scanOnce();
  await w.drain();
  assert.equal((await w.waitForOutcome())[1], "rebutted");
  assert.equal((await w.waitForOutcome(ChallengeWatcher.key(ev(23, 99n))))[1], "rebutted");
});

test("a throwing outcome listener is logged and isolated: the job, drain(), other listeners and waitForOutcome still complete", DEADLINE, async () => {
  const f = fake({ logs: [ev(24, 99n)] });
  const logs: string[] = [];
  const w = new ChallengeWatcher(f, { ...cfg(f), log: (_l, msg) => void logs.push(msg) });
  w.onOutcome(() => { throw new Error("observer bug"); });
  const seen: string[] = [];
  w.onOutcome((_k, o) => void seen.push(o));
  const waited = w.waitForOutcome();
  await w.scanOnce();
  const outcomes = await within(w.drain(), 5_000, "drain()"); // would reject if the throw escaped into the job promise
  assert.equal([...outcomes.values()][0], "rebutted");
  assert.deepEqual(seen, ["rebutted"]);
  assert.equal((await within(waited, 5_000, "waitForOutcome"))[1], "rebutted");
  assert.ok(logs.includes("outcome listener threw"));
});

test("an async outcome listener that rejects is logged and isolated: no unhandled rejection, other listeners still run", DEADLINE, async () => {
  const unhandled: unknown[] = [];
  const onUnhandled = (e: unknown) => void unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  try {
    const f = fake({ logs: [ev(28, 99n)] });
    const logs: string[] = [];
    let logged!: () => void;
    const loggedP = new Promise<void>((r) => (logged = r));
    const w = new ChallengeWatcher(f, { ...cfg(f), log: (_l, msg) => { logs.push(msg); if (msg === "outcome listener threw") logged(); } });
    w.onOutcome(async () => { throw new Error("async observer bug"); });
    const seen: string[] = [];
    w.onOutcome((_k, o) => void seen.push(o));
    await w.scanOnce();
    const outcomes = await within(w.drain(), 5_000, "drain()");
    assert.equal([...outcomes.values()][0], "rebutted");
    assert.deepEqual(seen, ["rebutted"]);
    await within(loggedP, 5_000, "the async listener failure to be logged");
    await new Promise<void>((r) => setImmediate(r)); // give an escaped rejection the chance to be reported
    assert.deepEqual(unhandled, []);
  } finally {
    process.off("unhandledRejection", onUnhandled);
  }
});

test("listener failures with unprintable values (Object.create(null), hostile getters): logged, isolated, no unhandled rejection", DEADLINE, async () => {
  const unhandled: unknown[] = [];
  const onUnhandled = (e: unknown) => void unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  try {
    assert.throws(() => String(Object.create(null)), TypeError, "precondition: String() of a null-prototype object throws");
    const hostile = new Proxy({}, { get() { throw new Error("getter trap"); } });
    const f = fake({ logs: [ev(30, 99n)] });
    const errors: unknown[] = [];
    let asyncLogged = 0;
    let bothAsync!: () => void;
    const bothAsyncP = new Promise<void>((r) => (bothAsync = r));
    const w = new ChallengeWatcher(f, {
      ...cfg(f),
      log: (_l, msg, data) => {
        if (msg !== "outcome listener threw") return;
        errors.push(data?.error);
        if (++asyncLogged === 4) bothAsync();
      },
    });
    w.onOutcome(() => { throw Object.create(null); });
    w.onOutcome(() => { throw hostile; });
    w.onOutcome(() => Promise.reject(Object.create(null)));
    w.onOutcome(() => Promise.reject(hostile));
    const seen: string[] = [];
    w.onOutcome((_k, o) => void seen.push(o));
    await w.scanOnce();
    const outcomes = await within(w.drain(), 5_000, "drain()"); // would reject if a sync throw escaped emitOutcome
    assert.equal([...outcomes.values()][0], "rebutted");
    assert.deepEqual(seen, ["rebutted"], "the listener after the unprintable throws still ran");
    await within(bothAsyncP, 5_000, "all four listener failures to be logged");
    for (const e of errors) assert.equal(typeof e, "string");
    await new Promise<void>((r) => setImmediate(r));
    assert.deepEqual(unhandled, []);
  } finally {
    process.off("unhandledRejection", onUnhandled);
  }
});

test("a logger that throws while reporting a listener failure does not fail the job or leak a rejection", DEADLINE, async () => {
  const unhandled: unknown[] = [];
  const onUnhandled = (e: unknown) => void unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  try {
    const f = fake({ logs: [ev(31, 99n)] });
    let calls = 0;
    let reached!: () => void;
    const reachedP = new Promise<void>((r) => (reached = r));
    const w = new ChallengeWatcher(f, {
      ...cfg(f),
      log: (_l, msg) => {
        if (msg !== "outcome listener threw") return;
        if (++calls === 2) reached();
        throw new Error("logger down");
      },
    });
    w.onOutcome(() => { throw new Error("sync bug"); });
    w.onOutcome(async () => { throw new Error("async bug"); });
    await w.scanOnce();
    const outcomes = await within(w.drain(), 5_000, "drain()");
    assert.equal([...outcomes.values()][0], "rebutted");
    await within(reachedP, 5_000, "both failures to reach the logger");
    await new Promise<void>((r) => setImmediate(r));
    assert.deepEqual(unhandled, []);
  } finally {
    process.off("unhandledRejection", onUnhandled);
  }
});

test("onBlock that throws on subscribe: start() logs it and falls back to pollMs, the challenge is still answered", DEADLINE, async () => {
  const f = fake({ logs: [ev(29, 99n)] });
  f.onBlock = () => { throw new Error("ws refused"); };
  const logs: string[] = [];
  const w = new ChallengeWatcher(f, { ...cfg(f), log: (_l, msg) => void logs.push(msg), sleep: () => new Promise<void>((r) => setImmediate(r)) });
  assert.doesNotThrow(() => w.start());
  try {
    assert.equal((await within(w.waitForOutcome(), 5_000, "the outcome via polling"))[1], "rebutted");
  } finally {
    await within(w.stop(), 5_000, "stop()");
  }
  assert.ok(logs.includes("block subscription failed, polling every pollMs"));
});

test("unsubscribe that throws: stop() still wakes waiters, cancels timers and resolves", DEADLINE, async () => {
  const f = fake({ logs: [] });
  f.onBlock = () => () => { throw new Error("socket already closed"); };
  const logs: string[] = [];
  // Poll timer never resolves on its own: only stop()'s wake-up can end the loop.
  const w = new ChallengeWatcher(f, { ...cfg(f), log: (_l, msg) => void logs.push(msg), sleep: () => new Promise<void>(() => {}) });
  w.start();
  for (let i = 0; i < 20; i++) await new Promise<void>((r) => setImmediate(r));
  await within(w.stop(), 5_000, "stop() despite a throwing unsubscribe");
  assert.ok(logs.includes("block unsubscribe failed"));
});

test("event-driven: a block that lands while getLogs is in flight is not lost (rescan with no poll timer)", DEADLINE, async () => {
  let head = 100n;
  const logs = [ev(25, 99n)];
  let emit!: (n: bigint) => void;
  let releaseLogs: (() => void) | undefined;
  let scans = 0;
  const f = fake({ blockNumber: async () => head, logs });
  const base = f.challengedLogs;
  f.challengedLogs = async (from, to) => {
    scans++;
    if (scans === 1) {
      // Block 101 (carrying a new challenge) arrives while this first range is still being fetched.
      await new Promise<void>((r) => (releaseLogs = r));
    }
    return base(from, to);
  };
  f.onBlock = (cb) => { emit = cb; return () => {}; };
  const w = new ChallengeWatcher(f, { ...cfg(f), sleep: () => new Promise<void>(() => {}) }); // poll timer never fires
  w.start();
  try {
    while (!releaseLogs) await new Promise<void>((r) => setImmediate(r));
    const late = ev(26, 101n);
    logs.push(late);
    head = 101n;
    emit(101n); // no waiter is registered yet: the scan loop is inside challengedLogs
    releaseLogs();
    assert.equal((await within(w.waitForOutcome(ChallengeWatcher.key(late)), 5_000, "outcome for the block seen mid-scan"))[1], "rebutted");
  } finally {
    await within(w.stop(), 5_000, "stop()");
  }
  assert.equal(f.sent.length, 2);
});

test("event-driven: a block that lands while estimateProve is in flight wakes the re-check (no poll timer)", DEADLINE, async () => {
  let executable = true;
  let inEstimate: (() => void) | undefined;
  let releaseEstimate!: () => void;
  const gate = new Promise<void>((r) => (releaseEstimate = r));
  let calls = 0;
  const f = fake({
    estimateProve: async () => {
      const state = executable; // the node reads state at call time
      if (calls++ === 0) {
        inEstimate?.();
        await gate; // the block arrives while this call is pending
      }
      if (state) throw revert("StillExecutable");
      return 90_000n;
    },
  });
  const w = new ChallengeWatcher(f, { ...cfg(f), executeWhenExecutable: false, sleep: () => new Promise<void>(() => {}) });
  const entered = new Promise<void>((r) => (inEstimate = r));
  const p = w.handle(ev(27));
  await within(entered, 5_000, "estimateProve to start");
  w.notifyBlock(); // no waiter yet
  executable = false; // the block made it provable
  releaseEstimate(); // first estimate still answers StillExecutable (state read before the block)
  assert.equal(await within(p, 5_000, "the rebuttal"), "rebutted");
  assert.equal(calls, 2);
  assert.equal(f.sent.length, 1);
});

test("default sleep: superseded fallback timers are cleared on a block and on stop() (real timer handles)", DEADLINE, async () => {
  // Isolated accounting: only timers armed with this test's unique poll interval are tracked, so unrelated timers in
  // the process (other tests, node internals) cannot move the count. A tracked timer is live until it fires or is
  // cleared. The real setTimeout/clearTimeout still run, so the default sleep is exercised as shipped.
  const POLL = 60_017;
  const live = new Set<unknown>();
  const realSet = globalThis.setTimeout;
  const realClear = globalThis.clearTimeout;
  globalThis.setTimeout = ((fn: (...a: unknown[]) => void, ms?: number, ...rest: unknown[]) => {
    if (ms !== POLL) return realSet(fn, ms, ...rest);
    const h = realSet((...a: unknown[]) => { live.delete(h); fn(...a); }, ms, ...rest);
    live.add(h);
    return h;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((h?: Parameters<typeof clearTimeout>[0]) => { live.delete(h); realClear(h); }) as typeof clearTimeout;
  let w: ChallengeWatcher | undefined;
  try {
    let emit!: (n: bigint) => void;
    const f = fake({ logs: [] });
    f.onBlock = (cb) => { emit = cb; return () => {}; };
    // Default sleep (real setTimeout), long poll: without cancellation every block would leave one poll timer armed.
    w = new ChallengeWatcher(f, { log: () => {}, random: () => 0.5, pollMs: POLL });
    assert.equal(w.cfg.sleep, DEFAULT_WATCHER_CONFIG.sleep, "the shipped default sleep is under test");
    w.start();
    const settle = async () => { for (let i = 0; i < 20; i++) await new Promise<void>((r) => setImmediate(r)); };
    await settle();
    assert.equal(live.size, 1, "one fallback timer while idle");
    for (let i = 0; i < 5; i++) { emit(BigInt(101 + i)); await settle(); }
    assert.equal(live.size, 1, "each block cancels the previous fallback timer");
    await within(w.stop(), 5_000, "stop()");
    w = undefined;
    assert.equal(live.size, 0, "stop() leaves no timer armed");
  } finally {
    // Always stop the watcher, even after a failed assertion, so no loop keeps re-arming timers past this test.
    try { if (w) await within(w.stop(), 5_000, "stop() in cleanup"); } finally {
      globalThis.setTimeout = realSet;
      globalThis.clearTimeout = realClear;
      for (const h of live) realClear(h as Parameters<typeof clearTimeout>[0]);
    }
  }
});
