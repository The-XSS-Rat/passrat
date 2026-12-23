#!/bin/bash
# Usage: ELECTRON=/path/to/Electron ./run.sh
set -euo pipefail
cd "$(dirname "$0")"; W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
NODE_INC=${NODE_INC:-/opt/homebrew/include/node}; C=../../Sources/PassRatCore
clang -c -I"$NODE_INC" addon.c -o "$W/addon.o"
swiftc -emit-library -module-name Shim -o "$W/addon.node" "$C/Origin.swift" "$C/Vault.swift" "$C/Filler.swift" shim.swift "$W/addon.o" -Xlinker -undefined -Xlinker dynamic_lookup
ADDON="$W/addon.node" PROFILE="$W/profile" "$ELECTRON" .
