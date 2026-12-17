#!/usr/bin/env bash
# Verify eph-relay code against pins.json.
#   scripts/pins-check.sh                                   forge build, then compare out/ with pins.json
#   scripts/pins-check.sh deployments/mainnet.json <rpc>    compare the deployed mainnet code with pins.json (read-only)
set -euo pipefail
cd "$(dirname "$0")/.."
if [ $# -ge 2 ]; then
  node scripts/pins.mjs onchain "$1" "$2"
else
  strict=0
  forge build >/dev/null 2>&1
  # On proposal branches a failing strict check must not stop the script before the proposal comparison.
  node scripts/pins.mjs check || strict=$?
  # Proposal branches (proposal/*) change contract code on purpose and are not deployed. There the strict
  # check above still runs and prints its result, then scripts/pins-proposal.mjs decides the exit status:
  # a contract fails only if its runtime code without the CBOR metadata differs from the base branch build.
  # Contracts that only import a changed file differ in metadata alone and pass. pins.json is not edited.
  # Every other branch, including main and mainnet-kit, keeps the strict check only.
  head="${PINS_HEAD_REF:-${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-}}}"
  if [ -z "$head" ]; then head="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"; fi
  case "$head" in
    proposal/*)
      echo "branch $head is a proposal branch: strict pins result above is informational"
      node scripts/pins-proposal.mjs
      ;;
    *)
      exit "${strict:-0}"
      ;;
  esac
fi
