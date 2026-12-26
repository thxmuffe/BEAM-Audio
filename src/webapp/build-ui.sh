#!/bin/bash
set -euo pipefail
source_dir=$(cd "$(dirname "$0")" && pwd)
target="$source_dir/../../builds/webapp/assets"
mkdir -p "$target"
cp "$source_dir/shared/"* "$source_dir/public/"* "$source_dir/../styles/styles.css" "$source_dir/../styles/beam-audio.svg" "$target/"
echo "Built BEAM Audio WebApp in builds/webapp/assets"
