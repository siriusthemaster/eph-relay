#!/usr/bin/env bash
# READ ONLY. Checks deployments/mainnet.json against the chain: code present, wiring, gates closed, real EPH.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
F=${DEPLOYMENT:-deployments/mainnet.json}
[ -f "$F" ] || { echo "no $F"; exit 1; }
R=$MAINNET_RPC_URL
[ "$(cast chain-id --rpc-url "$R")" = "1" ] || { echo "RPC is not Ethereum mainnet"; exit 1; }
j() { python3 -c "import json;print(json.load(open('$F'))['$1'])"; }
low() { echo "$1" | tr 'A-F' 'a-f'; }
eq() { [ "$(low "$1")" = "$(low "$2")" ] || { echo "MISMATCH $3: $1 vs $2"; exit 1; }; echo "ok $3"; }
ONLY=$(j ethCreditsOnly)   # True / False (written by DeployMainnet.s.sol)
KEYS="params forwarder registry tank delegate"; [ "$ONLY" = "True" ] || KEYS="$KEYS spotSource oracle"
for k in $KEYS; do
  [ "$(cast code "$(j $k)" --rpc-url "$R" | wc -c)" -gt 4 ] || { echo "no code for $k"; exit 1; }; echo "ok code $k $(j $k)"
done
eq "$(j eph)" 0xc1A5D2A623C44408553Fe720570530e1710b9F46 "eph is the real EPH"
eq "$(cast call "$(j forwarder)" 'registry()(address)' --rpc-url "$R")" "$(j registry)" "forwarder.registry"
eq "$(cast call "$(j forwarder)" 'tank()(address)' --rpc-url "$R")" "$(j tank)" "forwarder.tank"
eq "$(cast call "$(j params)" 'registry()(address)' --rpc-url "$R")" "$(j registry)" "params.registry"
eq "$(cast call "$(j params)" 'governor()(address)' --rpc-url "$R")" "$(j governor)" "params.governor"
eq "$(cast call "$(j params)" 'bountyPool()(address)' --rpc-url "$R")" "$(j bountyPool)" "params.bountyPool"
eq "$(cast call "$(j registry)" 'eph()(address)' --rpc-url "$R")" "$(j eph)" "registry.eph"
eq "$(cast call "$(j tank)" 'eph()(address)' --rpc-url "$R")" "$(j eph)" "tank.eph"
eq "$(cast call "$(j tank)" 'forwarder()(address)' --rpc-url "$R")" "$(j forwarder)" "tank.forwarder"
eq "$(cast call "$(j delegate)" 'forwarder()(address)' --rpc-url "$R")" "$(j forwarder)" "delegate.forwarder"
eq "$(cast call "$(j params)" 'tank()(address)' --rpc-url "$R")" "$(j tank)" "params.tank"
if [ "$ONLY" = "True" ]; then
  eq "$(cast call "$(j params)" 'ethCreditsOnly()(bool)' --rpc-url "$R")" true "params.ethCreditsOnly (EPH credits hard-closed)"
  eq "$(cast call "$(j tank)" 'oracle()(address)' --rpc-url "$R")" 0x0000000000000000000000000000000000000000 "tank.oracle is empty"
else
  eq "$(cast call "$(j params)" 'ethCreditsOnly()(bool)' --rpc-url "$R")" false "params.ethCreditsOnly is false"
  eq "$(cast call "$(j tank)" 'oracle()(address)' --rpc-url "$R")" "$(j oracle)" "tank.oracle"
  eq "$(cast call "$(j oracle)" 'source()(address)' --rpc-url "$R")" "$(j spotSource)" "oracle.source"
fi
GOVERNOR=$(j governor) BOUNTY_POOL=$(j bountyPool) "$(dirname "$0")/05-check-safe.sh"
echo "ethCreditsLiveAt (must be 0 right after deploy): $(cast call "$(j params)" 'ethCreditsLiveAt()(uint64)' --rpc-url "$R")"
echo "ephCreditsOpen   (must be false):                $(cast call "$(j params)" 'ephCreditsOpen()(bool)' --rpc-url "$R")"
echo "minTimelock: $(cast call "$(j params)" 'minTimelock()(uint256)' --rpc-url "$R") s, ephCreditDelay: $(cast call "$(j params)" 'ephCreditDelay()(uint256)' --rpc-url "$R") s"
echo "admission open (0 = only admitted relayers): $(cast call "$(j params)" 'get(uint8)(uint256)' 10 --rpc-url "$R")"
[ "$ONLY" = "True" ] || echo "spot wei per 1e18 EPH from the real v4 pool: $(cast call "$(j spotSource)" 'spotWeiPerEph()(uint256)' --rpc-url "$R")"
echo "ALL CHECKS PASSED"
echo "pins: deployed runtime code vs pins.json (immutables masked)"
"$(dirname "$0")/../../scripts/pins-check.sh" "$F" "$R"
