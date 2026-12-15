import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, type RelayerLike, type ServerConfig } from "../src/server.js";
import type { RelayRequest } from "../src/relayer.js";

// Marker values: if any of them shows up in console output, the server leaked request data.
const STEALTH = "0x5712a1ee5712a1ee5712a1ee5712a1ee5712a1ee" as Address;
const RECIPIENT = "0xbeefbeefbeefbeefbeefbeefbeefbeefbeefbeef" as Address;
const AMOUNT = "123456789012345";
const SIG = "0x" + "9d".repeat(65);
const XFF = "203.0.113.77";
const NOW = 1_800_000_000_000;
const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;
const H32 = `0x${"11".repeat(32)}`;
const TX = `0x${"ab".repeat(32)}` as Hex;
const MARKERS = [STEALTH, RECIPIENT, AMOUNT, SIG, XFF, "127.0.0.1", "::1", "::ffff:127.0.0.1", "9d9d9d9d"];

const body = (nonce: string) => ({
  withdrawal: {
    stealth: STEALTH, token: A(2), amount: AMOUNT, recipient: RECIPIENT, maxFee: "1000000000000", nonce,
    notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0",
  },
  stealthSig: SIG,
  pull: { mode: 0, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});

function stub(over: Partial<RelayerLike> = {}): RelayerLike {
  return {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async () => TX,
    receipt: async () => ({ receipt: { relayer: A(0xabc), withdrawal: H32 as Hex, relayBy: 1n }, signature: "0x1234" as Hex }),
    digest: (w) => `0x${w.nonce.toString(16).padStart(64, "0")}` as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    ...over,
  };
}

async function captured(cfg: Partial<ServerConfig>, relayer: RelayerLike, fn: (u: string, srv: RelayServer) => Promise<void>) {
  const out: string[] = [];
  const keep = { log: console.log, error: console.error, warn: console.warn, info: console.info };
  const grab = (...a: unknown[]) => void out.push(a.map((x) => (typeof x === "string" ? x : JSON.stringify(x, (_k, v) => (typeof v === "bigint" ? v.toString() : v)))).join(" "));
  console.log = console.error = console.warn = console.info = grab as never;
  const srv = new RelayServer(relayer, { ...DEFAULTS, dryRun: true, ...cfg }, () => NOW);
  const server = await srv.listen(0);
  try {
    await fn(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, srv);
  } finally {
    await srv.close();
    Object.assign(console, keep);
  }
  return out.join("\n");
}
const post = (u: string, b: unknown, headers: Record<string, string> = {}) =>
  fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(b) });
const clean = (log: string) => { for (const m of MARKERS) assert.ok(!log.toLowerCase().includes(m.toLowerCase()), `console output contains ${m}`); };

test("dry run and rejections write no request data to the console", async () => {
  const log = await captured({}, stub(), async (u) => {
    assert.equal((await post(u, body("1"))).status, 200);
    assert.equal((await post(u, body("1"))).status, 409);
    assert.equal((await post(u, { ...body("2"), extra: 1 })).status, 400);
  });
  clean(log);
});

test("live relay, revert, unconfirmed and internal error leak nothing, only codes and tx hashes", async () => {
  // The server prints the first line of an error it receives (cut to 300 chars) and adds no request fields of its own.
  const plain = stub({
    confirm: async () => ({ status: "reverted" as const, executed: false, feeReceived: 0n }),
    proveUnexecutable: async () => { throw new Error("execution reverted"); },
  });
  const log2 = await captured({ dryRun: false }, plain, async (u) => { assert.equal((await post(u, body("4"))).status, 502); });
  clean(log2);
  assert.match(log2, /\[relay-server\]/);
  assert.ok(log2.includes(TX));

  const pending = stub({ confirm: async () => { throw new Error("timeout"); } });
  const log3 = await captured({ dryRun: false }, pending, async (u) => { assert.equal((await post(u, body("5"))).status, 202); });
  clean(log3);
  assert.ok(log3.includes("unconfirmed"));

  const ok = stub({ confirm: async () => ({ status: "success" as const, executed: true, feeReceived: 1n }) });
  const log4 = await captured({ dryRun: false }, ok, async (u) => { assert.equal((await post(u, body("6"))).status, 200); });
  clean(log4);

  const broken = stub({ balance: async () => { throw new Error("rpc down"); }, digest: () => { throw new Error("digest failed"); } });
  const log5 = await captured({}, broken, async (u) => { assert.equal((await post(u, body("7"))).status, 500); });
  clean(log5);
});

test("trust proxy: the forwarded address is used for rate limits and is not logged", async () => {
  const log = await captured({ trustProxy: true, rateLimit: { max: 1, windowMs: 60_000 } }, stub(), async (u, srv) => {
    assert.equal((await post(u, body("8"), { "x-forwarded-for": XFF })).status, 200);
    assert.equal((await post(u, body("9"), { "x-forwarded-for": XFF })).status, 429);
    assert.equal(srv.counters.rateLimited, 1);
  });
  clean(log);
});

test("the server keeps no request body: only digests, keys and counters sit in memory", async () => {
  await captured({}, stub(), async (u, srv) => {
    assert.equal((await post(u, body("10"))).status, 200);
    const mem = srv as unknown as { seen: Map<string, number>; hits: Map<string, number[]>; inflight: Set<string> };
    assert.equal(mem.inflight.size, 0);
    for (const k of mem.seen.keys()) {
      assert.ok(!k.includes(RECIPIENT.toLowerCase()) && !k.includes(AMOUNT) && !k.includes(SIG), "seen holds a request field");
    }
    for (const v of mem.hits.values()) assert.ok(v.every((x) => typeof x === "number"));
  });
});
