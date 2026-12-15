import { test } from "node:test";
import assert from "node:assert/strict";
import { privateKeyToAccount, generatePrivateKey } from "viem/accounts";
import { recoverTypedDataAddress } from "viem";
import { randomNotBefore, signWithdrawal, forwarderDomain } from "../src/wallet.js";
import { withdrawalTypes, ZERO, type Withdrawal } from "../src/types.js";

const fwd = "0x00000000000000000000000000000000000000f1" as const;

function w(stealth: `0x${string}`): Withdrawal {
  return { stealth, token: "0x00000000000000000000000000000000000000aa", amount: 10n ** 18n, recipient: "0x00000000000000000000000000000000000000bb", maxFee: 10n ** 16n, nonce: 1n, notBefore: 0n, deadline: 2n ** 40n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
}

test("withdrawal signature recovers to the stealth address", async () => {
  const s = privateKeyToAccount(generatePrivateKey());
  const msg = w(s.address);
  const sig = await signWithdrawal(s, 11155111, fwd, msg);
  const rec = await recoverTypedDataAddress({ domain: forwarderDomain(11155111, fwd), types: withdrawalTypes, primaryType: "Withdrawal", message: msg, signature: sig });
  assert.equal(rec, s.address);
});

test("refuses to sign for another address", async () => {
  const s = privateKeyToAccount(generatePrivateKey());
  await assert.rejects(signWithdrawal(s, 1, fwd, w("0x00000000000000000000000000000000000000cc")));
});

test("random delay stays inside the chosen range", () => {
  for (let i = 0; i < 1000; i++) {
    const t = randomNotBefore(1000n, 60, 3600);
    assert.ok(t >= 1060n && t <= 4600n);
  }
});

import { classifySignerCode, ecrecoverAllowed, RestrictedSignerError } from "../src/signerClass.js";

const d = "11".repeat(20);
test("EIP-8151 signer code classes", () => {
  assert.equal(classifySignerCode(undefined), "empty");
  assert.equal(classifySignerCode("0x"), "empty");
  assert.equal(classifySignerCode(`0xef0100${d}`), "delegated-ecdsa-enabled");
  assert.equal(classifySignerCode(`0xEF0100${d}`), "delegated-ecdsa-enabled");
  assert.equal(classifySignerCode(`0xef0101${d}`), "delegated-ecdsa-disabled");
  assert.equal(classifySignerCode(`0xef0200${d}`), "contract");
  assert.equal(classifySignerCode(`0xef0100${d}00`), "contract", "24 bytes is not an indicator");
  assert.equal(classifySignerCode(`0xef0100${d.slice(2)}`), "contract", "22 bytes is not an indicator");
  assert.equal(classifySignerCode("0x6000"), "contract");
});

test("only empty and ECDSA-enabled delegation keep ecrecover", () => {
  assert.equal(ecrecoverAllowed("empty"), true);
  assert.equal(ecrecoverAllowed("delegated-ecdsa-enabled"), true);
  assert.equal(ecrecoverAllowed("delegated-ecdsa-disabled"), false);
  assert.equal(ecrecoverAllowed("contract"), false);
});

test("RestrictedSignerError names the address and class", () => {
  const e = new RestrictedSignerError("0x00000000000000000000000000000000000000cc", "delegated-ecdsa-disabled");
  assert.match(e.message, /0xef0101|EIP-8151/);
  assert.match(e.message, /delegated-ecdsa-disabled/);
});

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

test("client source passes no fixed gas to the forwarder except an estimate with headroom", () => {
  const src = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "..", "src", "relayer.ts"), "utf8");
  const gasLiterals = [...src.matchAll(/\bgas\s*:\s*(\d[\d_]*n?)/g)];
  assert.equal(gasLiterals.length, 0, "no literal gas value in relayer.ts");
  assert.match(src, /estimateContractGas/);
});
