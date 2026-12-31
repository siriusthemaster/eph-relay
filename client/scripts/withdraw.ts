/**
 * First gasless token withdrawal from a fresh one-time address, through the live eph-relay (Ethereum mainnet).
 * Run it on the machine where the relay server runs (default http://127.0.0.1:8787). It only ever signs
 * off chain with a throwaway key it generates itself: no keystore is read, no transaction is sent from this key.
 *
 *   npx tsx scripts/withdraw.ts new                      # make a fresh one-time key, print its address
 *   (send a small amount of the token to that address from any wallet)
 *   npx tsx scripts/withdraw.ts status                   # token balance, ETH balance (must be 0), relay status
 *   npx tsx scripts/withdraw.ts check --to 0xRecipient   # sign and SIMULATE on mainnet, sends nothing
 *   npx tsx scripts/withdraw.ts send  --to 0xRecipient   # sign and POST to the relay server: LIVE
 *
 * Options: --token 0x... (default $EPH), --amount <units, default all>, --relay <url>, --rpc <url>, --file <path>, --force
 * Mainnet token withdrawals use the EIP-2612 permit path, so the token must support permit ($EPH does).
 * ETH cannot be moved this way: it needs a transaction from the address itself.
 */
import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { createPublicClient, formatEther, formatUnits, http, isAddress, parseAbi, parseUnits, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { mainnet } from "viem/chains";
import { call } from "../src/relayer.js";
import { ZERO, type Withdrawal } from "../src/types.js";
import { signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";
import { artifact } from "../src/abi.js";

const FORWARDER: Address = "0xC222b675EfA9aF8F0d4928a68855B6D41bc04C40";
const EPH: Address = "0xc1A5D2A623C44408553Fe720570530e1710b9F46";
const RELAYER_1: Address = "0x199734feE040CEB0853246d8f96713A5E93d1990";
const ERC20 = parseAbi([
  "function balanceOf(address) view returns (uint256)",
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function nonces(address) view returns (uint256)",
]);

const argv = process.argv.slice(2);
const cmd = argv[0];
const opt = (k: string, d?: string) => {
  const i = argv.indexOf("--" + k);
  return i >= 0 ? argv[i + 1] : d;
};
const flag = (k: string) => argv.includes("--" + k);
const file = opt("file", join(homedir(), ".eph-first-withdrawal.json"));
const rpc = opt("rpc", "https://ethereum-rpc.publicnode.com")!;
const relayUrl = opt("relay", "http://127.0.0.1:8787")!.replace(/\/$/, "");
const token = (opt("token", EPH) as Address);
const pub = createPublicClient({ chain: mainnet, transport: http(rpc) });

const die = (m: string): never => {
  console.error("error:", m);
  process.exit(1);
};
const load = () => {
  if (!existsSync(file!)) die(`no key file at ${file}. Run: npx tsx scripts/withdraw.ts new`);
  const j = JSON.parse(readFileSync(file!, "utf8")) as { address: Address; privateKey: Hex };
  const account = privateKeyToAccount(j.privateKey);
  if (account.address !== j.address) die("key file is corrupt");
  return account;
};
const getJson = async (path: string) => {
  const r = await fetch(relayUrl + path);
  return (await r.json()) as any;
};

async function main() {
  if (!cmd || !["new", "status", "check", "send"].includes(cmd)) die("usage: withdraw.ts new | status | check --to 0x... | send --to 0x...");
  if ((await pub.getChainId()) !== 1) die("the RPC is not Ethereum mainnet");

  if (cmd === "new") {
    if (existsSync(file!) && !flag("force")) die(`${file} already exists (use --force only if it holds no funds)`);
    const pk = generatePrivateKey();
    const a = privateKeyToAccount(pk);
    writeFileSync(file!, JSON.stringify({ address: a.address, privateKey: pk }, null, 2), { mode: 0o600 });
    chmodSync(file!, 0o600);
    console.log("fresh one-time address:", a.address);
    console.log("key saved (mode 600) at:", file);
    console.log("next: send a small amount of the token (default $EPH) to this address from any wallet. Do NOT send ETH to it.");
    return;
  }

  const acct = load();
  const [sym, dec, name] = await Promise.all([
    pub.readContract({ address: token, abi: ERC20, functionName: "symbol" }),
    pub.readContract({ address: token, abi: ERC20, functionName: "decimals" }),
    pub.readContract({ address: token, abi: ERC20, functionName: "name" }),
  ]);
  const [bal, eth, nonce, code] = await Promise.all([
    pub.readContract({ address: token, abi: ERC20, functionName: "balanceOf", args: [acct.address] }),
    pub.getBalance({ address: acct.address }),
    pub.readContract({ address: token, abi: ERC20, functionName: "nonces", args: [acct.address] }),
    pub.getCode({ address: acct.address }),
  ]);
  console.log(`address ${acct.address}`);
  console.log(`${sym} balance ${formatUnits(bal, dec)} | ETH balance ${formatEther(eth)} | permit nonce ${nonce} | code ${code ?? "none"}`);

  let minFeeBps = 50n;
  try {
    const st = await getJson("/status");
    minFeeBps = BigInt(st.config.minFeeBps);
    console.log(`relay ${relayUrl}: relayer ${st.relayer}, dryRun=${st.dryRun}, minFeeBps=${st.config.minFeeBps}, counters=${JSON.stringify(st.counters)}`);
  } catch (e) {
    console.log(`relay ${relayUrl} not reachable: ${(e as Error).message}`);
    if (cmd !== "status") die("start the relay server first (npm run serve) or pass --relay");
  }
  if (cmd === "status") return;

  const to = opt("to");
  if (!to || !isAddress(to)) die("--to 0xRecipient is required");
  if (to!.toLowerCase() === acct.address.toLowerCase()) die("recipient must be a different address");
  if (bal === 0n) die("the address holds none of this token yet");
  if (eth !== 0n) console.log("note: this address holds ETH. It does not need it, and a funded address is easier to link.");
  const amount = opt("amount") && opt("amount") !== "all" ? parseUnits(opt("amount")!, dec) : bal;
  if (amount > bal) die("amount above balance");

  // The permit covers the whole amount; the recipient gets amount minus the relayer fee, the relayer gets the fee in the token.
  // maxFee is the cap the stealth key signs. Twice the relay floor leaves room for a rounding or parameter change.
  const maxFee = (amount * (minFeeBps * 2n)) / 10_000n;
  const now = BigInt(Math.floor(Date.now() / 1000));
  const w: Withdrawal = {
    stealth: acct.address,
    token,
    amount,
    recipient: to as Address,
    maxFee,
    nonce: BigInt(Math.floor(Math.random() * 2 ** 48)) * 2n ** 64n + BigInt(Math.floor(Math.random() * 2 ** 48)),
    notBefore: 0n,
    deadline: now + 3600n,
    exclusiveRelayer: ZERO,
    exclusiveUntil: 0n,
  };
  const pull = await signPermitPull(acct, { address: token, name, nonce, chainId: 1 }, FORWARDER, amount, now + 3600n);
  const stealthSig = await signWithdrawal(acct, 1, FORWARDER, w);
  const digest = withdrawalDigest(1, FORWARDER, w);
  console.log(`withdrawal digest ${digest}`);
  console.log(`amount ${formatUnits(amount, dec)} ${sym} -> ${to} (relayer fee comes out of this amount, you sign a cap of ${formatUnits(maxFee, dec)} ${sym})`);

  // Local simulation of the exact forwarder call from the relayer address (nothing is broadcast).
  const fee = (amount * minFeeBps) / 10_000n;
  const c = call({ withdrawal: w, stealthSig, pull }, fee);
  try {
    await pub.simulateContract({ address: FORWARDER, abi: artifact("StealthForwarder.sol").abi, functionName: c.functionName, args: c.args, account: RELAYER_1 } as never);
    console.log(`simulation on mainnet: OK (relayer fee ${formatUnits(fee, dec)} ${sym}, recipient receives ${formatUnits(amount - fee, dec)} ${sym})`);
  } catch (e) {
    die(`simulation failed: ${(e as { shortMessage?: string }).shortMessage ?? (e as Error).message}`);
  }
  if (cmd === "check") {
    console.log("check only: nothing was sent.");
    return;
  }

  const body = JSON.stringify(
    { withdrawal: w, stealthSig, pull },
    (_k, v) => (typeof v === "bigint" ? v.toString() : v),
  );
  const headers: Record<string, string> = { "content-type": "application/json" };
  const apiKey = process.env.RELAY_API_KEY;
  if (apiKey) {
    const target = new URL(relayUrl);
    const loopback = ["127.0.0.1", "localhost", "[::1]"].includes(target.hostname);
    if (target.protocol !== "https:" && !(target.protocol === "http:" && loopback)) {
      die("RELAY_API_KEY is sent only over HTTPS or to a loopback relay");
    }
    headers.authorization = "Bearer " + apiKey;
  }
  const r = await fetch(relayUrl + "/relay", { method: "POST", headers, body });
  const out = (await r.json()) as any;
  if (!out.ok) die(`relay answered ${r.status}: ${out.error}`);
  if (out.dryRun) {
    console.log("relay is in DRY RUN: it simulated the request and did not broadcast. Restart the server with RELAY_DRY_RUN=false and run send again (each run signs a new nonce).");
    return;
  }
  console.log("relay submitted the withdrawal.");
  console.log("tx:", out.txHash);
  console.log("etherscan: https://etherscan.io/tx/" + out.txHash);
  console.log("relayer receipt signed by:", out.receipt?.relayer);
  const rc = await pub.waitForTransactionReceipt({ hash: out.txHash as Hex, timeout: 180_000 });
  console.log("status:", rc.status, "block:", rc.blockNumber.toString());
}

main().catch((e) => die(e?.shortMessage ?? e?.message ?? String(e)));
