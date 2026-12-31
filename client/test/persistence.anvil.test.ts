/**
 * Deterministic Anvil integration test: relayer job persistence across simulated process restarts
 * (modeled on z0r0z/tacit 57c6641).
 *
 * Verifies:
 * 1. Crash after submit() before confirm() -> fresh RelayServer loads disk store, recover() confirms
 *    the real on-chain Withdrawn tx without double-broadcasting, and duplicate POST returns 409.
 * 2. Crash in broadcasting state (persisted BEFORE broadcast, before txHash saved) -> fresh RelayServer
 *    recovers idempotently, submits once, confirms on-chain, and recipient receives exact net tokens.
 * 3. Pre-broadcast submit failure transitions immediately to `failed` (zero phantom pending rows).
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  defineChain,
  http,
  keccak256,
  parseEther,
  toHex,
  type Abi,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { artifact } from "../src/abi.js";
import { RelayJobStore } from "../src/jobStore.js";
import { Relayer } from "../src/relayer.js";
import { DEFAULTS, RelayServer, fromRelayer, type RelayerLike } from "../src/server.js";
import { ZERO, type Withdrawal } from "../src/types.js";
import { signPermitPull, signWithdrawal } from "../src/wallet.js";

function findAnvil(): string | null {
  const candidates = [
    process.env.ANVIL_BIN,
    join(process.env.HOME ?? "", ".foundry/bin/anvil"),
  ].filter((p): p is string => !!p);
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  try {
    const found = execFileSync("which", ["anvil"], { encoding: "utf8" }).trim();
    if (found && existsSync(found)) return found;
  } catch {
    /* not on PATH */
  }
  return null;
}

const ANVIL = findAnvil();

test(
  "anvil persistence: relayer recovers in-flight submitted and broadcasting jobs across restarts",
  { skip: !ANVIL && "anvil not installed", timeout: 120_000 },
  async () => {
    const PORT = 19745 + Math.floor(Math.random() * 1000);
    const RPC = `http://127.0.0.1:${PORT}`;
    const chain = defineChain({
      id: 31337,
      name: "anvil",
      nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 },
      rpcUrls: { default: { http: [RPC] } },
    });
    const tmpDir = mkdtempSync(join(tmpdir(), "eph-relay-persist-"));
    const storePath = join(tmpDir, "relay-jobs.json");
    const anvil = spawn(ANVIL!, ["--port", String(PORT), "--hardfork", "prague", "--silent"], { stdio: "ignore" });

    try {
      const pub = createPublicClient({ chain, transport: http(RPC) }) as PublicClient;
      for (let i = 0; i < 100; i++) {
        try {
          await pub.getChainId();
          break;
        } catch {
          await new Promise((r) => setTimeout(r, 100));
        }
      }
      const tc = createTestClient({ chain, mode: "anvil", transport: http(RPC) });
      const fresh = async (eth = "100") => {
        const a = privateKeyToAccount(generatePrivateKey());
        await tc.setBalance({ address: a.address, value: parseEther(eth) });
        return a;
      };
      const walletOf = (a: PrivateKeyAccount) => createWalletClient({ account: a, chain, transport: http(RPC) });
      const deployer = await fresh();
      const gov = await fresh();
      const relayerAcct = await fresh();
      const challenger = await fresh();
      const bountyPool = await fresh("0");

      const deploy = async (file: string, name: string, args: unknown[] = []) => {
        const { abi, bytecode } = artifact(file, name);
        const rc = await pub.waitForTransactionReceipt({
          hash: await walletOf(deployer).deployContract({ abi, bytecode, args } as never),
        });
        return { address: rc.contractAddress as Address, abi };
      };
      const send = async (who: PrivateKeyAccount, to: Address, abi: Abi, fn: string, args: unknown[]) => {
        const rc = await pub.waitForTransactionReceipt({
          hash: await walletOf(who).writeContract({ address: to, abi, functionName: fn, args } as never),
        });
        assert.equal(rc.status, "success", fn);
        return rc;
      };
      const read = (to: Address, abi: Abi, fn: string, args: unknown[] = []) =>
        pub.readContract({ address: to, abi, functionName: fn, args } as never) as Promise<any>;
      const now = async () => (await pub.getBlock()).timestamp;

      const eph = await deploy("Mocks.sol", "MockEPH", [deployer.address]);
      await send(deployer, eph.address, eph.abi, "openTrading", []);
      const permit2 = await deploy("Permit2.sol", "Permit2");
      const params = await deploy("RelayerParams.sol", "RelayerParams", [
        gov.address,
        bountyPool.address,
        2n * 86400n,
        30n * 86400n,
        false,
      ]);
      const fwd = await deploy("StealthForwarder.sol", "StealthForwarder", [params.address, permit2.address]);
      const reg = await deploy("RelayerRegistry.sol", "RelayerRegistry", [eph.address, params.address, fwd.address]);
      const spot = await deploy("Mocks.sol", "MockSpot");
      await send(deployer, spot.address, spot.abi, "set", [20_000_000_000n]);
      const oracle = await deploy("SampledTwapOracle.sol", "SampledTwapOracle", [spot.address, 60n, 1800n, 7200n, 1000n]);
      const tank = await deploy("GasTank.sol", "GasTank", [eph.address, params.address, fwd.address, oracle.address]);
      await send(deployer, fwd.address, fwd.abi, "wire", [reg.address, tank.address]);
      await send(deployer, params.address, params.abi, "wire", [reg.address]);

      const q = await send(gov, params.address, params.abi, "queue", [1, 0, relayerAcct.address, 1n, "0x" + "00".repeat(32)]);
      const qId = q.logs.find((l) => l.address.toLowerCase() === params.address.toLowerCase())!.topics[1] as Hex;
      await tc.increaseTime({ seconds: 2 * 86400 });
      await tc.mine({ blocks: 1 });
      await send(challenger, params.address, params.abi, "execute", [qId]);

      const BOND = 1_000_000n * 10n ** 18n;
      await send(deployer, eph.address, eph.abi, "transfer", [relayerAcct.address, 2n * BOND]);
      const relayer = new Relayer(pub, walletOf(relayerAcct) as never, {
        forwarder: fwd.address,
        registry: reg.address,
        tank: tank.address,
        minFeeBps: 50n,
        receiptWindow: 120n,
        keepLogs: false,
      });
      await relayer.register(eph.address, BOND, keccak256(toHex("policy")));
      await send(relayerAcct, reg.address, reg.abi, "setPolicy", [eph.address, 50, 600]);

      const balance = (a: Address) => read(eph.address, eph.abi, "balanceOf", [a]) as Promise<bigint>;
      const mk = async (amount = 1_000n * 10n ** 18n) => {
        const stealth = await fresh("0");
        await send(deployer, eph.address, eph.abi, "transfer", [stealth.address, amount]);
        const w: Withdrawal = {
          stealth: stealth.address,
          token: eph.address,
          amount,
          recipient: privateKeyToAccount(generatePrivateKey()).address,
          maxFee: amount / 100n,
          nonce: BigInt(Math.floor(Math.random() * 1e9)),
          notBefore: 0n,
          deadline: (await now()) + 86400n,
          exclusiveRelayer: ZERO,
          exclusiveUntil: 0n,
        };
        const sig = await signWithdrawal(stealth, chain.id, fwd.address, w);
        const pull = await signPermitPull(
          stealth,
          { address: eph.address, name: "ephemeral", nonce: 0n, chainId: chain.id },
          fwd.address,
          w.amount,
          w.deadline,
        );
        const s = (x: bigint) => x.toString();
        return {
          w,
          json: {
            withdrawal: {
              ...w,
              amount: s(w.amount),
              maxFee: s(w.maxFee),
              nonce: s(w.nonce),
              notBefore: "0",
              deadline: s(w.deadline),
              exclusiveUntil: "0",
            },
            stealthSig: sig,
            pull: {
              mode: pull.mode,
              permitDeadline: s(pull.permitDeadline),
              v: pull.v,
              r: pull.r,
              s: pull.s,
              permit2Nonce: s(pull.permit2Nonce),
              permit2Deadline: s(pull.permit2Deadline),
              permit2Signature: pull.permit2Signature,
            },
          },
        };
      };

      // --- Scenario 1: Crash after broadcast (txHash persisted, confirm() never finished) ---
      const job1 = await mk();
      const baseAdapter = fromRelayer(relayer);
      const crashingAfterSubmit: RelayerLike = {
        ...baseAdapter,
        // Simulate process dying before confirmation completes
        confirm: async () => {
          throw new Error("simulated process crash before confirm");
        },
      };
      const srv1 = new RelayServer(crashingAfterSubmit, {
        ...DEFAULTS,
        dryRun: false,
        maxFeePerGasCap: 10n ** 12n,
        jobStorePath: storePath,
      });
      const h1 = await srv1.listen(0);
      const u1 = `http://127.0.0.1:${(h1.address() as { port: number }).port}`;
      let digest1: Hex;
      try {
        const res1 = await fetch(`${u1}/relay`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(job1.json),
        });
        assert.equal(res1.status, 202, "unconfirmed returns 202 while txHash is persisted");
        const j1 = (await res1.json()) as { withdrawal: Hex; txHash: Hex };
        digest1 = j1.withdrawal;
        assert.match(j1.txHash, /^0x[0-9a-f]{64}$/);
      } finally {
        await srv1.close();
      }

      // Verify persisted on disk as `submitted`
      const diskBefore = new RelayJobStore({ filePath: storePath });
      assert.equal(diskBefore.get(digest1!)?.status, "submitted");

      // Restart with a fresh RelayServer pointing at the same jobStorePath
      let submitCountAfterRestart = 0;
      const countingAdapter: RelayerLike = {
        ...baseAdapter,
        submit: async (rr, fee) => {
          submitCountAfterRestart++;
          return baseAdapter.submit(rr, fee);
        },
      };
      const srv2 = new RelayServer(countingAdapter, {
        ...DEFAULTS,
        dryRun: false,
        maxFeePerGasCap: 10n ** 12n,
        jobStorePath: storePath,
      });
      const rec1 = await srv2.recover();
      assert.equal(rec1.recovered, 1);
      assert.equal(rec1.confirmed, 1);
      assert.equal(submitCountAfterRestart, 0, "submitted job must NOT be double-broadcast on restart");
      assert.equal(srv2.jobs.get(digest1!)?.status, "confirmed");
      assert.equal(await balance(job1.w.recipient), job1.w.amount - (job1.w.amount * 50n) / 10_000n);

      // Re-submitting the same withdrawal after restart is rejected as 409 duplicate
      const h2 = await srv2.listen(0);
      const u2 = `http://127.0.0.1:${(h2.address() as { port: number }).port}`;
      try {
        const dup = await fetch(`${u2}/relay`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(job1.json),
        });
        assert.equal(dup.status, 409, "persisted confirmed job blocks duplicate after restart");
        const st = await fetch(`${u2}/status?id=${digest1!}`);
        assert.equal(st.status, 200);
        assert.equal(((await st.json()) as { status: string }).status, "confirmed");
      } finally {
        await srv2.close();
      }

      // --- Scenario 2: Crash while `broadcasting` (persisted BEFORE broadcast, before txHash saved) ---
      const job2 = await mk();
      const digest2 = baseAdapter.digest(job2.w);
      // Persist directly to disk as `broadcasting` to simulate a hard kill right between disk flush and RPC send
      const storePreCrash = new RelayJobStore({ filePath: storePath });
      const req2 = {
        withdrawal: job2.w,
        stealthSig: job2.json.stealthSig,
        pull: {
          mode: job2.json.pull.mode,
          permitDeadline: BigInt(job2.json.pull.permitDeadline),
          v: job2.json.pull.v,
          r: job2.json.pull.r,
          s: job2.json.pull.s,
          permit2Nonce: BigInt(job2.json.pull.permit2Nonce),
          permit2Deadline: BigInt(job2.json.pull.permit2Deadline),
          permit2Signature: job2.json.pull.permit2Signature,
        },
      };
      const { fee: fee2, gas: gas2 } = await baseAdapter.validate(req2, await now());
      storePreCrash.recordAccepted({
        id: digest2,
        nonceKey: `31337:${job2.w.stealth.toLowerCase()}:${job2.w.nonce}`,
        fee: fee2,
        gas: gas2,
        request: req2,
      });
      storePreCrash.transition(digest2, "broadcasting");

      const srv3 = new RelayServer(baseAdapter, {
        ...DEFAULTS,
        dryRun: false,
        maxFeePerGasCap: 10n ** 12n,
        jobStorePath: storePath,
      });
      const rec2 = await srv3.recover();
      assert.equal(rec2.recovered, 1);
      assert.equal(rec2.confirmed, 1);
      assert.equal(srv3.jobs.get(digest2)?.status, "confirmed");
      assert.equal(await balance(job2.w.recipient), job2.w.amount - (job2.w.amount * 50n) / 10_000n);

      // Idempotent second recover() does nothing
      const rec3 = await srv3.recover();
      assert.equal(rec3.recovered, 0);

      // --- Scenario 2b: Crash after the tx was mined but before its hash was saved. The replay simulation reverts
      // AlreadyExecuted, so the job is confirmed: not failed, not sent again. ---
      const mined = new RelayJobStore();
      mined.recordAccepted({ id: digest2, nonceKey: "2b", fee: fee2, gas: gas2, request: req2 });
      mined.transition(digest2, "broadcasting");
      const srv2b = new RelayServer(
        { ...baseAdapter, submit: async () => assert.fail("must not broadcast an executed withdrawal") },
        { ...DEFAULTS, dryRun: false, jobStore: mined },
      );
      const rec2b = await srv2b.recover();
      assert.equal(rec2b.confirmed, 1);
      assert.equal(mined.get(digest2)?.status, "confirmed");

      // --- Scenario 3: Pre-broadcast submit failure leaves `failed`, zero phantom pending rows ---
      const job3 = await mk();
      const failingAdapter: RelayerLike = {
        ...baseAdapter,
        submit: async () => {
          throw new Error("RPC connection refused");
        },
      };
      const srv4 = new RelayServer(failingAdapter, {
        ...DEFAULTS,
        dryRun: false,
        maxFeePerGasCap: 10n ** 12n,
        jobStorePath: storePath,
      });
      const h4 = await srv4.listen(0);
      const u4 = `http://127.0.0.1:${(h4.address() as { port: number }).port}`;
      try {
        const res3 = await fetch(`${u4}/relay`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(job3.json),
        });
        assert.equal(res3.status, 502);
      } finally {
        await srv4.close();
      }
      const diskAfter = new RelayJobStore({ filePath: storePath });
      assert.equal(diskAfter.inFlight().length, 0, "zero phantom pending rows after failed submit");
      assert.equal(diskAfter.get(baseAdapter.digest(job3.w))?.status, "failed");
    } finally {
      anvil.kill();
      rmSync(tmpDir, { recursive: true, force: true });
    }
  },
);
