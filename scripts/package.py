#!/usr/bin/env python3
"""Create a deterministic, allowlisted install ZIP and SHA256 sidecar."""
import argparse
import hashlib
import json
import re
import stat
import subprocess
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROOT_FILES = {"main.lua", "_meta.lua", "LICENSE", "THIRD_PARTY_NOTICES.md", "README.md", "DESIGN.md", "versions.lock"}


def provenance(version):
    commit, dirty = "unknown", None
    try:
        revision = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"],
                                  capture_output=True, text=True, check=False)
        status = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"],
                                capture_output=True, text=True, check=False)
        if revision.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}", revision.stdout.strip()):
            commit = revision.stdout.strip()
        if status.returncode == 0:
            dirty = bool(status.stdout.strip())
    except OSError:
        pass
    return json.dumps({"version": version, "source_commit": commit,
                       "source_dirty": dirty, "release_status": "prerelease" if "-" in version else "release"},
                      sort_keys=True, separators=(",", ":")).encode("utf-8")


def add_provenance(zipped, version):
    entry = zipfile.ZipInfo("esjzone.koplugin/build.json", (2026, 10, 27, 0, 0, 0))
    entry.external_attr = (stat.S_IFREG | 0o644) << 16
    entry.compress_type = zipfile.ZIP_DEFLATED
    zipped.writestr(entry, provenance(version))


def build(version, output):
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?", version):
        raise ValueError("invalid version")
    files = [ROOT / name for name in sorted(ROOT_FILES)]
    files += sorted((ROOT / "esjzone").rglob("*.lua"))
    files += sorted((ROOT / "esjzone").rglob("*.svg"))
    files += sorted((ROOT / "docs").glob("*.md"))
    files += sorted((ROOT / "docs/adr").glob("*.md"))
    files += [ROOT / "docs/esj-capabilities.json"]
    if not all(path.is_file() and not path.is_symlink() for path in files):
        raise ValueError("missing root release file or symlink in release allowlist")
    output.mkdir(parents=True, exist_ok=True)
    archive = output / ("ESJReader-" + version + ".zip")
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zipped:
        add_provenance(zipped, version)
        for path in files:
            relative = path.relative_to(ROOT)
            if any(part.startswith(".") for part in relative.parts):
                raise ValueError("hidden package path")
            entry = zipfile.ZipInfo("esjzone.koplugin/" + relative.as_posix(), (2026, 10, 27, 0, 0, 0))
            entry.external_attr = (stat.S_IFREG | 0o644) << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            zipped.writestr(entry, path.read_bytes())
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    archive.with_suffix(archive.suffix + ".sha256").write_text(digest + "  " + archive.name + "\n", encoding="ascii")
    print(str(archive))
    print(digest)
    return archive


def build_source(version, output):
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?", version):
        raise ValueError("invalid version")
    files = [ROOT / name for name in sorted(ROOT_FILES | {".gitignore", ".gitattributes", ".luacheckrc"})]
    allowed = {".lua", ".py", ".sh", ".ps1", ".md", ".json", ".yml", ".yaml", ".html", ".txt", ".svg"}
    for directory in ("esjzone", "scripts", "tools", "spec", "docs", ".github"):
        files.extend(path for path in (ROOT / directory).rglob("*")
                     if path.is_file() and path.suffix.lower() in allowed
                     and "__pycache__" not in path.parts and not path.is_symlink())
    output.mkdir(parents=True, exist_ok=True)
    archive = output / ("ESJReader-" + version + "-source.zip")
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zipped:
        add_provenance(zipped, version)
        for path in sorted(set(files)):
            if not path.is_file() or path.is_symlink():
                raise ValueError("missing source file or forbidden symlink")
            entry = zipfile.ZipInfo("esjzone.koplugin/" + path.relative_to(ROOT).as_posix(), (2026, 10, 27, 0, 0, 0))
            entry.external_attr = (stat.S_IFREG | 0o644) << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            zipped.writestr(entry, path.read_bytes())
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    archive.with_suffix(".zip.sha256").write_text(digest + "  " + archive.name + "\n", encoding="ascii")
    print(str(archive))
    print(digest)
    return archive


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    parser.add_argument("--source-archive", action="store_true", help="also create an allowlisted development source kit")
    options = parser.parse_args()
    build(options.version, options.output.resolve())
    if options.source_archive:
        build_source(options.version, options.output.resolve())
