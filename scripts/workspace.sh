# Sourced by the PATH commands in aliases/. Match physical paths, including subdirectories.
core=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
workspace=$(dirname "$core")
product=${OPENSOUND_ROOT:-"$workspace/OpenSound"}
if [ -d "$product" ]; then product=$(CDPATH= cd -- "$product" && pwd -P); fi
case "$(pwd -P)" in
  "$core"|"$core"/*) scope=core ;;
  "$product"|"$product"/*) scope=product ;;
  "$workspace") scope=both ;;
  *) echo "Run this command in $workspace or either checkout." >&2; exit 2 ;;
esac
export BEAM_AUDIO_ROOT="$core" OPENSOUND_ROOT="$product"
