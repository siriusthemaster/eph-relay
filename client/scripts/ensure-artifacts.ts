/**
 * `npm test` precondition (pretest): the client tests load ABIs and bytecode from the Foundry
 * output in ../out (see src/abi.ts). In a fresh clone that folder does not exist yet. This script
 * checks the artifacts the tests need; if any is missing it runs `forge build` in the repo root
 * once, and if forge is not installed or the build fails it prints what to run and exits 1.
 * It never touches src/, pins.json or deployments.
 */
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const OUT = join(ROOT, "out");

// [source file, contract name] pairs loaded by client/src and client/test.
const NEEDED: [string, string][] = [
  ["GasTank.sol", "GasTank"],
  ["Mocks.sol", "MockEPH"],
  ["Mocks.sol", "MockSpot"],
  ["Permit2.sol", "Permit2"],
  ["RelayerParams.sol", "RelayerParams"],
  ["RelayerRegistry.sol", "RelayerRegistry"],
  ["SampledTwapOracle.sol", "SampledTwapOracle"],
  ["StealthForwarder.sol", "StealthForwarder"],
];

const missing = () => NEEDED.filter(([f, n]) => !existsSync(join(OUT, f, `${n}.json`))).map(([f, n]) => `out/${f}/${n}.json`);

function fail(why: string): never {
  console.error(`[ensure-artifacts] ${why}`);
  console.error("[ensure-artifacts] The client tests need the Foundry build output. From the repo root run:");
  console.error("    git submodule update --init --recursive");
  console.error("    forge build");
  console.error("[ensure-artifacts] then run npm test again.");
  process.exit(1);
}

const before = missing();
if (before.length === 0) process.exit(0);

console.error(`[ensure-artifacts] ${before.length} Foundry artifact(s) missing (first: ${before[0]}); running forge build in ${ROOT}`);
const home = process.env.HOME ?? "";
const forge = [process.env.FORGE, "forge", join(home, ".foundry/bin/forge")].find(
  (c) => c && spawnSync(c, ["--version"], { stdio: "ignore" }).status === 0,
);
if (!forge) fail("forge not found (not on PATH, not in ~/.foundry/bin).");

const r = spawnSync(forge, ["build"], { cwd: ROOT, stdio: "inherit" });
if (r.status !== 0) fail(`forge build failed (exit ${r.status ?? r.signal}).`);

const after = missing();
if (after.length > 0) fail(`still missing after forge build: ${after.join(", ")}`);
console.error("[ensure-artifacts] forge build done, artifacts present");
