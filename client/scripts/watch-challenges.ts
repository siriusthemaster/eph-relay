/**
 * Relayer daemon: answer every RelayerRegistry.Challenged for this relayer before its window ends.
 *
 *   RPC_URL=... REGISTRY=0x... FORWARDER=0x... TANK=0x... PARAMS=0x... MIN_FEE_BPS=50 \
 *   RELAYER_PRIVATE_KEY=... npx tsx scripts/watch-challenges.ts
 *
 * The key is read from the environment only and is never logged. Mainnet (chain 1) additionally needs
 * ALLOW_MAINNET=1, so a test config cannot sign there by accident. Optional caps: MAX_GAS, MAX_FEE_GWEI,
 * URGENT_MAX_FEE_GWEI, LOOKBACK_BLOCKS, CHUNK_BLOCKS, POLL_MS, EXECUTE=0 (only rebut, never relay).
 * START_BLOCK (optional): first block to scan instead of head - LOOKBACK_BLOCKS. On stop the daemon prints the block
 * to pass as START_BLOCK on the next run; a START_BLOCK above the head is retried until the head reaches it.
 */
import { createPublicClient, createWalletClient, http, isAddress, parseGwei, type Address, type Hex, type PublicClient } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { mainnet, sepolia } from "viem/chains";
import { Relayer } from "../src/relayer.js";
import { ChallengeWatcher, viemOps } from "../src/watcher.js";

const env = (k: string, d?: string) => {
  const v = process.env[k] ?? d;
  if (v === undefined) throw new Error(`missing ${k}`);
  return v;
};
const addr = (k: string) => {
  const v = env(k);
  if (!isAddress(v)) throw new Error(`${k} is not an address`);
  return v as Address;
};

async function main() {
  const rpc = env("RPC_URL");
  const probe = createPublicClient({ transport: http(rpc) });
  const id = await probe.getChainId();
  if (id === 1 && process.env.ALLOW_MAINNET !== "1") throw new Error("chain 1: set ALLOW_MAINNET=1 to run on mainnet");
  const chain = id === 1 ? mainnet : id === 11155111 ? sepolia : { ...sepolia, id, name: `chain-${id}` };
  const account = privateKeyToAccount(env("RELAYER_PRIVATE_KEY") as Hex);
  delete process.env.RELAYER_PRIVATE_KEY;
  const pub = createPublicClient({ chain, transport: http(rpc) }) as PublicClient;
  const wallet = createWalletClient({ account, chain, transport: http(rpc) });
  const relayer = new Relayer(pub, wallet as never, {
    forwarder: addr("FORWARDER"),
    registry: addr("REGISTRY"),
    tank: addr("TANK"),
    minFeeBps: BigInt(env("MIN_FEE_BPS", "50")),
    receiptWindow: 120n,
    keepLogs: false,
  });
  const w = new ChallengeWatcher(viemOps(relayer, addr("PARAMS"), { onExecutable: env("EXECUTE", "1") !== "0" }), {
    maxGas: BigInt(env("MAX_GAS", "2000000")),
    maxFeePerGasCap: parseGwei(env("MAX_FEE_GWEI", "50")),
    urgentMaxFeePerGasCap: parseGwei(env("URGENT_MAX_FEE_GWEI", "300")),
    lookbackBlocks: BigInt(env("LOOKBACK_BLOCKS", "600")),
    chunkBlocks: BigInt(env("CHUNK_BLOCKS", "500")),
    pollMs: Number(env("POLL_MS", "4000")),
    startBlock: process.env.START_BLOCK ? BigInt(process.env.START_BLOCK) : undefined,
  });
  console.log(`[challenge-watcher] chain ${id}, relayer ${relayer.address}, registry ${relayer.cfg.registry}`);
  w.start();
  const quit = async () => {
    console.log("[challenge-watcher] stopping, waiting for open jobs");
    await w.stop();
    const resume = w.resumeBlock();
    if (resume !== undefined) console.log(`[challenge-watcher] resume with START_BLOCK=${resume}`);
    process.exit(0);
  };
  process.on("SIGINT", quit);
  process.on("SIGTERM", quit);
}

main().catch((e) => {
  console.error("[challenge-watcher]", e?.shortMessage ?? e?.message ?? e);
  process.exit(1);
});
