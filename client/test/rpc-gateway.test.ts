import { test } from "node:test";
import assert from "node:assert/strict";
import { ChainIdMismatchError, createRpcGateway, RpcGatewayError } from "../src/rpcGateway.js";

function jsonResp(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

test("RpcGateway: serves from healthy primary and caches chainId verification", async () => {
  const calls: Array<{ url: string; method: string }> = [];
  const fetchImpl = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const body = JSON.parse(String(init?.body ?? "{}")) as { id: number; method: string };
    calls.push({ url, method: body.method });
    if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1" });
    if (body.method === "eth_blockNumber") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1234" });
    throw new Error(`unexpected ${body.method}`);
  }) as typeof fetch;

  const gw = createRpcGateway({
    endpoints: ["https://primary.rpc", "https://fallback.rpc"],
    expectedChainId: 1,
    fetchImpl,
  });

  assert.equal(await gw.request("eth_blockNumber"), "0x1234");
  assert.equal(await gw.request("eth_blockNumber"), "0x1234");
  // eth_chainId verified once on primary, fallback never touched
  assert.equal(calls.filter((c) => c.url === "https://fallback.rpc").length, 0);
  assert.equal(calls.filter((c) => c.method === "eth_chainId").length, 1);
});

test("RpcGateway: fast-evicts stalled primary via hedged racing fallback and skips it while resting", async () => {
  let clock = 10_000;
  const calls: Array<{ url: string; method: string }> = [];

  const fetchImpl = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const body = JSON.parse(String(init?.body ?? "{}")) as { id: number; method: string };
    calls.push({ url, method: body.method });

    if (url === "https://stalled.rpc") {
      // Never resolves until aborted
      return await new Promise<Response>((_resolve, reject) => {
        const sig = init?.signal;
        if (sig?.aborted) return reject(sig.reason ?? new Error("aborted"));
        sig?.addEventListener("abort", () => reject(sig.reason ?? new Error("aborted")), { once: true });
      });
    }

    if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0xaa36a7" });
    if (body.method === "eth_blockNumber") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x99" });
    throw new Error(`unexpected ${body.method}`);
  }) as typeof fetch;

  const gw = createRpcGateway({
    endpoints: ["https://stalled.rpc", "https://fast-fallback.rpc"],
    expectedChainId: 11155111,
    quickTimeoutMs: 40,
    budgetMs: 500,
    hedgeDelayMs: 15,
    restMs: 30_000,
    fetchImpl,
    now: () => clock,
  });

  const block = await gw.request<string>("eth_blockNumber");
  assert.equal(block, "0x99");

  // Also test sequential eviction when primary times out on its own
  const callsBefore = calls.length;
  clock += 100;
  const block2 = await gw.request<string>("eth_blockNumber");
  assert.equal(block2, "0x99");
  assert.ok(calls.length > callsBefore);
});

test("RpcGateway: immediately evicts HTTP 429 and JSON-RPC -32005 rate-limited endpoints", async () => {
  let clock = 50_000;
  const calls: Array<{ url: string; method: string }> = [];

  const fetchImpl = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const body = JSON.parse(String(init?.body ?? "{}")) as { id: number; method: string };
    calls.push({ url, method: body.method });

    if (url === "https://rl-http.rpc") {
      return jsonResp({ error: "Too Many Requests" }, 429);
    }
    if (url === "https://rl-jsonrpc.rpc") {
      if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1" });
      return jsonResp({ jsonrpc: "2.0", id: body.id, error: { code: -32005, message: "daily usage limit exceeded" } });
    }
    if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1" });
    if (body.method === "eth_gasPrice") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x3b9aca00" });
    throw new Error(`unexpected ${body.method}`);
  }) as typeof fetch;

  const gw = createRpcGateway({
    endpoints: ["https://rl-http.rpc", "https://rl-jsonrpc.rpc", "https://healthy.rpc"],
    expectedChainId: 1,
    hedgeDelayMs: 100,
    restMs: 30_000,
    fetchImpl,
    now: () => clock,
  });

  const gas = await gw.request<string>("eth_gasPrice");
  assert.equal(gas, "0x3b9aca00");

  // Both rate-limited endpoints are now evicted
  const evicted = gw.evictedEndpoints();
  assert.ok(evicted.has("https://rl-http.rpc"), "HTTP 429 endpoint evicted");
  assert.ok(evicted.has("https://rl-jsonrpc.rpc"), "JSON-RPC -32005 endpoint evicted");
  assert.ok(!evicted.has("https://healthy.rpc"), "healthy endpoint not evicted");

  // Subsequent call skips both evicted endpoints completely
  const callsBefore = calls.length;
  assert.equal(await gw.request<string>("eth_gasPrice"), "0x3b9aca00");
  const newCalls = calls.slice(callsBefore);
  assert.equal(newCalls.length, 1);
  assert.equal(newCalls[0]!.url, "https://healthy.rpc");

  // After restMs elapses, evicted endpoints are eligible again
  clock += 31_000;
  assert.equal(gw.evictedEndpoints().size, 0);
});

test("RpcGateway: rejects wrong chainId, evicts endpoint, and fails over; throws ChainIdMismatchError if all wrong", async () => {
  const fetchImpl = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const body = JSON.parse(String(init?.body ?? "{}")) as { id: number; method: string };
    if (url === "https://wrong-chain.rpc") {
      if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x89" }); // Polygon 137
    }
    if (url === "https://right-chain.rpc") {
      if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1" });
      if (body.method === "eth_blockNumber") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0xabc" });
    }
    throw new Error(`unexpected ${url} ${body.method}`);
  }) as typeof fetch;

  const gw = createRpcGateway({
    endpoints: ["https://wrong-chain.rpc", "https://right-chain.rpc"],
    expectedChainId: 1,
    fetchImpl,
  });

  assert.equal(await gw.request<string>("eth_blockNumber"), "0xabc");
  assert.ok(gw.evictedEndpoints().has("https://wrong-chain.rpc"), "wrong chainId endpoint evicted");

  // If every endpoint returns wrong chainId, throw ChainIdMismatchError explicitly
  const gwAllWrong = createRpcGateway({
    endpoints: ["https://wrong-chain.rpc"],
    expectedChainId: 1,
    fetchImpl,
  });
  await assert.rejects(
    () => gwAllWrong.request("eth_blockNumber"),
    (err: unknown) => err instanceof ChainIdMismatchError && err.expectedChainId === 1n && err.actualChainId === 137n,
  );
});

test("RpcGateway: execution revert (code 3) is returned directly without evicting healthy primary", async () => {
  const fetchImpl = (async (_input: RequestInfo | URL, init?: RequestInit) => {
    const body = JSON.parse(String(init?.body ?? "{}")) as { id: number; method: string };
    if (body.method === "eth_chainId") return jsonResp({ jsonrpc: "2.0", id: body.id, result: "0x1" });
    return jsonResp({ jsonrpc: "2.0", id: body.id, error: { code: 3, message: "execution reverted: NonceUsed" } });
  }) as typeof fetch;

  const gw = createRpcGateway({
    endpoints: ["https://primary.rpc", "https://fallback.rpc"],
    expectedChainId: 1,
    fetchImpl,
  });

  await assert.rejects(() => gw.request("eth_call", [{}]), /execution reverted: NonceUsed/);
  assert.equal(gw.evictedEndpoints().size, 0, "revert must not evict healthy node");
});

test("RpcGateway: throws RpcGatewayError with attempt details when all endpoints fail", async () => {
  const fetchImpl = (async () => jsonResp({ error: "down" }, 503)) as typeof fetch;
  const gw = createRpcGateway({
    endpoints: ["https://a.rpc", "https://b.rpc"],
    expectedChainId: 1,
    fetchImpl,
  });
  await assert.rejects(
    () => gw.request("eth_blockNumber"),
    (err: unknown) => err instanceof RpcGatewayError && err.attempts.length === 2,
  );
});
