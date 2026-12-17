# NatSpec coverage (local)

Branch `mainnet-kit` at 7ba3b18. No file in `src/` is changed by this note.

## Why no NatSpec was added to `src/`

Solidity appends a CBOR metadata block to the runtime code. It holds the IPFS hash of the contract's metadata, and
that metadata contains the hash of every source file in the compilation unit and all NatSpec text. So a
comment-only edit changes the runtime code, and with it the hash that `scripts/pins-check.sh` and the
`onchain` mode of `scripts/pins.mjs` compare against `pins.json` and the deployed contracts.

Measured (local, forge 1.10.1, solc 0.8.28), with one `/// @notice` line added and nothing else changed:

| Edit | Contract | keccak256 of runtime (immutables zeroed) before | after | Executable part (all but the last 53 bytes) |
|---|---|---|---|---|
| `src/StealthDelegate.sol`, notice on `pull` | StealthDelegate (pinned) | 0x9de4e7f6...1ddc3 (= pin) | 0xb7f23d3d...45c44 | identical |
| `src/sinks/PrivacyPoolsSink.sol`, notice on `refund` | PPForwarder (not pinned) | 0x46e35771...87b2d | 0xd5dd2914...bfa6e | identical |

`scripts/pins-check.sh` after the first edit: `FAIL delegate StealthDelegate ...`, `pins: FAIL`. Both edits were reverted.
Every file in `src/` except `src/sinks/CloneSink.sol`, `src/sinks/PrivacyPoolsSink.sol`, `src/sinks/vendor/LibClone.sol`
and `src/testnet/TestTokens.sol` is part of the metadata of at least one pinned contract, and the other four change
their own contracts' runtime code the same way. So the docs below are proposals, to be applied in the next build
that changes runtime code anyway (the owner regenerates `pins.json` for that build).

## Method

For each deployable contract in `src/`, every function in the ABI (public state variable getters included) was
checked against the compiler's `userdoc` and `devdoc` output in the forge artifact (`metadata.output`). A function
counts as documented when it has any NatSpec tag (`@notice`, `@dev`, `@param` or `@return`). Plain `//` comments do
not count. Result: 98 of 136 ABI functions have no NatSpec.

## Functions without NatSpec

| Contract | ABI functions | Without NatSpec |
|---|---:|---|
| StealthForwarder | 13 | `wire`; views: `DOMAIN_SEPARATOR`, `WITHDRAWAL_TYPEHASH`, `executedAt`, `hashWithdrawal`, `params`, `permit2`, `registry`, `tank` |
| RelayerRegistry | 25 | `register`, `addBond`, `setPolicy`, `withdrawBond`, `slashCensored`; views: `DOMAIN_SEPARATOR`, `RECEIPT_TYPEHASH`, `eph`, `forwarder`, `hashReceipt`, `isActive`, `params`, `policies`, `relayers` |
| GasTank | 20 | `depositEth`, `setSigner`, `refund`, `claim`; views: `DOMAIN_SEPARATOR`, `REFUND_DELAY`, `VOUCHER_TYPEHASH`, `accounts`, `eph`, `ephCreditsSoldOnDay`, `forwarder`, `hashVoucher`, `owedEph`, `owedEth`, `params` |
| RelayerParams | 24 | `queue`, `cancel`; views: `BPS`, `MAINNET_EPH_CREDIT_DELAY`, `MAINNET_MIN_TIMELOCK`, `admitted`, `ephCreditsEnabled`, `get`, `governor`, `proposalCount`, `proposals`, `registry` |
| StealthDelegate | 2 | `pull`; view: `forwarder` |
| SampledTwapOracle | 12 | `poke`; views: `SIZE`, `count`, `head`, `lastPrice`, `maxStale`, `maxStepBps`, `minInterval`, `obs`, `source`, `window` |
| V4SpotSource | 3 | views: `poolId`, `spotWeiPerEph`, `stateView` |
| PrivacyPoolsSink | 5 | views: `ENTRYPOINT`, `IMPL` |
| PPForwarder | 3 | `refund`, `ragequit` |
| TestEPH (testnet) | 13 | all 13 (standard ERC-20 and permit surface plus `mint`) |
| TestPlain (testnet) | 13 | 12 (all but `permit`, which it does not have) |
| TestSpot (testnet) | 3 | `set`; views: `owner`, `spotWeiPerEph` |

## Proposed NatSpec for state-changing functions and the main views

Written from the code at 7ba3b18. Apply as `///` lines directly above each function.

StealthForwarder
- `wire`: `@notice One-time link to the registry and the gas tank. Callable once, by the account that deployed this contract.`
- `hashWithdrawal`: `@notice EIP-712 digest of a Withdrawal under this forwarder's domain. The stealth key signs it, and it keys executions.`
- `executedAt`: `@notice Time at which the withdrawal with this digest was executed, 0 if it was not.`

RelayerRegistry
- `register`: `@notice Register the caller as a relayer with a bond of at least MIN_BOND EPH (pulled with transferFrom), the key that signs its Receipts and a hash of its off-chain metadata. Needs admission unless ADMISSION_OPEN is 1.`
- `addBond`: `@notice Add amount EPH to the caller's bond, for example after a slash.`
- `setPolicy`: `@notice Publish the caller's minimum fee in bps and its delivery window for token. The window is at most CHALLENGE_WINDOW_MAX; a challenge keeps the window that was set when it was posted.`
- `withdrawBond`: `@notice After requestExit and UNBOND_DELAY, delete the relayer record and return the remaining bond.`
- `isActive`: `@notice True when the relayer is registered, not ejected, not exiting and its bond is at least activeFloor().`
- `hashReceipt`: `@notice EIP-712 digest of a Receipt (relayer, withdrawal digest, relayBy) that the relayer's signer signs.`
- `slashCensored`: `@notice Slash a relayer whose challenged withdrawal was executed (by anyone) only after the challenge time plus the stored window plus LATE_GRACE, unless the challenge was rebutted. Must land within CLAIM_WINDOW after the challenge time plus the stored window. The caller receives CLAIMANT_REWARD_BPS of the slash.`

GasTank
- `depositEth`: `@notice Add msg.value as ETH credits for integrator. Reverts until ETH credits have been switched live in RelayerParams (GO_LIVE_ETH).`
- `setSigner`: `@notice Set the key that signs vouchers for the caller's account. Zero means the account itself signs.`
- `refund`: `@notice After requestRefund and REFUND_DELAY, pay the caller its ETH credits and EPH reserve and zero the account.`
- `hashVoucher`: `@notice EIP-712 digest of a sponsor voucher, bound to one withdrawal digest.`
- `claim`: `@notice Pay the caller everything it is owed in ETH and EPH for sponsored withdrawals.`

RelayerParams
- `get`: `@notice Current value of parameter p.`
- `queue`: `@notice Governor only. Queue a proposal that anyone may execute after TIMELOCK_DELAY. SET_PARAM values are checked against bounds() here.`
- `cancel`: `@notice Governor only. Drop a queued proposal.`

StealthDelegate
- `pull`: `@notice Forwarder only. Transfer amount of token from this account (the delegating stealth address) to to.`

SampledTwapOracle
- `poke`: `@notice Record one price sample from the source. Anyone may call, at most once per minInterval. The recorded price moves at most maxStepBps from the previous one.`

V4SpotSource
- `spotWeiPerEph`: `@notice Instantaneous price in wei per 1e18 EPH from the pool's slot0 sqrtPriceX96. Meant only as the input of the sampled TWAP.`

PPForwarder
- `refund`: `@notice Recovery address only. Send this clone's whole balance of token (address 0 for ETH) to the recovery address.`
- `ragequit`: `@notice Recovery address only. Ragequit from a pool the Entrypoint has registered for its scope, then send the returned asset to the recovery address.`

Public getters (constants, immutables, mappings) need one `@notice` line each on the state variable; they are left
to the same build.
