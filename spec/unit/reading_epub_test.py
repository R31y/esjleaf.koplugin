"""Validate artifacts emitted by reading_spec.lua, without touching the network."""
import sys
import unittest
import zipfile
from pathlib import Path
from xml.etree import ElementTree as ET


class GeneratedEpubTest(unittest.TestCase):
    def test_all_generated_epubs(self):
        root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(".work/test-reading")
        paths = list(root.rglob("*.epub"))
        self.assertTrue(paths, "Run Lua reading_spec.lua first")
        for path in paths:
            with self.subTest(path=str(path)), zipfile.ZipFile(path) as archive:
                self.assertIsNone(archive.testzip())
                self.assertEqual(archive.infolist()[0].filename, "mimetype")
                self.assertEqual(archive.infolist()[0].compress_type, zipfile.ZIP_STORED)
                self.assertEqual(archive.read("mimetype"), b"application/epub+zip")
                self.assertEqual(len(archive.namelist()), len(set(archive.namelist())))
                for name in archive.namelist():
                    self.assertNotIn("..", Path(name).parts)
                    if name.endswith((".xml", ".opf", ".ncx", ".xhtml")):
                        ET.fromstring(archive.read(name))
                opf = ET.fromstring(archive.read("OEBPS/content.opf"))
                ns = {"o": "http://www.idpf.org/2007/opf"}
                items = {x.attrib["id"]: x.attrib for x in opf.findall("o:manifest/o:item", ns)}
                for item in items.values():
                    self.assertIn("OEBPS/" + item["href"], archive.namelist())
                for spine in opf.findall("o:spine/o:itemref", ns):
                    self.assertIn(spine.attrib["idref"], items)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
