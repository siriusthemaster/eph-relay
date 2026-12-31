/**
 * Atomic disk-backed persistence for in-flight relay jobs with strictly monotonic
 * forward-only status transitions (modeled on z0r0z/tacit 57c6641 + single status line rule).
 *
 * State transitions only move forward:
 *   accepted (0) -> broadcasting (1) -> submitted (2) -> confirmed | reverted | failed (3)
 *
 * Writes use write-temp + fsync + atomic rename so a crash mid-write never corrupts state,
 * and failed pre-broadcast submissions transition immediately to `failed` (zero phantom pending rows).
 */
import { existsSync, mkdirSync, openSync, readFileSync, renameSync, writeSync, fsyncSync, closeSync } from "node:fs";
import { dirname } from "node:path";
import type { Address, Hex } from "viem";
import type { RelayRequest } from "./relayer.js";
import type { Receipt } from "./types.js";

export type RelayJobStatus =
  | "accepted"
  | "broadcasting"
  | "submitted"
  | "confirmed"
  | "reverted"
  | "failed";

export const STATUS_RANK: Readonly<Record<RelayJobStatus, number>> = {
  accepted: 0,
  broadcasting: 1,
  submitted: 2,
  confirmed: 3,
  reverted: 3,
  failed: 3,
};

export function isTerminalStatus(status: RelayJobStatus): boolean {
  return STATUS_RANK[status] === 3;
}

export function canTransition(from: RelayJobStatus, to: RelayJobStatus): boolean {
  return STATUS_RANK[to] > STATUS_RANK[from];
}

export class MonotonicTransitionError extends Error {
  constructor(
    public readonly jobId: Hex,
    public readonly from: RelayJobStatus,
    public readonly to: RelayJobStatus,
  ) {
    super(`Illegal relay job transition for ${jobId}: ${from} -> ${to}`);
    this.name = "MonotonicTransitionError";
  }
}

export type SerializedReceipt = {
  relayer: Address;
  withdrawal: Hex;
  relayBy: string;
  /** HIGH-01 commitment. Optional only so job files written before this field existed still load. */
  pullHash?: Hex;
};

export type SerializedRelayRequest = {
  withdrawal: {
    stealth: Address;
    token: Address;
    amount: string;
    recipient: Address;
    maxFee: string;
    nonce: string;
    notBefore: string;
    deadline: string;
    exclusiveRelayer: Address;
    exclusiveUntil: string;
  };
  stealthSig: Hex;
  pull: {
    mode: number;
    permitDeadline: string;
    v: number;
    r: Hex;
    s: Hex;
    permit2Nonce: string;
    permit2Deadline: string;
    permit2Signature: Hex;
  };
  authorization?: {
    address: Address;
    chainId: number;
    nonce: number;
    r: Hex;
    s: Hex;
    yParity: number;
  };
  sponsor?: {
    integrator: Address;
    maxChargeWei: string;
    maxGasPrice: string;
    payIn: 0 | 1;
    deadline: string;
    signature: Hex;
  };
  sink?: { address: Address; params: Hex };
};

export type PersistedRelayJob = {
  id: Hex;
  nonceKey: string;
  status: RelayJobStatus;
  fee: string;
  gas: string;
  txHash?: Hex;
  receipt?: SerializedReceipt;
  receiptSignature?: Hex;
  error?: string;
  retryable?: boolean;
  request?: SerializedRelayRequest;
  createdAt: number;
  updatedAt: number;
};

export function serializeReceipt(r: Receipt): SerializedReceipt {
  return {
    relayer: r.relayer,
    withdrawal: r.withdrawal,
    relayBy: r.relayBy.toString(),
    ...(r.pullHash ? { pullHash: r.pullHash } : {}),
  };
}

/** Inverse of serializeReceipt. Returns undefined for a legacy receipt without pullHash. */
export function deserializeReceipt(r: SerializedReceipt): Receipt | undefined {
  if (!r.pullHash) return undefined;
  return { relayer: r.relayer, withdrawal: r.withdrawal, relayBy: BigInt(r.relayBy), pullHash: r.pullHash };
}

export function serializeRelayRequest(rr: RelayRequest): SerializedRelayRequest {
  const w = rr.withdrawal;
  const p = rr.pull;
  return {
    withdrawal: {
      stealth: w.stealth,
      token: w.token,
      amount: w.amount.toString(),
      recipient: w.recipient,
      maxFee: w.maxFee.toString(),
      nonce: w.nonce.toString(),
      notBefore: w.notBefore.toString(),
      deadline: w.deadline.toString(),
      exclusiveRelayer: w.exclusiveRelayer,
      exclusiveUntil: w.exclusiveUntil.toString(),
    },
    stealthSig: rr.stealthSig,
    pull: {
      mode: p.mode,
      permitDeadline: p.permitDeadline.toString(),
      v: p.v,
      r: p.r,
      s: p.s,
      permit2Nonce: p.permit2Nonce.toString(),
      permit2Deadline: p.permit2Deadline.toString(),
      permit2Signature: p.permit2Signature,
    },
    ...(rr.authorization
      ? {
          authorization: {
            address: rr.authorization.address,
            chainId: rr.authorization.chainId,
            nonce: rr.authorization.nonce,
            r: rr.authorization.r,
            s: rr.authorization.s,
            yParity: rr.authorization.yParity ?? 0,
          },
        }
      : {}),
    ...(rr.sponsor
      ? {
          sponsor: {
            integrator: rr.sponsor.integrator,
            maxChargeWei: rr.sponsor.maxChargeWei.toString(),
            maxGasPrice: rr.sponsor.maxGasPrice.toString(),
            payIn: rr.sponsor.payIn,
            deadline: rr.sponsor.deadline.toString(),
            signature: rr.sponsor.signature,
          },
        }
      : {}),
    ...(rr.sink ? { sink: { address: rr.sink.address, params: rr.sink.params } } : {}),
  };
}

export function deserializeRelayRequest(s: SerializedRelayRequest): RelayRequest {
  const w = s.withdrawal;
  const p = s.pull;
  return {
    withdrawal: {
      stealth: w.stealth,
      token: w.token,
      amount: BigInt(w.amount),
      recipient: w.recipient,
      maxFee: BigInt(w.maxFee),
      nonce: BigInt(w.nonce),
      notBefore: BigInt(w.notBefore),
      deadline: BigInt(w.deadline),
      exclusiveRelayer: w.exclusiveRelayer,
      exclusiveUntil: BigInt(w.exclusiveUntil),
    },
    stealthSig: s.stealthSig,
    pull: {
      mode: p.mode,
      permitDeadline: BigInt(p.permitDeadline),
      v: p.v,
      r: p.r,
      s: p.s,
      permit2Nonce: BigInt(p.permit2Nonce),
      permit2Deadline: BigInt(p.permit2Deadline),
      permit2Signature: p.permit2Signature,
    },
    ...(s.authorization ? { authorization: s.authorization } : {}),
    ...(s.sponsor
      ? {
          sponsor: {
            integrator: s.sponsor.integrator,
            maxChargeWei: BigInt(s.sponsor.maxChargeWei),
            maxGasPrice: BigInt(s.sponsor.maxGasPrice),
            payIn: s.sponsor.payIn,
            deadline: BigInt(s.sponsor.deadline),
            signature: s.sponsor.signature,
          },
        }
      : {}),
    ...(s.sink ? { sink: { address: s.sink.address, params: s.sink.params } } : {}),
  };
}

function atomicWriteJson(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmpPath = `${filePath}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
  const data = JSON.stringify(payload, null, 2);
  const fd = openSync(tmpPath, "w", 0o600);
  try {
    writeSync(fd, data, 0, "utf8");
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
  renameSync(tmpPath, filePath);
}

export type RelayJobStoreOptions = {
  /** Path to atomic JSON state file. Omit for purely in-memory tracking. */
  filePath?: string;
  now?: () => number;
};

export class RelayJobStore {
  private readonly jobs = new Map<string, PersistedRelayJob>();
  private readonly filePath?: string;
  private readonly now: () => number;

  constructor(opts: RelayJobStoreOptions = {}) {
    this.filePath = opts.filePath;
    this.now = opts.now ?? Date.now;
    if (this.filePath && existsSync(this.filePath)) {
      const raw = readFileSync(this.filePath, "utf8").trim();
      if (raw.length > 0) {
        const parsed = JSON.parse(raw) as { version?: number; jobs?: PersistedRelayJob[] };
        for (const j of parsed.jobs ?? []) {
          this.jobs.set(j.id.toLowerCase(), j);
        }
      }
    }
  }

  private flush(): void {
    if (!this.filePath) return;
    atomicWriteJson(this.filePath, {
      version: 1,
      updatedAt: this.now(),
      jobs: [...this.jobs.values()],
    });
  }

  get(id: Hex): PersistedRelayJob | undefined {
    return this.jobs.get(id.toLowerCase());
  }

  has(id: Hex): boolean {
    return this.jobs.has(id.toLowerCase());
  }

  list(): PersistedRelayJob[] {
    return [...this.jobs.values()];
  }

  inFlight(): PersistedRelayJob[] {
    return [...this.jobs.values()].filter((j) => j.status === "broadcasting" || j.status === "submitted");
  }

  /** Jobs whose transaction was sent but not settled yet, for this withdrawal digest or this (chain, stealth, nonce). */
  submittedFor(id: Hex, nonceKey: string): PersistedRelayJob[] {
    const key = id.toLowerCase();
    return [...this.jobs.values()].filter((j) => j.status === "submitted" && (j.id === key || j.nonceKey === nonceKey));
  }

  recordAccepted(input: {
    id: Hex;
    nonceKey: string;
    fee: bigint;
    gas: bigint;
    request?: RelayRequest;
  }): PersistedRelayJob {
    const key = input.id.toLowerCase();
    const existing = this.jobs.get(key);
    // A failed or reverted job is over: the caller has just simulated the withdrawal again, so it gets a fresh job.
    if (existing && existing.status !== "failed" && existing.status !== "reverted") return existing;
    const t = this.now();
    const job: PersistedRelayJob = {
      id: key as Hex,
      nonceKey: input.nonceKey,
      status: "accepted",
      fee: input.fee.toString(),
      gas: input.gas.toString(),
      ...(input.request ? { request: serializeRelayRequest(input.request) } : {}),
      createdAt: t,
      updatedAt: t,
    };
    this.jobs.set(key, job);
    this.flush();
    return job;
  }

  transition(
    id: Hex,
    nextStatus: RelayJobStatus,
    patch: Partial<Pick<PersistedRelayJob, "txHash" | "receipt" | "receiptSignature" | "error" | "retryable">> = {},
  ): PersistedRelayJob {
    const key = id.toLowerCase();
    const current = this.jobs.get(key);
    if (!current) {
      throw new Error(`Unknown relay job ${id}`);
    }
    if (current.status === nextStatus) {
      return current;
    }
    if (!canTransition(current.status, nextStatus)) {
      throw new MonotonicTransitionError(current.id, current.status, nextStatus);
    }
    const updated: PersistedRelayJob = {
      ...current,
      ...patch,
      status: nextStatus,
      updatedAt: this.now(),
    };
    // Clear request payload once terminal to minimize retained metadata on disk
    if (isTerminalStatus(nextStatus)) {
      delete updated.request;
    }
    this.jobs.set(key, updated);
    this.flush();
    return updated;
  }
}
