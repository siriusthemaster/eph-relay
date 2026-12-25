/**
 * C-217 E2E on a local anvil fork of Ethereum mainnet: forward-only status lines for relay, withdraw and sweep flows,
 * and event-driven stuck-relay recovery, against the REAL deployed eph-relay contracts (deployments/mainnet.json),
 * the real $EPH (EIP-2612 permit path), the real WETH (no permit) and the real StealthDelegate (EIP-7702 sweep).
 *
 *   MAINNET_FORK_RPC_URL=<mainnet RPC> npx tsx --test test/statusLine.fork.test.ts
 *
 * Skipped when MAINNET_FORK_RPC_URL is not set or anvil is not installed. The RPC is only used by the local anvil
 * to read fork state; every transaction goes to that anvil on 127.0.0.1. The governor Safe is impersonated by anvil
 * (no key exists for it) and token balances are written with anvil_setStorageAt. Keys are fixed throwaway test keys
 * derived from labels, so addresses and amounts repeat on every run. Optional FORK_BLOCK_NUMBER pins the fork block.
 *
 * Stuck relays are produced the way they happen in production: automine is switched off so the receipt wait gives
 * up (202 pending), or the pending tx is dropped from the pool. Recovery then runs only on events that happen anyway
 * (a mined block, a GET /status read, the client posting again). There is no timer, interval or cron in the path.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import type { AddressInfo } from "node:net";
import {
  concat, createPublicClient, createWalletClient, http, keccak256, pad, parseEther, toHex,
  type Abi, type Address, type Hex, type PublicClient,
} from "viem";
import { privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { mainnet } from "viem/chains";
import { artifact } from "../src/abi.js";
import { startAnvil } from "./support/anvil.js";
import { Relayer } from "../src/relayer.js";
import { RelayServer, DEFAULTS, fromRelayer } from "../src/server.js";
import { EMPTY_PULL, Mode, ZERO, type Withdrawal } from "../src/types.js";
import { signDelegation, signPermitPull, signWithdrawal, withdrawalDigest } from "../src/wallet.js";
import { RANK, StatusLine, applyRelayAnswer, type FlowKind, type RecoveryProbe } from "../src/statusLine.js";

const HERE = dirname(fileURLToPath(import.meta.url));
const ANVIL = join(process.env.HOME ?? "", ".foundry/bin/anvil");
const FORK = process.env.MAINNET_FORK_RPC_URL;
const skip = !FORK ? "MAINNET_FORK_RPC_URL not set" : !existsSync(ANVIL) ? "anvil not installed" : false;

const dep = JSON.parse(readFileSync(join(HERE, "..", "..", "deployments", "mainnet.json"), "utf8")) as Record<string, string | number>;
const D = (k: string) => dep[k] as Address;
const WETH: Address = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2";
const EPH: Address = "0xc1A5D2A623C44408553Fe720570530e1710b9F46";
const Z32 = ("0x" + "00".repeat(32)) as Hex;
const KIND_ADMIT = 1;
const E18 = 10n ** 18n;
/** Fixed throwaway test key per label: deterministic addresses, never a real key. */
const key = (label: string) => privateKeyToAccount(keccak256(toHex(`eph-relay C-217 fork test key: ${label}`)));

test("mainnet fork E2E: forward-only status lines for relay, withdraw and sweep, and event-driven stuck-relay recovery", { skip, timeout: 600_000 }, async () => {
  const args = ["--hardfork", "prague", "--fork-url", FORK!, ...(process.env.FORK_BLOCK_NUMBER ? ["--fork-block-number", process.env.FORK_BLOCK_NUMBER] : [])];
  const anvil = await startAnvil(ANVIL, args, 120_000);
  try {
    const RPC = anvil.rpc;
    assert.match(RPC, /^http:\/\/(127\.0\.0\.1|\[::1\]|localhost):\d+$/, "transactions only ever go to the local anvil");
    const chain = { ...mainnet, rpcUrls: { default: { http: [RPC] } } };
    const pub = createPublicClient({ chain, transport: http(RPC), pollingInterval: 100 }) as PublicClient;
    const raw = (method: string, params: unknown[] = []) => (pub as unknown as { request: (a: { method: string; params: unknown[] }) => Promise<unknown> }).request({ method, params });
    assert.equal(await pub.getChainId(), 1, "fork of mainnet");
    await raw("anvil_nodeInfo"); // throws on anything that is not anvil
    const forkBlock = await pub.getBlockNumber();
    console.log(`[C-217] fork block ${forkBlock}`);
    for (const k of ["forwarder", "registry", "params", "tank", "delegate", "eph", "permit2"]) assert.ok((await pub.getCode({ address: D(k) }))?.length, `code at ${k}`);
    assert.equal(D("eph").toLowerCase(), EPH.toLowerCase());

    const walletOf = (a: PrivateKeyAccount | Address) => createWalletClient({ account: a as never, chain, transport: http(RPC) });
    const ABI = { params: artifact("RelayerParams.sol").abi, reg: artifact("RelayerRegistry.sol").abi, fwd: artifact("StealthForwarder.sol").abi, erc20: artifact("TestTokens.sol", "TestEPH").abi };
    const read = <T = any>(to: Address, abi: Abi, fn: string, a: unknown[] = []) => pub.readContract({ address: to, abi, functionName: fn, args: a } as never) as Promise<T>;
    const send = async (who: PrivateKeyAccount | Address, to: Address, abi: Abi, fn: string, a: unknown[]) => {
      const rc = await pub.waitForTransactionReceipt({ hash: await walletOf(who).writeContract({ address: to, abi, functionName: fn, args: a } as never) });
      assert.equal(rc.status, "success", fn);
      return rc;
    };
    // balanceOf is the mapping at slot 3 for the real EPH (solmate) and WETH9.
    const fund = (token: Address, who: Address, amt: bigint) =>
      raw("anvil_setStorageAt", [token, keccak256(concat([pad(who, { size: 32 }), pad("0x03", { size: 32 })])), pad(toHex(amt), { size: 32 })]);
    const bal = (token: Address, who: Address) => read<bigint>(token, ABI.erc20, "balanceOf", [who]);
    const chainSec = async () => Number((await pub.getBlock()).timestamp);

    // ---------------------------------------------------------------- admit and register a fresh relayer through the real timelock
    const gov = D("governor");
    await raw("anvil_impersonateAccount", [gov]);
    await raw("anvil_setBalance", [gov, toHex(parseEther("5"))]);
    const relayerAcct = key("relayer");
    await raw("anvil_setBalance", [relayerAcct.address, toHex(parseEther("10"))]);
    const q = await send(gov, D("params"), ABI.params, "queue", [KIND_ADMIT, 0, relayerAcct.address, 1n, Z32]);
    const id = q.logs.find((l) => l.address.toLowerCase() === D("params").toLowerCase())!.topics[1] as Hex;
    const timelock = await read<bigint>(D("params"), ABI.params, "get", [12]);
    await raw("evm_increaseTime", [toHex(timelock + 1n)]);
    await raw("evm_mine");
    await send(relayerAcct, D("params"), ABI.params, "execute", [id]);
    const BOND = await read<bigint>(D("params"), ABI.params, "get", [0]);
    await fund(EPH, relayerAcct.address, BOND);
    const relayer = new Relayer(pub, walletOf(relayerAcct) as never, { forwarder: D("forwarder"), registry: D("registry"), tank: D("tank"), minFeeBps: 50n, receiptWindow: 600n, keepLogs: false });
    assert.equal((await relayer.register(EPH, BOND, keccak256(toHex("C-217 fork relayer")))).status, "success");
    await send(relayerAcct, D("registry"), ABI.reg, "setPolicy", [EPH, 50, 600]);
    await send(relayerAcct, D("registry"), ABI.reg, "setPolicy", [WETH, 50, 600]);
    assert.equal(await read<boolean>(D("registry"), ABI.reg, "isActive", [relayerAcct.address]), true);

    // ---------------------------------------------------------------- server (relayer side) and wallet (user side) status lines
    const serverLine = new StatusLine(120); // seconds of chain time
    const walletLine = new StatusLine(120);
    let clockMs = (await chainSec()) * 1000;
    const tick = async () => void (clockMs = (await chainSec()) * 1000);
    const srv = new RelayServer(fromRelayer(relayer), { ...DEFAULTS, dryRun: false, maxFeePerGasCap: 10n ** 15n, confirmTimeoutMs: 3_000 }, () => clockMs, undefined, serverLine);
    const server = await srv.listen(0);
    const U = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    // Wallet recovery reads: the same two public reads the relayer uses (forwarder executedAt, node tx lookup).
    const walletProbe: RecoveryProbe = { executed: (d) => relayer.executed(d as Hex), tx: (h) => relayer.txState(h as Hex) };
    try {
      const EPH_NAME = await read<string>(EPH, ABI.erc20, "name");
      let n = 0;
      const mk = async (kind: FlowKind, token: Address, amount: bigint) => {
        const label = `${kind}-${++n}`;
        const stealth = key(`stealth ${label}`);
        const recipient = key(`recipient ${label}`).address;
        await fund(token, stealth.address, amount);
        const w: Withdrawal = { stealth: stealth.address, token, amount, recipient, maxFee: amount / 100n, nonce: BigInt(n), notBefore: 0n, deadline: BigInt(await chainSec()) + 86_400n, exclusiveRelayer: ZERO, exclusiveUntil: 0n };
        const stealthSig = await signWithdrawal(stealth, 1, D("forwarder"), w);
        const s = (x: bigint) => x.toString();
        const wj = { ...w, amount: s(amount), maxFee: s(w.maxFee), nonce: s(w.nonce), notBefore: "0", deadline: s(w.deadline), exclusiveUntil: "0" };
        let json: Record<string, unknown>;
        if (kind === "sweep") {
          const a = await signDelegation(stealth, 1, D("delegate"), 0);
          json = {
            withdrawal: wj, stealthSig,
            pull: { mode: Mode.DELEGATE, permitDeadline: "0", v: 0, r: EMPTY_PULL.r, s: EMPTY_PULL.s, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" },
            authorization: { address: a.address, chainId: a.chainId, nonce: a.nonce, r: a.r, s: a.s, yParity: a.yParity },
          };
        } else {
          const p = await signPermitPull(stealth, { address: token, name: EPH_NAME, nonce: 0n, chainId: 1 }, D("forwarder"), amount, w.deadline);
          json = { withdrawal: wj, stealthSig, pull: { mode: p.mode, permitDeadline: s(p.permitDeadline), v: p.v, r: p.r, s: p.s, permit2Nonce: "0", permit2Deadline: "0", permit2Signature: "0x" } };
        }
        const digest = withdrawalDigest(1, D("forwarder"), w);
        walletLine.begin(kind, digest, await chainSec(), "request"); // signed by the wallet: seen
        return { w, json, digest, stealth: stealth.address, fee: (amount * 50n) / 10_000n };
      };
      const post = async (x: Awaited<ReturnType<typeof mk>>) => {
        await tick();
        walletLine.advance(x.digest, "requested", await chainSec(), "request");
        const r = await fetch(`${U}/relay`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(x.json) });
        const j = (await r.json()) as Record<string, any>;
        applyRelayAnswer(walletLine, x.digest, r.status, j, await chainSec());
        return { status: r.status, j };
      };
      const statusRead = async () => {
        await tick();
        return ((await (await fetch(`${U}/status`)).json()) as { statusLine: Record<string, number> }).statusLine;
      };
      /** A new block is an event the chain produces anyway: the wallet runs its stuck check and recovery on it. */
      const onNewBlock = async () => {
        const at = await chainSec();
        walletLine.onBlock(at);
        return walletLine.recover(at, walletProbe);
      };
      const hist = (line: StatusLine, d: Hex) => line.get(d)!.history.map((h) => h.state).join(",");
      const FULL = "seen,requested,submitted,included,done";
      const RECOVERED = "seen,requested,submitted,stuck,included,done";

      // 1. withdraw flow, EIP-2612 permit on the real EPH: relay line and withdraw line both walk the full path.
      const a = await mk("withdraw", EPH, 5_000n * E18);
      const ra = await post(a);
      assert.equal(ra.status, 200, JSON.stringify(ra.j));
      assert.equal(ra.j.confirmed, true);
      assert.equal(serverLine.get(a.digest)!.kind, "relay");
      assert.equal(hist(serverLine, a.digest), FULL);
      assert.equal(hist(walletLine, a.digest), FULL);
      assert.equal(await bal(EPH, a.w.recipient), a.w.amount - a.fee);
      assert.equal(await pub.getBalance({ address: a.stealth }), 0n, "stealth address never needed ETH");

      // 2. sweep flow, EIP-7702 first use with the real StealthDelegate and WETH (no permit).
      const b = await mk("sweep", WETH, 2n * E18);
      const rb = await post(b);
      assert.equal(rb.status, 200, JSON.stringify(rb.j));
      assert.equal(serverLine.get(b.digest)!.kind, "sweep");
      assert.equal(hist(serverLine, b.digest), FULL);
      assert.equal(hist(walletLine, b.digest), FULL);
      assert.equal(await bal(WETH, b.w.recipient), b.w.amount - b.fee);
      assert.equal((await pub.getCode({ address: b.stealth }))?.toLowerCase(), ("0xef0100" + D("delegate").slice(2)).toLowerCase(), "0xef0100 || delegate");

      // 3. stuck relay, recovered by inclusion: the receipt wait gives up, a later block mines it, events recover it.
      await raw("evm_setAutomine", [false]);
      const c = await mk("withdraw", EPH, 3_000n * E18);
      const rc3 = await post(c);
      assert.equal(rc3.status, 202, JSON.stringify(rc3.j));
      assert.equal(rc3.j.pending, true);
      assert.equal(serverLine.get(c.digest)!.state, "stuck");
      assert.equal(walletLine.get(c.digest)!.state, "stuck");
      assert.equal(await relayer.txState(rc3.j.txHash), "pending");
      assert.equal((await post(c)).status, 409, "pending tx: same request is still deduped");
      assert.equal((await statusRead()).stuck, 1, "status read with the tx still pending changes nothing");
      await raw("evm_mine"); // the block that includes it
      assert.equal(await relayer.txState(rc3.j.txHash), "success");
      assert.deepEqual((await onNewBlock()).map((x) => `${x.id === c.digest ? "c" : x.id}:${x.action}`), ["c:done"]);
      assert.equal((await statusRead()).stuck, 0, "GET /status recovered the relay line");
      assert.equal(hist(serverLine, c.digest), RECOVERED);
      assert.equal(hist(walletLine, c.digest), RECOVERED);
      assert.equal(await bal(EPH, c.w.recipient), c.w.amount - c.fee);

      // 4. stuck sweep, tx dropped from the pool: recovery on the retry request releases the lock, the retry lands,
      //    and the line goes stuck -> included -> done (never back to submitted).
      const d = await mk("sweep", WETH, 1n * E18);
      const rd = await post(d);
      assert.equal(rd.status, 202, JSON.stringify(rd.j));
      const dropped = rd.j.txHash as Hex;
      await raw("anvil_dropTransaction", [dropped]);
      assert.equal(await relayer.txState(dropped), "missing");
      await raw("evm_mine"); // an empty block: wallet sees the sweep is not executed and the tx is gone
      const rec = await onNewBlock();
      assert.deepEqual(rec.filter((x) => x.id === d.digest).map((x) => x.action), ["retryable"]);
      assert.equal(walletLine.get(d.digest)!.retryable, true);
      assert.equal(await read<bigint>(D("forwarder"), ABI.fwd, "executedAt", [d.digest]), 0n);
      await raw("evm_setAutomine", [true]);
      const rd2 = await post(d); // the client posts the same signed request again
      assert.equal(rd2.status, 200, JSON.stringify(rd2.j));
      assert.notEqual(rd2.j.txHash, dropped);
      assert.equal(hist(serverLine, d.digest), RECOVERED);
      assert.equal(hist(walletLine, d.digest), RECOVERED);
      assert.deepEqual(serverLine.get(d.digest)!.txHashes, [dropped, rd2.j.txHash]);
      assert.equal(await bal(WETH, d.w.recipient), d.w.amount - d.fee);
      assert.notEqual(await read<bigint>(D("forwarder"), ABI.fwd, "executedAt", [d.digest]), 0n);

      // Forward only across every line, and the final counts.
      for (const line of [serverLine, walletLine]) {
        for (const e of line.entries()) {
          const r = e.history.map((h) => RANK[h.state]);
          assert.ok(r.every((x, i) => i === 0 || x > r[i - 1]!), `${e.kind} ${e.id}: ${r}`);
        }
      }
      const counts = await statusRead();
      assert.deepEqual(counts, { seen: 0, requested: 0, submitted: 0, stuck: 0, included: 0, done: 4, failed: 0 });
      assert.deepEqual(walletLine.counts(), counts);
      assert.equal(srv.counters.unconfirmed, 2);
      console.log(`[C-217] server line: ${serverLine.line()}`);
      console.log(`[C-217] wallet line: ${walletLine.line()}`);
    } finally {
      await srv.close();
    }
  } finally {
    await anvil.stop();
  }
});
