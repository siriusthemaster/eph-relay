**eph-relay mainnet deploy kit (draft, run by Sirius himself)**

**Decision 9.12.2026: Sirius chose Variant 2 (ETH_ONLY=false): oracle deployed, EPH credits closed at launch, the Safe can open them later by timelocked vote. Independent review is being scoped, not done yet. The forge tests, the Sepolia run and the fork simulations are not a review.**

Status: prepared 8.12.2026, deployed on Ethereum mainnet 9.12.2026 (deployments/mainnet.json). GO_LIVE_ETH queued 9.12.2026, executable from 11.12.2026 16:32 Europe/Bratislava. The text below describes the kit as prepared before the deploy. At preparation time no transaction was signed or sent for this kit. The dry run and the fork simulation read mainnet and write only to a local anvil. SPEC.md still says mainnet happens only after an independent security review and a separate explicit go from Sirius. The kit is the mechanism, not the go.

**What gets deployed**

`ETH_ONLY=false`: 10 transactions (7 contract creations, 3 wiring calls): RelayerParams, StealthForwarder, RelayerRegistry, V4SpotSource, SampledTwapOracle, GasTank, StealthDelegate.
`ETH_ONLY=true`: 8 transactions (5 creations, 3 wiring calls). No V4SpotSource, no oracle, the tank gets oracle = address(0), and RelayerParams carries an immutable `ethCreditsOnly = true`: queueing or executing SET_EPH_CREDITS=1 reverts `EphCreditsHardClosed` for the life of this deployment. ETH credits, relayers, bonds and slashing work as usual.

Since 8.12.2026 the tank's oracle is no longer immutable. The governor can replace it with `SET_ORACLE` (kind 7) behind the same 2 day timelock; executing it also switches EPH credits off until a new timelocked SET_EPH_CREDITS vote (and only the params contract can call `GasTank.setOracle`). The 30 day EPH gate and the other mainnet floors still apply. Dropped compared with Sepolia: the test EPH, the test token without permit and the settable test price source.

| Input | Value | Where it comes from |
|---|---|---|
| $EPH | 0xc1A5D2A623C44408553Fe720570530e1710b9F46 | SPEC section 2, checked on chain by the script (symbol EPH, supply 1,000,000,000) |
| Permit2 | 0x000000000022D473030F116dDEE9F6B43aC78BA3 | canonical, script checks code exists |
| Uniswap v4 StateView | 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227 | read-only check on 8.12.2026: getSlot0 answers |
| EPH v4 pool id | 0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243 | the pool id eph.money already uses; getSlot0 returns a live price, spot about 84.7e9 wei per EPH on 8.12.2026 |
| Timelock, EPH credit delay | 2 days, 30 days | the minimum the RelayerParams constructor accepts on chain id 1 |
| Oracle | poke every 60 s, window 30 min, stale after 2 h, step clamp 10% | SPEC section 6 |
| GOVERNOR, BOUNTY_POOL | 0x52411Ff527c9d9F8d7EC84Aa553D287328111C09 (both) | Sirius's 2-of-3 Safe, signers 0x5311674481Df1dB9Ab5c4696032a4D16be5B9459, 0x8bbF58E326788788352Bb34C81A8a0b3b55Ef0ae, 0x1391e829D075dE84175744ca258525c8B9fc9BF3. Read-only check 8.12.2026: has code, VERSION 1.5.0, threshold 2, owners exactly those 3, nonce 0, no modules, no guard. `05-check-safe.sh` repeats this and stops the dry run, the broadcast printout and the post-deploy check on any mismatch |
| ETH_ONLY | false | decided by Sirius 9.12.2026 (Variant 2) |

Everything starts closed: relayer admission closed (only admitted relayers may register), ETH credits not live, EPH credits closed for at least 30 days after ETH credits go live. The script aborts when any of this is not true after deploy.

**Run order (all scripts in script/mainnet/, none of the first two needs a key)**

```
cp script/mainnet/env.example .env.mainnet-kit      # fill in DEPLOYER_ADDRESS and choose ETH_ONLY, the file is gitignored
./script/mainnet/05-check-safe.sh   # read only: the Safe has code, threshold 2, the 3 owners, no modules, no guard
./script/mainnet/10-dry-run.sh      # forge script without --broadcast against live mainnet, prints gas and ETH cost
./script/mainnet/20-fork-sim.sh     # local anvil fork, real EPH, real Permit2, real v4 pool, full smoke test
                                  # uses ETH_ONLY from .env.mainnet-kit (false = Variant 2); SIM_VARIANTS="false true" runs both variants
./script/mainnet/30-print-broadcast.sh   # prints the broadcast command, runs nothing
```

Then the one broadcast, from your Mac, with a fresh keystore (create it first: `cast wallet import relay-deployer --interactive`, paste a NEW key, then `cast wallet address --account relay-deployer` gives DEPLOYER_ADDRESS). Fund it with 0.02 ETH first (the deploy uses about 9.5M gas: 0.0007 ETH at 0.07 gwei, 0.048 ETH at 5 gwei):

```
export ETHERSCAN_API_KEY=...   # your own key, never committed
GOVERNOR=0x52411Ff527c9d9F8d7EC84Aa553D287328111C09 BOUNTY_POOL=0x52411Ff527c9d9F8d7EC84Aa553D287328111C09 ETH_ONLY=false \
forge script script/DeployMainnet.s.sol:DeployMainnet \
  --rpc-url https://ethereum-rpc.publicnode.com \
  --account relay-deployer --sender $DEPLOYER_ADDRESS \
  --broadcast --slow --verify --verifier etherscan --chain mainnet --etherscan-api-key $ETHERSCAN_API_KEY
```

If it stops half way, add `--resume` to the same command; do not start over. If `--verify` fails for some contract, `./script/mainnet/50-etherscan-verify.sh` verifies from deployments/mainnet.json.

**Safe transactions after the deploy** (read-only generators, they send nothing; output is a JSON batch for the Safe UI Transaction Builder: to = RelayerParams, value 0, data = calldata; 2 of 3 signers sign):

```
RELAYERS="0xRELAYER1 0xRELAYER2" ./script/mainnet/60-safe-batch.sh queue   > safe-queue.json     # ADMIT each relayer + GO_LIVE_ETH
# after 2 days, same RELAYERS in the same order:
RELAYERS="0xRELAYER1 0xRELAYER2" ./script/mainnet/60-safe-batch.sh execute > safe-execute.json   # execute(id) for each; refuses before the timelock passed
```

These two generators assume a fresh deployment whose proposal counter is still 0. On the live v2 deployment, where
proposal 1 has already been queued, `queue` stops with `proposalCount is already 1: this batch assumes a fresh
deployment` (checked 17 Dec 2026, read only); a later ADMIT needs a batch built for the current counter, or the
`cast send` form under "After the deploy" below.

The relayers post their own 1,000,000 EPH bond (RelayerRegistry.register, after they are admitted); the Safe pays no bond. `65-test-safe-batch-on-fork.sh` applies exactly these batches on a mainnet fork (Safe impersonated) and passed on 9.12.2026.

After it: `./script/mainnet/40-post-deploy-check.sh` (read only), `./script/mainnet/50-etherscan-verify.sh` (needs ETHERSCAN_API_KEY, no signing), commit deployments/mainnet.json.

Never use an existing treasury or deployer keystore with this kit. The deploy script never reads a key from the environment or a file: signing happens only through the keystore you name on the command line.

**Dry run and fork results (8.12.2026)**

- Dry run ETH_ONLY=true: 8 transactions, forge gas limits sum to 11.1M, expected real use about 8.6M gas. Fork deployment: 8 transactions, 8,552,377 gas.
- Fork deployment ETH_ONLY=false: 10 transactions, 9,509,545 gas.
- Cost at 0.17 gwei (8.12.2026 evening): about 0.0015 ETH. At 5 gwei: about 0.043 ETH. At 20 gwei: about 0.17 ETH.
- Caveat: this is today's mainnet gas schedule. Sepolia already charges about 6 times more for contract creation. If mainnet adopts that schedule before you deploy, multiply by 6 and redo the dry run.
- The fork simulation now uses the REAL Safe as governor and bounty pool (anvil impersonates it, no key exists). Both variants passed. Common: both relayers bond 1,000,000 EPH, EIP-2612 permit withdrawal, EIP-7702 withdrawal with WETH, ETH-credit sponsored withdrawal, automatic slash and governance slash into the bounty pool. ETH_ONLY=true also proves: queueing EPH credits ON reverts EphCreditsHardClosed, buyWithEph reverts EphCreditsClosed right away and 30 days after go-live. ETH_ONLY=false also proves: EPH purchases after the 30 day gate against the real v4 pool TWAP, an EPH-sponsored withdrawal, and SET_ORACLE (stranger reverts NotGovernor / OnlyParams, early execute reverts TooEarly, after the timelock the oracle changes and EPH credits are closed again). Balances of EPH and WETH are anvil storage writes. The fork runs Prague rules.
- Real mainnet: the Safe's transactions to RelayerParams are Safe transactions with 2 of 3 signatures. The contracts only see msg.sender == the Safe, which is what the simulation exercises. The 2 of 3 signing itself is not simulated.

**Admit the first relayers at deploy time (optional).** `INITIAL_RELAYERS=0xAAA...,0xBBB... ./script/mainnet/...` makes the deploy script call `RelayerParams.admitInitial` (deployer only, at most 5 addresses) before `wire()`. `wire()` closes it for good, so after the deploy only a timelocked ADMIT or EJECT changes the list. These relayers can call `RelayerRegistry.register` right after the deploy, no 2 day wait. Do not list them again in `RELAYERS` for `60-safe-batch.sh` (queue refuses an already admitted address). Leave `INITIAL_RELAYERS` unset for the old behaviour.

**After the deploy (separate governor transactions, each waits the 2 day timelock)**

The governor queues, anyone executes after the delay. Kinds: SET_PARAM 0, ADMIT 1, EJECT 2, SET_GOVERNOR 3, SET_BOUNTY_POOL 4, GO_LIVE_ETH 5, SET_EPH_CREDITS 6, SET_ORACLE 7. Example, admit the first relayer (the governor signs this one, not relay-deployer):

```
cast send $PARAMS 'queue(uint8,uint8,address,uint256,bytes32)' 1 0 $RELAYER 1 0x0000000000000000000000000000000000000000000000000000000000000000 --account <governor keystore> --rpc-url ...
cast send $PARAMS 'execute(bytes32)' <id from the Queued event> --account <any> --rpc-url ...
```

Suggested order, every step needs your separate yes: ADMIT the relayers, lower EPH_CREDIT_CAP_PER_DAY if you want a tighter cap, GO_LIVE_ETH (starts ETH credits and the 30 day EPH clock), much later SET_EPH_CREDITS.

**Open decisions only Sirius can make. The kit guesses none of them.**

1. GOVERNOR: decided, the 2-of-3 Safe above. Still yours: the signing process (who holds which signer key, which device, what happens when one signer is lost; the Safe has no modules or guard and its owner set can be changed by 2 signatures).
2. BOUNTY_POOL: decided, the same Safe. Still open: what slashed EPH may be spent on, and counsel's view (SPEC open item 1). The script no longer demands that governor and pool differ. Later a different pool is a timelocked SET_BOUNTY_POOL.
3. ETH_ONLY and the oracle. true: no price source is deployed and EPH credits can never open in this deployment, so the thin pool cannot be used to price anything. false: the real v4 TWAP is deployed, EPH credits stay closed for 30 days after go-live and then need a timelocked vote; the oracle can be replaced later through SET_ORACLE. The flag is immutable, so choosing true and wanting EPH credits later means a new deployment.
4. Oracle numbers: 60 s poke interval, 30 min window, 2 h staleness, 10% clamp. They come from SPEC section 6 and are immutable inside each oracle contract, but a new oracle with other numbers can be swapped in with SET_ORACLE.
5. Caps. Code defaults: EPH credit purchases at most 1 ETH of credits per day across everyone (bounds 0 to 100 ETH), haircut 30%, MIN_BOND 1,000,000 EPH, MAX_FEE 3%, liveness slash 2%. The contracts have no per-address limit and no cap on ETH deposits to the tank. If you want per-address limits that is a code change, not a parameter. Lowering the daily cap is a timelocked SET_PARAM after deploy.
6. Funding. The deployer needs gas ETH (suggest 0.02 ETH at today's price, 0.1 ETH if gas is above 5 gwei or Sepolia pricing arrives). Each relayer needs 1,000,000 EPH for its bond plus gas ETH. Who supplies ephemeral's own relayer bond is your decision; this kit moves no EPH.
7. Which relayers to ADMIT first and from which addresses. Admission is closed at launch.
8. Timing: when to GO_LIVE_ETH, since it starts the 30 day clock for EPH credits.
9. Review gate. SPEC says no mainnet before an independent security review and your separate go. Independent review is being scoped, not done yet. The forge tests, the invariant tests, the Sepolia run and this fork run are not a review.
10. Legal: SPEC open item 3 (relayer and tank classification in Estonia and the EU) is not closed.
11. Privacy Pools sinks (SPEC section 4a, open item 0) are not part of this deploy.
12. Etherscan source verification needs your ETHERSCAN_API_KEY on your Mac (the one on the box is not copied into the kit).

## Pinned runtime code (pins.json)

`pins.json` holds, for every contract the kit deploys, the keccak256 of its runtime code with the immutable slots zeroed (`maskedCodehash`), its size and the immutable byte ranges. Immutables hold addresses and constructor values, so they differ per deploy; `40-post-deploy-check.sh` checks those values one by one.

- CI (`.github/workflows/pins.yml`) runs `scripts/pins-check.sh` on every push: the source must still build to the pinned code.
- After the deploy, `40-post-deploy-check.sh` ends with `scripts/pins-check.sh deployments/mainnet.json $MAINNET_RPC_URL`, which reads the deployed code (eth_getCode only), masks the same ranges and compares. It also prints the real EXTCODEHASH of each contract for the record.
- Regenerate after a contract change: `forge build && node scripts/pins.mjs gen`, then commit pins.json.
