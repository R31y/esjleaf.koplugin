#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-}
profile="$repo/.work/emulator"
width=1072; height=1448; dpi=300
mock=0
while (( $# )); do
    case "$1" in
        --runtime) runtime=$2; shift 2;;
        --profile) profile=$2; shift 2;;
        --width) width=$2; shift 2;;
        --height) height=$2; shift 2;;
        --dpi) dpi=$2; shift 2;;
        --mock) mock=1; shift;;
        *) echo "Unknown argument $1" >&2; exit 2;;
    esac
done
for number in "$width" "$height" "$dpi"; do [[ "$number" =~ ^[1-9][0-9]*$ ]] || exit 2; done
runtime=$(realpath "$runtime")
if [[ -e "$profile" && ! -f "$profile/.esjzone-dev-profile" ]]; then
    echo 'Refusing non-project profile; choose a new --profile path' >&2; exit 1
fi
mkdir -p "$profile"
profile=$(realpath "$profile")
printf '%s\n' "$repo" > "$profile/.esjzone-dev-profile"
bash "$repo/scripts/install-dev.sh" --runtime "$runtime" --profile "$profile"
export KO_HOME="$profile" EMULATE_READER_W="$width" EMULATE_READER_H="$height" EMULATE_READER_DPI="$dpi"
if (( mock )); then
    echo 'Mock UI requires explicit developer test mode; ordinary saved settings cannot change production origin.'
    export ESJ_TEST_MODE=1 ESJ_TEST_ORIGIN=http://127.0.0.1:8765
fi
cd "$runtime"
./luajit "$repo/scripts/initialize-profile.lua" "$profile"
exec ./koreader.sh
