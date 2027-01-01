#!/usr/bin/env python3
"""Tests of the packaging script against the real extension folder."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from package_extension import package, safari_manifest  # noqa: E402

SOURCE = Path(__file__).resolve().parent.parent / "WebExtension"


def read(folder):
    return json.loads((folder / "manifest.json").read_text(encoding="utf-8"))


class PackageTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.out = Path(self.temporary.name) / "extension"

    def test_safari_manifest_has_no_downloads(self):
        package("safari", SOURCE, self.out)
        manifest = read(self.out)
        chromium = read(SOURCE)
        self.assertNotIn("downloads", manifest["permissions"])
        self.assertEqual(manifest["permissions"], [p for p in chromium["permissions"] if p != "downloads"])
        self.assertNotIn("minimum_chrome_version", manifest)

    def test_safari_manifest_keeps_the_content_security_policy(self):
        package("safari", SOURCE, self.out)
        self.assertEqual(read(self.out)["content_security_policy"], read(SOURCE)["content_security_policy"])

    def test_safari_manifest_declares_website_access(self):
        package("safari", SOURCE, self.out)
        manifest = read(self.out)
        self.assertIn("<all_urls>", manifest["host_permissions"])
        self.assertNotIn("<all_urls>", manifest.get("optional_host_permissions", []))
        self.assertEqual(manifest["optional_permissions"], ["cookies"])

    def test_the_input_manifest_is_not_changed(self):
        manifest = read(SOURCE)
        before = json.dumps(manifest)
        safari_manifest(manifest)
        self.assertEqual(json.dumps(manifest), before)

    def test_chromium_copy_is_unchanged_and_without_tests(self):
        package("chromium", SOURCE, self.out)
        self.assertEqual((self.out / "manifest.json").read_bytes(), (SOURCE / "manifest.json").read_bytes())
        self.assertFalse((self.out / "tests").exists())
        self.assertTrue((self.out / "lib" / "background-core.js").is_file())

    def test_both_copies_hold_what_the_pages_and_the_content_script_load(self):
        for variant in ("chromium", "safari"):
            package(variant, SOURCE, self.out)
            for name in ("ui.css", "popup.html", "options.html", "content.js", "lib/match.js",
                         "lib/toast.js", "lib/recent.js", "icons/icon32.png", "icons/icon48.png",
                         "icons/icon128.png"):
                self.assertTrue((self.out / name).is_file(), f"{variant}: {name}")

    def test_folders_match_the_ones_project_yml_names(self):
        # The Safari target lists lib and icons as folders; any other folder would be flattened.
        package("safari", SOURCE, self.out)
        self.assertEqual(sorted(p.name for p in self.out.iterdir() if p.is_dir()), ["icons", "lib"])

    def test_replaces_its_own_output_but_nothing_else(self):
        package("safari", SOURCE, self.out)
        (self.out / "stale.js").write_text("")
        package("safari", SOURCE, self.out)
        self.assertFalse((self.out / "stale.js").exists())
        other = Path(self.temporary.name) / "other"
        other.mkdir()
        (other / "keep.txt").write_text("x")
        with self.assertRaises(ValueError):
            package("safari", SOURCE, other)
        self.assertTrue((other / "keep.txt").exists())


if __name__ == "__main__":
    unittest.main()
