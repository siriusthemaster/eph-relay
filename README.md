**eph-relay**

Relayer network and gas tank for ephemeral stealth withdrawals. eph-relay v2.1 is live on Ethereum mainnet since 17 Dec 2026, 20:40 CET. Activation tx: [0x9393b43361df8c07240d68de55a43671a1c536b4f15eb6651be375d7f260c9a0](https://etherscan.io/tx/0x9393b43361df8c07240d68de55a43671a1c536b4f15eb6651be375d7f260c9a0) (block 26652215). ETH credits are live. Independent review is being scoped, not done yet.

The mainnet launch code, CI and contributor rules live on the `mainnet-kit` branch. Older branches such as `feat/withdraw-to-privacy-pool` carry earlier code without CI; clone or check out `mainnet-kit` to get what is deployed.

**For wallet integrators**

A stealth address that received tokens but no ETH has no gas to move them. With eph-relay it can withdraw those tokens with zero ETH on the address: the stealth key signs the withdrawal once, off chain, and a bonded relayer submits it and pays the gas. No funding transaction is needed, so nothing links the stealth address back to the user's main wallet. The forwarder never holds user funds.

- Integration guide (one day): https://eph.money/docs/one-day-integration
- Contracts: StealthForwarder `0xC222b675EfA9aF8F0d4928a68855B6D41bc04C40` executes signed withdrawals; RelayerRegistry `0x04e7aC5b1eE207E8576D8446D38EA1DC1d25EF4c` holds relayer bonds, receipts and slashing; GasTank `0xBc458A3714aa5c5Dbde58f05CB93bc03022a888C` holds prepaid gas credits for sponsored withdrawals; RelayerParams `0xEc1933F83b859d63774e03b8cC768cE272FbB49E` holds governed parameters. The full verified list is in Deployments below and in deployments/mainnet.json.
- Client: `client/` has viem wallet helpers that build and sign withdrawals, and a minimal relayer.

**Quick start**

```
git clone --recurse-submodules https://github.com/siriusthemaster/eph-relay
cd eph-relay
forge build
forge test
cd client && npm install && npx tsx --test test/*.test.ts
```

**Security / disclosure**

Independent review is being scoped, not done yet. Please report security issues privately to devs@ephemeral.money and do not open a public issue for them. Include the affected contract or file, steps to reproduce, and the impact.

- SPEC.md: design, slashing, governance, threat model, roadmap
- docs/GAS.md: gas table from a local anvil run

**Try to break it**

Try to find a way to break eph-relay: steal tokens from a stealth address, get a withdrawal executed without the stealth key's signature, replay or redirect one, drain the gas tank, or get an honest relayer slashed. Please try on Sepolia or on a local fork only (see the rules below).

- Report: send what you find privately to devs@ephemeral.money as a security report. Do not open a public issue for it. Include the affected contract or file, the commit or deployment, steps to reproduce (a failing test or a script is ideal), and what an attacker gains.
- Credit: a valid security report gets public credit in this repository, unless the reporter prefers to stay anonymous. Security reports are handled for credit only. There is no reward or payment for them.
- Review status: Independent review of eph-relay is being scoped.

Scope:

- The contracts in src/ that are deployed on Ethereum mainnet and Sepolia: StealthForwarder, StealthDelegate, RelayerRegistry, GasTank, RelayerParams and the oracle contracts (addresses in the Deployments tables below).
- The sink contracts in src/sinks/, which are not deployed on mainnet.
- The relayer and wallet client in client/, including the HTTP relay server and the challenge watcher.
- The deploy scripts in script/, where a flaw could deploy or wire the wrong code.

Out of scope:

- Attacks on Ethereum mainnet, or on any real user, relayer or third party.
- Third-party code this repository does not control: tokens, Permit2, RPC providers, wallets, and the Privacy Pools contracts behind the sinks.
- Limits already written down in SPEC.md or in the contract comments, unless you show a larger impact than the text admits.
- Reports from automated scanners with no working proof, gas optimizations, and style issues.
- Social engineering, phishing, or attacks on the accounts or infrastructure of maintainers.

Rules (safe harbor style):

- Test only on Sepolia, on a local chain (anvil), or on a local fork of mainnet. Never send attack transactions to the mainnet contracts, and never move, freeze or put at risk funds that are not yours.
- Do not degrade the service for users or relayers, and do not spam public networks.
- Give us reasonable time to fix a valid report before you publish it.
- Act in good faith and only as far as you need to show the problem.

**Mainnet deployment (v2.1, 15 Dec 2026; replaces the 11 Dec 2026 v2 and 9 Dec 2026 v1 deployments)**

v2.1 deployed on Ethereum mainnet on 15 Dec 2026 from deployer 0x776AC9f9dc302ca31f5bfb174F0B4B811c1683eC and activated on 17 Dec 2026 (block 26652215). Addresses are in deployments/mainnet.json and in the table below.

**Deployments**

One row per contract: its code on Etherscan and its source on Sourcify. Checked on 19 Dec 2026 against the Etherscan v2 `getsourcecode` API and the Sourcify v2 API. Every Sepolia row and the mainnet RelayerParams, StealthDelegate, SampledTwapOracle, V4SpotSource and Safe rows are verified on Etherscan. The mainnet StealthForwarder, RelayerRegistry and GasTank rows are pending Etherscan verification. Sourcify shows RelayerParams, RelayerRegistry and GasTank as a match; StealthForwarder is not on Sourcify yet. Mainnet addresses are in deployments/mainnet.json, Sepolia addresses in deployments/sepolia.json.

| Network | Contract | Address | Etherscan | Sourcify |
| --- | --- | --- | --- | --- |
| Ethereum | RelayerParams | `0xEc1933F83b859d63774e03b8cC768cE272FbB49E` | [verified](https://etherscan.io/address/0xEc1933F83b859d63774e03b8cC768cE272FbB49E#code) | [match](https://repo.sourcify.dev/1/0xEc1933F83b859d63774e03b8cC768cE272FbB49E) |
| Ethereum | StealthForwarder | `0xC222b675EfA9aF8F0d4928a68855B6D41bc04C40` | pending | pending |
| Ethereum | RelayerRegistry | `0x04e7aC5b1eE207E8576D8446D38EA1DC1d25EF4c` | pending | [match](https://repo.sourcify.dev/1/0x04e7aC5b1eE207E8576D8446D38EA1DC1d25EF4c) |
| Ethereum | GasTank | `0xBc458A3714aa5c5Dbde58f05CB93bc03022a888C` | pending | [match](https://repo.sourcify.dev/1/0xBc458A3714aa5c5Dbde58f05CB93bc03022a888C) |
| Ethereum | StealthDelegate | `0x9b638914f748BB16Bd165e939c8818faafdde0Cb` | [verified](https://etherscan.io/address/0x9b638914f748BB16Bd165e939c8818faafdde0Cb#code) | [exact match](https://repo.sourcify.dev/1/0x9b638914f748BB16Bd165e939c8818faafdde0Cb) |
| Ethereum | SampledTwapOracle (oracle) | `0x772a6ce6f65097accb65a1FD29bBA65146a562F4` | [verified](https://etherscan.io/address/0x772a6ce6f65097accb65a1FD29bBA65146a562F4#code) | [exact match](https://repo.sourcify.dev/1/0x772a6ce6f65097accb65a1FD29bBA65146a562F4) |
| Ethereum | V4SpotSource (oracle spot source) | `0x75c346C077f2A530BC7d81c33431eC0D92CFE74b` | [verified](https://etherscan.io/address/0x75c346C077f2A530BC7d81c33431eC0D92CFE74b#code) | [exact match](https://repo.sourcify.dev/1/0x75c346C077f2A530BC7d81c33431eC0D92CFE74b) |
| Ethereum | Safe 2 of 3 (governor and bounty pool) | `0x52411Ff527c9d9F8d7EC84Aa553D287328111C09` | [verified](https://etherscan.io/address/0x52411Ff527c9d9F8d7EC84Aa553D287328111C09#code) | [match](https://repo.sourcify.dev/1/0x52411Ff527c9d9F8d7EC84Aa553D287328111C09) |

| Network | Contract | Address | Etherscan | Sourcify |
| --- | --- | --- | --- | --- |
| Sepolia | RelayerParams | `0x9C5A055761Dd5361dC406d6B724566940147a7E0` | [verified](https://sepolia.etherscan.io/address/0x9C5A055761Dd5361dC406d6B724566940147a7E0#code) | [exact match](https://repo.sourcify.dev/11155111/0x9C5A055761Dd5361dC406d6B724566940147a7E0) |
| Sepolia | StealthForwarder | `0x047058f5b7E72117678fdEd23bfc9A026d73D541` | [verified](https://sepolia.etherscan.io/address/0x047058f5b7E72117678fdEd23bfc9A026d73D541#code) | [exact match](https://repo.sourcify.dev/11155111/0x047058f5b7E72117678fdEd23bfc9A026d73D541) |
| Sepolia | RelayerRegistry | `0xD4Cbf9D6eDb57B10A2c1D19372591F2AEA0B1128` | [verified](https://sepolia.etherscan.io/address/0xD4Cbf9D6eDb57B10A2c1D19372591F2AEA0B1128#code) | [exact match](https://repo.sourcify.dev/11155111/0xD4Cbf9D6eDb57B10A2c1D19372591F2AEA0B1128) |
| Sepolia | GasTank | `0x40a4B5b4d2F8Cf00457FF40f8e5C9B934a261e9C` | [verified](https://sepolia.etherscan.io/address/0x40a4B5b4d2F8Cf00457FF40f8e5C9B934a261e9C#code) | [exact match](https://repo.sourcify.dev/11155111/0x40a4B5b4d2F8Cf00457FF40f8e5C9B934a261e9C) |
| Sepolia | StealthDelegate | `0x812312156f17B5e2fe677627180d89c6b90e4A66` | [verified](https://sepolia.etherscan.io/address/0x812312156f17B5e2fe677627180d89c6b90e4A66#code) | [exact match](https://repo.sourcify.dev/11155111/0x812312156f17B5e2fe677627180d89c6b90e4A66) |
| Sepolia | SampledTwapOracle (oracle) | `0x02B2ecEa7dF76cC75b8C5Dd4F83Cd413fCE869df` | [verified](https://sepolia.etherscan.io/address/0x02B2ecEa7dF76cC75b8C5Dd4F83Cd413fCE869df#code) | [exact match](https://repo.sourcify.dev/11155111/0x02B2ecEa7dF76cC75b8C5Dd4F83Cd413fCE869df) |
| Sepolia | TestSpot (oracle spot source, testnet) | `0x72Cd7E5849f67ab774698322ddc29aF092Dd8568` | [verified](https://sepolia.etherscan.io/address/0x72Cd7E5849f67ab774698322ddc29aF092Dd8568#code) | [exact match](https://repo.sourcify.dev/11155111/0x72Cd7E5849f67ab774698322ddc29aF092Dd8568) |
| Sepolia | TestEPH (testnet bond token) | `0x4F405B4468b3D041444cB933cf6Ea24c06330139` | [verified](https://sepolia.etherscan.io/address/0x4F405B4468b3D041444cB933cf6Ea24c06330139#code) | [exact match](https://repo.sourcify.dev/11155111/0x4F405B4468b3D041444cB933cf6Ea24c06330139) |
| Sepolia | TestPlain (testnet token without permit) | `0x8359d1D578C2Db66665a5b740EDe9D4A7c493171` | [verified](https://sepolia.etherscan.io/address/0x8359d1D578C2Db66665a5b740EDe9D4A7c493171#code) | [exact match](https://repo.sourcify.dev/11155111/0x8359d1D578C2Db66665a5b740EDe9D4A7c493171) |

The v1 (9 Dec 2026) and v2 (11 Dec 2026) mainnet contracts are superseded and not listed. The Safe row is its SafeProxy, verified as such.

Launch state: v2.1 ETH credits are live since 17 Dec 2026, 20:40 CET, when the timelocked GO_LIVE_ETH proposal executed on the v2.1 RelayerParams ([activation tx](https://etherscan.io/tx/0x9393b43361df8c07240d68de55a43671a1c536b4f15eb6651be375d7f260c9a0), block 26652215). The two initial relayers 0x199734feE040CEB0853246d8f96713A5E93d1990 and 0x4E89F34c8560C5a52B887b373bD0ba5b17fDE128 were admitted at deploy (admitInitial) and each bonded 1,000,000 EPH on 11 Dec 2026 (RelayerRegistry.register, so the registry holds 2,000,000 EPH; read on chain at block 26,629,534 on 14 Dec 2026). EPH credits stay closed until at least 30 days after ETH credits went live and a separate timelocked vote opens them. Independent review is being scoped, not done yet. The Privacy Pools sinks (src/sinks/) are not deployed on mainnet.

**Run**

```
forge build
forge test
cd client && npm install
npx tsx --test test/*.test.ts
npx tsx scripts/e2e-anvil.ts
```

forge test runs 235 tests (checked 16 Dec 2026), including 8 invariant properties. 3 more mainnet fork tests are skipped unless MAINNET_FORK_RPC_URL is set. The client has 66 tests (checked 16 Dec 2026); they need the forge build output, two of them start a local anvil, none needs a public network. They cover signing, fees and expiry, the relay server with its strict routing, and the challenge watcher. The e2e script does a full local run on anvil (Prague rules) and writes docs/GAS.md.

The end-to-end script starts its own anvil and generates fresh keys for every actor. It reads no keystore and touches no public network.

**Layout**

- src/StealthForwarder.sol: signed withdrawals, permit, Permit2 and EIP-7702 pull modes, one withdrawal per transaction; probe() dry run used by the registry for RELAY-01 challenges
- src/sinks/: PrivacyPoolsSink and CloneSink (vendored from 7702-receive), for withdrawToSink straight into a 0xbow Privacy Pools deposit (SPEC section 4a)
- src/StealthDelegate.sol: EIP-7702 delegation target, pull() for the forwarder only
- src/RelayerRegistry.sol: $EPH bonds, receipts, standing policies, slashing by proof of execution; RELAY-01 fix: challenges only for executable withdrawals, proveUnexecutable() rebuttal, activeFloor()
- src/GasTank.sol: ETH value credits bought with ETH or $EPH, vouchers, relayer payouts
- src/RelayerParams.sol: governed parameters, hard bounds, timelock
- src/oracle/: sampled TWAP and Uniswap v4 spot source
- src/testnet/: Sepolia only test token with permit (tEPH), a token without permit, a settable price source
- script/DeploySepolia.s.sol: Sepolia deploy script (refuses any other chain id)
- script/check-funded.sh, verify-sepolia.sh, run-sepolia.sh: funding check, post-deploy checks, one command run
- client/scripts/smoke-sepolia.ts: post-deploy end-to-end smoke test
- client/: viem wallet helpers and a minimal relayer; client/src/pool.ts builds a withdrawal into a Privacy Pools deposit

**Withdraw into Privacy Pools (fork only)**

```
MAINNET_FORK_RPC_URL=https://ethereum-rpc.publicnode.com forge test --match-contract PrivacyPoolForkTest -vv
```

This forks Ethereum, gives a fresh stealth address 1,000 USDC with deal, and runs withdrawToSink through the real Entrypoint 0x6818809EefCe719E480a7526D76bD3e561526b46 into the USDC pool. It sends nothing to any network.

**Launch rules enforced in code**

- Slashed EPH goes to a bounty pool address that only changes through the timelock. Nothing is burned.
- ETH credits start only after a timelocked go-live. EPH credits can be enabled only 30 days after that (immutable delay), and on chain id 1 the constructor refuses a shorter delay or a timelock under 2 days.
- Every relayer, ephemeral's own included, goes through the same admission and posts the same bond.

**Sepolia**

The testnet-only key lives in `.env.sepolia` (gitignored, mode 600). It is the only key used here. Never reuse it anywhere else, and never put an existing keystore next to it.

```
./script/check-funded.sh
./script/run-sepolia.sh
```

check-funded.sh prints the deployer address and balance. run-sepolia.sh refuses to broadcast until the address holds at least 0.06 Sepolia ETH (0.1 recommended). It then deploys, checks the wiring, tries Sourcify verification and runs the smoke test, which takes about 15 minutes of real time because of the timelock and the EPH credit gate. The report is written to docs/SEPOLIA_SMOKE.md.

License: [MIT](LICENSE).

**Mainnet kit**

See docs/MAINNET_KIT.md and script/mainnet/. Deploy script: script/DeployMainnet.s.sol (chain id 1 only). Fork rehearsal: client/scripts/smoke-mainnet-fork.ts.

**Challenge watcher (relayer daemon)**

`client/src/watcher.ts` watches `RelayerRegistry.Challenged` for one relayer and answers every challenge before
its window plus `LATE_GRACE` ends: while the withdrawal is executable it relays it (the honest answer); once it
is not (stealth drained, permit or delegation revoked) it posts `proveUnexecutable`, so the bond cannot be
slashed. Transient RPC errors are retried with capped exponential backoff and jitter, the gas limit is capped
(`MAX_GAS`), and the gas price is capped (`MAX_FEE_GWEI`), with a higher cap only in the last 10 minutes
(`URGENT_MAX_FEE_GWEI`). Run it with `npm run watch` in `client/` (see `client/scripts/watch-challenges.ts`;
chain 1 needs `ALLOW_MAINNET=1`). Tests: `client/test/watcher.test.ts` (state machine) and
`client/test/watcher.anvil.test.ts` (real contracts on a local anvil).

**HTTP relay server**

`client/src/server.ts` (entry `client/scripts/serve.ts`) is a small HTTP front end for the same relayer key as the
watcher. No new dependencies (node:http + viem).

- `GET /health` -> `{ ok, chainId, relayer, contracts, uptimeSec }`
- `GET /health` also returns `{ version, registry, lastBlockSeen, lastSuccessfulRelayAt, uptimeSeconds }`. It is read-only, cached for 15 s, and allows browser reads from `https://eph.money`. `lastBlockSeen` is cached for 12 s; a node that does not answer within 2 s gets the last known block (or null), so the check itself never hangs. `lastSuccessfulRelayAt` is the time of the latest confirmed relay job, or null.
- `GET /status` -> live config (fee floor and caps, rate limit, dry-run flag), relayer balance, counters (accepted, submitted, failed, rejected, rateLimited, dryRun)
- `POST /relay` -> body `{ withdrawal, stealthSig, pull, authorization?, sponsor?, sink? }`, numbers as decimal strings (a `Withdrawal` + `Pull` as in `src/types.ts`). Unknown fields are rejected.
  Checks, in order: rate limit per IP (429), optional Bearer key (401), JSON content-type and body cap (415/413), strict schema (400), deadline, notBefore, exclusive relayer, token allowlist, fee bps cap, duplicate (409), network gas price cap (503), `Relayer.validate` (fee floor vs signed `maxFee`, gas estimate, EIP-8151 signer class), gas cap, then an `eth_call` of the exact transaction (422 on revert). With `RELAY_DRY_RUN=true` it stops there and answers `{ ok, dryRun: true, fee, gas }`. Live, it signs a Receipt and sends one transaction at a time, answering `{ txHash, receipt, receiptSignature }`.

It binds to 127.0.0.1 by default; live mode on another `HOST` requires `RELAY_API_KEY`. Chain 1 needs `ALLOW_MAINNET=1`.
Config: `client/.env.example`. Tests: `client/test/server.test.ts` (stubbed relayer over real HTTP) and `client/test/server.anvil.test.ts` (real contracts on anvil: dry run moves nothing, live relays, bad signature rejected).

Run next to the watcher, with `FORWARDER`, `REGISTRY`, `TANK` and `PARAMS` pointing to the v2 mainnet contracts:

```
cd client && npm install
set -a; . ./.env; set +a          # RPC_URL, FORWARDER, REGISTRY, TANK, PARAMS, RELAYER_PRIVATE_KEY, ALLOW_MAINNET=1
npm run watch                      # terminal 1: challenge watcher
RELAY_DRY_RUN=true npm run serve   # terminal 2: dry run first; curl localhost:8787/health
RELAY_DRY_RUN=false npm run serve  # go live after a dry-run POST /relay returned ok
```
