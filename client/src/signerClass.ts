import type { Hex } from "viem";

/**
 * Class of the stealth account's raw code, as EIP-8151 (restricted ecRecover, hegota-devnet-0) sees it.
 * The raw code is what eth_getCode returns: a delegation indicator is returned as is, not followed.
 *
 *  - "empty":                     plain EOA. ecrecover works.
 *  - "delegated-ecdsa-enabled":   exactly 0xef0100 + 20 bytes (EIP-7702). ecrecover works.
 *  - "delegated-ecdsa-disabled":  exactly 0xef0101 + 20 bytes (EIP-7851 SETSELFDELEGATE). ecrecover returns nothing.
 *  - "contract":                  any other code. ecrecover returns nothing.
 */
export type SignerCodeClass = "empty" | "delegated-ecdsa-enabled" | "delegated-ecdsa-disabled" | "contract";

export function classifySignerCode(code: Hex | undefined | null): SignerCodeClass {
  if (!code || code === "0x") return "empty";
  const hex = code.toLowerCase();
  if (hex.length === 2 + 46) {
    if (hex.startsWith("0xef0100")) return "delegated-ecdsa-enabled";
    if (hex.startsWith("0xef0101")) return "delegated-ecdsa-disabled";
  }
  return "contract";
}

/** True when a chain with EIP-8151 returns an address from ecrecover for this class. */
export function ecrecoverAllowed(c: SignerCodeClass): boolean {
  return c === "empty" || c === "delegated-ecdsa-enabled";
}

export class RestrictedSignerError extends Error {
  constructor(public readonly stealth: string, public readonly codeClass: SignerCodeClass) {
    super(
      `stealth address ${stealth} has ${codeClass} code: on a chain with EIP-8151 ecrecover returns nothing for it, ` +
        `so the forwarder cannot verify its ECDSA signature (SignerCodeRestricted)`,
    );
    this.name = "RestrictedSignerError";
  }
}
