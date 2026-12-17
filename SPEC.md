**ephemeral relay network and gas tank: specification v0.1 (draft, unreviewed)**

Status: draft for review, v0.2 (applies Sirius's decisions of 8.12.2026, section 11). Mainnet status (updated 13.12.2026): first deployed on Ethereum mainnet on 9.12.2026 and redeployed as v2 on 11.12.2026 (addresses in deployments/mainnet.json and README). eph-relay v2 is live on Ethereum mainnet since 13.12.2026, 21:19 CET: the timelocked GO_LIVE_ETH proposal executed on the v2 RelayerParams in tx 0xd10f39f3f441579d2d9a9db3ce2367dfc873438d315fba4835576adc2b798f34 (block 26623684), so ETH credits are live. EPH credits stay closed until at least 30 days after that and a separate timelocked vote opens them (section 6). Independent review is being scoped, not done yet. The Sepolia deploy script and smoke test are in docs/SEPOLIA_SMOKE.md.

---

**1. Problem**

ephemeral gives every payment its own stealth address (ERC-5564 announcements, ERC-6538 registry). When a stealth address receives an ERC-20 and no ETH, the owner cannot move the token without gas. Today the usual fix is to send a little ETH from the owner's main wallet. That transfer is public and links the main wallet to the stealth address. The leak study calls this leak H5: paying gas from a linked wallet links the new address to that wallet.

This spec removes H5 without ephemeral ever holding user funds:

1. The stealth key signs a withdrawal off-chain.
2. An independent relayer submits it and pays the gas.
3. The relayer is paid out of the withdrawn token (a fee the user capped), or by a wallet or dApp that prepaid gas credits (the gas tank).
4. Relayers post an $EPH bond that is slashed when they break a promise that can be proven on-chain.

**2. Facts this design relies on (checked 7.12.2026)**

- $EPH is 0xc1A5D2A623C44408553Fe720570530e1710b9F46 on Ethereum mainnet. Source verified on Sourcify (full match, solc 0.8.26). It is a solmate ERC-20: fixed supply of 1,000,000,000 EPH, owner() returns address(0), no mint function, trading gate already open (tradingOpen() is true).
- $EPH supports EIP-2612 permit: permit(), nonces() and DOMAIN_SEPARATOR() are in the verified ABI. So a token-only stealth address holding $EPH can authorise a transfer with a signature alone.
- $EPH has no ERC20Votes checkpoints. On-chain voting therefore needs storage proofs or a wrapper (section 8). The balanceOf mapping sits at storage slot 3; this was checked against a live balance with eth_getStorageAt.
- The official pool is a Uniswap v4 pool with no oracle hook, so there is no built-in TWAP for $EPH (section 6).

**3. Components**

| Contract | Role |
|---|---|
| StealthForwarder | Verifies the stealth key's EIP-712 Withdrawal signature and moves tokens straight from the stealth address to the recipient and to the relayer. Records when and by whom each withdrawal ran. |
| StealthDelegate | EIP-7702 delegation target for a stealth address. One function, pull(), callable only by the forwarder. Works with any ERC-20. |
| RelayerRegistry | $EPH bonds, standing relay policies, signed Receipts, slashing. |
| GasTank | Integrator prepaid gas credits in ETH value, bought with ETH or with $EPH. Pays relayers for sponsored withdrawals. |
| RelayerParams | Every governed number, with hard bounds in code and a timelock. Also holds the bounty pool address, the ETH credits go-live time and the EPH credits switch. |
| SampledTwapOracle, V4SpotSource | Time-weighted $EPH price for credit purchases only. |
| src/testnet/ | Sepolia only: a test ERC-20 with permit standing in for $EPH (tEPH), a test token without permit, a settable price source. Never used on mainnet. |
| client/ (TypeScript, viem) | Wallet signing helpers and a minimal relayer: validate, simulate, sign Receipt, submit. |

**4. Withdrawal path for token-only stealth addresses**

The user signs one EIP-712 message under the forwarder's domain:

```
Withdrawal(address stealth, address token, uint256 amount, address recipient, uint256 maxFee,
           uint256 nonce, uint64 notBefore, uint64 deadline, address exclusiveRelayer, uint64 exclusiveUntil)
```

- amount is debited from the stealth address. The recipient gets amount minus fee.
- maxFee is the most the relayer may take, in the withdrawn token. The relayer picks the actual fee at submission time. The forwarder also enforces a protocol cap, MAX_FEE_BPS of amount (default 3%), so a careless wallet cannot sign away a large share.
- nonce is a free salt. Each signed withdrawal can run once (the forwarder records it), and one stealth address can hold several pending withdrawals for different tokens.
- notBefore lets the wallet add a random delay so the withdrawal does not follow the payment within seconds (leak H4).
- exclusiveRelayer and exclusiveUntil protect the relayer that accepted the job from fee sniping for a short window. After the window anyone may execute.

The token is pulled in one of three modes. The relayer chooses the mode that fits the token:

| Mode | When | Extra signature by the stealth key | Notes |
|---|---|---|---|
| PERMIT | Token supports EIP-2612 ($EPH, USDC, many others) | permit(owner = stealth, spender = forwarder, value = amount) | The forwarder ignores a failing permit, so a copied permit front-run in the mempool cannot block the withdrawal. |
| DELEGATE | Any ERC-20, including tokens with no return value | EIP-7702 authorization to StealthDelegate | The relayer sends a type 4 transaction carrying the authorization. Later withdrawals from the same address need no new authorization. |
| PERMIT2 | Token without permit, address already approved Permit2 | Permit2 batch signature: (token, amount) and (token, maxFee), spender = forwarder | A fresh stealth address has not approved Permit2, and approving costs gas. So Permit2 is a fallback for addresses that approved it earlier (for example inside a 7702 flow or a wallet that pre-approves). For fresh addresses DELEGATE is the path. |

Funds are never custodied. In every mode the tokens go from the stealth address directly to the recipient and to the relayer. The forwarder never holds a balance, not even inside the transaction. The tests assert this.

There is one withdrawal per transaction. The forwarder sets a transient storage flag (EIP-1153), and a second withdrawal in the same transaction reverts. Without this rule a relayer could batch two stealth addresses into one transaction. That would publish that one party handled both, which is exactly the link the user is avoiding.

**4a. Withdrawal straight into a Privacy Pools deposit**

A stealth address can be emptied into a 0xbow Privacy Pools deposit instead of a public recipient, in one relayed transaction. On Ethereum the Entrypoint is 0x6818809EefCe719E480a7526D76bD3e561526b46 (ERC1967 proxy). For ERC-20 assets the Entrypoint takes deposit(asset, value, precommitment). The relay pulls ERC-20 tokens only, so ETH pools are out of scope here. The USDC pool is 0xb419c2867aB3CBc78921660cB95150d95A94ce86, with a minimum deposit of 25 USDC and a vetting fee of 50 bps (assetConfig read on 8.12.2026).

- The wallet picks a fresh note (nullifier, secret) and computes precommitment = Poseidon(nullifier, secret), as for any Privacy Pools deposit.
- PrivacyPoolsSink (src/sinks, vendored from 7702-receive) maps params = abi.encode(precommitment, recovery) to a per-payment clone address by CREATE2. recovery is the stealth address itself, so no new public address is linked.
- The stealth key signs a normal Withdrawal with recipient = sinkAddress(params). Nothing in the signed struct changes.
- The relayer calls withdrawToSink(w, sig, pull, fee, sponsor, sink, params). The forwarder checks sink.sinkAddress(params) == w.recipient (else SinkMismatch), runs the normal withdrawal (fee, permit, 7702 or Permit2, one per transaction, replay record), then calls sink.settle(params, [token]). The clone approves the Entrypoint and deposits its whole balance under the precommitment. Sponsored withdrawals meter the deposit gas too.
- A relayer cannot swap the note or the recovery address: other params give another clone address, and changing w.recipient breaks the stealth signature. If the deposit reverts (below minimum, reused precommitment, pool paused), the whole withdrawal reverts and the relayer is not paid, so the request can be retried.
- Funds briefly sit at the clone inside the same transaction. The clone only ever deposits under its fixed precommitment, or pays out to recovery (refund and ragequit, recovery only). The forwarder still never holds a balance.

What this hides and what it does not. The pool records the clone as depositor, not the stealth address, but the token transfer from the stealth address to the clone is public, so an observer sees "this stealth address went into Privacy Pools". The later pool withdrawal (with an ASP approved proof) is what breaks the link to the user's final address. The vetting fee and the ASP rules of 0xbow apply. Tested on a mainnet fork only (test/PrivacyPoolSink.fork.t.sol); the sinks are not deployed on mainnet.

**5. Relayer registry, bond and slashing**

Relayers register with a bond of at least MIN_BOND $EPH (default 1,000,000 EPH, about 0.1% of supply, the same number as the Discord holder threshold; decision 1). Every relayer posts the same bond, ephemeral's own relayer included. In phase 1 admission is closed: only relayers admitted through a timelocked governance action can register. Later ADMISSION_OPEN can be switched on by vote. Exiting has a delay, UNBOND_DELAY (default 7 days). During the delay the bond stays fully slashable. The code enforces that UNBOND_DELAY is longer than both the governance timelock and the longest claim path. So a relayer cannot leave before a fault against it can land.

A relayer makes promises in two forms:

1. **Receipt.** An EIP-712 message signed by the relayer's key: "I will execute withdrawal X by time relayBy." The relayer returns it to the wallet when it accepts a job.
2. **Standing policy.** On-chain, per token: "I relay any valid withdrawal of this token that pays at least minFeeBps, within window seconds of it being posted on-chain." window is capped by CHALLENGE_WINDOW_MAX (default 1 hour).

**How faults are proven.** Every automatic slash uses the same rule, proof by execution. The forwarder records the timestamp and the executor of every withdrawal. A fault is proven when the withdrawal really did execute, but only after the promised time plus LATE_GRACE (default 120 s). Usually a watcher or another relayer executes it late and earns the fee. A withdrawal that can never execute (bad signature, tokens gone) can never be used to slash anyone. That is what makes these slashes objective.

| Fault | Evidence | Who can trigger | Penalty (defaults) |
|---|---|---|---|
| Failure to relay a signed request | The relayer's signed Receipt, plus the forwarder's record that the withdrawal executed after relayBy + LATE_GRACE. Late execution by the relayer itself also counts. Not slashable if the relayer proved with proveUnexecutable() that the stealth balance was below the amount at a time up to relayBy + LATE_GRACE (excusedAt). Clients must not accept a Receipt for a withdrawal that already has an excuse. | Anyone, within CLAIM_WINDOW (default 1 day) after relayBy | LIVENESS_SLASH_BPS of MIN_BOND (2%, so 20,000 EPH). CLAIMANT_REWARD_BPS (10%) of that goes to the prover, the rest goes to the bounty pool (decision 2). Nothing is burned. |
| Censorship against a published policy | challenge() posts the full signed withdrawal on-chain against relayer R. The registry checks R's policy (token offered, fee at least minFeeBps, deadline leaves the full window). The window is frozen at challenge time. The withdrawal must be executable at challenge time: the stealth balance covers the amount and a dry run through StealthForwarder.probe (same signature, pull and exclusivity code as withdraw, always reverted) succeeds. During its window plus LATE_GRACE the relayer may call proveUnexecutable(): a balance below the amount, or a failed dry run of the exact posted (stealthSig, pull), rebuts the challenge. A failed dry run that used half or more of the available gas is inconclusive (ProbeGas). Proof is the forwarder's record that it executed after challenge time + window + LATE_GRACE. | Anyone. Post from an address not linked to the stealth owner. | Same as above |
| Front-running | Not slashable, because it cannot hurt the user: the recipient and the fee cap are signed. Another relayer executing first only takes the fee, and the exclusive window covers the accepting relayer. | n/a | n/a |
| Linking: batching stealth addresses | Prevented in code (one withdrawal per transaction). | n/a | n/a |
| Linking: off-chain leaks (logging IPs, selling request data, publishing correlations) | Not provable on-chain. Evidence is published (hash on-chain as evidenceHash), then a timelocked EJECT proposal passes a holder vote. | Governance only | Ejection plus up to EVIDENCE_SLASH_MAX_BPS of the bond (default cap 50%). |
| Censorship pattern without a policy | Same as off-chain leaks | Governance only | Same |

**Griefing analysis.** Could a user set up a relayer to be slashed? The user would sign a withdrawal, get a Receipt, make the withdrawal unexecutable until relayBy passes, then make it executable again and execute it late. The only ways to block it are to move the tokens out (that needs gas or another relayer, and then the withdrawal fails for good) or to send the tokens in late. Mitigations:

- **Both slash paths stay in phase 1 (decision 3).** The automatic path is the 2% liveness slash above, proven by execution. The governance path is a timelocked EJECT proposal that slashes up to EVIDENCE_SLASH_MAX_BPS. Both pay the same bounty pool. The tests run both against the same relayer.

**ephemeral's own relayer (decision 4).** ephemeral runs one relayer as one of several. It has no privileges: it goes through the same timelocked admission, posts the same MIN_BOND, is slashed by the same two paths, and no contract contains an address with special rights. It must never be the only relayer. A test registers an "ephemeral" relayer next to another one and checks that bond, slash and ejection are identical.

Relayers simulate before signing a Receipt and keep relayBy short (the client default is 120 s).
- The claimant reward is capped at 50% of a small liveness slash, so a griefer spends more than they earn.
- Each (withdrawal, relayer) pair can be slashed only once.
- Governance can lower LIVENESS_SLASH_BPS if griefing appears.

Residual risk: a determined griefer who accepts losing money can still cost a relayer 2% of MIN_BOND per attempt. Sirius chose to keep the automatic slash in phase 1 (decision 3). It stays a watch item: if griefing shows up on Sepolia or later, LIVENESS_SLASH_BPS can be lowered through the timelock.

**6. Relayer fee and gas tank credits**

**Unsponsored.** The relayer takes its fee from the withdrawn token, at most the signed maxFee and at most MAX_FEE_BPS of the amount. The reference client charges a floor of minFeeBps and rejects requests whose maxFee is below it.

**Sponsored (gas tank).** A wallet or dApp (the integrator) prepays credits and signs a Voucher per withdrawal:

```
Voucher(address integrator, bytes32 withdrawal, uint256 maxChargeWei, uint256 maxGasPrice, uint8 payIn, uint64 deadline)
```

- The voucher is bound to one withdrawal digest, so a sybil cannot drain the tank with fake withdrawals.
- A sponsored withdrawal must have fee = 0, and only an active bonded relayer may submit it.
- The tank meters gas as execution gas + 16 gas per calldata byte + SPONSOR_OVERHEAD_GAS (default 60,000), at tx.gasprice, capped by maxChargeWei and maxGasPrice. The measured error is in docs/GAS.md: the relayer is paid about 15k gas too little on a first-time 7702 withdrawal and about 27k gas too much on later ones.
- Refunds of unused credits wait REFUND_DELAY (1 day), so a relayer that simulated a sponsored withdrawal is not left unpaid by a sudden withdrawal of credits.

**Credits are denominated in ETH value (wei) and never change after purchase.** There are two backings:

- **ETH credits.** 1 wei of ETH buys 1 wei of credit. The relayer is paid in ETH. This is the default for integrators who do not want token exposure.
- **EPH credits (disabled at launch, decision 5).** Credits are bought with $EPH at the oracle TWAP minus EPH_HAIRCUT_BPS (default 30%). The $EPH stays in the tank, and the rate is locked per account. Spending c credits pays the relayer c × reserve / credits $EPH. The tank can therefore never owe more $EPH than it holds, and an invariant test checks this across 4,096 random calls. **Launch gate, enforced on-chain.** EPH credit purchases revert (EphCreditsClosed) until all three hold: ETH credits are live (a timelocked GO_LIVE_ETH proposal executed, which also starts ETH deposits), at least ephCreditDelay has passed since then (30 days on mainnet), and a timelocked SET_EPH_CREDITS proposal enabled them. ephCreditDelay is an immutable set at deployment, and on chain id 1 the RelayerParams constructor refuses anything below 30 days (and a timelock floor below 2 days). A proposal queued early cannot beat the gate, because the check also runs at execution. A later vote can switch EPH credits off again; credits already bought stay usable. The relayer carries the price move after purchase. The haircut is its buffer, and the voucher says payIn = 1 up front, so a relayer can decline EPH-paid work when the price has fallen more than the haircut.

**How $EPH is priced, and the risks.** The price is read only at the moment of an EPH credit purchase, never during a withdrawal. The official pool is Uniswap v4 with no oracle hook, so no TWAP exists on-chain today. SampledTwapOracle builds one:

- Anyone may poke() at most once per minute. It reads spot from the v4 pool through the StateView lens (V4SpotSource).
- Each sample is clamped to ±10% of the previous sample, so one manipulated block moves the series a bounded amount.
- The price used is the time-weighted mean over at least 30 minutes. Reads revert if the newest sample is older than 2 hours or there is too little history.
- Purchases are capped at EPH_CREDIT_CAP_PER_DAY (default 1 ETH of credits per day across all integrators), and the buyer sets minCredits.

Risks, stated plainly:

1. **Thin liquidity.** $EPH 24 h volume is small (about $9.5k on 7.12). A well-funded actor can hold the spot price away from fair value for many blocks. That costs real money, but the TWAP follows a sustained manipulation. The haircut and the daily cap bound the damage to the integrators buying that day and to the relayers that accept EPH-paid vouchers. ETH credits are not affected at all.
2. **Keeper dependence.** If nobody pokes, purchases stop (fail closed). This needs a keeper, so ephemeral should run one, and anyone else can too.
3. **Builder and validator manipulation** across consecutive blocks is cheaper than for an outside trader. The clamp limits each step, but several captured blocks in a row can still move the mean.
4. **Alternatives.** A Chainlink feed does not exist for $EPH. A new v4 pool with an oracle hook would split liquidity. Governance-posted prices are centralised. The sampled TWAP is the least bad option today. If liquidity grows, a hook-based oracle pool is the upgrade path.

**7. What $EPH holders govern**

All of these live in RelayerParams. Each has hard bounds in code that no vote can cross, and every change waits TIMELOCK_DELAY (default and minimum 2 days on mainnet; the Sepolia profile uses 60 s so a full test run takes minutes).

| Parameter | Default | Hard bounds |
|---|---|---|
| MIN_BOND (relayer bond size) | 1,000,000 EPH | 10,000 to 50,000,000 EPH |
| UNBOND_DELAY | 7 days | 3 to 60 days, and longer than timelock and claim paths |
| LATE_GRACE | 120 s | 30 s to 1 h |
| CLAIM_WINDOW | 1 day | 1 h to 3 days |
| LIVENESS_SLASH_BPS (slashing) | 2% of MIN_BOND | 0.1% to 20% |
| CLAIMANT_REWARD_BPS | 10% of a slash | 0 to 50% |
| EVIDENCE_SLASH_MAX_BPS | 50% of a bond | 0 to 100% |
| MAX_FEE_BPS (fee cap) | 3% | 0.01% to 10% |
| EPH_HAIRCUT_BPS | 30% | 5% to 50% |
| EPH_CREDIT_CAP_PER_DAY | 1 ETH of credits | 0 to 100 ETH |
| ADMISSION_OPEN (relayer admission) | closed | closed or open |
| SPONSOR_OVERHEAD_GAS | 60,000 | 21,000 to 200,000 |
| TIMELOCK_DELAY | 2 days | 2 to 30 days |
| CHALLENGE_WINDOW_MAX | 1 h | 1 min to 1 day |
| ADMIT, EJECT (per relayer) | n/a | EJECT slash at most EVIDENCE_SLASH_MAX_BPS |
| Bounty pool address (SET_BOUNTY_POOL) | set at deployment | any non-zero address except the registry, 2 day timelock |
| GO_LIVE_ETH (ETH credits start) | not live | one time only, 2 day timelock |
| SET_EPH_CREDITS (on or off) | off | on only after live + 30 days, 2 day timelock; off any time |
| ephCreditDelay | 30 days | immutable, cannot be shortened by any vote |

**Path from signal votes to on-chain votes.**

- **Phase 1 (signal).** Proposals are created on eph.money/govern as EIP-712 signal votes, weighted by $EPH balance at a snapshot block. A multisig governor queues only proposals that passed. The timelock gives everyone 2 days to see a change before it applies, and the hard bounds limit what even a compromised governor can do. Honest note: eph.money/govern has 0 proposals so far, and this would be its first real use.
- **Phase 2 (verifiable signal).** Each queued proposal carries the hash of the signal vote result (block number, voters, weights). Anyone can recheck it against chain state.
- **Phase 3 (on-chain).** The governor role moves, through a timelocked SET_GOVERNOR, to a vote contract. Since $EPH has no checkpoints, the vote contract verifies balanceOf (slot 3) with Merkle Patricia storage proofs against a recent block hash (EIP-2935 keeps about 27 hours of block hashes). An optional wrapper token with checkpoints is the fallback if proofs are too costly. The bounds and the timelock stay in force.

**8. Threat model**

**What a relayer sees.** It sees the stealth address, token, amount, recipient, fee cap, timing, and the network address the request came from. It does not see the user's main wallet or the stealth keys. Mitigations:

- Wallets send requests over Tor or Oblivious HTTP.
- The recipient should be a fresh address or a privacy pool deposit, never the main wallet (leaks H1 to H3 still apply; the relay only removes H5).
- Wallets spread requests across several relayers.

**What everyone sees on-chain.** A transaction from a relayer address to the forwarder, the Withdrawn event, and the token transfers. The stealth address is visibly the source. That was already public, since the payment went to it. The new fact is only "a relayer paid the gas", which is the same for every user of the network. That shared pattern is the point.

**Timing analysis.** A withdrawal right after a payment links the two by time, and a withdrawal right after the user's main wallet comes online links them too. Mitigations: random notBefore delays chosen by the wallet (the client helper randomNotBefore), relayers holding requests until notBefore, and later on fixed publication slots. Residual: with few users, timing correlation stays strong. The anonymity set is the set of withdrawals in the same time window, and today it is small.

**Gas tank and integrators.** An integrator signs a voucher per withdrawal, so it learns which stealth address it sponsored. The wallet already knows this, because it is the user's wallet. A dApp acting as sponsor would learn it too. That is a disclosure to the sponsor, so users should prefer sponsorship from their own wallet.

**ephemeral never takes custody.** Code-level guarantees:

- Tokens move from the stealth address directly to the recipient and the relayer.
- The forwarder holds no balance, and no admin can move user tokens.
- The delegate obeys only the forwarder, and the forwarder only acts on the stealth key's signature.
- The tank holds integrator prepayments only, never user funds.
- There is no upgrade proxy and no pause that could freeze user tokens.

**No money transmission role.** ephemeral does not accept, hold or transmit user value. The relayer pays gas and earns a fee from a transfer the user signed, and it never controls the user's funds. ephemeral may run one relayer among others, under the same rules. This is a design intent, not legal advice. Classification in Estonia and the EU (including MiCA) has to be confirmed by counsel before mainnet.

**Smart contract risk.** The contracts are unreviewed. Specific points for reviewers:

- the permit try/catch;
- the 7702 delegate trusting the forwarder;
- the transient one-per-transaction flag;
- the metering math;
- the oracle clamp;
- the registry's assumption that executions() is authoritative;
- withdrawToSink: the sink address check before the pull, and the external settle call after it.

**9. Phased roadmap**

| Phase | What | Exit criteria |
|---|---|---|
| 0, done 8.12 | Contracts, 111 Foundry tests plus 3 invariant properties, local anvil end-to-end run, gas table, Sepolia deploy script and smoke test (rehearsed on a local chain with Sepolia's chain id) | All green, docs/GAS.md generated |
| 1, Sepolia (approved 8.12) | Deploy with a new testnet-only key and a test token with permit standing in for $EPH. The smoke test registers one ephemeral relayer and one external relayer with the same bond, runs permit, 7702 and sponsored withdrawals, shows EPH credits closed then opened through the timelock gate, and slashes by both paths | docs/SEPOLIA_SMOKE.md with every transaction linked on Etherscan |
| 2, SDK | Opt-in "withdraw without gas" in @ephmoney/stealth-receive and the extension, wallet-side random delays, Tor/OHTTP transport | Two wallets or dApps test it on Sepolia |
| 3, security review | Independent review with a named reviewer and a public report, public credit for security reports on the relay contracts, fixes tracked in the open | Report published; nothing critical left open |
| 4, mainnet limited | Only after phase 3 and Sirius's explicit go. Closed admission (2 to 5 relayers), low caps, ETH credits first. EPH credits stay off until one month after ETH credits go live, enforced on-chain (section 6) | No incidents for 30 days |
| 5, open | ADMISSION_OPEN by holder vote, phase 2 then phase 3 governance | Votes executed through the timelock |

**10. Toward Monero and Zcash level privacy: what this changes and what it does not**

| Property | Monero | Zcash (shielded) | ephemeral today | ephemeral with relay |
|---|---|---|---|---|
| Receiver unlinkability (new address per payment) | Yes, by default | Yes, inside the pool | Yes (ERC-5564) | Yes |
| Spending without a linking fee payment | Yes, fee is paid from the same output | Yes | No, leak H5 | **Yes, closed by relayers and the gas tank** |
| Sender hidden | Ring of 16 decoys; FCMP++ not live yet | Yes | No | No |
| Amount hidden | Yes (RingCT) | Yes | No | No |
| Timing correlation | Weak, decoy selection helps | Weak inside the pool | Strong | Weaker with random delays; still strong while volume is low |
| On by default for everyone | Yes | No, shielded use is opt-in | No | No |

Honest gaps:

1. Amounts and senders are public on Ethereum. Only a shielded pool or confidential tokens fix that. The practical next step is to let the relayer withdraw straight into a privacy pool deposit (a Privacy Pools style ASP pool) as the recipient. The receive side then hands off to a pool that hides the link, with no gas leak in between.
2. The anonymity set is the number of relayed withdrawals in a time window. Monero's set comes from every user on the chain. Ours grows only with adoption, and we will publish the real count instead of claiming parity.
3. Relayers are a new party that sees request metadata. Monero and Zcash wallets broadcast to nodes too, but there the fee and the spend are one object.

Claim we can make after phase 1: "On Ethereum, ephemeral removes the gas funding link between your wallet and your stealth addresses." We do not claim parity with Monero or Zcash.

**11. Decisions (Sirius, 8.12.2026) and open items**

Decided and applied in code, tests and this spec:

1. External relayer bond is 1,000,000 EPH, the same number as the Discord holder threshold. It stays a governed parameter inside the hard bounds.
2. Slashed $EPH go to a bounty pool address. The address is a parameter changeable only through the 2 day timelock. Nothing is burned.
3. Phase 1 slashing works both ways: the automatic 2% slash on a provable fault, and the governance vote slash.
4. ephemeral runs its own relayer as one of several, with no privileges and the same bond.
5. EPH credits are disabled at launch and can be enabled only one month after ETH credits go live, enforced on-chain through a timestamp gate and the timelock.
6. Sepolia deploy approved, with a new testnet-only key and a test token with permit.

Still open:

0. Withdraw into Privacy Pools (section 4a): which sink deployment to use on mainnet, and whether the wallet should offer it before the ASP and vetting fee terms of 0xbow are reviewed.

1. Which address is the mainnet bounty pool (for example a multisig), who controls it, and what it may be spent on. This needs counsel, because it changes how slashed tokens are viewed.
2. Phase 1 governor: which multisig signers (Sirius plus who)?
3. Legal: who confirms the relayer and tank classification in Estonia before phase 4?

## RELAY-01 fix (included in the v2 contracts on mainnet)

- challenge(): policy checks, then balance check, then dry run through StealthForwarder.probe. Garbage pulls, forged stealth signatures and unfunded stealth addresses are refused (NotExecutable).
- proveUnexecutable(relayer, w, stealthSig, pull): rebuts an open challenge (balance short, or the posted pull fails) and excuses Receipts (balance short). Re-challenging after a rebuttal opens a fresh window.
- isActive(): bond >= activeFloor() = MIN_BOND minus one liveness slash. register() still needs MIN_BOND, so one slash does not knock a MIN_BOND relayer out of the sponsored gas tank; a second fault before addBond() does.
- Slashed EPH is never burned: claimant reward plus bountyPool, as before; comments now say so.
- Known limit: a Receipt can only be excused by a short balance, since the Receipt does not bind the pull data. Binding a pull hash into Receipt v2 would close permit-revocation griefing on Receipts too.
