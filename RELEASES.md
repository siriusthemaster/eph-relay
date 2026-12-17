# Release records

eph-relay has no npm package, git tag or GitHub release. What is published is the contract code on Ethereum mainnet, listed in `deployments/mainnet.json`. This file records which code that is and how it was checked, the way `pins.json` pins it.

Maintainer: Sirius (@siriusthemaster)

## v2 mainnet deployment (11 Dec 2026)

| | |
|---|---|
| Addresses | `deployments/mainnet.json` (chain id 1), recorded in commit `122311338211122c256fa95395fa259c68c8f122`, blocks 26608649 to 26608663 per that commit message |
| Source | `src/` at `1223113`, byte-identical to `src/` on `mainnet-kit` at `5d64ef696aaca868651606b225db0a89c0c8450e` (`git diff 1223113 mainnet-kit -- src foundry.toml lib` is empty; only `foundry.lock` differs, by the permit2 and solmate entries) |
| Build | solc 0.8.28, evm `prague`, via IR, optimizer 10000 runs (`foundry.toml`, `pins.json`) |
| Pins | `pins.json`: masked runtime codehash per contract, `maskedCodehash = keccak256(runtime code with immutable slots zeroed)` |

| Contract | Address | Runtime bytes | maskedCodehash (pinned) | extcodehash on chain |
|---|---|---|---|---|
| RelayerParams | `0xA6A91780E87931BE12a1bc714800C9223e71F560` | 7301 | `0xca5c0d0f1fff5831f30ff131f204a38737abea212210afd082b9eb5aa7d49ea5` | `0x6deac26e65f3dae521a0eee711e39e34ceede932f40b8e3040c6a3854b919126` |
| StealthForwarder | `0x73eae173b01a24A0666c2d184Ac6f2B50D539631` | 13773 | `0x6ed08e90fcd4ca562dba003bb303930e489faa4332693a6d4e1fd54ca1afab5e` | `0x0206e5218f1089e9e4ffaae8a2ba6c187159ad072e7377374e08a43f33bf4611` |
| RelayerRegistry | `0x75925D79Dcbeda7549d8b22655a643ea0c079464` | 13289 | `0xf6497418eca747eb3a9dd1d6fcd721bf9f93da2bbe14359f016431c829658b8e` | `0x367ea0143fa9b4c871305c85c1c10e963589540764922af2cd9668376f973b75` |
| GasTank | `0x6aBd155D1a2A1c2f366DeeA71019c143c23Ca7A3` | 6963 | `0x3b84b3434808ba77561fb41103e4010f97c60f042cdfda44e39446b05126b7b4` | `0x5eaed6c9850789e688dc1a074b69349e2b3dfe92ab2c343f43e4a226a76e030a` |
| StealthDelegate | `0x17DBffCC2b843e047A9e79fb576f87e9B3563A48` | 916 | `0x9de4e7f6f79e424b9f5b6887aa27dd6443d6c9c63792bd2cb422fdae3dd1ddc3` | `0x0f12bb0301f3fb95f2c221fc591a106038a90b3fa45b2d83da99376ed31c52c6` |
| V4SpotSource | `0xB339609000417454f00042DEc2cae7F13005A8f0` | 1251 | `0x8d35622f497a6feae5e4e1a7f8882be071ff097c6194e0f51cd5a612bfec22fa` | `0x425ef0783c18de60d6feaa25a4ba4c339e2538a5805a61d35e1c5249099a4520` |
| SampledTwapOracle | `0xA6cbE33430E5B81e47c358196e85fc8Fb0316Fe8` | 2603 | `0x9907e70c8024603ef3c948c0e02621dad482b76c2d4f47094385e3b4e5518f2f` | `0xceae531697407a1c338f0e5535e4b3adbb1b2136948a531fb286c654ed94fe37` |

### How this record was made (17 Dec 2026)

1. On chain: `node scripts/pins.mjs onchain deployments/mainnet.json <public RPC>` (read-only `eth_getCode`) printed `ok` for all seven contracts and `pins: OK`. The extcodehash column is from that run.
2. From source: a fresh clone of `mainnet-kit` at `5d64ef6`, `git submodule update --init --recursive`, then `scripts/pins-check.sh` (`forge build` and `node scripts/pins.mjs check`) printed `ok` for all seven contracts and `pins: OK`. So a local build gives the same masked runtime code as the chain.
3. The submodules must be initialised recursively. A first build with only the top-level submodules gave the same sizes but other hashes for all seven contracts: the CBOR metadata hash at the end of the code differs (checked byte by byte for StealthDelegate), because the nested libraries under `lib/permit2/lib` change the compiler input.

### What this does not prove

- The masked hash zeroes the immutable slots. That the immutables (governor, wiring, oracle and pool addresses) hold the intended values is checked separately (`40-post-deploy-check.sh`), not here.
- `pins.json` names `sourceCommit` `8bc5d0ecfbd536c1462f564fe9bffa9a8271ac1e`. That commit is not on `mainnet-kit`, and its `src/RelayerParams.sol` lacks `admitInitial`, so it cannot be the exact source of the pinned code. The source that matches is the one in the table above. The field is left as it is here; correcting it is a pins change for the owner.
- A matching runtime hash shows the deployed code equals a build of these sources with these settings. It does not show the code is correct or safe. No audit is implied.
