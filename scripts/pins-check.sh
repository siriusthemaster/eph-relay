#!/usr/bin/env bash
# Verify eph-relay code against pins.json.
#   scripts/pins-check.sh                                   forge build, then compare out/ with pins.json
#   scripts/pins-check.sh deployments/mainnet.json <rpc>    compare the deployed mainnet code with pins.json (read-only)
set -euo pipefail
cd "$(dirname "$0")/.."
if [ $# -ge 2 ]; then
  node scripts/pins.mjs onchain "$1" "$2"
else
  forge build >/dev/null 2>&1
  node scripts/pins.mjs check
fi
