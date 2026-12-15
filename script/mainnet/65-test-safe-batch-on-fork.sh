#!/usr/bin/env bash
# FORK ONLY. Deploys Variant 2 to a local anvil fork, then applies the JSON from 60-safe-batch.sh exactly as the Safe would send it
# (anvil impersonates the Safe), moves time 2 days, applies the execute batch and checks the result. Only the local fork is written to.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
need GOVERNOR BOUNTY_POOL
PORT=8547; L=http://127.0.0.1:$PORT
anvil --fork-url "$MAINNET_RPC_URL" --port $PORT --host 127.0.0.1 --hardfork prague --silent >/tmp/eph-relay-anvil2.log 2>&1 &
PID=$!; trap 'kill $PID 2>/dev/null || true' EXIT
for i in $(seq 1 60); do cast chain-id --rpc-url $L >/dev/null 2>&1 && break; sleep 1; done
DEP=$(cast rpc eth_accounts --rpc-url $L | python3 -c 'import json,sys;print(json.load(sys.stdin)[0])')
cast rpc anvil_impersonateAccount "$GOVERNOR" --rpc-url $L >/dev/null
cast rpc anvil_setBalance "$GOVERNOR" 0x4563918244F40000 --rpc-url $L >/dev/null
OUT=deployments/mainnet-fork-batch.json
GOVERNOR=$GOVERNOR BOUNTY_POOL=$BOUNTY_POOL ETH_ONLY=false OUT_FILE=$OUT forge script script/DeployMainnet.s.sol --rpc-url $L --broadcast --unlocked --sender "$DEP" >/dev/null 2>&1
export MAINNET_RPC_URL=$L DEPLOYMENT=$OUT
export RELAYERS="0x70997970C51812dc3A010C7d01b50e0d17dc79C8 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"
PARAMS=$(python3 -c "import json;print(json.load(open('$OUT'))['params'])")
apply() { python3 - "$1" <<'PY' | while read -r to data; do cast send "$to" "$data" --from "$GOVERNOR" --unlocked --rpc-url "$MAINNET_RPC_URL" >/dev/null && echo "  sent tx to $to"; done
import json,sys
for t in json.load(open(sys.argv[1]))["transactions"]: print(t["to"], t["data"])
PY
}
./script/mainnet/60-safe-batch.sh queue > /tmp/safe-queue.json
apply /tmp/safe-queue.json
echo "queued; before the timelock the execute batch must refuse:"
./script/mainnet/60-safe-batch.sh execute > /tmp/safe-execute.json 2>/tmp/exec.err && { echo "FAIL: execute built too early"; exit 1; } || tail -1 /tmp/exec.err
cast rpc evm_increaseTime 172801 --rpc-url $L >/dev/null; cast rpc evm_mine --rpc-url $L >/dev/null
./script/mainnet/60-safe-batch.sh execute > /tmp/safe-execute.json
apply /tmp/safe-execute.json
for r in $RELAYERS; do [ "$(cast call "$PARAMS" 'admitted(address)(bool)' "$r" --rpc-url $L)" = "true" ] || { echo "FAIL $r not admitted"; exit 1; }; echo "ok admitted $r"; done
LIVE=$(cast call "$PARAMS" 'ethCreditsLiveAt()(uint64)' --rpc-url $L | awk '{print $1}')
[ "$LIVE" != "0" ] || { echo "FAIL ETH credits not live"; exit 1; }
echo "ok ETH credits live at $LIVE; ephCreditsOpen = $(cast call "$PARAMS" 'ephCreditsOpen()(bool)' --rpc-url $L) (must be false)"
[ "$(cast call "$PARAMS" 'ephCreditsOpen()(bool)' --rpc-url $L)" = "false" ] || exit 1
echo "SAFE BATCH TEST PASSED"
