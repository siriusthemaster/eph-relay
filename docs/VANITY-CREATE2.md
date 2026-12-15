# CREATE2 vanity addresses for eph-relay v3 (prepared 12 Dec 2026, nothing deployed)

## What a leading-zero address saves, measured

Every time an address is passed **as an argument in calldata** (for example `approve(spender, amount)`, a router hop, a token list), its leading zero bytes are zero bytes of calldata. Calldata costs 4 gas per zero byte and 16 per non-zero byte (EIP-2028), so each leading zero byte saves 12 gas per occurrence. When a transaction pays the EIP-7623 calldata floor (10 gas per token, a non-zero byte is 4 tokens), each zero byte saves 30 gas.

It saves nothing when the address is only the transaction's `to`, a storage value, an EIP-712 domain field, or an EIP-7702 authorization target.

Measured on a local anvil (`script/vanity/measure-calldata-gas.sh`, `approve(address,uint256)`-shaped calldata, 68 bytes):

| hardfork | target | spender leading zero bytes | gasUsed | saved vs 0 |
|---|---|---|---|---|
| osaka (mainnet rules today) | contract (standard pricing) | 0 | 23,838 | |
| osaka | contract (standard pricing) | 3 | 23,802 | 36 = 3 x 12 |
| osaka | contract (standard pricing) | 4 | 23,790 | 48 = 4 x 12 |
| osaka | EOA (calldata floor) | 0 | 22,580 | |
| osaka | EOA (calldata floor) | 3 | 22,490 | 90 = 3 x 30 |
| osaka | EOA (calldata floor) | 4 | 22,460 | 120 = 4 x 30 |
| amsterdam (Glamsterdam rules) | both | 0, 3 or 4 | 19,352 | 0 |

Glamsterdam schedules EIP-7976 (EIP-7773, "Scheduled for Inclusion"): the floor becomes 64 gas per calldata byte, zero or not. A small transaction like this one sits on that floor, so the zero bytes stop saving anything there. Standard 4/16 pricing is unchanged by EIP-7976, so calldata-light transactions that do real work still save 12 gas per zero byte.

Honest size of the win: tens of gas per call that passes the address. It is a polish and a signal, not a cost lever.

## Mining

```
script/vanity/mine.sh <Contract> "<constructor sig>" [args...] -- --zeros N [--deployer 0x..] [--caller 0x..]
```

The script builds, computes the init code hash (creation code plus ABI-encoded constructor args), runs `cast create2` on all cores, recomputes the address twice (`cast create2 --salt` and `keccak256(0xff ++ deployer ++ salt ++ initCodeHash)[12:]`), checks the prefix, and writes `deployments/vanity-candidates/<Contract>.json`. It sends nothing.

Measured on this 8-core box: 3 zero bytes in 2.4 s, 4 zero bytes in 68.6 s (one run each; the search is random, so expect large variance: 4 bytes is 2^32 tries on average, each further byte is 256 times more work). Example candidate (StealthDelegate with the v2 forwarder as argument, not deployed): salt `0x784b4668851042420a06543f1e106f8b872f2ba29f44e812d43b3b0fe1a48631` gives `0x000000005fb6C95F24405d439A3b7D74433E53fD` through the factory `0x4e59b44847b379578588920cA78FbF26c0B4956C`. `test/VanityCreate2.t.sol` deploys it through the real factory runtime code (EIP-7997) and checks the address.

## Blocker before a v3 vanity deploy

`RelayerParams` and `StealthForwarder` record `_deployer = msg.sender` in the constructor and allow `wire()` / `admitInitial()` only from it. Through a public CREATE2 factory `msg.sender` is the factory, so the deployer EOA is locked out forever (`test_publicFactoryBecomesDeployer_wireIsLocked`). Options, to decide before v3:

1. Constructor argument `deployer_` instead of `msg.sender`. Front-running the factory call then only deploys the same contract with the same deployer, which is harmless, but `deployer_` must be in the init code, so mine after fixing it.
2. Our own deploy-and-wire factory that CREATE2-deploys every contract and wires them in one transaction (it is the `_deployer`). Mine with `--deployer <our factory>`.

Contracts reference each other in constructors (params, then forwarder, registry, tank, delegate), so salts are mined in that order with the predicted addresses of the earlier ones as arguments.

## Side note found while reading

`StealthForwarder` charges the integrator `msg.data.length * 16` gas for calldata (`tank.settle`). That is the non-zero byte price for every byte: it overcharges zero bytes under standard pricing and undercharges floor-priced calls today (40 gas per non-zero byte) and after EIP-7976 (64 per byte). Worth a look in v3; not changed here.

## Decision for v3 (12 Dec 2026): explicit deployer argument

Option 1 is implemented on `feat/2026-12-12-v3-explicit-deployer`. `RelayerParams` and `StealthForwarder` take `deployer_` as their last constructor argument (zero is refused) and gate `admitInitial()`, `wire()`, `wireTank()` and the forwarder's `wire()` on it instead of `msg.sender`. `script/DeployMainnet.s.sol` and `script/DeploySepolia.s.sol` pass the broadcasting address, so a plain deploy behaves as before.

`test/VanityCreate2.t.sol` checks that, through the public factory, the named deployer can wire and the factory cannot. It also checks that a replayed (front-run) factory call lands at the same address with the same deployer and is harmless, that a different deployer gives a different address, and that a zero deployer is refused.

Mine v3 salts only after this change, with the final constructor args (the deployer is part of the init code). The v2 contracts on mainnet keep the old constructor, so `script/mainnet/50-etherscan-verify.sh` stays as it is for v2.
