// viemOps answers from one EOA. When an answer is stuck in the mempool, the retry must replace it at the same nonce:
// a second tx at the next nonce cannot be mined first, so the challenge window would end and the bond would be slashed.
// The fake node counts pooled txs in the "pending" nonce, as geth does. No network.
import { test } from "node:test";
import assert from "node:assert/strict";
import { TransactionNotFoundError, type Hex } from "viem";
import { EMPTY_PULL, Mode, ZERO } from "../src/types.js";
import { viemOps, type ChallengeEvent } from "../src/watcher.js";

const GWEI = 10n ** 9n;
const ME = "0x00000000000000000000000000000000000000aa" as const;
type Tx = { nonce: number; maxFeePerGas: bigint; maxPriorityFeePerGas: bigint; hash: Hex; via: "prove" | "execute" };

const ev = (n: number): ChallengeEvent => ({
  digest: `0x${n.toString(16).padStart(64, "0")}`,
  relayer: ME,
  withdrawal: { stealth: ZERO, token: ZERO, amount: 1n, recipient: ZERO, maxFee: 1n, nonce: BigInt(n), notBefore: 0n, deadline: 10n ** 10n, exclusiveRelayer: ZERO, exclusiveUntil: 0n },
  stealthSig: "0x",
  pull: { ...EMPTY_PULL, mode: Mode.PERMIT },
  blockNumber: 1n,
  txHash: `0x${(1000 + n).toString(16).padStart(64, "0")}`,
});

function node() {
  const s = { mined: 5, pool: [] as Tx[], sent: [] as Tx[], fee: 10n * GWEI, tip: GWEI, lookupError: undefined as Error | undefined, sendError: undefined as Error | undefined };
  const push = (via: Tx["via"], x: Omit<Tx, "hash" | "via">): Hex => {
    if (s.sendError) throw s.sendError;
    const old = s.pool.find((p) => p.nonce === x.nonce);
    // geth: both fees must rise by 10% or the replacement is refused.
    if (old && (x.maxFeePerGas * 10n < old.maxFeePerGas * 11n || x.maxPriorityFeePerGas * 10n < old.maxPriorityFeePerGas * 11n)) throw new Error("replacement transaction underpriced");
    const tx: Tx = { nonce: x.nonce, maxFeePerGas: x.maxFeePerGas, maxPriorityFeePerGas: x.maxPriorityFeePerGas, via, hash: `0x${(s.sent.length + 1).toString(16).padStart(64, "0")}` };
    s.pool = [...s.pool.filter((p) => p !== old), tx];
    s.sent.push(tx);
    return tx.hash;
  };
  const pub = {
    estimateFeesPerGas: async () => ({ maxFeePerGas: s.fee, maxPriorityFeePerGas: s.tip }),
    getTransactionCount: async ({ blockTag }: { blockTag: string }) => {
      let n = s.mined;
      if (blockTag === "pending") while (s.pool.some((p) => p.nonce === n)) n++;
      return n;
    },
    getTransaction: async ({ hash }: { hash: Hex }) => {
      if (s.lookupError) throw s.lookupError;
      const tx = s.pool.find((p) => p.hash === hash);
      if (!tx) throw new TransactionNotFoundError({ hash });
      return tx;
    },
  };
  // Like viem: without an explicit nonce the wallet takes the pending one.
  const send = async (via: Tx["via"], x: Partial<Tx> = {}) =>
    push(via, { nonce: x.nonce ?? (await pub.getTransactionCount({ blockTag: "pending" })), maxFeePerGas: x.maxFeePerGas ?? s.fee, maxPriorityFeePerGas: x.maxPriorityFeePerGas ?? s.tip });
  const relayer = {
    pub,
    address: ME,
    cfg: { registry: ZERO, forwarder: ZERO },
    wallet: { account: ME, writeContract: (x: Tx) => send("prove", x) },
    challengeFee: () => 1n,
    submit: (_r: unknown, _f: bigint, slot?: Tx) => send("execute", slot),
  };
  return { s, ops: viemOps(relayer as never, ZERO) };
}

test("stuck rebuttal: the retry replaces it at the same nonce and raises both fees even when the market did not move", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.deepEqual(s.sent.map((t) => t.nonce), [5, 5]);
  assert.equal(s.pool.length, 1);
  assert.equal(s.sent[1]!.maxFeePerGas, 11_250_000_000n);
  assert.equal(s.sent[1]!.maxPriorityFeePerGas, 1_125_000_000n);
});

test("stuck rebuttal: the current market fee is used when it is above the minimum bump", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 300n * GWEI);
  await ops.sendProve(ev(1), 1n, 200n * GWEI, 300n * GWEI);
  assert.deepEqual(s.sent.map((t) => [t.nonce, t.maxFeePerGas]), [[5, 10n * GWEI], [5, 200n * GWEI]]);
});

test("replacement fee cap: exactly at the cap is sent, one wei below it throws and sends nothing", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  await assert.rejects(ops.sendProve(ev(1), 1n, s.fee, 11_250_000_000n - 1n), /above the cap/);
  assert.equal(s.sent.length, 1);
  await ops.sendProve(ev(1), 1n, s.fee, 11_250_000_000n);
  assert.equal(s.sent.length, 2);
});

test("a stuck relay is replaced too, also by a rebuttal once the withdrawal stops being executable", async () => {
  const { s, ops } = node();
  await ops.execute!(ev(1), 300n * GWEI);
  await ops.execute!(ev(1), 300n * GWEI);
  await ops.sendProve(ev(1), 1n, s.fee, 300n * GWEI);
  assert.deepEqual(s.sent.map((t) => [t.via, t.nonce]), [["execute", 5], ["execute", 5], ["prove", 5]]);
  assert.equal(s.pool.length, 1);
});

test("another challenge never replaces the stuck tx: it takes the next nonce", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  await ops.sendProve(ev(2), 1n, s.fee, 50n * GWEI);
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.deepEqual(s.sent.map((t) => t.nonce), [5, 6, 5]);
});

test("a mined (reverted) answer is not replaced: the retry takes a new nonce at the plain fee", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  s.pool = [];
  s.mined = 6;
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.deepEqual(s.sent.map((t) => [t.nonce, t.maxFeePerGas]), [[5, 10n * GWEI], [6, 10n * GWEI]]);
});

test("a dropped answer whose nonce went to another tx of this EOA: that tx is left alone", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  s.pool = [{ nonce: 5, maxFeePerGas: GWEI, maxPriorityFeePerGas: 1n, hash: "0xff", via: "execute" }];
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.equal(s.sent[1]!.nonce, 6);
  assert.ok(s.pool.some((t) => t.hash === "0xff"));
});

test("an RPC error while looking up the stuck tx is not read as dropped: nothing is sent", async () => {
  const { s, ops } = node();
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  s.lookupError = new Error("fetch failed");
  await assert.rejects(ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI), /fetch failed/);
  assert.equal(s.sent.length, 1);
});

test("a send that failed does not claim a nonce, so the retry pays the plain fee", async () => {
  const { s, ops } = node();
  s.sendError = new Error("insufficient funds");
  await assert.rejects(ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI), /insufficient funds/);
  s.sendError = undefined;
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.deepEqual(s.sent.map((t) => [t.nonce, t.maxFeePerGas]), [[5, 10n * GWEI]]);
});

test("the tip never exceeds maxFeePerGas", async () => {
  const { s, ops } = node();
  s.tip = 20n * GWEI;
  await ops.sendProve(ev(1), 1n, s.fee, 50n * GWEI);
  assert.equal(s.sent[0]!.maxPriorityFeePerGas, s.sent[0]!.maxFeePerGas);
});
