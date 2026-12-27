#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
source_file="$ROOT/Swarm_src/cli/keychain.swift"
helper="$ROOT/builds/CLI/ba_keychain"
if [[ -x "$helper" && "$helper" -nt "$source_file" && "$helper" -nt "$0" ]]; then exit 0; fi
mkdir -p "$ROOT/builds/CLI" "$ROOT/builds/intermediates/CLI/ModuleCache"
xcrun swiftc -module-cache-path "$ROOT/builds/intermediates/CLI/ModuleCache" "$source_file" -o "$helper"
