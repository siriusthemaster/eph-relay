/**
 * Relay server telemetry with two separate channels:
 *
 * - latency: per-stage durations in fixed histogram buckets. A latency event carries a stage name and a number
 *   of milliseconds, nothing else. It never says whether the request succeeded.
 * - outcome: one stable outcome code per /relay request. An outcome event carries the code only, no timing.
 *
 * Neither channel accepts free text. Stage names and outcome codes are closed sets checked at runtime, so a
 * caller that passes a payload, a signature, a stealth address, a tx hash or an error message by mistake gets
 * "unknown" recorded instead. Nothing request-specific (addresses, digests, nonces, signatures, calldata, IPs,
 * error strings) can reach a sink or the snapshot.
 */

/** Stages that get a latency histogram. */
export const STAGES = ["total", "validate", "submit", "confirm"] as const;
export type Stage = (typeof STAGES)[number];

/** Stable outcome codes, one per /relay request. */
export const OUTCOMES = [
  // Answered before any RPC.
  "rate_limited",
  "unauthorized",
  "unsupported_media_type",
  "bad_request",
  "body_too_large",
  "expired",
  "not_before",
  "exclusive_other_relayer",
  "token_not_allowed",
  "max_fee_bps",
  "duplicate",
  "in_flight",
  // Validation and simulation.
  "gas_price_high",
  "gas_cap",
  "fee_above_signed_max",
  "amount_low",
  "fee_above_relayer_cap",
  "validation_failed",
  // Accepted.
  "dry_run",
  "sent",
  "unconfirmed",
  "reverted",
  "not_executed",
  "fee_short",
  "confirmed",
  "submit_failed",
  // Server fault, and anything not in this list.
  "internal_error",
  "unknown",
] as const;
export type Outcome = (typeof OUTCOMES)[number];

/** Upper bounds of the latency buckets, ms. A final +Inf bucket is implied. */
export const BUCKETS_MS = [5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000, 30_000, 60_000, 120_000] as const;

export type TelemetryEvent = { kind: "latency"; stage: Stage; ms: number } | { kind: "outcome"; code: Outcome };

/** Receives sanitised events only. */
export type TelemetrySink = (ev: TelemetryEvent) => void;

export type LatencySnapshot = Record<Stage, { count: number; sumMs: number; buckets: number[] }>;
export type OutcomeSnapshot = Record<Outcome, number>;

const STAGE_SET: ReadonlySet<string> = new Set(STAGES);
const OUTCOME_SET: ReadonlySet<string> = new Set(OUTCOMES);

export const isStage = (s: unknown): s is Stage => typeof s === "string" && STAGE_SET.has(s);
export const isOutcome = (s: unknown): s is Outcome => typeof s === "string" && OUTCOME_SET.has(s);

/** Default sink: one JSON line per event on stderr, sanitised fields only. */
export const stderrSink: TelemetrySink = (ev) => console.error("[relay-telemetry]", JSON.stringify(ev));

export class Telemetry {
  private lat: LatencySnapshot;
  private out: OutcomeSnapshot;

  constructor(
    private readonly sink: TelemetrySink | null = null,
    /** Monotonic clock in ms. */
    readonly clock: () => number = () => performance.now(),
  ) {
    this.lat = Object.fromEntries(STAGES.map((s) => [s, { count: 0, sumMs: 0, buckets: new Array(BUCKETS_MS.length + 1).fill(0) }])) as LatencySnapshot;
    this.out = Object.fromEntries(OUTCOMES.map((o) => [o, 0])) as OutcomeSnapshot;
  }

  /** Record one duration. Unknown stages and non-finite or negative values are dropped. */
  latency(stage: Stage, ms: number): void {
    if (!isStage(stage) || typeof ms !== "number" || !Number.isFinite(ms) || ms < 0) return;
    const ms3 = Math.round(ms * 1000) / 1000;
    const h = this.lat[stage];
    h.count++;
    h.sumMs += ms3;
    let i = BUCKETS_MS.findIndex((b) => ms3 <= b);
    if (i < 0) i = BUCKETS_MS.length;
    h.buckets[i]!++;
    this.emit({ kind: "latency", stage, ms: ms3 });
  }

  /** Time an async stage. The duration is recorded whether fn resolves or throws; the result is not inspected. */
  async time<T>(stage: Stage, fn: () => Promise<T>): Promise<T> {
    const t0 = this.clock();
    try {
      return await fn();
    } finally {
      this.latency(stage, this.clock() - t0);
    }
  }

  /** Record one outcome. Anything outside OUTCOMES is recorded as "unknown". */
  outcome(code: Outcome): void {
    const c: Outcome = isOutcome(code) ? code : "unknown";
    this.out[c]++;
    this.emit({ kind: "outcome", code: c });
  }

  /** Copies of both channels, kept apart. */
  snapshot(): { latency: LatencySnapshot; outcomes: OutcomeSnapshot; buckets: readonly number[] } {
    const latency = Object.fromEntries(STAGES.map((s) => [s, { ...this.lat[s], buckets: [...this.lat[s].buckets] }])) as LatencySnapshot;
    return { latency, outcomes: { ...this.out }, buckets: BUCKETS_MS };
  }

  private emit(ev: TelemetryEvent): void {
    if (!this.sink) return;
    try {
      this.sink(ev);
    } catch {
      /* a broken sink never fails a relay */
    }
  }
}
