/**
 * Hardened JSON-RPC gateway with primary node, fast-evict for stalled/429 endpoints,
 * hedged racing fallback, and strict chainId validation (modeled on z0r0z/tacit 6cc793b, a68eb85).
 */
import { custom, type CustomTransport } from "viem";

export class ChainIdMismatchError extends Error {
  constructor(
    public readonly endpoint: string,
    public readonly expectedChainId: bigint,
    public readonly actualChainId: bigint,
  ) {
    super(
      `RPC endpoint ${endpoint} returned chainId ${actualChainId.toString()} (expected ${expectedChainId.toString()})`,
    );
    this.name = "ChainIdMismatchError";
  }
}

export class RpcGatewayError extends Error {
  constructor(
    public readonly method: string,
    public readonly attempts: ReadonlyArray<{ endpoint: string; error: string }>,
  ) {
    const summary = attempts.map((a) => `${a.endpoint}: ${a.error}`).join("; ");
    super(`RPC gateway failed for ${method} across ${attempts.length} endpoint(s): ${summary}`);
    this.name = "RpcGatewayError";
  }
}

class JsonRpcExecutionError extends Error {
  constructor(
    public readonly code: number,
    message: string,
    public readonly data?: unknown,
  ) {
    super(message);
    this.name = "JsonRpcExecutionError";
  }
}

export type RpcGatewayOptions = {
  /** Ordered RPC URLs: index 0 is the primary node; subsequent entries are fallbacks. */
  endpoints: readonly string[];
  /** Strict expected chainId; any endpoint reporting a different chainId is rejected and evicted. */
  expectedChainId: number | bigint;
  /** Per-node timeout for standard (non-log) calls in ms. Default 2500. */
  quickTimeoutMs?: number;
  /** Per-node timeout for eth_getLogs in ms. Default 8000. */
  logTimeoutMs?: number;
  /** Overall budget for standard calls across nodes in ms. Default 4000. */
  budgetMs?: number;
  /** Delay before racing fallback endpoints while primary is still pending, ms. Default 350. */
  hedgeDelayMs?: number;
  /** Eviction rest period for stalled/429/5xx endpoints in ms. Default 30_000. */
  restMs?: number;
  /** Eviction quarantine period for wrong-chainId endpoints in ms. Default 300_000. */
  wrongChainRestMs?: number;
  /** Optional custom fetch implementation (useful for tests). */
  fetchImpl?: typeof fetch;
  /** Optional clock for deterministic testing. */
  now?: () => number;
};

const QUOTA_OR_RATE_LIMIT_RE =
  /usage limit|rate.?limit|too many requests|quota|current plan|limit exceeded|cu exceeded/i;

function isExecutionRevert(code: number | undefined, message: string): boolean {
  return code === 3 || /revert/i.test(message);
}

function isQuotaOrRateLimitRpcError(code: number | undefined, message: string): boolean {
  if (isExecutionRevert(code, message)) return false;
  return code === -32005 || code === 429 || QUOTA_OR_RATE_LIMIT_RE.test(message);
}

function isEvictableHttpStatus(status: number): boolean {
  return status === 401 || status === 403 || status === 429 || status >= 500;
}

function parseChainId(raw: unknown, endpoint: string): bigint {
  if (typeof raw === "number" && Number.isInteger(raw) && raw >= 0) return BigInt(raw);
  if (typeof raw === "bigint" && raw >= 0n) return raw;
  if (typeof raw === "string" && /^0x[0-9a-fA-F]+$/u.test(raw)) return BigInt(raw);
  throw new Error(`Invalid eth_chainId response from ${endpoint}: ${String(raw)}`);
}

function abortAfter(ms: number, parent?: AbortSignal): { signal: AbortSignal; cleanup: () => void } {
  const ctrl = new AbortController();
  const onParentAbort = () => ctrl.abort(parent?.reason);
  if (parent) {
    if (parent.aborted) {
      ctrl.abort(parent.reason);
      return { signal: ctrl.signal, cleanup: () => undefined };
    }
    parent.addEventListener("abort", onParentAbort, { once: true });
  }
  // Keep the timeout referenced while the request is in flight. A detached timer
  // does not keep the event loop alive, so Node 22's test runner cancels a pending
  // request with "Promise resolution is still pending but the event loop has already resolved".
  // cleanup() clears the timer when the request settles, so no handle is left behind.
  const timer = setTimeout(() => ctrl.abort(new Error(`RPC timeout after ${ms}ms`)), Math.max(1, ms));
  return {
    signal: ctrl.signal,
    cleanup: () => {
      clearTimeout(timer);
      parent?.removeEventListener("abort", onParentAbort);
    },
  };
}

export class RpcGateway {
  readonly endpoints: readonly string[];
  readonly expectedChainId: bigint;
  private readonly quickTimeoutMs: number;
  private readonly logTimeoutMs: number;
  private readonly budgetMs: number;
  private readonly hedgeDelayMs: number;
  private readonly restMs: number;
  private readonly wrongChainRestMs: number;
  private readonly fetchImpl: typeof fetch;
  private readonly now: () => number;

  /** endpoint -> unix ms until which the endpoint is evicted/resting */
  private readonly resting = new Map<string, number>();
  /** endpoints that have passed eth_chainId verification since their last eviction */
  private readonly verifiedChain = new Set<string>();
  /** endpoints quarantined specifically for returning wrong chainId */
  private readonly wrongChain = new Map<string, ChainIdMismatchError>();
  private nextId = 1;

  constructor(opts: RpcGatewayOptions) {
    if (!opts.endpoints || opts.endpoints.length === 0) {
      throw new Error("RpcGateway requires at least one endpoint");
    }
    this.endpoints = [...opts.endpoints];
    this.expectedChainId = BigInt(opts.expectedChainId);
    this.quickTimeoutMs = opts.quickTimeoutMs ?? 2500;
    this.logTimeoutMs = opts.logTimeoutMs ?? 8000;
    this.budgetMs = opts.budgetMs ?? 4000;
    this.hedgeDelayMs = opts.hedgeDelayMs ?? 350;
    this.restMs = opts.restMs ?? 30_000;
    this.wrongChainRestMs = opts.wrongChainRestMs ?? 300_000;
    this.fetchImpl = opts.fetchImpl ?? globalThis.fetch.bind(globalThis);
    this.now = opts.now ?? Date.now;
  }

  /** Snapshot of currently evicted endpoints and their rest-until timestamps. */
  evictedEndpoints(): Map<string, number> {
    const t = this.now();
    const out = new Map<string, number>();
    for (const [u, until] of this.resting) {
      if (until > t) out.set(u, until);
    }
    return out;
  }

  private isResting(url: string): boolean {
    const until = this.resting.get(url);
    if (until === undefined) return false;
    if (until <= this.now()) {
      this.resting.delete(url);
      this.wrongChain.delete(url);
      this.verifiedChain.delete(url);
      return false;
    }
    return true;
  }

  private evict(url: string, durationMs: number, method: string, mismatch?: ChainIdMismatchError): void {
    // Do not evict on eth_getLogs range/history errors unless it's a chainId mismatch.
    if (method === "eth_getLogs" && !mismatch) return;
    this.resting.set(url, this.now() + durationMs);
    this.verifiedChain.delete(url);
    if (mismatch) this.wrongChain.set(url, mismatch);
  }

  private async rawRpc(url: string, method: string, params: unknown[], timeoutMs: number, parentSignal?: AbortSignal): Promise<unknown> {
    const { signal, cleanup } = abortAfter(timeoutMs, parentSignal);
    try {
      const res = await this.fetchImpl(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: this.nextId++, method, params }),
        signal,
      });
      if (!res.ok) {
        if (isEvictableHttpStatus(res.status)) {
          this.evict(url, this.restMs, method);
        }
        throw new Error(`HTTP ${res.status}`);
      }
      const body = (await res.json()) as {
        result?: unknown;
        error?: { code?: number; message?: string; data?: unknown };
      };
      if (body.error) {
        const code = body.error.code ?? -32000;
        const msg = body.error.message ?? "RPC error";
        if (isExecutionRevert(code, msg)) {
          throw new JsonRpcExecutionError(code, msg, body.error.data);
        }
        if (isQuotaOrRateLimitRpcError(code, msg)) {
          this.evict(url, this.restMs, method);
          throw new Error(`RPC ${code}: ${msg}`);
        }
        // Other JSON-RPC errors (invalid params, method not found) are node answers on non-log calls
        if (method !== "eth_getLogs") {
          throw new JsonRpcExecutionError(code, msg, body.error.data);
        }
        throw new Error(`RPC ${code}: ${msg}`);
      }
      if (!("result" in body)) {
        this.evict(url, this.restMs, method);
        throw new Error("Malformed JSON-RPC response: missing result");
      }
      return body.result;
    } catch (err) {
      if (err instanceof JsonRpcExecutionError || err instanceof ChainIdMismatchError) throw err;
      // Network error or timeout: evict immediately (unless aborted because another raced node won)
      if (!parentSignal?.aborted) {
        this.evict(url, this.restMs, method);
      }
      throw err;
    } finally {
      cleanup();
    }
  }

  private async ensureChainId(url: string, timeoutMs: number, parentSignal?: AbortSignal): Promise<void> {
    if (this.verifiedChain.has(url)) return;
    const raw = await this.rawRpc(url, "eth_chainId", [], timeoutMs, parentSignal);
    const actual = parseChainId(raw, url);
    if (actual !== this.expectedChainId) {
      const err = new ChainIdMismatchError(url, this.expectedChainId, actual);
      this.evict(url, this.wrongChainRestMs, "eth_chainId", err);
      throw err;
    }
    this.verifiedChain.add(url);
  }

  private async callEndpoint<T>(url: string, method: string, params: unknown[], timeoutMs: number, parentSignal?: AbortSignal): Promise<T> {
    if (method === "eth_chainId") {
      const raw = await this.rawRpc(url, "eth_chainId", params, timeoutMs, parentSignal);
      const actual = parseChainId(raw, url);
      if (actual !== this.expectedChainId) {
        const err = new ChainIdMismatchError(url, this.expectedChainId, actual);
        this.evict(url, this.wrongChainRestMs, "eth_chainId", err);
        throw err;
      }
      this.verifiedChain.add(url);
      return raw as T;
    }
    await this.ensureChainId(url, timeoutMs, parentSignal);
    return (await this.rawRpc(url, method, params, timeoutMs, parentSignal)) as T;
  }

  /**
   * Execute a JSON-RPC request:
   * - Prefers healthy primary endpoint; fast-evicts stalled, 429, 5xx, or wrong-chainId endpoints.
   * - Races fallback endpoints if primary does not respond within hedgeDelayMs or fails immediately.
   * - Never evicts a healthy node on a genuine execution revert.
   */
  async request<T = unknown>(method: string, params: unknown[] = []): Promise<T> {
    const start = this.now();
    const isLog = method === "eth_getLogs";
    const healthy = this.endpoints.filter((u) => !this.isResting(u));
    const restingNonChain = this.endpoints.filter((u) => this.isResting(u) && !this.wrongChain.has(u));
    const ordered = healthy.length > 0 ? [...healthy, ...restingNonChain] : [...this.endpoints];

    const remainingTimeout = (): number => {
      if (isLog) return this.logTimeoutMs;
      const elapsed = this.now() - start;
      const left = this.budgetMs - elapsed;
      return Math.max(0, Math.min(this.quickTimeoutMs, left));
    };

    const attempts: Array<{ endpoint: string; error: string }> = [];
    let lastChainMismatch: ChainIdMismatchError | null = null;

    // Hedged racing path when we have >= 2 healthy endpoints and it's not a log scan:
    // Start primary immediately; if it fails fast or stalls past hedgeDelayMs, race fallbacks.
    if (!isLog && healthy.length >= 2) {
      const winner = await this.raceEndpoints<T>(healthy, method, params, remainingTimeout, attempts, (m) => {
        lastChainMismatch = m;
      });
      if (winner.ok) return winner.value;
      if (winner.executionError) throw winner.executionError;
      // Fall through to any resting endpoints if budget remains
      for (const url of restingNonChain) {
        const wait = remainingTimeout();
        if (wait <= 0) break;
        try {
          return await this.callEndpoint<T>(url, method, params, wait);
        } catch (err) {
          if (err instanceof JsonRpcExecutionError) throw err;
          if (err instanceof ChainIdMismatchError) lastChainMismatch = err;
          attempts.push({ endpoint: url, error: (err as Error).message });
        }
      }
      if (lastChainMismatch && attempts.every((a) => a.error.includes("chainId"))) {
        throw lastChainMismatch;
      }
      throw new RpcGatewayError(method, attempts);
    }

    // Sequential failover path (1 healthy endpoint, eth_getLogs, or all resting)
    for (const url of ordered) {
      const wait = remainingTimeout();
      if (wait <= 0) break;
      try {
        return await this.callEndpoint<T>(url, method, params, wait);
      } catch (err) {
        if (err instanceof JsonRpcExecutionError) throw err;
        if (err instanceof ChainIdMismatchError) lastChainMismatch = err;
        attempts.push({ endpoint: url, error: (err as Error).message });
      }
    }

    if (lastChainMismatch && attempts.every((a) => a.error.includes("chainId"))) {
      throw lastChainMismatch;
    }
    throw new RpcGatewayError(method, attempts);
  }

  private raceEndpoints<T>(
    urls: readonly string[],
    method: string,
    params: unknown[],
    remainingTimeout: () => number,
    attempts: Array<{ endpoint: string; error: string }>,
    onMismatch: (err: ChainIdMismatchError) => void,
  ): Promise<{ ok: true; value: T } | { ok: false; executionError?: JsonRpcExecutionError }> {
    return new Promise((resolve) => {
      const raceCtrl = new AbortController();
      let settled = false;
      let launched = 0;
      let failed = 0;
      let fallbacksStarted = false;
      let hedgeTimer: ReturnType<typeof setTimeout> | undefined;

      const finish = (res: { ok: true; value: T } | { ok: false; executionError?: JsonRpcExecutionError }) => {
        if (settled) return;
        settled = true;
        if (hedgeTimer) clearTimeout(hedgeTimer);
        raceCtrl.abort(new Error("race settled"));
        resolve(res);
      };

      const launch = (url: string) => {
        launched++;
        const wait = remainingTimeout();
        if (wait <= 0) {
          failed++;
          attempts.push({ endpoint: url, error: "budget exhausted" });
          if (fallbacksStarted && failed >= launched) finish({ ok: false });
          return;
        }
        this.callEndpoint<T>(url, method, params, wait, raceCtrl.signal).then(
          (value) => finish({ ok: true, value }),
          (err: unknown) => {
            if (settled) return;
            if (err instanceof JsonRpcExecutionError) {
              finish({ ok: false, executionError: err });
              return;
            }
            if (err instanceof ChainIdMismatchError) onMismatch(err);
            attempts.push({ endpoint: url, error: (err as Error).message });
            failed++;
            if (!fallbacksStarted) {
              startFallbacks();
            }
            if (fallbacksStarted && failed >= launched) {
              finish({ ok: false });
            }
          },
        );
      };

      const startFallbacks = () => {
        if (fallbacksStarted || settled) return;
        fallbacksStarted = true;
        if (hedgeTimer) {
          clearTimeout(hedgeTimer);
          hedgeTimer = undefined;
        }
        for (let i = 1; i < urls.length; i++) {
          launch(urls[i]!);
        }
      };

      // Launch primary first
      launch(urls[0]!);
      // Hedge: if primary hasn't answered within hedgeDelayMs, race fallbacks concurrently
      // Referenced while the hedge is pending; finish() and startFallbacks() clear it.
      hedgeTimer = setTimeout(startFallbacks, Math.max(1, this.hedgeDelayMs));
    });
  }

  /** Creates a viem-compatible custom transport backed by this RpcGateway. */
  viemTransport(): CustomTransport {
    return custom({
      request: async ({ method, params }) => this.request(method, Array.isArray(params) ? params : []),
    });
  }
}

export function createRpcGateway(opts: RpcGatewayOptions): RpcGateway {
  return new RpcGateway(opts);
}
