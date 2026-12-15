import { concat, encodeAbiParameters, getAddress, getContractAddress, keccak256, numberToHex, type Address, type Hex } from "viem";
import type { Withdrawal } from "./types.js";

/**
 * Withdraw from a stealth address straight into a 0xbow Privacy Pools deposit.
 *
 * The stealth key signs a normal Withdrawal whose recipient is the per-payment clone of PrivacyPoolsSink.
 * The clone address is CREATE2 from (sink, precommitment, recovery), so a relayer cannot redirect funds or
 * swap the note: any other params give another address and the signature no longer matches. The relayer
 * then calls StealthForwarder.withdrawToSink, which pulls the token to the clone and deposits it into the
 * pool through the Entrypoint in the same transaction. If the deposit reverts, the whole withdrawal reverts.
 */

/** 0xbow Privacy Pools Entrypoint (ERC1967 proxy) on Ethereum mainnet. */
export const PRIVACY_POOLS_ENTRYPOINT_MAINNET: Address = "0x6818809EefCe719E480a7526D76bD3e561526b46";
/** Mainnet USDC and its pool, as returned by Entrypoint.assetConfig(USDC) on 8.12.2026. */
export const MAINNET_USDC: Address = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48";
export const MAINNET_USDC_POOL: Address = "0xb419c2867aB3CBc78921660cB95150d95A94ce86";

export type PoolSink = {
  /** PrivacyPoolsSink contract. */
  sink: Address;
  /** sink.IMPL(): the PPForwarder implementation the clones point at. */
  impl: Address;
  /** sink.ENTRYPOINT(). */
  entrypoint: Address;
};

export type PoolNote = {
  /** Poseidon(nullifier, secret) of the note the user will later withdraw from the pool. One per payment. */
  precommitment: bigint;
  /** Who can refund or ragequit from the clone if the deposit cannot happen. Use the stealth address itself. */
  recovery: Address;
};

export function privacyPoolsSinkParams(note: PoolNote): Hex {
  return encodeAbiParameters([{ type: "uint256" }, { type: "address" }], [note.precommitment, note.recovery]);
}

/** solady LibClone initCode for an ERC-1167 clone with immutable args. */
function cloneInitCode(impl: Address, args: Hex): Hex {
  const n = (args.length - 2) / 2;
  if (n > 0xffd2) throw new Error("clone args too long");
  return concat([
    "0x61",
    numberToHex(0x2d + n, { size: 2 }),
    "0x3d81600a3d39f3363d3d373d3d3d363d73",
    impl,
    "0x5af43d82803e903d91602b57fd5bf3",
    args,
  ]);
}

/** Offline twin of PrivacyPoolsSink.sinkAddress(params). Check it against the chain once per sink. */
export function privacyPoolsSinkAddress(s: PoolSink, note: PoolNote): Address {
  const params = privacyPoolsSinkParams(note);
  const args = concat([s.sink, s.entrypoint, numberToHex(note.precommitment, { size: 32 }), note.recovery]);
  return getContractAddress({
    opcode: "CREATE2",
    from: s.sink,
    salt: keccak256(params),
    bytecodeHash: keccak256(cloneInitCode(s.impl, args)),
  });
}

/**
 * Withdrawal into the pool. `minDeposit` is Entrypoint.assetConfig(token).minimumDepositAmount; the deposit
 * is amount minus the relayer fee, so the worst case (fee = maxFee) must still clear it.
 */
export function buildPoolWithdrawal(
  base: Omit<Withdrawal, "recipient">,
  s: PoolSink,
  note: PoolNote,
  minDeposit = 0n,
): { withdrawal: Withdrawal; sink: { address: Address; params: Hex } } {
  if (base.amount - base.maxFee < minDeposit) throw new Error(`amount minus maxFee is below the pool minimum ${minDeposit}`);
  if (getAddress(note.recovery) !== getAddress(base.stealth)) {
    // A fresh public recovery address would be linked to this payment on chain, so refuse it.
    throw new Error("recovery should be the stealth address being withdrawn");
  }
  const recipient = privacyPoolsSinkAddress(s, note);
  return { withdrawal: { ...base, recipient }, sink: { address: s.sink, params: privacyPoolsSinkParams(note) } };
}
