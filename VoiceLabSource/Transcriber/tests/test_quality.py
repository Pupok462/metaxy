#!/usr/bin/env python3
"""Тесты скорера и нормализатора. Фикстуры, не живой корпус.

Гоняют shipped CLI quality.py и чистые функции из того же модуля.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "quality.py"
FIXTURES = Path(__file__).resolve().parent / "fixtures"
sys.path.insert(0, str(ROOT))
import quality  # noqa: E402


def run_cli(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def load(name: str) -> str:
    return (FIXTURES / name).read_text(encoding="utf-8")


class TestPureScoring(unittest.TestCase):
    def test_incomplete_header_is_not_full(self):
        sc = quality.score_transcript(load("incomplete.md"))
        self.assertFalse(sc["full_header"])
        self.assertTrue(sc["header_flags"]["duration"])
        self.assertTrue(sc["header_flags"]["source"])
        self.assertFalse(sc["header_flags"]["date"])
        self.assertFalse(sc["header_flags"]["errors"])

    def test_claude_monet_is_generic(self):
        sc = quality.score_transcript(load("claude_monet.md"))
        self.assertIn("Claude Monet", sc["speakers"])
        self.assertGreater(sc["n_generic_labels"], 0)
        self.assertTrue(quality.is_generic_speaker("Claude Monet"))
        self.assertTrue(quality.is_generic_speaker("Говорящий 3"))
        self.assertTrue(quality.is_generic_speaker("Собеседник"))
        self.assertFalse(quality.is_generic_speaker("Ирина Соколова"))
        self.assertFalse(quality.is_generic_speaker("Владимир"))

    def test_junk_counts_hallucinations(self):
        sc = quality.score_transcript(load("hallu.md"))
        self.assertGreaterEqual(sc["n_hallucination_lines"], 2)
        self.assertGreater(sc["share_junk_lines"], 0)

    def test_loops_count_as_junk(self):
        sc = quality.score_transcript(load("loops.md"))
        self.assertGreater(sc["n_loop_extras"], 0)
        self.assertGreater(sc["n_junk_lines"], 0)

    def test_unmerged_same_speaker_headers(self):
        sc = quality.score_transcript(load("unmerged.md"))
        self.assertTrue(sc["has_unmerged"])
        self.assertGreaterEqual(sc["n_unmerged_blocks"], 1)

    def test_remote_name_rejects_zoom_room(self):
        self.assertIsNone(quality.remote_name(
            "Конференция Zoom Владимир Новиков/ Claude Monet"
        ))
        self.assertEqual(
            quality.remote_name("18:00 Vladimir Novikov and Valeriy Lisin"),
            "Valeriy Lisin",
        )
        self.assertEqual(
            quality.remote_name("Sync (Hanna Krasouskaya) (Владимир Новиков)"),
            "Hanna Krasouskaya",
        )


class TestNormalizePreservesWords(unittest.TestCase):
    def test_rename_keeps_utterance_words(self):
        src = load("claude_monet.md")
        new, report = quality.normalize_transcript(src, {
            "date": "2026-09-03",
            "duration": "73.0 мин",
            "source": "`session`",
            "map": {"Claude Monet": "Ирина Соколова"},
            "name_source": "studio/calls",
        })
        self.assertTrue(report["changed"])
        self.assertIn("Ирина Соколова", new)
        self.assertNotIn("**Claude Monet**", new)
        self.assertIn("[05:23] Да, Владимир, я здесь.", new)
        self.assertIn("[05:38] А меня слышно сейчас?", new)
        self.assertTrue(quality.has_full_header(new.split("---")[0]))
        # slug папки в заголовке не переписываем; в сохранности — живое имя
        self.assertIn("claude-monet", new.split("\n", 1)[0].lower())
        self.assertIn("Ирина Соколова:", new)
        self.assertNotIn("Claude Monet:", new)

    def test_hallucinations_dropped_live_kept(self):
        src = load("hallu.md")
        new, report = quality.normalize_transcript(src, {
            "date": "2026-08-15",
            "duration": "2.0 мин",
            "source": "`x`",
            "map": {},
        })
        self.assertGreaterEqual(report["hallucinations_dropped"], 2)
        body = new.split("---", 1)[-1]
        self.assertNotIn("DimaTorzok", body)
        self.assertNotIn("Продолжение следует", body)
        self.assertIn("Настоящая фраза про Artmodule.", new)
        self.assertIn("Ещё одна живая фраза.", new)

    def test_loops_keep_two_copies_and_live_ends(self):
        src = load("loops.md")
        new, report = quality.normalize_transcript(src, {
            "date": "2026-08-27",
            "duration": "1.0 мин",
            "source": "`x`",
            "map": {"Собеседник": "Valeriy Lisin"},
        })
        self.assertGreater(report["loop_dropped"], 0)
        self.assertIn("Живой заход, это не петля.", new)
        self.assertIn("Конец живой реплики.", new)
        self.assertEqual(new.count("это будет очень полезно"), 2)
        self.assertEqual(new.count("для всех, кто будет использовать это"), 2)
        self.assertIn("**Valeriy Lisin**", new)

    def test_glue_consecutive_headers(self):
        src = load("unmerged.md")
        new, _ = quality.normalize_transcript(src, {
            "date": "2026-09-01",
            "duration": "1.0 мин",
            "source": "`x`",
            "map": {},
        })
        sc = quality.score_transcript(new)
        self.assertFalse(sc["has_unmerged"])
        self.assertIn("[00:01] Первая.", new)
        self.assertIn("[00:02] Вторая, та же шапка подряд.", new)

    def test_razbor_does_not_keep_monet_as_person(self):
        src = load("razbor_monet.md")
        new, report = quality.normalize_razbor(src, "Андрей Петров")
        self.assertTrue(report["changed"])
        self.assertNotIn("Клод Моне", new)
        self.assertNotIn("Claude Monet", new)
        self.assertIn("Андрей Петров", new)
        self.assertIn("договаривались о дате первой встречи", new)


class TestCliEntryPoint(unittest.TestCase):
    def test_score_and_normalize_via_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            meetings = tmp / "meetings"
            session = meetings / "2026-09-03-1537-конференция-zoom-владимир-новиков-claude-monet"
            session.mkdir(parents=True)
            src = load("claude_monet.md")
            tr = session / "call.transcript.md"
            tr.write_text(src, encoding="utf-8")
            (session / "call.РАЗБОР.md").write_text(load("razbor_monet.md"), encoding="utf-8")
            (session / "session.json").write_text(
                json.dumps({"title": "Конференция Zoom Владимир Новиков/ Claude Monet"}),
                encoding="utf-8",
            )
            # экспериментальные файлы скорер обязан пропустить
            (session / "call.transcript.mixed-WRONG.md").write_text(src, encoding="utf-8")
            v3 = session / "_v3turbo"
            v3.mkdir()
            (v3 / "mix.transcript.md").write_text(src, encoding="utf-8")

            attr = tmp / "attribution.json"
            attr.write_text(json.dumps({
                "by_folder": {
                    session.name: {
                        "map": {"Claude Monet": "Ирина Соколова", "Клод Моне": "Ирина Соколова"},
                        "source": "fixture",
                    }
                }
            }), encoding="utf-8")

            before = tmp / "before.json"
            r = run_cli("score", "--root", str(meetings), "--out", str(before))
            self.assertEqual(r.returncode, 0, r.stderr)
            b = json.loads(before.read_text(encoding="utf-8"))
            self.assertEqual(b["n_files"], 1, "WRONG и _v3turbo не должны попасть в скорер")
            self.assertEqual(b["share_full_header"], 0.0)
            self.assertGreater(b["share_generic_labels"], 0.0)

            inv = tmp / "inv.json"
            r = run_cli("inventory", "--meetings", str(meetings), "--out", str(inv))
            self.assertEqual(r.returncode, 0, r.stderr)
            inventory = json.loads(inv.read_text(encoding="utf-8"))
            self.assertEqual(inventory["session_count"], 1)
            self.assertEqual(inventory["with_transcript"], 1)

            changelog = tmp / "changelog.json"
            r = run_cli(
                "normalize",
                "--meetings", str(meetings),
                "--attribution", str(attr),
                "--changelog", str(changelog),
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue((tr.with_name(tr.name + ".orig")).exists())
            after_text = tr.read_text(encoding="utf-8")
            self.assertIn("**Ирина Соколова**", after_text)
            self.assertIn("[05:23] Да, Владимир, я здесь.", after_text)
            orig = (tr.with_name(tr.name + ".orig")).read_text(encoding="utf-8")
            self.assertEqual(orig, src)

            razbor = (session / "call.РАЗБОР.md").read_text(encoding="utf-8")
            self.assertNotIn("Клод Моне", razbor)
            self.assertIn("Ирина Соколова", razbor)

            after1 = tmp / "after1.json"
            after2 = tmp / "after2.json"
            r1 = run_cli("score", "--root", str(meetings), "--out", str(after1))
            r2 = run_cli("score", "--root", str(meetings), "--out", str(after2))
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            a1 = after1.read_text(encoding="utf-8")
            a2 = after2.read_text(encoding="utf-8")
            self.assertEqual(a1, a2)
            after = json.loads(a1)
            self.assertEqual(after["n_files"], 1)
            self.assertGreater(after["share_full_header"], b["share_full_header"])
            self.assertLess(after["share_generic_labels"], b["share_generic_labels"])
            self.assertEqual(after["share_generic_labels"], 0.0)

    def test_score_determinism_on_fixture_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            root = tmp / "root"
            root.mkdir()
            (root / "a.transcript.md").write_text(load("incomplete.md"), encoding="utf-8")
            (root / "b.transcript.md").write_text(load("hallu.md"), encoding="utf-8")
            o1, o2 = tmp / "s1.json", tmp / "s2.json"
            self.assertEqual(run_cli("score", "--root", str(root), "--out", str(o1)).returncode, 0)
            self.assertEqual(run_cli("score", "--root", str(root), "--out", str(o2)).returncode, 0)
            self.assertEqual(o1.read_text(encoding="utf-8"), o2.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
