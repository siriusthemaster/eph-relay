#!/usr/bin/env bash
# Unbond a relayer on Sepolia: RelayerRegistry.requestExit() and, after UNBOND_DELAY, withdrawBond().
# Sepolia only: refuses any chain id other than 11155111. Never prints the key.
#
# Usage (from the repository root, with the relayer's client/.env loaded):
#   set -a; . client/.env; set +a
#   script/exit-sepolia.sh status     # read only: bond, exitAt, registered, ejected
#   script/exit-sepolia.sh request    # sends requestExit()
#   script/exit-sepolia.sh withdraw   # sends withdrawBond(), only once exitAt has passed
#
# Reads RPC_URL and REGISTRY from the environment (the same names as client/.env.example), and one signer:
#   RELAYER_ACCOUNT      name of a cast keystore in ~/.foundry/keystores (preferred). Create it once with
#                        `cast wallet import <name> --interactive`; cast then asks for the keystore password, or
#                        reads it from the file named in ETH_PASSWORD. The key is never on any command line.
#   RELAYER_PRIVATE_KEY  used only when RELAYER_ACCOUNT is unset. It is passed to cast with --private-key, so it
#                        is visible in the local process list while cast runs.
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH"

usage() { echo "usage: $0 status|request|withdraw" >&2; exit 2; }
[ $# -eq 1 ] || usage
ACTION=$1
case "$ACTION" in status|request|withdraw) ;; *) usage ;; esac

for k in RPC_URL REGISTRY; do
  [ -n "${!k:-}" ] || { echo "missing $k" >&2; exit 1; }
done

if [ -n "${RELAYER_ACCOUNT:-}" ]; then
  # Keystore signer: drop the raw key from this process and its children.
  unset RELAYER_PRIVATE_KEY
  SIGNER=(--account "$RELAYER_ACCOUNT")
  SIGNER_DESC="keystore account $RELAYER_ACCOUNT"
elif [ -n "${RELAYER_PRIVATE_KEY:-}" ]; then
  SIGNER=(--private-key "$RELAYER_PRIVATE_KEY")
  SIGNER_DESC="RELAYER_PRIVATE_KEY (visible in the process list while cast runs)"
else
  echo "missing RELAYER_ACCOUNT (keystore name) or RELAYER_PRIVATE_KEY" >&2; exit 1
fi

CHAIN_ID=$(cast chain-id --rpc-url "$RPC_URL")
[ "$CHAIN_ID" = "11155111" ] || { echo "not Sepolia (chain id $CHAIN_ID): refusing" >&2; exit 1; }

RELAYER=$(cast wallet address "${SIGNER[@]}")

status() {
  # relayers(address) returns (uint128 bond, uint64 exitAt, bool registered, bool ejected, address signer, bytes32 metaHash)
  local out
  out=$(cast call "$REGISTRY" "relayers(address)(uint128,uint64,bool,bool,address,bytes32)" "$RELAYER" --rpc-url "$RPC_URL")
  BOND=$(sed -n 1p <<<"$out" | awk '{print $1}')
  EXIT_AT=$(sed -n 2p <<<"$out" | awk '{print $1}')
  REGISTERED=$(sed -n 3p <<<"$out")
  EJECTED=$(sed -n 4p <<<"$out")
  NOW=$(cast block latest --field timestamp --rpc-url "$RPC_URL")
  echo "relayer    $RELAYER"
  echo "signer     $SIGNER_DESC"
  echo "registry   $REGISTRY"
  echo "bond       $BOND (wei of the registry token)"
  echo "registered $REGISTERED"
  echo "ejected    $EJECTED"
  echo "exitAt     $EXIT_AT (0 = no exit requested)"
  echo "block time $NOW"
}

status
case "$ACTION" in
  status) ;;
  request)
    [ "$REGISTERED" = "true" ] || { echo "not registered: nothing to exit" >&2; exit 1; }
    [ "$EXIT_AT" = "0" ] || { echo "exit already requested (exitAt $EXIT_AT)" >&2; exit 1; }
    cast send "$REGISTRY" "requestExit()" --rpc-url "$RPC_URL" "${SIGNER[@]}"
    echo "requestExit sent. Keep the challenge watcher running until withdrawBond has gone through."
    ;;
  withdraw)
    [ "$EXIT_AT" != "0" ] || { echo "no exit requested: run '$0 request' first" >&2; exit 1; }
    [ "$NOW" -ge "$EXIT_AT" ] || { echo "too early: exitAt $EXIT_AT, block time $NOW ($((EXIT_AT - NOW)) s left)" >&2; exit 1; }
    cast send "$REGISTRY" "withdrawBond()" --rpc-url "$RPC_URL" "${SIGNER[@]}"
    echo "withdrawBond sent."
    ;;
esac
