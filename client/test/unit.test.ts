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

test("classifySignerCode: absent code is empty", () => {
  assert.equal(classifySignerCode(null), "empty");
  assert.equal(classifySignerCode(undefined), "empty");
  assert.equal(classifySignerCode("0x"), "empty");
  // Not a valid Hex, but a falsy value must not be read as contract code.
  assert.equal(classifySignerCode("" as `0x${string}`), "empty");
});

test("classifySignerCode: hex case does not change the class", () => {
  assert.equal(classifySignerCode(`0xEF0100${"AB".repeat(20)}`), "delegated-ecdsa-enabled");
  assert.equal(classifySignerCode(`0xEf0100${"ab".repeat(20)}`), "delegated-ecdsa-enabled");
  assert.equal(classifySignerCode(`0xEF0101${"AB".repeat(20)}`), "delegated-ecdsa-disabled");
  assert.equal(classifySignerCode(`0xeF0101${"ab".repeat(20)}`), "delegated-ecdsa-disabled");
  // A mixed-case delegate address is still exactly 20 bytes.
  assert.equal(classifySignerCode(`0xef0100${"aB".repeat(20)}`), "delegated-ecdsa-enabled");
});

test("classifySignerCode: 0xef0100 and 0xef0101 need exactly 23 bytes", () => {
  for (const ver of ["00", "01"]) {
    const ok = ver === "00" ? "delegated-ecdsa-enabled" : "delegated-ecdsa-disabled";
    assert.equal(classifySignerCode(`0xef01${ver}${d}`), ok, `23 bytes, version ${ver}`);
    assert.equal(classifySignerCode(`0xef01${ver}${d}00`), "contract", `24 bytes, version ${ver}`);
    assert.equal(classifySignerCode(`0xef01${ver}${d.slice(2)}`), "contract", `22 bytes, version ${ver}`);
    assert.equal(classifySignerCode(`0xef01${ver}`), "contract", `indicator without an address, version ${ver}`);
    assert.equal(classifySignerCode(`0xef01${ver}${"11".repeat(32)}`), "contract", `35 bytes, version ${ver}`);
  }
});

test("classifySignerCode: 23-byte code with an unknown version byte is contract code", () => {
  for (const ver of ["02", "03", "10", "ff"]) {
    assert.equal(classifySignerCode(`0xef01${ver}${d}`), "contract", `version ${ver}`);
  }
  // Wrong magic byte or wrong second byte, with a valid version byte and length.
  assert.equal(classifySignerCode(`0xee0100${d}`), "contract");
  assert.equal(classifySignerCode(`0xef0000${d}`), "contract");
  assert.equal(classifySignerCode(`0xef0001${d}`), "contract");
});

test("classifySignerCode: an odd-length hex string is contract code, not a delegation indicator", () => {
  // 0xef0100 plus 39 hex digits: 45 digits in all, one short of 46.
  assert.equal(classifySignerCode(`0xef0100${d.slice(0, -1)}` as `0x${string}`), "contract");
  // 47 digits, one over.
  assert.equal(classifySignerCode(`0xef0100${d}0` as `0x${string}`), "contract");
});

test("classifySignerCode: the classifier checks the prefix and length, not the delegate address", () => {
  // A delegation to the zero address is what EIP-7702 uses to clear a delegation, so eth_getCode never returns it;
  // if one ever came back, the classifier still reads it as an ECDSA-enabled indicator.
  assert.equal(classifySignerCode(`0xef0100${"00".repeat(20)}`), "delegated-ecdsa-enabled");
  assert.equal(classifySignerCode(`0xef0101${"00".repeat(20)}`), "delegated-ecdsa-disabled");
  assert.equal(classifySignerCode(`0xef0100${"ff".repeat(20)}`), "delegated-ecdsa-enabled");
});

test("classifySignerCode: short or ordinary code is contract code", () => {
  assert.equal(classifySignerCode("0x00"), "contract");
  assert.equal(classifySignerCode("0xef"), "contract");
  assert.equal(classifySignerCode("0xef01"), "contract");
  assert.equal(classifySignerCode(`0x6080604052${"00".repeat(18)}`), "contract", "23 bytes of ordinary code");
});

test("classifySignerCode: each class maps to the expected ecrecoverAllowed answer", () => {
  assert.equal(ecrecoverAllowed(classifySignerCode(`0xef0100${d}`)), true);
  assert.equal(ecrecoverAllowed(classifySignerCode(`0xef0101${d}`)), false);
  assert.equal(ecrecoverAllowed(classifySignerCode(`0xef0102${d}`)), false, "unknown version is treated as contract code");
  assert.equal(ecrecoverAllowed(classifySignerCode(null)), true);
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
