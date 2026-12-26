/**
 * Post-deploy smoke test for the Sepolia deployment. Ready to run once the deployer address is funded.
 *
 *   set -a; . ../.env.sepolia; set +a
 *   npx tsx scripts/smoke-sepolia.ts
 *
 * Reads ../deployments/sepolia.json (override with DEPLOYMENT). Uses the testnet-only key from PRIVATE_KEY as
 * governor and funder. Every other actor (two relayers, integrator, watcher, stealth addresses) is a fresh key
 * created in memory for this run. Stealth addresses never hold ETH. Refuses to run on any chain except Sepolia
 * (or a local anvil started with chain id 11155111 and LOCAL_ANVIL=1). Writes ../docs/SEPOLIA_SMOKE.md.
 */
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createPublicClient, createTestClient, createWalletClient, formatEther, http, keccak256, parseEther, toHex,
  type Abi, type Address, type Hex,
} from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { sepolia } from "viem/chains";
import { artifact } from "../src/abi.js";
import { Relayer, pullHashOf } from "../src/relayer.js";
import { EMPTY_PULL, Mode, NO_SPONSOR, ZERO, voucherTypes, type Sponsor, type Withdrawal } from "../src/types.js";
import { signDelegation, signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const RPC = process.env.SEPOLIA_RPC_URL ?? "https://ethereum-sepolia-rpc.publicnode.com";
const LOCAL = process.env.LOCAL_ANVIL === "1";
const MIN_FUNDS = parseEther("0.06");
const E18 = 10n ** 18n;

const chain = { ...sepolia, rpcUrls: { default: { http: [RPC] } } };
const pub = createPublicClient({ chain, transport: http(RPC) });
const test = createTestClient({ chain, mode: "anvil", transport: http(RPC) });

type Dep = Record<string, Address> & { chainId: number };
const dep = JSON.parse(readFileSync(process.env.DEPLOYMENT ?? join(ROOT, "deployments", "sepolia.json"), "utf8")) as unknown as Dep;
const ABI = {
  params: artifact("RelayerParams.sol").abi,
  fwd: artifact("StealthForwarder.sol").abi,
  reg: artifact("RelayerRegistry.sol").abi,
  tank: artifact("GasTank.sol").abi,
  oracle: artifact("SampledTwapOracle.sol").abi,
  eph: artifact("TestTokens.sol", "TestEPH").abi,
  plain: artifact("TestTokens.sol", "TestPlain").abi,
};
const Kind = { SET_PARAM: 0, ADMIT: 1, EJECT: 2, SET_GOVERNOR: 3, SET_BOUNTY_POOL: 4, GO_LIVE_ETH: 5, SET_EPH_CREDITS: 6 } as const;
const Param = { LATE_GRACE: 2 } as const;
const Z32 = ("0x" + "00".repeat(32)) as Hex;

const log: { step: string; gas?: bigint; tx?: Hex; note?: string }[] = [];
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const say = (s: string) => console.log(s);

// Public Sepolia RPCs are load balanced: gas estimation can hit a node one block behind and report a bogus revert.
// Nothing is broadcast when estimation fails, so retrying the call is safe.
const walletOf = (a: PrivateKeyAccount) => {
  const w = createWalletClient({ account: a, chain, transport: http(RPC) });
  const write = w.writeContract.bind(w) as (args: unknown) => Promise<Hex>;
  (w as unknown as { writeContract: (args: unknown) => Promise<Hex> }).writeContract = async (args: unknown) => {
    for (let i = 0; ; i++) {
      try { return await write(args); } catch (e) {
        if (i >= 4 || !String(e).includes("reverted")) throw e;
        await new Promise((r) => setTimeout(r, 3000));
      }
    }
  };
  return w;
};
const read = <T = any>(to: Address, abi: Abi, fn: string, args: unknown[] = []) => pub.readContract({ address: to, abi, functionName: fn, args } as never) as Promise<T>;
const chainNow = async () => (await pub.getBlock()).timestamp;

async function waitUntil(ts: bigint, tick?: () => Promise<void>) {
  for (;;) {
    const n = await chainNow();
    if (n >= ts) return;
    if (LOCAL) {
      await test.increaseTime({ seconds: Number(ts - n) + 1 });
      await test.mine({ blocks: 1 });
      return;
    }
    if (tick) await tick();
    else await sleep(4000);
  }
}

async function send(who: PrivateKeyAccount, to: Address, abi: Abi, fn: string, args: unknown[], step: string, value = 0n, note = "") {
  const hash = await walletOf(who).writeContract({ address: to, abi, functionName: fn, args, value } as never);
  const rc = await pub.waitForTransactionReceipt({ hash });
  if (rc.status !== "success") throw new Error(`${step}: ${fn} reverted (${hash})`);
  log.push({ step, gas: rc.gasUsed, tx: hash, note });
  say(`ok  ${step}  gas ${rc.gasUsed}`);
  return rc;
}

async function expectRevert(p: Promise<unknown>, needle: string, step: string) {
  try {
    await p;
  } catch (e) {
    if (String(e).includes(needle)) { say(`ok  ${step} (reverted with ${needle})`); log.push({ step, note: `reverted with ${needle}` }); return; }
    throw new Error(`${step}: wrong revert: ${String(e).slice(0, 300)}`);
  }
  throw new Error(`${step}: expected revert ${needle}, but it succeeded`);
}

async function main() {
  const pk = process.env.PRIVATE_KEY as Hex | undefined;
  if (!pk) throw new Error("PRIVATE_KEY missing (source ../.env.sepolia)");
  const deployer = privateKeyToAccount(pk);
  const chainId = await pub.getChainId();
  if (chainId !== 11155111) throw new Error(`refusing to run: chain id ${chainId} is not Sepolia`);
  if (dep.chainId !== 11155111) throw new Error("deployment file is not for Sepolia");
  if (deployer.address.toLowerCase() !== dep.deployer.toLowerCase()) throw new Error("PRIVATE_KEY is not the deployer of this deployment");
  for (const [k, a] of Object.entries(dep)) {
    if (["chainId", "deployer", "governor", "bountyPool"].includes(k)) continue;
    if ((await pub.getCode({ address: a as Address })) === undefined) throw new Error(`no code at ${k} ${a}`);
  }
  const bal = await pub.getBalance({ address: deployer.address });
  say(`deployer ${deployer.address} balance ${formatEther(bal)} ETH`);
  if (bal < MIN_FUNDS) throw new Error(`deployer needs at least ${formatEther(MIN_FUNDS)} Sepolia ETH, has ${formatEther(bal)}`);

  const pool = (await read<Address>(dep.params, ABI.params, "bountyPool"));
  const timelock = await read<bigint>(dep.params, ABI.params, "get", [12]);
  const BOND = await read<bigint>(dep.params, ABI.params, "get", [0]);
  say(`timelock ${timelock}s, bond ${BOND / E18} tEPH, bounty pool ${pool}`);

  // ---------------------------------------------------------------- actors (fresh, in memory only)
  const fresh = () => privateKeyToAccount(generatePrivateKey());
  const ephRelayerAcct = fresh(); // the relayer ephemeral runs itself: no privileges
  const extRelayerAcct = fresh(); // an outside relayer
  const integrator = fresh();
  const watcher = fresh();
  const funded = [ephRelayerAcct, extRelayerAcct, integrator, watcher];
  const amounts = [parseEther("0.01"), parseEther("0.01"), parseEther("0.02"), parseEther("0.01")];
  for (let i = 0; i < funded.length; i++) {
    const hash = await walletOf(deployer).sendTransaction({ to: funded[i].address, value: amounts[i] });
    await pub.waitForTransactionReceipt({ hash });
  }
  say("funded relayers, integrator and watcher with Sepolia ETH from the deployer");

  const mkRelayer = (a: PrivateKeyAccount) =>
    new Relayer(pub as never, walletOf(a) as never, { forwarder: dep.forwarder, registry: dep.registry, tank: dep.tank, minFeeBps: 50n, receiptWindow: 120n, keepLogs: false });
  const ephRelayer = mkRelayer(ephRelayerAcct);
  const extRelayer = mkRelayer(extRelayerAcct);

  // ---------------------------------------------------------------- governance batch 1 (timelocked)
  const queue = async (kind: number, param: number, target: Address, value: bigint, step: string) => {
    const rc = await send(deployer, dep.params, ABI.params, "queue", [kind, param, target, value, Z32], `queue ${step}`);
    const id = rc.logs.find((l) => l.address.toLowerCase() === dep.params.toLowerCase())!.topics[1] as Hex;
    const eta = ((await read<any>(dep.params, ABI.params, "proposals", [id])) as readonly unknown[])[5] as bigint;
    return { id, eta, step };
  };
  const execAll = async (ps: { id: Hex; eta: bigint; step: string }[]) => {
    await waitUntil(ps.reduce((m, p) => (p.eta > m ? p.eta : m), 0n) + 1n);
    for (const p of ps) await send(watcher, dep.params, ABI.params, "execute", [p.id], `execute ${p.step}`);
  };

  const liveAt = await read<bigint>(dep.params, ABI.params, "ethCreditsLiveAt");
  const batch1 = [
    await queue(Kind.ADMIT, 0, ephRelayerAcct.address, 1n, "admit ephemeral relayer"),
    await queue(Kind.ADMIT, 0, extRelayerAcct.address, 1n, "admit external relayer"),
    await queue(Kind.SET_PARAM, Param.LATE_GRACE, ZERO, 30n, "LATE_GRACE 30 s (testnet speed)"),
    ...(liveAt === 0n ? [await queue(Kind.GO_LIVE_ETH, 0, ZERO, 0n, "go live: ETH credits")] : []),
  ];
  await execAll(batch1);
  const live = await read<bigint>(dep.params, ABI.params, "ethCreditsLiveAt");
  say(`ETH credits live at ${live}`);

  // EPH credits: closed now, must stay closed until live + delay and a timelocked enable.
  const ephDelay = await read<bigint>(dep.params, ABI.params, "ephCreditDelay");
  const alreadyEnabled = await read<boolean>(dep.params, ABI.params, "ephCreditsEnabled");
  const enable = alreadyEnabled ? undefined : await queue(Kind.SET_EPH_CREDITS, 0, ZERO, 1n, "enable EPH credits");
  if (enable) {
    await waitUntil(enable.eta + 1n);
    if ((await chainNow()) < live + ephDelay) {
      await expectRevert(
        pub.simulateContract({ address: dep.params, abi: ABI.params, functionName: "execute", args: [enable.id], account: watcher.address } as never),
        "EphCreditsTooEarly", "enable EPH credits before the delay gate",
      );
    }
  }

  // ---------------------------------------------------------------- tokens and relayer registration
  const mint = (to: Address, amt: bigint, step: string) => send(deployer, dep.tEPH, ABI.eph, "mint", [to, amt], step);
  for (const [name, a] of [["ephemeral relayer", ephRelayerAcct], ["external relayer", extRelayerAcct]] as const) {
    await mint(a.address, 2n * BOND, `mint tEPH for ${name}`);
  }
  const regGas: bigint[] = [];
  for (const [name, r] of [["ephemeral relayer", ephRelayer], ["external relayer", extRelayer]] as const) {
    const rc = await r.register(dep.tEPH, BOND, keccak256(toHex(`https://relay.example/${name}.json`)));
    regGas.push(rc.gasUsed);
    log.push({ step: `register ${name} with the same bond`, gas: rc.gasUsed, tx: rc.transactionHash });
    say(`ok  register ${name} (bond ${BOND / E18} tEPH)`);
    await send(r.wallet.account as PrivateKeyAccount, dep.registry, ABI.reg, "setPolicy", [dep.tEPH, 50, 600], `setPolicy tEPH ${name}`);
    await send(r.wallet.account as PrivateKeyAccount, dep.registry, ABI.reg, "setPolicy", [dep.tPLAIN, 50, 600], `setPolicy tPLAIN ${name}`);
  }
  if (regGas.length === 2 && (await read<any>(dep.registry, ABI.reg, "relayers", [ephRelayerAcct.address]))[0] !== (await read<any>(dep.registry, ABI.reg, "relayers", [extRelayerAcct.address]))[0]) {
    throw new Error("relayer bonds differ");
  }

  // ---------------------------------------------------------------- withdrawals
  const t0 = await chainNow();
  const mk = (stealth: Address, token: Address, amount: bigint, maxFee: bigint, nonce = 1n): Withdrawal => ({
    stealth, token, amount, recipient: fresh().address, maxFee, nonce, notBefore: 0n,
    deadline: t0 + 86400n, exclusiveRelayer: ZERO, exclusiveUntil: 0n,
  });
  const noEth = async (a: Address) => { if ((await pub.getBalance({ address: a })) !== 0n) throw new Error("stealth address holds ETH"); };
  const tokenBal = (t: Address, abi: Abi, a: Address) => read<bigint>(t, abi, "balanceOf", [a]);

  // A. EIP-2612 permit with the tEPH stand-in, through the external relayer, fee out of the token
  {
    const stealth = fresh();
    await mint(stealth.address, 50_000n * E18, "mint tEPH to a token-only stealth address");
    const w = mk(stealth.address, dep.tEPH, 50_000n * E18, 250n * E18);
    const sig = await signWithdrawal(stealth, chainId, dep.forwarder, w);
    const pull = await signPermitPull(stealth, { address: dep.tEPH, name: await read<string>(dep.tEPH, ABI.eph, "name"), nonce: 0n, chainId }, dep.forwarder, w.amount, w.deadline);
    const { fee } = await extRelayer.validate({ withdrawal: w, stealthSig: sig, pull }, await chainNow());
    const hash = await extRelayer.submit({ withdrawal: w, stealthSig: sig, pull }, fee);
    const rc = await pub.waitForTransactionReceipt({ hash });
    if (rc.status !== "success") throw new Error("permit withdrawal failed");
    log.push({ step: "withdraw: EIP-2612 permit, tEPH, relayer fee from the token", gas: rc.gasUsed, tx: hash });
    say(`ok  permit withdrawal, gas ${rc.gasUsed}`);
    await noEth(stealth.address);
    if ((await tokenBal(dep.tEPH, ABI.eph, w.recipient)) !== w.amount - fee) throw new Error("recipient amount mismatch");
    if ((await tokenBal(dep.tEPH, ABI.eph, dep.forwarder)) !== 0n) throw new Error("forwarder holds funds");
  }
  // B. EIP-7702 delegate, token without permit, through the ephemeral relayer
  const delegated = fresh();
  {
    await send(deployer, dep.tPLAIN, ABI.plain, "mint", [delegated.address, 5_000_000_000n], "mint tPLAIN to a token-only stealth address");
    const w = mk(delegated.address, dep.tPLAIN, 1_000_000_000n, 10_000_000n);
    const sig = await signWithdrawal(delegated, chainId, dep.forwarder, w);
    const authorization = await signDelegation(delegated, chainId, dep.delegate, 0);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const { fee } = await ephRelayer.validate({ withdrawal: w, stealthSig: sig, pull, authorization }, await chainNow());
    const hash = await ephRelayer.submit({ withdrawal: w, stealthSig: sig, pull, authorization }, fee);
    const rc = await pub.waitForTransactionReceipt({ hash });
    if (rc.status !== "success") throw new Error("7702 withdrawal failed");
    log.push({ step: "withdraw: EIP-7702 first use, token without permit", gas: rc.gasUsed, tx: hash });
    say(`ok  7702 withdrawal, gas ${rc.gasUsed}`);
    await noEth(delegated.address);
  }
  // C. Sponsored by ETH credits (the user pays nothing, not even a token fee)
  const sponsorFor = async (digest: Hex, payIn: 0 | 1): Promise<Sponsor> => {
    const fees = await pub.estimateFeesPerGas();
    const sp: Sponsor = { integrator: integrator.address, maxChargeWei: parseEther("0.004"), maxGasPrice: fees.maxFeePerGas * 3n, payIn, deadline: (await chainNow()) + 3600n, signature: "0x" };
    sp.signature = await integrator.signTypedData({ domain: { name: "ephemeral GasTank", version: "1", chainId, verifyingContract: dep.tank }, types: voucherTypes, primaryType: "Voucher", message: { ...sp, withdrawal: digest } });
    return sp;
  };
  const sponsoredWithdrawal = async (relayer: Relayer, payIn: 0 | 1, label: string) => {
    const stealth = fresh();
    await send(deployer, dep.tPLAIN, ABI.plain, "mint", [stealth.address, 1_000_000_000n], `mint tPLAIN for ${label}`);
    const w = mk(stealth.address, dep.tPLAIN, 1_000_000_000n, 0n);
    const sig = await signWithdrawal(stealth, chainId, dep.forwarder, w);
    const authorization = await signDelegation(stealth, chainId, dep.delegate, 0);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const sp = await sponsorFor(withdrawalDigest(chainId, dep.forwarder, w), payIn);
    await relayer.validate({ withdrawal: w, stealthSig: sig, pull, authorization, sponsor: sp }, await chainNow());
    const hash = await relayer.submit({ withdrawal: w, stealthSig: sig, pull, authorization, sponsor: sp }, 0n);
    const rc = await pub.waitForTransactionReceipt({ hash });
    if (rc.status !== "success") throw new Error(`${label} failed`);
    log.push({ step: `withdraw: ${label}`, gas: rc.gasUsed, tx: hash });
    say(`ok  ${label}, gas ${rc.gasUsed}`);
    await noEth(stealth.address);
    if ((await tokenBal(dep.tPLAIN, ABI.plain, w.recipient)) !== w.amount) throw new Error("sponsored: recipient did not get the full amount");
  };
  await send(integrator, dep.tank, ABI.tank, "depositEth", [integrator.address], "integrator prepays ETH credits", parseEther("0.01"));
  await sponsoredWithdrawal(ephRelayer, 0, "sponsored by ETH credits (ephemeral relayer)");
  const owedEth = await read<bigint>(dep.tank, ABI.tank, "owedEth", [ephRelayerAcct.address]);
  if (owedEth === 0n) throw new Error("relayer was not credited");
  await send(ephRelayerAcct, dep.tank, ABI.tank, "claim", [], "relayer claims ETH from the tank");

  // D. EPH credits: closed before the gate, open after
  await expectRevert(
    pub.simulateContract({ address: dep.tank, abi: ABI.tank, functionName: "buyWithEph", args: [integrator.address, 1n, 0n], account: integrator.address } as never),
    "EphCreditsClosed", "buyWithEph while EPH credits are closed",
  );
  await mint(integrator.address, 5_000_000n * E18, "mint tEPH for the integrator");
  await send(integrator, dep.tEPH, ABI.eph, "approve", [dep.tank, 2n ** 256n - 1n], "integrator approves the tank");
  // build oracle history while waiting for the gate (poke at most every 10 s)
  const poke = async () => {
    try {
      await send(watcher, dep.oracle, ABI.oracle, "poke", [], "oracle poke");
    } catch { /* too soon, retry */ }
    await sleep(LOCAL ? 0 : 6000);
  };
  const gateAt = (enable ? (enable.eta > live + ephDelay ? enable.eta : live + ephDelay) : 0n) + 2n;
  if (!LOCAL) await waitUntil(gateAt, poke); else await waitUntil(gateAt);
  if (enable) await send(watcher, dep.params, ABI.params, "execute", [enable.id], "execute enable EPH credits");
  if (!(await read<boolean>(dep.params, ABI.params, "ephCreditsOpen"))) throw new Error("EPH credits did not open");
  for (let i = 0; i < 30; i++) {
    try { await read(dep.oracle, ABI.oracle, "twapWeiPerEph"); break; } catch {
      if (LOCAL) { await test.increaseTime({ seconds: 20 }); await test.mine({ blocks: 1 }); }
      else await sleep(8000);
      await send(watcher, dep.oracle, ABI.oracle, "poke", [], "oracle poke").catch(() => undefined);
    }
  }
  await send(integrator, dep.tank, ABI.tank, "buyWithEph", [integrator.address, 2_000_000n * E18, 0n], "integrator buys EPH credits (TWAP minus 30%)");
  await sponsoredWithdrawal(extRelayer, 1, "sponsored by EPH credits (external relayer)");
  await send(extRelayerAcct, dep.tank, ABI.tank, "claim", [], "relayer claims tEPH from the tank");

  // ---------------------------------------------------------------- slashing: automatic path, then governance path
  const poolBal = () => tokenBal(dep.tEPH, ABI.eph, pool);
  {
    const stealth = delegated;
    await send(deployer, dep.tPLAIN, ABI.plain, "mint", [stealth.address, 500_000_000n], "mint tPLAIN for the slash drill");
    const w = mk(stealth.address, dep.tPLAIN, 100_000_000n, 1_000_000n, 9n);
    const sig = await signWithdrawal(stealth, chainId, dep.forwarder, w);
    const pull = { ...EMPTY_PULL, mode: Mode.DELEGATE };
    const { receipt, signature } = await extRelayer.receipt(w, await chainNow(), pullHashOf(sig, pull));
    const relayBy = receipt.relayBy;
    say("external relayer signed a receipt and now goes silent");
    await waitUntil(relayBy + 30n + 14n);
    await send(watcher, dep.forwarder, ABI.fwd, "withdraw", [w, sig, pull, 500_000n, NO_SPONSOR], "watcher executes the late withdrawal", 0n, "earns the fee");
    const before = await poolBal();
    const bondBefore = ((await read<any>(dep.registry, ABI.reg, "relayers", [extRelayerAcct.address]))[0]) as bigint;
    await send(watcher, dep.registry, ABI.reg, "slashLate", [receipt, signature], "automatic slash: 2% of MIN_BOND");
    const slash = (BOND * 200n) / 10_000n;
    const toPool = await poolBal() - before;
    if (toPool !== slash - slash / 10n) throw new Error(`pool got ${toPool}, expected ${slash - slash / 10n}`);
    const bondAfter = ((await read<any>(dep.registry, ABI.reg, "relayers", [extRelayerAcct.address]))[0]) as bigint;
    if (bondBefore - bondAfter !== slash) throw new Error("bond did not drop by 2%");
    log.push({ step: "bounty pool received (automatic slash)", note: `${toPool / E18} tEPH` });
    say(`ok  bounty pool +${toPool / E18} tEPH (nothing burned)`);
  }
  {
    const bondLeft = ((await read<any>(dep.registry, ABI.reg, "relayers", [extRelayerAcct.address]))[0]) as bigint;
    const before = await poolBal();
    const rc = await send(deployer, dep.params, ABI.params, "queue", [Kind.EJECT, 0, extRelayerAcct.address, 1000n, keccak256(toHex("smoke test evidence"))], "queue governance slash (eject, 10%)");
    const id = rc.logs.find((l) => l.address.toLowerCase() === dep.params.toLowerCase())!.topics[1] as Hex;
    const eta = ((await read<any>(dep.params, ABI.params, "proposals", [id])) as readonly unknown[])[5] as bigint;
    await waitUntil(eta + 1n);
    await send(watcher, dep.params, ABI.params, "execute", [id], "execute governance slash");
    const got = (await poolBal()) - before;
    if (got !== bondLeft / 10n) throw new Error(`governance slash: pool got ${got}, expected ${bondLeft / 10n}`);
    say(`ok  governance slash sent ${got / E18} tEPH to the bounty pool`);
    log.push({ step: "bounty pool received (governance slash)", note: `${got / E18} tEPH` });
    if (await read<boolean>(dep.registry, ABI.reg, "isActive", [extRelayerAcct.address])) throw new Error("ejected relayer still active");
    if (!(await read<boolean>(dep.registry, ABI.reg, "isActive", [ephRelayerAcct.address]))) throw new Error("ephemeral relayer should be unaffected");
  }

  // ---------------------------------------------------------------- sweep leftovers back to the deployer
  for (const a of funded) {
    const b = await pub.getBalance({ address: a.address });
    const fees = await pub.estimateFeesPerGas();
    const cost = 21_000n * fees.maxFeePerGas * 2n;
    if (b > cost) {
      await walletOf(a).sendTransaction({ to: deployer.address, value: b - cost, maxFeePerGas: fees.maxFeePerGas * 2n / 1n, gas: 21_000n }).catch(() => undefined);
    }
  }
  writeReport(deployer.address);
  say("\nSMOKE TEST PASSED");
}



function writeReport(deployer: Address) {
  const link = (h?: Hex) => (h ? `[tx](https://sepolia.etherscan.io/tx/${h})` : "");
  const lines = [
    "**Sepolia smoke test**",
    "",
    `Deployer and governor (testnet only): [${deployer}](https://sepolia.etherscan.io/address/${deployer})`,
    "",
    "Contracts:",
    "",
    ...Object.entries(dep).filter(([k]) => k !== "chainId").map(([k, a]) => `- ${k}: [${a}](https://sepolia.etherscan.io/address/${a})`),
    "",
    "| Step | Gas | Link | Note |",
    "|---|---:|---|---|",
    ...log.map((l) => `| ${l.step} | ${l.gas?.toLocaleString("en-US") ?? ""} | ${link(l.tx)} | ${l.note ?? ""} |`),
    "",
    `Run at ${new Date().toLocaleString("en-GB", { timeZone: "Europe/Bratislava" })} (Bratislava time). tEPH is a worthless test token standing in for $EPH. Not reviewed. Not mainnet.`,
    "",
  ];
  if (LOCAL) { console.log("local rehearsal: report not written"); return; }
  writeFileSync(join(ROOT, "docs", "SEPOLIA_SMOKE.md"), lines.join("\n"));
}

main().catch((e) => { console.error(e); process.exit(1); });
