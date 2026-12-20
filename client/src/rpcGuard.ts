/**
 * Fail-closed RPC null/undefined response guards (modeled on z0r0z/tacit#453).
 *
 * A relayer or challenge watcher must never coerce a `null` / malformed RPC read
 * to an empty array, zero balance, or `false` boolean — doing so can skip a live
 * `Challenged` event, advance the scan cursor past a slashable challenge, or
 * trigger a spurious auto-claim/rebuttal.
 */
import type { Hex } from "viem";

export class RpcNullResponseError extends Error {
  constructor(
    public readonly method: string,
    detail: string,
  ) {
    super(`${method} returned null or invalid RPC response: ${detail}`);
    this.name = "RpcNullResponseError";
  }
}

/** Reject `null`, `undefined`, and non-array log responses. Never coerce to `[]`. */
export function requireRpcArray<T>(raw: unknown, method = "eth_getLogs"): T[] {
  if (!Array.isArray(raw)) {
    throw new RpcNullResponseError(method, raw === null ? "null" : typeof raw);
  }
  return raw as T[];
}

/** Reject `null`, `undefined`, or non-bigint numeric reads (blockNumber, timestamp, executedAt, fees). */
export function requireRpcBigInt(raw: unknown, method: string): bigint {
  if (typeof raw !== "bigint") {
    throw new RpcNullResponseError(method, raw === null ? "null" : typeof raw);
  }
  return raw;
}

/** Reject `null`, `undefined`, or non-boolean contract reads (e.g. challengeRebutted). */
export function requireRpcBoolean(raw: unknown, method: string): boolean {
  if (typeof raw !== "boolean") {
    throw new RpcNullResponseError(method, raw === null ? "null" : typeof raw);
  }
  return raw;
}

/**
 * Guard `getCode` responses: viem returns `undefined` for an EOA with empty bytecode (`0x`),
 * whereas `null` or a non-hex string signals a broken/null RPC response and must fail closed.
 */
export function requireRpcCode(raw: unknown, method = "eth_getCode"): Hex | undefined {
  if (raw === undefined) return undefined;
  if (typeof raw !== "string" || !/^0x[0-9a-fA-F]*$/u.test(raw) || raw.length % 2 !== 0) {
    throw new RpcNullResponseError(method, raw === null ? "null" : typeof raw);
  }
  return raw as Hex;
}
