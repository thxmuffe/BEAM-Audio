#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)  # the CLI's login helper for /ai
source_file="$ROOT/src/Apps/assistant/keychain.swift"
helper="$ROOT/builds/Apps/CLI/ba_keychain"
if [[ -x "$helper" && "$helper" -nt "$source_file" && "$helper" -nt "$0" ]]; then exit 0; fi
mkdir -p "$ROOT/builds/Apps/CLI" "$ROOT/builds/intermediates/CLI/ModuleCache"
xcrun swiftc -module-cache-path "$ROOT/builds/intermediates/CLI/ModuleCache" "$source_file" -o "$helper"
