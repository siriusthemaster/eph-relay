/**
 * Integration: HTTP relay server (dry run and live) against the real contracts on a local anvil. Fresh keys only, no public network.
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
import { Mode, ZERO, voucherTypes, type Sponsor, type Withdrawal } from "../src/types.js";
import { signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";
import { RelayServer, DEFAULTS, fromRelayer } from "../src/server.js";

const ANVIL = join(process.env.HOME ?? "", ".foundry/bin/anvil");

test("http server on anvil: dry run simulates only, live relays, bad signature is rejected", { skip: !existsSync(ANVIL) && "anvil not installed", timeout: 120_000 }, async () => {
  const PORT = 19545 + Math.floor(Math.random() * 1000);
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

    // Policy: registered relayer with the same setPolicy as the watcher test.
    const mk = async (amount = 1_000n * 10n ** 18n, bad = false) => {
      const stealth = await fresh("0");
      await send(deployer, eph.address, eph.abi, "transfer", [stealth.address, amount]);
      const w: Withdrawal = { stealth: stealth.address, token: eph.address, amount, recipient: privateKeyToAccount(generatePrivateKey()).address, maxFee: amount / 100n, nonce: BigInt(Math.floor(Math.random() * 1e9)), notBefore: 0n, deadline: (await now()) + 86400n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
      const sig = await signWithdrawal(stealth, chain.id, fwd.address, w);
      const pull = await signPermitPull(stealth, { address: eph.address, name: "ephemeral", nonce: 0n, chainId: chain.id }, fwd.address, w.amount, w.deadline);
      const s = (x: bigint) => x.toString();
      if (bad) w.amount -= 1n; // signature no longer matches the request
      return {
        w,
        json: {
          withdrawal: { ...w, amount: s(w.amount), maxFee: s(w.maxFee), nonce: s(w.nonce), notBefore: "0", deadline: s(w.deadline), exclusiveUntil: "0" },
          stealthSig: sig,
          pull: { mode: pull.mode, permitDeadline: s(pull.permitDeadline), v: pull.v, r: pull.r, s: pull.s, permit2Nonce: s(pull.permit2Nonce), permit2Deadline: s(pull.permit2Deadline), permit2Signature: pull.permit2Signature },
        },
      };
    };
    const post = (u: string, b: unknown) => fetch(`${u}/relay`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) });
    const run = async (dryRun: boolean, fn: (u: string) => Promise<void>) => {
      const srv = new RelayServer(fromRelayer(relayer), { ...DEFAULTS, dryRun, maxFeePerGasCap: 10n ** 12n });
      const s = await srv.listen(0);
      try { await fn(`http://127.0.0.1:${(s.address() as { port: number }).port}`); } finally { await srv.close(); }
    };
    const balance = (a: Address) => read(eph.address, eph.abi, "balanceOf", [a]) as Promise<bigint>;

    const dry = await mk();
    await run(true, async (u) => {
      const r = await post(u, dry.json);
      const j = (await r.json()) as any;
      assert.equal(r.status, 200, JSON.stringify(j));
      assert.equal(j.dryRun, true);
      assert.equal(j.fee, String((dry.w.amount * 50n) / 10_000n));
      assert.equal(await balance(dry.w.recipient), 0n, "dry run moved nothing");
      assert.equal(((await (await fetch(`${u}/health`)).json()) as any).relayer, relayerAcct.address);
    });

    await run(false, async (u) => {
      const bad = await mk(undefined, true);
      const rb = await post(u, bad.json);
      assert.equal(rb.status, 422, "wrong stealth signature fails simulation");
      assert.equal(await balance(bad.w.recipient), 0n);
      const r = await post(u, dry.json);
      const j = (await r.json()) as any;
      assert.equal(r.status, 200, JSON.stringify(j));
      assert.equal(j.dryRun, false);
      assert.match(j.txHash, /^0x[0-9a-f]{64}$/);
      assert.equal((await pub.waitForTransactionReceipt({ hash: j.txHash })).status, "success");
      assert.equal(await balance(dry.w.recipient), dry.w.amount - (dry.w.amount * 50n) / 10_000n);
      assert.equal((await post(u, dry.json)).status, 409);
    });

    // Sponsored: the relayer takes no token fee, so the voucher cap must cover the gas it spends.
    const integrator = await fresh();
    const sponsored = async (maxChargeWei: bigint) => {
      const m = await mk();
      const sp: Sponsor = { integrator: integrator.address, maxChargeWei, maxGasPrice: 10n ** 12n, payIn: 0, deadline: (await now()) + 3600n, signature: "0x" };
      sp.signature = await integrator.signTypedData({
        domain: { name: "ephemeral GasTank", version: "1", chainId: chain.id, verifyingContract: tank.address },
        types: voucherTypes, primaryType: "Voucher",
        message: { ...sp, withdrawal: withdrawalDigest(chain.id, fwd.address, m.w) },
      });
      return { w: m.w, json: { ...m.json, sponsor: { ...sp, maxChargeWei: String(sp.maxChargeWei), maxGasPrice: String(sp.maxGasPrice), deadline: String(sp.deadline) } } };
    };
    const owed = () => read(tank.address, tank.abi, "owedEth", [relayerAcct.address]) as Promise<bigint>;
    await run(false, async (u) => {
      const eth = await pub.getBalance({ address: relayerAcct.address });
      const low = await sponsored(0n);
      const rl = await post(u, low.json);
      const jl = (await rl.json()) as any;
      assert.equal(rl.status, 422, JSON.stringify(jl));
      assert.match(jl.error, /maxChargeWei 0 below the relay cost/);
      assert.equal(await balance(low.w.recipient), 0n);
      assert.equal(await pub.getBalance({ address: relayerAcct.address }), eth, "no gas spent");

      const live = await send(gov, params.address, params.abi, "queue", [5, 0, ZERO, 0n, "0x" + "00".repeat(32)]);
      await t.increaseTime({ seconds: 2 * 86400 });
      await t.mine({ blocks: 1 });
      await send(challenger, params.address, params.abi, "execute", [live.logs[0]!.topics[1] as Hex]);
      await pub.waitForTransactionReceipt({ hash: await walletOf(integrator).writeContract({ address: tank.address, abi: tank.abi, functionName: "depositEth", args: [integrator.address], value: parseEther("1") } as never) });
      const good = await sponsored(parseEther("0.01"));
      const r = await post(u, good.json);
      const j = (await r.json()) as any;
      assert.equal(r.status, 200, JSON.stringify(j));
      assert.equal(j.confirmed, true);
      assert.equal(await balance(good.w.recipient), good.w.amount);
      assert.ok((await owed()) > 0n, "the tank owes the relayer for the gas");
    });
  } finally {
    anvil.kill();
  }
});
