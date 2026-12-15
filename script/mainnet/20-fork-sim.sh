#!/usr/bin/env bash
# FORK SIMULATION. Forks mainnet into a local anvil (127.0.0.1:8546), deploys with an unlocked anvil account and runs the
# full smoke test against the real EPH, the real Permit2 and the real Uniswap v4 EPH pool. Only the local fork is written to.
# Needs no key, no keystore and no password. Takes a few minutes. The REAL Safe (GOVERNOR = BOUNTY_POOL in .env.mainnet-kit) is the
# governor of the fork deployment: anvil impersonates it, so no signer key exists or is needed. On mainnet the same calls are
# Safe transactions that 2 of the 3 signers approve; the contracts only see msg.sender == the Safe.
# By default runs the variant chosen in .env.mainnet-kit (ETH_ONLY, default false = Variant 2, Sirius 9.12.2026), the same one as the
# dry run and the broadcast command. SIM_VARIANTS="false true" runs both variants, SIM_VARIANTS=true runs only the ETH-only one.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
if [ -z "${ETH_ONLY_RUN:-}" ]; then
  need ETH_ONLY
  for m in ${SIM_VARIANTS:-$ETH_ONLY}; do ETH_ONLY_RUN=$m "$0"; done
  exit 0
fi
need GOVERNOR BOUNTY_POOL
addr_ok "$GOVERNOR"; addr_ok "$BOUNTY_POOL"
echo "=== fork simulation, ETH_ONLY=$ETH_ONLY_RUN, governor $GOVERNOR ==="
PORT=8546
LOCAL_RPC=http://127.0.0.1:$PORT
anvil --fork-url "$MAINNET_RPC_URL" --port $PORT --host 127.0.0.1 --hardfork prague --silent >/tmp/eph-relay-anvil.log 2>&1 &
ANVIL_PID=$!
trap 'kill $ANVIL_PID 2>/dev/null || true' EXIT
for i in $(seq 1 60); do cast chain-id --rpc-url $LOCAL_RPC >/dev/null 2>&1 && break; sleep 1; done
[ "$(cast chain-id --rpc-url $LOCAL_RPC)" = "1" ] || { echo "fork did not start"; exit 1; }
SAFE_CHECK_RPC=$LOCAL_RPC "$(dirname "$0")/05-check-safe.sh"   # the fork must contain the same 2-of-3 Safe
SIM_DEPLOYER=$(cast rpc eth_accounts --rpc-url $LOCAL_RPC | python3 -c 'import json,sys;print(json.load(sys.stdin)[0])')
cast rpc anvil_impersonateAccount "$GOVERNOR" --rpc-url $LOCAL_RPC >/dev/null
cast rpc anvil_setBalance "$GOVERNOR" 0x4563918244F40000 --rpc-url $LOCAL_RPC >/dev/null   # 5 ETH, fork only
echo "fork deployer (anvil account) $SIM_DEPLOYER, fork governor = the real Safe (impersonated) $GOVERNOR, bounty pool $BOUNTY_POOL"
rm -f deployments/mainnet-fork.json
GOVERNOR=$GOVERNOR BOUNTY_POOL=$BOUNTY_POOL ETH_ONLY=$ETH_ONLY_RUN OUT_FILE=deployments/mainnet-fork.json \
  forge script script/DeployMainnet.s.sol --rpc-url $LOCAL_RPC --broadcast --unlocked --sender "$SIM_DEPLOYER" 2>&1 | rg -v 'lint|│|╰|├|note:|^\s*$' | tail -30
python3 - <<'PY'
import json
d = json.load(open('broadcast/DeployMainnet.s.sol/1/run-latest.json'))
tot = sum(int(r['gasUsed'], 16) for r in d['receipts'])
print(f"fork deployment: {len(d['receipts'])} transactions, {tot:,} gas used in total")
PY
(cd client && GOVERNOR_ADDR=$GOVERNOR FORK_RPC_URL=$LOCAL_RPC EXPECT_ETH_ONLY=$ETH_ONLY_RUN npx tsx scripts/smoke-mainnet-fork.ts)
echo "Fork simulation finished. Only the local anvil fork was written to; it is shut down now."
