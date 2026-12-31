#!/bin/bash
# Called after the common modules are ready, locally or in Actions.
set -euo pipefail
cd "$(dirname "$0")/../../.."
: "${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK. See tests/Apps/Android/README.md}"
export BA_PREBUILT_MODULES=1
for target in arm64 arm32 x86_64; do
  python3 scripts/platforms/Android/prepare-runtime.py --target "$target"
  python3 scripts/platforms/prepare-engine-deps.py --platform "Android-$target"
done
