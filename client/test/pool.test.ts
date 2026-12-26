import { test } from "node:test";
import assert from "node:assert/strict";
import { privateKeyToAccount, generatePrivateKey } from "viem/accounts";
import { buildPoolWithdrawal, privacyPoolsSinkAddress, PRIVACY_POOLS_ENTRYPOINT_MAINNET } from "../src/pool.js";
import { ZERO } from "../src/types.js";

const S = {
  sink: "0x2222222222222222222222222222222222222222",
  impl: "0x1111111111111111111111111111111111111111",
  entrypoint: PRIVACY_POOLS_ENTRYPOINT_MAINNET,
} as const;

test("offline clone address matches the Solidity vector (test/SinkVector.t.sol)", () => {
  const a = privacyPoolsSinkAddress(S, { precommitment: 0x1234n, recovery: "0x3333333333333333333333333333333333333333" });
  assert.equal(a, "0xb5eD2772eCBE8224d5c33529eCE438F26C7A765b");
});

test("another precommitment or recovery gives another address", () => {
  const r = "0x3333333333333333333333333333333333333333" as const;
  const a = privacyPoolsSinkAddress(S, { precommitment: 1n, recovery: r });
  assert.notEqual(a, privacyPoolsSinkAddress(S, { precommitment: 2n, recovery: r }));
  assert.notEqual(a, privacyPoolsSinkAddress(S, { precommitment: 1n, recovery: ZERO }));
});

function base(stealth: `0x${string}`, amount: bigint, maxFee: bigint) {
  return { stealth, token: "0x00000000000000000000000000000000000000aa" as const, amount, maxFee, nonce: 1n, notBefore: 0n, deadline: 2n ** 40n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
}

test("buildPoolWithdrawal sets recipient to the clone and returns sink params", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  const { withdrawal, sink } = buildPoolWithdrawal(base(s.address, 100_000_000n, 1_000_000n), S, { precommitment: 7n, recovery: s.address }, 25_000_000n);
  assert.equal(withdrawal.recipient, privacyPoolsSinkAddress(S, { precommitment: 7n, recovery: s.address }));
  assert.equal(sink.address, S.sink);
  assert.equal(sink.params.length, 2 + 128);
});

test("buildPoolWithdrawal refuses a deposit that could fall below the pool minimum", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  assert.throws(() => buildPoolWithdrawal(base(s.address, 25_000_000n, 1n), S, { precommitment: 7n, recovery: s.address }, 25_000_000n));
});

test("buildPoolWithdrawal refuses a recovery address other than the stealth address", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  assert.throws(() => buildPoolWithdrawal(base(s.address, 100n, 0n), S, { precommitment: 7n, recovery: "0x3333333333333333333333333333333333333333" }));
});

const MIN = 25_000_000n;
const note = (s: `0x${string}`) => ({ precommitment: 7n, recovery: s });

test("buildPoolWithdrawal accepts amount minus maxFee exactly equal to the pool minimum", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  const { withdrawal } = buildPoolWithdrawal(base(s.address, MIN + 1_000n, 1_000n), S, note(s.address), MIN);
  assert.equal(withdrawal.amount - withdrawal.maxFee, MIN);
  assert.equal(withdrawal.recipient, privacyPoolsSinkAddress(S, note(s.address)));
});

test("buildPoolWithdrawal refuses amount minus maxFee one unit below the pool minimum", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  assert.throws(
    () => buildPoolWithdrawal(base(s.address, MIN + 1_000n - 1n, 1_000n), S, note(s.address), MIN),
    /below the pool minimum 25000000/,
  );
});

test("buildPoolWithdrawal pool minimum check uses the worst case fee, not zero", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  // The amount alone clears the minimum, but amount - maxFee does not.
  assert.throws(() => buildPoolWithdrawal(base(s.address, MIN, 1n), S, note(s.address), MIN), /below the pool minimum/);
  // With maxFee 0 the same amount is accepted: the boundary is amount - maxFee >= minDeposit.
  assert.doesNotThrow(() => buildPoolWithdrawal(base(s.address, MIN, 0n), S, note(s.address), MIN));
});

test("buildPoolWithdrawal with the default minimum refuses a maxFee above the amount", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  // amount - maxFee is negative, which is below the default minimum of 0.
  assert.throws(() => buildPoolWithdrawal(base(s.address, 100n, 101n), S, note(s.address)), /below the pool minimum 0/);
});

test("buildPoolWithdrawal with the default minimum of 0 accepts maxFee equal to the amount (recorded behaviour)", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  // Current behaviour: a worst-case deposit of exactly 0 passes when the caller leaves minDeposit at its default.
  // Callers should pass Entrypoint.assetConfig(token).minimumDepositAmount, as the doc comment says.
  const { withdrawal } = buildPoolWithdrawal(base(s.address, 100n, 100n), S, note(s.address));
  assert.equal(withdrawal.amount - withdrawal.maxFee, 0n);
});

test("buildPoolWithdrawal accepts the stealth address as recovery in lowercase or checksummed form", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  for (const recovery of [s.address.toLowerCase() as `0x${string}`, s.address]) {
    assert.doesNotThrow(() => buildPoolWithdrawal(base(s.address, MIN, 0n), S, { precommitment: 7n, recovery }, MIN));
  }
});

test("buildPoolWithdrawal rejects an all-uppercase recovery address as invalid (recorded behaviour)", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  const upper = `0x${s.address.slice(2).toUpperCase()}` as `0x${string}`;
  // viem's getAddress validates the checksum, and an all-uppercase string does not match it.
  assert.throws(() => buildPoolWithdrawal(base(s.address, MIN, 0n), S, { precommitment: 7n, recovery: upper }, MIN), /is invalid/);
});

test("buildPoolWithdrawal checks the pool minimum before the recovery address", () => {
  const s = privateKeyToAccount(generatePrivateKey());
  const other = "0x3333333333333333333333333333333333333333" as const;
  assert.throws(() => buildPoolWithdrawal(base(s.address, 1n, 1n), S, { precommitment: 7n, recovery: other }, MIN), /below the pool minimum/);
  assert.throws(() => buildPoolWithdrawal(base(s.address, MIN, 0n), S, { precommitment: 7n, recovery: other }, MIN), /recovery should be the stealth address/);
});
