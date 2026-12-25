/**
 * Dual finish for stealth withdrawals and sweeps (z0r0z/tacit pattern 3, C-221).
 *
 * A row can be finished two ways: through the private relayer (POST /relay on eph-relay) or by the user's own
 * wallet. The own-wallet path stays offered whenever the relay is unavailable, times out, refuses the request, or
 * its tx is later found dropped or reverted.
 *
 * Phantom pending rule: a row leaves `seen` only when a real tx hash exists for it. A relay attempt that ends
 * without a tx hash (network error, timeout, 4xx, 5xx, transient answer, dry run) never touches the status line,
 * so it cannot leave a pending row behind and the forward-only rule never needs a step back. While an attempt is in
 * flight it is tracked here (`attempting`), not as a row state.
 *
 * Persistence: `snapshot()` holds the seen and claimed rows (public data only: ids, kinds, tx hashes, finish path).
 * `saveTo` and `loadFrom` write and read it through any get/set store, for example `window.localStorage`. Loading
 * dedupes by id, so a reload restores the same set without duplicates.
 *
 * This module starts no timer, interval or cron. A request timeout belongs to the caller's `post` function (for
 * example `fetch` with `AbortSignal.timeout`); reconciliation runs on events the caller already has.
 */
import { RANK, TERMINAL, type FlowKind, type FlowState, type RecoveryProbe, type StatusLine } from "./statusLine.js";

export type FinishPath = "relay" | "wallet";
export type RelayAnswer = { status: number; body: { txHash?: string; confirmed?: boolean; pending?: boolean; retryable?: boolean; dryRun?: boolean; error?: string } };
export type NoFinishReason = "unavailable" | "timeout" | "rejected" | "transient" | "retryable" | "dry_run" | "wallet_rejected" | "reverted" | "busy" | "terminal" | "pending";

export type FinishResult =
  | { ok: true; via: FinishPath; state: FlowState; txHash: string }
  | { ok: false; via: FinishPath; reason: NoFinishReason; offered: FinishOptions };

export type FinishOptions = { relay: boolean; wallet: boolean; relayHealthy: boolean | null };

export type SeenRow = { id: string; kind: FlowKind; txHashes: string[] };
export type ClaimedRow = { id: string; kind: FlowKind; txHash: string | null; via: FinishPath | null };
export type Snapshot = { v: 1; seen: SeenRow[]; claimed: ClaimedRow[] };

export type SnapshotStore = {
  get(key: string): string | null | undefined | Promise<string | null | undefined>;
  set(key: string, value: string): void | Promise<void>;
};

export type DualFinishHooks = {
  /** Called once per row when it reaches `done`. Wire it to the page's persistent claimed set. */
  onClaimed?(row: ClaimedRow): void;
};

const TRANSIENT: ReadonlySet<number> = new Set([409, 425, 429, 503]);
const isTimeout = (e: unknown): boolean => {
  const n = (e as { name?: string } | null)?.name;
  return n === "TimeoutError" || n === "AbortError" || (e as { code?: string } | null)?.code === "ETIMEDOUT";
};

export class DualFinish {
  private inFlight = new Set<string>();
  private viaOfTx = new Map<string, FinishPath>();
  private claimedIds = new Set<string>();
  /** Last thing learned about the relay: true (answered with a tx), false (unreachable or 5xx), null (unknown). */
  relayHealthy: boolean | null = null;

  constructor(readonly line: StatusLine, private readonly hooks: DualFinishHooks = {}) {}

  /** Starts a row at `seen`. A second track of the same id changes nothing. */
  track(kind: FlowKind, id: string, at: number): boolean {
    return this.line.begin(kind, id, at, "direct");
  }

  attempting(id: string): boolean {
    return this.inFlight.has(id);
  }

  /** The row can be finished now: not terminal, no attempt in flight, and either untouched or flagged retryable. */
  private finishable(id: string): boolean {
    const e = this.line.get(id);
    if (!e || TERMINAL.has(e.state) || this.inFlight.has(id)) return false;
    return e.state === "seen" || (e.state === "stuck" && e.retryable);
  }

  options(id: string): FinishOptions {
    const f = this.finishable(id);
    return { relay: f, wallet: f, relayHealthy: this.relayHealthy };
  }

  /** Rows past `seen` that are not terminal. */
  pending(): string[] {
    return this.line.entries().filter((e) => RANK[e.state] > RANK.seen && !TERMINAL.has(e.state)).map((e) => e.id);
  }

  /** Pending rows with no tx behind them. The invariant of this module is that this list is always empty. */
  phantoms(): string[] {
    return this.pending().filter((id) => (this.line.get(id)?.txHashes.length ?? 0) === 0);
  }

  private refuse(id: string, via: FinishPath): FinishResult {
    const e = this.line.get(id);
    if (!e) throw new Error(`unknown row ${id}`);
    const reason: NoFinishReason = TERMINAL.has(e.state) ? "terminal" : this.inFlight.has(id) ? "busy" : "pending";
    return { ok: false, via, reason, offered: this.options(id) };
  }

  private noFinish(id: string, via: FinishPath, reason: NoFinishReason): FinishResult {
    return { ok: false, via, reason, offered: this.options(id) };
  }

  private finished(id: string, txHash: string | null, at: number, source: "answer" | "recover" | "direct"): void {
    if (txHash !== null) this.line.advance(id, "included", at, source, txHash);
    this.line.advance(id, "done", at, source);
    this.claim(id, txHash);
  }

  private claim(id: string, txHash: string | null): void {
    const e = this.line.get(id);
    if (!e || e.state !== "done" || this.claimedIds.has(id)) return;
    this.claimedIds.add(id);
    this.hooks.onClaimed?.({ id, kind: e.kind, txHash, via: txHash === null ? null : (this.viaOfTx.get(txHash) ?? null) });
  }

  /** Finish through the private relayer. `post` sends the signed request; its timeout is the caller's. */
  async viaRelay(id: string, at: number, post: () => Promise<RelayAnswer>): Promise<FinishResult> {
    if (!this.finishable(id)) return this.refuse(id, "relay");
    this.inFlight.add(id);
    let res: RelayAnswer;
    try {
      res = await post();
    } catch (e) {
      // Clear the attempt before computing what is offered, so the fallback shows at once.
      this.inFlight.delete(id);
      this.relayHealthy = false;
      return this.noFinish(id, "relay", isTimeout(e) ? "timeout" : "unavailable");
    }
    this.inFlight.delete(id);
    const tx = res.body.txHash;
    if (!tx) {
      // No tx exists: the row is left exactly as it was, so there is nothing pending to undo.
      if (res.status === 200 && res.body.dryRun) return this.noFinish(id, "relay", "dry_run");
      if (TRANSIENT.has(res.status)) return this.noFinish(id, "relay", "transient");
      if (res.status === 502 && res.body.retryable) return this.noFinish(id, "relay", "retryable");
      if (res.status >= 500) {
        this.relayHealthy = false;
        return this.noFinish(id, "relay", "unavailable");
      }
      return this.noFinish(id, "relay", "rejected");
    }
    this.relayHealthy = true;
    this.viaOfTx.set(tx, "relay");
    this.line.submitted(id, tx, at, "answer");
    if (res.status === 200 && res.body.confirmed) this.finished(id, tx, at, "answer");
    else if (res.status !== 200) this.line.onReceiptTimeout(id, at);
    // A tx exists but is not confirmed: the row waits; `reconcile` on the next block decides done or retryable.
    return { ok: true, via: "relay", state: this.line.get(id)!.state, txHash: tx };
  }

  /**
   * Finish from the user's own wallet. `send` asks the wallet to sign and send, and returns the tx hash; a refusal
   * (user rejected, wallet locked) throws and leaves the row as it was. `receipt`, when given, waits for the outcome.
   */
  async viaWallet(id: string, at: number, send: () => Promise<string>, receipt?: (hash: string) => Promise<"success" | "reverted" | "pending">): Promise<FinishResult> {
    if (!this.finishable(id)) return this.refuse(id, "wallet");
    this.inFlight.add(id);
    let tx: string;
    try {
      tx = await send();
    } catch {
      this.inFlight.delete(id);
      return this.noFinish(id, "wallet", "wallet_rejected");
    }
    this.viaOfTx.set(tx, "wallet");
    this.line.submitted(id, tx, at, "direct");
    let r: "success" | "reverted" | "pending" = "pending";
    try {
      if (receipt) r = await receipt(tx);
    } catch {
      r = "pending";
    }
    this.inFlight.delete(id);
    if (r === "success") this.finished(id, tx, at, "direct");
    if (r === "reverted") {
      this.line.markRetryable(id, at, "direct", "reverted");
      return this.noFinish(id, "wallet", "reverted");
    }
    return { ok: true, via: "wallet", state: this.line.get(id)!.state, txHash: tx };
  }

  /**
   * Run on an event the caller already has (a new block, a status read). Rows with a tx go through the status line's
   * recovery (done, pending or retryable). Rows still at `seen` that the chain shows executed (for example a relay
   * that sent its tx after the client gave up waiting) move to done.
   */
  async reconcile(at: number, probe: RecoveryProbe): Promise<void> {
    for (const r of await this.line.recover(at, probe)) {
      if (r.action === "done") {
        const e = this.line.get(r.id)!;
        this.claim(r.id, e.txHashes[e.txHashes.length - 1] ?? null);
      }
    }
    for (const e of this.line.entries()) {
      if (e.state !== "seen" || this.inFlight.has(e.id)) continue;
      if (await probe.executed(e.id)) this.finished(e.id, null, at, "recover");
    }
  }

  // ------------------------------------------------------------------ persistence

  snapshot(): Snapshot {
    const seen: SeenRow[] = [];
    const claimed: ClaimedRow[] = [];
    for (const e of this.line.entries()) {
      if (e.state === "done") {
        const tx = e.txHashes[e.txHashes.length - 1] ?? null;
        claimed.push({ id: e.id, kind: e.kind, txHash: tx, via: tx === null ? null : (this.viaOfTx.get(tx) ?? null) });
      } else if (e.state !== "failed") {
        seen.push({ id: e.id, kind: e.kind, txHashes: [...e.txHashes] });
      }
    }
    return { v: 1, seen, claimed };
  }

  /**
   * Restores a snapshot into the status line. Claimed rows go straight to done; seen rows start at `seen`, and a row
   * that already had a tx is put back at `submitted` with its hashes so `reconcile` can finish it. Ids already on the
   * line, and duplicates in the snapshot, are skipped (claimed wins over seen).
   */
  restore(s: Snapshot, at: number): void {
    for (const c of s.claimed) {
      if (!this.line.begin(c.kind, c.id, at, "direct")) continue;
      if (c.txHash !== null) {
        if (c.via !== null) this.viaOfTx.set(c.txHash, c.via);
        this.line.submitted(c.id, c.txHash, at, "direct");
        this.line.advance(c.id, "included", at, "direct", "restored");
      }
      this.line.advance(c.id, "done", at, "direct", "restored");
      this.claimedIds.add(c.id);
    }
    for (const r of s.seen) {
      if (!this.line.begin(r.kind, r.id, at, "direct")) continue;
      for (const h of r.txHashes) this.line.submitted(r.id, h, at, "direct");
    }
  }

  async saveTo(store: SnapshotStore, key: string): Promise<void> {
    await store.set(key, JSON.stringify(this.snapshot()));
  }

  async loadFrom(store: SnapshotStore, key: string, at: number): Promise<void> {
    const raw = await store.get(key);
    if (raw == null) return;
    const s = JSON.parse(raw) as Snapshot;
    if (s?.v !== 1 || !Array.isArray(s.seen) || !Array.isArray(s.claimed)) return;
    this.restore(s, at);
  }
}
