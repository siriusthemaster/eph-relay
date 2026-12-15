#!/usr/bin/env bash
# READ ONLY. Builds the Safe transactions for the Safe UI "Transaction Builder" (JSON batch, to + value + calldata). Sends nothing.
#   RELAYERS="0xAAA... 0xBBB..." ./script/mainnet/60-safe-batch.sh queue     > safe-queue.json     # run right after the deploy
#   RELAYERS="0xAAA... 0xBBB..." ./script/mainnet/60-safe-batch.sh execute   > safe-execute.json   # run 2 days later, same RELAYERS, same order
# List here only relayers that were NOT admitted at deploy time through INITIAL_RELAYERS (queue refuses an already admitted one).
# queue:   ADMIT for each relayer, then GO_LIVE_ETH (starts ETH credits and the 30 day clock for EPH credits). Each waits the 2 day timelock.
# execute: params.execute(id) for the same proposals. Anyone may call execute; the Safe may do it too. The ids are computed
#          from the proposal counter and checked against the chain (eta must exist and have passed), so a wrong order fails here.
# The relayers post their own 1,000,000 EPH bond with RelayerRegistry.register; the Safe does not pay a bond.
set -euo pipefail
. "$(dirname "$0")/00-common.sh"
MODE=${1:?usage: 60-safe-batch.sh queue|execute}
RELAYERS=${RELAYERS:-}   # may be empty when every relayer was admitted at deploy time (INITIAL_RELAYERS): then the batch is only GO_LIVE_ETH
F=${DEPLOYMENT:-deployments/mainnet.json}
[ -f "$F" ] || { echo "no $F (run the deploy first)" >&2; exit 1; }
R=$MAINNET_RPC_URL
RELAYERS="$RELAYERS" MODE="$MODE" F="$F" R="$R" python3 - <<'PY'
import json, os, re, subprocess, sys, time
def cast(*a): return subprocess.check_output(["cast", *a], text=True).strip()
mode, F, R = os.environ["MODE"], os.environ["F"], os.environ["R"]
dep = json.load(open(F))
params = dep["params"]
assert dep["chainId"] == 1 and dep["ethCreditsOnly"] is False, "deployment file is not the Variant 2 mainnet deployment"
relayers = os.environ["RELAYERS"].split()
for r in relayers:
    assert re.fullmatch(r"0x[0-9a-fA-F]{40}", r), f"not an address: {r}"
assert len(set(x.lower() for x in relayers)) == len(relayers), "duplicate relayer"
assert cast("chain-id", "--rpc-url", R) == "1", "RPC is not mainnet"
if mode == "queue":
    for r in relayers:
        assert cast("call", params, "admitted(address)(bool)", r, "--rpc-url", R) == "false", f"{r} is already admitted (INITIAL_RELAYERS?): remove it from RELAYERS"
Z32 = "0x" + "00" * 32
ADMIT, GO_LIVE_ETH = 1, 5
props = [(ADMIT, 0, r, 1, f"admit relayer {r}") for r in relayers] + [(GO_LIVE_ETH, 0, "0x0000000000000000000000000000000000000000", 0, "go live: ETH credits")]
count = int(cast("call", params, "proposalCount()(uint256)", "--rpc-url", R).split()[0])
txs, rows = [], []
if mode == "queue":
    assert count == 0, f"proposalCount is already {count}: this batch assumes a fresh deployment, check what was queued before"
    for k, p, t, v, label in props:
        data = cast("calldata", "queue(uint8,uint8,address,uint256,bytes32)", str(k), str(p), t, str(v), Z32)
        txs.append({"to": params, "value": "0", "data": data, "contractMethod": None, "contractInputs": None}); rows.append((label, data))
elif mode == "execute":
    now = int(cast("block", "latest", "--field", "timestamp", "--rpc-url", R))
    for i, (k, p, t, v, label) in enumerate(props, start=1):
        pid = cast("keccak", cast("abi-encode", "f(uint8,uint8,address,uint256,bytes32,uint256)", str(k), str(p), t, str(v), Z32, str(i)))
        eta = int(cast("call", params, "proposals(bytes32)(uint8,uint8,address,uint256,bytes32,uint64)", pid, "--rpc-url", R).splitlines()[-1].split()[0])
        assert eta != 0, f"proposal {i} ({label}) is not queued (wrong RELAYERS or order, or already executed)"
        assert now >= eta, f"proposal {i} ({label}) is not executable before {eta} (chain time {now})"
        data = cast("calldata", "execute(bytes32)", pid)
        txs.append({"to": params, "value": "0", "data": data, "contractMethod": None, "contractInputs": None}); rows.append((f"{label} (id {pid})", data))
else:
    sys.exit("mode must be queue or execute")
print(f"Safe batch '{mode}': {len(txs)} transactions, all to RelayerParams {params}, value 0", file=sys.stderr)
for label, data in rows:
    print(f"  {label}\n    data {data}", file=sys.stderr)
print(json.dumps({"version": "1.0", "chainId": "1", "createdAt": int(time.time() * 1000),
                  "meta": {"name": f"eph-relay {mode}", "description": f"RelayerParams {params}: {mode}"},
                  "transactions": txs}, indent=2))
PY
