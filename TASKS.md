# TASKS.md: eph-relay

Prioritized queue for the scheduled Claude Code runs. Rules: see "Task queue" in `CLAUDE.md`.
Status values: `open`, `in progress (PR #n)`, `done`, `blocked`. Highest priority first.

Base branch for Draft PRs: `mainnet-kit` (the mainnet launch branch, where this file and CLAUDE.md live).

Required checks for every task: `git submodule update --init --recursive`, `forge build && forge test && scripts/pins-check.sh`, and `npm run typecheck && npm test` in `client/`. Never change contract runtime code, `pins.json`, deployment scripts or deployment records.

## T1: Unit tests for the client relayer fee floor and expiry checks

- Status: in progress (PR #13)
- Why: `client/src/relayer.ts` `quoteFee` throws when the user's signed `maxFee` is below the relayer's floor, and `validate` throws "expired" when `nowSec > deadline`. Neither path has a client test: `client/test/unit.test.ts` covers signing, delays and signer classes only (12 client tests).
- Do: add `client/test/relayer.test.ts`. Test `quoteFee` directly (below floor throws, equal to floor passes, above floor returns the floor fee). For `validate`, use a stub `PublicClient` whose `getCode` returns `0x` and whose gas estimation throws, or restructure nothing and test only the pure parts if a stub is not practical; explain the choice in the PR.
- Acceptance criteria:
  - New tests cover the fee floor boundary and the expired deadline.
  - No production code change unless a bug is found; if one is found, describe it and keep the fix minimal.
  - Required checks pass.
- Files likely touched: `client/test/relayer.test.ts`.

## T2: Edge cases for classifySignerCode

- Status: in progress (PR #14)
- Why: `client/src/signerClass.ts` classifies raw account code for the EIP-8151 check. Existing tests cover the main classes, but boundary inputs (uppercase hex, `0xef0100`/`0xef0101` with the wrong length, `null`/`undefined`, a 23-byte code with an unknown version byte) are not pinned.
- Do: add tests for those inputs and record the expected class for each, following the doc comment in the file. Fix the classifier only if it disagrees with its own doc comment.
- Acceptance criteria:
  - Each boundary input has a test with an explicit expected class.
  - `client` typecheck and tests pass, plus the Foundry checks.
- Files likely touched: `client/test/unit.test.ts`, `client/src/signerClass.ts` only if needed.

## T3: Update the README forge test count

- Status: done (already satisfied on `mainnet-kit`: README says 183, matching CI on 2ad7c10; noted in PR #16)
- Why: README says "forge test runs 169 tests (checked 10 Dec 2026)". On `mainnet-kit` on 13 Dec 2026, `forge test` reports 174 passed, 0 failed, 3 skipped (177 total).
- Do: update the sentence with the current count and date.
- Acceptance criteria:
  - The README count matches `forge test` output on the PR branch.
  - Required checks pass.
- Files likely touched: `README.md`.

## T4: Client tests for buildPoolWithdrawal boundaries and randomNotBefore

- Status: open
- Why: `client/src/pool.ts` refuses a deposit that could fall below the pool minimum and a recovery address other than the stealth address; `client/src/wallet.ts` `randomNotBefore` picks a delay in a range. The minimum boundary (exactly equal to the minimum) and an inverted range (`minSec > maxSec`) are not pinned by tests.
- Do: add tests for `amount - maxFee` exactly equal to the pool minimum and one unit below, and for `randomNotBefore` with `minSec == maxSec` and `minSec > maxSec`. Record the current behaviour; if `minSec > maxSec` gives a delay below `nowSec`, describe it in the PR and do not change behaviour without noting it.
- Acceptance criteria:
  - New tests pass and pin the boundary behaviour.
  - Required checks pass.
- Files likely touched: `client/test/pool.test.ts`, `client/test/unit.test.ts`.

## T5: README note on which branch carries the mainnet launch

- Status: in progress (PR #28)
- Why: the repository default branch on GitHub is `feat/withdraw-to-privacy-pool` (last commit 8 Dec 2026), while the mainnet v2 code, CI and CLAUDE.md are on `mainnet-kit`. A reader who clones the default branch gets older code without CI.
- Do: add one or two sentences at the top of README.md on `mainnet-kit` saying that the mainnet launch code lives on `mainnet-kit`. Do not change repository settings.
- Acceptance criteria:
  - README names `mainnet-kit` as the launch branch.
  - Required checks pass.
- Files likely touched: `README.md`.

## T6: Foundry invariant tests for RelayerRegistry bond accounting and the challenge and slash state machine

- Status: in progress (PR #16)
- Why: `test/GasTank.invariant.t.sol` pins the GasTank, but `RelayerRegistry` (register, addBond, requestExit, withdrawBond, slashLate, challenge, proveUnexecutable, slashCensored, governanceSlash) has only example tests (`test/Registry.t.sol`, `test/Relay01Fix.t.sol`). A third-party review of the contracts is about to start, so the accounting should be pinned by invariants first.
- Do: add `test/Registry.invariant.t.sol` (handler-based, same style as `GasTank.invariant.t.sol`, reuse `test/Base.t.sol` and `test/mocks/Mocks.sol`). The handler drives 2 to 3 relayers and a few watchers through register, addBond, requestExit, withdrawBond, slashLate, challenge, proveUnexecutable, slashCensored with bounded random inputs and time warps. Invariants to pin (verify each against the code first and say in the PR which ones you dropped and why):
  1. EPH balance of the registry equals the sum of all relayer bonds (no bond is created or lost outside register, addBond, withdrawBond and slashes).
  2. A slash never takes more than the relayer's bond, and each slash splits exactly into claimant reward (CLAIMANT_REWARD_BPS) plus bounty pool remainder; total EPH supply across registry, claimants and bounty pool is conserved.
  3. For one (digest, relayer) pair `slashed` flips at most once and a second slash attempt reverts with AlreadySlashed.
  4. `isActive(relayer)` is false whenever bond < activeFloor() or an exit was requested; a withdrawBond before the exit delay always reverts.
  5. A rebutted challenge can be re-opened only while the withdrawal is executable and opens a fresh window (`challengedAt` moves forward, never back).
- Acceptance criteria:
  - `FOUNDRY_INVARIANT_RUNS=256 FOUNDRY_INVARIANT_DEPTH=50 forge test --match-contract RegistryInvariant -vv` passes.
  - Full required checks pass. No change to anything under `src/`.
  - If an invariant FAILS on the current contracts, do NOT open a public PR and do not describe the failure in the PR, issue or any commit message. Stop, keep the branch local, and write the failing sequence into a new row of the private eph-hq `INBOX.md` (claude → grok) instead. This is a possible security finding.
- Files likely touched: `test/Registry.invariant.t.sol` only.
- Rules: open a draft PR only; never merge, never deploy or publish, never force-push, no mainnet transactions, no public posting or outreach, no secrets in commits.

## T7: Fuzz tests for StealthForwarder withdrawal rules (fee cap, time window, exclusivity, replay, digest binding)

- Status: in progress (PR #19)
- Why: `test/Forwarder.t.sol` has example tests only. The rules in `_withdraw` (fee <= maxFee and fee * 10000 <= amount * MAX_FEE_BPS, notBefore and deadline, exclusiveRelayer until exclusiveUntil, one execution per digest, one withdrawal per transaction) and `hashWithdrawal` (every field and the chain and contract bound into the digest) should hold for all inputs, not just the examples.
- Do: add `test/Forwarder.fuzz.t.sol` on `test/Base.t.sol`. Fuzz tests (default `forge test` runs, 256 fuzz runs is fine):
  1. fee above maxFee or above the MAX_FEE_BPS share always reverts with FeeTooHigh; a fee at the exact bound passes.
  2. block.timestamp < notBefore reverts NotYet and > deadline reverts Expired, for random timestamps and windows (use `bound` and `vm.warp`).
  3. a caller other than exclusiveRelayer reverts Exclusive before exclusiveUntil and passes after it.
  4. the same withdrawal executed twice reverts AlreadyExecuted; two different withdrawals in one transaction revert OneWithdrawalPerTx (use a helper contract).
  5. changing any single field of the Withdrawal struct (stealth, token, amount, recipient, maxFee, notBefore, deadline, exclusiveRelayer, exclusiveUntil and any others in the struct) changes `hashWithdrawal`; after `vm.chainId(other)` the digest changes too.
  6. a stealth signature over digest A never validates for digest B (BadSigner or BadSignature).
- Acceptance criteria:
  - `forge test --match-path test/Forwarder.fuzz.t.sol -vv` passes.
  - Full required checks pass. No change to anything under `src/`.
  - If a fuzz test fails on the current contracts, do NOT open a public PR. Stop, keep the branch local, write the counterexample into a new row of the private eph-hq `INBOX.md` (claude → grok).
- Files likely touched: `test/Forwarder.fuzz.t.sol` only.
- Rules: open a draft PR only; never merge, never deploy or publish, never force-push, no mainnet transactions, no public posting or outreach, no secrets in commits.
