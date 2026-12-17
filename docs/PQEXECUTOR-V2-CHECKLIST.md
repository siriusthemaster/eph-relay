**PQExecutor v2 checklist pass**

A read of the deployed eph-relay v2 contracts and the relayer client against the checks that
[src-company/multisig PR 38](https://github.com/src-company/multisig/pull/38) (PQExecutor v2) added:
a signed gas floor, deadlines on cancels, revocation of signed bundles that were not submitted,
one-shot locks, and key validation. This document changes no code. Nothing here changes the
deployed bytecode.

Checked against the `mainnet-kit` branch on 17 Dec 2026. `forge test`: 238 passed, 0 failed, 3 fork tests skipped without an RPC URL.

| Check | PQExecutor v2 | eph-relay v2 | Result |
| --- | --- | --- | --- |
| Deadlines on requests | Every proposal and cancel carries a signed deadline. | `Withdrawal.notBefore` and `Withdrawal.deadline` are signed and checked in `_withdraw` (`NotYet`, `Expired`). `Sponsor.deadline` bounds a voucher. The registry only accepts a challenge when the deadline leaves the full window. The HTTP server and the relayer reject an expired request before simulating it. | Present |
| One-shot execution | Cancels and locks are one-shot (`spent`). | Each signed withdrawal runs once: `executions[digest]` is written before the pull and a second run reverts with `AlreadyExecuted`. Each `(withdrawal, relayer)` fault can be slashed once (`slashed`). | Present |
| One withdrawal per transaction | Not applicable in the same form. | `_once()` keeps a flag in transient storage, so two stealth withdrawals cannot share one transaction. See the frame note below. | Present for transactions, see below |
| Revocation | `cancel` revokes listed digests that are not queued, so a signed bundle nobody submitted can never run. | There is no revoke or cancel for a signed withdrawal. The stealth owner can make it unexecutable before it runs by moving the tokens out, by revoking the permit or the EIP-7702 delegation, or by letting the deadline pass. A withdrawal that can no longer execute is not a fault of the relayer (`proveUnexecutable`). | Partial: no explicit revoke |
| Gas floor | `execute` signs `uint64 minGas`, enforced so a target that swallows a failing inner call cannot be starved into a partial effect. | No signed gas floor. The withdrawal path makes no user chosen external call: token moves go through `SafeERC20` or `StealthDelegate.pull`, and a failure reverts the whole withdrawal. The permit call is wrapped in `try/catch` on purpose, and a failed permit still ends in a reverting transfer if the allowance is missing. The relayer estimates gas from a simulation and adds 20 percent, and the HTTP server refuses an estimate above `maxGas`. | Not present, lower impact than in PQExecutor v2 |
| Key validation | Keys must pass `IPQVerifier.validKey`. | The stealth signer comes from ECDSA recovery and must equal `w.stealth` (`BadSigner`). A stealth account whose code EIP-8151 restricts is rejected (`SignerCodeRestricted`). Malleable signatures are rejected. | Present |

**The transient once-per-transaction flag and EIP-8141 frames**

`StealthForwarder._once()` stores its flag with `TSTORE`. Transient storage lasts for one
transaction, which is what the guard needs today: `test_revert_twoWithdrawalsInOneTx` shows that a
second withdrawal in the same transaction reverts with `OneWithdrawalPerTx`.

EIP-8141 frame transactions are specified to clear transient storage between frames. If one frame
transaction carried one stealth withdrawal per frame, the second frame would start with an empty
flag and both withdrawals would run in one transaction. That would publish that one party handled
both stealth addresses, which is the link the guard exists to prevent.

`test/FrameBoundary.t.sol` characterizes this:

- `test_guard_holdsAcrossSeparateCallersInOneTransaction`: two withdrawals through two different caller contracts in one transaction revert.
- `test_flag_isClearedAtTheTransactionBoundary`: the flag is empty at the start of the next transaction.
- `test_model_clearedTransientStorageLetsASecondWithdrawalThrough`: with the flag cleared, as a frame boundary would clear it, the second withdrawal goes through. Foundry cannot run frame transactions, so the test uses the boundary between two transactions as the model.

No contract is changed here. A guard that also holds across frames would need state that survives a
frame boundary and does not block later transactions, which is a change to deployed logic and needs
its own design, review and deployment decision. Until then, integrators that build EIP-8141 frame
transactions should put at most one stealth withdrawal in a frame transaction.

**Possible follow-ups, not done here**

- An explicit revoke for a signed withdrawal, for example by letting the stealth key mark its digest as executed without moving tokens. This changes contract logic and would be a new deployment.
- A signed minimum gas, if a later version adds external calls that can fail without reverting.
