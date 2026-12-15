# Design note: stealth output with a one-time PQ key via EIP-8141 and EIP-8250

Status: draft design note, 13 Dec 2026. Not implemented, not reviewed. EIP-8141 and EIP-8250 are both Draft and not scheduled on mainnet; everything below is a forward design.

## Goal

A stealth output (ERC-5564 / ERC-8441) is a one-time address whose only authority today is a derived secp256k1 key. This note sketches how a stealth output can instead be spent under a post-quantum key that is used exactly once, with the protocol enforcing the single use through an EIP-8250 keyed nonce. The relayer (or the gas tank sponsor) pays the gas, as it does for withdrawals today.

## Background

- EIP-8141 frame transactions split validation, payment and execution into frames. A PROOF frame proves a claim (verifier, key, msg) before any other frame runs; VERIFY frames test claims with HASCLAIM and approve execution or payment with APPROVE.
- Protocol verifiers today: SECP256K1_VERIFIER (3,000 gas) and LEANSPHINCS_VERIFIER (21,200 gas, stateless hash-based, proof pk 36 bytes + signature 5,646 bytes). Contract verifiers run in a pure context and can implement other schemes, for example LMS or XMSS.
- EIP-8250 replaces the sender nonce with (nonce_keys, nonce_seq). nonce_seq == 2^64 - 1 is the single-use form: every selected key must be unused, and payment approval writes MAX_NONCE_SEQ to each, so a key can never be selected again. Consumption happens at the payment-scoped APPROVE and persists even if later frames revert.
- Precedent: QRAC accounts on the Daisugi devnet (EIP-8141 + EIP-8250) use an LMS key with 1,024 one-time keys, each one-time key mapped to its own nonce key.

## Proposal

1. Key material. The recipient publishes, next to the stealth meta-address, a PQ spending commitment: the root of a Merkle tree of one-time PQ public keys (LMS style), or a derivation rule for a per-output stateless key (leanSPHINCS). Each leaf is used for at most one output.
2. Output binding. The sender derives the stealth address as today and includes in the announcement the index i of the one-time key assigned to this output, plus, if needed, the leaf public key hash. Only the recipient can map the announcement to i and to the leaf secret.
3. Account. The stealth address is a frame-transaction account (deployed or delegated) whose VERIFY logic accepts only the one-time key bound to this output: it checks HASCLAIM(verifier, key_i, TXPARAM(0x08)) and requires TXPARAM(0x0D) == 1 (or 2, see step 5), TXPARAM(0x0F) == nonce_key_i and TXPARAM(0x01) == MAX_NONCE_SEQ.
4. Nonce key. nonce_key_i = keccak256("eph/8250/otk/v1" || chain_id || stealth_address || i), domain separated. Because the key is scoped by (sender, nonce_key) in NONCE_MANAGER, the stealth address as sender keeps each output in its own domain.
5. Replay safety for replacements. If fee bumps or re-signed variants must be mutually exclusive, select a second key, the operation key keccak256("eph/8250/op/v1" || stealth_address), shared by all variants. The first variant whose payment approval commits consumes it. The signature must authenticate the full key set (nonce_keys_hash via TXPARAM(0x0E)), never only TXPARAM(0x0F).
6. Frames of a sponsored spend:
   - PROOF: one-time PQ signature over the canonical signature hash (LEANSPHINCS_VERIFIER, or a contract verifier for LMS).
   - PROOF (optional): sponsor signature over the canonical signature hash, for a canonical paymaster.
   - VERIFY (sender): check the one-time key claim and the nonce key binding, APPROVE(APPROVE_EXECUTION).
   - VERIFY (pay): sponsor approves payment, APPROVE(APPROVE_PAYMENT). This is where the single-use key is consumed.
   - SENDER: sweep the token or ETH from the stealth address to the recipient, and pay the sponsor in the withdrawn token if the gas tank is not used.
7. Sponsor. Either a canonical paymaster operated by a relayer (secp256k1 owner signature in this draft, so the sponsor itself is not PQ), or the default-code sponsor path. GasTank credits stay the off-protocol accounting layer: the tank reimburses the sponsor, metered from the frame transaction receipt (sum of frame gas_used, payer field).

## Why it fits

- VERIFY cannot write state, so an account cannot mark a one-time key as used by itself. EIP-8250 moves that mark into payment approval, atomically, and it survives later reverts.
- A dead or replaced attempt burns only its own key, not the account's only nonce.
- The one-time nature matches stealth outputs: each output is spent once, so a one-time key per output is not a UX burden.

## Costs and limits

- Each fresh nonce key costs 97,920 state gas on first use plus 12,100 execution gas (cold read and write), and leaves a permanent NONCE_MANAGER slot.
- A leanSPHINCS proof adds about 5.7 KB; PR 12919 prices protocol verifier proof bytes at 44 instead of 64 gas per byte on the calldata floor.
- LMS verification in a VERIFY frame was reported above MAX_VERIFY_GAS (100,000) on the public mempool (about 246,000 on Daisugi), so LMS spends would need a raised cap (PR 12644 proposes 300,000), an alt mempool, or a protocol verifier.
- Public mempool keeps one pending frame transaction per sender. With the stealth address as sender this is fine (one output, one spend). A shared sender across users would need the future multi-pending policy.
- The sponsor reimbursement logic in GasTank meters type 2 and type 4 transactions today (execution gas + 16 per calldata byte + overhead). Frame transactions have two gas dimensions and a calldata floor; metering needs a new formula.
- Privacy: nonce_keys are public. A key derived from the stealth address adds no link beyond the address itself, which is already public. Never derive a nonce key from the recipient's main wallet or viewing key.

## Open questions

- How the sender learns or assigns the one-time key index without linking outputs of the same recipient (index in the announcement vs derived from the shared secret).
- Whether the output should stay an EOA with a PQ-aware delegate (EIP-7702 / EIP-7851 path) or become a deployed frame account.
- Encoding: PR 12845 moves frame transactions to SSZ with SHA-256 tree hashes, which changes the canonical signature hash that every verifier and sponsor signs.
- Hash width: a comment on PR 12845 asks whether 32-byte SHA-256 commitments are the long-term choice.

## Next steps (2 to 3 days)

1. Day 1: write a spec-level model test (as in test/Eip7851Stealth.t.sol) of the single-use nonce key consumption for one stealth output, including a replay attempt with the same key.
2. Day 2: port the frame layout to the Daisugi or hegota devnet format if reachable, measure gas of the sponsored spend with leanSPHINCS and with an LMS contract verifier.
3. Day 3: draft the GasTank metering change for frame transaction receipts and publish the design note for review.
