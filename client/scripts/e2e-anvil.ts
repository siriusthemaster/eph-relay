/**
 * End-to-end run on a local anvil (Prague rules, so EIP-7702 works). Every key here is generated fresh
 * for this run and funded with anvil_setBalance. No existing keystore is read. Nothing touches a public network.
 *
 *   forge build && npx tsx scripts/e2e-anvil.ts
 *
 * Writes ../docs/GAS.md with the gas table.
 */
import { spawn } from "node:child_process";
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  defineChain,
  encodeFunctionData,
  http,
  parseEther,
  keccak256,
  toHex,
  type Abi,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { artifact } from "../src/abi.js";
import { Relayer, pullHashOf } from "../src/relayer.js";
import { EMPTY_PULL, Mode, NO_SPONSOR, ZERO, voucherTypes, type Sponsor, type Withdrawal } from "../src/types.js";
import { signDelegation, signPermit2Pull, signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";

const PORT = 18545 + Math.floor(Math.random() * 1000);
const RPC = `http://127.0.0.1:${PORT}`;
const chain = defineChain({ id: 31337, name: "anvil", nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } });

const rows: { path: string; gas: bigint; note: string }[] = [];
const meter: [string, bigint, bigint][] = [];
const row = (path: string, gas: bigint, note = "") => {
  rows.push({ path, gas, note });
  console.log(`${path.padEnd(58)} ${gas.toString().padStart(8)}  ${note}`);
};

async function main() {
  const anvil = spawn(join(process.env.HOME!, ".foundry/bin/anvil"), ["--port", String(PORT), "--hardfork", "prague", "--silent", "--gas-price", "1000000000", "--base-fee", "1000000000"], { stdio: "ignore" });
  try {
    await waitForRpc();
    await run();
  } finally {
    anvil.kill();
  }
}

async function waitForRpc() {
  const pub = createPublicClient({ chain, transport: http(RPC) });
  for (let i = 0; i < 100; i++) {
    try {
      await pub.getChainId();
      return;
    } catch {
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  throw new Error("anvil did not start");
}

async function run() {
  const pub = createPublicClient({ chain, transport: http(RPC) }) as PublicClient;
  const test = createTestClient({ chain, mode: "anvil", transport: http(RPC) });
  const fresh = async (eth = "100") => {
    const a = privateKeyToAccount(generatePrivateKey());
    await test.setBalance({ address: a.address, value: parseEther(eth) });
    return a;
  };
  const walletOf = (a: PrivateKeyAccount) => createWalletClient({ account: a, chain, transport: http(RPC) });

  const deployer = await fresh();
  const gov = await fresh();
  const relayerAcct = await fresh();
  const watcher = await fresh();
  const integrator = await fresh();
  const mainWallet = await fresh("1");
  const bountyPool = await fresh("0");
  const dw = walletOf(deployer);

  const deploy = async (file: string, name: string, args: unknown[] = []) => {
    const { abi, bytecode } = artifact(file, name);
    const hash = await dw.deployContract({ abi, bytecode, args } as never);
    const rc = await pub.waitForTransactionReceipt({ hash });
    return { address: rc.contractAddress as Address, abi, gas: rc.gasUsed };
  };
  const send = async (who: PrivateKeyAccount, to: Address, abi: Abi, fn: string, args: unknown[], value = 0n) => {
    const hash = await walletOf(who).writeContract({ address: to, abi, functionName: fn, args, value } as never);
    const rc = await pub.waitForTransactionReceipt({ hash });
    if (rc.status !== "success") throw new Error(`${fn} reverted`);
    return rc;
  };
  const read = (to: Address, abi: Abi, fn: string, args: unknown[] = []) => pub.readContract({ address: to, abi, functionName: fn, args } as never) as Promise<any>;
  const now = async () => (await pub.getBlock()).timestamp;
  const warp = async (s: number) => {
    await test.increaseTime({ seconds: s });
    await test.mine({ blocks: 1 });
  };

  // ---------------------------------------------------------------- deploy
  const eph = await deploy("Mocks.sol", "MockEPH", [deployer.address]);
  await send(deployer, eph.address, eph.abi, "openTrading", []);
  const plain = await deploy("Mocks.sol", "PlainToken");
  const permit2 = await deploy("Permit2.sol", "Permit2");
  const params = await deploy("RelayerParams.sol", "RelayerParams", [gov.address, bountyPool.address, 2n * 86400n, 30n * 86400n]);
  const fwd = await deploy("StealthForwarder.sol", "StealthForwarder", [params.address, permit2.address]);
  const reg = await deploy("RelayerRegistry.sol", "RelayerRegistry", [eph.address, params.address, fwd.address]);
  const spot = await deploy("Mocks.sol", "MockSpot");
  await send(deployer, spot.address, spot.abi, "set", [20_000_000_000n]);
  const oracle = await deploy("SampledTwapOracle.sol", "SampledTwapOracle", [spot.address, 60n, 1800n, 7200n, 1000n]);
  const tank = await deploy("GasTank.sol", "GasTank", [eph.address, params.address, fwd.address, oracle.address]);
  await send(deployer, fwd.address, fwd.abi, "wire", [reg.address, tank.address]);
  await send(deployer, params.address, params.abi, "wire", [reg.address]);
  const delegate = await deploy("StealthDelegate.sol", "StealthDelegate", [fwd.address]);
  console.log("deployed on local anvil; forwarder", fwd.address);

  for (const [n, d] of [["StealthForwarder", fwd], ["RelayerRegistry", reg], ["GasTank", tank], ["RelayerParams", params], ["StealthDelegate", delegate], ["SampledTwapOracle", oracle]] as const) {
    row(`deploy ${n}`, d.gas, "one time");
  }

  // ---------------------------------------------------------------- relayer onboarding
  const q = await send(gov, params.address, params.abi, "queue", [1, 0, relayerAcct.address, 1n, "0x" + "00".repeat(32)]);
  const queuedId = q.logs.find((l) => l.address.toLowerCase() === params.address.toLowerCase())!.topics[1] as Hex;
  // ETH credits go live through the same timelock (decision 5). EPH credits stay off.
  const q2 = await send(gov, params.address, params.abi, "queue", [5, 0, ZERO, 0n, "0x" + "00".repeat(32)]);
  const liveId = q2.logs.find((l) => l.address.toLowerCase() === params.address.toLowerCase())!.topics[1] as Hex;
  await warp(2 * 86400);
  await send(watcher, params.address, params.abi, "execute", [queuedId]);
  await send(watcher, params.address, params.abi, "execute", [liveId]);
  const BOND = 1_000_000n * 10n ** 18n;
  await send(deployer, eph.address, eph.abi, "transfer", [relayerAcct.address, 10n * BOND]);
  const relayer = new Relayer(pub, walletOf(relayerAcct) as never, {
    forwarder: fwd.address,
    registry: reg.address,
    tank: tank.address,
    minFeeBps: 50n,
    receiptWindow: 120n,
    keepLogs: false,
  });
  const regRc = await relayer.register(eph.address, BOND, keccak256(toHex("https://relay.example/policy.json")));
  row("RelayerRegistry.register (bond 1,000,000 EPH)", regRc.gasUsed, "after approve");
  const pol = await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 50, 600]);
  row("RelayerRegistry.setPolicy", pol.gasUsed);
  await send(relayerAcct, reg.address, reg.abi, "setPolicy", [plain.address, 50, 600]);

  // ---------------------------------------------------------------- baseline: what the leak costs today
  {
    const stealth = await fresh("0");
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 1_000_000_000n]);
    const fundRc = await pub.waitForTransactionReceipt({ hash: await walletOf(mainWallet).sendTransaction({ to: stealth.address, value: parseEther("0.001") }) });
    row("baseline: main wallet sends gas ETH to stealth (leak H5)", fundRc.gasUsed, "links the two addresses");
    const to = privateKeyToAccount(generatePrivateKey()).address;
    const t = await send(stealth, plain.address, plain.abi, "transfer", [to, 1_000_000_000n]);
    row("baseline: stealth sends token itself", t.gasUsed, "second tx, same link");
  }

  const chainId = chain.id;
  const t0 = await now();
  const mk = (stealth: Address, token: Address, amount: bigint, maxFee: bigint, nonce = 1n): Withdrawal => ({
    stealth,
    token,
    amount,
    recipient: privateKeyToAccount(generatePrivateKey()).address, // fresh destination, as the H3 rule asks
    maxFee,
    nonce,
    notBefore: 0n,
    deadline: t0 + 120n * 86400n,
    exclusiveRelayer: ZERO,
    exclusiveUntil: 0n,
  });
  const assertNoEth = async (a: Address) => {
    if ((await pub.getBalance({ address: a })) !== 0n) throw new Error("stealth address holds ETH");
  };

  // ---------------------------------------------------------------- path 1: EIP-2612 permit ($EPH)
  {
    const stealth = await fresh("0");
    await send(deployer, eph.address, eph.abi, "transfer", [stealth.address, 50_000n * 10n ** 18n]);
    const w = mk(stealth.address, eph.address, 50_000n * 10n ** 18n, 250n * 10n ** 18n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const pull = await signPermitPull(stealth, { address: eph.address, name: "ephemeral", nonce: 0n, chainId }, fwd.address, w.amount, w.deadline);
    const { fee } = await relayer.validate({ withdrawal: w, stealthSig: sig, pull }, await now());
    await relayer.receipt(w, await now(), pullHashOf(sig, pull));
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull }, fee) });
    row("withdraw: EIP-2612 permit, $EPH, fee to relayer", rc.gasUsed, "one tx, stealth holds no ETH");
    await assertNoEth(stealth.address);
    const got = await read(eph.address, eph.abi, "balanceOf", [w.recipient]);
    if (got !== w.amount - fee) throw new Error("permit path amount mismatch");
  }

  // ---------------------------------------------------------------- path 2: EIP-7702 delegate (any ERC-20)
  let delegatedStealth: PrivateKeyAccount;
  {
    const stealth = await fresh("0");
    delegatedStealth = stealth;
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 2_000_000_000n]);
    const w = mk(stealth.address, plain.address, 1_000_000_000n, 10_000_000n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const authorization = await signDelegation(stealth, chainId, delegate.address, 0);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const { fee } = await relayer.validate({ withdrawal: w, stealthSig: sig, pull, authorization }, await now());
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull, authorization }, fee) });
    if (rc.status !== "success") throw new Error("7702 path failed");
    row("withdraw: EIP-7702 first use (type 4 tx + authorization)", rc.gasUsed, "token without permit");
    const w2 = mk(stealth.address, plain.address, 1_000_000_000n, 10_000_000n, 2n);
    const sig2 = await signWithdrawal(stealth, chainId, fwd.address, w2);
    const rc2 = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w2, stealthSig: sig2, pull }, fee) });
    row("withdraw: EIP-7702 already delegated", rc2.gasUsed, "second token or payment");
    await assertNoEth(stealth.address);
  }

  // ---------------------------------------------------------------- path 3: Permit2 (address already approved Permit2)
  {
    const stealth = await fresh("0");
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 1_000_000_000n]);
    // Setup: a one-time Permit2 approval. Done here with a 7702 call from the relayer, never from a linked wallet.
    const auth = await signDelegation(stealth, chainId, delegate.address, 0);
    void auth; // in production the approval comes from a wallet flow; anvil impersonation stands in for it here
    await test.impersonateAccount({ address: stealth.address });
    await test.setBalance({ address: stealth.address, value: parseEther("0.01") });
    const appr = await createWalletClient({ account: stealth.address, chain, transport: http(RPC) }).writeContract({ address: plain.address, abi: plain.abi, functionName: "approve", args: [permit2.address, 2n ** 256n - 1n] } as never);
    const apprRc = await pub.waitForTransactionReceipt({ hash: appr });
    await test.stopImpersonatingAccount({ address: stealth.address });
    await test.setBalance({ address: stealth.address, value: 0n });
    row("setup: Permit2 approval by the token holder (one time)", apprRc.gasUsed, "only if not already approved");
    const w = mk(stealth.address, plain.address, 1_000_000_000n, 10_000_000n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const pull = await signPermit2Pull(stealth, chainId, permit2.address, fwd.address, w, 1n, w.deadline);
    const { fee } = await relayer.validate({ withdrawal: w, stealthSig: sig, pull }, await now());
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull }, fee) });
    row("withdraw: Permit2 batch signature transfer", rc.gasUsed, "");
  }

  // ---------------------------------------------------------------- gas tank: ETH credits and EPH credits
  await send(integrator, tank.address, tank.abi, "depositEth", [integrator.address], parseEther("1"));
  const sponsor = async (digest: Hex, payIn: 0 | 1): Promise<Sponsor> => {
    const sp: Sponsor = { integrator: integrator.address, maxChargeWei: parseEther("0.01"), maxGasPrice: 50_000_000_000n, payIn, deadline: (await now()) + 3600n, signature: "0x" };
    sp.signature = await integrator.signTypedData({ domain: { name: "ephemeral GasTank", version: "1", chainId, verifyingContract: tank.address }, types: voucherTypes, primaryType: "Voucher", message: { ...sp, withdrawal: digest } });
    return sp;
  };
  let charged = 0n;
  {
    const stealth = await fresh("0");
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 1_000_000_000n]);
    const w = mk(stealth.address, plain.address, 1_000_000_000n, 0n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const authorization = await signDelegation(stealth, chainId, delegate.address, 0);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const sp = await sponsor(withdrawalDigest(chainId, fwd.address, w), 0);
    const before = await read(tank.address, tank.abi, "owedEth", [relayer.address]);
    await relayer.validate({ withdrawal: w, stealthSig: sig, pull, authorization, sponsor: sp }, await now());
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull, authorization, sponsor: sp }, 0n) });
    if (rc.status !== "success") {
      const { execSync } = await import("node:child_process");
      console.log(execSync(`${process.env.HOME}/.foundry/bin/cast run ${rc.transactionHash} --rpc-url ${RPC} 2>&1 | tail -30`).toString());
      console.log("gasUsed", rc.gasUsed, "price", rc.effectiveGasPrice);
      throw new Error("sponsored failed");
    }
    charged = ((await read(tank.address, tank.abi, "owedEth", [relayer.address])) as bigint) - (before as bigint);
    row("withdraw: sponsored by ETH credits, 7702 first use", rc.gasUsed, `user pays 0; tank paid relayer for ${charged / rc.effectiveGasPrice} gas`);
    meter.push(["ETH credits, 7702 first use", rc.gasUsed, charged / rc.effectiveGasPrice]);
  }
  {
    // EPH credits are closed at launch: prove it, then enable through the timelock after the 30 day gate.
    await send(deployer, eph.address, eph.abi, "transfer", [integrator.address, 10n * BOND]);
    await send(integrator, eph.address, eph.abi, "approve", [tank.address, 2n ** 256n - 1n]);
    try {
      await send(integrator, tank.address, tank.abi, "buyWithEph", [integrator.address, 1n, 0n]);
      throw new Error("EPH credits were open at launch");
    } catch (e) {
      if (String(e).includes("open at launch")) throw e;
      console.log("EPH credits closed at launch: ok");
    }
    const q3 = await send(gov, params.address, params.abi, "queue", [6, 0, ZERO, 1n, "0x" + "00".repeat(32)]);
    const enId = q3.logs.find((l) => l.address.toLowerCase() === params.address.toLowerCase())!.topics[1] as Hex;
    await warp(3 * 86400);
    try {
      await send(watcher, params.address, params.abi, "execute", [enId]);
      throw new Error("enable passed before the one month gate");
    } catch (e) {
      if (String(e).includes("before the one month")) throw e;
      console.log("enable before the one month gate reverts: ok");
    }
    await warp(28 * 86400);
    await send(watcher, params.address, params.abi, "execute", [enId]);
    // oracle needs a history first
    for (let i = 0; i < 32; i++) {
      const p = await send(watcher, oracle.address, oracle.abi, "poke", []);
      if (i === 5) row("SampledTwapOracle.poke", p.gasUsed, "keeper, once per minute or less");
      await warp(60);
    }
    const buy = await send(integrator, tank.address, tank.abi, "buyWithEph", [integrator.address, 10n * BOND, 0n]);
    row("GasTank.buyWithEph (TWAP read, rate locked)", buy.gasUsed);
    const stealth = await fresh("0");
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 1_000_000_000n]);
    const w = mk(stealth.address, plain.address, 1_000_000_000n, 0n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const authorization = await signDelegation(stealth, chainId, delegate.address, 0);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const sp = await sponsor(withdrawalDigest(chainId, fwd.address, w), 1);
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull, authorization, sponsor: sp }, 0n) });
    if (rc.status !== "success") throw new Error("sponsored EPH failed");
    row("withdraw: sponsored by EPH credits, 7702 first use", rc.gasUsed, "relayer paid in EPH at locked rate");
    // and once more from an already delegated address, to see metering without the authorization cost
    await send(deployer, plain.address, plain.abi, "mint", [stealth.address, 500_000_000n]);
    const w2 = mk(stealth.address, plain.address, 500_000_000n, 0n, 2n);
    const sig2 = await signWithdrawal(stealth, chainId, fwd.address, w2);
    const sp2 = await sponsor(withdrawalDigest(chainId, fwd.address, w2), 0);
    const before2 = await read(tank.address, tank.abi, "owedEth", [relayer.address]);
    const rc2 = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w2, stealthSig: sig2, pull, sponsor: sp2 }, 0n) });
    const c2 = ((await read(tank.address, tank.abi, "owedEth", [relayer.address])) as bigint) - (before2 as bigint);
    row("withdraw: sponsored by ETH credits, already delegated", rc2.gasUsed, `tank paid relayer for ${c2 / rc2.effectiveGasPrice} gas`);
    meter.push(["ETH credits, already delegated", rc2.gasUsed, c2 / rc2.effectiveGasPrice]);
    const cl = await pub.waitForTransactionReceipt({ hash: await relayer.claimTank() });
    row("GasTank.claim (relayer, ETH + EPH)", cl.gasUsed);
  }

  // ---------------------------------------------------------------- slashing: broken receipt, proven by execution
  await send(deployer, plain.address, plain.abi, "mint", [delegatedStealth.address, 1_000_000_000n]);
  {
    const stealth = delegatedStealth;
    const w = mk(stealth.address, plain.address, 100_000_000n, 1_000_000n, 9n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const { receipt, signature } = await relayer.receipt(w, await now(), pullHashOf(sig, pull));
    await warp(600); // the relayer never sends it
    const ex = await send(watcher, fwd.address, fwd.abi, "withdraw", [w, sig, pull, 500_000n, NO_SPONSOR]);
    row("watcher executes the late withdrawal itself", ex.gasUsed, "earns the fee");
    const sl = await send(watcher, reg.address, reg.abi, "slashLate", [receipt, signature]);
    row("RelayerRegistry.slashLate", sl.gasUsed, "2% of MIN_BOND, 10% to the prover, rest to the bounty pool");
  }
  {
    // censorship challenge against the standing policy. The slash left the bond under MIN_BOND, so the
    // relayer is inactive until it tops up.
    const top = await send(relayerAcct, eph.address, eph.abi, "approve", [reg.address, 2n ** 256n - 1n]);
    void top;
    const ab = await send(relayerAcct, reg.address, reg.abi, "addBond", [BOND / 10n]);
    row("RelayerRegistry.addBond (top up after a slash)", ab.gasUsed);
    const stealth = delegatedStealth;
    const w = mk(stealth.address, plain.address, 100_000_000n, 1_000_000n, 10n);
    const sig = await signWithdrawal(stealth, chainId, fwd.address, w);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const ch = await send(watcher, reg.address, reg.abi, "challenge", [relayer.address, w, sig, pull]);
    row("RelayerRegistry.challenge (posts request on-chain)", ch.gasUsed, "from an unlinked address");
    const rc = await pub.waitForTransactionReceipt({ hash: await relayer.submit({ withdrawal: w, stealthSig: sig, pull }, 500_000n) });
    row("relayer answers the challenge in time", rc.gasUsed, "no slash");
  }
  const poolBal = (await read(eph.address, eph.abi, "balanceOf", [bountyPool.address])) as bigint;
  if (poolBal !== (BOND * 200n) / 10_000n - (BOND * 200n) / 10_000n / 10n) throw new Error("bounty pool did not receive the slash: " + poolBal);
  console.log("bounty pool received", poolBal / 10n ** 18n, "EPH from the slash");
  // one call that must fail: two withdrawals in one tx are blocked by construction (tested in Foundry)

  writeGasTable();
  console.log("\nall e2e checks passed on local anvil");
}

function writeGasTable() {
  const out = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "docs", "GAS.md");
  const lines = [
    "**Gas table**",
    "",
    "Measured by `client/scripts/e2e-anvil.ts` on a local anvil with Prague rules (EIP-7702 on), from real",
    "transaction receipts. Each recipient is a fresh address. Glamsterdam repricing (Hoodi on 15.12) is not",
    "modelled here: anvil does not implement it yet, and first transfers to fresh addresses will cost more after it.",
    "",
    "| Step | Gas used | Note |",
    "|---|---:|---|",
    ...rows.map((r) => `| ${r.path} | ${r.gas.toLocaleString("en-US")} | ${r.note} |`),
    "",
    "**Sponsored metering check**",
    "",
    "The tank pays the relayer for (metered execution gas + 16 gas per calldata byte + SPONSOR_OVERHEAD_GAS) at the",
    "transaction gas price, capped by the voucher. Positive means the relayer is paid a little more than it spent.",
    "",
    "| Case | Gas used | Gas paid by tank | Difference |",
    "|---|---:|---:|---:|",
    ...meter.map(([n, used, paid]) => `| ${n} | ${used.toLocaleString("en-US")} | ${paid.toLocaleString("en-US")} | ${(paid - used).toLocaleString("en-US")} |`),
    "",
    "Privacy Pools withdrawals (withdrawToSink) are measured on a mainnet fork, see docs/GAS-privacy-pools.md.",
    "",
    `Generated ${new Date().toLocaleString("en-GB", { timeZone: "Europe/Bratislava" })} (Bratislava time).`,
    "",
  ];
  writeFileSync(out, lines.join("\n"));
  console.log("wrote", out);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
