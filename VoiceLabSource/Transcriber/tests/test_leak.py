#!/usr/bin/env python3
"""Утечка с наушников: чужие слова на me.wav не подписываются Владимиром."""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

import transcribe  # noqa: E402


class LeakTests(unittest.TestCase):
    def test_overlapping_remote_words_not_vladimir(self):
        lines = [
            (10.0, 12.0, "Собеседник", "мне надо тебе просто закинуть денежку"),
            (10.2, 12.1, "Владимир", "надо тебе просто закинуть денежку"),
            (14.0, 16.0, "Владимир", "ну мне вообще без разницы"),
        ]
        kept, removed = transcribe.strip_leak(lines)
        self.assertGreaterEqual(removed, 1)
        vlad = [(s, w, t) for s, e, w, t in kept if w == "Владимир"]
        self.assertTrue(any("без разницы" in t for s, w, t in vlad))
        self.assertFalse(any("закинуть денежку" in t and w == "Владимир"
                             for s, e, w, t in kept))

    def test_local_only_kept_as_vladimir(self):
        lines = [
            (1.0, 3.0, "Собеседник", "какой статус у нас"),
            (8.0, 10.0, "Владимир", "я налог конечно хочется платить"),
        ]
        kept, removed = transcribe.strip_leak(lines)
        self.assertEqual(removed, 0)
        self.assertEqual(len(kept), 2)
        self.assertEqual(kept[1][2], "Владимир")
        self.assertIn("налог", kept[1][3])

    def test_drop_echo_alias(self):
        lines = [
            (0.0, 1.0, "Андрей", "слоты на вечер"),
            (0.1, 1.1, "Владимир", "слоты на вечер"),
        ]
        a, n1 = transcribe.strip_leak(lines)
        b, n2 = transcribe.drop_echo(lines)
        self.assertEqual(n1, n2)
        self.assertEqual(len(a), len(b))


if __name__ == "__main__":
    unittest.main()
