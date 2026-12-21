# NOT DEPLOYED / proposal: once-per-transaction guard that holds across EIP-8141 frames

Status: proposal only. Nothing here is deployed. The deployed v2 contracts, their addresses and deployments/ are unchanged. Deploying any of this means new contracts at new addresses, a review, and a separate decision.

This note follows the checklist pass in docs/PQEXECUTOR-V2-CHECKLIST.md, which found two gaps against the checks in src-company/multisig PR 38 (PQExecutor v2). This note covers one of them: a once-per-transaction flag in transient storage that EIP-8141 clears between frames. The other gap, no explicit revoke for a signed withdrawal, is a separate proposal.

## The gap: the once-per-transaction flag across frames

`_once()` keeps its flag in transient storage. EIP-8141 says: "Discard the TSTORE and TLOAD transient storage between frames." One withdrawal per frame could then pass the guard, and one frame transaction could carry two stealth withdrawals.

A guard across frames needs a value that is the same in every frame of one transaction, different for different transactions, and kept in storage that frames do not clear.

Proposal:

- A small helper, deployed by the forwarder constructor from raw bytes, runs `TXPARAM` (EIP-8141, 0xb0) and returns the transaction type and the signature hash (`TXPARAM` 0x08). Solidity cannot emit `TXPARAM`, hence raw bytes.
- After the transient check, the forwarder calls the helper with STATICCALL. Before EIP-8141, 0xb0 is invalid, the helper halts, the STATICCALL fails, and the forwarder behaves as today.
- If the type is 0x06 (frame transaction), the forwarder compares the signature hash with `lastFrameSigHash`. If equal, it reverts with `OneWithdrawalPerTx`. Otherwise it stores the new hash. Persistent storage stays for the whole transaction, across frames.
- The helper gets a stipend of `gasleft() / 4096`, capped at 5000. An invalid opcode burns the stipend, so the loss is bounded, also when little gas remains, as in the registry's gas guarded probe.

Limit:

- Writing `lastFrameSigHash` costs a persistent store in every frame transaction withdrawal.

## Open questions

- TXPARAM availability: `TXPARAM` must be available in the frame modes a relayer uses to call the forwarder. This needs checking against the final EIP-8141 text.
- The signature hash excludes proofs: two frame transactions that differ only in their proofs would share it, and the second one would be refused. No opcode returns the identifying transaction hash today.
- Gas is not measured: the extra STATICCALL, the cold helper and the persistent store have no gas measurement yet.
- Untested on a real devnet: Foundry cannot run frame transactions or `TXPARAM`, so the tests mock the helper.

This proposal should be validated on the next Hegotá devnet with frame transactions before any decision. Until then it stays a draft and is not deployed.

## Tests

`test/ProposalFrameGuard.t.sol`: 4 tests for the frame guard, with the TXPARAM helper mocked.
