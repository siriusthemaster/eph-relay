**Gas: withdraw from a stealth address into a Privacy Pools deposit**

Measured with forge (isolate mode, so each call runs as its own transaction with cold storage) by
test/PrivacyPoolSink.fork.t.sol and test/PrivacyPoolSink.t.sol, on 8.12.2026. Mainnet fork at block 26585076,
real 0xbow Entrypoint 0x6818809EefCe719E480a7526D76bD3e561526b46 and USDC pool 0xb419c2867aB3CBc78921660cB95150d95A94ce86.
Call gas excludes the 21,000 base and calldata cost of the outer transaction.

| Step | Call gas | Note |
|---|---:|---|
| withdrawToSink, USDC permit, real Entrypoint, first deposit for this clone | 737,357 | clone creation, approve, Entrypoint deposit, pool commitment insert |
| withdrawToSink, $EPH permit, mock Entrypoint | 343,253 | the forwarder and clone part alone |
| sponsored withdrawToSink, 7702, mock Entrypoint | 349,417 metered | the tank pays the relayer for the deposit too |

Most of the mainnet cost is inside the pool (Poseidon hashing and the Merkle tree insert). The relayer fee cap
(maxFee and MAX_FEE_BPS) and the voucher cap must leave room for it. Repeat with:

```
MAINNET_FORK_RPC_URL=<archive RPC> MAINNET_FORK_BLOCK=26585076 forge test --match-contract "PrivacyPoolForkTest|PrivacyPoolSinkTest" -vv
```

A pinned `MAINNET_FORK_BLOCK` needs an archive RPC. The public node https://ethereum-rpc.publicnode.com keeps only
recent state and answers `state not available: historical state` for this block (checked 17 Dec 2026). Without
`MAINNET_FORK_BLOCK` the same command against that node forks the latest block and passes, but the gas figures can
then differ from the table above.
