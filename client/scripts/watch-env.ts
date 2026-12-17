/**
 * Environment parsing for scripts/watch-challenges.ts that is worth testing offline.
 *
 * The watcher and the HTTP server usually share client/.env. The server's MAX_GAS (default 1500000) is a cap on
 * simulated gas for /relay requests; the watcher's cap is for rebuttal transactions and has its own name,
 * WATCH_MAX_GAS (default 2000000), so the server line no longer lowers it.
 */
import { DEFAULT_WATCHER_CONFIG } from "../src/watcher.js";

export type Env = Record<string, string | undefined>;

/** Gas limit cap for watcher transactions: WATCH_MAX_GAS, else the watcher default. MAX_GAS is not read. */
export function watcherMaxGas(env: Env): { maxGas: bigint; note?: string } {
  const raw = env.WATCH_MAX_GAS?.trim();
  if (raw === undefined || raw === "") {
    const maxGas = DEFAULT_WATCHER_CONFIG.maxGas;
    const server = env.MAX_GAS?.trim();
    const note =
      server !== undefined && server !== ""
        ? `MAX_GAS=${server} is the relay server cap and is ignored here; watcher cap is ${maxGas} (set WATCH_MAX_GAS to change it)`
        : undefined;
    return { maxGas, note };
  }
  if (!/^[0-9]+$/.test(raw)) throw new Error("WATCH_MAX_GAS must be a whole number of gas units");
  const maxGas = BigInt(raw);
  if (maxGas === 0n) throw new Error("WATCH_MAX_GAS must be above 0");
  return { maxGas };
}
