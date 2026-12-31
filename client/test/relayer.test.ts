// Unit tests for the relayer fee floor (Relayer.quoteFee) and the expiry check in Relayer.validate.
// validate is driven with a stub PublicClient (getCode, estimateFeesPerGas, estimateContractGas) so no node is needed.
import { test } from "node:test";
import assert from "node:assert/strict";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import type { Hex } from "viem";
import { Relayer, type RelayRequest, type RelayerConfig } from "../src/relayer.js";
import { RestrictedSignerError } from "../src/signerClass.js";
import { EMPTY_PULL, Mode, NO_SPONSOR, ZERO, type Withdrawal } from "../src/types.js";
import { viemOps } from "../src/watcher.js";

const cfg: RelayerConfig = {
  forwarder: "0x00000000000000000000000000000000000000f1",
  registry: "0x00000000000000000000000000000000000000f2",
  tank: "0x00000000000000000000000000000000000000f3",
  minFeeBps: 50n, // 0.5%
  receiptWindow: 120n,
  keepLogs: false,
};

const AMOUNT = 10n ** 18n;
const FLOOR = (AMOUNT * cfg.minFeeBps) / 10_000n; // 5e15
const DEADLINE = 1_000_000n;

function withdrawal(over: Partial<Withdrawal> = {}): Withdrawal {
  return {
    stealth: "0x00000000000000000000000000000000000000cc",
    token: "0x00000000000000000000000000000000000000aa",
    amount: AMOUNT,
    recipient: "0x00000000000000000000000000000000000000bb",
    maxFee: FLOOR,
    nonce: 1n,
    notBefore: 0n,
    deadline: DEADLINE,
    exclusiveRelayer: ZERO,
    exclusiveUntil: 0n,
    ...over,
  };
}

function request(over: Partial<Withdrawal> = {}, extra: Partial<RelayRequest> = {}): RelayRequest {
  return { withdrawal: withdrawal(over), stealthSig: "0x", pull: { mode: Mode.PERMIT, ...EMPTY_PULL }, ...extra };
}

type Stub = { code?: Hex; gas?: bigint; estimateError?: Error; calls: { getCode: number; estimate: number } };

const sponsor = (maxChargeWei: bigint) => ({ ...NO_SPONSOR, integrator: "0x00000000000000000000000000000000000000dd" as const, maxChargeWei });

function relayer(stub: Stub = { calls: { getCode: 0, estimate: 0 } }, config: RelayerConfig = cfg) {
  const pub = {
    async getCode() {
      stub.calls.getCode++;
      return stub.code;
    },
    async estimateFeesPerGas() {
      return { maxFeePerGas: 2n, maxPriorityFeePerGas: 1n };
    },
    async getTransactionCount() {
      return 0;
    },
    async estimateContractGas() {
      stub.calls.estimate++;
      if (stub.estimateError) throw stub.estimateError;
      return stub.gas ?? 100_000n;
    },
  };
  const account = privateKeyToAccount(generatePrivateKey());
  const wallet = { account, chain: { id: 31337 } };
  return new Relayer(pub as never, wallet as never, config);
}

const newStub = (s: Omit<Stub, "calls"> = {}): Stub => ({ ...s, calls: { getCode: 0, estimate: 0 } });

// quoteFee

test("quoteFee: maxFee one wei below the floor throws", () => {
  assert.throws(() => relayer().quoteFee(withdrawal({ maxFee: FLOOR - 1n })), /below this relayer's floor/);
});

test("quoteFee: maxFee equal to the floor returns the floor", () => {
  assert.equal(relayer().quoteFee(withdrawal({ maxFee: FLOOR })), FLOOR);
});

test("quoteFee: maxFee above the floor still charges only the floor", () => {
  assert.equal(relayer().quoteFee(withdrawal({ maxFee: FLOOR * 10n })), FLOOR);
});

test("quoteFee: floor rounds down, so a tiny amount has a zero floor", () => {
  // 50 bps of 199 wei is 0.995, which rounds down to 0.
  assert.equal(relayer().quoteFee(withdrawal({ amount: 199n, maxFee: 0n })), 0n);
  assert.throws(() => relayer().quoteFee(withdrawal({ amount: 200n, maxFee: 0n })), /below this relayer's floor 1/);
});

// validate: expiry

test("validate: nowSec past the deadline throws expired before any RPC call", async () => {
  const stub = newStub();
  await assert.rejects(relayer(stub).validate(request(), DEADLINE + 1n), /^Error: expired$/);
  assert.deepEqual(stub.calls, { getCode: 0, estimate: 0 });
});

test("validate: nowSec equal to the deadline is still valid", async () => {
  const stub = newStub({ code: "0x", gas: 100_000n });
  const r = await relayer(stub).validate(request(), DEADLINE);
  assert.deepEqual(r, { fee: FLOOR, gas: 120_000n }); // 20% headroom
});

// validate: fee floor and sponsorship

test("validate: unsponsored request below the floor throws before any RPC call", async () => {
  const stub = newStub({ code: "0x" });
  await assert.rejects(relayer(stub).validate(request({ maxFee: FLOOR - 1n }), 0n), /below this relayer's floor/);
  assert.deepEqual(stub.calls, { getCode: 0, estimate: 0 });
});

test("validate: NO_SPONSOR counts as unsponsored", async () => {
  const stub = newStub({ code: "0x" });
  await assert.rejects(relayer(stub).validate(request({ maxFee: 0n }, { sponsor: NO_SPONSOR }), 0n), /below this relayer's floor/);
});

test("validate: a sponsored request charges no fee even with maxFee 0", async () => {
  const stub = newStub({ code: "0x", gas: 50_000n });
  const r = await relayer(stub).validate(request({ maxFee: 0n }, { sponsor: sponsor(100_000n) }), 0n);
  assert.deepEqual(r, { fee: 0n, gas: 60_000n });
});

// The stub node reports maxFeePerGas 2, so 50,000 gas costs 100,000 wei (headroom is not part of the cost).
test("validate: a voucher cap one wei below the relay cost is refused", async () => {
  const stub = newStub({ code: "0x", gas: 50_000n });
  await assert.rejects(
    relayer(stub).validate(request({ maxFee: 0n }, { sponsor: sponsor(99_999n) }), 0n),
    /^Error: sponsor\.maxChargeWei 99999 below the relay cost 100000$/,
  );
});

test("validate: a relayer without a fee floor accepts any voucher cap", async () => {
  const stub = newStub({ code: "0x", gas: 50_000n });
  const r = await relayer(stub, { ...cfg, minFeeBps: 0n }).validate(request({ maxFee: 0n }, { sponsor: sponsor(0n) }), 0n);
  assert.deepEqual(r, { fee: 0n, gas: 60_000n });
});

test("validate: the voucher cap does not matter for an unsponsored request", async () => {
  const stub = newStub({ code: "0x", gas: 50_000n });
  const r = await relayer(stub).validate(request({}, { sponsor: NO_SPONSOR }), 0n);
  assert.deepEqual(r, { fee: FLOOR, gas: 60_000n });
});

// validate: failed simulation

test("validate: failed estimate on an EOA rethrows the original error", async () => {
  const boom = new Error("execution reverted");
  const stub = newStub({ code: "0x", estimateError: boom });
  await assert.rejects(relayer(stub).validate(request(), 0n), (e) => e === boom);
});

test("validate: failed estimate on an ECDSA-disabled delegation becomes RestrictedSignerError", async () => {
  const stub = newStub({ code: `0xef0101${"11".repeat(20)}`, estimateError: new Error("execution reverted") });
  await assert.rejects(relayer(stub).validate(request(), 0n), (e) => e instanceof RestrictedSignerError && e.codeClass === "delegated-ecdsa-disabled");
});

// ---------------------------------------------------------------------------
// Answering a challenge: the registry accepts a challenge when maxFee meets the on-chain policy, which can be lower
// than this process' minFeeBps. Refusing to relay for the smaller fee would let the window run out and cost a slash.

for (const [name, maxFee, want] of [
  ["maxFee below the floor: relayed for maxFee", FLOOR / 5n, FLOOR / 5n],
  ["maxFee equal to the floor: relayed for the floor", FLOOR, FLOOR],
  ["maxFee above the floor: still only the floor", FLOOR * 10n, FLOOR],
] as const) {
  test(`challenge answer, ${name}`, async () => {
    const r = relayer();
    const sent: { nonce: bigint; fee: bigint }[] = [];
    r.submit = async (req, fee) => {
      sent.push({ nonce: req.withdrawal.nonce, fee });
      return "0x01";
    };
    const w = withdrawal({ maxFee });
    const ev = { digest: "0x02", relayer: r.address, withdrawal: w, stealthSig: "0x", pull: { ...EMPTY_PULL, mode: Mode.PERMIT }, blockNumber: 1n, txHash: "0x03" } as const;
    assert.equal(await viemOps(r, ZERO).execute!(ev), "0x01");
    assert.deepEqual(sent, [{ nonce: w.nonce, fee: want }]);
  });
}
