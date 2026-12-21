import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { encodeFunctionData, type Address, type Hex } from "viem";
import {
  APPROVE_EXECUTION,
  APPROVE_EXECUTION_AND_PAYMENT,
  APPROVE_PAYMENT,
  ATOMIC_BATCH_FLAG,
  ELIDED_FLAG,
  FRAME_MODE,
  isPublicMempoolEligibleFrameTx,
  submitSponsoredFrameSweepPrivate,
  validateSponsoredFrameSweep,
  type RelayFrame,
  type SponsoredSweepPolicy,
} from "../src/frame8141.js";

const SENDER = "0x1111111111111111111111111111111111111111" as Address;
const SPONSOR = "0x2222222222222222222222222222222222222222" as Address;
const USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48" as Address;
const SWEEP_TARGET = "0x3333333333333333333333333333333333333333" as Address;
const VERIFIER = "0x00000000000000000000000000000000000081A1" as Address;

const erc20Transfer = [
  {
    type: "function",
    name: "transfer",
    stateMutability: "nonpayable",
    inputs: [
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
  },
] as const;

const policy: SponsoredSweepPolicy = {
  sponsor: SPONSOR,
  feeToken: USDC,
  minFee: 250_000n,
};

function makeSponsoredFrames(fee = 300_000n): RelayFrame[] {
  return [
    { mode: FRAME_MODE.PROOF, flags: 0, target: VERIFIER, limits: { execution: 15_000n, state: 0n }, value: 0n, data: "0x" },
    { mode: FRAME_MODE.VERIFY, flags: APPROVE_EXECUTION, target: null, limits: { execution: 40_000n, state: 0n }, value: 0n, data: "0x" },
    { mode: FRAME_MODE.VERIFY, flags: APPROVE_PAYMENT, target: SPONSOR, limits: { execution: 45_000n, state: 0n }, value: 0n, data: "0x" },
    {
      mode: FRAME_MODE.SENDER,
      flags: 0,
      target: USDC,
      limits: { execution: 65_000n, state: 0n },
      value: 0n,
      data: encodeFunctionData({ abi: erc20Transfer, functionName: "transfer", args: [SPONSOR, fee] }),
    },
    { mode: FRAME_MODE.SENDER, flags: 0, target: SWEEP_TARGET, limits: { execution: 90_000n, state: 0n }, value: 0n, data: "0xdeadbeef" },
  ];
}

describe("EIP-8141 PR 12991 private-relayer sponsored sweeps", () => {
  it("classifies self-paying tx as public-mempool eligible and sponsored sweep as non-eligible", () => {
    const selfPaying: RelayFrame[] = [
      { mode: FRAME_MODE.PROOF, flags: 0, target: VERIFIER, limits: { execution: 20_000n, state: 0n }, value: 0n, data: "0x" },
      { mode: FRAME_MODE.VERIFY, flags: APPROVE_EXECUTION_AND_PAYMENT, target: null, limits: { execution: 60_000n, state: 0n }, value: 0n, data: "0x" },
      { mode: FRAME_MODE.SENDER, flags: 0, target: SWEEP_TARGET, limits: { execution: 90_000n, state: 0n }, value: 0n, data: "0x" },
    ];
    assert.equal(isPublicMempoolEligibleFrameTx(SENDER, selfPaying), true);
    assert.equal(isPublicMempoolEligibleFrameTx(SENDER, makeSponsoredFrames()), false);
  });

  it("blocks public-mempool submission for sponsored sweeps and accepts private-builder", () => {
    const frames = makeSponsoredFrames();
    const pub = validateSponsoredFrameSweep(SENDER, frames, policy, "public-mempool");
    assert.equal(pub.ok, false);
    if (!pub.ok) assert.equal(pub.code, "public-mempool-forbidden");

    const priv = validateSponsoredFrameSweep(SENDER, frames, policy, "private-builder");
    assert.equal(priv.ok, true);
    if (priv.ok) {
      assert.equal(priv.route, "private-builder");
      assert.equal(priv.publicMempoolEligible, false);
      assert.equal(priv.payerFrame, 2);
      assert.equal(priv.feeFrame, 3);
      assert.equal(priv.feeAmount, 300_000n);
      assert.equal(priv.prefixExecutionGas, 100_000n);
    }
  });

  it("rejects ELIDED_FLAG on wire, approval outside VERIFY, atomic fee batch, below-quote fee, and trailing VERIFY", () => {
    const withElided = makeSponsoredFrames();
    withElided[0] = { ...withElided[0]!, flags: ELIDED_FLAG };
    const r1 = validateSponsoredFrameSweep(SENDER, withElided, policy, "private-builder");
    assert.equal(r1.ok, false);
    if (!r1.ok) assert.equal(r1.code, "elided-flag-on-wire");

    const combined = makeSponsoredFrames();
    combined[2] = { ...combined[2]!, mode: FRAME_MODE.DEFAULT };
    const r2 = validateSponsoredFrameSweep(SENDER, combined, policy, "private-builder");
    assert.equal(r2.ok, false);
    if (!r2.ok) assert.equal(r2.code, "approve-outside-verify");

    const atomicFee = makeSponsoredFrames();
    atomicFee[3] = { ...atomicFee[3]!, flags: ATOMIC_BATCH_FLAG };
    const r3 = validateSponsoredFrameSweep(SENDER, atomicFee, policy, "private-builder");
    assert.equal(r3.ok, false);
    if (!r3.ok) assert.equal(r3.code, "fee-in-atomic-batch");

    const lowFee = makeSponsoredFrames(249_999n);
    const r4 = validateSponsoredFrameSweep(SENDER, lowFee, policy, "private-builder");
    assert.equal(r4.ok, false);
    if (!r4.ok) assert.equal(r4.code, "fee-below-quote");

    const trailing = [
      ...makeSponsoredFrames(),
      { mode: FRAME_MODE.VERIFY, flags: 0, target: SPONSOR, limits: { execution: 10_000n, state: 0n }, value: 0n, data: "0x" } as RelayFrame,
    ];
    const r5 = validateSponsoredFrameSweep(SENDER, trailing, policy, "private-builder");
    assert.equal(r5.ok, false);
    if (!r5.ok) assert.equal(r5.code, "verify-after-payer");
  });

  it("submits validated sponsored sweep exclusively via private builder transport", async () => {
    const sent: Hex[] = [];
    const expectedHash = ("0x" + "ab".repeat(32)) as Hex;
    const res = await submitSponsoredFrameSweepPrivate({
      sender: SENDER,
      frames: makeSponsoredFrames(),
      rawTx: "0x06f800",
      policy,
      transport: {
        async sendPrivateRawTransaction(rawTx) {
          sent.push(rawTx);
          return expectedHash;
        },
      },
    });
    assert.equal(res.txHash, expectedHash);
    assert.deepEqual(sent, ["0x06f800"]);
    assert.equal(res.validation.route, "private-builder");

    await assert.rejects(
      () =>
        submitSponsoredFrameSweepPrivate({
          sender: SENDER,
          frames: makeSponsoredFrames(),
          rawTx: "0x02f800",
          policy,
          transport: { async sendPrivateRawTransaction() { return expectedHash; } },
        }),
      /type 0x06/,
    );
  });
});
