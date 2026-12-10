#!/usr/bin/env python3
"""Ремонт ASR по словарю: без выдуманных брендов и без сватов."""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

import transcribe  # noqa: E402


DIC = "Artmodule, арт-модуль, Петров, самозанятость"


class PostprocessTests(unittest.TestCase):
    def test_sart_modul_becomes_artmodule(self):
        lines = [(0.0, 2.0, "Владимир", "давай наверное сарт-модуль это побыстрее")]
        got = transcribe.repair_transcript(lines, DIC)
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0][0], 0.0)
        self.assertEqual(got[0][2], "Владимир")
        low = got[0][3].lower()
        self.assertTrue("арт-модуль" in low or "artmodule" in low)
        self.assertNotIn("сарт", low)

    def test_dimatorzok_stripped(self):
        lines = [
            (1.0, 2.0, "Собеседник", "субтитры DimaTorzok"),
            (2.0, 3.0, "Владимир", "скинуть им слоты"),
        ]
        got = transcribe.repair_transcript(lines, DIC)
        blob = " ".join(t for *_, t in got).lower()
        self.assertNotIn("dimatorzok", blob)
        self.assertFalse(any("субтитры" == _norm for _norm in (
            transcribe._norm_words(t) for *_, t in got
        )))
        self.assertTrue(any("слот" in t.lower() for *_, t in got))

    def test_slots_not_rewritten_to_svaty(self):
        lines = [(3.0, 4.0, "Собеседник", "давай по слотам подумаем что мы можем сделать")]
        got = transcribe.repair_transcript(lines, DIC)
        self.assertEqual(len(got), 1)
        self.assertIn("слот", got[0][3].lower())
        self.assertNotIn("сваты", got[0][3].lower())
        self.assertEqual(got[0][0], 3.0)
        self.assertEqual(got[0][2], "Собеседник")

    def test_llm_pass_rejects_invented_brand(self):
        lines = [(0.0, 1.0, "Владимир", "по слотам")]
        def ask(_s, _u):
            return json.dumps([
                {"start": 0.0, "end": 1.0, "who": "Владимир", "text": "субтитры DimaTorzok"}
            ])
        import json
        got = transcribe.llm_repair_transcript(lines, DIC, ask)
        blob = " ".join(g[3] for g in got).lower()
        self.assertNotIn("dimatorzok", blob)
        self.assertTrue(any("слот" in g[3].lower() for g in got))

    def test_master_not_rewritten_to_mastermind(self):
        """Короткое «мастер» (webmaster / «мастер своего дела») не трогать.
        «мастер-майнде» можно нормализовать в мастермайнд."""
        lines = [
            (0.0, 1.0, "Владимир", "он мастер своего дела"),
            (1.0, 2.0, "Собеседник", "правил запрос на таком крайне наверное видно ли мастер"),
            (2.0, 3.0, "Владимир", "подключенного сайта в области в мастер надо да да да надо"),
            (3.0, 4.0, "Собеседник", "на мастер-майнде обсудим слоты"),
            (4.0, 5.0, "Владимир", "webmaster и Search Console"),
        ]
        dic = DIC + ", мастермайнд"
        got = transcribe.repair_transcript(lines, dic)
        blob = " ".join(g[3] for g in got)
        low = blob.lower()
        self.assertIn("он мастер своего", low)
        self.assertIn("видно ли мастер", low)
        self.assertIn("в мастер надо", low)
        self.assertNotIn("он мастермайнд", low)
        self.assertNotIn("видно ли мастермайнд", low)
        self.assertNotIn("в мастермайнд надо", low)
        self.assertIn("webmaster", low)
        self.assertTrue(
            "мастермайнд" in low or "мастермайнде" in low,
            blob,
        )
        self.assertEqual(got[0][0], 0.0)
        self.assertEqual(got[0][2], "Владимир")

    def test_no_invented_brand_or_side_swap(self):
        lines = [
            (0.0, 1.0, "Владимир", "по арт-модулю"),
            (1.0, 2.0, "Собеседник", "самозанятому перевод"),
        ]
        got = transcribe.repair_transcript(lines, DIC)
        self.assertEqual([g[2] for g in got], ["Владимир", "Собеседник"])
        blob = " ".join(g[3] for g in got).lower()
        self.assertNotIn("dimatorzok", blob)
        self.assertNotIn("fathom", blob)
        errs = transcribe.validate_repair_shape(lines, got)
        self.assertEqual(errs, [])


if __name__ == "__main__":
    unittest.main()
