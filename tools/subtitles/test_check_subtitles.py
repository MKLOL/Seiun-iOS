#!/usr/bin/env python3
"""Synthetic fixtures only: no media, app libraries, API calls or source mutations."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name("check-subtitles.py")
spec = importlib.util.spec_from_file_location("subtitle_preflight", SCRIPT)
m = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = m
spec.loader.exec_module(m)
C = m.Cue


class PreflightTests(unittest.TestCase):
    def test_interleaved_three_fragments_merge_and_reorder_with_translation(self):
        source = [C(1, 1000, 1500, "雨がやんだよ"), C(2, 1000, 1900, "別の声"),
                  C(3, 1500, 1584, "雨がやんだよ"), C(4, 1584, 2500, "雨がやんだよ")]
        en = {c.number: m.replace(c, body=f"English {c.number}\nGrammar: explanation") for c in source}
        ja, translated, mapping = m.repair(source, en, [((1, 3, 4), 1)])
        self.assertEqual([(c.number, c.start, c.end, c.body) for c in ja],
                         [(1, 1000, 1900, "別の声"), (2, 1000, 2500, "雨がやんだよ")])
        self.assertEqual(translated[1].body, en[1].body)
        self.assertEqual(mapping[1]["original"], [1, 3, 4])
        self.assertEqual(m.fragments(ja), [])

    def test_gap_repetition_and_distinct_overlapping_dialogue_are_kept(self):
        cues = [C(1, 0, 1000, "はい"), C(2, 0, 1100, "（別人）はい"), C(3, 1001, 2000, "はい")]
        self.assertEqual(m.fragments(cues), [])

    def test_overlapping_duplicate_union_keeps_outer_end(self):
        cues = [C(1, 0, 3000, "音"), C(2, 1000, 2000, "音"), C(3, 3000, 4000, "音")]
        ja, _, _ = m.repair(cues, None, [((1, 2, 3), 1)])
        self.assertEqual(ja, [C(1, 0, 4000, "音")])

    def test_different_ruby_markup_not_merged(self):
        self.assertEqual(m.fragments([C(1, 0, 100, "生(なま)"), C(2, 100, 300, "生(せい)")]), [])

    def test_partial_translation_retains_mapping_without_inventing_text(self):
        cues = [C(1, 0, 100, "音"), C(2, 100, 200, "音"), C(3, 300, 400, "続く")]
        _, en, _ = m.repair(cues, {2: C(2, 100, 200, "Sound")}, [((1, 2), 2)])
        self.assertEqual(en, [C(1, 0, 200, "Sound")])

    def test_invalid_merge_and_missing_selected_translation_rejected(self):
        cues = [C(1, 0, 100, "音"), C(2, 100, 200, "音"), C(3, 200, 300, "音")]
        for selection in [[((1, 2), 1)], [((1, 2, 3), 4)], [((1, 2, 3), 1), ((1, 2, 3), 1)]]:
            with self.assertRaises(ValueError): m.repair(cues, None, selection)
        with self.assertRaises(ValueError): m.repair(cues, {}, [((1, 2, 3), 1)])

    def test_bad_source_numbering_order_and_zero_duration_rejected(self):
        for cues in [[C(2, 0, 100, "a")], [C(1, 0, 0, "a")],
                     [C(1, 100, 200, "a"), C(2, 0, 100, "b")],
                     [C(1, 0, 100, "a"), C(1, 100, 200, "b")]]:
            with self.assertRaises(ValueError): m.source_cues(m.render(cues).encode())

    def test_translation_timing_and_unknown_numbers_rejected(self):
        source = [C(1, 0, 100, "a")]
        for translated in [C(1, 0, 101, "A"), C(2, 0, 100, "A")]:
            with self.assertRaises(ValueError): m.paired_translations(m.render([translated]).encode(), source)

    def test_cli_scan_detects_bracketed_names_and_never_mutates_inputs(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            ja = root / "Show [ABC].ja.srt"
            en = root / "Show [ABC].translated.srt"
            source = [C(1, 0, 1000, "音"), C(2, 1000, 1084, "音"), C(3, 1084, 2000, "音")]
            ja.write_text(m.render(source))
            en.write_text(m.render([m.replace(c, body=f"Sound {c.number}") for c in source]))
            before = (ja.read_bytes(), en.read_bytes())
            scan = subprocess.run([sys.executable, str(SCRIPT), "scan", str(root)], capture_output=True, text=True)
            self.assertEqual(scan.returncode, 1)
            self.assertIn('"fragment_groups": 1', scan.stdout)
            self.assertIn('"short_cues": 1', scan.stdout)
            command = [sys.executable, str(SCRIPT), "repair", str(ja), "--translations", str(en), "--merge", "1,2,3:2", "--output-dir", str(root / "new")]
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual(before, (ja.read_bytes(), en.read_bytes()))
            invalid = [sys.executable, str(SCRIPT), "repair", str(ja), "--translations", str(ja), "--merge", "1,2,3:1", "--output-dir", str(root / "collision")]
            self.assertNotEqual(subprocess.run(invalid, capture_output=True).returncode, 0)
            self.assertFalse((root / "collision").exists())
            check = subprocess.run([sys.executable, str(SCRIPT), "scan", str(root / "new")], capture_output=True)
            self.assertEqual(check.returncode, 0, check.stderr)

    def test_windows_bom(self):
        self.assertEqual(m.parse(b"\xef\xbb\xbf1\r\n00:00:00,000 --> 00:00:01,000\r\nHello\r\n"), [C(1, 0, 1000, "Hello")])


if __name__ == "__main__":
    unittest.main()
