#!/usr/bin/env bash
# Synthetic native UI evidence only; this never logs into or contacts ESJ Zone.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:?Set KOREADER_DIR to the pinned runtime directory}
profile=${ESJ_TEST_PROFILE:-"$repo/.work/library-synthetic-$(date +%Y%m%d-%H%M%S)-$$"}
if [[ -e "$profile" || -L "$profile" ]]; then echo 'Library test profile must be new; refusing reuse' >&2; exit 1; fi
mkdir -p "$profile"
profile=$(realpath "$profile")
if [[ -n ${EMULATE_READER_W:-} || -n ${EMULATE_READER_H:-} ]]; then
    viewports=("${EMULATE_READER_W:-600}x${EMULATE_READER_H:-800}:${EMULATE_READER_DPI:-167}")
else
    viewports=('600x800:167' '1072x1448:300')
fi
cd "$runtime"
test "$(cat git-rev)" = v2026.07.1
for viewport in "${viewports[@]}"; do
    dimensions=${viewport%:*}
    export EMULATE_READER_W=${dimensions%x*} EMULATE_READER_H=${dimensions#*x} EMULATE_READER_DPI=${viewport#*:}
    evidence="$profile/$dimensions"
    mkdir -p "$evidence/covers"
    # Tiny reproducible original images: geometric patterns, no fetched assets.
    python3 - "$evidence/covers" <<'PY'
import binascii
from pathlib import Path
import struct
import sys
import zlib

target = Path(sys.argv[1])
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', binascii.crc32(kind + data) & 0xffffffff)
for index in range(1, 9):
    width, height = 180, 270
    pixels = bytearray()
    for y in range(height):
        pixels.append(0)
        for x in range(width):
            stripe = (x // 30 + y // 45 + index) % 4
            level = (245, 205, 150, 75)[stripe]
            if 15 < x < 165 and 30 < y < 78:
                level = 250
            pixels.extend((level, level, level))
    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b'')
    (target / ('synthetic-%d.png' % index)).write_bytes(png)
(target / 'broken.png').write_text('SYNTHETIC INVALID IMAGE', encoding='ascii')
PY
    export KO_HOME="$evidence" KO_MULTIUSER=1 ESJ_SOURCE_DIR="$repo" ESJ_EVIDENCE_DIR="$evidence"
    echo "L3 synthetic native library: $dimensions; no live website or Kindle acceptance"
    if [[ ${ESJ_GUI:-0} == 1 ]]; then
        timeout 60 ./luajit "$repo/spec/koreader/library.lua" 2>&1 | tee "$evidence/library.log"
    else
        timeout 60 xvfb-run -a ./luajit "$repo/spec/koreader/library.lua" 2>&1 | tee "$evidence/library.log"
    fi
done
echo "Synthetic UI evidence: $profile"
