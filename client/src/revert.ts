import { BaseError, ContractFunctionRevertedError, HttpRequestError, LimitExceededRpcError, TimeoutError, WebSocketRequestError, toFunctionSelector } from "viem";

const NAMES = ["StillExecutable", "ProbeGas", "AlreadyExecuted", "NotRegistered", "ChallengeMismatch"] as const;
/** All of the errors above take no arguments, so their revert data is exactly the 4-byte selector. */
const BY_SELECTOR = new Map<string, string>(NAMES.map((n) => [toFunctionSelector(`${n}()`), n]));

/** Name of the custom error a viem call reverted with, if any. viem's shortMessage does not contain it. */
export function revertName(e: unknown): string | undefined {
  if (e instanceof BaseError) {
    const r = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    if (r?.data?.errorName) return r.data.errorName;
    // A plain eth_call (Relayer.simulate) has no ABI, so viem only carries the raw revert data.
    let name: string | undefined;
    e.walk((x) => {
      const d = (x as { data?: unknown } | null)?.data;
      const raw = typeof d === "string" ? d : (d as { data?: unknown } | null | undefined)?.data;
      if (typeof raw === "string") name ??= BY_SELECTOR.get(raw.toLowerCase());
      return false;
    });
    if (name) return name;
  }
  const m = /\b(StillExecutable|ProbeGas|AlreadyExecuted|NotRegistered|ChallengeMismatch)\b/.exec(String((e as any)?.message ?? e));
  return m?.[1];
}

/** The node did not answer (network error, HTTP error status, rate limit, timeout), so the call says nothing about the chain. */
export function isTransportError(e: unknown): boolean {
  if (!(e instanceof BaseError)) return false;
  return !!e.walk(
    (x) => x instanceof HttpRequestError || x instanceof LimitExceededRpcError || x instanceof TimeoutError || x instanceof WebSocketRequestError,
  );
}
