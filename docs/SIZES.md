# Contract sizes (local)

All numbers on this page are **local**: `forge build --sizes` on one machine, not read from devnet or mainnet.

- Source: branch `mainnet-kit` at 7ba3b18, no source change.
- Toolchain: forge 1.10.1 (7c15a1d), solc 0.8.28, evm prague, via_ir, optimizer runs 10000 (`foundry.toml`).
- Limits: runtime code 24,576 bytes (EIP-170), initcode 49,152 bytes (EIP-3860).
- Command: `forge build --sizes --skip test --skip script`.

## Contracts the mainnet kit deploys (pinned in `pins.json`)

The runtime sizes below match the `bytes` field of every entry in `pins.json`, and `scripts/pins-check.sh` passes
on this build. Use % of limit = runtime / 24,576.

| Contract | Runtime (B) | Runtime margin (B) | Use % of limit | Initcode (B) | Initcode margin (B) |
|---|---:|---:|---:|---:|---:|
| StealthForwarder | 13,773 | 10,803 | 56.0 | 14,260 | 34,892 |
| RelayerRegistry | 13,289 | 11,287 | 54.1 | 13,881 | 35,271 |
| RelayerParams | 7,301 | 17,275 | 29.7 | 8,298 | 40,854 |
| GasTank | 6,963 | 17,613 | 28.3 | 7,505 | 41,647 |
| SampledTwapOracle | 2,603 | 21,973 | 10.6 | 2,843 | 46,309 |
| V4SpotSource | 1,251 | 23,325 | 5.1 | 1,413 | 47,739 |
| StealthDelegate | 916 | 23,660 | 3.7 | 1,049 | 48,103 |

The largest one, StealthForwarder, uses 56.0% of the runtime limit. No contract is near either limit.

## Other contracts in `src/` (not pinned)

| Contract | Runtime (B) | Runtime margin (B) | Initcode (B) | Initcode margin (B) |
|---|---:|---:|---:|---:|
| PPForwarder (src/sinks/PrivacyPoolsSink.sol) | 3,115 | 21,461 | 3,141 | 46,011 |
| PrivacyPoolsSink | 1,865 | 22,711 | 5,233 | 43,919 |
| TestEPH (src/testnet) | 3,251 | 21,325 | 4,384 | 44,768 |
| TestPlain (src/testnet) | 2,718 | 21,858 | 3,840 | 45,312 |
| TestSpot (src/testnet) | 494 | 24,082 | 547 | 48,605 |

`CloneSink` and `EIP712` (src/lib) are abstract and the libraries are inlined, so they have no own entry.
Permit2 and the test mocks also show up in the forge table; they are not part of this repo's deploy.
