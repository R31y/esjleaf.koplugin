import hashlib
import json
import importlib.util
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("package_esj", ROOT / "scripts/package.py")
PACKAGER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PACKAGER)


class PackageContract(unittest.TestCase):
    def test_deterministic_allowlisted_install_package(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            archive = PACKAGER.build("0.1.0-dev", output)
            initial = archive.read_bytes()
            PACKAGER.build("0.1.0-dev", output)
            self.assertEqual(initial, archive.read_bytes())
            with zipfile.ZipFile(archive) as zipped:
                names = zipped.namelist()
                self.assertIn("esjleaf.koplugin/main.lua", names)
                self.assertIn("esjleaf.koplugin/docs/esj-capabilities.json", names)
                self.assertIn("esjleaf.koplugin/esjleaf/ui/icons/refresh.svg", names)
                self.assertIn("esjleaf.koplugin/esjleaf/ui/icons/close.svg", names)
                provenance = json.loads(zipped.read("esjleaf.koplugin/build.json"))
                self.assertEqual(provenance["version"], "0.1.0-dev")
                self.assertEqual(provenance["release_status"], "prerelease")
                self.assertFalse(any(".." in Path(name).parts for name in names))
                self.assertFalse(any(part in name for name in names for part in ("/.git/", "/.work/", "/session", "/spec/", "/tools/", "/scripts/", "/node_modules/")))
                self.assertTrue(all(name.startswith("esjleaf.koplugin/") for name in names))
                self.assertIsNone(zipped.testzip())
            sidecar = archive.with_suffix(".zip.sha256").read_text().split()[0]
            self.assertEqual(sidecar, hashlib.sha256(initial).hexdigest())

    def test_invalid_version_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ValueError):
                PACKAGER.build("../../bad", Path(directory))

    def test_release_provenance(self):
        provenance = json.loads(PACKAGER.provenance("1.0.0"))
        self.assertEqual(provenance["version"], "1.0.0")
        self.assertEqual(provenance["release_status"], "release")

    def test_source_archive_excludes_private_runtime_data(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = PACKAGER.build_source("0.1.0-dev", Path(directory))
            with zipfile.ZipFile(archive) as zipped:
                names = zipped.namelist()
                self.assertIn("esjleaf.koplugin/scripts/test-roundtrip.py", names)
                self.assertIn("esjleaf.koplugin/tools/mock_esj.py", names)
                self.assertIn("esjleaf.koplugin/esjleaf/ui/icons/refresh.svg", names)
                self.assertIn("esjleaf.koplugin/esjleaf/ui/icons/close.svg", names)
                self.assertFalse(any(part in name for name in names for part in ("/.git/", "/.work/", "/__pycache__/", "/.env")))
