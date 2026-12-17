import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import type { Address, Hex } from "viem";
import { RelayServer, DEFAULTS, ERR, type RelayerLike, type RelayOutcome, type ServerConfig } from "../src/server.js";
import type { RelayRequest } from "../src/relayer.js";

// Offline tests for RPC failures in client/src/server.ts: errors, timeouts and what a client retry does next.
// The relayer is a stub; every failure is an error shaped like the ones viem throws (shortMessage + message).

const A = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as Address;
const H32 = ("0x" + "11".repeat(32)) as Hex;
const NOW = 1_800_000_000_000;
const TX = ("0x" + "ab".repeat(32)) as Hex;
const OK: RelayOutcome = { status: "success", executed: true, feeReceived: 5000n };

const rpcError = (shortMessage: string) => Object.assign(new Error(`${shortMessage}\n\nURL: http://rpc\nVersion: viem`), { shortMessage });
const HTTP_FAIL = "HTTP request failed.";
const TIMEOUT = "The request took too long to respond.";

const body = (w: Record<string, unknown> = {}) => ({
  withdrawal: {
    stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce: "7",
    notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0", ...w,
  },
  stealthSig: "0x" + "22".repeat(65),
  pull: { mode: 0, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});

/** Fails the first `n` calls with `err`, then runs `ok`. */
function flaky<T extends unknown[], R>(n: number, err: () => Error, ok: (...a: T) => Promise<R>) {
  let left = n;
  return async (...a: T): Promise<R> => {
    if (left > 0) {
      left--;
      throw err();
    }
    return ok(...a);
  };
}

function deferred() {
  let release!: () => void;
  const p = new Promise<void>((ok) => (release = ok));
  return { p, release };
}

function stub(over: Partial<RelayerLike> = {}) {
  const calls = { submit: 0, validate: 0, simulate: 0, receipt: 0, confirm: 0, rebuttal: 0 };
  const r: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => (calls.validate++, { fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => void calls.simulate++,
    submit: async () => (calls.submit++, TX),
    receipt: async () => (calls.receipt++, { receipt: { relayer: A(0xabc), withdrawal: H32, relayBy: 1n }, signature: "0x1234" as Hex }),
    digest: (w) => ("0x" + (w.nonce * 1_000_000n + w.maxFee).toString(16).padStart(64, "0")) as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async () => (calls.confirm++, OK),
    proveUnexecutable: async () => (calls.rebuttal++, ("0x" + "cd".repeat(32)) as Hex),
    ...over,
  };
  return { r, calls };
}

async function run(cfg: Partial<ServerConfig>, s: ReturnType<typeof stub>, fn: (u: string, srv: RelayServer) => Promise<void>) {
  const srv = new RelayServer(s.r, { ...DEFAULTS, dryRun: false, ...cfg }, () => NOW);
  const server = await srv.listen(0);
  const errors = console.error;
  console.error = () => undefined; // the server logs every RPC failure; keep the test output readable
  try {
    await fn("http://127.0.0.1:" + (server.address() as AddressInfo).port, srv);
  } finally {
    console.error = errors;
    await srv.close();
  }
}
const post = (u: string, b: unknown) => fetch(u + "/relay", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });
const json = async (r: Response) => (await r.json()) as any;

test("gas price RPC fails: 422 with the RPC message, nothing signed or sent, a retry goes through", async () => {
  const s = stub();
  s.r.maxFeePerGas = flaky(1, () => rpcError(HTTP_FAIL), async () => 1_000_000_000n);
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = await json(r);
    assert.equal(r.status, 422); assert.equal(j.error, `rejected: ${HTTP_FAIL}`);
    assert.equal(s.calls.validate, 0); assert.equal(s.calls.receipt, 0); assert.equal(s.calls.submit, 0);
    assert.equal(srv.counters.rejected, 1); assert.equal(srv.counters.accepted, 0);

    const again = await post(u, body());
    assert.equal(again.status, 200); assert.equal((await json(again)).confirmed, true);
    assert.equal(s.calls.submit, 1); assert.equal(srv.counters.accepted, 1);
  });
});

test("validate RPC timeout: 422 with the first line of the error only, a retry goes through", async () => {
  const s = stub();
  const ok = s.r.validate;
  s.r.validate = flaky(1, () => rpcError(TIMEOUT), ok);
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = await json(r);
    assert.equal(r.status, 422); assert.equal(j.error, `rejected: ${TIMEOUT}`);
    assert.ok(!String(j.error).includes("URL:"), "no RPC URL or stack in the answer");
    assert.equal(s.calls.submit, 0);
    assert.equal((await post(u, body())).status, 200);
    assert.equal(s.calls.submit, 1); assert.equal(srv.counters.rejected, 1);
  });
});

test("simulate RPC timeout (not a revert): 422, nothing sent, a retry goes through", async () => {
  const s = stub();
  s.r.simulate = flaky(1, () => rpcError(TIMEOUT), async () => undefined);
  await run({}, s, async (u) => {
    const r = await post(u, body());
    assert.equal(r.status, 422); assert.equal((await json(r)).error, `rejected: ${TIMEOUT}`);
    assert.equal(s.calls.receipt, 0); assert.equal(s.calls.submit, 0);
    assert.equal((await post(u, body())).status, 200);
    assert.equal(s.calls.submit, 1);
  });
});

test("transient RPC errors then success: each retry is handled fresh, exactly one send in total", async () => {
  const s = stub();
  const ok = s.r.validate;
  s.r.validate = flaky(2, () => rpcError(HTTP_FAIL), ok);
  await run({}, s, async (u, srv) => {
    const codes: number[] = [];
    for (let i = 0; i < 4; i++) codes.push((await post(u, body())).status);
    assert.deepEqual(codes, [422, 422, 200, 409]); // the fourth is a duplicate of the accepted one
    assert.equal(s.calls.submit, 1);
    assert.equal(srv.counters.rejected, 3); assert.equal(srv.counters.accepted, 1); assert.equal(srv.counters.submitted, 1);
  });
});

test("slow validate holds the in-flight lock; when it fails, the lock is released for the next try", async () => {
  const gate = deferred();
  const s = stub();
  const ok = s.r.validate;
  let first = true;
  s.r.validate = async (q, n) => {
    if (first) {
      first = false;
      await gate.p;
      throw rpcError(TIMEOUT);
    }
    return ok(q, n);
  };
  await run({}, s, async (u) => {
    const slow = post(u, body());
    await new Promise((ok) => setTimeout(ok, 50)); // let the first request reach validate
    const parallel = await post(u, body({ maxFee: "9000" })); // same (stealth, nonce), other digest
    assert.equal(parallel.status, 409); assert.equal((await json(parallel)).error, ERR.IN_FLIGHT);
    gate.release();
    const r = await slow;
    assert.equal(r.status, 422); assert.equal((await json(r)).error, `rejected: ${TIMEOUT}`);
    const retry = await post(u, body());
    assert.equal(retry.status, 200);
    assert.equal(s.calls.submit, 1);
  });
});

test("receipt signing fails: 502, nothing broadcast, the nonce is freed for a retry", async () => {
  const s = stub();
  const ok = s.r.receipt;
  s.r.receipt = flaky(1, () => rpcError(HTTP_FAIL), ok);
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = await json(r);
    assert.equal(r.status, 502); assert.equal(j.error, `submit failed: ${HTTP_FAIL}`);
    assert.equal(s.calls.submit, 0); assert.equal(srv.counters.failed, 1); assert.equal(srv.counters.submitted, 0);
    assert.equal((await post(u, body())).status, 200);
    assert.equal(s.calls.submit, 1); assert.equal(srv.counters.submitted, 1);
  });
});

test("submit RPC timeout: 502 and the request may be retried; the retry is checked again before any send", async () => {
  // A timeout on send does not say whether the tx reached the mempool. The server frees the nonce, so the retry
  // goes through validate and simulate again; if the first tx did land, that simulation is what refuses it.
  const s = stub();
  s.r.submit = flaky(1, () => rpcError(TIMEOUT), async () => (s.calls.submit++, TX));
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    assert.equal(r.status, 502); assert.equal((await json(r)).error, `submit failed: ${TIMEOUT}`);
    assert.equal(srv.counters.failed, 1);
    const simBefore = s.calls.simulate;
    assert.equal((await post(u, body())).status, 200);
    assert.equal(s.calls.simulate, simBefore + 1, "the retry was simulated again");
    assert.equal(s.calls.submit, 1);
  });
});

test("a failed send does not stall the send queue, and sends stay one at a time", async () => {
  const s = stub();
  let live = 0;
  let peak = 0;
  s.r.submit = async (q) => {
    live++;
    peak = Math.max(peak, live);
    await new Promise((ok) => setTimeout(ok, 40));
    live--;
    if (q.withdrawal.nonce === 1n) throw rpcError(HTTP_FAIL);
    s.calls.submit++;
    return TX;
  };
  await run({}, s, async (u, srv) => {
    const [a, b, c] = await Promise.all([post(u, body({ nonce: "1" })), post(u, body({ nonce: "2" })), post(u, body({ nonce: "3" }))]);
    assert.equal(a.status, 502); assert.equal(b.status, 200); assert.equal(c.status, 200);
    assert.equal(peak, 1, "two sends overlapped");
    assert.equal(s.calls.submit, 2); assert.equal(srv.counters.failed, 1); assert.equal(srv.counters.submitted, 2);
  });
});

test("confirm gets confirmTimeoutMs; when it times out the answer is 202 pending and the request is never sent twice", async () => {
  const s = stub();
  const seen: number[] = [];
  s.r.confirm = async (_h, _q, timeoutMs) => {
    seen.push(timeoutMs);
    await new Promise((ok) => setTimeout(ok, timeoutMs));
    throw rpcError(`Timed out while waiting for transaction with hash "${TX}" to be confirmed.`);
  };
  await run({ confirmTimeoutMs: 30 }, s, async (u, srv) => {
    const t0 = Date.now();
    const r = await post(u, body());
    const j = await json(r);
    assert.ok(Date.now() - t0 >= 25, "answered before the confirm timeout");
    assert.equal(r.status, 202); assert.equal(j.pending, true); assert.equal(j.confirmed, false); assert.equal(j.txHash, TX);
    assert.deepEqual(seen, [30]);
    assert.equal(srv.counters.unconfirmed, 1); assert.equal(srv.counters.failed, 0);
    assert.equal((await post(u, body())).status, 409);
    assert.equal(s.calls.submit, 1);
  });
});

test("reverted relay and the rebuttal RPC fails: 502 not retryable, no rebuttal tx, nonce stays blocked", async () => {
  const s = stub({
    confirm: async () => ({ status: "reverted", executed: false, feeReceived: 0n }),
    proveUnexecutable: async () => {
      throw rpcError(HTTP_FAIL);
    },
  });
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = await json(r);
    assert.equal(r.status, 502); assert.equal(j.error, ERR.REVERTED);
    assert.equal(j.retryable, false); assert.equal(j.rebuttalTx, undefined); assert.equal(j.txHash, TX);
    assert.equal(srv.counters.reverted, 1);
    // an RPC failure is not proof that the withdrawal can still execute, so the nonce is not freed
    assert.equal((await post(u, body())).status, 409);
    assert.equal(s.calls.submit, 1);
  });
});

test("status answers while the balance RPC is down; health makes no RPC call", async () => {
  const s = stub({
    balance: async () => {
      throw rpcError(TIMEOUT);
    },
    maxFeePerGas: async () => {
      throw new Error("health must not call the node");
    },
  });
  await run({}, s, async (u) => {
    const st = await fetch(u + "/status");
    const j = await json(st);
    assert.equal(st.status, 200); assert.equal(j.ok, true); assert.equal(j.balanceWei, null);
    const h = await fetch(u + "/health");
    assert.equal(h.status, 200); assert.equal((await json(h)).ok, true);
  });
});
