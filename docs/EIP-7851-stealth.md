**EIP-7851 SETSELFDELEGATE and stealth outputs (probe, 9.12.2026)**

Spec: EIP-7851 spec@2531ce09 (opcode 0xA7 provisional, 9,500 gas, ECDSA-disabled prefix `0xef0101`), together with EIP-8151 spec@8194528a including the vouch from PR 12862. No public client runs these yet, so `test/Eip7851Stealth.t.sol` is a spec-level model on top of the real relay contracts: real EIP-7702 delegation and revocation in revm, and the EIP-7851 and EIP-8151 rules applied to a raw-code overlay (revm refuses to store `0xef0101`).

What the probe shows for an ERC-5564 / ERC-8441 one-time address:

1. Today (7702 only) the stealth key can delegate the address to StealthDelegate (`0xef0100`) and revoke it again with an authorization to address(0). Relayed withdrawals work in both states.
2. `SETSELFDELEGATE` halts on a plain stealth address (no delegation indicator) and in a static context, so a stealth address has to be 7702-delegated first.
3. The switch is deferred to the end of the top-level frame. A withdrawal in the same transaction still sees `0xef0100`. A reverted frame drops the pending switch.
4. After the switch the stealth key can no longer send transactions or sign 7702 authorizations, `SETSELFDELEGATE(0)` is a no-op, and there is no way back.
5. With EIP-8151 active, `ecRecover` returns nothing for the stealth key. A delegate that only trusts the stealth key's ECDSA signature (StealthDelegate via the relay) therefore freezes the funds: the withdrawal reverts with `SignerCodeRestricted` and the tokens stay at the address.
6. With the PR 12862 vouch, delegate code that has checked some other authorization first (for example a post-quantum proof) can vouch for exactly one `(hash, v, r, s)`, and the relay accepts that one signature. A vouch for another signature, or written by anyone other than the account, does not help.

Run: `forge test --match-contract "Eip7851StealthTest|Eip8151Test"` (18 tests).

**Draft for the EIP-7851 Magicians thread (Sirius posts it himself)**

https://ethereum-magicians.org/t/eip-7851-code-controlled-eoa-delegation/22344

```
Feedback from the stealth address side (ERC-5564 and ERC-8441 one-time addresses), after modelling SETSELFDELEGATE and the EIP-8151 vouch against a working EIP-7702 relay.

1. Stealth outputs are many short-lived EOAs whose only key is a derived secp256k1 key. SETSELFDELEGATE on such an address only makes sense if the delegate already has a non-ECDSA way to authorize a sweep (an EIP-8141 proof frame, or delegate code that verifies a PQ proof and then vouches per EIP-8151). If the delegate trusts the stealth key's ECDSA signature, as relays and permit flows do today, the switch freezes the funds, because EIP-8151 then makes ecRecover return nothing for that key. It might be worth one sentence in Security Considerations: wallets should refuse SETSELFDELEGATE when the delegate has no non-ECDSA authorization path.

2. The deferred write helps us: a sweep in the same transaction still sees 0xef0100, so a wallet can sweep and switch atomically. A reverted frame keeping the old indicator is also what we want.

3. SETSELFDELEGATE halts on an account without a delegation indicator. For stealth outputs that means two steps (7702 authorization, then the opcode). That is fine, but it would help wallets if the EIP said explicitly that both can happen in one transaction (authorization list processed first, opcode later in execution).

4. The vouch in EIP-8151 is the piece that keeps existing ECDSA-based contracts (permit, Permit2, relayers) usable after the switch. Covering the full (hash, v, r, s) rather than the hash alone is right for us: one vouch, one withdrawal.

I have this as a Foundry model (18 tests) and can share it, and will rerun it on hegota-devnet-0 when it has an RPC.
