/**
 * Mainnet FORK rehearsal of the eph-relay deployment. Runs ONLY against a local anvil fork of Ethereum mainnet.
 *
 *   ./script/mainnet/20-fork-sim.sh        (starts anvil, deploys DeployMainnet.s.sol, runs this file)
 *
 * Uses the REAL $EPH (0xc1A5D2A623C44408553Fe720570530e1710b9F46), the real Permit2 and the real Uniswap v4 EPH pool
 * as price source. Balances are written with anvil_setStorageAt (EPH and WETH balanceOf both sit at slot 3), which only
 * exists on the local fork. The governor is the REAL Safe of the deployment (GOVERNOR_ADDR), impersonated by anvil: no key exists for it. Time is moved with anvil, so the real
 * 2 day timelock and the 30 day EPH credit gate are exercised. Refuses to run unless the RPC is 127.0.0.1 or localhost
 * and the node answers anvil_nodeInfo. It can never touch a public network, and it never loads a keystore.
 */
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  concat, createPublicClient, createTestClient, createWalletClient, formatEther, http, keccak256, pad, parseEther, toHex,
  type Abi, type Address, type Hex,
} from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { mainnet } from "viem/chains";
import { artifact } from "../src/abi.js";
import { Relayer, pullHashOf } from "../src/relayer.js";
import { EMPTY_PULL, Mode, NO_SPONSOR, ZERO, voucherTypes, type Sponsor, type Withdrawal } from "../src/types.js";
import { signDelegation, signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const RPC = process.env.FORK_RPC_URL ?? "http://127.0.0.1:8546";
const LOCAL = true;
if (!/^http:\/\/(127\.0\.0\.1|localhost)(:\d+)?\/?$/.test(RPC)) { console.error("refusing to run: FORK_RPC_URL must be a local anvil fork"); process.exit(1); }
const WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2" as Address; // a real token without permit, for the EIP-7702 path
const MIN_FUNDS = parseEther("0.06");
const E18 = 10n ** 18n;

const chain = { ...mainnet, rpcUrls: { default: { http: [RPC] } } };
const pub = createPublicClient({ chain, transport: http(RPC) });
const test = createTestClient({ chain, mode: "anvil", transport: http(RPC) });

type Dep = Record<string, Address> & { chainId: number };
const raw = JSON.parse(readFileSync(process.env.DEPLOYMENT ?? join(ROOT, "deployments", "mainnet-fork.json"), "utf8")) as Record<string, string | number>;
const dep = { ...raw, tEPH: raw.eph, tPLAIN: WETH } as unknown as Dep;
const ABI = {
  params: artifact("RelayerParams.sol").abi,
  fwd: artifact("StealthForwarder.sol").abi,
  reg: artifact("RelayerRegistry.sol").abi,
  tank: artifact("GasTank.sol").abi,
  oracle: artifact("SampledTwapOracle.sol").abi,
  eph: artifact("TestTokens.sol", "TestEPH").abi,
  plain: artifact("TestTokens.sol", "TestPlain").abi,
};
const Kind = { SET_PARAM: 0, ADMIT: 1, EJECT: 2, SET_GOVERNOR: 3, SET_BOUNTY_POOL: 4, GO_LIVE_ETH: 5, SET_EPH_CREDITS: 6, SET_ORACLE: 7 } as const;
type Acct = PrivateKeyAccount | { address: Address; type: "json-rpc" };
const Param = { LATE_GRACE: 2 } as const;
const Z32 = ("0x" + "00".repeat(32)) as Hex;

const log: { step: string; gas?: bigint; tx?: Hex; note?: string }[] = [];
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const say = (s: string) => console.log(s);

// Public Sepolia RPCs are load balanced: gas estimation can hit a node one block behind and report a bogus revert.
// Nothing is broadcast when estimation fails, so retrying the call is safe.
const walletOf = (a: Acct) => {
  const w = createWalletClient({ account: a as never, chain, transport: http(RPC) });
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

async function send(who: Acct, to: Address, abi: Abi, fn: string, args: unknown[], step: string, value = 0n, note = "") {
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
  const govAddr = process.env.GOVERNOR_ADDR as Address | undefined;
  if (!govAddr) throw new Error("GOVERNOR_ADDR missing (the Safe, set by 20-fork-sim.sh)");
  const deployer: Acct = { address: govAddr, type: "json-rpc" }; // in this file "deployer" is the governor (the Safe, impersonated on the fork)
  const chainId = await pub.getChainId();
  if (chainId !== 1) throw new Error(`refusing to run: chain id ${chainId} is not the mainnet fork (1)`);
  await (test as unknown as { request: (a: { method: string; params?: unknown[] }) => Promise<unknown> }).request({ method: "anvil_nodeInfo" }); // throws on a public node
  if (dep.chainId !== 1) throw new Error("deployment file is not for chain id 1");
  if (deployer.address.toLowerCase() !== dep.governor.toLowerCase()) throw new Error("GOVERNOR_ADDR is not the governor of this deployment");
  if (dep.eph.toLowerCase() !== "0xc1a5d2a623c44408553fe720570530e1710b9f46") throw new Error("deployment does not use the real EPH");
  const ethOnly = await read<boolean>(dep.params, artifact("RelayerParams.sol").abi, "ethCreditsOnly");
  say(`deployment mode: ${ethOnly ? "ETH credits only (EPH credits hard-closed, no oracle)" : "ETH credits + EPH credits behind the oracle"}`);
  for (const k of ethOnly ? ["eph", "permit2", "params", "forwarder", "registry", "tank", "delegate"] : ["eph", "permit2", "stateView", "params", "forwarder", "registry", "spotSource", "oracle", "tank", "delegate"]) {
    if ((await pub.getCode({ address: dep[k] as Address })) === undefined) throw new Error(`no code at ${k} ${dep[k]}`);
  }
  const rpcRaw = (method: string, params: unknown[]) => (pub as unknown as { request: (a: { method: string; params: unknown[] }) => Promise<unknown> }).request({ method, params });
  const setBal = (a: Address, v: bigint) => rpcRaw("anvil_setBalance", [a, toHex(v)]);
  // balanceOf is the mapping at storage slot 3 for both the real EPH (solmate) and WETH9
  const fund = async (token: Address, who: Address, amt: bigint, step: string) => {
    const slot = keccak256(concat([pad(who, { size: 32 }), pad("0x03", { size: 32 })]));
    await rpcRaw("anvil_setStorageAt", [token, slot, pad(toHex(amt), { size: 32 })]);
    log.push({ step, note: "anvil storage write (fork only)" });
    say(`ok  ${step}`);
  };
  await rpcRaw("anvil_impersonateAccount", [deployer.address]);
  await setBal(deployer.address, parseEther("5"));
  if (((await pub.getCode({ address: deployer.address }))?.length ?? 0) < 4) throw new Error("governor Safe has no code on the fork");
  const bal = await pub.getBalance({ address: deployer.address });
  say(`governor ${deployer.address} balance ${formatEther(bal)} ETH (fork)`);
  if (!ethOnly) {
    const source = (await read<bigint>(dep.spotSource, artifact("V4SpotSource.sol").abi, "spotWeiPerEph"));
    say(`real v4 EPH pool spot: ${source} wei per 1e18 EPH`);
  }

  const pool = (await read<Address>(dep.params, ABI.params, "bountyPool"));
  const timelock = await read<bigint>(dep.params, ABI.params, "get", [12]);
  const BOND = await read<bigint>(dep.params, ABI.params, "get", [0]);
  say(`timelock ${timelock}s, bond ${BOND / E18} tEPH, bounty pool ${pool}`);

  // ---------------------------------------------------------------- launch state and stranger checks (before anything is queued)
  {
    const must = (c: boolean, m: string) => { if (!c) throw new Error(`launch state: ${m}`); say(`ok  launch state: ${m}`); };
    must((await read<string>(dep.params, ABI.params, "governor")).toLowerCase() === govAddr.toLowerCase(), "params.governor is the Safe");
    must((await read<string>(dep.params, ABI.params, "bountyPool")).toLowerCase() === govAddr.toLowerCase(), "params.bountyPool is the Safe");
    must((await read<bigint>(dep.params, ABI.params, "minTimelock")) === 172800n && timelock === 172800n, "timelock is 2 days (floor and active value)");
    must((await read<bigint>(dep.params, ABI.params, "ephCreditDelay")) === 2592000n, "EPH credit delay is 30 days");
    must((await read<bigint>(dep.params, ABI.params, "ethCreditsLiveAt")) === 0n, "ETH credits not live yet");
    must(!(await read<boolean>(dep.params, ABI.params, "ephCreditsEnabled")) && !(await read<boolean>(dep.params, ABI.params, "ephCreditsOpen")), "EPH credits closed (not enabled, not open)");
    // The smoke test runs whichever variant the fork deployed (dep file says which). Only when the caller names the variant
    // it expects (20-fork-sim.sh passes EXPECT_ETH_ONLY from .env.mainnet-kit) is a mismatch an error.
    const expect = process.env.EXPECT_ETH_ONLY;
    if (expect === "true" || expect === "false") must(ethOnly === (expect === "true"), `ethCreditsOnly is ${expect} (as expected for this fork run)`);
    else say(`     launch state: ethCreditsOnly is ${ethOnly} (no expected variant given)`);
    must((await read<bigint>(dep.params, ABI.params, "get", [10])) === 0n, "relayer admission closed");
    if (ethOnly) must((await read<string>(dep.tank, ABI.tank, "oracle")).toLowerCase() === ZERO.toLowerCase(), "tank.oracle is empty (ETH credits only)");
    else must((await read<string>(dep.tank, ABI.tank, "oracle")).toLowerCase() === dep.oracle.toLowerCase(), "tank.oracle is the deployed TWAP oracle");
    must((await read<string>(dep.params, ABI.params, "tank")).toLowerCase() === dep.tank.toLowerCase(), "params.tank is wired");
    const stranger = privateKeyToAccount(generatePrivateKey());
    await setBal(stranger.address, parseEther("1"));
    const sim = (to: Address, abi: Abi, fn: string, args: unknown[]) => pub.simulateContract({ address: to, abi, functionName: fn, args, account: stranger.address } as never);
    await expectRevert(sim(dep.params, ABI.params, "queue", [Kind.ADMIT, 0, stranger.address, 1n, Z32]), "NotGovernor", "stranger queues ADMIT (himself)");
    await expectRevert(sim(dep.params, ABI.params, "queue", [Kind.GO_LIVE_ETH, 0, ZERO, 0n, Z32]), "NotGovernor", "stranger queues GO_LIVE_ETH");
    await expectRevert(sim(dep.params, ABI.params, "queue", [Kind.SET_EPH_CREDITS, 0, ZERO, 1n, Z32]), "NotGovernor", "stranger queues SET_EPH_CREDITS");
    await expectRevert(sim(dep.params, ABI.params, "queue", [Kind.SET_GOVERNOR, 0, stranger.address, 0n, Z32]), "NotGovernor", "stranger queues SET_GOVERNOR (himself)");
    await expectRevert(sim(dep.params, ABI.params, "queue", [Kind.SET_BOUNTY_POOL, 0, stranger.address, 0n, Z32]), "NotGovernor", "stranger queues SET_BOUNTY_POOL");
    await expectRevert(sim(dep.params, ABI.params, "cancel", [Z32]), "NotGovernor", "stranger cancels a proposal");
    await expectRevert(sim(dep.params, ABI.params, "wire", [stranger.address]), "AlreadyWired", "stranger re-wires the registry");
    await expectRevert(sim(dep.params, ABI.params, "wireTank", [stranger.address]), "AlreadyWired", "stranger re-wires the tank");
    await expectRevert(sim(dep.tank, ABI.tank, "setOracle", [stranger.address]), "OnlyParams", "stranger swaps the oracle directly on the tank");
    await expectRevert(sim(dep.params, ABI.params, "execute", [Z32]), "UnknownProposal", "stranger executes a made-up proposal");
    await expectRevert(sim(dep.registry, ABI.reg, "governanceSlash", [stranger.address, 1000n, Z32]), "OnlyParams", "stranger calls governanceSlash on the registry");
  }

  // ---------------------------------------------------------------- actors (fresh, in memory only)
  const fresh = () => privateKeyToAccount(generatePrivateKey());
  const ephRelayerAcct = fresh(); // the relayer ephemeral runs itself: no privileges
  const extRelayerAcct = fresh(); // an outside relayer
  const integrator = fresh();
  const watcher = fresh();
  const funded = [ephRelayerAcct, extRelayerAcct, integrator, watcher];
  const amounts = [parseEther("0.01"), parseEther("0.01"), parseEther("0.02"), parseEther("0.01")];
  for (let i = 0; i < funded.length; i++) await setBal(funded[i].address, amounts[i]);
  say("funded relayers, integrator and watcher with fork ETH");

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
  if (ethOnly) {
    await expectRevert(
      pub.simulateContract({ address: dep.params, abi: ABI.params, functionName: "queue", args: [Kind.SET_EPH_CREDITS, 0, ZERO, 1n, Z32], account: deployer.address } as never),
      "EphCreditsHardClosed", "governor tries to queue EPH credits ON in an ETH-only deployment",
    );
  }
  const enable = alreadyEnabled || ethOnly ? undefined : await queue(Kind.SET_EPH_CREDITS, 0, ZERO, 1n, "enable EPH credits");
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
  const mint = (to: Address, amt: bigint, step: string) => fund(dep.tEPH, to, amt, step);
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
  let t0 = await chainNow(); // refreshed after every time jump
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
    await fund(dep.tPLAIN, delegated.address, 5_000_000_000n, "mint tPLAIN to a token-only stealth address");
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
    t0 = await chainNow();
    const stealth = fresh();
    await fund(dep.tPLAIN, stealth.address, 1_000_000_000n, `mint tPLAIN for ${label}`);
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
  if (!ethOnly) {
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
  for (let i = 0; i < 80; i++) {
    try { await read(dep.oracle, ABI.oracle, "twapWeiPerEph"); break; } catch {
      if (LOCAL) { await test.increaseTime({ seconds: 61 }); await test.mine({ blocks: 1 }); }
      else await sleep(8000);
      await send(watcher, dep.oracle, ABI.oracle, "poke", [], "oracle poke").catch(() => undefined);
    }
  }
  await send(integrator, dep.tank, ABI.tank, "buyWithEph", [integrator.address, 2_000_000n * E18, 0n], "integrator buys EPH credits (TWAP minus 30%)");
  await sponsoredWithdrawal(extRelayer, 1, "sponsored by EPH credits (external relayer)");
  await send(extRelayerAcct, dep.tank, ABI.tank, "claim", [], "relayer claims tEPH from the tank");

  // E. The governor replaces the price oracle behind the timelock. EPH credits switch off and stay off until a new vote.
  {
    const oldOracle = await read<Address>(dep.tank, ABI.tank, "oracle");
    const hash = await walletOf(watcher).deployContract({
      abi: ABI.oracle, bytecode: artifact("SampledTwapOracle.sol").bytecode, args: [dep.spotSource, 60n, 1800n, 7200n, 1000n],
    } as never);
    const newOracle = (await pub.waitForTransactionReceipt({ hash })).contractAddress as Address;
    await expectRevert(
      pub.simulateContract({ address: dep.tank, abi: ABI.tank, functionName: "setOracle", args: [newOracle], account: watcher.address } as never),
      "OnlyParams", "setOracle called directly on the tank by a stranger",
    );
    await expectRevert(
      pub.simulateContract({ address: dep.params, abi: ABI.params, functionName: "queue", args: [Kind.SET_ORACLE, 0, newOracle, 0n, Z32], account: watcher.address } as never),
      "NotGovernor", "a stranger tries to queue SET_ORACLE",
    );
    const q = await queue(Kind.SET_ORACLE, 0, newOracle, 0n, "replace the price oracle (SET_ORACLE)");
    if ((await read<Address>(dep.tank, ABI.tank, "oracle")).toLowerCase() !== oldOracle.toLowerCase()) throw new Error("oracle changed before the timelock");
    await expectRevert(
      pub.simulateContract({ address: dep.params, abi: ABI.params, functionName: "execute", args: [q.id], account: watcher.address } as never),
      "TooEarly", "execute SET_ORACLE before the timelock",
    );
    await execAll([q]);
    if ((await read<Address>(dep.tank, ABI.tank, "oracle")).toLowerCase() !== newOracle.toLowerCase()) throw new Error("oracle not replaced");
    if (await read<boolean>(dep.params, ABI.params, "ephCreditsOpen")) throw new Error("EPH credits must be closed after an oracle swap");
    await expectRevert(
      pub.simulateContract({ address: dep.tank, abi: ABI.tank, functionName: "buyWithEph", args: [integrator.address, 1n, 0n], account: integrator.address } as never),
      "EphCreditsClosed", "buyWithEph right after the oracle swap",
    );
    say(`ok  oracle replaced ${oldOracle} -> ${newOracle}; EPH credits closed until a new timelocked vote`);
  }
  } else {
    await expectRevert(
      pub.simulateContract({ address: dep.tank, abi: ABI.tank, functionName: "buyWithEph", args: [integrator.address, 1n, 0n], account: integrator.address } as never),
      "EphCreditsClosed", "buyWithEph in an ETH-only deployment (hard closed)",
    );
    const t = await chainNow();
    await waitUntil(t + BigInt(30 * 86400) + 3600n); // past the 30 day gate: still closed, nothing can open it
    await expectRevert(
      pub.simulateContract({ address: dep.tank, abi: ABI.tank, functionName: "buyWithEph", args: [integrator.address, 1n, 0n], account: integrator.address } as never),
      "EphCreditsClosed", "buyWithEph 30+ days after go-live (ETH-only stays closed)",
    );
  }

  // ---------------------------------------------------------------- slashing: automatic path, then governance path
  const poolBal = () => tokenBal(dep.tEPH, ABI.eph, pool);
  {
    t0 = await chainNow();
    const stealth = delegated;
    await fund(dep.tPLAIN, stealth.address, 500_000_000n, "mint tPLAIN for the slash drill");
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

  // sweep skipped on a fork
  /*
  for (const a of funded) {
    const b = await pub.getBalance({ address: a.address });
    const fees = await pub.estimateFeesPerGas();
    const cost = 21_000n * fees.maxFeePerGas * 2n;
    if (b > cost) {
      await walletOf(a).sendTransaction({ to: deployer.address, value: b - cost, maxFeePerGas: fees.maxFeePerGas * 2n / 1n, gas: 21_000n }).catch(() => undefined);
    }
  }
  */
  writeReport(deployer.address);
  say("\nFORK SMOKE TEST PASSED");
}



function writeReport(_governor: Address) {
  console.log("\nGas per step on the fork (Prague rules; the live chain may price differently):");
  for (const l of log) if (l.gas) console.log(`  ${l.step}: ${l.gas.toLocaleString("en-US")}`);
}

main().catch((e) => { console.error(e); process.exit(1); });
