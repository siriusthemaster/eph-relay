/**
 * C-221: dual finish (private relayer or own wallet) for stealth withdrawals and sweeps, the zero phantom pending row
 * rule, and reload persistence of the seen and claimed set (z0r0z/tacit pattern 3). Deterministic: no timers inside
 * the module under test, injected clocks, local stub relay server only.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RANK, StatusLine, type FlowKind, type RecoveryProbe } from "../src/statusLine.js";
import { DualFinish, type RelayAnswer, type SnapshotStore } from "../src/dualFinish.js";
import { RelayServer, DEFAULTS, type RelayerLike } from "../src/server.js";
import type { RelayRequest } from "../src/relayer.js";

const HERE = dirname(fileURLToPath(import.meta.url));
const KINDS: FlowKind[] = ["withdraw", "sweep"];
const TX = (n: number) => `0x${n.toString(16).padStart(64, "0")}`;
const ID = (n: number) => `0x${(0xd000 + n).toString(16).padStart(64, "0")}`;

async function noTimers<T>(fn: () => Promise<T> | T): Promise<T> {
  const g = globalThis as unknown as Record<string, unknown>;
  const saved = { setTimeout: g.setTimeout, setInterval: g.setInterval, setImmediate: g.setImmediate };
  for (const k of Object.keys(saved)) g[k] = () => { throw new Error(`${k} called: dual finish must not use timers`); };
  try {
    return await fn();
  } finally {
    Object.assign(g, saved);
  }
}

const strictlyIncreasing = (d: DualFinish, id: string) => {
  const r = d.line.get(id)!.history.map((h) => RANK[h.state]);
  return r.every((x, i) => i === 0 || x > r[i - 1]!);
};
const states = (d: DualFinish, id: string) => d.line.get(id)!.history.map((h) => h.state);

/** A Web Storage stand-in with the same getItem and setItem shape as window.localStorage. */
class FakeLocalStorage {
  private m = new Map<string, string>();
  getItem(k: string): string | null { return this.m.get(k) ?? null; }
  setItem(k: string, v: string): void { this.m.set(k, String(v)); }
  get length(): number { return this.m.size; }
}
const adapt = (ls: FakeLocalStorage): SnapshotStore => ({ get: (k) => ls.getItem(k), set: (k, v) => ls.setItem(k, v) });

const timeoutError = () => Object.assign(new Error("The operation was aborted due to timeout"), { name: "TimeoutError" });
const failures: { name: string; post: () => Promise<RelayAnswer>; reason: string }[] = [
  { name: "unreachable", post: async () => { throw new TypeError("fetch failed"); }, reason: "unavailable" },
  { name: "timed out", post: async () => { throw timeoutError(); }, reason: "timeout" },
  { name: "rejected 422", post: async () => ({ status: 422, body: { error: "fee below policy" } }), reason: "rejected" },
  { name: "rejected 400", post: async () => ({ status: 400, body: { error: "bad signature" } }), reason: "rejected" },
  { name: "server error 500", post: async () => ({ status: 500, body: { error: "internal" } }), reason: "unavailable" },
  { name: "502 retryable, no tx", post: async () => ({ status: 502, body: { retryable: true } }), reason: "retryable" },
  { name: "busy 409", post: async () => ({ status: 409, body: { error: "duplicate" } }), reason: "transient" },
  { name: "rate limit 429", post: async () => ({ status: 429, body: {} }), reason: "transient" },
  { name: "dry run", post: async () => ({ status: 200, body: { dryRun: true } }), reason: "dry_run" },
];

for (const kind of KINDS) {
  for (const f of failures) {
    test(`${kind}: relay ${f.name} leaves zero phantom pending rows and the own-wallet fallback offered`, () => noTimers(async () => {
      const d = new DualFinish(new StatusLine(120));
      const id = ID(1);
      d.track(kind, id, 1);
      const r = await d.viaRelay(id, 2, f.post);
      assert.equal(r.ok, false);
      assert.equal(!r.ok && r.reason, f.reason);
      assert.deepEqual(d.phantoms(), []);
      assert.deepEqual(d.pending(), [], "no pending row at all");
      assert.equal(d.line.get(id)!.state, "seen", "the row is back to (never left) a retryable state");
      assert.deepEqual(states(d, id), ["seen"], "no step was taken, so no step back was needed");
      assert.equal(d.attempting(id), false);
      assert.deepEqual(!r.ok && r.offered, { relay: true, wallet: true, relayHealthy: d.relayHealthy });
      // The fallback works: the user's own wallet finishes the row.
      const w = await d.viaWallet(id, 3, async () => TX(9), async () => "success");
      assert.equal(w.ok, true);
      assert.deepEqual(states(d, id), ["seen", "submitted", "included", "done"]);
      assert.deepEqual(d.options(id), { relay: false, wallet: false, relayHealthy: d.relayHealthy });
    }));
  }

  test(`${kind}: relay finish, confirmed`, () => noTimers(async () => {
    const claimed: unknown[] = [];
    const d = new DualFinish(new StatusLine(120), { onClaimed: (c) => claimed.push(c) });
    d.track(kind, ID(2), 1);
    const r = await d.viaRelay(ID(2), 2, async () => ({ status: 200, body: { txHash: TX(1), confirmed: true } }));
    assert.deepEqual(r, { ok: true, via: "relay", state: "done", txHash: TX(1) });
    assert.deepEqual(states(d, ID(2)), ["seen", "submitted", "included", "done"]);
    assert.deepEqual(claimed, [{ id: ID(2), kind, txHash: TX(1), via: "relay" }]);
    assert.equal(d.relayHealthy, true);
  }));

  test(`${kind}: own-wallet finish when the user rejects first, then signs`, () => noTimers(async () => {
    const d = new DualFinish(new StatusLine(120));
    d.track(kind, ID(3), 1);
    const no = await d.viaWallet(ID(3), 2, async () => { throw Object.assign(new Error("User rejected the request"), { code: 4001 }); });
    assert.equal(!no.ok && no.reason, "wallet_rejected");
    assert.deepEqual(d.phantoms(), []);
    assert.deepEqual(d.pending(), []);
    assert.deepEqual(d.options(ID(3)), { relay: true, wallet: true, relayHealthy: null });
    const ok = await d.viaWallet(ID(3), 3, async () => TX(2), async () => "success");
    assert.equal(ok.ok && ok.via, "wallet");
    assert.equal(d.line.get(ID(3))!.state, "done");
  }));

  test(`${kind}: relay 202 pending, tx dropped, row turns retryable and the own wallet finishes it`, () => noTimers(async () => {
    const d = new DualFinish(new StatusLine(120));
    const id = ID(4);
    d.track(kind, id, 1);
    const r = await d.viaRelay(id, 2, async () => ({ status: 202, body: { txHash: TX(3), pending: true } }));
    assert.equal(r.ok && r.state, "stuck");
    assert.deepEqual(d.phantoms(), [], "a pending row with a real tx is not a phantom");
    assert.deepEqual(d.options(id), { relay: false, wallet: false, relayHealthy: true }, "tx may still land: no double send");
    const probe: RecoveryProbe = { executed: async () => false, tx: async () => "missing" };
    await d.reconcile(10, probe);
    assert.equal(d.line.get(id)!.retryable, true);
    assert.deepEqual(d.options(id), { relay: true, wallet: true, relayHealthy: true });
    const w = await d.viaWallet(id, 11, async () => TX(4), async () => "success");
    assert.equal(w.ok, true);
    assert.deepEqual(states(d, id), ["seen", "submitted", "stuck", "included", "done"]);
    assert.deepEqual(d.line.get(id)!.txHashes, [TX(3), TX(4)]);
    assert.ok(strictlyIncreasing(d, id));
  }));

  test(`${kind}: own-wallet tx reverts, row is retryable, relay finishes it`, () => noTimers(async () => {
    const d = new DualFinish(new StatusLine(120));
    const id = ID(5);
    d.track(kind, id, 1);
    const w = await d.viaWallet(id, 2, async () => TX(5), async () => "reverted");
    assert.equal(!w.ok && w.reason, "reverted");
    assert.equal(d.line.get(id)!.state, "stuck");
    assert.deepEqual(d.options(id), { relay: true, wallet: true, relayHealthy: null });
    const r = await d.viaRelay(id, 3, async () => ({ status: 200, body: { txHash: TX(6), confirmed: true } }));
    assert.equal(r.ok && r.state, "done");
    assert.ok(strictlyIncreasing(d, id));
  }));
}

test("relay timed out but its tx landed: reconcile on the next block marks the seen row done, never a phantom", () => noTimers(async () => {
  const claimed: unknown[] = [];
  const d = new DualFinish(new StatusLine(120), { onClaimed: (c) => claimed.push(c) });
  d.track("sweep", ID(6), 1);
  await d.viaRelay(ID(6), 2, async () => { throw timeoutError(); });
  assert.deepEqual(d.pending(), []);
  await d.reconcile(3, { executed: async (id) => id === ID(6), tx: async () => "missing" });
  assert.deepEqual(states(d, ID(6)), ["seen", "done"]);
  assert.deepEqual(claimed, [{ id: ID(6), kind: "sweep", txHash: null, via: null }]);
}));

test("an attempt in flight blocks a second finish (no double send) and is not a row state", () => noTimers(async () => {
  const d = new DualFinish(new StatusLine(120));
  d.track("withdraw", ID(7), 1);
  let release!: (a: RelayAnswer) => void;
  const p = d.viaRelay(ID(7), 2, () => new Promise<RelayAnswer>((r) => { release = r; }));
  assert.equal(d.attempting(ID(7)), true);
  assert.deepEqual(d.pending(), [], "in flight is not pending");
  const second = await d.viaWallet(ID(7), 2, async () => TX(1));
  assert.equal(!second.ok && second.reason, "busy");
  release({ status: 422, body: {} });
  await p;
  assert.deepEqual(d.options(ID(7)), { relay: true, wallet: true, relayHealthy: null });
}));

test("seeded random mix of relay and wallet outcomes: never a phantom, never a backward step", () => noTimers(async () => {
  let a = 221;
  const rnd = () => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
  const d = new DualFinish(new StatusLine(5));
  const chainTx = new Map<string, "success" | "reverted" | "pending" | "missing">();
  const executed = new Set<string>();
  let n = 0;
  for (let i = 0; i < 16; i++) d.track(KINDS[i % 2]!, ID(100 + i), 0);
  for (let step = 1; step <= 3000; step++) {
    const id = ID(100 + Math.floor(rnd() * 16));
    const x = rnd();
    if (x < 0.35) {
      const f = failures[Math.floor(rnd() * failures.length)]!;
      const ok = rnd() < 0.3;
      const h = TX(++n);
      await d.viaRelay(id, step, ok ? async () => { chainTx.set(h, "pending"); return { status: rnd() < 0.5 ? 200 : 202, body: { txHash: h, pending: true } }; } : f.post);
    } else if (x < 0.6) {
      const h = TX(++n);
      await d.viaWallet(id, step, async () => { if (rnd() < 0.3) throw new Error("rejected"); chainTx.set(h, "pending"); return h; }, async () => (rnd() < 0.3 ? "reverted" : "pending"));
    } else if (x < 0.8) {
      for (const [h, s] of chainTx) if (s === "pending" && rnd() < 0.3) chainTx.set(h, rnd() < 0.5 ? "missing" : "reverted");
    } else {
      if (rnd() < 0.1) executed.add(id);
      await d.reconcile(step, { executed: async (k) => executed.has(k), tx: async (h) => chainTx.get(h) ?? "missing" });
    }
    assert.deepEqual(d.phantoms(), [], `phantom at step ${step}`);
  }
  for (const e of d.line.entries()) assert.ok(strictlyIncreasing(d, e.id), e.id);
}));

// ------------------------------------------------------------------ reload persistence

test("reload: seen and claimed rows round-trip through localStorage, same set, no duplicates", () => noTimers(async () => {
  const ls = new FakeLocalStorage();
  const store = adapt(ls);
  const KEY = "eph-relay:dual-finish:v1:0xabc";
  const before = new DualFinish(new StatusLine(120));
  before.track("withdraw", ID(10), 1);
  before.track("sweep", ID(11), 1);
  before.track("sweep", ID(12), 1);
  before.track("withdraw", ID(13), 1);
  await before.viaRelay(ID(10), 2, async () => ({ status: 200, body: { txHash: TX(10), confirmed: true } }));
  await before.viaWallet(ID(11), 2, async () => TX(11), async () => "success");
  await before.viaRelay(ID(12), 2, async () => ({ status: 202, body: { txHash: TX(12), pending: true } }));
  await before.viaRelay(ID(13), 2, async () => { throw timeoutError(); });
  await before.saveTo(store, KEY);
  assert.equal(ls.length, 1);

  const raw = ls.getItem(KEY)!;
  assert.ok(!/privateKey|signature|stealthSig/i.test(raw), "only public data is stored");

  // Page reload: a fresh line, restored twice (for example two tabs or a double init), plus a stored duplicate.
  const parsed = JSON.parse(raw);
  parsed.seen.push(parsed.seen[0]);
  parsed.claimed.push(parsed.claimed[0]);
  ls.setItem(KEY, JSON.stringify(parsed));
  const after = new DualFinish(new StatusLine(120));
  await after.loadFrom(store, KEY, 100);
  await after.loadFrom(store, KEY, 101);

  const snapA = before.snapshot();
  const snapB = after.snapshot();
  assert.deepEqual(snapB, snapA, "same seen and claimed set after reload");
  assert.equal(after.line.entries().length, 4, "no duplicate rows");
  assert.deepEqual(snapB.claimed.map((c) => [c.id, c.via]), [[ID(10), "relay"], [ID(11), "wallet"]]);
  assert.deepEqual(snapB.seen.map((s) => s.id), [ID(12), ID(13)]);
  assert.deepEqual(after.phantoms(), [], "the restored pending row carries its tx");
  assert.deepEqual(after.options(ID(13)), { relay: true, wallet: true, relayHealthy: null }, "timed-out row is still finishable after reload");
  assert.deepEqual(after.options(ID(10)), { relay: false, wallet: false, relayHealthy: null }, "claimed rows are not offered again");

  // Save and load again: a stable fixed point.
  await after.saveTo(store, KEY);
  const again = new DualFinish(new StatusLine(120));
  await again.loadFrom(store, KEY, 200);
  assert.deepEqual(again.snapshot(), snapA);
  // A restored claimed row does not fire onClaimed again on reconcile.
  const fired: unknown[] = [];
  const hooked = new DualFinish(new StatusLine(120), { onClaimed: (c) => fired.push(c) });
  await hooked.loadFrom(store, KEY, 300);
  await hooked.reconcile(301, { executed: async (id) => id === ID(12), tx: async () => "success" });
  assert.deepEqual(fired.map((c) => (c as { id: string }).id), [ID(12)]);
}));

test("reload: a missing or foreign value loads nothing", async () => {
  const ls = new FakeLocalStorage();
  const d = new DualFinish(new StatusLine(1));
  await d.loadFrom(adapt(ls), "k", 0);
  ls.setItem("k", JSON.stringify({ v: 9, seen: [{ id: "x" }] }));
  await d.loadFrom(adapt(ls), "k", 0);
  assert.equal(d.line.entries().length, 0);
});

test("source scan: no timer, interval or cron in the dual finish module", () => {
  const code = readFileSync(join(HERE, "../src/dualFinish.ts"), "utf8").replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "");
  for (const bad of ["setTimeout", "setInterval", "setImmediate", "node:timers", "cron"]) assert.ok(!code.includes(bad), `uses ${bad}`);
});

// ------------------------------------------------------------------ against the real relay server (stub chain)

const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;
const H32 = `0x${"11".repeat(32)}`;
const NOW = 1_800_000_000_000;
const reqBody = (nonce: string, mode = 0) => ({
  withdrawal: { stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce, notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0" },
  stealthSig: `0x${"22".repeat(65)}`,
  pull: { mode, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});
const digestOf = (nonce: bigint) => `0x${nonce.toString(16).padStart(64, "0")}` as Hex;

function rejectingRelayer(): RelayerLike {
  return {
    address: A(0xabc), chainId: 1,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => { throw new Error("execution reverted: BadSignature"); },
    submit: async () => { throw new Error("must not submit"); },
    receipt: async () => ({ receipt: { relayer: A(0xabc), withdrawal: H32 as Hex, relayBy: 1n }, signature: "0x1234" as Hex }),
    digest: (w) => digestOf(w.nonce),
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async () => { throw new Error("must not confirm"); },
    executed: async () => false,
    txState: async () => "missing",
  };
}

const postTo = (u: string, b: unknown) => async (): Promise<RelayAnswer> => {
  const r = await fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });
  return { status: r.status, body: (await r.json()) as RelayAnswer["body"] };
};

test("real RelayServer: a refused withdraw and sweep leave zero phantom rows on both lines; then the relay is down and the wallet finishes", async () => {
  let t = NOW;
  const serverLine = new StatusLine(120);
  const srv = new RelayServer(rejectingRelayer(), { ...DEFAULTS, dryRun: false }, () => (t += 1000), undefined, serverLine);
  const server = await srv.listen(0);
  const u = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const d = new DualFinish(new StatusLine(120));
  try {
    for (const [nonce, mode, kind] of [[1n, 0, "withdraw"], [2n, 2, "sweep"]] as const) {
      d.track(kind, digestOf(nonce), 1);
      const r = await d.viaRelay(digestOf(nonce), 2, postTo(u, reqBody(String(nonce), mode)));
      assert.equal(r.ok, false, JSON.stringify(r));
      assert.ok(!r.ok && (r.reason === "rejected" || r.reason === "unavailable" || r.reason === "retryable"), JSON.stringify(r));
      assert.ok(!r.ok && r.offered.wallet);
    }
    assert.deepEqual(d.phantoms(), []);
    assert.deepEqual(d.pending(), []);
    const c = serverLine.counts();
    assert.equal(c.requested + c.submitted + c.stuck + c.included, 0, `server line holds no pending row: ${JSON.stringify(c)}`);
  } finally {
    await srv.close();
  }
  // Relay gone: fetch to the closed port fails, the wallet path is still offered and finishes.
  const r = await d.viaRelay(digestOf(1n), 3, postTo(u, reqBody("1")));
  assert.equal(!r.ok && r.reason, "unavailable");
  assert.equal(d.relayHealthy, false);
  assert.deepEqual(d.options(digestOf(1n)), { relay: true, wallet: true, relayHealthy: false });
  const w = await d.viaWallet(digestOf(1n), 4, async () => TX(77), async () => "success");
  assert.equal(w.ok && w.state, "done");
  assert.deepEqual(d.phantoms(), []);
});
