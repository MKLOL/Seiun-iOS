# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise private Mac packaging with fictional files and no signing identity."""
import hashlib
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

from tools.bundle_mac_grammar import check_pack, embed


class MacGrammarPackTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.pack = self.root / "pack"
        self.page = "01 Example/01 Unit/001 Sample.html"
        self.audio = "Course/Resources/media/example.m4a"
        for name in ["lessons.json", "Course/Start Here.html", "Course/Resources/reader.js",
                     "Course/Resources/search.js", "Course/Resources/reader.css", self.audio,
                     "Course/" + self.page, "video/" + "a" * 64 + ".plist", "manga/" + "b" * 64 + ".plist"]:
            path = self.pack / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"Example")
        self.index = self.pack / "Course/academy.json"
        self.index.write_text(json.dumps({"1": self.page}))
        self.inventory()

    def inventory(self):
        files = {f.relative_to(self.pack).as_posix(): hashlib.sha256(f.read_bytes()).hexdigest()
                 for f in self.pack.rglob("*") if f.is_file() and f.name != "manifest.json"}
        (self.pack / "manifest.json").write_text(json.dumps(files))

    def test_missing_or_changed_files_fail_before_signing(self):
        check_pack(self.pack)
        (self.pack / self.audio).write_bytes(b"Changed")
        with self.assertRaises(ValueError):
            check_pack(self.pack)
        (self.pack / self.audio).unlink()
        with self.assertRaises(ValueError):
            check_pack(self.pack)

    def test_no_unrelated_files_or_symlinks(self):
        extra = self.pack / "subtitle.srt"
        extra.write_text("example")
        self.inventory()
        with self.assertRaises(ValueError):
            check_pack(self.pack)
        extra.unlink()
        (self.pack / "Course/Resources/media/other.m4a").symlink_to(self.pack / self.audio)
        self.inventory()
        with self.assertRaises(ValueError):
            check_pack(self.pack)

    def test_invalid_academy_ids_cannot_disable_the_whole_index(self):
        for key in ("１", "١", "01", "-1", "9" * 40):
            with self.subTest(key=key):
                self.index.write_text(json.dumps({key: self.page}))
                self.inventory()
                with self.assertRaises(ValueError):
                    check_pack(self.pack)

    def test_index_must_point_into_bundled_academy(self):
        self.index.write_text(json.dumps({"1": "../Other.html"}))
        self.inventory()
        with self.assertRaises(ValueError):
            check_pack(self.pack)

    def test_rejects_regular_ipad_build_even_with_wrapper(self):
        stage = self.root / "Seiun Mac.app"
        app = stage / "Wrapper/Seiun.app"
        app.mkdir(parents=True)
        (stage / "WrappedBundle").symlink_to("Wrapper/Seiun.app")
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.ristache.seiun"}))
        (app / "Seiun").write_bytes(b"ordinary iPad build")
        with self.assertRaises(ValueError):
            embed(stage, self.pack)
        self.assertFalse((app / "SeiunMacGrammar").exists())
