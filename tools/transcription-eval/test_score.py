"""Unit tests for score.py (python3 -m unittest -v test_score)."""
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stderr

import score


class NormalizeTests(unittest.TestCase):
    def test_words_lowercased_without_punctuation(self):
        self.assertEqual(
            score.normalize("Willst du mit zu Rewe kommen?", "de"),
            ["willst", "du", "mit", "zu", "rewe", "kommen"],
        )

    def test_chinese_scores_characters(self):
        self.assertEqual(score.normalize("你好，世界", "zh"), ["你", "好", "世", "界"])

    def test_nfkc_and_symbols(self):
        self.assertEqual(score.normalize("Café  “Rewe” – 20€", "fr"), ["café", "rewe", "20"])

    def test_empty(self):
        self.assertEqual(score.normalize("   ", "en"), [])


class DistanceTests(unittest.TestCase):
    def test_kitten_sitting(self):
        self.assertEqual(score.edit_distance(list("kitten"), list("sitting")), 3)

    def test_identical_is_zero(self):
        self.assertEqual(score.edit_distance(["a", "b"], ["a", "b"]), 0)

    def test_against_empty(self):
        self.assertEqual(score.edit_distance([], ["a", "b"]), 2)


class ScoreClipTests(unittest.TestCase):
    def test_both_empty(self):
        self.assertEqual(score.score_clip("", "", "de"), (0, 0))

    def test_insertions_against_empty_reference(self):
        self.assertEqual(score.score_clip("", "hallo welt", "de"), (2, 0))

    def test_one_substitution(self):
        self.assertEqual(score.score_clip("Willst du mit zu Rewe kommen?", "willst du mit zu Reve kommen", "de"), (1, 6))


def _clip(id_, lang, ref, hyp):
    return {"id": id_, "lang": lang, "ref": ref, "hyp": hyp}


class SummarizeTests(unittest.TestCase):
    def test_token_weighted_and_mean(self):
        clips = {
            "a": _clip("a", "de", "eins zwei drei vier fünf sechs", "eins zwei drei vier x y"),
            "b": _clip("b", "en", "one two three four", "one two three four"),
        }
        rows = score.summarize(clips)
        self.assertEqual(rows["all"].clips, 2)
        self.assertEqual(rows["all"].errors, 2)
        self.assertEqual(rows["all"].tokens, 10)
        self.assertAlmostEqual(rows["all"].mean_clip_rate, (2 / 6 + 0) / 2)
        self.assertEqual(rows["de"].errors, 2)
        self.assertEqual(rows["en"].errors, 0)

    def test_no_speech_found_is_counted(self):
        clips = {"a": _clip("a", "de", "hallo", ""), "b": _clip("b", "de", "", "")}
        rows = score.summarize(clips)
        self.assertEqual(rows["all"].no_speech, 1)
        self.assertEqual(rows["all"].errors, 1)
        self.assertEqual(rows["all"].tokens, 1)

    def test_failed_clip_counts_as_all_errors(self):
        clips = {"a": _clip("a", "de", "hallo welt", None)}
        rows = score.summarize(clips)
        self.assertEqual(rows["all"].errors, 2)
        self.assertEqual(rows["all"].failed, 1)


class CompareTests(unittest.TestCase):
    def setUp(self):
        self.run = {
            "a": _clip("a", "de", "eins zwei drei", "eins zwei x"),
            "b": _clip("b", "de", "vier fünf", "vier fünf"),
            "c": _clip("c", "en", "one two", "one"),
        }

    def test_self_comparison_is_zero(self):
        result = score.compare(self.run, self.run)
        for key, (delta, lo, hi) in result.items():
            self.assertEqual((delta, lo, hi), (0.0, 0.0, 0.0), key)

    def test_improvement_is_negative_delta(self):
        better = dict(self.run)
        better["a"] = _clip("a", "de", "eins zwei drei", "eins zwei drei")
        delta, lo, hi = score.compare(self.run, better)["all"]
        self.assertAlmostEqual(delta, -1 / 7)
        self.assertLessEqual(lo, delta)
        self.assertGreaterEqual(hi, delta)

    def test_different_ids_exit_2(self):
        other = dict(self.run)
        other["d"] = _clip("d", "de", "x", "x")
        with self.assertRaises(SystemExit) as raised, redirect_stderr(io.StringIO()):
            score.compare(self.run, other)
        self.assertEqual(raised.exception.code, 2)


class LoadRunTests(unittest.TestCase):
    def test_header_clips_and_failures(self):
        lines = [
            {"run": {"model": "qwen3-0.6b", "language": "auto"}},
            {"id": "a", "lang": "de", "ref": "hallo", "hyp": "hallo", "hint": "detect"},
            {"id": "b", "error": "unreadable"},
        ]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "run.jsonl")
            with open(path, "w", encoding="utf-8") as handle:
                for line in lines:
                    handle.write(json.dumps(line, ensure_ascii=False) + "\n")
            header, clips = score.load_run(path)
        self.assertEqual(header["model"], "qwen3-0.6b")
        self.assertEqual(clips["a"]["hyp"], "hallo")
        self.assertIsNone(clips["b"]["hyp"])


class UnfinishedReferenceTests(unittest.TestCase):
    def test_clips_with_text_but_no_reference_are_listed(self):
        clips = {
            "a": _clip("a", "de", "", "hallo welt"),
            "b": _clip("b", "de", "hallo", "hallo"),
            "c": _clip("c", "en", "", ""),
        }
        self.assertEqual(score.unfinished_references(clips), ["a"])


class TableTests(unittest.TestCase):
    def test_single_run_table_has_all_row(self):
        clips = {"a": _clip("a", "de", "eins zwei", "eins zwei")}
        text = score.render_table(score.summarize(clips), None)
        self.assertIn("| all |", text)
        self.assertIn("0.0 %", text)


if __name__ == "__main__":
    unittest.main()
