# NOT DEPLOYED / proposal: revoke a signed withdrawal, and a once-per-transaction guard that holds across EIP-8141 frames

Status: proposal only. Nothing here is deployed. The deployed v2 contracts, their addresses and deployments/ are unchanged. Deploying any of this means new contracts at new addresses, a review, and a separate decision.

This note follows the checklist pass in docs/PQEXECUTOR-V2-CHECKLIST.md, which found two gaps against the checks in src-company/multisig PR 38 (PQExecutor v2): no explicit revoke for a signed withdrawal, and a once-per-transaction flag in transient storage that EIP-8141 clears between frames.

## Gap 1: no explicit revoke

Today the stealth owner can only make a signed withdrawal unexecutable by moving the tokens out, revoking the permit or the EIP-7702 delegation, or waiting for the deadline.

Proposal: `revoke(address stealth, bytes32 withdrawal, uint64 deadline, bytes stealthSig)`.

- The stealth key signs `Revocation(address stealth, bytes32 withdrawal, uint64 deadline)` under the forwarder's EIP-712 domain. The domain binds the chain and this contract, and the distinct type string keeps a revocation from being read as a withdrawal.
- Anyone can submit the signed revocation, so the stealth address needs no ETH.
- The revocation carries a signed deadline, as cancels do in PQExecutor v2.
- The digest is written to `revokedAt`, not to `executions`. `executedAt` stays 0, so registry code that reads `executedAt` does not mistake a revocation for an execution.
- `withdraw`, `withdrawToSink` and `probe` revert with `RevokedWithdrawal` for a revoked digest. Because `probe` fails, a challenge posted before the revocation can be rebutted with `proveUnexecutable`, and a challenge after the revocation is rejected as not executable. Both are tested.
- Revoking an executed withdrawal reverts with `AlreadyExecuted`. Revoking twice reverts with `AlreadyRevoked`.

Limits:

- A revocation is public and names the stealth address in the event, as the withdrawal itself would.
- A relayer that front-runs the revocation with the withdrawal still wins. A revocation is not a guarantee against a withdrawal already in flight.
- Clients and wallets need a way to sign and send revocations. That is not part of this proposal.

## Gap 2: the once-per-transaction flag across frames

`_once()` keeps its flag in transient storage. EIP-8141 says: "Discard the TSTORE and TLOAD transient storage between frames." One withdrawal per frame could then pass the guard, and one frame transaction could carry two stealth withdrawals.

A guard across frames needs a value that is the same in every frame of one transaction, different for different transactions, and kept in storage that frames do not clear.

Proposal:

- A small helper, deployed by the forwarder constructor from raw bytes, runs `TXPARAM` (EIP-8141, 0xb0) and returns the transaction type and the signature hash (`TXPARAM` 0x08). Solidity cannot emit `TXPARAM`, hence raw bytes.
- After the transient check, the forwarder calls the helper with STATICCALL. Before EIP-8141, 0xb0 is invalid, the helper halts, the STATICCALL fails, and the forwarder behaves as today.
- If the type is 0x06 (frame transaction), the forwarder compares the signature hash with `lastFrameSigHash`. If equal, it reverts with `OneWithdrawalPerTx`. Otherwise it stores the new hash. Persistent storage stays for the whole transaction, across frames.
- The helper gets a stipend of `gasleft() / 4096`, capped at 5000. An invalid opcode burns the stipend, so the loss is bounded, also when little gas remains, as in the registry's gas guarded probe.

Limits and open questions:

- Foundry cannot run frame transactions or `TXPARAM`. The tests replace the helper with code that returns a frame type and a chosen signature hash, and use the boundary between two transactions, which clears transient storage, as the model of a frame boundary. The behaviour of the real opcode on a devnet with EIP-8141 is not tested here.
- The signature hash does not include the proofs. Two frame transactions that differ only in their proofs would share it. If that can happen within one block, the second one would be refused. Using the identifying transaction hash would avoid this, but the EVM has no opcode that returns it. This needs checking against the final EIP-8141 text.
- `TXPARAM` must be available in the frame modes a relayer uses to call the forwarder. This also needs checking against the final text.
- The extra STATICCALL and the cold helper add gas to every withdrawal, also before EIP-8141, where the helper fails. The overhead is not measured here.
- Writing `lastFrameSigHash` costs a persistent store in every frame transaction withdrawal.

## Tests

`test/ProposalRevokeAndFrameGuard.t.sol`: 13 tests, listed in the pull request.
