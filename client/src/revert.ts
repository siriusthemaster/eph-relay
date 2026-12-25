import { BaseError, ContractFunctionRevertedError } from "viem";

/** Name of the custom error a viem call reverted with, if any. viem's shortMessage does not contain it. */
export function revertName(e: unknown): string | undefined {
  if (e instanceof BaseError) {
    const r = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    if (r?.data?.errorName) return r.data.errorName;
  }
  const m = /\b(StillExecutable|ProbeGas|AlreadyExecuted|NotRegistered|ChallengeMismatch)\b/.exec(String((e as any)?.message ?? e));
  return m?.[1];
}
