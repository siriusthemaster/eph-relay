# C-215 gate record: C-192 relay telemetry retried on top of the C-214 fix

Branch: `claude/c-C-215-c192-gate-retry`, local only.
Head tested: `23b7ee6` (C-192 `115c2e7` plus C-214, which `claude/c-C-192-relay-telemetry` fast forwarded onto, with no merge commit and no conflict).
Date: 24 Dec 2026. Backend: local anvil only. No push, no PR, no deploy.

This file is the only change on the branch. The retry itself changed no code: C-214 sat directly on top of the C-192 head, so moving C-192 onto it was a fast forward. That is why the earlier pass made no commit.

## Runner gates (measured, local)

| Gate | Verdict | Detail |
|---|---|---|
| Oracle | PASS | 3 checks run, 0 failed, fuzz seed `0x23b7ee60` |
| Formal | PASS | matrix coverage 4/4, 1 check run, 0 failed |
| Chaos | PASS | 5/5 scenarios: `null_receipt`, `reorg_2block`, `gas_starvation_probegas`, `eip7702_getcode_prefix`, `static_eip7702_getcode_audit` |
| Red team | FAIL | false negative in the gate script, not in branch code (see below) |

On 23 Dec the chaos gate was the only failing gate, and it now passes. It failed at `static_eip7702_getcode_audit`, the case that C-214 (`scripts/pins.mjs`, 0xef0100 delegation prefix) fixes.

### Red team gate

The gate rejects all four `test/halmos/*.t.sol` as mock only. Its import check accepts only the `import "../../src/X.sol";` form. These suites use `import {X} from "../../src/X.sol";`. If the check also accepted the named import form, 3 of the 4 suites would pass it (`BondFeeCapSymbolic`, `GasCapSinkDelegateSymbolic`, `SettleSinkBondSymbolic`). `StealthClaimSymbolic` has no `src/` import. The halmos files were not changed to get past the check. The red team verdict passed to the gate was the script default, not a real cross-family review. The owner decides on the gate fix.

## Local checks (rerun for this commit, on the committed tree)

- `forge build`: OK.
- `forge test`: 29 suites, 278 passed, 0 failed, 3 skipped. The 3 skipped are the fork tests, skipped because `MAINNET_FORK_RPC_URL` is not set.
- `scripts/pins-check.sh`: `pins: OK`.
- `node --test scripts/pins.test.mjs`: 6 pass, 0 fail.
- `client`: `npm run typecheck` clean. `npx tsx --test test/telemetry.test.ts`: 29 pass, 0 fail.
- `client` full `npm test` (earlier C-215 pass): 124/124 on rerun. On the first run 123/124: one timing failure in `anvil-launcher.test.ts`, not in telemetry. That test passed 3 of 3 times when run alone.

No contract runtime code, `pins.json`, deployment script or deployment record was changed.

## Rerun 25 Dec 2026 (after the red team runner fix)

The owner approved fixing the red team import check, and the runner in eph-hq (`f34da289`) now accepts the named import form and strips comments before it scans for contracts. All four gates were rerun on this branch at `3b431ba`. No eph-relay code changed for the rerun. This section is the only change in the commit that adds it.

| Gate | Verdict | Detail |
|---|---|---|
| Oracle | PASS | 3 checks run, 0 failed |
| Formal | PASS | matrix coverage 4/4, 1 check run, 0 failed |
| Chaos | PASS | 5/5 scenarios, including `static_eip7702_getcode_audit` |
| Red team | PASS | `halmos_real_ok=true`. 3 of 4 halmos suites count as testing real contracts. `StealthClaimSymbolic` is still marked mock only because it has no `src/` import, as expected |

Caveat: the red team verdict is the script default for `grok-bot`. No real review from another model family exists for C-192 or C-214 yet.

Local checks, rerun 25 Dec 2026 on the committed tree (the unrelated uncommitted `test/halmos/BondFeeCapSymbolic.t.sol` edit was set aside):

- `forge build`: OK.
- `forge test`: 29 suites, 278 passed, 0 failed, 3 skipped (fork tests, `MAINNET_FORK_RPC_URL` not set).
- `scripts/pins-check.sh`: `pins: OK`. `node --test scripts/pins.test.mjs`: 6 pass, 0 fail.
- `client`: `npm run typecheck` clean. `npm test`: 124 pass, 0 fail.
