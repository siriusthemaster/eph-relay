/**
 * One forward-only status line per relay, withdraw or sweep (the z0r0z/tacit status rule, C-217).
 *
 * Each item (keyed by its withdrawal digest) has exactly one state. States only move forward by rank, so a late,
 * duplicated or reordered event can never move the line back:
 *
 *   seen 0, requested 1, submitted 2, stuck 3, included 4, done 5, failed 5   (done and failed are terminal)
 *
 * `stuck` ranks after `submitted`: an inclusion after a stuck mark still moves forward, while a late `submitted`
 * (for example a retry tx after a dropped one) is refused as a regression. A retry only attaches its tx hash.
 *
 * Stuck detection and stuck-relay recovery run only inside handlers for events that already happen: a new request
 * (`onRequest`), a receipt wait that gave up (`onReceiptTimeout`), a health or status read (`onHealthRead`), one turn
 * of an existing block or watcher loop (`onBlock`), and `recover`, which the caller runs on those same events. The
 * clock is the `at` value the event carries (unix seconds or a block number). This module never reads the wall
 * clock and never starts a timer, interval or cron.
 */

export type FlowKind = "relay" | "withdraw" | "sweep";
export type FlowState = "seen" | "requested" | "submitted" | "stuck" | "included" | "done" | "failed";
export type Verdict = "applied" | "same" | "regression" | "terminal" | "unknown";
export type EventSource = "request" | "receipt_timeout" | "health" | "block" | "recover" | "answer" | "direct";

export const RANK: Readonly<Record<FlowState, number>> = { seen: 0, requested: 1, submitted: 2, stuck: 3, included: 4, done: 5, failed: 5 };
export const TERMINAL: ReadonlySet<FlowState> = new Set(["done", "failed"]);
/** States where the item waits for the chain: these are the ones stuck detection looks at. */
const WAITING: ReadonlySet<FlowState> = new Set(["requested", "submitted"]);

export type Step = { state: FlowState; at: number; source: EventSource; note?: string };

export type Entry = {
  readonly id: string;
  readonly kind: FlowKind;
  state: FlowState;
  /** `at` of the step that entered the current state. */
  since: number;
  /** Every tx hash sent for this item, oldest first (a retry after a dropped tx adds one). */
  txHashes: string[];
  /** Set by `recover` when the last tx is gone and the withdrawal can still execute: the caller may send it again. */
  retryable: boolean;
  history: Step[];
};

/** What `recover` asks the chain. Both reads are plain RPC calls the caller already has. */
export interface RecoveryProbe {
  /** The forwarder executed this withdrawal (StealthForwarder.executedAt(digest) != 0). */
  executed(id: string): Promise<boolean>;
  /** What the node knows about one tx hash. `missing`: no receipt and not in the pool (dropped or replaced). */
  tx(hash: string): Promise<"success" | "reverted" | "pending" | "missing">;
}

export type RecoveryAction = "done" | "pending" | "retryable" | "reverted";
export type Recovery = { id: string; kind: FlowKind; action: RecoveryAction };

export class StatusLine {
  private items = new Map<string, Entry>();

  /** @param stuckAfter a waiting item older than this (same unit as `at`) turns stuck on the next event. */
  constructor(readonly stuckAfter: number) {
    if (!(stuckAfter >= 0)) throw new Error("stuckAfter must be >= 0");
  }

  /** Starts an item at `seen`. A second begin for the same id changes nothing and returns false. */
  begin(kind: FlowKind, id: string, at: number, source: EventSource = "direct"): boolean {
    if (this.items.has(id)) return false;
    this.items.set(id, { id, kind, state: "seen", since: at, txHashes: [], retryable: false, history: [{ state: "seen", at, source }] });
    return true;
  }

  /** Moves an item forward. Lower or equal ranks, and anything after a terminal state, change nothing. */
  advance(id: string, to: FlowState, at: number, source: EventSource = "direct", note?: string): Verdict {
    const e = this.items.get(id);
    if (!e) return "unknown";
    if (TERMINAL.has(e.state)) return e.state === to ? "same" : "terminal";
    if (to === e.state) return "same";
    if (RANK[to] <= RANK[e.state]) return "regression";
    e.state = to;
    e.since = at;
    if (to !== "stuck") e.retryable = false;
    e.history.push(note === undefined ? { state: to, at, source } : { state: to, at, source, note });
    return "applied";
  }

  /**
   * A tx was sent for this item. The first one moves it to `submitted`; a retry after a stuck mark only records its
   * hash (the line does not go back to `submitted`) and clears `retryable`.
   */
  submitted(id: string, txHash: string, at: number, source: EventSource = "direct"): Verdict {
    const e = this.items.get(id);
    if (!e) return "unknown";
    if (!TERMINAL.has(e.state) && !e.txHashes.includes(txHash)) e.txHashes.push(txHash);
    const v = this.advance(id, "submitted", at, source, txHash);
    if (v === "regression" && e.state === "stuck") e.retryable = false;
    return v;
  }

  /**
   * A tx for this item is known to have failed (for example the user's own wallet tx reverted) and the withdrawal or
   * sweep can still be finished: moves the item forward to `stuck` and flags it retryable. Refused after a terminal
   * state, and before any tx exists (a row with no tx is never pending).
   */
  markRetryable(id: string, at: number, source: EventSource = "direct", note?: string): Verdict {
    const e = this.items.get(id);
    if (!e) return "unknown";
    if (TERMINAL.has(e.state)) return "terminal";
    if (e.txHashes.length === 0) return "regression";
    const v = this.advance(id, "stuck", at, source, note);
    if (e.state === "stuck") e.retryable = true;
    return v;
  }

  get(id: string): Readonly<Entry> | undefined {
    return this.items.get(id);
  }

  entries(): readonly Readonly<Entry>[] {
    return [...this.items.values()];
  }

  /** Items that wait for the chain (requested, submitted or stuck). */
  waiting(): readonly Readonly<Entry>[] {
    return this.entries().filter((e) => WAITING.has(e.state) || e.state === "stuck");
  }

  /** Count per state. Holds no id, so it is safe to show on a public status endpoint. */
  counts(): Record<FlowState, number> {
    const c: Record<FlowState, number> = { seen: 0, requested: 0, submitted: 0, stuck: 0, included: 0, done: 0, failed: 0 };
    for (const e of this.items.values()) c[e.state]++;
    return c;
  }

  /** One line: `kind:id8 state` per item, in insertion order. */
  line(): string {
    return this.entries().map((e) => `${e.kind}:${e.id.slice(0, 10)} ${e.state}${e.retryable ? " (retryable)" : ""}`).join(" | ");
  }

  // ------------------------------------------------------------------ stuck detection on existing events only

  private sweepStuck(at: number, source: EventSource, force: (e: Entry) => boolean): Entry[] {
    const out: Entry[] = [];
    for (const e of this.items.values()) {
      if (!WAITING.has(e.state)) continue;
      if (force(e) || at - e.since >= this.stuckAfter) {
        if (this.advance(e.id, "stuck", at, source) === "applied") out.push(e);
      }
    }
    return out;
  }

  /** A new request arrived: older waiting items past `stuckAfter` turn stuck. */
  onRequest(at: number): Entry[] {
    return this.sweepStuck(at, "request", () => false);
  }

  /** A receipt wait for `id` gave up: that item is stuck at once; others follow the age rule. */
  onReceiptTimeout(id: string, at: number): Entry[] {
    return this.sweepStuck(at, "receipt_timeout", (e) => e.id === id);
  }

  /** A health or status read. Not ok (RPC down): every waiting item is stuck at once. */
  onHealthRead(ok: boolean, at: number): Entry[] {
    return this.sweepStuck(at, "health", () => !ok);
  }

  /** One turn of an existing block or watcher loop (`at` is its block number or timestamp). */
  onBlock(at: number): Entry[] {
    return this.sweepStuck(at, "block", () => false);
  }

  /**
   * Stuck-relay recovery, run by the caller on one of the events above (never on a timer). For every item that has a
   * tx and is `submitted` or `stuck`, it asks the chain once:
   *   executed on chain                      -> included, then done
   *   last tx still pending                  -> unchanged
   *   last tx missing (dropped), not executed -> stuck and retryable (caller may send again)
   *   last tx mined but reverted, not executed -> stuck and retryable (the withdrawal itself is still open)
   */
  async recover(at: number, probe: RecoveryProbe): Promise<Recovery[]> {
    const out: Recovery[] = [];
    for (const e of [...this.items.values()]) {
      if (!(e.state === "submitted" || e.state === "stuck") || e.txHashes.length === 0) continue;
      const last = e.txHashes[e.txHashes.length - 1]!;
      if (await probe.executed(e.id)) {
        this.advance(e.id, "included", at, "recover", last);
        this.advance(e.id, "done", at, "recover");
        out.push({ id: e.id, kind: e.kind, action: "done" });
        continue;
      }
      const t = await probe.tx(last);
      if (t === "pending" || t === "success") {
        // success without executed cannot happen for our forwarder call; treat it like pending and ask again later.
        out.push({ id: e.id, kind: e.kind, action: "pending" });
        continue;
      }
      this.advance(e.id, "stuck", at, "recover", t);
      if (e.state === "stuck") e.retryable = true;
      out.push({ id: e.id, kind: e.kind, action: t === "missing" ? "retryable" : "reverted" });
    }
    return out;
  }
}

const TRANSIENT: ReadonlySet<number> = new Set([409, 425, 429, 503]);

/**
 * Wallet side: maps one answer of POST /relay onto the wallet's own status line for that withdrawal or sweep.
 * 200 confirmed -> included, done. 200 sent (no confirm) or 202 pending -> submitted (202 also counts as a receipt
 * timeout, so the item is stuck). 502 retryable and transient answers -> unchanged. Any other answer -> failed.
 */
export function applyRelayAnswer(line: StatusLine, id: string, httpStatus: number, body: { txHash?: string; confirmed?: boolean; pending?: boolean; retryable?: boolean; dryRun?: boolean }, at: number): void {
  if (httpStatus === 200 && body.dryRun) return;
  if (body.txHash) line.submitted(id, body.txHash, at, "answer");
  if (httpStatus === 200 && body.confirmed) {
    line.advance(id, "included", at, "answer", body.txHash);
    line.advance(id, "done", at, "answer");
    return;
  }
  if (httpStatus === 200 && body.txHash) return;
  if (httpStatus === 202 && body.pending) {
    line.onReceiptTimeout(id, at);
    return;
  }
  if (httpStatus === 502 && body.retryable) return;
  // Transient answers (duplicate or in flight, notBefore, rate limit, gas price) say nothing about the item itself.
  if (TRANSIENT.has(httpStatus)) return;
  line.advance(id, "failed", at, "answer", String(httpStatus));
}
