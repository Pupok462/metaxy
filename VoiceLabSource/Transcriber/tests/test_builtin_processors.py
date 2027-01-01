"""Synthetic clean/review contracts. No billable services or private inputs."""
import asyncio
import copy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import builtin_processors as B
from processor_runner import ProcessorError
from tests.test_voicelab import fixture
import voicelab as V

ROOT = Path(__file__).resolve().parents[1]
FAKE_CLI = '''import json,sys
p=sys.stdin.read(); e=json.loads(p.split("INPUT_JSON:\\n",1)[1])
if e["dependency_outputs"]:
 out={"markdown":"# Разбор\\n"+e["dependency_outputs"]["clean"]["clean.json"]["segments"][0]["text"]}
else:
 out={"segments":[{"id":s["id"],"text":s["text"]+"."} for s in e["transcript"]["segments"]]}
print(json.dumps(out,ensure_ascii=False))
'''


def raw_transcript():
    return {"schema_version": 1, "session_id": "synthetic-builtin", "segments": [
        {"id": "a", "start_ms": 100, "end_ms": 300, "speaker_id": "self", "track": "outgoing-original",
         "text_raw": "да договорились", "text": "да договорились", "timing_spans": [{"start_ms": 100, "end_ms": 300}]},
        {"id": "b", "start_ms": 700, "end_ms": 900, "speaker_id": "peer", "track": "incoming-original",
         "text_raw": "завтра", "text": "завтра", "translation_of": None, "delta_ms": None}],
        "speakers": [{"id": "self", "source": "track"}, {"id": "peer", "source": "cluster"}]}


class ChainHTTP:
    def __init__(self, bad_clean=False):
        self.prompts, self.requests, self.bad_clean, self.probes = [], [], bad_clean, 0
        owner = self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                owner.probes += 1
                self.send_response(200); self.end_headers()
                self.wfile.write(json.dumps({"models": [{"name": "synthetic"}], "data": [{"id": "synthetic"}]}).encode())
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.requests.append(body)
                prompt = body["messages"][-1]["content"]
                owner.prompts.append(prompt)
                envelope = json.loads(prompt.split("INPUT_JSON:\n", 1)[1])
                if envelope["dependency_outputs"]:
                    clean = envelope["dependency_outputs"]["clean"]["clean.json"]
                    output = {"markdown": "# Разбор\n" + clean["segments"][0]["text"]}
                else:
                    output = {"segments": [{"id": s["id"], "text": s["text"] + "."} for s in envelope["transcript"]["segments"]]}
                    if owner.bad_clean: output["segments"] = output["segments"] * 2
                text = json.dumps(output, ensure_ascii=False)
                self.send_response(200); self.end_headers()
                self.wfile.write(json.dumps({"message": {"content": text}, "choices": [{"message": {"content": text}}]}).encode())
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"
    def close(self):
        self.server.shutdown(); self.server.server_close(); self.thread.join()


class BuiltinTests(unittest.TestCase):
    def test_review_rejects_empty_section_headings(self):
        for markdown in ("# Краткое содержание  # На чём закончили # Моя речь",
                         "## Итоги\n\n## Моя речь\n", "## Итоги<br><BR />## Моя речь<br/>"):
            with self.subTest(markdown=markdown), self.assertRaisesRegex(ValueError, "beyond section headings"):
                B.validate_review({"markdown": markdown}, raw_transcript())
        self.assertEqual(B.validate_review({"markdown": "## Итоги\nРешения не прозвучали."}, raw_transcript())["markdown"],
                         "## Итоги\nРешения не прозвучали.")
        self.assertEqual(B.validate_review({"markdown": "## Итоги<br>Решения не прозвучали.<BR />## Моя речь<br/>Нет данных."}, raw_transcript())["markdown"],
                         "## Итоги\nРешения не прозвучали.\n## Моя речь\nНет данных.")

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="builtin-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.session = self.root / "session"; self.session.mkdir()
        self.raw = raw_transcript()
        self.path = self.session / "transcript.json"
        self.path.write_text(json.dumps(self.raw, ensure_ascii=False))
        self.before = self.path.read_bytes()
    def config(self, kind="subscription", **overrides):
        backend = {"type": kind, "provider": "synthetic-cli", "model": "synthetic", "timeout_seconds": 3,
                   "command": [sys.executable, "-c", FAKE_CLI]}
        if kind != "subscription":
            http = ChainHTTP(); self.addCleanup(http.close); self.http = http
            backend = {"type": kind, "provider": "synthetic-http", "model": "synthetic", "timeout_seconds": 3,
                       "protocol": "ollama" if kind == "local" else "openai", "base_url": http.url}
            if kind == "api": backend["credential_env"] = "VOICE_LAB_LLM_KEY_SYNTHETIC"
        backend.update(overrides)
        path = self.root / (kind + "-" + str(len(list(self.root.glob('*.json')))) + ".json")
        path.write_text(json.dumps({"schema_version": 1, "default_backend": "selected", "backends": {"selected": backend}, "processors": []}))
        return path
    def run_chain(self, config=None, **kwargs):
        events = []
        with patch.dict(os.environ, {"VOICE_LAB_LLM_KEY_SYNTHETIC": "fixture-key"}):
            result = asyncio.run(B.run_chain(self.session, config_path=config, session_id=self.raw["session_id"], run_id="synthetic-asr", emit=events.append, **kwargs))
        self.assertEqual(self.path.read_bytes(), self.before)
        # This fixture has no disputed passages: reconcile completes without an LLM call.
        self.reconcile = result[0]
        self.assertEqual((self.reconcile.processor_id, self.reconcile.status), ("reconcile", "complete"))
        self.assertEqual(json.loads(self.reconcile.outputs["reconcile.json"].read_text())["llm"]["status"], "not_needed")
        return result[1:], events
    def test_clean_preserves_every_metadata_field_and_order(self):
        value = {"segments": [{"id": "b", "text": "Завтра."}, {"id": "a", "text": "Да, договорились."}]}
        result = B.validate_clean(value, self.raw)
        self.assertEqual(result["speakers"], self.raw["speakers"])
        for old, new in zip(self.raw["segments"], result["segments"]):
            self.assertEqual({k:v for k,v in old.items() if k != "text"}, {k:v for k,v in new.items() if k != "text"})
        self.assertEqual([s["id"] for s in result["segments"]], ["a", "b"])
        self.assertEqual(self.raw, raw_transcript())

    def test_readable_materials_follow_verified_outputs_and_failures_replace_stale_review(self):
        config = self.config()
        results, events = self.run_chain(config)
        folder = self.session / 'Материалы'
        text = (folder / 'Транскрипт.md').read_text()
        self.assertIn('[00:00–00:01]', text)
        self.assertIn('Текст отредактирован LLM.', text)
        self.assertNotIn('Сверка спорных мест', text)
        self.assertNotIn('(?)', text)
        self.assertIn('да договорились.', text)
        self.assertIn('да договорились.', (folder / 'Итоги и речь.md').read_text())
        self.assertIn('не создавались', (folder / 'Переводы.md').read_text())
        index = json.loads((folder / '.exports.json').read_text())
        self.assertTrue(index['clean'] and index['review'])
        results, events = self.run_chain(None)
        self.assertIn('не завершён', (folder / 'Итоги и речь.md').read_text())
        self.assertIn('Основной транскрипт', (folder / 'Транскрипт.md').read_text())
        self.assertEqual(self.path.read_bytes(), self.before)

    def test_core_export_omits_unrequested_processing_notes(self):
        from meeting_exports import publish
        self.raw['quality'] = {'speaker_scope': 'capture_tracks'}
        self.path.write_text(json.dumps(self.raw, ensure_ascii=False))
        before = self.path.read_bytes()
        publish(self.session, [])
        folder = self.session / 'Материалы'
        text = (folder / 'Транскрипт.md').read_text()
        self.assertIn('Основной транскрипт.', text)
        self.assertIn('Разделение по дорожкам', text)
        for unwanted in ('LLM', 'Сверка', 'сверены', 'спорных', '(?)', 'processors/'):
            self.assertNotIn(unwanted, text)
        self.assertEqual(sum(line.startswith('[') for line in text.splitlines()), 2)
        index = json.loads((folder / '.exports.json').read_text())
        self.assertFalse(index['reconcile'] or index['clean'] or index['review'])
        self.assertEqual(self.path.read_bytes(), before)

    def test_compact_export_uses_verified_clean_text_and_keeps_raw_segments(self):
        self.raw['segments'].insert(1, dict(id='c', start_ms=300, end_ms=600, speaker_id='self',
                                           track='outgoing-original', text='Продолжаем', text_raw='Продолжаем'))
        self.path.write_text(json.dumps(self.raw, ensure_ascii=False))
        self.before = self.path.read_bytes()
        self.run_chain(self.config())
        text = (self.session / 'Материалы' / 'Транскрипт.md').read_text()
        self.assertIn('да договорились. Продолжаем.', text)
        self.assertEqual(sum(line.startswith('[') for line in text.splitlines()), 2)
        self.assertNotIn('`a`', text)
        self.assertNotIn('`c`', text)
        self.assertIn('\n\n[', text)
        self.assertEqual(self.path.read_bytes(), self.before)

    def test_compact_export_preserves_han_and_kana_spacing(self):
        from meeting_exports import publish

        for left, right, expected in (
            ("字幕同", "步。", "字幕同步。"),
            ("今日は晴", "れ。", "今日は晴れ。"),
            ("음성", "재생.", "음성 재생."),
            ("One.", "Two.", "One. Two."),
            ("Metaxy", "字幕。", "Metaxy 字幕。"),
            ("晴れ。", "明日は雨。", "晴れ。 明日は雨。"),
        ):
            with self.subTest(left=left, right=right):
                self.raw["segments"] = [
                    dict(id="a", start_ms=100, end_ms=400, speaker_id="self",
                         track="outgoing-original", text=left),
                    dict(id="b", start_ms=600, end_ms=1100, speaker_id="self",
                         track="outgoing-original", text=right),
                ]
                self.path.write_text(json.dumps(self.raw, ensure_ascii=False), encoding="utf-8")
                before = self.path.read_bytes()

                publish(self.session, [])

                self.assertEqual(self.path.read_bytes(), before)
                text = (self.session / "Материалы" / "Транскрипт.md").read_text(encoding="utf-8")
                turns = [line for line in text.splitlines() if line.startswith("[")]
                self.assertEqual(turns, [f"[00:00–00:02] **self**: {expected}"])

    def test_compact_export_keeps_uncertain_fragment_separate(self):
        from meeting_exports import publish
        self.raw['segments'] = [dict(id=str(i), start_ms=i*500, end_ms=(i+1)*500,
                                    speaker_id='self', track='outgoing-original', text=text)
                                for i, text in enumerate(['Да.', 'Может быть.', 'Нет.'])]
        self.raw['segments'][1]['speaker_attribution'] = {'method': 'ambiguous'}
        self.path.write_text(json.dumps(self.raw, ensure_ascii=False))
        before = self.path.read_bytes()
        publish(self.session, [])
        text = (self.session / 'Материалы' / 'Транскрипт.md').read_text()
        self.assertEqual(sum(line.startswith('[') for line in text.splitlines()), 3)
        self.assertIn('**self (?)**: Может быть.', text)
        self.assertIn('«(?)» — фрагмент требует проверки по аудио.', text)
        self.assertNotIn('Сверка спорных мест', text)
        self.assertIn('**self**: Да.', text)
        self.assertIn('**self**: Нет.', text)
        self.assertEqual(self.path.read_bytes(), before)

    def test_file_modes_run_after_materials_outside_the_chain_event_loop(self):
        import file_modes
        seen = []
        def fake(session, **kwargs):
            # file_modes owns an event loop for translation; this fails inside the chain's loop.
            asyncio.run(asyncio.sleep(0))
            kwargs["emit"]("file:dub", 1.0)
            seen.append((Path(session), (Path(session) / "Материалы" / "Транскрипт.md").is_file()))
            return ["x"]
        with patch.object(file_modes, "run", fake):
            results, events = self.run_chain(self.config())
        self.assertEqual(seen, [(self.session, True)])
        self.assertIn("file:dub", [e["stage"] for e in events])
        self.assertEqual(events[-1]["stage"], "complete")
        def broken(session, **kwargs):
            raise file_modes.FileModeError("Нет голоса")
        with patch.object(file_modes, "run", broken):
            results, events = self.run_chain(self.config())
        self.assertEqual((events[-1]["stage"], events[-1]["status"], events[-1]["detail"]), ("file-failed", "error", "Нет голоса"))
        self.assertEqual((results[-1].processor_id, results[-1].status), ("file-modes", "error"))

    def test_media_survives_clean_failure_with_monotone_progress(self):
        import file_modes
        (self.session / "file-job.json").write_text(json.dumps(
            {"schema_version": 1, "modes": ["translate"], "target_language": "en"}))
        def render(session, *, emit, **kwargs):
            for stage in ("file:translate", "file:subtitles", "file:dub"):
                for value in (0, .5, 1):
                    emit(stage, value)
            return ["out.mp4"]
        with patch.object(file_modes, "run", render):
            _, events = self.run_chain(None)
        self.assertIn("file-complete", [e["stage"] for e in events])
        progress = [e["progress"] for e in events]
        self.assertEqual(progress, sorted(progress))
        self.assertLess(max(progress), 1)

    def test_subtitles_skip_meeting_and_keep_failure_percentage(self):
        import file_modes
        (self.session / "file-job.json").write_text(json.dumps(
            {"schema_version": 1, "modes": ["translate", "subtitles"], "target_language": "en"}))
        events = []
        def interrupted(session, *, emit, **kwargs):
            emit("file:translate", .5)
            raise file_modes.FileModeError("Interrupted")
        with patch.object(B, "build_runner") as runner, patch.object(file_modes, "run", interrupted):
            asyncio.run(B.run_chain(self.session, session_id=self.raw["session_id"], run_id="test", emit=events.append))
        runner.assert_not_called()
        self.assertEqual(events[-1]["stage"], "file-failed")
        self.assertEqual(events[-1]["progress"], events[-2]["progress"])
        self.assertLess(events[-1]["progress"], .82)
        self.assertEqual(events[-2]["stage_fraction"], .5)
        self.assertEqual(self.path.read_bytes(), self.before)

    def test_transcript_only_waits_for_successful_clean(self):
        import file_modes
        (self.session / "file-job.json").write_text(json.dumps({"schema_version": 1, "modes": [], "target_language": "en"}))
        with patch.object(file_modes, "run") as modes:
            results, events = self.run_chain(None)
        modes.assert_not_called()
        self.assertEqual(results[-1].processor_id, "file-modes")
        self.assertEqual(events[-1]["stage"], "file-failed")
        self.assertNotIn("file-complete", [event["stage"] for event in events])
        self.assertIn("Обработка текста не завершена", events[-1]["detail"])

    def test_cleaned_file_completes_without_optional_review(self):
        import file_modes
        for modes, produced in (([], None), (["translate"], ["Перевод.en.md"])):
            with self.subTest(modes=modes):
                (self.session / "file-job.json").write_text(json.dumps({"schema_version": 1, "modes": modes, "target_language": "en"}))
                # Exercise a real clean run and its dependency; only review fails.
                with patch.object(B, "validate_review", side_effect=ValueError("fixture review unavailable")), \
                     patch.object(file_modes, "run", return_value=produced) as run_modes:
                    results, events = self.run_chain(self.config())
                self.assertEqual([result.status for result in results], ["complete", "error"])
                run_modes.assert_called_once()
                self.assertIn("file-complete", [event["stage"] for event in events])
                text = (self.session / "Материалы" / "Транскрипт.md").read_text()
                self.assertIn("да договорились.", text)
                self.assertNotIn("Черновое", text)

    def test_translation_export_joins_deltas_preserving_boundaries_ids_and_raw_context(self):
        rows = []
        for kind, direction, flow, text in (
                ('translation', 'outgoing', 'one', 'Yes, '),
                ('translation', 'outgoing', 'one', 'agreed.'),
                ('source', 'outgoing', 'one', 'другая реплика'),
                ('translation', 'outgoing', 'one', 'Next.'),
                ('translation', 'outgoing', 'two', 'New flow.'),
                ('translation', 'incoming', 'two', 'До '),
                ('translation', 'incoming', 'two', 'завтра.')):
            rows.append(dict(session_id=self.raw['session_id'], id=f'live-{len(rows) + 1}',
                             kind=kind, direction=direction, flow=flow, text=text))
        context_path = self.session / 'live-text.jsonl'
        original = ('\n'.join(json.dumps(row, ensure_ascii=False) for row in rows) + '\n').encode()
        context_path.write_bytes(original)
        self.run_chain(None)
        text = (self.session / 'Материалы' / 'Переводы.md').read_text()
        self.assertIn('Моя речь · `live-1`, `live-2`: Yes, agreed.\n', text)
        self.assertIn('Моя речь · `live-4`: Next.\n', text)
        self.assertIn('Моя речь · `live-5`: New flow.\n', text)
        self.assertIn('Собеседник · `live-6`, `live-7`: До завтра.\n', text)
        self.assertNotIn('другая реплика', text)
        self.assertIn('привязка к аудио и фразам не установлена', text)
        self.assertEqual(context_path.read_bytes(), original)

    def test_clean_rejects_lost_new_duplicate_or_changed_metadata(self):
        valid = {"segments": [{"id": "a", "text": "A"}, {"id": "b", "text": "B"}]}
        invalid = [[], {}, {"segments": valid["segments"][:1]}, {"segments": valid["segments"] * 2},
                   {"segments": [{"id": "a", "text": "A"}, {"id": "a", "text": "B"}]},
                   {"segments": [{"id": "new", "text": "A"}, {"id": "b", "text": "B"}]}]
        for key, value in (("speaker_id", "forged"), ("start_ms", 99), ("text", ""), ("text", 4), ("id", [])):
            damaged = copy.deepcopy(valid); damaged["segments"][0][key] = value; invalid.append(damaged)
        for value in invalid:
            with self.subTest(value=value), self.assertRaises(ValueError): B.validate_clean(value, self.raw)
    def test_all_three_types_and_progress_and_clean_review_dependency(self):
        for kind in ("api", "local", "subscription"):
            with self.subTest(kind=kind):
                results, events = self.run_chain(self.config(kind), dictionary="SyntheticTerm", review_prompt="Составь протокол с решениями.")
                self.assertEqual([r.status for r in results], ["complete", "complete"])
                self.assertEqual(events[-1]["progress"], 1)
                self.assertTrue(all(e["progress"] < 1 for e in events[:-1]))
                clean = json.loads(results[0].outputs["clean.json"].read_text())
                review = json.loads(results[1].outputs["review.json"].read_text())
                self.assertIn(clean["segments"][0]["text"], review["markdown"])
                status = json.loads((results[0].run_dir / "status.json").read_text())
                self.assertEqual(status["provenance"]["backend_type"], kind)
                self.assertTrue(status["provenance"]["prompt_version"].startswith("clean-v1+"))
                self.assertNotIn("fixture-key", json.dumps(status))
                self.assertNotIn("SyntheticTerm", json.dumps(status))
    def test_local_review_preserves_markdown_through_json_mode(self):
        results, _ = self.run_chain(self.config("local"))
        self.assertIsInstance(self.http.requests[0]["format"], dict)
        self.assertEqual(self.http.requests[1]["format"], "json")
        review = json.loads(results[1].outputs["review.json"].read_text())
        self.assertEqual(review["markdown"], "# Разбор\nда договорились.")
    def test_local_auto_chain_never_contacts_unused_cloud_or_manual_backend(self):
        config = self.config("local")
        unused = ChainHTTP(); self.addCleanup(unused.close)
        data = json.loads(config.read_text())
        data["backends"]["unused"] = {"type": "api", "provider": "unused", "model": "synthetic", "base_url": unused.url,
                                        "credential_env": "VOICE_LAB_LLM_KEY_SYNTHETIC", "protocol": "openai"}
        manual = self.root / "manual.json"
        (self.root / "manual.txt").write_text("Unused manual prompt")
        manual.write_text(json.dumps({"id": "manual", "name": "Manual", "trigger": "manual", "backend": "unused",
            "prompt": {"file": "manual.txt", "version": "1"}, "outputs": [{"file": "manual.json", "format": "json"}]}))
        data["processors"] = ["manual.json"]; config.write_text(json.dumps(data))
        results, events = self.run_chain(config)
        self.assertEqual([r.status for r in results], ["complete", "complete"])
        self.assertEqual(self.http.probes, 1)
        self.assertEqual(len(self.http.prompts), 2)
        self.assertEqual(unused.probes, 0)
        self.assertEqual(unused.prompts, [])
        self.assertEqual(set(next(e for e in events if e["stage"] == "backend-probe")["backends"]), {"selected"})
        self.assertEqual(events[-1]["progress"], 1)

    def test_missing_disabled_and_broken_backend_preserve_raw(self):
        for config, reason in ((None, "backend_not_configured"), (self.config(enabled=False), "disabled"),
                               (self.config(command=["/does-not-exist-voicelab-test"]), "unavailable")):
            with self.subTest(reason=reason):
                results, events = self.run_chain(config)
                self.assertEqual([r.status for r in results], ["error", "blocked"])
                self.assertEqual(results[0].error["code"], reason)
                self.assertEqual(events[-1]["status"], "complete")
                self.assertEqual(events[-1]["progress"], 1)
                self.assertTrue((self.session / "processors" / "review" / "status.json").is_file())
    def test_invalid_clean_blocks_review_without_publishing_clean(self):
        config = self.config("local"); self.http.bad_clean = True
        results, events = self.run_chain(config)
        self.assertEqual([r.status for r in results], ["error", "blocked"])
        self.assertEqual(len(self.http.prompts), 2)
        self.assertIn("segment coverage changed", self.http.prompts[1])
        self.assertEqual(results[0].error["attempts"], 2)
        self.assertFalse((results[0].run_dir / "clean.json").exists())
    def test_cache_and_context_revision_do_not_change_raw(self):
        config = self.config()
        first, _ = self.run_chain(config, dictionary="One")
        second, _ = self.run_chain(config, dictionary="One")
        self.assertTrue(all(r.cached for r in second))
        changed, _ = self.run_chain(config, dictionary="Two")
        self.assertNotEqual(first[0].run_id, changed[0].run_id)
        self.assertNotEqual(first[1].run_id, changed[1].run_id)
    def test_config_only_new_cli_and_processor_after_clean(self):
        config = self.config()
        extra = self.root / "extra.json"
        extra.write_text(json.dumps({"id": "custom", "name": "Custom", "trigger": "auto", "after": "clean",
            "command": [sys.executable, "-c", "import json,sys; e=json.load(sys.stdin); print(json.dumps({'clean_id':e['dependency_outputs']['clean']['clean.json']['segments'][0]['id']}))"],
            "outputs": [{"file": "custom.json", "format": "json"}]}))
        data = json.loads(config.read_text()); data["processors"] = ["extra.json"]; config.write_text(json.dumps(data))
        results, _ = self.run_chain(config)
        self.assertEqual([r.status for r in results], ["complete"] * 3)
        self.assertEqual(json.loads(results[2].outputs["custom.json"].read_text()), {"clean_id": "a"})
        data["processors"] = ["extra.json"]
        bad = json.loads(extra.read_text()); bad["id"] = "clean"; bad["after"] = None; extra.write_text(json.dumps(bad))
        with self.assertRaises(ProcessorError): B.build_runner(config)


class FullCLITests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="full-chain-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name); self.session = self.root / "session"; self.session.mkdir()
        self.manifest, self.fixture = fixture(self.session)
        (self.session / "live-text.jsonl").write_text(json.dumps({"session_id": self.manifest["session_id"], "id": "t1", "kind": "translation", "direction": "incoming", "text": "Yes, agreed.", "received_at_ms": 1234})+"\n")
        self.captures = {p.name: p.read_bytes() for p in self.session.iterdir()}
        self.config = self.root / "config.json"
        self.config.write_text(json.dumps({"schema_version": 1, "default_backend": "synthetic", "processors": [],
            "backends": {"synthetic": {"type": "subscription", "provider": "synthetic-cli", "model": "synthetic",
                "command": [sys.executable, "-c", 'import sys,json; sys.stdin.read(); print(json.dumps({"markdown":"## Учебный пример\\nYes, agreed. — сохранённый перевод."}))'], "timeout_seconds": 4}}}))
        self.env = dict(os.environ, VOICELAB_ALLOW_TEST_FIXTURES="1")
        self.env.pop("VOICE_LAB_PROCESSOR_CONFIG", None)
    def argv(self, config=True):
        args = [sys.executable, str(ROOT / "transcribe.py"), "--voicelab", str(self.session),
                "--voicelab-test-fixture", str(self.fixture), "--no-notes"]
        if config: args += ["--voicelab-processor-config", str(self.config)]
        return args
    def run_cli(self, config=True):
        return subprocess.run(self.argv(config), env=self.env, capture_output=True, text=True, timeout=20)
    def assert_originals(self):
        self.assertEqual(self.captures, {name: (self.session / name).read_bytes() for name in self.captures})
    def test_full_cli_no_notes_still_runs_chain_and_cached_raw_reenters(self):
        first = self.run_cli(); self.assertEqual(first.returncode, 0, first.stderr)
        events = [json.loads(line) for line in first.stdout.splitlines()]
        self.assertEqual(events[-1]["stage"], "complete")
        self.assertTrue(all(e["progress"] < 1 and e["status"] != "complete" for e in events[:-1]))
        raw = (self.session / "transcript.json").read_bytes()
        learning_status = self.session / "processors" / "learning" / "status.json"
        before = learning_status.read_bytes()
        second = self.run_cli(); self.assertEqual(second.returncode, 0, second.stderr)
        events = [json.loads(line) for line in second.stdout.splitlines()]
        self.assertIn("transcript-cached", [e["stage"] for e in events])
        self.assertIn("processor:learning", [e["stage"] for e in events])
        self.assertEqual(before, learning_status.read_bytes())
        self.assertEqual(raw, (self.session / "transcript.json").read_bytes()); self.assert_originals()
    def test_no_configuration_keeps_core_complete_and_derivative_error_visible(self):
        result = self.run_cli(False); self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.session / "transcript.json").exists())
        end = json.loads(result.stdout.splitlines()[-1]); self.assertEqual(end["status"], "complete"); self.assertEqual(end["progress"], 1)
        self.assertEqual(json.loads((self.session / "processors" / "learning" / "status.json").read_text())["error"]["code"], "backend_not_configured")
        self.assert_originals()
    def test_lock_covers_auto_chain_not_just_asr(self):
        marker = self.root / "llm-started"
        data = json.loads(self.config.read_text())
        code = "from pathlib import Path; import time\nPath(" + repr(str(marker)) + ").write_text('synthetic')\ntime.sleep(1)\n" + FAKE_CLI
        data["backends"]["synthetic"]["command"] = [sys.executable, "-c", code]; self.config.write_text(json.dumps(data))
        first = subprocess.Popen(self.argv(), env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 8
            while not marker.exists() and time.monotonic() < deadline: time.sleep(.02)
            self.assertTrue(marker.exists(), "LLM did not start")
            second = self.run_cli(); self.assertEqual(second.returncode, 3, second.stderr)
            stdout, stderr = first.communicate(timeout=12)
            self.assertEqual(first.returncode, 0, stderr)
        finally:
            if first.poll() is None: first.kill(); first.communicate()
        self.assert_originals()
    def test_processor_skip_rejects_non_fixture_and_missing_guard(self):
        args = [sys.executable, str(ROOT / "transcribe.py"), "--voicelab", str(self.session), "--voicelab-test-skip-processors"]
        result = subprocess.run(args, env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        args = self.argv() + ["--voicelab-test-skip-processors"]
        env = dict(self.env, VOICELAB_ALLOW_TEST_FIXTURES="0")
        self.assertEqual(subprocess.run(args, env=env, capture_output=True, text=True, timeout=5).returncode, 2)
        self.manifest["source"] = "real_capture"; (self.session / "manifest.json").write_text(json.dumps(self.manifest))
        self.assertEqual(subprocess.run(args, env=self.env, capture_output=True, text=True, timeout=5).returncode, 2)


if __name__ == "__main__": unittest.main()
