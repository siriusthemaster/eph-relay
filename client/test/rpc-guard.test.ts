import test from "node:test";
import assert from "node:assert/strict";
import {
  RpcNullResponseError,
  requireRpcArray,
  requireRpcBigInt,
  requireRpcBoolean,
  requireRpcCode,
} from "../src/rpcGuard.js";
import { viemOps } from "../src/watcher.js";

test("requireRpcArray rejects null, undefined, and non-arrays without coercing to []", () => {
  assert.deepEqual(requireRpcArray([]), []);
  assert.throws(() => requireRpcArray(null), RpcNullResponseError);
  assert.throws(() => requireRpcArray(undefined), RpcNullResponseError);
  assert.throws(() => requireRpcArray({}), RpcNullResponseError);
});

test("requireRpcBigInt rejects null, undefined, and non-bigint values", () => {
  assert.equal(requireRpcBigInt(0n, "eth_blockNumber"), 0n);
  assert.equal(requireRpcBigInt(42n, "eth_blockNumber"), 42n);
  assert.throws(() => requireRpcBigInt(null, "eth_blockNumber"), RpcNullResponseError);
  assert.throws(() => requireRpcBigInt(undefined, "eth_blockNumber"), RpcNullResponseError);
  assert.throws(() => requireRpcBigInt(42, "eth_blockNumber"), RpcNullResponseError);
});

test("requireRpcBoolean rejects null, undefined, and non-booleans", () => {
  assert.equal(requireRpcBoolean(false, "challengeRebutted"), false);
  assert.equal(requireRpcBoolean(true, "challengeRebutted"), true);
  assert.throws(() => requireRpcBoolean(null, "challengeRebutted"), RpcNullResponseError);
  assert.throws(() => requireRpcBoolean(undefined, "challengeRebutted"), RpcNullResponseError);
  assert.throws(() => requireRpcBoolean(0, "challengeRebutted"), RpcNullResponseError);
});

test("requireRpcCode allows undefined (viem EOA) and valid hex, rejects null/malformed", () => {
  assert.equal(requireRpcCode(undefined), undefined);
  assert.equal(requireRpcCode("0x"), "0x");
  assert.equal(requireRpcCode("0xef01001111111111111111111111111111111111111111"), "0xef01001111111111111111111111111111111111111111");
  assert.throws(() => requireRpcCode(null), RpcNullResponseError);
  assert.throws(() => requireRpcCode("0x123"), RpcNullResponseError);
});

test("viemOps fails closed when getLogs, getBlockNumber, or readContract returns null", async () => {
  const fakeRelayer: any = {
    address: "0x1111111111111111111111111111111111111111",
    cfg: {
      registry: "0x2222222222222222222222222222222222222222",
      forwarder: "0x3333333333333333333333333333333333333333",
    },
    pub: {
      getBlockNumber: async () => null,
      getLogs: async () => null,
      readContract: async () => null,
      getBlock: async () => null,
      estimateFeesPerGas: async () => ({ maxFeePerGas: null }),
    },
    wallet: { account: "0x1111111111111111111111111111111111111111" },
  };
  const ops = viemOps(fakeRelayer, "0x4444444444444444444444444444444444444444", { onExecutable: false });
  await assert.rejects(() => ops.blockNumber(), RpcNullResponseError);
  await assert.rejects(() => ops.challengedLogs(1n, 10n), RpcNullResponseError);
  await assert.rejects(() => ops.status({ digest: "0x01" } as any), RpcNullResponseError);
  await assert.rejects(() => ops.now(), RpcNullResponseError);
  await assert.rejects(() => ops.giveUpAt({} as any, 100n), RpcNullResponseError);
  await assert.rejects(() => ops.maxFeePerGas(), RpcNullResponseError);
});
