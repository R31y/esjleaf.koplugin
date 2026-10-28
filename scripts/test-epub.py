#!/usr/bin/env python3
"""Validate existing synthetic EPUB files with a caller-supplied EPUBCheck jar."""
import argparse
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--jar", type=Path, required=True)
parser.add_argument("paths", type=Path, nargs="+")
args = parser.parse_args()
files = []
for path in args.paths:
    files.extend(sorted(path.rglob("*.epub")) if path.is_dir() else [path])
if not files:
    parser.error("No EPUB files found")
for file in files:
    print("EPUBCheck:", file, flush=True)
    subprocess.run(["java", "-jar", str(args.jar.resolve()), str(file.resolve())], check=True)
print("EPUBCheck PASS:", len(files), "EPUB files")
