#!/usr/bin/env bash
set -euo pipefail
runtime=${KOREADER_DIR:-}
printf 'Host: '; uname -sr
for tool in python3 luajit luacheck; do command -v "$tool" || true; done
printf 'Display: DISPLAY=%s WAYLAND_DISPLAY=%s\n' "${DISPLAY:-}" "${WAYLAND_DISPLAY:-}"
test -z "$runtime" && { echo 'Set KOREADER_DIR to the directory containing reader.lua'; exit 1; }
test -f "$runtime/reader.lua" || { echo 'Missing runtime reader.lua'; exit 1; }
test -x "$runtime/luajit" || { echo 'Missing runtime LuaJIT'; exit 1; }
test "$(cat "$runtime/git-rev")" = 'v2026.07.1' || { echo 'Unsupported KOReader baseline'; exit 1; }
test -f "$runtime/data/ca-bundle.crt" || { echo 'Missing CA bundle'; exit 1; }
printf 'KOReader: '; cat "$runtime/git-rev"
"$runtime/luajit" -v
printf 'Runtime free space: '; df -h "$runtime" | tail -1
echo 'Doctor PASS (read-only; no GUI/device acceptance implied)'
