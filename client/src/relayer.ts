import {
  type Account,
  decodeEventLog,
  type Address,
  type Chain,
  encodeAbiParameters,
  encodeFunctionData,
  keccak256,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
  type SignedAuthorization,
  TransactionNotFoundError,
} from "viem";
import { artifact } from "./abi.js";
import { Mode, NO_SPONSOR, receiptTypes, type Pull, type Receipt, type Sponsor, type Withdrawal } from "./types.js";
import { withdrawalDigest } from "./wallet.js";
import { requireRpcCode } from "./rpcGuard.js";
import { classifySignerCode, ecrecoverAllowed, RestrictedSignerError } from "./signerClass.js";

const FWD = artifact("StealthForwarder.sol").abi;
const REG = artifact("RelayerRegistry.sol").abi;
const TANK = artifact("GasTank.sol").abi;

export type RelayRequest = {
  withdrawal: Withdrawal;
  stealthSig: Hex;
  pull: Pull;
  authorization?: SignedAuthorization; // only for Mode.DELEGATE when the stealth address is not delegated yet
  sponsor?: Sponsor;
  /** Set for a withdrawal into a sink (for example a Privacy Pools deposit, see pool.ts). Uses withdrawToSink. */
  sink?: { address: Address; params: Hex };
};

/**
 * HIGH-01: the commitment the registry stores in Receipt.pullHash, keccak256(abi.encode(stealthSig, pull)).
 * Pull has a dynamic member (permit2Signature), so the struct is encoded as a dynamic tuple, exactly as
 * Solidity abi.encode does for (bytes, StealthForwarder.Pull).
 */
export const PULL_TUPLE = {
  type: "tuple",
  components: [
    { name: "mode", type: "uint8" },
    { name: "permitDeadline", type: "uint256" },
    { name: "v", type: "uint8" },
    { name: "r", type: "bytes32" },
    { name: "s", type: "bytes32" },
    { name: "permit2Nonce", type: "uint256" },
    { name: "permit2Deadline", type: "uint256" },
    { name: "permit2Signature", type: "bytes" },
  ],
} as const;

export function pullHashOf(stealthSig: Hex, pull: Pull): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "bytes" }, PULL_TUPLE],
      [
        stealthSig,
        {
          mode: pull.mode,
          permitDeadline: pull.permitDeadline,
          v: pull.v,
          r: pull.r,
          s: pull.s,
          permit2Nonce: pull.permit2Nonce,
          permit2Deadline: pull.permit2Deadline,
          permit2Signature: pull.permit2Signature,
        },
      ],
    ),
  );
}

export function call(req: RelayRequest, fee: bigint) {
  const base = [req.withdrawal, req.stealthSig, req.pull, fee, req.sponsor ?? NO_SPONSOR] as const;
  return req.sink
    ? { functionName: "withdrawToSink", args: [...base, req.sink.address, req.sink.params] }
    : { functionName: "withdraw", args: [...base] };
}

const withHeadroom = (gas: bigint) => (gas * 12n) / 10n;

export type RelayerConfig = {
  forwarder: Address;
  registry: Address;
  tank: Address;
  /** Smallest fee, in bps of the amount, this relayer accepts for unsponsored withdrawals. */
  minFeeBps: bigint;
  /** Seconds between accepting a request and the relayBy in the signed Receipt. */
  receiptWindow: bigint;
  /** Do not keep request logs. The client never writes requests to disk. */
  keepLogs: false;
};

/** Explicit nonce and fees for one tx. Used to replace a tx of ours that is stuck in the mempool. */
export type TxSlot = { nonce: number; maxFeePerGas: bigint; maxPriorityFeePerGas: bigint };

/**
 * Minimal relayer. It validates a request, simulates it, signs a Receipt, and submits it from its own
 * address, paying the gas. It only ever sees what is in the request (stealth address, token, amount,
 * recipient, fee cap) and the network address the request came from. Run it behind Tor or OHTTP to drop
 * the latter. It never holds user funds: tokens move from the stealth address straight to the recipient.
 */
export class Relayer {
  constructor(
    readonly pub: PublicClient,
    readonly wallet: WalletClient<Transport, Chain, Account>,
    readonly cfg: RelayerConfig,
  ) {}

  get address(): Address {
    return this.wallet.account.address;
  }

  digest(w: Withdrawal): Hex {
    return withdrawalDigest(this.wallet.chain.id, this.cfg.forwarder, w);
  }

  /** Fee this relayer will charge: its floor, never above the user's signed cap. */
  quoteFee(w: Withdrawal): bigint {
    const fee = (w.amount * this.cfg.minFeeBps) / 10_000n;
    if (fee > w.maxFee) throw new Error(`maxFee ${w.maxFee} below this relayer's floor ${fee}`);
    return fee;
  }

  /**
   * Fee for answering an on-chain challenge: the floor, or the signed maxFee when that is lower. The registry accepts
   * a challenge on the on-chain policy's minFeeBps, which can be below this process' minFeeBps. Refusing to relay then
   * would let the challenge window end and cost a slash, so the relayer takes the smaller fee instead of throwing.
   */
  challengeFee(w: Withdrawal): bigint {
    const fee = (w.amount * this.cfg.minFeeBps) / 10_000n;
    return fee < w.maxFee ? fee : w.maxFee;
  }

  async validate(req: RelayRequest, nowSec: bigint): Promise<{ fee: bigint; gas: bigint }> {
    const w = req.withdrawal;
    if (nowSec > w.deadline) throw new Error("expired");
    const sponsored = !!req.sponsor && req.sponsor.integrator !== NO_SPONSOR.integrator;
    // EPH backed vouchers (payIn 1) pay at the rate locked at purchase. A relayer may decline them here.
    const fee = sponsored ? 0n : this.quoteFee(w);
    // EIP-8151: a stealth account with contract code or an ECDSA-disabled delegation (0xef0101) cannot be verified by
    // ecrecover on a chain that activated it. Before activation the simulation still succeeds, so only a failed
    // simulation is turned into the clear error. The gas figure always comes from the simulation, never a constant.
    const cls = classifySignerCode(requireRpcCode(await this.pub.getCode({ address: w.stealth }), "eth_getCode"));
    let est: { gas: bigint; maxFeePerGas: bigint };
    try {
      est = await this.measure(req, fee);
    } catch (e) {
      if (!ecrecoverAllowed(cls)) throw new RestrictedSignerError(w.stealth, cls);
      throw e;
    }
    // GasTank.settle pays at most sponsor.maxChargeWei and does not revert when the metered cost is higher, so the
    // simulation cannot catch a cap below our cost. A relayer with a fee floor never works for free: check it here.
    if (sponsored && this.cfg.minFeeBps > 0n) {
      const cost = est.gas * est.maxFeePerGas;
      if (req.sponsor!.maxChargeWei < cost) throw new Error(`sponsor.maxChargeWei ${req.sponsor!.maxChargeWei} below the relay cost ${cost}`);
    }
    return { fee, gas: withHeadroom(est.gas) };
  }

  /**
   * Estimate with a real fee: a zero gas price makes the tank's metering write nothing, so a
   * zero-price estimate is too low for sponsored withdrawals. Adds 20% headroom.
   */
  async estimate(req: RelayRequest, fee: bigint): Promise<bigint> {
    return withHeadroom((await this.measure(req, fee)).gas);
  }

  /** Raw gas estimate, without headroom, and the max fee per gas it was made with. */
  private async measure(req: RelayRequest, fee: bigint, blockTag?: "latest"): Promise<{ gas: bigint; maxFeePerGas: bigint }> {
    const fees = await this.pub.estimateFeesPerGas();
    const gas = await this.pub.estimateContractGas({
      address: this.cfg.forwarder,
      abi: FWD,
      ...call(req, fee),
      account: this.wallet.account,
      authorizationList: req.authorization && req.pull.mode === Mode.DELEGATE ? [req.authorization] : undefined,
      maxFeePerGas: fees.maxFeePerGas,
      maxPriorityFeePerGas: fees.maxPriorityFeePerGas,
      blockTag,
    } as never);
    return { gas, maxFeePerGas: fees.maxFeePerGas };
  }

  /** Plain eth_call of the exact transaction `submit` would send. Throws on revert; nothing is broadcast. */
  async simulate(req: RelayRequest, fee: bigint): Promise<void> {
    const c = call(req, fee);
    await this.pub.call({
      to: this.cfg.forwarder,
      account: this.wallet.account,
      data: encodeFunctionData({ abi: FWD, functionName: c.functionName, args: c.args } as never),
      authorizationList: req.authorization && req.pull.mode === Mode.DELEGATE ? [req.authorization] : undefined,
    } as never);
  }

  /**
   * Signs a Receipt: a promise, backed by the bond, to execute by relayBy.
   * HIGH-01: pullHash commits to the exact (stealthSig, pull) the relayer was given (see pullHashOf), so the
   * relayer can later rebut with proveReceiptUnexecutable if that exact pull stops working. There is no default:
   * a zero pullHash could never be matched by any (stealthSig, pull) and would leave the bond open to slashLate.
   */
  async receipt(w: Withdrawal, nowSec: bigint, pullHash: Hex): Promise<{ receipt: Receipt; signature: Hex }> {
    if (!/^0x[0-9a-fA-F]{64}$/.test(pullHash)) throw new Error("receipt: pullHash must be bytes32");
    const receipt: Receipt = { relayer: this.address, withdrawal: this.digest(w), relayBy: nowSec + this.cfg.receiptWindow, pullHash };
    const signature = await this.wallet.signTypedData({
      domain: { name: "ephemeral RelayerRegistry", version: "1", chainId: this.wallet.chain.id, verifyingContract: this.cfg.registry },
      types: receiptTypes,
      primaryType: "Receipt",
      message: receipt,
    });
    return { receipt, signature };
  }

  /**
   * `slot` pins the nonce and fees (see TxSlot). Without it the wallet picks the next pending nonce and current fees.
   * With it the gas estimate reads mined state only: on the pending state the tx being replaced has already executed.
   */
  async submit(req: RelayRequest, fee: bigint, slot?: TxSlot): Promise<Hex> {
    const w = req.withdrawal;
    if (BigInt(Math.floor(Date.now() / 1000)) < w.notBefore && this.wallet.chain.id !== 31337) {
      throw new Error("notBefore not reached; hold the request");
    }
    const gas = withHeadroom((await this.measure(req, fee, slot && "latest")).gas);
    return this.wallet.writeContract({
      address: this.cfg.forwarder,
      abi: FWD,
      ...call(req, fee),
      gas,
      ...slot,
      authorizationList: req.authorization && req.pull.mode === Mode.DELEGATE ? [req.authorization] : undefined,
    } as never);
  }

  /**
   * V1-REL-01 hardening (pattern from the 0xbow relayer fix, privacy-pools-core PR 142): waitForTransactionReceipt
   * returns reverted receipts normally, so the caller must never treat "mined" as "executed". Returns the receipt
   * status, whether our forwarder emitted Withdrawn for this exact digest, and the token fee that reached us.
   */
  async confirm(txHash: Hex, req: RelayRequest, timeoutMs = 90_000): Promise<{ status: "success" | "reverted"; executed: boolean; feeReceived: bigint }> {
    const rc = await this.pub.waitForTransactionReceipt({ hash: txHash, timeout: timeoutMs });
    return outcomeFromLogs(rc.status, rc.logs, { forwarder: this.cfg.forwarder, digest: this.digest(req.withdrawal), token: req.withdrawal.token, relayer: this.address });
  }

  /** True only when the node says it does not know the transaction. Any other error is thrown, not read as "dropped". */
  async isDropped(txHash: Hex): Promise<boolean> {
    try {
      await this.pub.getTransaction({ hash: txHash });
      return false;
    } catch (e) {
      if (e instanceof TransactionNotFoundError) return true;
      throw e;
    }
  }

  /**
   * RELAY-01: when a challenged or receipted withdrawal fails to execute (stealth drained, pull revoked), post the
   * rebuttal before the window ends so the bond cannot be slashed later. Simulates first: if the registry still
   * sees the withdrawal as executable this throws StillExecutable and nothing is sent; execute it instead.
   * For a challenge, pass the exact stealthSig and pull from the Challenged event.
   */
  async proveUnexecutable(req: RelayRequest): Promise<Hex> {
    const args = [this.address, req.withdrawal, req.stealthSig, req.pull] as const;
    const { request } = await this.pub.simulateContract({
      address: this.cfg.registry,
      abi: REG,
      functionName: "proveUnexecutable",
      args,
      account: this.wallet.account,
    } as never);
    return this.wallet.writeContract(request as never);
  }

  /**
   * HIGH-01: rebut a signed Receipt when the exact (stealthSig, pull) committed in receipt.pullHash can no longer
   * execute (permit nonce bumped, Permit2 cancelled, delegation cleared) even though the stealth balance is intact.
   * Records pullExcusedAt so slashLate cannot grief-slash the bond. Simulates first: StillExecutable means the pull
   * still works (execute it instead), ChallengeMismatch means the request does not match the committed pullHash.
   */
  async proveReceiptUnexecutable(receipt: Receipt, receiptSignature: Hex, req: RelayRequest): Promise<Hex> {
    if (!receipt.pullHash) throw new Error("proveReceiptUnexecutable: receipt has no pullHash");
    const rc = { relayer: receipt.relayer, withdrawal: receipt.withdrawal, relayBy: receipt.relayBy, pullHash: receipt.pullHash };
    const { request } = await this.pub.simulateContract({
      address: this.cfg.registry,
      abi: REG,
      functionName: "proveReceiptUnexecutable",

      args: [rc, receiptSignature, req.withdrawal, req.stealthSig, req.pull],
      account: this.wallet.account,
    } as never);
    return this.wallet.writeContract(request as never);
  }

  async register(eph: Address, bond: bigint, metaHash: Hex) {
    const erc20 = [{ type: "function", name: "approve", stateMutability: "nonpayable", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }] }] as const;
    const h1 = await this.wallet.writeContract({ address: eph, abi: erc20, functionName: "approve", args: [this.cfg.registry, bond] } as never);
    await this.pub.waitForTransactionReceipt({ hash: h1 });
    // Public RPCs sit behind load balancers: wait until the node we simulate on also sees the allowance.
    const allowanceAbi = [{ type: "function", name: "allowance", stateMutability: "view", inputs: [{ type: "address" }, { type: "address" }], outputs: [{ type: "uint256" }] }] as const;
    for (let i = 0; i < 15; i++) {
      const a = (await this.pub.readContract({ address: eph, abi: allowanceAbi, functionName: "allowance", args: [this.address, this.cfg.registry] } as never)) as bigint;
      if (a >= bond) break;
      await new Promise((r) => setTimeout(r, 2000));
    }
    const h2 = await this.wallet.writeContract({ address: this.cfg.registry, abi: REG, functionName: "register", args: [bond, this.address, metaHash] } as never);
    return this.pub.waitForTransactionReceipt({ hash: h2 });
  }

  async claimTank() {
    return this.wallet.writeContract({ address: this.cfg.tank, abi: TANK, functionName: "claim", args: [] } as never);
  }
}

const TRANSFER = [{ type: "event", name: "Transfer", inputs: [{ name: "from", type: "address", indexed: true }, { name: "to", type: "address", indexed: true }, { name: "value", type: "uint256", indexed: false }] }] as const;

/** Pure part of Relayer.confirm, exported for tests. */
export function outcomeFromLogs(
  status: "success" | "reverted",
  logs: readonly { address: Address; topics: readonly Hex[]; data: Hex }[],
  want: { forwarder: Address; digest: Hex; token: Address; relayer: Address },
): { status: "success" | "reverted"; executed: boolean; feeReceived: bigint } {
  if (status !== "success") return { status, executed: false, feeReceived: 0n };
  const eq = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();
  let executed = false;
  let feeReceived = 0n;
  for (const l of logs) {
    if (eq(l.address, want.forwarder)) {
      try {
        const ev = decodeEventLog({ abi: FWD, data: l.data, topics: l.topics as [Hex, ...Hex[]] }) as unknown as { eventName: string; args: Record<string, unknown> };
        if (ev.eventName === "Withdrawn" && eq(String(ev.args.withdrawal), want.digest)) executed = true;
      } catch {
        /* other forwarder event */
      }
    } else if (eq(l.address, want.token)) {
      try {
        const ev = decodeEventLog({ abi: TRANSFER, data: l.data, topics: l.topics as [Hex, ...Hex[]] });
        if (ev.eventName === "Transfer" && eq(ev.args.to, want.relayer)) feeReceived += ev.args.value;
      } catch {
        /* not a Transfer */
      }
    }
  }
  return { status, executed, feeReceived };
}
