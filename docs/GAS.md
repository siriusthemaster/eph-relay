**Gas table**

Measured by `client/scripts/e2e-anvil.ts` on a local anvil with Prague rules (EIP-7702 on), from real
transaction receipts. Each recipient is a fresh address. Glamsterdam repricing (Hoodi on 15.12) is not
modelled here: anvil does not implement it yet, and first transfers to fresh addresses will cost more after it.

| Step | Gas used | Note |
|---|---:|---|
| deploy StealthForwarder | 1,528,163 | one time |
| deploy RelayerRegistry | 2,343,322 | one time |
| deploy GasTank | 1,512,586 | one time |
| deploy RelayerParams | 1,596,778 | one time |
| deploy StealthDelegate | 251,267 | one time |
| deploy SampledTwapOracle | 613,501 | one time |
| RelayerRegistry.register (bond 1,000,000 EPH) | 139,724 | after approve |
| RelayerRegistry.setPolicy | 54,446 |  |
| baseline: main wallet sends gas ETH to stealth (leak H5) | 21,000 | links the two addresses |
| baseline: stealth sends token itself | 44,518 | second tx, same link |
| withdraw: EIP-2612 permit, $EPH, fee to relayer | 137,943 | one tx, stealth holds no ETH |
| withdraw: EIP-7702 first use (type 4 tx + authorization) | 149,595 | token without permit |
| withdraw: EIP-7702 already delegated | 105,170 | second token or payment |
| setup: Permit2 approval by the token holder (one time) | 44,412 | only if not already approved |
| withdraw: Permit2 batch signature transfer | 141,193 |  |
| withdraw: sponsored by ETH credits, 7702 first use | 183,751 | user pays 0; tank paid relayer for 168645 gas |
| SampledTwapOracle.poke | 65,752 | keeper, once per minute or less |
| GasTank.buyWithEph (TWAP read, rate locked) | 220,877 |  |
| withdraw: sponsored by EPH credits, 7702 first use | 189,129 | relayer paid in EPH at locked rate |
| withdraw: sponsored by ETH credits, already delegated | 144,139 | tank paid relayer for 171145 gas |
| GasTank.claim (relayer, ETH + EPH) | 48,606 |  |
| watcher executes the late withdrawal itself | 127,058 | earns the fee |
| RelayerRegistry.slashLate | 149,323 | 2% of MIN_BOND, 10% to the prover, rest to the bounty pool |
| RelayerRegistry.addBond (top up after a slash) | 48,610 |  |
| RelayerRegistry.challenge (posts request on-chain) | 103,795 | from an unlinked address |
| relayer answers the challenge in time | 109,995 | no slash |

**Sponsored metering check**

The tank pays the relayer for (metered execution gas + 16 gas per calldata byte + SPONSOR_OVERHEAD_GAS) at the
transaction gas price, capped by the voucher. Positive means the relayer is paid a little more than it spent.

| Case | Gas used | Gas paid by tank | Difference |
|---|---:|---:|---:|
| ETH credits, 7702 first use | 183,751 | 168,645 | -15,106 |
| ETH credits, already delegated | 144,139 | 171,145 | 27,006 |

Privacy Pools withdrawals (withdrawToSink) are measured on a mainnet fork, see docs/GAS-privacy-pools.md.

Generated 08/12/2026, 10:54:34 (Bratislava time).
