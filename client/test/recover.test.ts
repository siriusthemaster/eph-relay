/** RelayServer.recover(): a job whose outcome is unknown stays in flight; only a real answer makes it terminal. */
import { test } from "node:test";
import assert from "node:assert/strict";
import { createPublicClient, custom, HttpRequestError, TimeoutError, toFunctionSelector, WaitForTransactionReceiptTimeoutError, type Address, type Hex } from "viem";
import { RelayJobStore, serializeReceipt } from "../src/jobStore.js";
import { pullHashOf, type RelayRequest } from "../src/relayer.js";
import { isTransportError, revertName } from "../src/revert.js";
import { DEFAULTS, RelayServer, type RelayerLike } from "../src/server.js";
import type { Receipt } from "../src/types.js";

const A = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as Address;
const H = (b: string) => ("0x" + b.repeat(32)) as Hex;
const SIG = ("0x" + "12".repeat(65)) as Hex;
const ID = H("07");
const TX = H("ab");
const KEY = "31337:k:7";

const req: RelayRequest = {
  withdrawal: { stealth: A(1), token: A(2), amount: 1_000_000n, recipient: A(3), maxFee: 10_000n, nonce: 7n, notBefore: 0n, deadline: 9_999_999_999n, exclusiveRelayer: A(0), exclusiveUntil: 0n },
  stealthSig: SIG,
  pull: { mode: 0, permitDeadline: 0n, v: 27, r: H("01"), s: H("02"), permit2Nonce: 0n, permit2Deadline: 0n, permit2Signature: "0x" },
};
const receipt: Receipt = { relayer: A(0xabc), withdrawal: ID, relayBy: 99n, pullHash: pullHashOf(SIG, req.pull) };

function setup(over: Partial<RelayerLike>) {
  const jobs = new RelayJobStore();
  jobs.recordAccepted({ id: ID, nonceKey: KEY, fee: 5_000n, gas: 300_000n, request: req });
  jobs.transition(ID, "broadcasting", { receipt: serializeReceipt(receipt), receiptSignature: SIG });
  const calls = { submit: 0, rebut: 0 };
  const { submit, ...rest } = over;
  const relayer: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async () => ({ fee: 5_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async (r, f) => { calls.submit++; return submit ? submit(r, f) : TX; },
    receipt: async () => ({ receipt, signature: SIG }),
    digest: () => ID,
    maxFeePerGas: async () => 1n,
    balance: async () => 1n,
    confirm: async () => ({ status: "success", executed: true, feeReceived: 5_000n }),
    proveReceiptUnexecutable: async () => { calls.rebut++; return H("ef"); },
    ...rest,
  };
  const mk = (r = relayer) => new RelayServer(r, { ...DEFAULTS, dryRun: false, jobStore: jobs });
  return { jobs, calls, relayer, mk };
}

const down = () => new HttpRequestError({ url: "http://rpc.invalid", status: 503 });

/** The error viem raises for a plain eth_call answered with this JSON-RPC error. */
async function callError(error: { code: number; message: string; data?: Hex }): Promise<unknown> {
  const pub = createPublicClient({ transport: custom({ request: async () => { throw error; } }, { retryCount: 0 }) });
  return pub.call({ to: A(0xf), data: "0x12345678" }).then(() => assert.fail("call must reject"), (e: unknown) => e);
}

test("recover: rebroadcast tx not mined in time stays submitted and is confirmed later without a second send", async () => {
  const s = setup({ confirm: async () => { throw new WaitForTransactionReceiptTimeoutError({ hash: TX }); } });
  const sum = await s.mk().recover();
  assert.deepEqual(sum, { recovered: 1, confirmed: 0, reverted: 0, failed: 0, pending: 1 });
  const job = s.jobs.get(ID)!;
  assert.equal(job.status, "submitted");
  assert.equal(job.txHash, TX);
  assert.ok(job.request, "request kept for the next recover()");
  assert.ok(job.receiptSignature, "signed Receipt kept, so it can still be rebutted");

  const later = await s.mk({ ...s.relayer, confirm: async () => ({ status: "success", executed: true, feeReceived: 5_000n }) }).recover();
  assert.equal(later.confirmed, 1);
  assert.equal(s.jobs.get(ID)!.status, "confirmed");
  assert.equal(s.calls.submit, 1);
});

for (const [name, err] of [["HTTP 503", down()], ["timeout", new TimeoutError({ body: {}, url: "http://rpc.invalid" })]] as const) {
  test(`recover: RPC ${name} during simulate keeps the job, sends nothing`, async () => {
    const s = setup({ simulate: async () => { throw err; } });
    const sum = await s.mk().recover();
    assert.equal(sum.pending, 1);
    assert.equal(sum.failed, 0);
    assert.equal(s.jobs.get(ID)!.status, "broadcasting");
    assert.ok(s.jobs.get(ID)!.request);
    assert.deepEqual(s.calls, { submit: 0, rebut: 0 });
    // Next restart with a working RPC finishes the relay.
    assert.equal((await s.mk({ ...s.relayer, simulate: async () => undefined }).recover()).confirmed, 1);
  });
}

test("recover: connection lost during submit keeps the job broadcasting", async () => {
  const s = setup({ submit: async () => { throw down(); } });
  assert.equal((await s.mk().recover()).pending, 1);
  assert.equal(s.jobs.get(ID)!.status, "broadcasting");
});

test("recover: a real revert is still terminal, and rebuts the signed Receipt", async () => {
  const err = await callError({ code: 3, message: "execution reverted", data: toFunctionSelector("Expired()") });
  const s = setup({ simulate: async () => { throw err; } });
  assert.equal((await s.mk().recover()).failed, 1);
  assert.equal(s.jobs.get(ID)!.status, "failed");
  assert.deepEqual(s.calls, { submit: 0, rebut: 1 });
});

test("recover: AlreadyExecuted known only from raw revert data means confirmed", async () => {
  const err = await callError({ code: 3, message: "execution reverted", data: toFunctionSelector("AlreadyExecuted()") });
  assert.equal(revertName(err), "AlreadyExecuted");
  const s = setup({ simulate: async () => { throw err; } });
  assert.equal((await s.mk().recover()).confirmed, 1);
  assert.equal(s.jobs.get(ID)!.status, "confirmed");
  assert.deepEqual(s.calls, { submit: 0, rebut: 0 });
});

test("isTransportError: true only when the node gave no answer", async () => {
  assert.equal(isTransportError(down()), true);
  assert.equal(isTransportError(await callError({ code: -32005, message: "rate limited" })), true);
  assert.equal(isTransportError(await callError({ code: 3, message: "execution reverted" })), false);
  assert.equal(isTransportError(new Error("fetch failed")), false);
});
