import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, type RelayerLike, type RelayOutcome, type ServerConfig } from "../src/server.js";
import { BUCKETS_MS, OUTCOMES, STAGES, Telemetry, type Outcome, type Stage, type TelemetryEvent } from "../src/telemetry.js";
import type { RelayRequest } from "../src/relayer.js";

// ---- Telemetry unit tests ----

test("telemetry: latency goes to buckets, outcomes to counts, channels stay apart", () => {
  const evs: TelemetryEvent[] = [];
  const t = new Telemetry((e) => evs.push(e));
  t.latency("validate", 3);
  t.latency("validate", 5); // inclusive upper bound
  t.latency("validate", 6);
  t.latency("total", 1e9); // +Inf bucket
  t.outcome("confirmed");
  t.outcome("confirmed");
  t.outcome("reverted");
  const s = t.snapshot();
  assert.equal(s.latency.validate.count, 3);
  assert.equal(s.latency.validate.sumMs, 14);
  assert.equal(s.latency.validate.buckets[0], 2);
  assert.equal(s.latency.validate.buckets[1], 1);
  assert.equal(s.latency.total.buckets[BUCKETS_MS.length], 1);
  assert.equal(s.outcomes.confirmed, 2);
  assert.equal(s.outcomes.reverted, 1);
  assert.deepEqual(Object.keys(s.latency).sort(), [...STAGES].sort());
  assert.deepEqual(Object.keys(s.outcomes).sort(), [...OUTCOMES].sort());
  // Latency events never carry an outcome, outcome events never carry a duration.
  for (const e of evs) {
    if (e.kind === "latency") assert.deepEqual(Object.keys(e).sort(), ["kind", "ms", "stage"]);
    else assert.deepEqual(Object.keys(e).sort(), ["code", "kind"]);
  }
  // The snapshot is a copy.
  s.latency.validate.buckets[0] = 99;
  s.outcomes.confirmed = 99;
  assert.equal(t.snapshot().latency.validate.buckets[0], 2);
  assert.equal(t.snapshot().outcomes.confirmed, 2);
});

test("telemetry: free text never reaches a sink or the snapshot", () => {
  const evs: TelemetryEvent[] = [];
  const t = new Telemetry((e) => evs.push(e));
  const secret = `0x${"5ea1".repeat(10)}`;
  t.outcome(secret as Outcome);
  t.outcome({ toString: () => secret } as unknown as Outcome);
  t.latency(secret as Stage, 10);
  t.latency("total", Number.NaN);
  t.latency("total", -1);
  t.latency("total", Number.POSITIVE_INFINITY);
  t.latency("total", secret as unknown as number);
  const s = t.snapshot();
  assert.equal(s.outcomes.unknown, 2);
  assert.equal(s.latency.total.count, 0);
  assert.equal(evs.length, 2);
  assert.ok(evs.every((e) => e.kind === "outcome" && e.code === "unknown"));
  assert.ok(!JSON.stringify({ evs, s }).toLowerCase().includes("5ea1"));
});

test("telemetry: time() records on throw, a broken sink never throws", async () => {
  let now = 0;
  const t = new Telemetry(() => {
    throw new Error("sink down");
  }, () => now);
  await assert.rejects(t.time("submit", async () => {
    now += 42;
    throw new Error("nope");
  }), /nope/);
  assert.equal(await t.time("confirm", async () => ((now += 8), 1)), 1);
  t.outcome("confirmed");
  const s = t.snapshot();
  assert.equal(s.latency.submit.sumMs, 42);
  assert.equal(s.latency.confirm.sumMs, 8);
  assert.equal(s.outcomes.confirmed, 1);
});

// ---- Server: zero sensitive-data leakage across every relay path ----

const hex = (b: string, n: number) => `0x${b.repeat(n)}` as Hex;
const STEALTH = hex("5ea1", 10) as Address;
const RECIPIENT = hex("7ec1", 10) as Address;
const TOKEN = hex("70ce", 10) as Address;
const STEALTH_SIG = hex("5b", 65);
const PERMIT_R = hex("a1", 32);
const PERMIT_S = hex("b2", 32);
const PERMIT2_SIG = hex("9d", 65);
const RECEIPT_SIG = hex("e5", 65);
const TX_HASH = hex("7a", 32);
const DIGEST = hex("d1", 32);
const NONCE = "918273645";
const AMOUNT = "31415926535";
const MAX_FEE = "300000000";
const API_KEY = "k3y-telemetry-test-0123456789";
const NOW = 1_800_000_000_000;

/** Every value a request or a relay result carries that must never show up in logs or telemetry. */
const SENSITIVE = [STEALTH, RECIPIENT, TOKEN, STEALTH_SIG, PERMIT_R, PERMIT_S, PERMIT2_SIG, RECEIPT_SIG, TX_HASH, DIGEST, NONCE, AMOUNT, MAX_FEE, API_KEY];
/** Error text that names every sensitive value, as a viem error echoing its call arguments would. */
const LEAKY = `call reverted: args ${SENSITIVE.join(" ")}`;
const leakyErr = (name = "LeakyError") => Object.assign(new Error(LEAKY), { shortMessage: LEAKY, name });

const body = (over: Record<string, unknown> = {}) => ({
  withdrawal: {
    stealth: STEALTH, token: TOKEN, amount: AMOUNT, recipient: RECIPIENT, maxFee: MAX_FEE, nonce: NONCE,
    notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: `0x${"0".repeat(40)}`, exclusiveUntil: "0",
  },
  stealthSig: STEALTH_SIG,
  pull: { mode: 0, permitDeadline: "0", v: 27, r: PERMIT_R, s: PERMIT_S, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: PERMIT2_SIG },
  ...over,
});

const ok: RelayOutcome = { status: "success", executed: true, feeReceived: 10n ** 30n };

function stub(over: Partial<RelayerLike> = {}): RelayerLike {
  return {
    address: `0x${"0".repeat(37)}abc` as Address, chainId: 31337,
    cfg: { forwarder: `0x${"0".repeat(39)}f` as Address, registry: `0x${"0".repeat(39)}e` as Address, tank: `0x${"0".repeat(39)}d` as Address, minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async () => TX_HASH,
    receipt: async () => ({ receipt: { relayer: STEALTH, withdrawal: DIGEST, relayBy: 1n }, signature: RECEIPT_SIG }),
    digest: () => DIGEST,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    ...over,
  };
}

type Case = { name: string; outcome: Outcome; cfg?: Partial<ServerConfig>; relayer?: Partial<RelayerLike>; req?: (u: string) => Promise<Response>; repeat?: number };

const post = (u: string, b: unknown, headers: Record<string, string> = {}) =>
  fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: typeof b === "string" ? b : JSON.stringify(b) });

const CASES: Case[] = [
  { name: "dry run", outcome: "dry_run", cfg: { dryRun: true } },
  { name: "live, no confirm", outcome: "sent" },
  { name: "live, confirmed", outcome: "confirmed", relayer: { confirm: async () => ok } },
  { name: "live, confirm times out", outcome: "unconfirmed", relayer: { confirm: async () => { throw leakyErr(); } } },
  {
    name: "live, reverted, rebuttal fails", outcome: "reverted",
    relayer: { confirm: async () => ({ ...ok, status: "reverted" }), proveUnexecutable: async () => { throw leakyErr(); } },
  },
  {
    name: "live, reverted, still executable", outcome: "reverted",
    relayer: { confirm: async () => ({ ...ok, status: "reverted" }), proveUnexecutable: async () => { throw Object.assign(new Error(`StillExecutable() ${LEAKY}`), { name: STEALTH }); } },
  },
  { name: "live, not executed", outcome: "not_executed", relayer: { confirm: async () => ({ ...ok, executed: false }), proveUnexecutable: async () => TX_HASH } },
  { name: "live, fee short", outcome: "fee_short", relayer: { confirm: async () => ({ ...ok, feeReceived: 1n }) } },
  { name: "submit fails", outcome: "submit_failed", relayer: { submit: async () => { throw leakyErr(); } } },
  { name: "receipt signing fails", outcome: "submit_failed", relayer: { receipt: async () => { throw leakyErr(); } } },
  { name: "simulation fails", outcome: "validation_failed", relayer: { simulate: async () => { throw leakyErr(); } } },
  { name: "validate fails", outcome: "validation_failed", relayer: { validate: async () => { throw leakyErr(); } } },
  { name: "gas price high", outcome: "gas_price_high", relayer: { maxFeePerGas: async () => 10n ** 15n } },
  { name: "gas cap", outcome: "gas_cap", relayer: { validate: async () => ({ fee: 1n, gas: 10n ** 9n }) } },
  { name: "fee above signed max", outcome: "fee_above_signed_max", relayer: { validate: async () => ({ fee: 10n ** 12n, gas: 1n }) } },
  // A digest throw escapes relay(): the 500 path logs only a class name, and the name here is itself sensitive.
  { name: "internal error", outcome: "internal_error", relayer: { digest: () => { throw leakyErr(STEALTH); } } },
  { name: "invalid JSON", outcome: "bad_request", req: (u) => post(u, `{"stealthSig":"${STEALTH_SIG}","withdrawal":{"stealth":"${STEALTH}"`) },
  { name: "schema error", outcome: "bad_request", req: (u) => post(u, { ...body(), extra: STEALTH }) },
  { name: "body too large", outcome: "body_too_large", cfg: { maxBodyBytes: 64 } },
  { name: "unauthorized", outcome: "unauthorized", cfg: { apiKey: API_KEY }, req: (u) => post(u, body(), { authorization: `Bearer ${API_KEY.slice(0, -1)}x` }) },
  { name: "wrong media type", outcome: "unsupported_media_type", req: (u) => fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "text/plain" }, body: JSON.stringify(body()) }) },
  { name: "token not allowed", outcome: "token_not_allowed", cfg: { tokenAllowlist: new Set([RECIPIENT.toLowerCase()]) } },
  { name: "expired", outcome: "expired", req: (u) => post(u, { ...body(), withdrawal: { ...body().withdrawal, deadline: "1" } }) },
  { name: "duplicate", outcome: "duplicate", cfg: { dryRun: true }, repeat: 2 },
  { name: "rate limited", outcome: "rate_limited", cfg: { dryRun: true, rateLimit: { max: 1, windowMs: 60_000 } }, repeat: 2 },
];

/** Captures console output and sink events for one scenario. */
async function capture(c: Case) {
  const events: TelemetryEvent[] = [];
  const logs: string[] = [];
  let tick = 0;
  const telemetry = new Telemetry((e) => events.push(e), () => (tick += 7));
  const orig = { error: console.error, warn: console.warn, log: console.log, info: console.info, debug: console.debug };
  const grab = (...a: unknown[]) => void logs.push(a.map((x) => (x instanceof Error ? `${x.name} ${x.message} ${x.stack}` : String(x))).join(" "));
  Object.assign(console, { error: grab, warn: grab, log: grab, info: grab, debug: grab });
  const srv = new RelayServer(stub(c.relayer), { ...DEFAULTS, dryRun: false, ...c.cfg }, () => NOW, telemetry);
  let status: unknown;
  try {
    const server = await srv.listen(0);
    const u = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    for (let i = 0; i < (c.repeat ?? 1); i++) await (await (c.req ? c.req(u) : post(u, body()))).text();
    status = await (await fetch(`${u}/status`)).json();
  } finally {
    await srv.close();
    Object.assign(console, orig);
  }
  return { events, logs, snapshot: telemetry.snapshot(), status };
}

function assertNoLeak(where: string, text: string) {
  const low = text.toLowerCase();
  for (const v of SENSITIVE) {
    const needle = v.toLowerCase();
    assert.ok(!low.includes(needle), `${where} leaks ${needle}`);
    // A truncated or 0x-stripped copy counts as a leak too.
    const core = needle.startsWith("0x") ? needle.slice(2) : needle;
    assert.ok(!low.includes(core.slice(0, 12)), `${where} leaks part of ${needle}`);
  }
}

for (const c of CASES) {
  test(`telemetry leakage: ${c.name} -> ${c.outcome}`, async () => {
    const { events, logs, snapshot, status } = await capture(c);
    const outcomes = events.filter((e) => e.kind === "outcome");
    const n = c.repeat ?? 1;
    assert.equal(outcomes.length, n, `one outcome per request: ${JSON.stringify(outcomes)}`);
    assert.equal((outcomes.at(-1) as { code: Outcome }).code, c.outcome);
    assert.equal(snapshot.outcomes[c.outcome], 1);
    assert.equal(snapshot.latency.total.count, n, "total latency once per request");
    // Every event has only the allowed keys and value types.
    for (const e of events) {
      if (e.kind === "latency") {
        assert.deepEqual(Object.keys(e).sort(), ["kind", "ms", "stage"]);
        assert.ok(STAGES.includes(e.stage));
        assert.equal(typeof e.ms, "number");
      } else {
        assert.deepEqual(Object.keys(e).sort(), ["code", "kind"]);
        assert.ok(OUTCOMES.includes(e.code));
      }
    }
    assertNoLeak("telemetry events", JSON.stringify(events));
    assertNoLeak("telemetry snapshot", JSON.stringify(snapshot));
    assertNoLeak("console output", logs.join("\n"));
    assertNoLeak("/status telemetry", JSON.stringify((status as { telemetry: unknown }).telemetry));
    assert.deepEqual((status as { telemetry: unknown }).telemetry, JSON.parse(JSON.stringify(snapshot)));
  });
}

test("telemetry: stage latencies follow the path taken", async () => {
  const confirmed = await capture({ name: "", outcome: "confirmed", relayer: { confirm: async () => ok } });
  const st = (e: TelemetryEvent[]) => e.filter((x) => x.kind === "latency").map((x) => (x as { stage: Stage }).stage);
  assert.deepEqual(st(confirmed.events), ["validate", "submit", "confirm", "total"]);
  const dry = await capture({ name: "", outcome: "dry_run", cfg: { dryRun: true } });
  assert.deepEqual(st(dry.events), ["validate", "total"]);
  const bad = await capture({ name: "", outcome: "bad_request", req: (u) => post(u, "{") });
  assert.deepEqual(st(bad.events), ["total"]);
  // The fake clock moves 7 ms per read, so every recorded duration is a positive multiple of 7.
  for (const e of confirmed.events) if (e.kind === "latency") assert.ok(e.ms > 0 && e.ms % 7 === 0, String(e.ms));
});
