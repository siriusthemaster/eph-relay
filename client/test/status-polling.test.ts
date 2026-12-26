import { test } from "node:test";
import assert from "node:assert/strict";
import type { Address, Hex } from "viem";
import { DEFAULTS, RelayServer, type RelayerLike } from "../src/server.js";
import { MonotonicTransitionError } from "../src/jobStore.js";

const A = "0x1111111111111111111111111111111111111111" as Address;
const B = "0x2222222222222222222222222222222222222222" as Address;
const C = "0x3333333333333333333333333333333333333333" as Address;
const D = "0x4444444444444444444444444444444444444444" as Address;
const ZERO = "0x0000000000000000000000000000000000000000" as Address;
const SIG65 = ("0x" + "ab".repeat(65)) as Hex;
const HASH32 = ("0x" + "cd".repeat(32)) as Hex;

function reqBody(nonce: number) {
  return {
    withdrawal: {
      stealth: A,
      token: B,
      amount: "1000000000000000000",
      recipient: C,
      maxFee: "10000000000000000",
      nonce: String(nonce),
      notBefore: "0",
      deadline: String(Math.floor(Date.now() / 1000) + 3600),
      exclusiveRelayer: ZERO,
      exclusiveUntil: "0",
    },
    stealthSig: SIG65,
    pull: {
      mode: 0,
      permitDeadline: "0",
      v: 27,
      r: HASH32,
      s: HASH32,
      permit2Nonce: "0",
      permit2Deadline: "0",
      permit2Signature: "0x",
    },
  };
}

function makeStubRelayer(): RelayerLike {
  let seq = 0;
  return {
    address: D,
    chainId: 31337,
    cfg: { forwarder: A, registry: B, tank: C, minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async () => ({ fee: 5_000_000_000_000_000n, gas: 200_000n }),
    simulate: async () => undefined,
    submit: async () => ("0x" + String(++seq).padStart(64, "0")) as Hex,
    receipt: async (w, nowSec, pullHash) => ({
      receipt: {
        relayer: D,
        withdrawal: ("0x" + String(w.nonce).padStart(64, "a")) as Hex,
        relayBy: nowSec + 120n,
        pullHash,
      },
      signature: SIG65,
    }),
    digest: (w) => ("0x" + String(w.nonce).padStart(64, "a")) as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async () => ({ status: "success", executed: true, feeReceived: 5_000_000_000_000_000n }),
  };
}

test("status polling of known relay ID is exempt from caller rate-limit quota; unknown IDs remain bounded", async () => {
  const srv = new RelayServer(makeStubRelayer(), {
    ...DEFAULTS,
    dryRun: false,
    rateLimit: { max: 3, windowMs: 60_000 },
    unknownStatusRateLimit: { max: 2, windowMs: 60_000 },
  });
  const httpSrv = await srv.listen(0);
  const url = `http://127.0.0.1:${(httpSrv.address() as { port: number }).port}`;
  try {
    // 1. Submit one relay (consumes 1 of 3 submission quota)
    const r1 = await fetch(`${url}/relay`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(reqBody(1)),
    });
    assert.equal(r1.status, 200);
    const j1 = (await r1.json()) as { withdrawal: Hex; txHash: Hex };
    const knownId = j1.withdrawal;

    // 2. Poll GET /status?id=<knownId> 20 times (well above rateLimit.max = 3)
    for (let i = 0; i < 20; i++) {
      const sp = await fetch(`${url}/status?id=${knownId}`);
      assert.equal(sp.status, 200, `poll #${i} should be 200, not 429`);
      const sj = (await sp.json()) as { ok: boolean; id: Hex; status: string; txHash: Hex };
      assert.equal(sj.ok, true);
      assert.equal(sj.id, knownId);
      assert.equal(sj.status, "confirmed");
      assert.equal(sj.txHash, j1.txHash);
    }

    // 3. Submission quota was NOT exhausted by those 20 polls: we can still submit 2 more relays (total 3 = max)
    const r2 = await fetch(`${url}/relay`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(reqBody(2)),
    });
    assert.equal(r2.status, 200);
    const r3 = await fetch(`${url}/relay`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(reqBody(3)),
    });
    assert.equal(r3.status, 200);
    // 4th submission hits the main submission rate limit
    const r4 = await fetch(`${url}/relay`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(reqBody(4)),
    });
    assert.equal(r4.status, 429);

    // 4. Even after POST /relay is rate-limited, polling a KNOWN relay ID still succeeds!
    const spAfter = await fetch(`${url}/status?id=${knownId}`);
    assert.equal(spAfter.status, 200);

    // 5. Polling UNKNOWN / spam relay IDs IS bounded and returns 429 after unknownStatusRateLimit.max (2)
    const unknownId = ("0x" + "ff".repeat(32)) as Hex;
    assert.equal((await fetch(`${url}/status?id=${unknownId}`)).status, 404);
    assert.equal((await fetch(`${url}/status?id=${unknownId}`)).status, 404);
    assert.equal((await fetch(`${url}/status?id=${unknownId}`)).status, 429);

    // 6. Monotonic status invariant: cannot regress a confirmed job back to submitted
    assert.throws(
      () => srv.jobs.transition(knownId, "submitted"),
      (err: unknown) => err instanceof MonotonicTransitionError,
    );
  } finally {
    await srv.close();
  }
});
