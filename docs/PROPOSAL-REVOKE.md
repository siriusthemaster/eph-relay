# NOT DEPLOYED / proposal: explicit revoke for a signed withdrawal

Status: proposal only. Nothing here is deployed. The deployed v2 contracts, their addresses and deployments/ are unchanged. Deploying any of this means new contracts at new addresses, a review, and a separate decision.

This note follows the checklist pass in docs/PQEXECUTOR-V2-CHECKLIST.md, which found two gaps against the checks in src-company/multisig PR 38 (PQExecutor v2). This note covers one of them: no explicit revoke for a signed withdrawal. The other gap, a once-per-transaction flag in transient storage that EIP-8141 clears between frames, is a separate proposal.

## The gap: no explicit revoke

Today the stealth owner can only make a signed withdrawal unexecutable by moving the tokens out, revoking the permit or the EIP-7702 delegation, or waiting for the deadline.

Proposal: `revoke(Withdrawal w, bytes32 withdrawal, uint64 deadline, bytes stealthSig)`.

- The caller passes the full withdrawal `w`. `withdrawal` must equal `hashWithdrawal(w)`, otherwise the call reverts with `RevocationMismatch`. The stealth address used for the signature check and the event is `w.stealth`, so the caller cannot pick another address. Without this check any key could revoke any digest by naming its own address as `stealth` (fixed on this branch).
- The stealth key signs `Revocation(address stealth, bytes32 withdrawal, uint64 deadline)` under the forwarder's EIP-712 domain, with `stealth` equal to `w.stealth`. The type string is unchanged. The domain binds the chain and this contract, and the distinct type string keeps a revocation from being read as a withdrawal.
- Anyone can submit the signed revocation, so the stealth address needs no ETH.
- The revocation carries a signed deadline, as cancels do in PQExecutor v2.
- The digest is written to `revokedAt`, not to `executions`. `executedAt` stays 0, so registry code that reads `executedAt` does not mistake a revocation for an execution.
- `withdraw`, `withdrawToSink` and `probe` revert with `RevokedWithdrawal` for a revoked digest. Because `probe` fails, a challenge posted before the revocation can be rebutted with `proveUnexecutable`, and a challenge after the revocation is rejected as not executable. Both are tested.
- Revoking an executed withdrawal reverts with `AlreadyExecuted`. Revoking twice reverts with `AlreadyRevoked`.

Limits:

- A revocation is public and names the stealth address in the event, as the withdrawal itself would.
- A relayer that front-runs the revocation with the withdrawal still wins. A revocation is not a guarantee against a withdrawal already in flight.
- Clients and wallets need a way to sign and send revocations. That is not part of this proposal.

## Tests

`test/ProposalRevoke.t.sol`: 17 tests for the revoke function, including the two registry challenge cases.
