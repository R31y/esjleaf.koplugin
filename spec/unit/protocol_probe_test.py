"""Safety boundary checks; no live network and no credentials."""
import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "tools/live_probe.py"
spec = importlib.util.spec_from_file_location("esj_live_probe", SCRIPT)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class SafeProbePaths(unittest.TestCase):
    def test_canonical_and_relative_numeric_paths(self):
        self.assertEqual(probe.internal_path("https://www.esjzone.cc/detail/123.html", r"/detail/\d+\.html"), "/detail/123.html")
        self.assertEqual(probe.internal_path("/forum/99/42.html", r"/forum/\d+/\d+\.html"), "/forum/99/42.html")

    def test_reject_external_ambiguous_and_traversal_sources(self):
        invalid = ["https://evil.invalid/detail/1.html", "//evil.invalid/detail/1.html",
                   "https://www.esjzone.cc.evil.invalid/detail/1.html", "https://www.esjzone.cc@evil.invalid/detail/1.html",
                   "http://www.esjzone.cc/detail/1.html", "/detail/../detail/1.html", "/detail/%2e%2e/1.html",
                   "/detail/1.html?token=synthetic", "/detail/1.html#anchor", "https://www.esjzone.cc/\ndetail/1.html",
                   "/detail/١.html", "\\detail\\1.html", "/detail/1.html\0", "", None]
        for url in invalid:
            with self.subTest(url=url), self.assertRaises(probe.ProbeError):
                probe.internal_path(url, r"/detail/\d+\.html")


if __name__ == "__main__":
    unittest.main()
