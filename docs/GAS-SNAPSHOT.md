# Gas snapshot (local)

All numbers on this page are **local**: Foundry test runs on one machine, not devnet and not mainnet. They come
from the test suite's own calls, so Min and Max depend on which paths the tests hit (reverting calls count too).
For receipt-level numbers of whole withdrawal flows see `docs/GAS.md` (local anvil, client e2e).

- Source: branch `mainnet-kit` at 7ba3b18, no source change.
- Toolchain: forge 1.10.1 (7c15a1d), solc 0.8.28, evm prague, via_ir, optimizer runs 10000 (`foundry.toml`).
- Fuzz seed fixed at 1, so fuzz averages in `.gas-snapshot` repeat run to run.

## Files

- `.gas-snapshot` (repo root): gas per test, written by `forge snapshot --fuzz-seed 1`.
  Check a change against it with `forge snapshot --fuzz-seed 1 --check` (or `--diff` to see the deltas).
- The tables below: per-function gas from `forge test --gas-report --fuzz-seed 1` for the contracts listed in
  `gas_reports` in `foundry.toml`.

## Relay entry points (local, forge gas report)

Main entry points: `StealthForwarder.withdraw` and `withdrawToSink`; `RelayerRegistry.register`, `addBond`,
`setPolicy`, `requestExit`, `withdrawBond`, `challenge`, `slashLate`, `slashCensored`, `proveUnexecutable`;
`GasTank.depositEth`, `buyWithEph`, `claim`, `requestRefund`, `refund`; `RelayerParams.queue`, `execute`,
`cancel`; `SampledTwapOracle.poke`; `StealthDelegate.pull`. View functions are listed for completeness.

### GasTank (src/GasTank.sol)

Deployment cost 1,575,275 gas, deployment size 7,633 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| accounts | 8934 | 8934 | 8934 | 8934 | 15 |
| buyWithEph | 25638 | 71215 | 44469 | 230696 | 883 |
| claim | 27565 | 30293 | 27565 | 65579 | 835 |
| depositEth | 27569 | 42199 | 34107 | 51207 | 887 |
| hashVoucher | 1134 | 1134 | 1134 | 1134 | 855 |
| oracle | 2481 | 2481 | 2481 | 2481 | 5 |
| owedEph | 2690 | 2690 | 2690 | 2690 | 4 |
| owedEth | 2712 | 2712 | 2712 | 2712 | 8 |
| refund | 23576 | 46206 | 44657 | 85471 | 801 |
| requestRefund | 23778 | 45336 | 45363 | 45363 | 802 |
| setOracle | 22080 | 22080 | 22080 | 22080 | 2 |
| setSigner | 45389 | 45389 | 45389 | 45389 | 1 |
| settle | 25370 | 25370 | 25370 | 25370 | 1 |

### RelayerParams (src/RelayerParams.sol)

Deployment cost 1,965,693 gas, deployment size 8,458 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| admitInitial | 22780 | 37606 | 24658 | 72636 | 9 |
| admitted | 2391 | 2391 | 2391 | 2391 | 162 |
| bounds | 652 | 794 | 806 | 938 | 39878 |
| bountyPool | 2289 | 2289 | 2289 | 2289 | 41 |
| cancel | 24153 | 32448 | 26357 | 42693 | 1287 |
| ephCreditDelay | 312 | 312 | 312 | 312 | 1 |
| ephCreditsEnabled | 2631 | 2631 | 2631 | 2631 | 1 |
| ephCreditsOpen | 488 | 2942 | 2961 | 2961 | 894 |
| ethCreditsLiveAt | 2760 | 2760 | 2760 | 2760 | 890 |
| ethCreditsOnly | 296 | 296 | 296 | 296 | 1 |
| execute | 30563 | 52315 | 57018 | 108276 | 5617 |
| get | 831 | 2827 | 2831 | 2831 | 83318 |
| governor | 2310 | 2310 | 2310 | 2310 | 258 |
| minTimelock | 246 | 246 | 246 | 246 | 1 |
| proposalCount | 2591 | 2591 | 2591 | 2591 | 1628 |
| proposals | 9037 | 9037 | 9037 | 9037 | 490 |
| queue | 24546 | 85333 | 104673 | 142224 | 8226 |
| wire | 24037 | 44285 | 44361 | 44373 | 268 |
| wireTank | 22080 | 43920 | 44155 | 44155 | 268 |

### RelayerRegistry (src/RelayerRegistry.sol)

Deployment cost 2,911,283 gas, deployment size 13,977 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| activeFloor | 10543 | 10543 | 10543 | 10543 | 1 |
| addBond | 23737 | 45767 | 48642 | 48726 | 252 |
| challenge | 34640 | 64939 | 34700 | 2935700 | 306 |
| challengeRebutted | 2917 | 2917 | 2917 | 2917 | 288 |
| challengedAt | 2735 | 2735 | 2735 | 2735 | 298 |
| excusedAt | 2996 | 2996 | 2996 | 2996 | 2 |
| governanceSlash | 22780 | 22780 | 22780 | 22780 | 1 |
| hashReceipt | 928 | 928 | 928 | 928 | 1095 |
| isActive | 7399 | 14520 | 15326 | 17826 | 34 |
| policies | 2696 | 2696 | 2696 | 2696 | 1 |
| proveUnexecutable | 34670 | 43775 | 37249 | 180430 | 242 |
| register | 24670 | 67144 | 25102 | 141721 | 353 |
| relayers | 7000 | 7000 | 7000 | 7000 | 6250 |
| requestExit | 23725 | 27142 | 23750 | 34105 | 247 |
| setPolicy | 24245 | 37365 | 37440 | 54540 | 272 |
| slashCensored | 24406 | 26785 | 24430 | 147941 | 4848 |
| slashLate | 27350 | 43044 | 44419 | 152343 | 1103 |
| withdrawBond | 28149 | 33130 | 28176 | 56533 | 297 |

### StealthDelegate (src/StealthDelegate.sol)

Deployment cost 251,267 gas, deployment size 1,081 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| forwarder | 175 | 175 | 175 | 175 | 1 |
| pull | 22210 | 23538 | 23470 | 24280 | 257 |

### StealthForwarder (src/StealthForwarder.sol)

Deployment cost 3,011,132 gas, deployment size 14,324 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| WITHDRAWAL_TYPEHASH | 420 | 420 | 420 | 420 | 257 |
| executedAt | 2424 | 2424 | 2424 | 2424 | 2334 |
| executions | 2554 | 2554 | 2554 | 2554 | 2248 |
| hashWithdrawal | 1310 | 1318 | 1310 | 1581 | 16120 |
| permit2 | 201 | 201 | 201 | 201 | 772 |
| probe | 31520 | 31520 | 31520 | 31520 | 1 |
| wire | 24399 | 66442 | 66616 | 66616 | 244 |
| withdraw | 36330 | 67701 | 41842 | 176794 | 7035 |
| withdrawToSink | 41440 | 333828 | 343308 | 347998 | 272 |

### SampledTwapOracle (src/oracle/SampledTwapOracle.sol)

Deployment cost 613,501 gas, deployment size 3,003 bytes (initcode, from the gas report).

| Function | Min | Avg | Median | Max | Calls |
|---|---:|---:|---:|---:|---:|
| poke | 26377 | 65780 | 65752 | 94487 | 554 |
| twapWeiPerEph | 2399 | 65614 | 84721 | 84721 | 17 |
