/**
 * HTTP relay server: POST /relay, GET /health, GET /status. Run next to `npm run watch`, same relayer key.
 *
 *   RPC_URL=... FORWARDER=0x... REGISTRY=0x... TANK=0x... RELAYER_PRIVATE_KEY=... npm run serve
 *
 * RELAY_DRY_RUN=true (default) validates and simulates but never broadcasts. Set RELAY_DRY_RUN=false to go live.
 * The key is read from the environment only, deleted from process.env after reading, and never logged.
 * Chain 1 needs ALLOW_MAINNET=1. See .env.example for every option.
 */
import { createPublicClient, createWalletClient, http, isAddress, parseGwei, type Address, type Hex, type PublicClient } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { mainnet, sepolia } from "viem/chains";
import { Relayer } from "../src/relayer.js";
import { DEFAULTS, RelayServer, fromRelayer } from "../src/server.js";
import { Telemetry, stderrSink } from "../src/telemetry.js";

const env = (k: string, d?: string) => {
  const v = process.env[k] ?? d;
  if (v === undefined || v === "") throw new Error(`missing ${k}`);
  return v;
};
const opt = (k: string) => (process.env[k] ? process.env[k] : undefined);
const addr = (k: string) => {
  const v = env(k);
  if (!isAddress(v)) throw new Error(`${k} is not an address`);
  return v as Address;
};

async function main() {
  const dryRun = env("RELAY_DRY_RUN", "true").toLowerCase() !== "false";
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
    receiptWindow: BigInt(env("RECEIPT_WINDOW_SEC", "120")),
    keepLogs: false,
  });
  const apiKey = opt("RELAY_API_KEY");
  const host = env("HOST", "127.0.0.1");
  if (!dryRun && host !== "127.0.0.1" && host !== "localhost" && !apiKey) throw new Error("live mode on a non-loopback HOST needs RELAY_API_KEY");
  const tokens = opt("TOKEN_ALLOWLIST");
  const server = new RelayServer(fromRelayer(relayer), {
    dryRun,
    maxGas: BigInt(env("MAX_GAS", String(DEFAULTS.maxGas))),
    maxFeePerGasCap: parseGwei(env("MAX_FEE_GWEI", "50")),
    maxFeeBps: BigInt(env("MAX_FEE_BPS", String(DEFAULTS.maxFeeBps))),
    maxBodyBytes: Number(env("MAX_BODY_BYTES", String(DEFAULTS.maxBodyBytes))),
    rateLimit: { max: Number(env("RATE_LIMIT_MAX", "20")), windowMs: Number(env("RATE_LIMIT_WINDOW_SEC", "60")) * 1000 },
    apiKey,
    tokenAllowlist: tokens ? new Set(tokens.split(",").map((t) => t.trim().toLowerCase()).filter(Boolean)) : undefined,
    trustProxy: env("TRUST_PROXY", "0") === "1",
    confirmTimeoutMs: Number(env("CONFIRM_TIMEOUT_SEC", "90")) * 1000,
    corsOrigin: opt("CORS_ORIGIN"),
  }, Date.now, new Telemetry(env("RELAY_TELEMETRY_LOG", "1") === "1" ? stderrSink : null));
  const port = Number(env("PORT", "8787"));
  await server.listen(port, host);
  console.log(`[relay-server] chain ${id}, relayer ${relayer.address}, listening on http://${host}:${port}, ${dryRun ? "DRY RUN (no broadcast)" : "LIVE"}`);
  const quit = async () => {
    console.log("[relay-server] stopping");
    await server.close();
    process.exit(0);
  };
  process.on("SIGINT", quit);
  process.on("SIGTERM", quit);
}

main().catch((e) => {
  console.error("[relay-server]", e?.shortMessage ?? e?.message ?? e);
  process.exit(1);
});
