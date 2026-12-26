/**
 * HIGH-01 end to end on a local anvil with the real contracts. Fresh keys only, no public network.
 *
 * Scenario (post-merge audit PoC): the relay server signs a Receipt, then the stealth owner bumps the EIP-2612
 * permit nonce before the relay tx lands, so the relay reverts while the stealth balance stays intact.
 * The server must have committed pullHash = keccak256(abi.encode(stealthSig, pull)) and must rebut with
 * proveReceiptUnexecutable, so the later slashLate grief-slash reverts Rebuttal.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { createPublicClient, createTestClient, createWalletClient, defineChain, http, keccak256, parseEther, toHex, type Abi, type Address, type Hex, type PublicClient } from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { artifact } from "../src/abi.js";
import { Relayer, pullHashOf } from "../src/relayer.js";
import { ZERO, type Pull, type Withdrawal } from "../src/types.js";
import { signPermitPull, signWithdrawal } from "../src/wallet.js";
import { RelayServer, DEFAULTS, fromRelayer, type RelayerLike } from "../src/server.js";

const ANVIL = join(process.env.HOME ?? "", ".foundry/bin/anvil");

test("HIGH-01 anvil: server commits pullHash and rebuts a revoked-permit receipt with proveReceiptUnexecutable", { skip: !existsSync(ANVIL) && "anvil not installed", timeout: 180_000 }, async () => {
  const PORT = 21545 + Math.floor(Math.random() * 1000);
  const RPC = `http://127.0.0.1:${PORT}`;
  const chain = defineChain({ id: 31337, name: "anvil", nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } });
  const anvil = spawn(ANVIL, ["--port", String(PORT), "--hardfork", "prague", "--silent"], { stdio: "ignore" });
  try {
    const pub = createPublicClient({ chain, transport: http(RPC) }) as PublicClient;
    for (let i = 0; i < 100; i++) {
      try { await pub.getChainId(); break; } catch { await new Promise((r) => setTimeout(r, 100)); }
    }
    const t = createTestClient({ chain, mode: "anvil", transport: http(RPC) });
    const fresh = async (eth = "100") => {
      const a = privateKeyToAccount(generatePrivateKey());
      await t.setBalance({ address: a.address, value: parseEther(eth) });
      return a;
    };
    const walletOf = (a: PrivateKeyAccount) => createWalletClient({ account: a, chain, transport: http(RPC) });
    const deployer = await fresh(), gov = await fresh(), relayerAcct = await fresh(), challenger = await fresh(), watcher = await fresh(), bountyPool = await fresh("0");
    const deploy = async (file: string, name: string, args: unknown[] = []) => {
      const { abi, bytecode } = artifact(file, name);
      const rc = await pub.waitForTransactionReceipt({ hash: await walletOf(deployer).deployContract({ abi, bytecode, args } as never) });
      return { address: rc.contractAddress as Address, abi };
    };
    const send = async (who: PrivateKeyAccount, to: Address, abi: Abi, fn: string, args: unknown[]) => {
      const rc = await pub.waitForTransactionReceipt({ hash: await walletOf(who).writeContract({ address: to, abi, functionName: fn, args } as never) });
      assert.equal(rc.status, "success", fn);
      return rc;
    };
    const read = (to: Address, abi: Abi, fn: string, args: unknown[] = []) => pub.readContract({ address: to, abi, functionName: fn, args } as never) as Promise<any>;
    const now = async () => (await pub.getBlock()).timestamp;

    const eph = await deploy("Mocks.sol", "MockEPH", [deployer.address]);
    await send(deployer, eph.address, eph.abi, "openTrading", []);
    const permit2 = await deploy("Permit2.sol", "Permit2");
    const params = await deploy("RelayerParams.sol", "RelayerParams", [gov.address, bountyPool.address, 2n * 86400n, 30n * 86400n, false]);
    const fwd = await deploy("StealthForwarder.sol", "StealthForwarder", [params.address, permit2.address]);
    const reg = await deploy("RelayerRegistry.sol", "RelayerRegistry", [eph.address, params.address, fwd.address]);
    const spot = await deploy("Mocks.sol", "MockSpot");
    await send(deployer, spot.address, spot.abi, "set", [20_000_000_000n]);
    const oracle = await deploy("SampledTwapOracle.sol", "SampledTwapOracle", [spot.address, 60n, 1800n, 7200n, 1000n]);
    const tank = await deploy("GasTank.sol", "GasTank", [eph.address, params.address, fwd.address, oracle.address]);
    await send(deployer, fwd.address, fwd.abi, "wire", [reg.address, tank.address]);
    await send(deployer, params.address, params.abi, "wire", [reg.address]);
    const q = await send(gov, params.address, params.abi, "queue", [1, 0, relayerAcct.address, 1n, "0x" + "00".repeat(32)]);
    const id = q.logs.find((l) => l.address.toLowerCase() === params.address.toLowerCase())!.topics[1] as Hex;
    await t.increaseTime({ seconds: 2 * 86400 });
    await t.mine({ blocks: 1 });
    await send(challenger, params.address, params.abi, "execute", [id]);
    // Bring anvil's clock back to the wall clock: the server stamps relayBy from Date.now().
    await t.request({ method: "evm_setTime" as never, params: [Math.floor(Date.now() / 1000)] as never });
    await t.mine({ blocks: 1 });
    const BOND = 1_000_000n * 10n ** 18n;
    await send(deployer, eph.address, eph.abi, "transfer", [relayerAcct.address, 2n * BOND]);
    const relayer = new Relayer(pub, walletOf(relayerAcct) as never, { forwarder: fwd.address, registry: reg.address, tank: tank.address, minFeeBps: 50n, receiptWindow: 120n, keepLogs: false });
    await relayer.register(eph.address, BOND, keccak256(toHex("policy")));
    await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 50, 600]);

    const amount = 10_000n * 10n ** 18n;
    const stealth = await fresh("0");
    await send(deployer, eph.address, eph.abi, "transfer", [stealth.address, amount]);
    const w: Withdrawal = { stealth: stealth.address, token: eph.address, amount, recipient: privateKeyToAccount(generatePrivateKey()).address, maxFee: amount / 100n, nonce: 1n, notBefore: 0n, deadline: (await now()) + 86400n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
    const sig = await signWithdrawal(stealth, chain.id, fwd.address, w);
    const pull: Pull = await signPermitPull(stealth, { address: eph.address, name: "ephemeral", nonce: 0n, chainId: chain.id }, fwd.address, w.amount, w.deadline);
    const s = (x: bigint) => x.toString();
    const json = {
      withdrawal: { ...w, amount: s(w.amount), maxFee: s(w.maxFee), nonce: s(w.nonce), notBefore: "0", deadline: s(w.deadline), exclusiveUntil: "0" },
      stealthSig: sig,
      pull: { mode: pull.mode, permitDeadline: s(pull.permitDeadline), v: pull.v, r: pull.r, s: pull.s, permit2Nonce: s(pull.permit2Nonce), permit2Deadline: s(pull.permit2Deadline), permit2Signature: pull.permit2Signature },
    };

    const calls = { receiptProof: 0, legacyProof: 0 };
    const base = fromRelayer(relayer);
    const adapter: RelayerLike = {
      ...base,
      // After the Receipt is signed and before the relay tx is sent, the stealth owner uses the permit itself,
      // which bumps the permit nonce. The balance at the stealth address is untouched.
      submit: async (req, fee) => {
        await send(watcher, eph.address, eph.abi, "permit", [stealth.address, fwd.address, w.amount, pull.permitDeadline, pull.v, pull.r, pull.s]);
        await t.setBalance({ address: stealth.address, value: parseEther("1") });
        await send(stealth, eph.address, eph.abi, "approve", [fwd.address, 0n]);
        await t.setBalance({ address: stealth.address, value: 0n });
        return base.submit(req, fee);
      },
      proveReceiptUnexecutable: async (rc, rsig, req) => (calls.receiptProof++, base.proveReceiptUnexecutable!(rc, rsig, req)),
      proveUnexecutable: async (req) => (calls.legacyProof++, base.proveUnexecutable!(req)),
    };

    const srv = new RelayServer(adapter, { ...DEFAULTS, dryRun: false, maxFeePerGasCap: 10n ** 12n });
    const hs = await srv.listen(0);
    let j: any;
    try {
      const r = await fetch(`http://127.0.0.1:${(hs.address() as { port: number }).port}/relay`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(json) });
      j = await r.json();
      assert.equal(r.status, 502, JSON.stringify(j));
    } finally {
      await srv.close();
    }

    // submit() estimates gas first, so the stale permit makes submit fail before broadcast (no relay txHash).
    assert.equal(j.txHash, undefined);
    assert.match(j.error, /^submit failed/);
    assert.equal(await read(eph.address, eph.abi, "balanceOf", [stealth.address]), amount, "stealth balance intact");

    // 1. The signed Receipt commits to the exact (stealthSig, pull).
    const expected = pullHashOf(sig, pull);
    assert.equal(j.receipt.pullHash, expected);
    const rcTuple = { relayer: j.receipt.relayer, withdrawal: j.receipt.withdrawal, relayBy: BigInt(j.receipt.relayBy), pullHash: j.receipt.pullHash };

    // 2. The rebuttal went through proveReceiptUnexecutable and was mined.
    assert.equal(calls.receiptProof, 1);
    assert.equal(calls.legacyProof, 0);
    assert.match(j.rebuttalTx, /^0x[0-9a-f]{64}$/);
    assert.equal((await pub.waitForTransactionReceipt({ hash: j.rebuttalTx })).status, "success");
    const digest = await read(fwd.address, fwd.abi, "hashWithdrawal", [w]) as Hex;
    assert.ok((await read(reg.address, reg.abi, "pullExcusedAt", [digest, relayerAcct.address, expected])) > 0n, "pullExcusedAt recorded for the committed pullHash");

    // 3. The old rebuttal path cannot help here: proveUnexecutable reverts StillExecutable (balance intact, no challenge).
    await assert.rejects(relayer.proveUnexecutable({ withdrawal: w, stealthSig: sig, pull }), /StillExecutable/);

    // 4. The rebuttal is recorded against the committed pullHash, which is what makes slashLate revert Rebuttal
    const excused = await read(reg.address, reg.abi, "pullExcusedAt", [digest, relayerAcct.address, expected]) as bigint;
    assert.ok(excused > 0n && excused <= BigInt(j.receipt.relayBy) + 120n, "excuse recorded inside relayBy + LATE_GRACE");
    assert.equal(await read(eph.address, eph.abi, "balanceOf", [w.recipient]), 0n, "nothing was withdrawn");

    // 4b. Owner restores the pull with a fresh permit and executes late; slashLate is blocked by the rebuttal.
    const pull2 = await signPermitPull(stealth, { address: eph.address, name: "ephemeral", nonce: (await read(eph.address, eph.abi, "nonces", [stealth.address])) as bigint, chainId: chain.id }, fwd.address, w.amount, w.deadline);
    await t.increaseTime({ seconds: 600 });
    await t.mine({ blocks: 1 });
    const bondBefore = (await read(reg.address, reg.abi, "relayers", [relayerAcct.address]))[0] as bigint;
    await send(watcher, fwd.address, fwd.abi, "withdraw", [w, sig, pull2, (amount * 50n) / 10_000n, { integrator: ZERO, maxChargeWei: 0n, maxGasPrice: 0n, payIn: 0, deadline: 0n, signature: "0x" }]);
    await assert.rejects(
      pub.simulateContract({ address: reg.address, abi: reg.abi, functionName: "slashLate", args: [rcTuple, j.receiptSignature], account: watcher.address } as never),
      /Rebuttal/,
    );
    assert.equal((await read(reg.address, reg.abi, "relayers", [relayerAcct.address]))[0] as bigint, bondBefore, "bond untouched");

    // 5. Control: the same Receipt with the zero pullHash the old client signed is not excused by this rebuttal.
    //    (Its signature differs, so re-sign is impossible here; instead check the excuse is keyed by pullHash.)
    assert.equal(await read(reg.address, reg.abi, "pullExcusedAt", [digest, relayerAcct.address, "0x" + "00".repeat(32)]), 0n);
  } finally {
    anvil.kill();
  }
});
