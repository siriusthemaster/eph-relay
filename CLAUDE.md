# CLAUDE.md: eph-relay

Contracts and client for the ephemeral stealth withdrawal relay: StealthForwarder, RelayerRegistry, GasTank, RelayerParams, sampled TWAP oracle, StealthDelegate (EIP-7702) and sinks (clone sink, Privacy Pools sink). Mainnet launch branch is `mainnet-kit`.

## Layout
- `src/`: Solidity contracts (solc via foundry, evm prague, optimizer + via_ir). `src/oracle/`, `src/sinks/`, `src/lib/`.
- `test/`: Foundry tests. `test/PrivacyPoolSink.fork.t.sol` runs only when `MAINNET_FORK_RPC_URL` is set; otherwise it is skipped.
- `script/`, `scripts/`: deploy, fork-sim and verification scripts (owner only, never run by contributors). `scripts/pins-check.sh` checks the build against `pins.json`.
- `client/`: TypeScript relay client (`@ephmoney/relay-client`), unit tests in `client/test/`.
- `deployments/`: deployment records. `docs/`: specs and gas notes. `lib/`: git submodules (forge-std, permit2, solmate).
- `.github/workflows/pins.yml`: existing pinned-runtime check. `.github/workflows/ci.yml`: build, tests, client checks.

## Commands
```bash
git submodule update --init --recursive
forge build
forge test                     # fork tests are skipped without MAINNET_FORK_RPC_URL
scripts/pins-check.sh          # build must match pins.json
cd client && npm ci && npm run typecheck && npm test
```

## Relay-specific rule
`mainnet-kit` carries the mainnet launch. Do not change contract runtime code, `pins.json`, deployment scripts or deployment records unless the owner explicitly asks for it in that task. If `pins-check.sh` fails after your change, stop and report it in the draft PR instead of regenerating pins.

## Hard rules for AI contributors (Claude Code, Codex, review bots, hired devs)

1. Work ONLY on a branch named `claude/<topic>` (or another feature branch you were told to use). Open **Draft PRs** only, targeting `mainnet-kit`.
2. EVERY PR must pass `forge build && forge test && scripts/pins-check.sh`, plus `npm run typecheck && npm test` in `client/` locally before you push. Paste the result summary in the PR description.
3. NEVER push to `main` or `mainnet-kit`, and never force-push shared branches.
4. NEVER merge PRs. Merging is done by the owner (Sirius) only.
5. NEVER deploy to production (no npm publish, no site deploy, no contract deploy, no broadcast scripts).
6. NEVER commit secrets: private keys, keystores, mnemonics, RPC URLs with API keys, `.env` files, tokens. Use throwaway keys generated inside tests only.
7. NEVER touch mainnet contracts or send transactions to a public network without explicit owner approval.
8. Keep changes small and focused; do not reformat or refactor unrelated code. Describe what changed and why in the PR.

## Task queue

`TASKS.md` holds a prioritized list of small engineering tasks for the scheduled Claude Code runs (`grokbotrun`).

1. Each run takes the top task in `TASKS.md` whose status is `open`. Skip tasks that are `in progress (PR #n)`, `done` or `blocked`. If an open Draft PR already covers that task, skip it and take the next open task.
2. One task per run and one task per Draft PR. Work on branch `claude/<task-id>-<slug>` (for example `claude/t1-some-short-slug`), open the Draft PR against `mainnet-kit`.
3. In the same Draft PR, set that task's status in `TASKS.md` to `in progress (PR #n)`. If the PR number is not known before the first push, open the Draft PR, then push the status update to the same branch.
4. Run the acceptance checks listed for the task and the checks required above (`forge build && forge test && scripts/pins-check.sh`, plus `npm run typecheck && npm test` in `client/`). Paste the result summary in the PR description.
5. Never merge, never push to `mainnet-kit`, never force-push, never deploy or publish.
6. If the task is blocked, write the blocker under that task in `TASKS.md` in the Draft PR (or in the PR description if no commit is possible) and stop. Do not work around it by touching secrets, keys or deployments.
7. If no task is `open`, make no change and open no PR.
8. Tasks never require mainnet keys, deployments, publishing or secrets. If a task seems to, stop and report it as blocked.
