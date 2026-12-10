#!/usr/bin/env python3
"""Склейка шардов whisper в ходы по смене говорящего."""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

import transcribe  # noqa: E402


class MergeTests(unittest.TestCase):
    def test_same_speaker_shards_collapse_keep_first_ts(self):
        shards = [
            (0.0, 2.0, "Владимир", "привет"),
            (2.1, 4.0, "Владимир", "это я"),
            (4.2, 6.0, "Андрей", "да"),
            (6.0, 8.0, "Андрей", "слышу"),
            (8.5, 10.0, "Владимир", "ок"),
        ]
        got = transcribe.merge_turns(shards)
        self.assertEqual(len(got), 3)
        self.assertEqual(got[0][0], 0.0)
        self.assertEqual(got[0][2], "Владимир")
        self.assertIn("привет", got[0][3])
        self.assertIn("это я", got[0][3])
        self.assertEqual(got[1][0], 4.2)
        self.assertEqual(got[1][2], "Андрей")
        self.assertIn("да", got[1][3])
        self.assertIn("слышу", got[1][3])
        self.assertEqual(got[2][0], 8.5)
        self.assertEqual(got[2][2], "Владимир")

    def test_speaker_change_preserved(self):
        shards = [
            (1.0, 1.5, "Владимир", "а"),
            (1.6, 2.0, "Собеседник", "б"),
            (2.1, 2.5, "Владимир", "в"),
        ]
        got = transcribe.merge_turns(shards)
        self.assertEqual([g[2] for g in got], ["Владимир", "Собеседник", "Владимир"])

    def test_1736_like_shard_stream_collapses(self):
        # 12 шардов / 2 человека чередуются блоками по 4 ≈ 3 хода, не 12 строк
        shards = []
        t = 0.0
        for who, n in (("Собеседник", 4), ("Владимир", 4), ("Собеседник", 4)):
            for i in range(n):
                shards.append((t, t + 2.0, who, f"фрагмент {i} про арт-модуль"))
                t += 2.0
        got = transcribe.merge_turns(shards)
        self.assertEqual(len(got), 3)
        self.assertLess(len(got), len(shards) / 2)
        body = transcribe.render_turns(got)
        ts_lines = [ln for ln in body.splitlines() if ln.startswith("[")]
        self.assertEqual(len(ts_lines), 3)


if __name__ == "__main__":
    unittest.main()
