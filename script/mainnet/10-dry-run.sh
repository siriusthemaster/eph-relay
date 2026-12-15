#!/usr/bin/env bash
# DRY RUN. Simulates DeployMainnet.s.sol against live mainnet state. Sends nothing, signs nothing, needs no key or password.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
need DEPLOYER_ADDRESS GOVERNOR BOUNTY_POOL ETH_ONLY
addr_ok "$DEPLOYER_ADDRESS"; addr_ok "$GOVERNOR"; addr_ok "$BOUNTY_POOL"
[ "$(cast chain-id --rpc-url "$MAINNET_RPC_URL")" = "1" ] || { echo "RPC is not Ethereum mainnet"; exit 1; }
"$(dirname "$0")/05-check-safe.sh"
OUT=deployments/mainnet-dryrun.json
GOVERNOR=$GOVERNOR BOUNTY_POOL=$BOUNTY_POOL ETH_ONLY=$ETH_ONLY OUT_FILE=$OUT \
  forge script script/DeployMainnet.s.sol --rpc-url "$MAINNET_RPC_URL" --sender "$DEPLOYER_ADDRESS" 2>&1 | rg -v 'lint|│|╰|├|note:|^\s*$' | tee /tmp/eph-relay-dryrun.log
echo
python3 - <<'PY'
import json, subprocess, os
d = json.load(open('broadcast/DeployMainnet.s.sol/1/dry-run/run-latest.json'))
limits = [int(t['transaction'].get('gas', '0x0'), 16) for t in d['transactions']]
total = sum(limits)
gp = int(subprocess.check_output(['cast', 'gas-price', '--rpc-url', os.environ.get('MAINNET_RPC_URL', 'https://ethereum-rpc.publicnode.com')]).decode().split()[0])
print(f"transactions: {len(limits)}")
print(f"sum of forge gas limits (about 30% above real use): {total:,}")
print(f"expected real use, roughly:                        {int(total/1.3):,}")
print(f"current gas price: {gp/1e9:.3f} gwei")
for label, g in (("now", gp), ("5 gwei", 5*10**9), ("20 gwei", 20*10**9)):
    print(f"  at {label:8s} expected {int(total/1.3)*g/1e18:.5f} ETH, worst case (full limits) {total*g/1e18:.5f} ETH")
print("note: this uses today's mainnet gas rules. Sepolia already prices contract creation about 6x higher; if mainnet adopts that, multiply by about 6.")
PY
echo
echo "Dry run finished. Nothing was sent."
