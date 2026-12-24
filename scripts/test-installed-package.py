#!/usr/bin/env python3
"""Load the actual install ZIP with the pinned KOReader, in a fresh profile."""
import argparse
import hashlib
import os
from pathlib import Path, PurePosixPath
import stat
import subprocess
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def run(archive):
    archive = archive.resolve()
    expected = Path(str(archive) + ".sha256").read_text(encoding="ascii").split()[0]
    if hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
        raise ValueError("package SHA256 mismatch")
    profile = ROOT / ".work" / ("installed-package-%d" % time.time_ns())
    profile.mkdir(parents=True)
    with zipfile.ZipFile(archive) as zipped:
        entries = zipped.infolist()
        if len(entries) > 2000 or sum(entry.file_size for entry in entries) > 32 * 1024 * 1024:
            raise ValueError("package expansion exceeds budget")
        for entry in entries:
            name = entry.filename
            parts = PurePosixPath(name).parts
            if (not name.startswith("esjleaf.koplugin/") or "\\" in name or ":" in name
                    or any(part in (".", "..") for part in parts)
                    or stat.S_ISLNK(entry.external_attr >> 16)):
                raise ValueError("unsafe package entry")
        if zipped.testzip():
            raise ValueError("package CRC failed")
        zipped.extractall(profile / "plugins")
    installed = profile / "plugins/esjleaf.koplugin"
    runtime = Path(os.environ["KOREADER_DIR"]).resolve()
    if (runtime / "git-rev").read_text().strip() != "v2026.07.1":
        raise ValueError("unsupported runtime")
    environment = dict(os.environ, KO_HOME=str(profile), KO_MULTIUSER="1",
                       ESJ_SOURCE_DIR=str(installed), ESJ_EVIDENCE_DIR=str(profile),
                       EMULATE_READER_W="600", EMULATE_READER_H="800", EMULATE_READER_DPI="167")
    result = subprocess.run(["xvfb-run", "-a", str(runtime / "luajit"),
                             str(ROOT / "spec/koreader/integration.lua")], cwd=runtime,
                            env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=60, check=False)
    (profile / "installed-package.log").write_text(result.stdout, encoding="utf-8")
    if result.returncode or "PASS L3:" not in result.stdout:
        print(result.stdout)
        raise RuntimeError("installed package native integration failed; evidence: " + str(profile))
    print("PASS installed ZIP: SHA256, safe paths, real PluginLoader/UI/ReaderUI, exact reopen, cancellation")
    print("Evidence:", profile)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    run(parser.parse_args().archive)
