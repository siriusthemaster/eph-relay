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
