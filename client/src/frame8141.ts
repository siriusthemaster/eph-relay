/**
 * EIP-8141 PR 12991 compatibility layer for eph-relay sponsored stealth sweeps.
 *
 * Under ethereum/EIPs PR 12991 (restrict public propagation to self-paying senders), paymaster-sponsored
 * frame transactions (e.g. SweepPaymaster / split APPROVE_EXECUTION + APPROVE_PAYMENT sweeps) remain
 * consensus-valid but are excluded from public mempool propagation. eph-relay therefore validates
 * sponsored frame sweeps locally and routes them exclusively through direct/private builder submission,
 * never falling back to public eth_sendRawTransaction.
 */
import { decodeFunctionData, getAddress, type Address, type Hex } from "viem";

export const FRAME_MODE = { DEFAULT: 0, VERIFY: 1, SENDER: 2, PROOF: 3 } as const;
export type FrameMode = (typeof FRAME_MODE)[keyof typeof FRAME_MODE];

export const APPROVE_PAYMENT = 0x1;
export const APPROVE_EXECUTION = 0x2;
export const APPROVE_EXECUTION_AND_PAYMENT = 0x3;
export const APPROVE_SCOPE_MASK = 0x3;
export const ATOMIC_BATCH_FLAG = 0x4;
export const ELIDED_FLAG = 0x40;

export const MAX_PUBLIC_VERIFY_GAS = 100_000n;
export const MAX_PUBLIC_VERIFY_STATE_GAS = 500_000n;

export type RelayFrame = {
  mode: FrameMode;
  flags: number;
  target: Address | null;
  limits: { execution: bigint; state: bigint };
  value: bigint;
  data: Hex;
};

export type SponsoredSweepPolicy = {
  sponsor: Address;
  feeToken: Address;
  minFee: bigint;
  maxPrefixExecutionGas?: bigint;
  maxPrefixStateGas?: bigint;
};

export type RelaySubmissionMode = "private-builder" | "public-mempool";

export type FrameSweepValidationResult =
  | {
      ok: true;
      route: "private-builder";
      publicMempoolEligible: false;
      payerFrame: number;
      feeFrame: number;
      feeAmount: bigint;
      prefixExecutionGas: bigint;
      prefixStateGas: bigint;
    }
  | {
      ok: false;
      code:
        | "public-mempool-forbidden"
        | "elided-flag-on-wire"
        | "approve-outside-verify"
        | "missing-sender-approval"
        | "missing-sponsor-approval"
        | "verify-after-payer"
        | "fee-frame-invalid"
        | "fee-in-atomic-batch"
        | "fee-below-quote"
        | "prefix-gas-exceeded";
      reason: string;
    };

const erc20TransferAbi = [
  {
    type: "function",
    name: "transfer",
    stateMutability: "nonpayable",
    inputs: [
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
  },
] as const;

/**
 * Returns true if the frame list qualifies for public mempool propagation under EIP-8141 PR 12991
 * (self-paying sender approving execution and payment in one VERIFY frame, no trailing VERIFY, within gas caps).
 */
export function isPublicMempoolEligibleFrameTx(sender: Address, frames: readonly RelayFrame[]): boolean {
  if (frames.length === 0) return false;
  let i = 0;
  let execGas = 0n;
  let stateGas = 0n;
  while (i < frames.length && frames[i]!.mode === FRAME_MODE.PROOF) {
    execGas += frames[i]!.limits.execution;
    stateGas += frames[i]!.limits.state;
    i++;
  }
  const verify = frames[i];
  if (!verify || verify.mode !== FRAME_MODE.VERIFY) return false;
  const targetsSender = verify.target === null || verify.target.toLowerCase() === sender.toLowerCase();
  if (!targetsSender || verify.flags !== APPROVE_EXECUTION_AND_PAYMENT) return false;
  execGas += verify.limits.execution;
  stateGas += verify.limits.state;
  for (let k = i + 1; k < frames.length; k++) {
    if (frames[k]!.mode === FRAME_MODE.VERIFY) return false;
  }
  return execGas <= MAX_PUBLIC_VERIFY_GAS && stateGas <= MAX_PUBLIC_VERIFY_STATE_GAS;
}

/**
 * Validates a paymaster-sponsored stealth sweep frame transaction for private/direct builder submission
 * by eph-relay under EIP-8141 PR 12907 + PR 12882 + PR 12991.
 */
export function validateSponsoredFrameSweep(
  sender: Address,
  frames: readonly RelayFrame[],
  policy: SponsoredSweepPolicy,
  submissionMode: RelaySubmissionMode,
): FrameSweepValidationResult {
  if (submissionMode !== "private-builder") {
    return {
      ok: false,
      code: "public-mempool-forbidden",
      reason: "paymaster-sponsored sweeps are excluded from public mempool under EIP-8141 PR 12991; use private-builder",
    };
  }

  for (let i = 0; i < frames.length; i++) {
    const f = frames[i]!;
    if ((f.flags & ELIDED_FLAG) !== 0) {
      return { ok: false, code: "elided-flag-on-wire", reason: `frame ${i} sets ELIDED_FLAG (0x40) on wire` };
    }
    if ((f.flags & APPROVE_SCOPE_MASK) !== 0 && f.mode !== FRAME_MODE.VERIFY) {
      return { ok: false, code: "approve-outside-verify", reason: `frame ${i} sets approval scope outside VERIFY mode (PR 12907)` };
    }
  }

  const senderVerifyIdx = frames.findIndex(
    (f) =>
      f.mode === FRAME_MODE.VERIFY &&
      (f.target === null || f.target.toLowerCase() === sender.toLowerCase()) &&
      (f.flags & APPROVE_SCOPE_MASK) === APPROVE_EXECUTION,
  );
  if (senderVerifyIdx < 0) {
    return { ok: false, code: "missing-sender-approval", reason: "missing sender VERIFY(APPROVE_EXECUTION) frame" };
  }

  const payerFrame = frames.findIndex(
    (f, idx) =>
      idx > senderVerifyIdx &&
      f.mode === FRAME_MODE.VERIFY &&
      f.target !== null &&
      f.target.toLowerCase() === policy.sponsor.toLowerCase() &&
      (f.flags & APPROVE_SCOPE_MASK) === APPROVE_PAYMENT,
  );
  if (payerFrame < 0) {
    return { ok: false, code: "missing-sponsor-approval", reason: "missing sponsor VERIFY(APPROVE_PAYMENT) frame after sender approval" };
  }

  for (let k = payerFrame + 1; k < frames.length; k++) {
    if (frames[k]!.mode === FRAME_MODE.VERIFY) {
      return { ok: false, code: "verify-after-payer", reason: `VERIFY frame at index ${k} follows payer frame ${payerFrame}` };
    }
  }

  let prefixExecutionGas = 0n;
  let prefixStateGas = 0n;
  for (let k = 0; k <= payerFrame; k++) {
    prefixExecutionGas += frames[k]!.limits.execution;
    prefixStateGas += frames[k]!.limits.state;
  }
  const maxExec = policy.maxPrefixExecutionGas ?? 300_000n;
  const maxState = policy.maxPrefixStateGas ?? MAX_PUBLIC_VERIFY_STATE_GAS;
  if (prefixExecutionGas > maxExec || prefixStateGas > maxState) {
    return {
      ok: false,
      code: "prefix-gas-exceeded",
      reason: `validation prefix gas (${prefixExecutionGas} exec, ${prefixStateGas} state) exceeds relayer cap`,
    };
  }

  const feeFrame = payerFrame + 1;
  const fee = frames[feeFrame];
  if (!fee || fee.mode !== FRAME_MODE.SENDER || fee.target?.toLowerCase() !== policy.feeToken.toLowerCase()) {
    return { ok: false, code: "fee-frame-invalid", reason: "frame immediately after payer VERIFY must be SENDER fee token transfer" };
  }
  if ((fee.flags & ATOMIC_BATCH_FLAG) !== 0 || (frames[feeFrame - 1]!.flags & ATOMIC_BATCH_FLAG) !== 0) {
    return { ok: false, code: "fee-in-atomic-batch", reason: "sponsor fee transfer must not be inside an atomic batch" };
  }

  let feeAmount: bigint;
  try {
    const decoded = decodeFunctionData({ abi: erc20TransferAbi, data: fee.data });
    if (decoded.functionName !== "transfer") {
      return { ok: false, code: "fee-frame-invalid", reason: "fee frame calldata is not ERC-20 transfer" };
    }
    const [to, amount] = decoded.args;
    if (getAddress(to) !== getAddress(policy.sponsor)) {
      return { ok: false, code: "fee-frame-invalid", reason: "fee transfer recipient does not match sponsor" };
    }
    feeAmount = amount;
  } catch {
    return { ok: false, code: "fee-frame-invalid", reason: "unable to decode fee transfer calldata" };
  }

  if (feeAmount < policy.minFee) {
    return { ok: false, code: "fee-below-quote", reason: `fee ${feeAmount} is below relayer quote ${policy.minFee}` };
  }

  return {
    ok: true,
    route: "private-builder",
    publicMempoolEligible: false,
    payerFrame,
    feeFrame,
    feeAmount,
    prefixExecutionGas,
    prefixStateGas,
  };
}

export type PrivateBuilderTransport = {
  sendPrivateRawTransaction(rawTx: Hex): Promise<Hex>;
};

/**
 * Direct/private submission entry point for sponsored EIP-8141 stealth sweeps.
 * Never calls public eth_sendRawTransaction; validates PR 12991 + PR 12907 invariants first.
 */
export async function submitSponsoredFrameSweepPrivate(params: {
  sender: Address;
  frames: readonly RelayFrame[];
  rawTx: Hex;
  policy: SponsoredSweepPolicy;
  transport: PrivateBuilderTransport;
}): Promise<{ txHash: Hex; validation: Extract<FrameSweepValidationResult, { ok: true }> }> {
  if (!params.rawTx.startsWith("0x06")) {
    throw new Error("rawTx must be an EIP-8141 type 0x06 frame transaction");
  }
  const validation = validateSponsoredFrameSweep(params.sender, params.frames, params.policy, "private-builder");
  if (!validation.ok) {
    throw new Error(`sponsored frame sweep rejected [${validation.code}]: ${validation.reason}`);
  }
  const txHash = await params.transport.sendPrivateRawTransaction(params.rawTx);
  return { txHash, validation };
}
