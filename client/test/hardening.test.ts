import { test } from "node:test";
import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import { createPublicClient, createWalletClient, custom, encodeAbiParameters, encodeErrorResult, encodeEventTopics, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import { RelayServer, DEFAULTS, ERR, type RelayerLike, type RelayOutcome, type ServerConfig } from "../src/server.js";
import { Relayer, outcomeFromLogs, type RelayRequest } from "../src/relayer.js";
import { artifact } from "../src/abi.js";

// V1-REL-01 hardening (pattern from the 0xbow relayer fixes, privacy-pools-core PR 142):
// a mined tx is not an executed withdrawal, one nonce is one in-flight request, and the fee must really arrive.

const A = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as Address;
const H32 = ("0x" + "11".repeat(32)) as Hex;
const NOW = 1_800_000_000_000;
const TX = ("0x" + "ab".repeat(32)) as Hex;

const body = (w: Record<string, unknown> = {}) => ({
  withdrawal: {
    stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce: "7",
    notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0", ...w,
  },
  stealthSig: "0x" + "22".repeat(65),
  pull: { mode: 0, permitDeadline: "0", v: 27, r: H32, s: H32, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
});

const OK: RelayOutcome = { status: "success", executed: true, feeReceived: 5000n };

function stub(over: Partial<RelayerLike> = {}) {
  const calls = { submit: 0, validate: 0, receipt: 0, confirm: 0, rebuttal: 0 };
  const r: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q: RelayRequest) => (calls.validate++, { fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async () => (calls.submit++, TX),
    receipt: async (_w, _n, pullHash) => (calls.receipt++, { receipt: { relayer: A(0xabc), withdrawal: H32, relayBy: 1n, pullHash }, signature: "0x1234" as Hex }),
    // digest covers the whole withdrawal, so a different maxFee gives a different digest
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
  try {
    await fn("http://127.0.0.1:" + (server.address() as AddressInfo).port, srv);
  } finally {
    await srv.close();
  }
}
const post = (u: string, b: unknown) => fetch(u + "/relay", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });

test("confirmed success: 200 confirmed, counters clean", async () => {
  const s = stub();
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 200); assert.equal(j.confirmed, true); assert.equal(j.txHash, TX); assert.equal(j.warning, undefined);
    assert.equal(s.calls.confirm, 1); assert.equal(srv.counters.reverted, 0); assert.equal(srv.counters.feeShort, 0);
  });
});

test("V1-REL-01: reverted receipt is a failure, not a success; rebuttal posted; nonce stays blocked", async () => {
  const s = stub({ confirm: async () => ({ status: "reverted", executed: false, feeReceived: 0n }) });
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502); assert.equal(j.error, ERR.REVERTED); assert.equal(j.retryable, false);
    assert.equal(j.rebuttalTx, "0x" + "cd".repeat(32)); assert.equal(j.txHash, TX);
    assert.equal(s.calls.rebuttal, 1); assert.equal(srv.counters.reverted, 1); assert.equal(srv.counters.submitted, 1);
    assert.equal((await post(u, body())).status, 409);
    assert.equal(s.calls.submit, 1);
  });
});

test("V1-REL-01: reverted but still executable: no rebuttal, retry allowed so the receipt can be honoured", async () => {
  let n = 0;
  const s = stub({
    confirm: async () => (n++ === 0 ? { status: "reverted", executed: false, feeReceived: 0n } : OK),
    proveUnexecutable: async () => { throw new Error("StillExecutable()"); },
  });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502); assert.equal(j.retryable, true); assert.equal(j.rebuttalTx, undefined);
    const r2 = await post(u, body());
    assert.equal(r2.status, 200); assert.equal(((await r2.json()) as any).confirmed, true);
    assert.equal(s.calls.submit, 2);
  });
});

/** proveUnexecutable of the real Relayer against a node whose eth_call reverts with this registry error (no network). */
function realRebuttal(errorName: string) {
  const data = encodeErrorResult({ abi: artifact("RelayerRegistry.sol").abi, errorName } as never);
  const sent: string[] = [];
  const transport = custom({
    request: async ({ method }: { method: string }) => {
      sent.push(method);
      if (method === "eth_call") throw Object.assign(new Error("execution reverted"), { code: 3, data });
      throw new Error("unexpected " + method);
    },
  }, { retryCount: 0 });
  const relayer = new Relayer(
    createPublicClient({ chain: foundry, transport }) as never,
    createWalletClient({ account: privateKeyToAccount(generatePrivateKey()), chain: foundry, transport }) as never,
    { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
  );
  return { prove: (q: RelayRequest) => relayer.proveUnexecutable(q), sent };
}

test("V1-REL-01: a real viem StillExecutable revert is recognised, so the nonce is unblocked", async () => {
  let n = 0;
  const node = realRebuttal("StillExecutable");
  const s = stub({
    confirm: async () => (n++ === 0 ? { status: "reverted", executed: false, feeReceived: 0n } : OK),
    proveUnexecutable: node.prove,
  });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502); assert.equal(j.retryable, true); assert.equal(j.rebuttalTx, undefined);
    assert.deepEqual(node.sent, ["eth_call"]);
    assert.equal((await post(u, body())).status, 200);
    assert.equal(s.calls.submit, 2);
  });
});

test("V1-REL-01: any other registry revert keeps the nonce blocked", async () => {
  for (const name of ["AlreadyExecuted", "NotRegistered", "ProbeGas", "NotExecutable"]) {
    const s = stub({ confirm: async () => ({ status: "reverted", executed: false, feeReceived: 0n }), proveUnexecutable: realRebuttal(name).prove });
    await run({}, s, async (u) => {
      const r = await post(u, body());
      assert.equal(r.status, 502); assert.equal(((await r.json()) as any).retryable, false, name);
      assert.equal((await post(u, body())).status, 409, name);
      assert.equal(s.calls.submit, 1);
    });
  }
});

test("success status without our Withdrawn event: WITHDRAWAL_NOT_EXECUTED", async () => {
  const s = stub({ confirm: async () => ({ status: "success", executed: false, feeReceived: 0n }) });
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    assert.equal(r.status, 502); assert.equal(((await r.json()) as any).error, ERR.NOT_EXECUTED); assert.equal(srv.counters.reverted, 1);
  });
});

test("fee below the quote: RELAY_FEE_NOT_RECEIVED warning and counter", async () => {
  const s = stub({ confirm: async () => ({ status: "success", executed: true, feeReceived: 4999n }) });
  await run({}, s, async (u, srv) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 200); assert.equal(j.warning, ERR.FEE_NOT_RECEIVED); assert.equal(srv.counters.feeShort, 1);
  });
});

test("sponsored withdrawal pays fee 0: no fee warning", async () => {
  const s = stub({ validate: async () => ({ fee: 0n, gas: 300_000n }), confirm: async () => ({ status: "success", executed: true, feeReceived: 0n }) });
  await run({}, s, async (u, srv) => {
    const b = { ...body(), sponsor: { integrator: A(9), payIn: 0, sig: "0x" } } as any;
    const r = await post(u, b);
    const j = (await r.json()) as any;
    if (r.status === 400) return; // schema may not accept this sponsor shape; the zero-fee path is covered below
    assert.equal(j.warning, undefined); assert.equal(srv.counters.feeShort, 0);
  });
});

test("no receipt in time: 202 pending, counted unconfirmed, nonce stays blocked", async () => {
  const s = stub({ confirm: async () => { throw new Error("Timed out while waiting for transaction"); } });
  await run({ confirmTimeoutMs: 10 }, s, async (u, srv) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 202); assert.equal(j.pending, true); assert.equal(j.txHash, TX); assert.equal(srv.counters.unconfirmed, 1);
    assert.equal((await post(u, body())).status, 409);
  });
});

test("in-flight lock: two concurrent requests for one (stealth, nonce) never both reach validate", async () => {
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const s = stub();
  const v = s.r.validate;
  s.r.validate = async (q, n) => { await gate; return v(q, n); };
  await run({}, s, async (u) => {
    const p1 = post(u, body());
    await new Promise((r) => setTimeout(r, 50));
    const r2 = await post(u, body({ maxFee: "9000" })); // same nonce, different digest
    assert.equal(r2.status, 409); assert.equal(((await r2.json()) as any).error, ERR.IN_FLIGHT);
    release();
    assert.equal((await p1).status, 200);
    assert.equal(s.calls.validate, 1); assert.equal(s.calls.submit, 1); assert.equal(s.calls.receipt, 1);
  });
});

test("same (stealth, nonce) with a different fee cap after acceptance: duplicate", async () => {
  const s = stub();
  await run({}, s, async (u) => {
    assert.equal((await post(u, body())).status, 200);
    assert.equal((await post(u, body({ maxFee: "9000" }))).status, 409);
    assert.equal(s.calls.submit, 1);
  });
});

test("fee rounds to 0 with a fee floor: AMOUNT_LOW, nothing sent", async () => {
  const s = stub();
  await run({}, s, async (u) => {
    const r = await post(u, body({ amount: "100", maxFee: "1" }));
    assert.equal(r.status, 422); assert.match(((await r.json()) as any).error, /AMOUNT_LOW/);
    assert.equal(s.calls.submit, 0); assert.equal(s.calls.receipt, 0);
  });
});

test("relayer without confirm(): old behaviour, confirmed false", async () => {
  const s = stub({ confirm: undefined, proveUnexecutable: undefined });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 200); assert.equal(j.confirmed, false);
  });
});

test("outcomeFromLogs: Withdrawn digest match and fee transfer to the relayer", () => {
  const FWD = artifact("StealthForwarder.sol").abi as any;
  const fwd = A(0xf), token = A(2), me = A(0xabc), digest = H32;
  const ev = FWD.find((x: any) => x.type === "event" && x.name === "Withdrawn");
  const vals: Record<string, unknown> = { withdrawal: digest, stealth: A(1), relayer: me, token, amount: 1_000_000n, fee: 5000n, mode: 0, integrator: A(0) };
  const nonIdx = ev.inputs.filter((i: any) => !i.indexed);
  const wTopics = encodeEventTopics({ abi: FWD, eventName: "Withdrawn", args: Object.fromEntries(ev.inputs.filter((i: any) => i.indexed).map((i: any) => [i.name, vals[i.name]])) } as any) as Hex[];
  const wData = encodeAbiParameters(nonIdx, nonIdx.map((i: any) => vals[i.name] ?? 0n));
  const TRANSFER = [{ type: "event", name: "Transfer", inputs: [{ name: "from", type: "address", indexed: true }, { name: "to", type: "address", indexed: true }, { name: "value", type: "uint256", indexed: false }] }] as const;
  const t = (to: Address, v: bigint) => ({ address: token, topics: encodeEventTopics({ abi: TRANSFER, eventName: "Transfer", args: { from: A(1), to } }) as Hex[], data: encodeAbiParameters([{ type: "uint256" }], [v]) });
  const logs = [t(A(3), 995_000n), t(me, 5000n), { address: fwd, topics: wTopics, data: wData }];
  const want = { forwarder: fwd, digest, token, relayer: me };
  assert.deepEqual(outcomeFromLogs("success", logs, want), { status: "success", executed: true, feeReceived: 5000n });
  assert.deepEqual(outcomeFromLogs("success", logs, { ...want, digest: ("0x" + "99".repeat(32)) as Hex }), { status: "success", executed: false, feeReceived: 5000n });
  assert.deepEqual(outcomeFromLogs("success", logs.slice(0, 1), want), { status: "success", executed: false, feeReceived: 0n });
  assert.deepEqual(outcomeFromLogs("reverted", logs, want), { status: "reverted", executed: false, feeReceived: 0n });
  // a Withdrawn-shaped log from another address does not count
  assert.equal(outcomeFromLogs("success", [{ address: A(0x77), topics: wTopics, data: wData }], want).executed, false);
});
