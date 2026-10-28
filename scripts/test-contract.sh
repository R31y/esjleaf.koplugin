#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
python3 -m unittest discover -s spec/contract -p 'test_*.py' -v
python3 -m unittest discover -s spec/unit -p 'protocol*_test.py' -v
: "${KOREADER_DIR:?Set KOREADER_DIR; real Lua HTTP contracts must not be silently skipped}"
python3 scripts/test-protocol.py
