/**
 * HIGH-01 (client side): the relay server must commit pullHash = keccak256(abi.encode(stealthSig, pull)) in every
 * signed Receipt, and rebut a failed relay with proveReceiptUnexecutable on that exact Receipt.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AddressInfo } from "node:net";
import { encodeAbiParameters, keccak256, recoverTypedDataAddress, createWalletClient, custom, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import { Relayer, pullHashOf, type RelayRequest } from "../src/relayer.js";
import { RelayServer, DEFAULTS, type RelayerLike } from "../src/server.js";
import { RelayJobStore, serializeReceipt, deserializeReceipt } from "../src/jobStore.js";
import { Mode, receiptTypes, type Pull, type Receipt, type Withdrawal } from "../src/types.js";

const A = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as `0x${string}`;
const H32 = ("0x" + "11".repeat(32)) as Hex;
const TX = ("0x" + "ab".repeat(32)) as Hex;
const ZERO32 = ("0x" + "00".repeat(32)) as Hex;
const NOW = 1_800_000_000_000;
const SIG = ("0x" + "22".repeat(65)) as Hex;

const pull = (over: Partial<Pull> = {}): Pull => ({
  mode: Mode.PERMIT2,
  permitDeadline: 5n,
  v: 27,
  r: ("0x" + "aa".repeat(32)) as Hex,
  s: ("0x" + "bb".repeat(32)) as Hex,
  permit2Nonce: 9n,
  permit2Deadline: 77n,
  permit2Signature: ("0x" + "cc".repeat(70)) as Hex,
  ...over,
});

test("HIGH-01: pullHashOf equals keccak256(abi.encode(stealthSig, pull)) as computed by cast abi-encode", () => {
  assert.equal(pullHashOf(SIG, pull()), "0x8c116db0ccd3e1a27a7ccf6422166768fcfb55ccd08ec1e742b679f7c0f29ff8");
  assert.notEqual(pullHashOf(SIG, pull()), ZERO32);
});

test("HIGH-01: pullHashOf commits to every field of the pull and to the stealth signature", () => {
  const base = pullHashOf(SIG, pull());
  const variants: Partial<Pull>[] = [
    { mode: Mode.PERMIT },
    { permitDeadline: 6n },
    { v: 28 },
    { r: ("0x" + "ab".repeat(32)) as Hex },
    { s: ("0x" + "bc".repeat(32)) as Hex },
    { permit2Nonce: 10n },
    { permit2Deadline: 78n },
    { permit2Signature: ("0x" + "cc".repeat(69) + "cd") as Hex },
    { permit2Signature: "0x" },
  ];
  for (const v of variants) assert.notEqual(pullHashOf(SIG, pull(v)), base, JSON.stringify(v, (_k, x) => (typeof x === "bigint" ? String(x) : x)));
  assert.notEqual(pullHashOf(("0x" + "23".repeat(65)) as Hex, pull()), base);
});

test("HIGH-01: Relayer.receipt signs the pullHash into the EIP-712 Receipt and refuses a malformed pullHash", async () => {
  const account = privateKeyToAccount(generatePrivateKey());
  const transport = custom({ request: async () => { throw new Error("no network"); } });
  const registry = A(0xe);
  const relayer = new Relayer({} as never, createWalletClient({ account, chain: foundry, transport }) as never, {
    forwarder: A(0xf), registry, tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false,
  });
  const w: Withdrawal = { stealth: A(1), token: A(2), amount: 1000n, recipient: A(3), maxFee: 10n, nonce: 7n, notBefore: 0n, deadline: 2n ** 40n, exclusiveRelayer: A(0), exclusiveUntil: 0n };
  const ph = pullHashOf(SIG, pull());
  const { receipt, signature } = await relayer.receipt(w, 1000n, ph);
  assert.equal(receipt.pullHash, ph);
  assert.equal(receipt.relayBy, 1120n);
  const domain = { name: "ephemeral RelayerRegistry", version: "1", chainId: 31337, verifyingContract: registry } as const;
  const signer = await recoverTypedDataAddress({ domain, types: receiptTypes, primaryType: "Receipt", message: receipt, signature });
  assert.equal(signer, account.address);
  const zeroSigner = await recoverTypedDataAddress({ domain, types: receiptTypes, primaryType: "Receipt", message: { ...receipt, pullHash: ZERO32 }, signature });
  assert.notEqual(zeroSigner, account.address, "signature must not verify for the old zero pullHash receipt");
  await assert.rejects(relayer.receipt(w, 1000n, "0x1234" as Hex), /pullHash must be bytes32/);
  await assert.rejects(relayer.receipt(w, 1000n, undefined as never), /pullHash must be bytes32/);
});

test("HIGH-01: job store keeps pullHash across a reload; legacy receipts without it load as undefined", () => {
  const rc: Receipt = { relayer: A(0xabc), withdrawal: H32, relayBy: 5n, pullHash: pullHashOf(SIG, pull()) };
  const s = serializeReceipt(rc);
  assert.equal(s.pullHash, rc.pullHash);
  assert.deepEqual(deserializeReceipt(JSON.parse(JSON.stringify(s))), rc);
  assert.equal(deserializeReceipt({ relayer: A(0xabc), withdrawal: H32, relayBy: "5" }), undefined);
});

function body() {
  return {
    withdrawal: {
      stealth: A(1), token: A(2), amount: "1000000", recipient: A(3), maxFee: "10000", nonce: "7",
      notBefore: "0", deadline: String(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: "0",
    },
    stealthSig: SIG,
    pull: { mode: 1, permitDeadline: "5", v: 27, r: pull().r, s: pull().s, permit2Nonce: "9", permit2Deadline: "77", permit2Signature: pull().permit2Signature },
  };
}

type Seen = { receiptPullHash?: Hex; receiptCalls: { receipt: Receipt; signature: Hex; req: RelayRequest }[]; legacyCalls: number };

function stub(over: Partial<RelayerLike> = {}) {
  const seen: Seen = { receiptCalls: [], legacyCalls: 0 };
  const r: RelayerLike = {
    address: A(0xabc), chainId: 31337,
    cfg: { forwarder: A(0xf), registry: A(0xe), tank: A(0xd), minFeeBps: 50n, receiptWindow: 120n, keepLogs: false },
    validate: async (q) => ({ fee: (q.withdrawal.amount * 50n) / 10_000n, gas: 300_000n }),
    simulate: async () => undefined,
    submit: async () => TX,
    receipt: async (_w, nowSec, pullHash) => {
      seen.receiptPullHash = pullHash;
      return { receipt: { relayer: A(0xabc), withdrawal: H32, relayBy: nowSec + 120n, pullHash }, signature: ("0x" + "34".repeat(65)) as Hex };
    },
    digest: (w) => ("0x" + w.nonce.toString(16).padStart(64, "0")) as Hex,
    maxFeePerGas: async () => 1_000_000_000n,
    balance: async () => 10n ** 18n,
    confirm: async () => ({ status: "reverted", executed: false, feeReceived: 0n }),
    proveUnexecutable: async () => (seen.legacyCalls++, ("0x" + "cd".repeat(32)) as Hex),
    proveReceiptUnexecutable: async (receipt, signature, req) => {
      seen.receiptCalls.push({ receipt, signature, req });
      return ("0x" + "ef".repeat(32)) as Hex;
    },
    ...over,
  };
  return { r, seen };
}

async function run(cfg: Record<string, unknown>, s: ReturnType<typeof stub>, fn: (u: string, srv: RelayServer) => Promise<void>) {
  const srv = new RelayServer(s.r, { ...DEFAULTS, dryRun: false, ...(cfg as object) }, () => NOW);
  const server = await srv.listen(0);
  try {
    await fn("http://127.0.0.1:" + (server.address() as AddressInfo).port, srv);
  } finally {
    await srv.close();
  }
}
const post = (u: string, b: unknown) => fetch(u + "/relay", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });

test("HIGH-01: server signs the Receipt with pullHash of the exact request, never the zero default", async () => {
  const s = stub({ confirm: async () => ({ status: "success", executed: true, feeReceived: 5000n }) });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 200, JSON.stringify(j));
    const expected = pullHashOf(SIG, pull());
    assert.equal(s.seen.receiptPullHash, expected);
    assert.equal(j.receipt.pullHash, expected);
    assert.notEqual(j.receipt.pullHash, ZERO32);
  });
});

test("HIGH-01: failed relay is rebutted with proveReceiptUnexecutable on the signed Receipt, not proveUnexecutable", async () => {
  const s = stub();
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502);
    assert.equal(j.rebuttalTx, "0x" + "ef".repeat(32));
    assert.equal(s.seen.legacyCalls, 0, "proveUnexecutable must not be used for a Receipt rebuttal");
    assert.equal(s.seen.receiptCalls.length, 1);
    const c = s.seen.receiptCalls[0]!;
    assert.equal(c.receipt.pullHash, pullHashOf(SIG, pull()));
    assert.equal(c.signature, "0x" + "34".repeat(65));
    assert.equal(c.req.stealthSig, SIG);
    assert.equal(c.req.pull.permit2Signature, pull().permit2Signature);
    assert.equal(c.req.pull.permit2Nonce, 9n);
  });
});

test("HIGH-01: receipt rebuttal StillExecutable keeps the retry semantics; other reverts do not unblock", async () => {
  for (const [name, retry] of [["StillExecutable", true], ["ChallengeMismatch", false], ["ProbeGas", false]] as const) {
    const s = stub({ proveReceiptUnexecutable: async () => { throw new Error("reverted: " + name + "()"); } });
    await run({}, s, async (u) => {
      const r = await post(u, body());
      const j = (await r.json()) as any;
      assert.equal(r.status, 502, name);
      assert.equal(j.retryable, retry, name);
      assert.equal(j.rebuttalTx, undefined, name);
    });
  }
});

test("HIGH-01: receipt rebuttal is serialized with submit on the same EOA (MED-01)", async () => {
  let active = 0, max = 0, rebuttals = 0;
  const s = stub({
    submit: async () => { active++; max = Math.max(max, active); await new Promise((r) => setTimeout(r, 25)); active--; return TX; },
    proveReceiptUnexecutable: async () => { rebuttals++; active++; max = Math.max(max, active); await new Promise((r) => setTimeout(r, 25)); active--; return TX; },
  });
  await run({ rateLimit: { max: 10, windowMs: 60_000 } }, s, async (u) => {
    const b2 = body(); b2.withdrawal.nonce = "8";
    const [a, b] = await Promise.all([post(u, body()), post(u, b2)]);
    assert.equal(a.status, 502); assert.equal(b.status, 502);
    assert.equal(rebuttals, 2);
    assert.equal(max, 1);
  });
});

test("HIGH-01: adapter without proveReceiptUnexecutable falls back to proveUnexecutable", async () => {
  const s = stub({ proveReceiptUnexecutable: undefined });
  await run({}, s, async (u) => {
    const j = (await (await post(u, body())).json()) as any;
    assert.equal(s.seen.legacyCalls, 1);
    assert.equal(j.rebuttalTx, "0x" + "cd".repeat(32));
  });
});

test("HIGH-01: restart recovery rebuts a reverted submitted job with the persisted signed Receipt", async () => {
  const dir = mkdtempSync(join(tmpdir(), "high01-"));
  const storePath = join(dir, "jobs.json");
  try {
    const digest = ("0x" + (7).toString(16).padStart(64, "0")) as Hex;
    const ph = pullHashOf(SIG, pull());
    const store = new RelayJobStore({ filePath: storePath });
    const req: RelayRequest = {
      withdrawal: { stealth: A(1), token: A(2), amount: 1000000n, recipient: A(3), maxFee: 10000n, nonce: 7n, notBefore: 0n, deadline: BigInt(NOW / 1000 + 600), exclusiveRelayer: A(0), exclusiveUntil: 0n },
      stealthSig: SIG,
      pull: pull(),
    };
    store.recordAccepted({ id: digest, nonceKey: "k", fee: 5000n, gas: 300000n, request: req });
    const rc: Receipt = { relayer: A(0xabc), withdrawal: digest, relayBy: 99n, pullHash: ph };
    store.transition(digest, "broadcasting", { receipt: serializeReceipt(rc), receiptSignature: ("0x" + "34".repeat(65)) as Hex });
    store.transition(digest, "submitted", { txHash: TX });
    assert.ok(readFileSync(storePath, "utf8").includes(ph.slice(2)), "pullHash persisted on disk");

    const s = stub();
    const srv = new RelayServer(s.r, { ...DEFAULTS, dryRun: false, jobStorePath: storePath }, () => NOW);
    try {
      const sum = await srv.recover();
      assert.equal(sum.reverted, 1);
      assert.equal(s.seen.receiptCalls.length, 1, "recovery posts the receipt rebuttal");
      assert.equal(s.seen.legacyCalls, 0);
      const c = s.seen.receiptCalls[0]!;
      assert.deepEqual(c.receipt, rc);
      assert.equal(c.signature, "0x" + "34".repeat(65));
      assert.equal(c.req.stealthSig, SIG);
    } finally {
      await srv.close();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("HIGH-01: submit failing after the Receipt was signed still rebuts with proveReceiptUnexecutable", async () => {
  const s = stub({ submit: async () => { throw new Error("The contract function \"withdraw\" reverted."); } });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502);
    assert.match(j.error, /^submit failed/);
    assert.equal(j.receipt.pullHash, pullHashOf(SIG, pull()));
    assert.equal(j.rebuttalTx, "0x" + "ef".repeat(32));
    assert.equal(s.seen.receiptCalls.length, 1);
    assert.equal(s.seen.legacyCalls, 0);
    assert.equal(s.seen.receiptCalls[0]!.receipt.pullHash, pullHashOf(SIG, pull()));
  });
});

test("HIGH-01: a failure before the Receipt is signed sends no rebuttal", async () => {
  const s = stub({ receipt: async () => { throw new Error("signer unavailable"); } });
  await run({}, s, async (u) => {
    const r = await post(u, body());
    const j = (await r.json()) as any;
    assert.equal(r.status, 502);
    assert.equal(j.rebuttalTx, undefined);
    assert.equal(s.seen.receiptCalls.length, 0);
  });
});
