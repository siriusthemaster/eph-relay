import { isAddress, isHex, type Address, type Hex } from "viem";
import type { SignedAuthorization } from "viem";
import { Mode, type Pull, type Sponsor, type Withdrawal } from "./types.js";
import type { RelayRequest } from "./relayer.js";

export class BadRequest extends Error {}

const U256 = (1n << 256n) - 1n;
const U64 = (1n << 64n) - 1n;

type Obj = Record<string, unknown>;
const obj = (v: unknown, p: string): Obj => {
  if (typeof v !== "object" || v === null || Array.isArray(v)) throw new BadRequest(`${p}: object expected`);
  return v as Obj;
};
/** Only the listed keys are allowed: unknown fields are rejected, not ignored. */
const strict = (o: Obj, keys: string[], p: string) => {
  for (const k of Object.keys(o)) if (!keys.includes(k)) throw new BadRequest(`${p}.${k}: unknown field`);
};
const addr = (v: unknown, p: string): Address => {
  if (typeof v !== "string" || !isAddress(v, { strict: false })) throw new BadRequest(`${p}: address expected`);
  return v as Address;
};
/** Unsigned integer as a decimal string (or 0x hex string, or a safe JSON integer). */
const uint = (v: unknown, p: string, max = U256): bigint => {
  let n: bigint;
  try {
    if (typeof v === "number" && Number.isSafeInteger(v) && v >= 0) n = BigInt(v);
    else if (typeof v === "string" && /^(0|[1-9][0-9]{0,77}|0x[0-9a-fA-F]{1,64})$/.test(v)) n = BigInt(v);
    else throw 0;
  } catch {
    throw new BadRequest(`${p}: unsigned integer expected (decimal string)`);
  }
  if (n > max) throw new BadRequest(`${p}: out of range`);
  return n;
};
const hex = (v: unknown, p: string, bytes?: number, maxBytes = 2048): Hex => {
  if (typeof v !== "string" || !isHex(v, { strict: true }) || v.length % 2 !== 0) throw new BadRequest(`${p}: hex expected`);
  const len = (v.length - 2) / 2;
  if (bytes !== undefined ? len !== bytes : len > maxBytes) throw new BadRequest(`${p}: wrong length`);
  return v as Hex;
};

const WKEYS = ["stealth", "token", "amount", "recipient", "maxFee", "nonce", "notBefore", "deadline", "exclusiveRelayer", "exclusiveUntil"];
const PKEYS = ["mode", "permitDeadline", "v", "r", "s", "permit2Nonce", "permit2Deadline", "permit2Signature"];
const SKEYS = ["integrator", "maxChargeWei", "maxGasPrice", "payIn", "deadline", "signature"];

/** Strict parse of the POST /relay body into a RelayRequest. Throws BadRequest. */
export function parseRelayRequest(body: unknown): RelayRequest {
  const b = obj(body, "body");
  strict(b, ["withdrawal", "stealthSig", "pull", "authorization", "sponsor", "sink"], "body");

  const wi = obj(b.withdrawal, "withdrawal");
  strict(wi, WKEYS, "withdrawal");
  const withdrawal: Withdrawal = {
    stealth: addr(wi.stealth, "withdrawal.stealth"),
    token: addr(wi.token, "withdrawal.token"),
    amount: uint(wi.amount, "withdrawal.amount"),
    recipient: addr(wi.recipient, "withdrawal.recipient"),
    maxFee: uint(wi.maxFee, "withdrawal.maxFee"),
    nonce: uint(wi.nonce, "withdrawal.nonce"),
    notBefore: uint(wi.notBefore, "withdrawal.notBefore", U64),
    deadline: uint(wi.deadline, "withdrawal.deadline", U64),
    exclusiveRelayer: addr(wi.exclusiveRelayer, "withdrawal.exclusiveRelayer"),
    exclusiveUntil: uint(wi.exclusiveUntil, "withdrawal.exclusiveUntil", U64),
  };
  if (withdrawal.amount === 0n) throw new BadRequest("withdrawal.amount: must be > 0");

  const pi = obj(b.pull, "pull");
  strict(pi, PKEYS, "pull");
  const mode = uint(pi.mode, "pull.mode", 2n);
  const v = uint(pi.v, "pull.v", 255n);
  const pull: Pull = {
    mode: Number(mode) as Mode,
    permitDeadline: uint(pi.permitDeadline, "pull.permitDeadline", U64),
    v: Number(v),
    r: hex(pi.r, "pull.r", 32),
    s: hex(pi.s, "pull.s", 32),
    permit2Nonce: uint(pi.permit2Nonce, "pull.permit2Nonce"),
    permit2Deadline: uint(pi.permit2Deadline, "pull.permit2Deadline", U64),
    permit2Signature: hex(pi.permit2Signature, "pull.permit2Signature"),
  };

  const req: RelayRequest = { withdrawal, stealthSig: hex(b.stealthSig, "stealthSig", 65), pull };

  if (b.authorization !== undefined) {
    const a = obj(b.authorization, "authorization");
    strict(a, ["address", "chainId", "nonce", "r", "s", "yParity"], "authorization");
    if (pull.mode !== Mode.DELEGATE) throw new BadRequest("authorization: only valid with pull.mode 2 (DELEGATE)");
    const y = uint(a.yParity, "authorization.yParity", 1n);
    req.authorization = {
      address: addr(a.address, "authorization.address"),
      chainId: Number(uint(a.chainId, "authorization.chainId", 0xffffffffn)),
      nonce: Number(uint(a.nonce, "authorization.nonce", 0xffffffffn)),
      r: hex(a.r, "authorization.r", 32),
      s: hex(a.s, "authorization.s", 32),
      yParity: Number(y),
    } as SignedAuthorization;
  }

  if (b.sponsor !== undefined) {
    const s = obj(b.sponsor, "sponsor");
    strict(s, SKEYS, "sponsor");
    const payIn = uint(s.payIn, "sponsor.payIn", 1n);
    const sponsor: Sponsor = {
      integrator: addr(s.integrator, "sponsor.integrator"),
      maxChargeWei: uint(s.maxChargeWei, "sponsor.maxChargeWei"),
      maxGasPrice: uint(s.maxGasPrice, "sponsor.maxGasPrice"),
      payIn: Number(payIn) as 0 | 1,
      deadline: uint(s.deadline, "sponsor.deadline", U64),
      signature: hex(s.signature, "sponsor.signature", undefined, 256),
    };
    req.sponsor = sponsor;
  }

  if (b.sink !== undefined) {
    const k = obj(b.sink, "sink");
    strict(k, ["address", "params"], "sink");
    req.sink = { address: addr(k.address, "sink.address"), params: hex(k.params, "sink.params", undefined, 1024) };
  }
  return req;
}
