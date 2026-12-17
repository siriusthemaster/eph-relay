# Post-merge refresh

Two files hold numbers that only hold for the commit they were measured on:

- `.gas-snapshot` (gas per test from `forge snapshot --fuzz-seed 1`). Any new test, removed test or change in fuzz runs changes it.
- The README line "forge test runs N tests (checked D), including I invariant properties. S more mainnet fork tests are skipped".

After a set of test branches has merged, run on the merged checkout:

```bash
git submodule update --init --recursive
scripts/post-merge-refresh.sh            # rewrites .gas-snapshot and the README line
scripts/post-merge-refresh.sh --check    # changes nothing, exits 1 if either is stale
```

What the script does:

1. `forge build`, then one `forge snapshot --fuzz-seed 1` run with `MAINNET_FORK_RPC_URL` unset (fork tests stay skipped). The snapshot goes to a temp file first; if any test fails, nothing in the checkout changes.
2. Reads N (passed), S (skipped) from the forge summary line and I from the `[PASS] invariant_...` lines of the same run.
3. Writes `.gas-snapshot` if it differs, and rewrites the README numbers (with today's date) only if a number changed.
4. Runs `forge snapshot --fuzz-seed 1 --check` a second time to prove the written snapshot repeats.

Use the same seed when checking by hand: `forge snapshot --fuzz-seed 1 --check`. Without a fixed seed the fuzz gas averages move between runs and the check fails.

The script does not touch `src/`, `pins.json`, deployment scripts or deployment records, and it does not refresh `docs/GAS-SNAPSHOT.md` or `docs/GAS.md`. All numbers it writes are local forge runs.
