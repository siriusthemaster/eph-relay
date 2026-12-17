import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { hashTypedData, type Address, type Hex } from "viem";
import { withdrawalDigest } from "../src/wallet.js";
import { receiptTypes, voucherTypes, type Withdrawal } from "../src/types.js";

// Shared EIP-712 fixture (C-031 row 16): test/fixtures/eip712-digests.json holds fixed inputs and the digests that
// StealthForwarder.hashWithdrawal, RelayerRegistry.hashReceipt and GasTank.hashVoucher return for them
// (checked by test/PublicHardening.t.sol test_digestFixture). Here the client computes the same three digests.

const fx = JSON.parse(readFileSync(fileURLToPath(new URL("../../test/fixtures/eip712-digests.json", import.meta.url)), "utf8"));
const chainId = Number(fx.chainId);
const fw = fx.withdrawal;
const w: Withdrawal = {
  stealth: fw.stealth, token: fw.token, amount: BigInt(fw.amount), recipient: fw.recipient, maxFee: BigInt(fw.maxFee),
  nonce: BigInt(fw.nonce), notBefore: BigInt(fw.notBefore), deadline: BigInt(fw.deadline),
  exclusiveRelayer: fw.exclusiveRelayer, exclusiveUntil: BigInt(fw.exclusiveUntil),
};

test("digest fixture: withdrawalDigest matches StealthForwarder.hashWithdrawal", () => {
  assert.equal(withdrawalDigest(chainId, fx.forwarder as Address, w), fx.withdrawalDigest);
});

test("digest fixture: Receipt digest (as Relayer.receipt signs it) matches RelayerRegistry.hashReceipt", () => {
  const d = hashTypedData({
    domain: { name: "ephemeral RelayerRegistry", version: "1", chainId, verifyingContract: fx.registry as Address },
    types: receiptTypes,
    primaryType: "Receipt",
    message: { relayer: fx.receipt.relayer as Address, withdrawal: fx.withdrawalDigest as Hex, relayBy: BigInt(fx.receipt.relayBy) },
  });
  assert.equal(d, fx.receiptDigest);
});

test("digest fixture: Voucher digest (as the integrator scripts sign it) matches GasTank.hashVoucher", () => {
  const v = fx.voucher;
  const d = hashTypedData({
    domain: { name: "ephemeral GasTank", version: "1", chainId, verifyingContract: fx.tank as Address },
    types: voucherTypes,
    primaryType: "Voucher",
    message: {
      integrator: v.integrator as Address, withdrawal: fx.withdrawalDigest as Hex, maxChargeWei: BigInt(v.maxChargeWei),
      maxGasPrice: BigInt(v.maxGasPrice), payIn: Number(v.payIn), deadline: BigInt(v.deadline),
    },
  });
  assert.equal(d, fx.voucherDigest);
});

test("digest fixture: a one field change moves every digest (the fixture is not trivially satisfied)", () => {
  assert.notEqual(withdrawalDigest(chainId, fx.forwarder as Address, { ...w, nonce: w.nonce - 1n }), fx.withdrawalDigest);
  assert.notEqual(withdrawalDigest(chainId + 1, fx.forwarder as Address, w), fx.withdrawalDigest);
});
