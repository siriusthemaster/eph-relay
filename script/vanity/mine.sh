#!/usr/bin/env bash
# Mine a CREATE2 salt so a contract lands on an address with leading zero bytes.
# Local only: reads forge artifacts, runs `cast create2` on this machine, sends nothing, signs nothing.
#
# usage: script/vanity/mine.sh <Contract> <constructor-sig> [args...] [-- --zeros N --deployer 0x.. --caller 0x..]
#   script/vanity/mine.sh StealthDelegate "constructor(address)" 0x73eae173b01a24A0666c2d184Ac6f2B50D539631 -- --zeros 3
#
# --deployer  the contract that executes CREATE2 (default: the EIP-7997 / Arachnid factory
#             0x4e59b44847b379578588920cA78FbF26c0B4956C). READ docs/VANITY-CREATE2.md first: our
#             contracts record msg.sender as _deployer, so through a public factory wire() can never be called.
# --caller    if set, the first 20 bytes of the salt are this address (for factories that bind the salt to
#             msg.sender, e.g. CreateX "permissioned" salts). Not needed for the plain factory.
# --zeros N   number of leading zero BYTES (each is 2 hex digits). Expected work: 256^N salts.
#
# Output: deployments/vanity-candidates/<Contract>.json with salt, init code hash, predicted address, and the
# address recomputed independently by `cast create2 --salt` (must match).
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH"

contract="$1"; shift
sig="$1"; shift
args=()
while [[ $# -gt 0 && "$1" != "--" ]]; do args+=("$1"); shift; done
[[ "${1:-}" == "--" ]] && shift
zeros=4
deployer=0x4e59b44847b379578588920cA78FbF26c0B4956C
caller=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --zeros) zeros="$2"; shift 2 ;;
    --deployer) deployer="$2"; shift 2 ;;
    --caller) caller="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[[ "$zeros" =~ ^[0-9]+$ && "$zeros" -ge 1 && "$zeros" -le 8 ]] || { echo "--zeros must be 1..8" >&2; exit 2; }

forge build --silent
creation=$(forge inspect "$contract" bytecode)
[[ "$creation" == 0x* && ${#creation} -gt 2 ]] || { echo "no bytecode for $contract" >&2; exit 1; }
if [[ "$sig" == "constructor()" ]]; then ctor=""; else ctor=$(cast abi-encode "$sig" "${args[@]}"); ctor="${ctor#0x}"; fi
initcode="${creation}${ctor}"
hash=$(cast keccak "$initcode")
prefix=$(printf '%0*d' $((zeros * 2)) 0)

echo "contract  $contract"
echo "deployer  $deployer"
echo "initcode  $(( (${#initcode} - 2) / 2 )) bytes, keccak $hash"
echo "mining    $zeros leading zero bytes (prefix 0x$prefix), expected ~$((256 ** zeros)) salts"

start=$(date +%s)
mine_args=(create2 --starts-with "$prefix" --init-code-hash "$hash" --deployer "$deployer" --jobs 0)
[[ -n "$caller" ]] && mine_args+=(--caller "$caller")
out=$(cast "${mine_args[@]}" 2>&1)
secs=$(( $(date +%s) - start ))
found=$(grep -oiE "found contract address in [0-9.]+[a-z]+" <<<"$out" | awk '{print $NF}' || true)
addr=$(grep -oiE 'Address: *0x[0-9a-f]{40}' <<<"$out" | grep -oiE '0x[0-9a-f]{40}' || true)
salt=$(grep -oiE 'Salt: *0x[0-9a-f]{64}' <<<"$out" | head -1 | awk '{print $2}' || true)
[[ -n "$addr" && -n "$salt" ]] || { echo "could not parse cast output:"; echo "$out"; exit 1; }

# independent recomputation: keccak256(0xff ++ deployer ++ salt ++ keccak256(initcode))[12:]
check=$(cast create2 --salt "$salt" --init-code-hash "$hash" --deployer "$deployer" 2>&1 | grep -oiE '^0x[0-9a-f]{40}' | head -1 || true)
manual=0x$(cast keccak "0xff${deployer#0x}${salt#0x}${hash#0x}" | cut -c27-66)
lc() { tr 'A-F' 'a-f' <<<"$1"; }
[[ "$(lc "$addr")" == "$(lc "$check")" && "$(lc "$addr")" == "$(lc "$manual")" ]] || { echo "MISMATCH $addr $check $manual" >&2; exit 1; }
[[ "$(lc "${addr:2:$((zeros*2))}")" == "$prefix" ]] || { echo "prefix check failed for $addr" >&2; exit 1; }

mkdir -p deployments/vanity-candidates
cat > "deployments/vanity-candidates/$contract.json" <<JSON
{
  "status": "candidate, not deployed",
  "contract": "$contract",
  "constructor": "$sig",
  "args": "$(IFS=,; echo "${args[*]:-}")",
  "deployer": "$deployer",
  "initCodeHash": "$hash",
  "salt": "$salt",
  "address": "$(cast to-check-sum-address "$addr")",
  "leadingZeroBytes": $zeros,
  "wallSeconds": $secs,
  "castSearchTime": "$found"
}
JSON
echo "address   $(cast to-check-sum-address "$addr")"
echo "salt      $salt"
echo "time      ${secs}s wall, cast search ${found}"
echo "wrote     deployments/vanity-candidates/$contract.json (address recomputed twice, prefix checked)"
