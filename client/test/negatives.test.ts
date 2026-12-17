import { test } from "node:test";
import assert from "node:assert/strict";
import { concat, encodeAbiParameters, encodePacked, getAddress, keccak256, toBytes, type Address, type Hex } from "viem";
import { BadRequest, parseRelayRequest } from "../src/schema.js";
import { withdrawalDigest } from "../src/wallet.js";

/**
 * Client mirror of test/WithdrawalNegatives.t.sol. Same seed, same 25 cases, same pins.
 * Path 1: parseRelayRequest must accept every in-width mutation and reject every dirty word, as the
 * contract's calldata ABI validator does. Path 2: viem withdrawalDigest of the accepted cases must hash to
 * the DIGESTS_HASH that StealthForwarder.hashWithdrawal produced in the Foundry test.
 */
const SEED = keccak256(toBytes("eph-relay/withdrawal-negatives/v1"));
const CORPUS_HASH = "0x0b4b3597a6ac2099ba315a1135f5a86d6c84623b5d1ea08b2659f1ef396f75f0";
const DIGESTS_HASH = "0x700040eef0a71e877dc47604f5e86a6898c09e5298743a92627a859bacfb25b7";

// Foundry fixture, fixed in WithdrawalNegativesTest.setUp and independent of test/Base.t.sol deployment order:
// forwarder and token at the low 20 bytes of keccak256 of fixed labels, block.timestamp 1765000000, chain 31337.
// Re-pin: `forge test --mt testPrintPins -vv` prints CORPUS_HASH and DIGESTS_HASH.
const CHAIN_ID = 31337;
const FORWARDER: Address = "0x3BA1984f7B16e501DaF594E916d62F294c37f287";
const TOKEN: Address = "0x5f1D68aDDeed5b20eAbd3b1542B936632e0189bd";
const NOW = 1_765_000_000n;
const BASE: bigint[] = [
  0xe05fcC23807536bEe418f142D19fa0d21BB0cfF7n, // stealth
  BigInt(TOKEN), // token
  50_000n * 10n ** 18n, // amount
  0x006217c47ffA5Eb3F3c92247ffFE22AD998242c5n, // recipient
  500n * 10n ** 18n, // maxFee
  7n, // nonce
  NOW - 3600n, // notBefore
  NOW + 86400n, // deadline
  0x6E9972213BF459853FA33E28Ab7219e9157C8d02n, // exclusiveRelayer
  NOW + 3600n, // exclusiveUntil
];
const NAMES = ["stealth", "token", "amount", "recipient", "maxFee", "nonce", "notBefore", "deadline", "exclusiveRelayer", "exclusiveUntil"];
const BITS = [160n, 160n, 256n, 160n, 256n, 256n, 64n, 64n, 160n, 64n];

type Case = { kind: "control" | "flip" | "dirty" | "top"; word: number; mask: bigint };

function rand(i: number, kind: number): bigint {
  return BigInt(keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }, { type: "uint256" }], [SEED, BigInt(i), BigInt(kind)])));
}

function generate(): Case[] {
  const cs: Case[] = [{ kind: "control", word: 0xff, mask: 0n }];
  for (let i = 0; i < 10; i++) cs.push({ kind: "flip", word: i, mask: 1n << rand(i, 0) % BITS[i] });
  for (let i = 0; i < 10; i++) {
    if (BITS[i] === 256n) continue;
    cs.push({ kind: "dirty", word: i, mask: 1n << (BITS[i] + (rand(i, 1) % (255n - BITS[i]))) });
    cs.push({ kind: "top", word: i, mask: 1n << 255n });
  }
  return cs;
}

const corpusHash = (cs: Case[]): Hex => keccak256(concat(cs.map((c) => encodePacked(["uint8", "uint256"], [c.word, c.mask]))));

function body(words: bigint[]) {
  const w: Record<string, string> = {};
  words.forEach((v, i) => {
    w[NAMES[i]] = BITS[i] === 160n ? `0x${v.toString(16).padStart(v >> 160n ? 64 : 40, "0")}` : v.toString();
  });
  const z32 = `0x${"00".repeat(32)}`;
  return {
    withdrawal: w,
    stealthSig: `0x${"11".repeat(65)}`,
    pull: { mode: "0", permitDeadline: "0", v: "27", r: z32, s: z32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
  };
}

test("negative corpus: fixed fixture addresses come from their labels", () => {
  const low20 = (label: string) => getAddress(`0x${keccak256(toBytes(label)).slice(-40)}`);
  assert.equal(low20("eph-relay/withdrawal-negatives/forwarder"), FORWARDER);
  assert.equal(low20("eph-relay/withdrawal-negatives/token"), TOKEN);
});

test("negative corpus: same seed gives the same corpus", () => {
  const a = generate();
  assert.equal(a.length, 25);
  assert.equal(corpusHash(a), corpusHash(generate()));
  assert.equal(corpusHash(a), CORPUS_HASH);
});

test("negative corpus: schema rejects exactly the dirty words, digests match Solidity", () => {
  const digests: Hex[] = [];
  let rejected = 0;
  for (const c of generate()) {
    const words = [...BASE];
    if (c.kind !== "control") words[c.word] ^= c.mask;
    if (c.kind === "dirty" || c.kind === "top") {
      assert.throws(() => parseRelayRequest(body(words)), BadRequest, `${NAMES[c.word]} ${c.kind} accepted`);
      rejected++;
      continue;
    }
    const req = parseRelayRequest(body(words));
    for (let i = 0; i < 10; i++) {
      const got = req.withdrawal[NAMES[i] as keyof typeof req.withdrawal];
      assert.equal(BITS[i] === 160n ? BigInt(getAddress(got as Address)) : got, words[i]);
    }
    digests.push(withdrawalDigest(CHAIN_ID, FORWARDER, req.withdrawal));
  }
  assert.equal(rejected, 14);
  assert.equal(digests.length, 11);
  assert.equal(new Set(digests).size, 11);
  assert.equal(keccak256(concat(digests)), DIGESTS_HASH);
});
