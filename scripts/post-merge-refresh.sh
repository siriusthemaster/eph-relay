#!/usr/bin/env bash
# Refresh the files that go stale when test branches merge:
#   .gas-snapshot   regenerated with `forge snapshot --fuzz-seed 1`
#   README.md       the "forge test runs N tests (checked D), including I invariant
#                   properties. S more mainnet fork tests are skipped" line
#
# Usage (from any directory inside the checkout):
#   scripts/post-merge-refresh.sh            rewrite .gas-snapshot and the README line
#   scripts/post-merge-refresh.sh --check    change nothing; exit 1 if either is stale
#
# All numbers come from one local forge run on the current checkout. The fixed
# fuzz seed makes fuzz gas repeat, so `forge snapshot --fuzz-seed 1 --check`
# passes on the result. Fork tests stay skipped: MAINNET_FORK_RPC_URL is unset
# for the run. The script never touches src/, pins.json, deployments or scripts.
set -euo pipefail
cd "$(dirname "$0")/.."

SEED=1
SNAP=.gas-snapshot
README=README.md

mode=write
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (use --check or no argument)" >&2; exit 2 ;;
esac

if ! grep -Eq 'forge test runs [0-9]+ tests \(checked [^)]*\), including [0-9]+ invariant properties\. [0-9]+ more mainnet fork tests are skipped' "$README"; then
  echo "README.md: test count line not found; nothing changed" >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! forge build >"$tmp/build" 2>&1; then
  tail -n 40 "$tmp/build" >&2
  echo "forge build failed; nothing changed" >&2
  exit 1
fi

# Run the suite once, writing the snapshot to a temp file. A failing test stops
# the script before anything in the checkout is changed.
if ! env -u MAINNET_FORK_RPC_URL forge snapshot --fuzz-seed "$SEED" --snap "$tmp/snap" >"$tmp/out" 2>&1; then
  tail -n 40 "$tmp/out" >&2
  echo "forge snapshot failed; nothing changed" >&2
  exit 1
fi

summary=$(grep -E '^Ran [0-9]+ test suites? in .*tests passed' "$tmp/out" | tail -n 1 || true)
if [ -z "$summary" ]; then
  tail -n 20 "$tmp/out" >&2
  echo "could not read the forge summary line; nothing changed" >&2
  exit 1
fi
passed=$(printf '%s\n' "$summary" | sed -E 's/.*: ([0-9]+) tests passed.*/\1/')
failed=$(printf '%s\n' "$summary" | sed -E 's/.* ([0-9]+) failed.*/\1/')
skipped=$(printf '%s\n' "$summary" | sed -E 's/.* ([0-9]+) skipped.*/\1/')
invariants=$(grep -cE '^\[PASS\] invariant_' "$tmp/out" || true)

if [ "$failed" != 0 ]; then
  echo "$summary" >&2
  echo "failing tests; nothing changed" >&2
  exit 1
fi

echo "forge: $passed passed, $failed failed, $skipped skipped; invariant properties: $invariants"

# Compare (or rewrite) the README numbers. The date is only changed in write
# mode and only when a number changes.
current=$(grep -Eo 'forge test runs [0-9]+ tests \(checked [^)]*\), including [0-9]+ invariant properties\. [0-9]+ more' "$README" | head -n 1)
cur_passed=$(printf '%s\n' "$current" | sed -E 's/forge test runs ([0-9]+) tests.*/\1/')
cur_inv=$(printf '%s\n' "$current" | sed -E 's/.*including ([0-9]+) invariant.*/\1/')
cur_skip=$(printf '%s\n' "$current" | sed -E 's/.*properties\. ([0-9]+) more/\1/')
readme_stale=0
if [ "$cur_passed $cur_inv $cur_skip" != "$passed $invariants $skipped" ]; then
  readme_stale=1
fi

snap_stale=0
if [ ! -f "$SNAP" ] || ! cmp -s "$tmp/snap" "$SNAP"; then
  snap_stale=1
fi

if [ "$mode" = check ]; then
  rc=0
  if [ "$readme_stale" = 1 ]; then
    echo "README.md stale: says $cur_passed tests, $cur_inv invariant properties, $cur_skip skipped; measured $passed, $invariants, $skipped"
    rc=1
  else
    echo "README.md: counts match"
  fi
  if [ "$snap_stale" = 1 ]; then
    if [ -f "$SNAP" ]; then
      echo "$SNAP stale: $(diff "$SNAP" "$tmp/snap" | grep -c '^[<>]' || true) lines differ"
    else
      echo "$SNAP missing"
    fi
    rc=1
  else
    echo "$SNAP: up to date"
  fi
  exit "$rc"
fi

if [ "$snap_stale" = 1 ]; then
  cp "$tmp/snap" "$SNAP"
  echo "$SNAP rewritten ($(wc -l <"$SNAP" | tr -d ' ') entries)"
else
  echo "$SNAP: up to date"
fi

if [ "$readme_stale" = 1 ]; then
  today=$(LC_ALL=C date '+%-d %b %Y')
  P="$passed" I="$invariants" S="$skipped" D="$today" perl -0pi -e \
    's/forge test runs [0-9]+ tests \(checked [^)]*\), including [0-9]+ invariant properties\. [0-9]+ more/forge test runs $ENV{P} tests (checked $ENV{D}), including $ENV{I} invariant properties. $ENV{S} more/' \
    "$README"
  echo "README.md: $passed tests (checked $today), $invariants invariant properties, $skipped skipped"
else
  echo "README.md: counts match"
fi

# Prove the written snapshot holds on a second run.
env -u MAINNET_FORK_RPC_URL forge snapshot --fuzz-seed "$SEED" --check >"$tmp/check" 2>&1 || {
  tail -n 40 "$tmp/check" >&2
  echo "forge snapshot --fuzz-seed $SEED --check failed on the second run" >&2
  exit 1
}
echo "forge snapshot --fuzz-seed $SEED --check: passed"
