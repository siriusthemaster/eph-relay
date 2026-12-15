#!/usr/bin/env bash
# Local anvil only (throwaway default anvil key 0), nothing touches a public network.
# Measures the receipt gas of approve(spender, amount)-shaped calldata for spenders with 0, 3 and 4 leading zero bytes,
# in two regimes: (a) to a contract that does real work (standard calldata pricing), (b) to an EOA (calldata floor applies).
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH"
FORK="${1:-osaka}"
PORT=8599
anvil --port $PORT --hardfork "$FORK" --silent & APID=$!
trap 'kill $APID 2>/dev/null' EXIT
sleep 3
RPC=http://127.0.0.1:$PORT
FROM=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 # anvil default account 0, unlocked, local only
# runtime: PUSH1 1 PUSH1 0 SSTORE STOP ; initcode copies 6 bytes of runtime and returns it
INIT=0x6006600c60003960066000f3600160005500
SINK=$(cast send --rpc-url $RPC --unlocked --from $FROM --create $INIT --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["contractAddress"])')
# warm the slot so every measured call does the same work
cast send --rpc-url $RPC --unlocked --from $FROM $SINK 0x >/dev/null
EOA=0x1111111111111111111111111111111111111111
AMOUNT=1000000000000000000
printf "| hardfork | target | spender | leading zero bytes | zero bytes in calldata | gasUsed |\n|---|---|---|---|---|---|\n"
for spender in 0x73eae173b01a24A0666c2d184Ac6f2B50D539631 0x000000C62E0Aa1eA33BB371c789E541375C731E4 0x000000005fb6C95F24405d439A3b7D74433E53fD; do
  data=$(cast calldata "approve(address,uint256)" $spender $AMOUNT)
  zb=$(python3 -c "d=bytes.fromhex('${data#0x}');print(d.count(0))")
  lz=$(python3 -c "a=bytes.fromhex('${spender#0x}');import itertools;print(len(list(itertools.takewhile(lambda b:b==0,a))))")
  for target in $SINK $EOA; do
    g=$(cast send --rpc-url $RPC --unlocked --from $FROM $target $data --json | python3 -c 'import sys,json;print(int(json.load(sys.stdin)["gasUsed"],16))')
    name=$([[ $target == $SINK ]] && echo "contract (standard)" || echo "EOA (floor)")
    echo "| $FORK | $name | \`$spender\` | $lz | $zb | $g |"
  done
done
