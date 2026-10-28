#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
if [[ -n "${KOREADER_DIR:-}" ]]; then
    export LUA_PATH="$repo/?.lua;$KOREADER_DIR/common/?.lua;$KOREADER_DIR/frontend/?.lua;;"
fi
exec "${LUAJIT:-luajit}" "$repo/scripts/unit-runner.lua" "$repo"
