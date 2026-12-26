import { test } from "node:test";
import assert from "node:assert/strict";
import { connect, type AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, type RelayerLike } from "../src/server.js";
import { matchRoute, ROUTES } from "../src/route.js";

const A = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;
const NOW = 1_800_000_000_000;

function stub() {
  const calls = { validate: 0, simulate: 0, submit: 0, receipt: 0, balance: 0 };
  const r: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async () => (calls.validate++, { fee: 1n, gas: 1n }),
    simulate: async () => void calls.simulate++,
    submit: async () => (calls.submit++, `0x${"ab".repeat(32)}` as Hex),
    receipt: async (_w, _n, pullHash) => (calls.receipt++, { receipt: { relayer: A(0xabc), withdrawal: `0x${"11".repeat(32)}` as Hex, relayBy: 1n, pullHash }, signature: "0x1234" as Hex }),
    digest: () => `0x${"11".repeat(32)}` as Hex,
    maxFeePerGas: async () => 1n,
    balance: async () => (calls.balance++, 1n),
  };
  return { r, calls };
}

/** Sends the request line byte for byte. fetch() and URL normalise dot segments before sending, so they cannot test this. */
function raw(port: number, method: string, target: string, body = ""): Promise<{ status: number; body: string }> {
  return new Promise((ok, fail) => {
    const s = connect(port, "127.0.0.1", () =>
      s.write(`${method} ${target} HTTP/1.1\r\nHost: x\r\nConnection: close\r\ncontent-type: application/json\r\ncontent-length: ${Buffer.byteLength(body)}\r\n\r\n${body}`));
    let data = "";
    s.on("data", (c) => (data += c));
    s.on("error", fail);
    s.on("close", () => {
      const status = Number(/^HTTP\/1\.1 (\d{3})/.exec(data)?.[1] ?? 0);
      ok({ status, body: data.split("\r\n\r\n").slice(1).join("") });
    });
  });
}

async function withServer(fn: (port: number, s: ReturnType<typeof stub>) => Promise<void>) {
  const s = stub();
  const srv = new RelayServer(s.r, { ...DEFAULTS, dryRun: true, rateLimit: { max: 10_000, windowMs: 60_000 } }, () => NOW);
  const server = await srv.listen(0);
  try {
    await fn((server.address() as AddressInfo).port, s);
  } finally {
    await srv.close();
  }
}

const DOTTED = [
  "/.", "/..", "/./relay", "/../relay", "/relay/.", "/relay/..", "/relay/../relay", "/x/../relay", "/x/../health", "/health/../status",
  "/%2e", "/%2E", "/%2e%2e", "/%2E%2E", "/%2e./relay", "/.%2e/relay", "/relay/%2e%2e/relay", "/relay/%2E%2E/health", "/%2e/health",
  "/%252e", "/%252e%252e/relay", "/%252E%252E/status", "/%25252e/relay",
  "/relay%2f..%2fhealth", "/relay%2F", "/relay%5c..%5chealth", "/relay%00", "/rel%61y", "/health%20",
  "/relay\\..\\health", "//relay", "//health", "/relay//", "/a//b", "http://x/relay", "*", "relay", "/relay#x",
];

test("matchRoute: exact routes only, query string ignored", () => {
  for (const p of ROUTES) assert.deepEqual(matchRoute(p), { ok: true, path: p });
  assert.deepEqual(matchRoute("/relay?a=1&b=%2e%2e"), { ok: true, path: "/relay" });
  assert.deepEqual(matchRoute("/health?"), { ok: true, path: "/health" });
  assert.equal(matchRoute(undefined).ok, false);
  assert.equal(matchRoute("").ok, false);
});

test("matchRoute: dots, encodings and evasive shapes are 400, never normalised into a route", () => {
  for (const t of DOTTED) {
    const v = matchRoute(t);
    assert.equal(v.ok, false, t);
    if (!v.ok) assert.equal(v.status, 400, t);
  }
  assert.equal(matchRoute("/a".repeat(2000)).ok, false);
  assert.equal(matchRoute("/relay\u00e9").ok, false);
});

test("matchRoute: well formed but unknown paths are 404, near misses are not routes", () => {
  for (const t of ["/nope", "/relay/", "/health/", "/status/x", "/RELAY", "/Relay", "/relay.json", "/relay...", "/.well-known", "/relay/extra", "/relays", "/v1/relay", "/relay;/"]) {
    const v = matchRoute(t);
    assert.equal(v.ok, false, t);
    if (!v.ok) assert.equal(v.status, 404, t);
  }
});

test("server: raw dotted and encoded paths get 400 and never reach the relayer", () => withServer(async (port, s) => {
  for (const t of DOTTED) {
    for (const method of ["GET", "POST"]) {
      const r = await raw(port, method, t, method === "POST" ? "{}" : "");
      assert.equal(r.status, 400, `${method} ${t}`);
      if (r.body.trim()) assert.equal(JSON.parse(r.body).ok, false); // node itself may refuse a target before the handler
    }
  }
  assert.deepEqual(s.calls, { validate: 0, simulate: 0, submit: 0, receipt: 0, balance: 0 });
}));

test("server: unknown paths are 404, exact routes still work, wrong method on /relay is 405", () => withServer(async (port, s) => {
  for (const t of ["/nope", "/relay/", "/health/", "/status/", "/RELAY", "/v1/relay", "/relay;/"]) assert.equal((await raw(port, "GET", t)).status, 404, t);
  assert.equal((await raw(port, "GET", "/health")).status, 200);
  assert.equal((await raw(port, "GET", "/status?x=1")).status, 200);
  assert.equal(s.calls.balance, 1);
  assert.equal((await raw(port, "GET", "/relay")).status, 405);
  assert.equal((await raw(port, "POST", "/health")).status, 404);
  assert.equal((await raw(port, "POST", "/relay", "{}")).status, 400); // reaches the handler, fails the schema
  assert.equal(s.calls.validate, 0);
}));
