#!/usr/bin/env bash
# Refresh the files that go stale when test branches merge:
#   .gas-snapshot   regenerated with `forge snapshot` (fuzz seed from foundry.toml)
#   README.md       the "forge test runs N tests (checked D), including I invariant
#                   properties. S more mainnet fork tests are skipped" line
#   docs/GAS-SNAPSHOT.md
#                   the per-contract gas tables (from the first "### " heading to the
#                   end of the file), from the gas report of the same run
#
# Usage (from any directory inside the checkout):
#   scripts/post-merge-refresh.sh            rewrite whatever is stale
#   scripts/post-merge-refresh.sh --check    change nothing; exit 1 if any file is stale
#
# All numbers come from one local forge run (forge snapshot --gas-report) on the
# current checkout. If docs/GAS-SNAPSHOT.md is absent it is skipped. The fuzz
# seed is the one in foundry.toml ([profile.default.fuzz] seed), so a bare
# `forge snapshot --check` passes on the result; without a seed there the
# script falls back to --fuzz-seed 1. Every snapshot run uses -j 4: forge splits
# each fuzz campaign across workers from the job count, so the fuzz entries only
# match the CI check (`forge snapshot --check -j 4`) with the same count. Fork tests stay skipped: MAINNET_FORK_RPC_URL
# is unset for the run. The script never touches src/, pins.json, deployments or
# scripts.
set -euo pipefail
cd "$(dirname "$0")/.."

# The seed under [profile.default.fuzz] and `--fuzz-seed 1` give different (each
# repeatable) fuzz inputs, so use the configured seed whenever there is one.
if awk '/^\[/ { s = ($0 == "[profile.default.fuzz]") } s && /^seed *=/ { f = 1 } END { exit !f }' foundry.toml; then
  seed_flag=""
  seed_desc="the foundry.toml seed"
else
  seed_flag="--fuzz-seed 1"
  seed_desc="--fuzz-seed 1"
fi
SNAP=.gas-snapshot
README=README.md
GASDOC=docs/GAS-SNAPSHOT.md

# Turn the forge gas report tables in a forge output file into the markdown
# tables of docs/GAS-SNAPSHOT.md: one "### Name (path)" section per contract, a
# deployment line and a Function / Min / Avg / Median / Max / Calls table.
gas_tables() {
  awk -F'|' '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    function commas(n,   out) {
      out = ""
      while (length(n) > 3) { out = "," substr(n, length(n) - 2) out; n = substr(n, 1, length(n) - 3) }
      return n out
    }
    /^\| [^ |]+\.sol:[^ |]+ Contract +\|/ {
      id = trim($2); sub(/ Contract$/, "", id)
      path = id; sub(/:.*/, "", path)
      name = id; sub(/^[^:]*:/, "", name)
      if (n++) print ""
      print "### " name " (" path ")"
      inblock = 1; want = 0; infn = 0
      next
    }
    !inblock { next }
    /^╰/ { inblock = 0; infn = 0; next }
    {
      a = trim($2); b = trim($3)
      if (a == "Deployment Cost") { want = 1; next }
      if (want && a ~ /^[0-9]+$/) {
        print ""
        print "Deployment cost " commas(a) " gas, deployment size " commas(b) " bytes (initcode, from the gas report)."
        want = 0; next
      }
      if (a == "Function Name") {
        print ""
        print "| Function | Min | Avg | Median | Max | Calls |"
        print "|---|---:|---:|---:|---:|---:|"
        infn = 1; next
      }
      if (infn && b ~ /^[0-9]+$/) {
        print "| " a " | " b " | " trim($4) " | " trim($5) " | " trim($6) " | " trim($7) " |"
      }
    }
  ' "$1"
}

mode=write
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (use --check or no argument)" >&2; exit 2 ;;
esac

if ! grep -Eq 'forge test runs [0-9]+ tests \(checked [^)]*\), including [0-9]+ invariant properties\. [0-9]+ more mainnet fork tests are skipped' "$README"; then
  echo "README.md: test count line not found; nothing changed" >&2
  exit 1
fi

if [ -f "$GASDOC" ] && ! grep -q '^### ' "$GASDOC"; then
  echo "$GASDOC: no \"### \" table heading found; nothing changed" >&2
  exit 1
fi

# Same job count as the CI gas-snapshot job; the fuzz inputs depend on it.
jobs_flag="-j 4"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! forge build >"$tmp/build" 2>&1; then
  tail -n 40 "$tmp/build" >&2
  echo "forge build failed; nothing changed" >&2
  exit 1
fi

# Run the suite once, writing the snapshot to a temp file. A failing test stops
# the script before anything in the checkout is changed.
if ! env -u MAINNET_FORK_RPC_URL forge snapshot $seed_flag $jobs_flag --gas-report --snap "$tmp/snap" >"$tmp/out" 2>&1; then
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

echo "fuzz seed: $seed_desc"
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

# Gas tables: the doc is split at its first "### " line; only the part from
# there to the end is generated.
doc_stale=0
if [ -f "$GASDOC" ]; then
  gas_tables "$tmp/out" >"$tmp/tables"
  if [ ! -s "$tmp/tables" ]; then
    echo "no gas report tables in the forge output; nothing changed" >&2
    exit 1
  fi
  first=$(grep -n '^### ' "$GASDOC" | head -n 1 | cut -d: -f1)
  head -n "$((first - 1))" "$GASDOC" >"$tmp/dochead"
  tail -n "+$first" "$GASDOC" >"$tmp/doctables"
  if ! cmp -s "$tmp/tables" "$tmp/doctables"; then
    doc_stale=1
  fi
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
  if [ ! -f "$GASDOC" ]; then
    echo "$GASDOC: not present, skipped"
  elif [ "$doc_stale" = 1 ]; then
    echo "$GASDOC stale: $(diff "$tmp/doctables" "$tmp/tables" | grep -c '^[<>]' || true) table lines differ"
    rc=1
  else
    echo "$GASDOC: tables up to date"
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

if [ ! -f "$GASDOC" ]; then
  echo "$GASDOC: not present, skipped"
elif [ "$doc_stale" = 1 ]; then
  today=$(LC_ALL=C date '+%-d %b %Y')
  D="$today" perl -pe \
    's/^- Source: .*/- Source: tables regenerated by `scripts\/post-merge-refresh.sh` (checked $ENV{D}) on the commit that last changed this file./' \
    "$tmp/dochead" >"$tmp/newdoc"
  cat "$tmp/tables" >>"$tmp/newdoc"
  cp "$tmp/newdoc" "$GASDOC"
  echo "$GASDOC: tables rewritten ($(grep -c '^### ' "$GASDOC") contracts)"
else
  echo "$GASDOC: tables up to date"
fi

# Prove the written snapshot and tables hold on a second run.
env -u MAINNET_FORK_RPC_URL forge snapshot $seed_flag $jobs_flag --gas-report --check >"$tmp/check" 2>&1 || {
  tail -n 40 "$tmp/check" >&2
  echo "forge snapshot --check ($seed_desc) failed on the second run" >&2
  exit 1
}
echo "forge snapshot --check ($seed_desc): passed"
if [ -f "$GASDOC" ]; then
  gas_tables "$tmp/check" >"$tmp/tables2"
  first=$(grep -n '^### ' "$GASDOC" | head -n 1 | cut -d: -f1)
  if ! tail -n "+$first" "$GASDOC" | cmp -s "$tmp/tables2" -; then
    echo "$GASDOC: tables differ on the second run" >&2
    exit 1
  fi
  echo "$GASDOC: tables repeat on the second run"
fi
