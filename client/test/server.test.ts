import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, type RelayerLike, type ServerConfig } from "../src/server.js";
import { BadRequest, parseRelayRequest } from "../src/schema.js";
import type { RelayRequest } from "../src/relayer.js";

const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;
const H32 = `0x${"11".repeat(32)}`;
const NOW = 1_800_000_000_000;

const body = (over: Record<string, unknown> = {}, w: Record<string, unknown> = {}) => ({
  withdrawal: {
    stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce: "7",
    notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0", ...w,
  },
  stealthSig: `0x${"22".repeat(65)}`,
  pull: { mode: 0, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
  ...over,
});

function stub(over: Partial<RelayerLike> = {}) {
  const calls = { submit: 0, simulate: 0, receipt: 0 };
  const r: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => void calls.simulate++,
    submit: async () => (calls.submit++, `0x${"ab".repeat(32)}` as Hex),
    receipt: async (_w, _n, pullHash) => (calls.receipt++, { receipt: { relayer: A(0xabc), withdrawal: H32 as Hex, relayBy: 1n, pullHash }, signature: "0x1234" as Hex }),
    digest: (w) => `0x${w.nonce.toString(16).padStart(64, "0")}` as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    ...over,
  };
  return { r, calls };
}

async function run(cfg: Partial<ServerConfig>, s = stub(), fn: (u: string, srv: RelayServer, s: ReturnType<typeof stub>) => Promise<void>) {
  const srv = new RelayServer(s.r, { ...DEFAULTS, dryRun: true, ...cfg }, () => NOW);
  const server = await srv.listen(0);
  try {
    await fn(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, srv, s);
  } finally {
    await srv.close();
  }
}
const post = (u: string, b: unknown, headers: Record<string, string> = {}) =>
  fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: typeof b === "string" ? b : JSON.stringify(b) });

test("health and status", () => run({}, stub(), async (u) => {
  const h = await (await fetch(`${u}/health`)).json() as any;
  assert.equal(h.ok, true); assert.equal(h.chainId, 31337); assert.equal(h.relayer, A(0xabc));
  assert.equal(h.contracts.forwarder, A(0xf)); assert.equal(typeof h.uptimeSec, "number");
  const s = await (await fetch(`${u}/status`)).json() as any;
  assert.equal(s.dryRun, true); assert.deepEqual(s.counters, { accepted: 0, submitted: 0, failed: 0, rejected: 0, rateLimited: 0, dryRun: 0, reverted: 0, feeShort: 0, unconfirmed: 0 });
  assert.equal(s.balanceWei, "1000000000000000000"); assert.equal(s.config.minFeeBps, "50");
  assert.equal((await fetch(`${u}/nope`)).status, 404);
  assert.equal((await fetch(`${u}/relay`)).status, 405);
}));

test("dry run: validates + simulates, never broadcasts", () => run({}, stub(), async (u, srv, s) => {
  const r = await post(u, body());
  assert.equal(r.status, 200);
  const j = await r.json() as any;
  assert.equal(j.ok, true); assert.equal(j.dryRun, true); assert.equal(j.fee, "5000"); assert.equal(j.gas, "300000");
  assert.equal(s.calls.simulate, 1); assert.equal(s.calls.submit, 0); assert.equal(s.calls.receipt, 0);
  assert.equal(srv.counters.accepted, 1); assert.equal(srv.counters.dryRun, 1);
}));

test("live: signs receipt, submits once, dedupes replays", () => run({ dryRun: false }, stub(), async (u, srv, s) => {
  const r = await post(u, body());
  const j = await r.json() as any;
  assert.equal(r.status, 200); assert.equal(j.dryRun, false); assert.equal(j.txHash, `0x${"ab".repeat(32)}`); assert.equal(j.receipt.relayBy, "1");
  assert.equal(s.calls.submit, 1);
  assert.equal((await post(u, body())).status, 409);
  assert.equal(s.calls.submit, 1);
  assert.equal(srv.counters.submitted, 1);
}));

test("live: submit failure -> 502, counted, retry allowed", () => run({ dryRun: false }, stub({ submit: async () => { throw new Error("nonce too low\nstack"); } }), async (u, srv) => {
  const r = await post(u, body());
  assert.equal(r.status, 502); assert.match(((await r.json()) as any).error, /nonce too low/);
  assert.equal(srv.counters.failed, 1);
  assert.equal((await post(u, body())).status, 502); // not 409: failed sends are not remembered
}));

test("rejections: schema, size, content-type, JSON", () => run({ maxBodyBytes: 2000 }, stub(), async (u, srv) => {
  assert.equal((await post(u, "{nope")).status, 400);
  assert.equal((await post(u, body({ extra: 1 }))).status, 400);
  assert.equal((await post(u, body({}, { amount: "-1" }))).status, 400);
  assert.equal((await post(u, body({}, { stealth: "0x12" }))).status, 400);
  assert.equal((await post(u, body({}, { amount: "0" }))).status, 400);
  assert.equal((await post(u, body({ stealthSig: "0x12" }))).status, 400);
  assert.equal((await post(u, { pad: "x".repeat(5000) })).status, 413);
  const r = await fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "text/plain" }, body: "{}" });
  assert.equal(r.status, 415);
  assert.ok(srv.counters.rejected >= 7);
}));

test("policy bounds: expired, notBefore, exclusive, token, fee, gas, gas price", async () => {
  const exp = String(NOW / 1000 - 1);
  await run({}, stub(), async (u) => {
    assert.equal((await post(u, body({}, { deadline: exp }))).status, 422);
    assert.equal((await post(u, body({}, { notBefore: String(NOW / 1000 + 100) }))).status, 425);
    assert.equal((await post(u, body({}, { exclusiveRelayer: A(99), exclusiveUntil: String(NOW / 1000 + 50) }))).status, 422);
    assert.equal((await post(u, body({}, { exclusiveRelayer: A(0xabc), exclusiveUntil: String(NOW / 1000 + 50), nonce: "8" }))).status, 200);
    assert.equal((await post(u, body({}, { maxFee: "900000", nonce: "9" }))).status, 422); // 90% > MAX_FEE_BPS
  });
  await run({ tokenAllowlist: new Set([A(5).toLowerCase()]) }, stub(), async (u) => {
    assert.equal((await post(u, body())).status, 422);
  });
  await run({ maxGas: 100_000n }, stub(), async (u) => {
    const r = await post(u, body());
    assert.equal(r.status, 422); assert.match(((await r.json()) as any).error, /gas/);
  });
  await run({ maxFeePerGasCap: 1n }, stub(), async (u, _s, st) => {
    assert.equal((await post(u, body())).status, 503); assert.equal(st.calls.simulate, 0);
  });
  await run({}, stub({ validate: async () => ({ fee: 20_000n, gas: 1n }) }), async (u) => {
    assert.equal((await post(u, body())).status, 422); // fee > signed maxFee
  });
});

test("simulation revert -> 422 and nothing sent", () => run({ dryRun: false }, stub({ simulate: async () => { throw Object.assign(new Error("x"), { shortMessage: "execution reverted: BadSig" }); } }), async (u, srv, s) => {
  const r = await post(u, body());
  assert.equal(r.status, 422); assert.match(((await r.json()) as any).error, /BadSig/);
  assert.equal(s.calls.submit, 0); assert.equal(srv.counters.accepted, 0);
}));

test("rate limit per IP, and API key", async () => {
  await run({ rateLimit: { max: 2, windowMs: 60_000 } }, stub(), async (u, srv) => {
    await post(u, body({}, { nonce: "1" })); await post(u, body({}, { nonce: "2" }));
    const r = await post(u, body({}, { nonce: "3" }));
    assert.equal(r.status, 429); assert.ok(r.headers.get("retry-after")); assert.equal(srv.counters.rateLimited, 1);
    assert.equal((await fetch(`${u}/health`)).status, 200); // read endpoints are not limited
  });
  await run({ apiKey: "secret" }, stub(), async (u) => {
    assert.equal((await post(u, body())).status, 401);
    assert.equal((await post(u, body(), { authorization: "Bearer wrong!" })).status, 401);
    assert.equal((await post(u, body(), { authorization: "Bearer secret" })).status, 200);
  });
  await run({ trustProxy: true, rateLimit: { max: 1, windowMs: 60_000 } }, stub(), async (u) => {
    assert.equal((await post(u, body({}, { nonce: "1" }), { "x-forwarded-for": "1.1.1.1" })).status, 200);
    assert.equal((await post(u, body({}, { nonce: "2" }), { "x-forwarded-for": "2.2.2.2" })).status, 200);
    assert.equal((await post(u, body({}, { nonce: "3" }), { "x-forwarded-for": "1.1.1.1" })).status, 429);
  });
});

test("schema: authorization only with DELEGATE, parsed types", () => {
  const auth = { address: A(9), chainId: 1, nonce: 0, r: H32, s: H32, yParity: 1 };
  assert.throws(() => parseRelayRequest(body({ authorization: auth })), BadRequest);
  const p = body({ authorization: auth, sink: { address: A(4), params: "0x1234" } });
  (p.pull as any).mode = 2;
  const q = parseRelayRequest(p);
  assert.equal(q.withdrawal.amount, 1_000_000n); assert.equal(q.pull.mode, 2); assert.equal(q.authorization?.yParity, 1); assert.equal(q.sink?.params, "0x1234");
  assert.throws(() => parseRelayRequest(body({}, { deadline: "18446744073709551616" })), BadRequest);
  assert.throws(() => parseRelayRequest(body({ pull: { ...body().pull, mode: 3 } })), BadRequest);
});

test("MED-02: forged leftmost X-Forwarded-For cannot bypass rate limit; /status is rate-limited and caches balance()", async () => {
  await run({ trustProxy: true, rateLimit: { max: 1, windowMs: 60_000 } }, stub(), async (u) => {
    // Attacker spoofs leftmost hop while proxy appends real IP 9.9.9.9 on the right.
    assert.equal((await post(u, body({}, { nonce: "1" }), { "x-forwarded-for": "1.1.1.1, 9.9.9.9" })).status, 200);
    assert.equal((await post(u, body({}, { nonce: "2" }), { "x-forwarded-for": "2.2.2.2, 9.9.9.9" })).status, 429);
    // cf-connecting-ip takes precedence when behind Cloudflare.
    assert.equal((await post(u, body({}, { nonce: "3" }), { "cf-connecting-ip": "8.8.8.8", "x-forwarded-for": "9.9.9.9" })).status, 200);
    assert.equal((await post(u, body({}, { nonce: "4" }), { "cf-connecting-ip": "8.8.8.8", "x-forwarded-for": "7.7.7.7" })).status, 429);
  });

  let balanceCalls = 0;
  const s = stub({ balance: async () => { balanceCalls++; return 12345n; } });
  await run({ rateLimit: { max: 3, windowMs: 60_000 }, statusBalanceCacheMs: 30_000 }, s, async (u) => {
    assert.equal((await fetch(`${u}/status`)).status, 200);
    assert.equal((await fetch(`${u}/status`)).status, 200);
    assert.equal((await fetch(`${u}/status`)).status, 200);
    assert.equal(balanceCalls, 1, "balance() must be cached across /status calls within TTL");
    assert.equal((await fetch(`${u}/status`)).status, 429, "/status must enforce rate limit");
  });
});

test("MED-01: RelayServer serializes proveUnexecutable() with submit() through this.chain", async () => {
  let activeWrites = 0;
  let maxConcurrent = 0;
  const s = stub({
    submit: async () => {
      activeWrites++;
      maxConcurrent = Math.max(maxConcurrent, activeWrites);
      await new Promise((r) => setTimeout(r, 25));
      activeWrites--;
      return H32 as `0x${string}`;
    },
    confirm: async () => ({ status: "reverted" as const, executed: false, feeReceived: 0n }),
    proveUnexecutable: async () => {
      activeWrites++;
      maxConcurrent = Math.max(maxConcurrent, activeWrites);
      await new Promise((r) => setTimeout(r, 25));
      activeWrites--;
      return H32 as `0x${string}`;
    },
  });
  await run({ dryRun: false, rateLimit: { max: 10, windowMs: 60_000 } }, s, async (u) => {
    const [r1, r2] = await Promise.all([
      post(u, body({}, { nonce: "101" })),
      post(u, body({}, { nonce: "102" })),
    ]);
    assert.equal(r1.status, 502);
    assert.equal(r2.status, 502);
    assert.equal(maxConcurrent, 1, "submit() and proveUnexecutable() must never overlap on the same EOA");
  });
});
