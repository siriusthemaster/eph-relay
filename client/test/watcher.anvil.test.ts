/**
 * Integration: ChallengeWatcher against the real contracts on a local anvil. Fresh keys only, no public network.
 * Skipped when anvil is not installed. Needs `forge build` output in ../out.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { createPublicClient, createTestClient, createWalletClient, defineChain, http, keccak256, parseEther, toHex, type Abi, type Address, type Hex, type PublicClient } from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { artifact } from "../src/abi.js";
import { Relayer } from "../src/relayer.js";
import { Mode, ZERO, type Withdrawal } from "../src/types.js";
import { signPermitPull, signWithdrawal } from "../src/wallet.js";
import { ChallengeWatcher, viemOps } from "../src/watcher.js";

const ANVIL = join(process.env.HOME ?? "", ".foundry/bin/anvil");

test("watcher on anvil: rebuts a drained challenge and relays an executable one", { skip: !existsSync(ANVIL) && "anvil not installed", timeout: 120_000 }, async () => {
  const PORT = 22545 + Math.floor(Math.random() * 1000); // distinct range from server.anvil.test.ts, which runs in parallel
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
    const deployer = await fresh(), gov = await fresh(), relayerAcct = await fresh(), challenger = await fresh(), bountyPool = await fresh("0");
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
    const BOND = 1_000_000n * 10n ** 18n;
    await send(deployer, eph.address, eph.abi, "transfer", [relayerAcct.address, 2n * BOND]);
    const relayer = new Relayer(pub, walletOf(relayerAcct) as never, { forwarder: fwd.address, registry: reg.address, tank: tank.address, minFeeBps: 50n, receiptWindow: 120n, keepLogs: false });
    await relayer.register(eph.address, BOND, keccak256(toHex("policy")));
    await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 50, 600]);

    let nonce = 0n;
    const post = async (feeBps = 100n) => {
      const stealth = await fresh("0");
      const amount = 1_000n * 10n ** 18n;
      await send(deployer, eph.address, eph.abi, "transfer", [stealth.address, amount]);
      const w: Withdrawal = { stealth: stealth.address, token: eph.address, amount, recipient: privateKeyToAccount(generatePrivateKey()).address, maxFee: (amount * feeBps) / 10_000n, nonce: ++nonce, notBefore: 0n, deadline: (await now()) + 86400n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
      const sig = await signWithdrawal(stealth, chain.id, fwd.address, w);
      const pull = await signPermitPull(stealth, { address: eph.address, name: "ephemeral", nonce: 0n, chainId: chain.id }, fwd.address, w.amount, w.deadline);
      const rc = await send(challenger, reg.address, reg.abi, "challenge", [relayerAcct.address, w, sig, pull]);
      return { stealth, w, pull, digest: rc.logs.find((l) => l.address.toLowerCase() === reg.address.toLowerCase())!.topics[1] as Hex };
    };

    // A: posted while executable, then the stealth owner drains it -> watcher must rebut.
    const a = await post();
    await t.setBalance({ address: a.stealth.address, value: parseEther("0.01") });
    await send(a.stealth, eph.address, eph.abi, "transfer", [deployer.address, a.w.amount]);
    // B: posted and still executable -> watcher relays it.
    const b = await post();
    assert.equal(a.pull.mode, Mode.PERMIT);
    // C: the on-chain policy (10 bps) is below the relayer's own floor (50 bps), so the registry accepts a challenge
    // the relayer would refuse over HTTP. The watcher must still relay it, for the signed maxFee.
    await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 10, 600]);
    const c = await post(10n);

    const w = new ChallengeWatcher(viemOps(relayer, params.address), { log: () => {}, pollMs: 50, backoffBaseMs: 50, backoffMaxMs: 200 });
    const started = await w.scanOnce();
    assert.equal(started.length, 3, "all Challenged events found");
    const out = await w.drain();
    const byDigest = (d: Hex) => [...out.entries()].find(([k]) => k.startsWith(d.toLowerCase()))![1];
    assert.equal(byDigest(a.digest), "rebutted");
    assert.equal(byDigest(b.digest), "executed");
    assert.equal(await read(reg.address, reg.abi, "challengeRebutted", [a.digest, relayerAcct.address]), true);
    assert.notEqual(await read(fwd.address, fwd.abi, "executedAt", [b.digest]), 0n);
    assert.equal(await read(eph.address, eph.abi, "balanceOf", [b.w.recipient]), b.w.amount - (b.w.amount * 50n) / 10_000n);
    assert.equal(byDigest(c.digest), "executed");
    assert.notEqual(await read(fwd.address, fwd.abi, "executedAt", [c.digest]), 0n);
    assert.equal(await read(eph.address, eph.abi, "balanceOf", [c.w.recipient]), c.w.amount - c.w.maxFee);
    // Slashing A is now impossible.
    await t.increaseTime({ seconds: 3 * 3600 });
    await t.mine({ blocks: 1 });
    await assert.rejects(walletOf(challenger).writeContract({ address: reg.address, abi: reg.abi, functionName: "slashCensored", args: [a.digest, relayerAcct.address] } as never));
    // A second scan finds nothing new.
    assert.equal((await w.scanOnce()).length, 0);

    // D (rebut) and E (relay): the answer stays in the pool because the base fee moved above its maxFeePerGas. The retry
    // must replace it at the same nonce. A second tx at the next nonce would queue behind the stuck one until the window
    // ends and the bond is slashed. Nothing is mined while only the stuck tx is there: anvil evicts a tx it cannot
    // include when it mines, a real node keeps it.
    await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 50, 600]);
    for (const [kind, outcome] of [["rebut", "rebutted"], ["relay", "executed"]] as const) {
      const x = await post();
      if (kind === "rebut") {
        await t.setBalance({ address: x.stealth.address, value: parseEther("0.01") });
        await send(x.stealth, eph.address, eph.abi, "transfer", [deployer.address, x.w.amount]);
      }
      const base = viemOps(relayer, params.address);
      const nonceBefore = await pub.getTransactionCount({ address: relayerAcct.address });
      const hashes: Hex[] = [];
      let stuckFee = 0n;
      let replaced = false;
      await t.setAutomine(false);
      const ops = {
        ...base,
        waitReceipt: async (hash: Hex) => {
          hashes.push(hash);
          if (hashes.length > 1) {
            if (hashes.length === 2) {
              replaced = (await pub.getTransaction({ hash: hashes[0]! }).catch(() => undefined)) === undefined;
              await t.setNextBlockBaseFeePerGas({ baseFeePerGas: (stuckFee * 11n) / 10n });
            }
            await t.mine({ blocks: 1 });
          } else {
            stuckFee = (await pub.getTransaction({ hash })).maxFeePerGas!;
          }
          return (await pub.waitForTransactionReceipt({ hash, timeout: 1_000, pollingInterval: 50 })).status;
        },
      };
      const sw = new ChallengeWatcher(ops, { log: () => {}, pollMs: 50, backoffBaseMs: 50, backoffMaxMs: 200, lookbackBlocks: 5n });
      setTimeout(() => void sw.stop(), 15_000).unref(); // a regression ends as "stopped" instead of hanging
      await sw.scanOnce();
      const res = await sw.drain();
      await t.setAutomine(true);
      assert.equal(replaced, true, `${kind}: the stuck tx must be replaced, not queued behind`);
      assert.equal([...res.entries()].find(([k]) => k.startsWith(x.digest.toLowerCase()))![1], outcome, kind);
      assert.equal(hashes.length, 2, `${kind}: one stuck tx, one replacement`);
      assert.equal(await pub.getTransactionCount({ address: relayerAcct.address, blockTag: "pending" }), nonceBefore + 1, `${kind}: nothing left queued`);
    }
  } finally {
    anvil.kill();
  }
});
