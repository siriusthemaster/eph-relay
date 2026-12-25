/**
 * C-217: forward-only status line (z0r0z/tacit rule) for relay, withdraw and sweep flows, and event-driven stuck-relay
 * recovery. Deterministic: fixed seed, injected clocks, no network, and the global timers throw while these run.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RANK, StatusLine, applyRelayAnswer, type FlowKind, type FlowState, type RecoveryProbe } from "../src/statusLine.js";
import { RelayServer, DEFAULTS, type RelayerLike, type RelayOutcome } from "../src/server.js";
import type { RelayRequest } from "../src/relayer.js";

const HERE = dirname(fileURLToPath(import.meta.url));
const KINDS: FlowKind[] = ["relay", "withdraw", "sweep"];
const STATES: FlowState[] = ["seen", "requested", "submitted", "stuck", "included", "done", "failed"];

/** Runs `fn` with setTimeout, setInterval and setImmediate replaced by functions that fail the test. */
async function noTimers<T>(fn: () => Promise<T> | T): Promise<T> {
  const g = globalThis as unknown as Record<string, unknown>;
  const saved = { setTimeout: g.setTimeout, setInterval: g.setInterval, setImmediate: g.setImmediate };
  for (const k of Object.keys(saved)) g[k] = () => { throw new Error(`${k} called: the status line must not use timers`); };
  try {
    return await fn();
  } finally {
    Object.assign(g, saved);
  }
}

/** mulberry32: small seeded PRNG, so the random walk is the same on every run. */
function rng(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const ranks = (s: StatusLine, id: string) => s.get(id)!.history.map((h) => RANK[h.state]);
const strictlyIncreasing = (xs: number[]) => xs.every((x, i) => i === 0 || x > xs[i - 1]!);

test("forward only: lower or equal ranks and anything after a terminal state are refused", () => noTimers(() => {
  for (const kind of KINDS) {
    const s = new StatusLine(100);
    assert.equal(s.begin(kind, "a", 0), true);
    assert.equal(s.begin(kind, "a", 1), false, "second begin changes nothing");
    assert.equal(s.advance("a", "requested", 1), "applied");
    assert.equal(s.advance("a", "requested", 2), "same");
    assert.equal(s.advance("a", "included", 3), "applied", "skipping forward is allowed");
    for (const back of ["seen", "requested", "submitted", "stuck"] as FlowState[]) assert.equal(s.advance("a", back, 4), "regression", `${kind}: included -> ${back}`);
    assert.equal(s.advance("a", "done", 5), "applied");
    for (const any of STATES.filter((x) => x !== "done")) assert.equal(s.advance("a", any, 6), "terminal", `${kind}: done -> ${any}`);
    assert.equal(s.advance("a", "done", 7), "same");
    assert.deepEqual(s.get("a")!.history.map((h) => h.state), ["seen", "requested", "included", "done"]);

    s.begin(kind, "b", 0);
    s.advance("b", "failed", 1);
    assert.equal(s.advance("b", "done", 2), "terminal", "failed and done do not replace each other");
    assert.equal(s.advance("nope", "done", 2), "unknown");
  }
}));

test("stuck ranks after submitted: a late submitted is refused, a retry only attaches its hash, inclusion still moves forward", () => noTimers(() => {
  const s = new StatusLine(10);
  s.begin("relay", "x", 0);
  s.advance("x", "requested", 0);
  assert.equal(s.submitted("x", "0xaa", 1), "applied");
  s.onReceiptTimeout("x", 2);
  assert.equal(s.get("x")!.state, "stuck");
  assert.equal(s.submitted("x", "0xbb", 3), "regression", "a retry tx does not move the line back to submitted");
  assert.equal(s.get("x")!.state, "stuck");
  assert.deepEqual(s.get("x")!.txHashes, ["0xaa", "0xbb"]);
  assert.equal(s.advance("x", "included", 4), "applied");
  assert.equal(s.advance("x", "done", 4), "applied");
  assert.ok(strictlyIncreasing(ranks(s, "x")));
}));

test("seeded random walk (5000 events, seed 217): no entry ever ranks lower than before, every history is strictly increasing", () => noTimers(async () => {
  const r = rng(217);
  const s = new StatusLine(25);
  const ids = Array.from({ length: 24 }, (_, i) => `id${i}`);
  ids.forEach((id, i) => s.begin(KINDS[i % 3]!, id, 0));
  const probe: RecoveryProbe = {
    executed: async () => r() < 0.3,
    tx: async () => (["success", "reverted", "pending", "missing"] as const)[Math.floor(r() * 4)]!,
  };
  let at = 0;
  for (let n = 0; n < 5000; n++) {
    at += Math.floor(r() * 7);
    const before = new Map(s.entries().map((e) => [e.id, RANK[e.state]]));
    const id = ids[Math.floor(r() * ids.length)]!;
    const pick = r();
    if (pick < 0.45) s.advance(id, STATES[Math.floor(r() * STATES.length)]!, at);
    else if (pick < 0.55) s.submitted(id, `0x${n.toString(16)}`, at);
    else if (pick < 0.65) s.onRequest(at);
    else if (pick < 0.72) s.onReceiptTimeout(id, at);
    else if (pick < 0.8) s.onHealthRead(r() < 0.7, at);
    else if (pick < 0.9) s.onBlock(at);
    else await s.recover(at, probe);
    for (const e of s.entries()) assert.ok(RANK[e.state] >= before.get(e.id)!, `event ${n}: ${e.id} went back to ${e.state}`);
  }
  for (const id of ids) assert.ok(strictlyIncreasing(ranks(s, id)), `${id}: ${s.get(id)!.history.map((h) => h.state).join(",")}`);
  // The walk reached every state at least once, so the property was tested on all of them.
  const reached = new Set(s.entries().flatMap((e) => e.history.map((h) => h.state)));
  for (const st of STATES) assert.ok(reached.has(st), `state ${st} never reached`);
}));

test("stuck detection runs on each existing event, once, and respects the threshold", () => noTimers(() => {
  type Ev = "request" | "receipt_timeout" | "health" | "block";
  const fire = (s: StatusLine, ev: Ev, at: number) =>
    ev === "request" ? s.onRequest(at) : ev === "receipt_timeout" ? s.onReceiptTimeout("other", at) : ev === "health" ? s.onHealthRead(true, at) : s.onBlock(at);
  for (const ev of ["request", "receipt_timeout", "health", "block"] as Ev[]) {
    const s = new StatusLine(100);
    s.begin("relay", "old", 0); s.advance("old", "requested", 0); s.submitted("old", "0x01", 0);
    s.begin("sweep", "fresh", 0); s.advance("fresh", "requested", 950);
    s.begin("withdraw", "landed", 0); s.advance("landed", "included", 10);
    assert.deepEqual(fire(s, ev, 99).map((e) => e.id), [], `${ev}: below threshold nothing is stuck`);
    assert.deepEqual(fire(s, ev, 1000).map((e) => e.id), ["old"], `${ev}: only the old waiting item`);
    assert.equal(s.get("old")!.history.at(-1)!.source, ev);
    assert.equal(s.get("fresh")!.state, "requested");
    assert.equal(s.get("landed")!.state, "included");
    assert.deepEqual(fire(s, ev, 1001).map((e) => e.id), [], `${ev}: reported once`);
    assert.equal(s.advance("old", "included", 1002), "applied", "inclusion after stuck still moves forward");
  }
  // Immediate cases: a receipt timeout marks its own item at once; an unhealthy read marks every waiting item.
  const s = new StatusLine(1_000_000);
  s.begin("relay", "a", 0); s.advance("a", "submitted", 0);
  s.begin("sweep", "b", 0); s.advance("b", "requested", 0);
  s.begin("withdraw", "c", 0); s.advance("c", "done", 0);
  assert.deepEqual(s.onReceiptTimeout("a", 1).map((e) => e.id), ["a"]);
  assert.deepEqual(s.onHealthRead(false, 2).map((e) => e.id), ["b"]);
  assert.equal(s.get("c")!.state, "done");
}));

test("recovery on an event: executed -> done, pending -> unchanged, dropped -> retryable, retry lands -> done", () => noTimers(async () => {
  const chain = { executed: new Set<string>(), tx: new Map<string, "success" | "reverted" | "pending" | "missing">() };
  const probe: RecoveryProbe = { executed: async (id) => chain.executed.has(id), tx: async (h) => chain.tx.get(h) ?? "missing" };
  const s = new StatusLine(60);
  for (const [kind, id] of [["relay", "r"], ["withdraw", "w"], ["sweep", "s"]] as const) {
    s.begin(kind, id, 0); s.advance(id, "requested", 0); s.submitted(id, `0x${id}1`, 0);
  }
  chain.tx.set("0xr1", "pending"); chain.tx.set("0xw1", "pending"); // 0xs1 was dropped
  s.onReceiptTimeout("r", 5); s.onReceiptTimeout("w", 5); s.onReceiptTimeout("s", 5);

  let out = await s.recover(10, probe);
  assert.deepEqual(out.map((x) => `${x.id}:${x.action}`), ["r:pending", "w:pending", "s:retryable"]);
  assert.equal(s.get("s")!.retryable, true);
  assert.match(s.line(), /sweep:s stuck \(retryable\)/);

  chain.executed.add("r"); // mined in the next block
  chain.tx.set("0xw1", "reverted"); // mined but reverted: the withdrawal is still open
  out = await s.recover(20, probe);
  assert.deepEqual(out.map((x) => `${x.id}:${x.action}`), ["r:done", "w:reverted", "s:retryable"]);
  assert.equal(s.get("r")!.state, "done");
  assert.equal(s.get("w")!.retryable, true);

  // Retry of the dropped sweep: the hash is attached, the line stays stuck, and recovery moves it forward once it ran.
  assert.equal(s.submitted("s", "0xs2", 30), "regression");
  assert.equal(s.get("s")!.retryable, false);
  chain.tx.set("0xs2", "pending");
  assert.deepEqual((await s.recover(31, probe)).map((x) => `${x.id}:${x.action}`), ["w:reverted", "s:pending"]);
  chain.executed.add("s");
  await s.recover(40, probe);
  assert.equal(s.get("s")!.state, "done");
  assert.deepEqual(s.get("s")!.history.map((h) => h.state), ["seen", "requested", "submitted", "stuck", "included", "done"]);
  assert.deepEqual(s.get("s")!.txHashes, ["0xs1", "0xs2"]);
  for (const id of ["r", "w", "s"]) assert.ok(strictlyIncreasing(ranks(s, id)));
  assert.deepEqual(s.counts(), { seen: 0, requested: 0, submitted: 0, stuck: 1, included: 0, done: 2, failed: 0 });
}));

test("wallet side: relay answers map onto the withdraw line without going back", () => noTimers(() => {
  const s = new StatusLine(1000);
  const mk = (id: string) => (s.begin("withdraw", id, 0), s.advance(id, "requested", 0), id);
  applyRelayAnswer(s, mk("ok"), 200, { txHash: "0x1", confirmed: true }, 1);
  assert.equal(s.get("ok")!.state, "done");
  applyRelayAnswer(s, mk("pend"), 202, { txHash: "0x2", pending: true }, 1);
  assert.equal(s.get("pend")!.state, "stuck");
  applyRelayAnswer(s, "pend", 409, {}, 2);
  assert.equal(s.get("pend")!.state, "stuck", "a duplicate answer on a retry says nothing about the item");
  applyRelayAnswer(s, "pend", 200, { txHash: "0x3", confirmed: true }, 3);
  assert.equal(s.get("pend")!.state, "done");
  assert.deepEqual(s.get("pend")!.txHashes, ["0x2", "0x3"]);
  applyRelayAnswer(s, mk("sent"), 200, { txHash: "0x4" }, 1);
  assert.equal(s.get("sent")!.state, "submitted");
  applyRelayAnswer(s, mk("retry"), 502, { txHash: "0x5", retryable: true }, 1);
  assert.equal(s.get("retry")!.state, "submitted");
  applyRelayAnswer(s, mk("bad"), 422, {}, 1);
  assert.equal(s.get("bad")!.state, "failed");
  applyRelayAnswer(s, mk("dry"), 200, { dryRun: true }, 1);
  assert.equal(s.get("dry")!.state, "requested");
}));

test("source scan: no timer, interval or cron in the status line module or the relay server", () => {
  for (const f of ["../src/statusLine.ts", "../src/server.ts"]) {
    const code = readFileSync(join(HERE, f), "utf8").replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "");
    for (const bad of ["setTimeout", "setInterval", "setImmediate", "node:timers", "cron"]) assert.ok(!code.includes(bad), `${f} uses ${bad}`);
  }
});

// ------------------------------------------------------------------ relay server wiring (stub relayer, no network)

const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;
const H32 = `0x${"11".repeat(32)}`;
const NOW = 1_800_000_000_000;
const body = (nonce: string, mode = 0) => ({
  withdrawal: { stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce, notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0" },
  stealthSig: `0x${"22".repeat(65)}`,
  pull: { mode, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});
const digestOf = (nonce: bigint) => `0x${nonce.toString(16).padStart(64, "0")}` as Hex;

type Chain = { executed: Set<string>; tx: Map<string, "success" | "reverted" | "pending" | "missing">; confirm: "ok" | "timeout"; sent: number };
function stub(c: Chain): RelayerLike {
  return {
    address: A(0xabc), chainId: 1,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => {},
    submit: async () => {
      const h = `0x${(++c.sent).toString(16).padStart(64, "0")}` as Hex;
      c.tx.set(h, "pending");
      return h;
    },
    receipt: async () => ({ receipt: { relayer: A(0xabc), withdrawal: H32 as Hex, relayBy: 1n }, signature: "0x1234" as Hex }),
    digest: (w) => digestOf(w.nonce),
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async (h: Hex, q: RelayRequest): Promise<RelayOutcome> => {
      if (c.confirm === "timeout") throw new Error("WaitForTransactionReceiptTimeoutError");
      c.tx.set(h, "success");
      c.executed.add(digestOf(q.withdrawal.nonce));
      return { status: "success", executed: true, feeReceived: (q.withdrawal.amount * 50n) / 10_000n };
    },
    executed: async (d) => c.executed.has(d),
    txState: async (h) => c.tx.get(h) ?? "missing",
  };
}

async function serve(c: Chain, fn: (u: string, s: StatusLine, srv: RelayServer) => Promise<void>, dryRun = false) {
  const line = new StatusLine(120);
  let t = NOW;
  const srv = new RelayServer(stub(c), { ...DEFAULTS, dryRun }, () => (t += 1000), undefined, line);
  const server = await srv.listen(0);
  try {
    await fn(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, line, srv);
  } finally {
    await srv.close();
  }
}
const post = (u: string, b: unknown) => fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });
const statusOf = async (u: string) => ((await (await fetch(`${u}/status`)).json()) as { statusLine: Record<FlowState, number> }).statusLine;
const states = (s: StatusLine, id: string) => s.get(id)!.history.map((h) => h.state);

test("server: confirmed relay and EIP-7702 sweep walk seen, requested, submitted, included, done", () => {
  const c: Chain = { executed: new Set(), tx: new Map(), confirm: "ok", sent: 0 };
  return serve(c, async (u, s) => {
    assert.equal((await post(u, body("1"))).status, 200);
    assert.equal((await post(u, body("2", 2))).status, 200);
    assert.equal(s.get(digestOf(1n))!.kind, "relay");
    assert.equal(s.get(digestOf(2n))!.kind, "sweep");
    for (const n of [1n, 2n]) assert.deepEqual(states(s, digestOf(n)), ["seen", "requested", "submitted", "included", "done"]);
    const counts = await statusOf(u);
    assert.equal(counts.done, 2);
    assert.ok(!JSON.stringify(counts).includes("0x"), "/status shows counts, never digests");
  });
});

test("server: receipt timeout -> stuck, duplicate blocked while pending, inclusion found on the next /status read", () => {
  const c: Chain = { executed: new Set(), tx: new Map(), confirm: "timeout", sent: 0 };
  return serve(c, async (u, s) => {
    const r = await post(u, body("7"));
    assert.equal(r.status, 202);
    const d = digestOf(7n);
    assert.equal(s.get(d)!.state, "stuck");
    assert.equal(s.get(d)!.history.at(-1)!.source, "receipt_timeout");
    assert.equal((await post(u, body("7"))).status, 409, "pending tx: the lock holds");
    assert.equal(c.sent, 1);
    // The tx is mined (an event the chain produces); the next status read recovers it. No timer involved.
    c.executed.add(d); c.tx.set("0x" + "1".padStart(64, "0"), "success");
    assert.equal((await statusOf(u)).done, 1);
    assert.deepEqual(states(s, d), ["seen", "requested", "submitted", "stuck", "included", "done"]);
    assert.equal((await post(u, body("7"))).status, 409, "done: still deduped");
  });
});

test("server: dropped relay is released on the next request and the retry finishes without a backward step", () => {
  const c: Chain = { executed: new Set(), tx: new Map(), confirm: "timeout", sent: 0 };
  return serve(c, async (u, s) => {
    assert.equal((await post(u, body("9"))).status, 202);
    const d = digestOf(9n);
    c.tx.delete(`0x${"1".padStart(64, "0")}`); // the node dropped it
    c.confirm = "ok";
    // One POST: recovery runs first on this request event, finds the tx missing and the withdrawal still open,
    // releases the dedupe lock, and the same request goes through.
    const r = await post(u, body("9"));
    assert.equal(r.status, 200, JSON.stringify(await r.clone().json()));
    assert.equal(c.sent, 2);
    assert.deepEqual(states(s, d), ["seen", "requested", "submitted", "stuck", "included", "done"]);
    assert.equal(s.get(d)!.txHashes.length, 2);
    assert.ok(strictlyIncreasing(ranks(s, d)));
  });
});

test("server: dry run tracks nothing", () => {
  const c: Chain = { executed: new Set(), tx: new Map(), confirm: "ok", sent: 0 };
  return serve(c, async (u, s) => {
    assert.equal((await post(u, body("3"))).status, 200);
    assert.equal(s.entries().length, 0);
  }, true);
});
