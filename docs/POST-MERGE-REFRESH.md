# Post-merge refresh

Three files hold numbers that only hold for the commit they were measured on:

- `.gas-snapshot` (gas per test from `forge snapshot`, with the fuzz seed fixed in `foundry.toml`). Any new test, removed test or change in fuzz runs changes it.
- The README line "forge test runs N tests (checked D), including I invariant properties. S more mainnet fork tests are skipped".
- The per-contract tables in `docs/GAS-SNAPSHOT.md` (Min, Avg, Median, Max, Calls per function, from the forge gas report for the contracts in `gas_reports`). Any new test that calls one of those contracts changes them.

After a set of test branches has merged, run on the merged checkout:

```bash
git submodule update --init --recursive
scripts/post-merge-refresh.sh            # rewrites whatever is stale
scripts/post-merge-refresh.sh --check    # changes nothing, exits 1 if any of the three is stale
```

What the script does:

1. `forge build`, then one `forge snapshot --gas-report` run with `MAINNET_FORK_RPC_URL` unset (fork tests stay skipped). The snapshot goes to a temp file first; if any test fails, nothing in the checkout changes.
2. Reads N (passed), S (skipped) from the forge summary line and I from the `[PASS] invariant_...` lines of the same run.
3. Turns the gas report of the same run into the markdown tables of `docs/GAS-SNAPSHOT.md`. Everything from the first `### ` heading to the end of that file is generated; the text above it is kept, except the `- Source:` line, which gets the check date when the tables change. If the file does not exist (a branch without C-080), it is skipped.
4. Writes `.gas-snapshot` if it differs, rewrites the README numbers (with today's date) only if a number changed, and rewrites the tables only if a table line changed.
5. Runs `forge snapshot --gas-report --check` a second time to prove the written snapshot and tables repeat. (`--gas-report` does not change the snapshot values; checked locally.)

The fuzz seed is fixed in `foundry.toml` (`[profile.default.fuzz] seed = "0x1"`), so the command by hand is `forge snapshot --check -j 4` (the job count is explained under CI gas check). Do not add `--fuzz-seed 1`: a seed on the command line replaces the configured one and gives other fuzz inputs, so the fuzz entries differ and the check fails. If `foundry.toml` has no seed, the script falls back to `--fuzz-seed 1` and the check by hand needs the same flag.

The script does not touch `src/`, `pins.json`, deployment scripts or deployment records, and it does not refresh `docs/GAS.md` (receipt-level flow numbers from the client e2e). All numbers it writes are local forge runs.

## CI gas check

The `gas-snapshot` job in `.github/workflows/ci.yml` runs plain `forge snapshot --check` on every pull request, with forge pinned to the release that wrote the file (v1.10.1). A gas change in any test shows as "Diff in <test>" lines and fails the job. Withdraw and register have fixed-input entries (`test/gas/WithdrawRegisterGas.t.sol`: delegate, permit and Permit2 withdraw, register), so their lines move only when those calls cost more or less. Adding or removing any test changes the snapshot too (new entries), so a pull request that touches tests regenerates `.gas-snapshot` with `forge snapshot` or this script and commits it. Two things keep the fuzz entries the same on a laptop and on the Linux runner. First, the job count: forge splits each fuzz campaign across workers from `-j` (default: all cores), so the snapshot is written and checked with `-j 4` (`forge snapshot -j 4`, `forge snapshot --check -j 4`; the script and the CI job pass it; `threads` in foundry.toml does not change the split). Second, `max_fuzz_dictionary_literals = 0` in foundry.toml: with source literals in the fuzz dictionary the same seed gave different inputs on macOS and on the runner, and any new test file moved other suites' fuzz gas. The scan in `Eip8151Test::test_source_hasNoHardcodedGas` runs unmetered, since `vm.readDir` returns absolute paths and its gas would depend on the checkout path.
