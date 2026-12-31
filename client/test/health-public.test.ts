import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, type RelayerLike, type ServerConfig } from "../src/server.js";
import { RelayJobStore } from "../src/jobStore.js";

const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;

function stub(over: Partial<RelayerLike> = {}): RelayerLike {
  return {
    address: A(0xabc),
    chainId: 1,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async () => ({ fee: 1n, gas: 1n }),
    simulate: async () => undefined,
    submit: async () => `0x${"ab".repeat(32)}` as Hex,
    receipt: async () => ({ receipt: {} as never, signature: "0x" as Hex }),
    digest: () => `0x${"11".repeat(32)}` as Hex,
    maxFeePerGas: async () => 1n,
    balance: async () => 1n,
    ...over,
  };
}

async function run(cfg: Partial<ServerConfig>, r: RelayerLike, now: () => number, fn: (u: string, srv: RelayServer) => Promise<void>) {
  const srv = new RelayServer(r, { ...DEFAULTS, dryRun: true, ...cfg }, now);
  const server = await srv.listen(0);
  try {
    await fn(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, srv);
  } finally {
    await srv.close();
  }
}

const KEYS = ["ok", "version", "chainId", "registry", "lastBlockSeen", "lastSuccessfulRelayAt", "uptimeSeconds"];

test("public health returns the documented fields and no secrets", async () => {
  let clock = 1_800_000_000_000;
  let reads = 0;
  const r = stub({ blockNumber: async () => { reads++; return 26_750_000n; } });
  await run({}, r, () => clock, async (u, srv) => {
    clock = srv.startedAt + 65_000;
    const res = await fetch(`${u}/health`, { headers: { origin: "https://eph.money" } });
    assert.equal(res.status, 200);
    assert.equal(res.headers.get("access-control-allow-origin"), "https://eph.money");
    assert.equal(res.headers.get("cache-control"), "public, max-age=15");
    const h = await res.json() as Record<string, unknown>;
    for (const k of KEYS) assert.ok(k in h, k);
    assert.equal(h.ok, true);
    assert.equal(h.version, "2.1");
    assert.equal(h.chainId, 1);
    assert.equal(h.registry, A(0xe));
    assert.equal(h.lastBlockSeen, 26_750_000);
    assert.equal(h.lastSuccessfulRelayAt, null);
    assert.equal(h.uptimeSeconds, 65);
    const text = JSON.stringify(h).toLowerCase();
    for (const bad of ["private", "secret", "apikey", "api_key", "127.0.0.1", "localhost", "rpc", "password"]) {
      assert.ok(!text.includes(bad), bad);
    }
    // Cached block read: a second request inside the TTL does not call the node again.
    await fetch(`${u}/health`);
    assert.equal(reads, 1);
  });
});

test("health CORS does not allow other origins, and www.eph.money is allowed", async () => {
  await run({}, stub(), () => Date.now(), async (u) => {
    const other = await fetch(`${u}/health`, { headers: { origin: "https://evil.example" } });
    assert.equal(other.headers.get("access-control-allow-origin"), null);
    const www = await fetch(`${u}/health`, { headers: { origin: "https://www.eph.money" } });
    assert.equal(www.headers.get("access-control-allow-origin"), "https://www.eph.money");
    const pre = await fetch(`${u}/health`, { method: "OPTIONS", headers: { origin: "https://eph.money" } });
    assert.equal(pre.status, 204);
    assert.equal(pre.headers.get("access-control-allow-origin"), "https://eph.money");
  });
});

test("health reports the latest confirmed relay and survives an RPC failure", async () => {
  const store = new RelayJobStore({ now: () => 1_800_000_000_000 });
  const id1 = `0x${"01".repeat(32)}` as Hex;
  const id2 = `0x${"02".repeat(32)}` as Hex;
  store.recordAccepted({ id: id1, nonceKey: "a", fee: 1n, gas: 1n });
  store.transition(id1, "broadcasting");
  store.transition(id1, "submitted", { txHash: `0x${"cd".repeat(32)}` as Hex });
  store.transition(id1, "confirmed");
  store.recordAccepted({ id: id2, nonceKey: "b", fee: 1n, gas: 1n });
  store.transition(id2, "failed", { error: "x" });
  const r = stub({ blockNumber: async () => { throw new Error("rpc down"); } });
  await run({ jobStore: store }, r, () => 1_800_000_100_000, async (u) => {
    const h = await (await fetch(`${u}/health`)).json() as Record<string, unknown>;
    assert.equal(h.lastSuccessfulRelayAt, new Date(1_800_000_000_000).toISOString());
    assert.equal(h.lastBlockSeen, null);
    assert.equal(h.ok, true);
  });
});

test("health without a block reader reports null, HEAD works, POST stays 404", async () => {
  await run({ version: "2.1-test" }, stub(), () => Date.now(), async (u) => {
    const h = await (await fetch(`${u}/health`)).json() as Record<string, unknown>;
    assert.equal(h.lastBlockSeen, null);
    assert.equal(h.version, "2.1-test");
    const head = await fetch(`${u}/health`, { method: "HEAD" });
    assert.equal(head.status, 200);
    assert.equal(await head.text(), "");
    assert.equal((await fetch(`${u}/health`, { method: "POST" })).status, 404);
  });
});

test("health answers within its time limit when the node never replies, and picks up the late block", async () => {
  let clock = 1_800_000_000_000;
  let reads = 0;
  let release: (n: bigint) => void = () => undefined;
  const r = stub({
    blockNumber: () => {
      reads++;
      return reads === 1 ? Promise.resolve(100n) : new Promise<bigint>((ok) => { release = ok; });
    },
  });
  await run({ healthBlockTimeoutMs: 50, healthBlockCacheMs: 1_000 }, r, () => clock, async (u) => {
    const get = async () => {
      const res = await fetch(`${u}/health`, { signal: AbortSignal.timeout(3_000) });
      assert.equal(res.status, 200);
      return (await res.json() as { lastBlockSeen: number | null }).lastBlockSeen;
    };
    assert.equal(await get(), 100);
    clock += 1_000; // cache expired, and the node now hangs
    assert.equal(await get(), 100);
    // Polling during the stall joins the pending read instead of adding more.
    assert.deepEqual(await Promise.all([get(), get()]), [100, 100]);
    assert.equal(reads, 2);
    release(101n);
    await new Promise((ok) => setImmediate(ok));
    assert.equal(await get(), 101);
    assert.equal(reads, 2);
  });
});

test("health reports null within its time limit when the first block read hangs", async () => {
  await run({ healthBlockTimeoutMs: 50 }, stub({ blockNumber: () => new Promise<bigint>(() => undefined) }), () => Date.now(), async (u) => {
    const res = await fetch(`${u}/health`, { signal: AbortSignal.timeout(3_000) });
    const h = await res.json() as Record<string, unknown>;
    assert.equal(h.ok, true);
    assert.equal(h.lastBlockSeen, null);
  });
});
