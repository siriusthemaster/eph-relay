#!/usr/bin/env bash
# Source verification on Etherscan (and Sourcify) for the mainnet deployment. No signing, needs ETHERSCAN_API_KEY.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
need ETHERSCAN_API_KEY
F=${DEPLOYMENT:-deployments/mainnet.json}
j() { python3 -c "import json;print(json.load(open('$F'))['$1'])"; }
v() { forge verify-contract "$1" "$2" --chain mainnet --verifier etherscan --etherscan-api-key "$ETHERSCAN_API_KEY" ${3:+--constructor-args "$3"} 2>&1 | sed "s/$ETHERSCAN_API_KEY/***/g" | rg -i 'guid|error|already' | head -2; }
G=$(j governor); B=$(j bountyPool); ONLY=$(j ethCreditsOnly); [ "$ONLY" = "True" ] && OB=true || OB=false
v "$(j params)" src/RelayerParams.sol:RelayerParams "$(cast abi-encode 'c(address,address,uint256,uint256,bool)' "$G" "$B" 172800 2592000 $OB)"
v "$(j forwarder)" src/StealthForwarder.sol:StealthForwarder "$(cast abi-encode 'c(address,address)' "$(j params)" "$(j permit2)")"
v "$(j registry)" src/RelayerRegistry.sol:RelayerRegistry "$(cast abi-encode 'c(address,address,address)' "$(j eph)" "$(j params)" "$(j forwarder)")"
if [ "$ONLY" != "True" ]; then
v "$(j spotSource)" src/oracle/V4SpotSource.sol:V4SpotSource "$(cast abi-encode 'c(address,bytes32)' "$(j stateView)" "$(j poolId)")"
v "$(j oracle)" src/oracle/SampledTwapOracle.sol:SampledTwapOracle "$(cast abi-encode 'c(address,uint256,uint256,uint256,uint256)' "$(j spotSource)" 60 1800 7200 1000)"
fi
v "$(j tank)" src/GasTank.sol:GasTank "$(cast abi-encode 'c(address,address,address,address)' "$(j eph)" "$(j params)" "$(j forwarder)" "$(j oracle)")"
v "$(j delegate)" src/StealthDelegate.sol:StealthDelegate "$(cast abi-encode 'c(address)' "$(j forwarder)")"
