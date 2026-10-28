#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:?Set KOREADER_DIR to the pinned runtime directory}
suite=${1:-integration}
[[ "$suite" =~ ^[a-z-]+$ ]] && test -f "$repo/spec/koreader/$suite.lua"
profile=${ESJ_TEST_PROFILE:-"$repo/.work/koreader-integration-$(date +%Y%m%d-%H%M%S)-$$"}
if [[ -e "$profile" || -L "$profile" ]]; then echo 'Integration profile must be a new path; refusing reuse' >&2; exit 1; fi
mkdir -p "$profile/plugins"
profile=$(realpath "$profile")
ln -s "$repo" "$profile/plugins/esjzone.koplugin"
if [[ -n ${WEREAD_DIR:-} ]]; then
    test -f "$WEREAD_DIR/main.lua" && test -f "$WEREAD_DIR/_meta.lua"
    ln -s "$WEREAD_DIR" "$profile/plugins/weread.koplugin"
fi
export KO_HOME="$profile" KO_MULTIUSER=1
export ESJ_SOURCE_DIR="$repo" ESJ_EVIDENCE_DIR="$profile"
export EMULATE_READER_W=${EMULATE_READER_W:-600} EMULATE_READER_H=${EMULATE_READER_H:-800} EMULATE_READER_DPI=${EMULATE_READER_DPI:-167}
cd "$runtime"
test "$(cat git-rev)" = v2026.07.1
if [[ ${ESJ_GUI:-0} == 1 ]]; then
    echo 'L3 automated native GUI rendering under WSLg (not manual interaction or Kindle acceptance)'
    timeout 60 ./luajit "$repo/spec/koreader/$suite.lua" 2>&1 | tee "$profile/integration.log"
else
    echo 'L3 automated headless native rendering under Xvfb (not L4/Kindle acceptance)'
    timeout 60 xvfb-run -a ./luajit "$repo/spec/koreader/$suite.lua" 2>&1 | tee "$profile/integration.log"
fi
echo "Evidence: $profile"
