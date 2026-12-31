import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import { createPublicClient, createWalletClient, custom, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import { DEFAULTS, ERR, RelayServer, type RelayerLike, type RelayOutcome } from "../src/server.js";
import { Relayer } from "../src/relayer.js";

// A repeat of a withdrawal after the 10 minute dedupe window must never get a signed Receipt without a broadcast:
// the bond backs that Receipt, and slashLate needs only the Receipt and an unexecuted withdrawal.

const A = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as Address;
const H32 = ("0x" + "11".repeat(32)) as Hex;
const TX = ("0x" + "ab".repeat(32)) as Hex;
const START = 1_800_000_000_000;
const AFTER_WINDOW = 11 * 60_000;
const OK: RelayOutcome = { status: "success", executed: true, feeReceived: 5000n };
const REVERTED: RelayOutcome = { status: "reverted", executed: false, feeReceived: 0n };

const body = (w: Record<string, unknown> = {}, r: Hex = H32) => ({
  withdrawal: {
    stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce: "7",
    notBefore: "0", deadline: String(START / 1000 + 86_400), exclusiveRelayer: A(0), exclusiveUntil: "0", ...w,
  },
  stealthSig: "0x" + "22".repeat(65),
  pull: { mode: 0, permitDeadline: "0", v: 27, r, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});

async function run(over: Partial<RelayerLike>, fn: (c: {
  post: (b?: unknown) => Promise<{ status: number; json: any }>;
  srv: RelayServer;
  calls: { submit: number; receipt: number };
  advance: () => void;
}) => Promise<void>) {
  const calls = { submit: 0, receipt: 0 };
  let clock = START;
  const relayer: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async () => (calls.submit++, TX),
    receipt: async (_w, _n, pullHash) => (calls.receipt++, { receipt: { relayer: A(0xabc), withdrawal: H32, relayBy: 1n, pullHash }, signature: "0x1234" as Hex }),
    digest: (w) => ("0x" + (w.nonce * 1_000_000n + w.maxFee).toString(16).padStart(64, "0")) as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async () => OK,
    isDropped: async () => false,
    proveReceiptUnexecutable: async () => ("0x" + "cd".repeat(32)) as Hex,
    ...over,
  };
  const srv = new RelayServer(relayer, { ...DEFAULTS, dryRun: false }, () => clock);
  const server = await srv.listen(0);
  const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/relay`;
  try {
    await fn({
      srv, calls,
      advance: () => void (clock += AFTER_WINDOW),
      post: async (b = body()) => {
        const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });
        return { status: r.status, json: await r.json() };
      },
    });
  } finally {
    await srv.close();
  }
}

/** confirm() that gives these outcomes in turn; "pending" is a receipt timeout. */
const outcomes = (...list: (RelayOutcome | "pending")[]) => async () => {
  const next = list.shift();
  if (!next) throw new Error("unexpected confirm");
  if (next === "pending") throw new Error("timed out waiting for receipt");
  return next;
};

test("a reverted, rebutted withdrawal that works again (new pull signature) is broadcast, not only receipted", async () => {
  await run({ confirm: outcomes(REVERTED, OK) }, async ({ post, srv, calls, advance }) => {
    const first = await post();
    assert.equal(first.status, 502);
    assert.equal(first.json.retryable, false);
    advance();
    const again = await post(body({}, ("0x" + "33".repeat(32)) as Hex));
    assert.equal(again.status, 200);
    assert.equal(again.json.confirmed, true);
    assert.deepEqual(calls, { submit: 2, receipt: 2 });
    assert.equal(srv.jobs.get(first.json.withdrawal)?.status, "confirmed");
  });
});

test("a transaction still unmined after the dedupe window: 409, no second Receipt, job and request kept", async () => {
  await run({ confirm: outcomes("pending", "pending") }, async ({ post, srv, calls, advance }) => {
    const first = await post();
    assert.equal(first.status, 202);
    advance();
    const again = await post();
    assert.equal(again.status, 409);
    assert.equal(again.json.error, ERR.IN_FLIGHT);
    assert.equal(again.json.receipt, undefined);
    assert.deepEqual(calls, { submit: 1, receipt: 1 });
    const job = srv.jobs.get(first.json.withdrawal)!;
    assert.equal(job.status, "submitted");
    assert.ok(job.request, "the request is needed to rebut the signed Receipt");
  });
});

test("same nonce with another fee cap while the first transaction is unmined: 409, not a second send", async () => {
  await run({ confirm: outcomes("pending", "pending") }, async ({ post, calls, advance }) => {
    assert.equal((await post()).status, 202);
    advance();
    assert.equal((await post(body({ maxFee: "20000" }))).status, 409);
    assert.deepEqual(calls, { submit: 1, receipt: 1 });
  });
});

test("mined after the 202: executed closes the job as confirmed, reverted rebuts the Receipt and relays again", async () => {
  await run({ confirm: outcomes("pending", OK) }, async ({ post, srv, calls, advance }) => {
    const first = await post();
    advance();
    assert.equal((await post()).status, 409);
    assert.equal(srv.jobs.get(first.json.withdrawal)?.status, "confirmed");
    assert.equal(calls.submit, 1);
  });

  let rebuttals = 0;
  await run({
    confirm: outcomes("pending", REVERTED, OK),
    proveReceiptUnexecutable: async () => (rebuttals++, TX),
  }, async ({ post, srv, calls, advance }) => {
    await post();
    advance();
    assert.equal((await post()).status, 200);
    assert.equal(rebuttals, 1);
    assert.equal(srv.counters.reverted, 1);
    assert.deepEqual(calls, { submit: 2, receipt: 2 });
  });
});

test("a dropped transaction is sent again; no answer from the node keeps the job open", async () => {
  await run({ confirm: outcomes("pending", OK), isDropped: async () => true }, async ({ post, calls, advance }) => {
    await post();
    advance();
    assert.equal((await post()).status, 200);
    assert.deepEqual(calls, { submit: 2, receipt: 2 });
  });
  await run({ confirm: outcomes("pending"), isDropped: async () => { throw new Error("rpc down"); } }, async ({ post, srv, calls, advance }) => {
    const first = await post();
    advance();
    assert.equal((await post()).status, 409);
    assert.equal(srv.jobs.get(first.json.withdrawal)?.status, "submitted");
    assert.deepEqual(calls, { submit: 1, receipt: 1 });
  });
});

test("an executed withdrawal that a stale node still simulates gets 409 and no Receipt", async () => {
  await run({}, async ({ post, srv, calls, advance }) => {
    const first = await post();
    assert.equal(first.status, 200);
    advance();
    const again = await post();
    assert.equal(again.status, 409);
    assert.equal(again.json.receipt, undefined);
    assert.equal(srv.jobs.get(first.json.withdrawal)?.status, "confirmed");
    assert.deepEqual(calls, { submit: 1, receipt: 1 });
  });
});

test("Relayer.isDropped: null from the node is dropped, an RPC error is thrown", async () => {
  const make = (answer: () => unknown) => {
    const transport = custom({ request: async () => answer() }, { retryCount: 0 });
    return new Relayer(
      createPublicClient({ chain: foundry, transport }) as never,
      createWalletClient({ account: privateKeyToAccount(generatePrivateKey()), chain: foundry, transport }) as never,
      { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    );
  };
  assert.equal(await make(() => null).isDropped(TX), true);
  await assert.rejects(make(() => { throw new Error("rpc down"); }).isDropped(TX), /rpc down/);
});
