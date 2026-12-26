import type { Address, Hex } from "viem";

/** Mirrors StealthForwarder.Withdrawal. Field order matters for EIP-712. */
export type Withdrawal = {
  stealth: Address;
  token: Address;
  amount: bigint;
  recipient: Address;
  maxFee: bigint;
  nonce: bigint;
  notBefore: bigint;
  deadline: bigint;
  exclusiveRelayer: Address;
  exclusiveUntil: bigint;
};

export enum Mode {
  PERMIT = 0,
  PERMIT2 = 1,
  DELEGATE = 2,
}

export type Pull = {
  mode: Mode;
  permitDeadline: bigint;
  v: number;
  r: Hex;
  s: Hex;
  permit2Nonce: bigint;
  permit2Deadline: bigint;
  permit2Signature: Hex;
};

export type Sponsor = {
  integrator: Address;
  maxChargeWei: bigint;
  maxGasPrice: bigint;
  payIn: 0 | 1;
  deadline: bigint;
  signature: Hex;
};

export type Receipt = { relayer: Address; withdrawal: Hex; relayBy: bigint; pullHash?: Hex };

export const ZERO: Address = "0x0000000000000000000000000000000000000000";
export const EMPTY_PULL: Omit<Pull, "mode"> = {
  permitDeadline: 0n,
  v: 0,
  r: "0x0000000000000000000000000000000000000000000000000000000000000000",
  s: "0x0000000000000000000000000000000000000000000000000000000000000000",
  permit2Nonce: 0n,
  permit2Deadline: 0n,
  permit2Signature: "0x",
};
export const NO_SPONSOR: Sponsor = {
  integrator: ZERO,
  maxChargeWei: 0n,
  maxGasPrice: 0n,
  payIn: 0,
  deadline: 0n,
  signature: "0x",
};

export const withdrawalTypes = {
  Withdrawal: [
    { name: "stealth", type: "address" },
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
    { name: "recipient", type: "address" },
    { name: "maxFee", type: "uint256" },
    { name: "nonce", type: "uint256" },
    { name: "notBefore", type: "uint64" },
    { name: "deadline", type: "uint64" },
    { name: "exclusiveRelayer", type: "address" },
    { name: "exclusiveUntil", type: "uint64" },
  ],
} as const;

export const receiptTypes = {
  Receipt: [
    { name: "relayer", type: "address" },
    { name: "withdrawal", type: "bytes32" },
    { name: "relayBy", type: "uint64" },
    { name: "pullHash", type: "bytes32" },
  ],
} as const;

export const voucherTypes = {
  Voucher: [
    { name: "integrator", type: "address" },
    { name: "withdrawal", type: "bytes32" },
    { name: "maxChargeWei", type: "uint256" },
    { name: "maxGasPrice", type: "uint256" },
    { name: "payIn", type: "uint8" },
    { name: "deadline", type: "uint64" },
  ],
} as const;

export const permitTypes = {
  Permit: [
    { name: "owner", type: "address" },
    { name: "spender", type: "address" },
    { name: "value", type: "uint256" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
  ],
} as const;

export const permit2BatchTypes = {
  PermitBatchTransferFrom: [
    { name: "permitted", type: "TokenPermissions[]" },
    { name: "spender", type: "address" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
  ],
  TokenPermissions: [
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
  ],
} as const;
