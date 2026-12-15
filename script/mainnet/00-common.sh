#!/usr/bin/env bash
# Sourced by the other scripts. Loads the public config and checks the tools.
export PATH="$HOME/.foundry/bin:$PATH"
KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$KIT_DIR/../.." && pwd)"
cd "$REPO"
[ -f .env.mainnet-kit ] && . ./.env.mainnet-kit
MAINNET_RPC_URL=${MAINNET_RPC_URL:-https://ethereum-rpc.publicnode.com}
need() { for v in "$@"; do [ -n "${!v:-}" ] || { echo "missing $v (see script/mainnet/env.example)"; exit 1; }; done; }
addr_ok() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "not an address: $1"; exit 1; }; }
for t in forge cast anvil python3; do command -v $t >/dev/null || { echo "missing tool $t (install Foundry: foundryup)"; exit 1; }; done
