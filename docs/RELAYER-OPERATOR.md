# Relayer operator guide (Sepolia and local anvil)

This guide explains how to run the relay client as a relayer on Sepolia: the HTTP relay server
(`client/src/server.ts`, entry `client/scripts/serve.ts`), the challenge watcher (`client/src/watcher.ts`,
entry `client/scripts/watch-challenges.ts`), and the one-command Sepolia flow in `script/run-sepolia.sh`.
Every statement below is taken from the code in this repository. Where the code sets a default, the default is
quoted from the file named next to it.

Not covered here: mainnet. This guide gives no mainnet deploy, bonding or run instructions. Both entry scripts
refuse chain id 1 unless `ALLOW_MAINNET=1` is set; do not set it when following this guide.

## 1. Setup

```bash
git submodule update --init --recursive
forge build
cd client && npm ci && npm run typecheck && npm test
```

The client package (`client/package.json`) has these scripts:

| npm script | runs |
|---|---|
| `npm run serve` | `tsx scripts/serve.ts` (HTTP relay server) |
| `npm run watch` | `tsx scripts/watch-challenges.ts` (challenge watcher) |
| `npm test` | `tsx --test test/*.test.ts` |
| `npm run typecheck` | `tsc --noEmit` |
| `npm run e2e` | `tsx scripts/e2e-anvil.ts` (local anvil only) |

Run the server and the watcher from `client/`, side by side, with the same relayer key
(`client/scripts/serve.ts` says "Run next to `npm run watch`, same relayer key").

## 2. Environment variables

`client/.env.example` lists the server settings. Copy it to `client/.env`, fill in your own values and load it
with `set -a; . ./.env; set +a` before `npm run serve` (this is the instruction at the top of
`client/.env.example`). Never commit `.env`.

Contract addresses for Sepolia are in `deployments/sepolia.json` (keys `forwarder`, `registry`, `tank`, `params`).

### HTTP relay server (`client/scripts/serve.ts`)

Required:

| name | meaning |
|---|---|
| `RPC_URL` | JSON-RPC endpoint. The chain id is read from it at start. |
| `FORWARDER` | StealthForwarder address (must be an address, checked at start). |
| `REGISTRY` | RelayerRegistry address. |
| `TANK` | GasTank address. |
| `RELAYER_PRIVATE_KEY` | Relayer key. Read once, then deleted from `process.env`; never logged. Use a testnet-only key. |

Optional (default in brackets, from `client/scripts/serve.ts` and `DEFAULTS` in `client/src/server.ts`):

| name | meaning |
|---|---|
| `RELAY_DRY_RUN` | [`true`] Anything other than `false` validates and simulates but never broadcasts. |
| `HOST` | [`127.0.0.1`] Listen address. |
| `PORT` | [`8787`] Listen port. |
| `RELAY_API_KEY` | If set, `POST /relay` needs `Authorization: Bearer <key>`. Live mode on a `HOST` other than `127.0.0.1` or `localhost` refuses to start without it. |
| `TRUST_PROXY` | [`0`] `1` takes the client IP from the first `X-Forwarded-For` entry. Only behind your own reverse proxy. |
| `CORS_ORIGIN` | If set, sent as `access-control-allow-origin`, and `OPTIONS` preflight is answered. |
| `MIN_FEE_BPS` | [`50`] Relayer fee floor in bps, passed to the Relayer. |
| `MAX_FEE_BPS` | [`500`] Rejects requests whose `maxFee` or computed fee is above this share of the amount. |
| `MAX_GAS` | [`1500000`] Rejects requests whose simulated gas is above this. |
| `MAX_FEE_GWEI` | [`50`] While the network max fee per gas is above this, `/relay` answers 503 with `retry-after: 30`. |
| `RECEIPT_WINDOW_SEC` | [`120`] Receipt window passed to the Relayer. |
| `MAX_BODY_BYTES` | [`16384`] Larger request bodies get 413. |
| `RATE_LIMIT_MAX` | [`20`] Requests to `/relay` per IP per window. |
| `RATE_LIMIT_WINDOW_SEC` | [`60`] Rate limit window. |
| `TOKEN_ALLOWLIST` | Comma separated token addresses. If set, other tokens are refused. |
| `ALLOW_MAINNET` | Guard for chain id 1. Not covered by this guide. |

`client/scripts/serve.ts` also reads `CONFIRM_TIMEOUT_SEC` [`90`]: how long a live relay waits for the mined
receipt before it answers. It is not listed in `client/.env.example`.

### Challenge watcher (`client/scripts/watch-challenges.ts`)

The watcher reads `RPC_URL`, `FORWARDER`, `REGISTRY`, `TANK`, `RELAYER_PRIVATE_KEY`, `MIN_FEE_BPS`, `MAX_GAS`,
`MAX_FEE_GWEI` and `ALLOW_MAINNET` with the same meaning as above (its `MAX_GAS` default is `2000000`, the gas
limit cap for a rebuttal transaction). It also reads these names, which are not in `client/.env.example`:

| name | meaning |
|---|---|
| `PARAMS` | Required. RelayerParams address (`params` in `deployments/sepolia.json`). |
| `URGENT_MAX_FEE_GWEI` | [`300`] Gas price cap used in the last `urgentSec` (600 s, `DEFAULT_WATCHER_CONFIG`) before the deadline. |
| `LOOKBACK_BLOCKS` | [`600`] Blocks scanned back on start. |
| `CHUNK_BLOCKS` | [`500`] Largest block range per `getLogs` call. |
| `POLL_MS` | [`4000`] Poll interval. |
| `EXECUTE` | [`1`] `0` means only rebut, never relay a challenged withdrawal. |

## 3. Running the HTTP relay server

```bash
cd client
set -a; . ./.env; set +a
npm run serve
```

Start in dry run (the default). Switch to live only with `RELAY_DRY_RUN=false`.

Endpoints (`client/src/server.ts`):

- `GET /health`: chain id, relayer address, contract addresses, uptime.
- `GET /status`: dry run flag, chain id, relayer address, ETH balance (`null` if the RPC call fails), the active
  config, the counters and uptime.
- `POST /relay`: a JSON relay request (`content-type: application/json`). In dry run it answers with the fee, gas
  and withdrawal digest. Live, it signs a receipt, sends one transaction at a time, waits for the mined receipt
  up to `CONFIRM_TIMEOUT_SEC` and reports `confirmed`, or 202 with `pending: true` when no receipt arrived in time.
  A sponsored request is refused with 422 when `sponsor.maxChargeWei` is below the estimated gas times the current
  max fee per gas, because the tank never pays more than that cap. This check is off when `MIN_FEE_BPS` is `0`.
- Anything else: 404. Non-POST on `/relay`: 405.

Node HTTP timeouts are fixed in `RelayServer.listen`: request 15 s, headers 10 s, keep-alive 5 s.
`SIGINT` and `SIGTERM` close the server and wait for the send queue before exit.

## 4. Running the challenge watcher

```bash
cd client
set -a; . ./.env; set +a
PARAMS=0x... npm run watch
```

The watcher polls `RelayerRegistry` for `Challenged` events addressed to this relayer. For each one it either posts
`proveUnexecutable` (when the withdrawal can no longer execute) or, while it is still executable and `EXECUTE` is
not `0`, relays the withdrawal itself. The registry checks a challenge against the on-chain policy, not against
`MIN_FEE_BPS`, so the watcher relays for the signed `maxFee` when that is below `MIN_FEE_BPS`. Gas limit and gas
price are capped as listed above. Transient RPC errors are retried with capped exponential backoff (1 s base, 60 s
max, `DEFAULT_WATCHER_CONFIG`). Each challenge ends as one of `rebutted`, `executed`, `expired`, `fatal` or `stopped`.

`SIGINT` and `SIGTERM` stop the scan loop and wait for open jobs before exit. Keep the watcher running for as long
as the relayer is registered, including the unbonding period (section 5).

## 5. Bonding and unbonding on Sepolia

### One command: `script/run-sepolia.sh`

`script/run-sepolia.sh` is Sepolia only. In order it:

1. runs `script/check-funded.sh`, which prints the deployer address and balance and exits non-zero below
   0.06 Sepolia ETH (0.1 recommended);
2. loads `.env.sepolia` from the repository root and stops unless `cast chain-id` returns `11155111`;
3. deploys with `forge script script/DeploySepolia.s.sol --broadcast`, unless `deployments/sepolia.json` already
   exists, in which case the deploy is skipped;
4. runs `script/verify-sepolia.sh` (code exists, wiring matches, then best-effort Sourcify verification);
5. runs `client/scripts/smoke-sepolia.ts`.

The scripts read these names from `.env.sepolia`: `PRIVATE_KEY` (testnet-only deployer key, unset again in the
check scripts and never printed), `DEPLOYER_ADDRESS`, `SEPOLIA_RPC_URL`, and optionally `BOUNTY_POOL`, `OUT_FILE`
(deploy output, default `deployments/sepolia.json`) and `DEPLOYMENT` (deployment file to check). Never commit
`.env.sepolia`.

### How bonding happens

`RelayerRegistry.register(bond, signer, metaHash)` takes the bond in the registry's EPH token (tEPH on Sepolia).
It needs the caller to be admitted (or admission to be open) and `bond >= MIN_BOND`. In the client,
`Relayer.register` in `client/src/relayer.ts` approves the registry for the bond, waits until the allowance is
visible, then calls `register`. After registering, `setPolicy(token, minFeeBps, window)` sets the per-token fee
floor and challenge window.

The smoke test does this end to end with fresh in-memory accounts: it queues and executes the governance `ADMIT`
for two relayers, mints tEPH to each, registers each with `MIN_BOND` read from RelayerParams, and sets a policy
for tEPH and tPLAIN. These accounts exist only for the smoke run. To bond your own relayer on Sepolia, the
governor of that deployment must admit your address first; then call `register` from your relayer address as
above.

### How unbonding happens

No script in this repository calls the exit functions. Unbonding is two calls on `RelayerRegistry` from the
relayer address:

1. `requestExit()`: stop taking work. The bond stays slashable until `exitAt = now + UNBOND_DELAY`.
2. `withdrawBond()`: after `exitAt`, deletes the relayer record and returns the remaining bond.

`UNBOND_DELAY` defaults to 7 days in the RelayerParams constructor (governance bounds 3 to 60 days), and
`script/DeploySepolia.s.sol` does not change it. Keep the watcher running until `withdrawBond()` has gone through.

## 6. What the processes log

The server never logs the key or request bodies. It prints, prefixed `[relay-server]`:

- at start: chain id, relayer address, listen address and port, and `DRY RUN (no broadcast)` or `LIVE`;
- `stopping` on shutdown;
- the start-up error message if start fails (then exit code 1);
- `internal error` cases: the error message;
- live relays that need attention: `unconfirmed <txHash>`, `rebuttal not sent <txHash>`, the error code with the
  transaction hash (`TRANSACTION_REVERTED`, `WITHDRAWAL_NOT_EXECUTED`), and `RELAY_FEE_NOT_RECEIVED` with the
  received and expected fee.

The watcher prints, prefixed `[challenge-watcher]`: chain id, relayer and registry at start; `challenge received`
(digest, transaction, block); `challenge closed: <outcome>`; `proveUnexecutable sent`; and warnings for backoff,
gas price above cap and reverted sends. All output goes to stdout and stderr. Neither process writes a log file.

## 7. What the processes keep

State lives in process memory only and is lost on restart. Neither the server nor the watcher writes files
(`keepLogs: false` in `client/src/relayer.ts`: "The client never writes requests to disk").

Server (`RelayServer` in `client/src/server.ts`):

- `counters`: accepted, submitted, failed, rejected, rateLimited, dryRun, reverted, feeShort, unconfirmed (shown on
  `GET /status`);
- rate limit timestamps per client IP (entries with no hit inside the window are pruned once there are more than
  10,000 IPs);
- recently seen withdrawal digests and (chain, stealth, nonce) keys for 10 minutes, used to answer 409 on
  duplicates (old entries are pruned once there are more than 5,000). After 10 minutes a repeat is still answered
  with 409 while the transaction already sent for that nonce has no receipt; it is accepted again only once that
  transaction reverted or the node no longer knows it;
- an in-flight set of (chain, stealth, nonce) keys while a request is being handled;
- a promise chain that sends live transactions one at a time.

Watcher (`ChallengeWatcher` in `client/src/watcher.ts`): the next block to scan, a map of open challenge jobs and
a map of finished outcomes. On start it scans back `LOOKBACK_BLOCKS` from the head. Every later scan
reads the last 32 blocks again (`rescanBlocks`), so a lagging node or a short reorg does not hide a challenge.
It also remembers the nonce and fees of its last answer to each challenge. If that tx is still unmined when the receipt
wait times out, the retry replaces it at the same nonce with both fees at least 12.5% higher, up to `MAX_FEE_GWEI`
(`URGENT_MAX_FEE_GWEI` close to the deadline, and always for a relayed withdrawal). This is in memory only: after a
restart, or when another process uses the same key, a stuck tx has to be replaced by hand.

Files written by other scripts, not by the server or the watcher: `script/DeploySepolia.s.sol` writes the
deployment file (`deployments/sepolia.json` by default), and `client/scripts/smoke-sepolia.ts` rewrites
`docs/SEPOLIA_SMOKE.md` with the run report (not in its `LOCAL_ANVIL=1` rehearsal mode).
