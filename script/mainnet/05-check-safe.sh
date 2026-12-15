#!/usr/bin/env bash
# READ ONLY. The pre-broadcast Safe check. GOVERNOR (and BOUNTY_POOL, if it is the same Safe) must be the 2-of-3 Safe of Sirius:
# it has code, getThreshold()==2, getOwners() is exactly the 3 signers, no modules, no guard. Prints VERSION and the singleton.
# Every other script that needs a governor calls this first, and a failure stops the run.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
need GOVERNOR BOUNTY_POOL
addr_ok "$GOVERNOR"; addr_ok "$BOUNTY_POOL"
R=${SAFE_CHECK_RPC:-$MAINNET_RPC_URL}
SIGNERS="0x5311674481Df1dB9Ab5c4696032a4D16be5B9459 0x8bbF58E326788788352Bb34C81A8a0b3b55Ef0ae 0x1391e829D075dE84175744ca258525c8B9fc9BF3"
low() { echo "$1" | tr 'A-F' 'a-f'; }
[ "$(cast chain-id --rpc-url "$R")" = "1" ] || { echo "RPC is not Ethereum mainnet"; exit 1; }
check() {
  local S=$1 NAME=$2
  [ "$(cast code "$S" --rpc-url "$R" | wc -c)" -gt 4 ] || { echo "FAIL $NAME $S has no code on mainnet"; exit 1; }
  local T; T=$(cast call "$S" 'getThreshold()(uint256)' --rpc-url "$R")
  [ "$T" = "2" ] || { echo "FAIL $NAME threshold is $T, expected 2"; exit 1; }
  local OWN; OWN=$(cast call "$S" 'getOwners()(address[])' --rpc-url "$R" | tr -d '[] ' | tr ',' '\n' | tr 'A-F' 'a-f' | sort | tr '\n' ' ')
  local WANT; WANT=$(for a in $SIGNERS; do low "$a"; done | sort | tr '\n' ' ')
  [ "$OWN" = "$WANT" ] || { echo "FAIL $NAME owners differ. onchain: $OWN expected: $WANT"; exit 1; }
  local MODS; MODS=$(cast call "$S" 'getModulesPaginated(address,uint256)(address[],address)' 0x0000000000000000000000000000000000000001 10 --rpc-url "$R" | head -1)
  [ "$MODS" = "[]" ] || { echo "FAIL $NAME has Safe modules enabled: $MODS"; exit 1; }
  local GUARD; GUARD=$(cast storage "$S" 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8 --rpc-url "$R")
  [ "$(low "$GUARD")" = "0x0000000000000000000000000000000000000000000000000000000000000000" ] || { echo "FAIL $NAME has a transaction guard set: $GUARD"; exit 1; }
  echo "ok $NAME $S: code present, threshold 2, owners = the 3 signers, no modules, no guard"
  echo "   VERSION $(cast call "$S" 'VERSION()(string)' --rpc-url "$R"), nonce $(cast call "$S" 'nonce()(uint256)' --rpc-url "$R"), singleton $(cast storage "$S" 0x0 --rpc-url "$R" | sed 's/0x000000000000000000000000/0x/')"
}
check "$GOVERNOR" GOVERNOR
if [ "$(low "$BOUNTY_POOL")" != "$(low "$GOVERNOR")" ]; then check "$BOUNTY_POOL" BOUNTY_POOL; else echo "ok BOUNTY_POOL is the same Safe as GOVERNOR (Sirius's decision)"; fi
echo "SAFE CHECK PASSED"
