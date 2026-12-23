# Relay server telemetry

Source: `client/src/telemetry.ts`, wired into `client/src/server.ts` and `client/scripts/serve.ts`.
Tests: `client/test/telemetry.test.ts`.

## Two channels, kept apart

| Channel | Event shape | Carries | Never carries |
|---|---|---|---|
| latency | `{ kind: "latency", stage, ms }` | one stage name and a duration in ms | success or failure, any request value |
| outcome | `{ kind: "outcome", code }` | one fixed outcome code per `/relay` request | timing, any request value |

Stages: `total`, `validate`, `submit`, `confirm`. Each stage keeps a histogram with bucket upper bounds
5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000, 60000, 120000 ms and a final +Inf bucket.

Outcome codes (28): `rate_limited`, `unauthorized`, `unsupported_media_type`, `bad_request`,
`body_too_large`, `expired`, `not_before`, `exclusive_other_relayer`, `token_not_allowed`, `max_fee_bps`,
`duplicate`, `in_flight`, `gas_price_high`, `gas_cap`, `fee_above_signed_max`, `amount_low`,
`fee_above_relayer_cap`, `validation_failed`, `dry_run`, `sent`, `unconfirmed`, `reverted`, `not_executed`,
`fee_short`, `confirmed`, `submit_failed`, `internal_error`, `unknown`.

## Sanitising rules

- Stage names and outcome codes are closed sets checked at runtime. Any other value is recorded as `unknown`.
- Non-finite or negative durations are dropped.
- A sink that throws is ignored, so telemetry can never fail a request.
- No address, digest, nonce, signature, tx hash, calldata, IP or error text can reach a sink, the snapshot or
  `GET /status`.
- Server log lines do not print tx hashes (a tx hash resolves to the stealth address on chain), error text or
  fee amounts. The 500 path and the failed rebuttal path log only an error class name. HTTP response bodies
  are unchanged.

## Operating it

- `GET /status` shows the snapshot under `telemetry` (per-stage count, sum and buckets, plus per-code counts).
- `scripts/serve.ts` writes one JSON line per event on stderr, prefixed `[relay-telemetry]`.
  `RELAY_TELEMETRY_LOG=0` turns the stderr sink off. The default is `1`.
- Embedders of `RelayServer` get no sink by default and can pass their own `Telemetry(sink)`.

## Leakage tests

`client/test/telemetry.test.ts` has 29 cases: unit tests for buckets, channel separation, sanitising and
sink faults, plus 25 server scenarios that cover every outcome path with stub errors that echo every request
value. Each scenario asserts that none of the stealth, recipient and ERC-20 addresses, stealth and permit
signatures, receipt signature, tx hash, digest, nonce, amount, maxFee or API key appears, in full or as a
12-character prefix, in sink events, the snapshot, `GET /status` or any console output.

Run locally:

```bash
cd client && npm ci && npx tsx --test test/telemetry.test.ts
```
