"""Call-only learning: original ASR, real translation context, optional backend."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from builtin_processors import run_chain
from meeting_exports import publish
from tests.test_builtin_processors import raw_transcript


class CallLearningTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="call-learning-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.transcript = raw_transcript()
        self.path = self.root / "transcript.json"
        self.path.write_text(json.dumps(self.transcript))
        self.before = self.path.read_bytes()

    def translations(self):
        rows = [{"session_id": self.transcript["session_id"], "id": "source-1", "kind": "source",
                 "direction": "outgoing", "flow": "duplex", "text": "Я согласен", "received_at_ms": 1250},
                {"session_id": self.transcript["session_id"], "id": "translation-1", "kind": "translation",
                 "direction": "outgoing", "flow": "duplex", "text": "I agree", "received_at_ms": 1750}]
        (self.root / "live-text.jsonl").write_text("\n".join(json.dumps(row) for row in rows))

    def run_call(self, config=None):
        events = []
        result = asyncio.run(run_chain(self.root, call=True, config_path=config,
            session_id=self.transcript["session_id"], run_id="test", emit=events.append))
        self.assertEqual(self.path.read_bytes(), self.before)
        self.assertEqual(events[-1]["status"], "complete")
        return result

    def index(self):
        return json.loads((self.root / "Материалы/.exports.json").read_text())

    def test_unused_translator_never_loads_model_or_old_chain(self):
        publish(self.root, [])
        old = (self.root / "Материалы/Итоги и речь.md").read_bytes()
        self.assertEqual(self.run_call(self.root / "nonexistent-config.json"), [])
        index = self.index()
        self.assertEqual(index["learning_status"], "no_translations")
        self.assertFalse(index["clean"] or index["reconcile"] or index["review"])
        self.assertNotIn("Итоги и речь.md", index["files"])
        self.assertFalse((self.root / "Материалы/Итоги и речь.md").exists())
        archived = list((self.root / "Материалы/Архив").glob("*.md"))
        self.assertEqual([path.read_bytes() for path in archived], [old])
        self.assertFalse((self.root / "processors").exists())

    def test_unverified_archive_index_does_not_skip_current_call_export(self):
        for previous_index in ([], {"files": None}):
            with self.subTest(previous_index=previous_index):
                publish(self.root, [])
                materials = self.root / "Материалы"
                summary = materials / "Итоги и речь.md"
                previous_summary = summary.read_bytes()
                (materials / ".exports.json").write_text(json.dumps(previous_index))
                transcript_export = materials / "Транскрипт.md"
                transcript_export.unlink()

                self.assertEqual(self.run_call(), [])
                self.assertIn("да договорились", transcript_export.read_text())
                self.assertEqual(summary.read_bytes(), previous_summary)
                self.assertFalse((materials / "Архив").exists())
                index = self.index()
                self.assertEqual(index["pipeline"], "call-v1")
                self.assertNotIn(summary.name, index["files"])
                self.assertEqual(index["files"][transcript_export.name],
                                 hashlib.sha256(transcript_export.read_bytes()).hexdigest())

    def test_archive_link_does_not_skip_current_call_export(self):
        for destination_exists in (False, True):
            with self.subTest(destination_exists=destination_exists), tempfile.TemporaryDirectory(dir=self.root) as folder:
                root = Path(folder)
                raw = root / self.path.name
                raw.write_bytes(self.before)
                publish(root, [])
                materials = root / "Материалы"
                summary = materials / "Итоги и речь.md"
                previous_summary = summary.read_bytes()
                archive = materials / "Архив"
                archive.mkdir()
                digest = hashlib.sha256(previous_summary).hexdigest()
                link = archive / f"Итоги и речь-{digest}.md"
                destination = archive / "previous-copy.md"
                if destination_exists:
                    destination.write_bytes(b"existing archive copy")
                link.symlink_to(destination.name)
                transcript_export = materials / "Транскрипт.md"
                transcript_export.unlink()

                publish(root, [], call=True)

                self.assertIn("да договорились", transcript_export.read_text())
                self.assertEqual(raw.read_bytes(), self.before)
                self.assertEqual(summary.read_bytes(), previous_summary)
                self.assertEqual(link.readlink(), Path(destination.name))
                if destination_exists:
                    self.assertEqual(destination.read_bytes(), b"existing archive copy")
                else:
                    self.assertFalse(destination.exists())
                index = json.loads((materials / ".exports.json").read_bytes())
                self.assertEqual(index["pipeline"], "call-v1")
                self.assertNotIn(summary.name, index["files"])
                self.assertEqual(index["files"][transcript_export.name],
                                 hashlib.sha256(transcript_export.read_bytes()).hexdigest())

    def test_translation_review_reads_context_without_clean_or_custom_processors(self):
        self.translations()
        script = '''import json,sys
data=json.loads(sys.stdin.read().split("INPUT_JSON:\\n",1)[1])
assert "transcript" not in data and "dependency_outputs" not in data
assert data["meeting_context"]["live_text"][1]["text"]=="I agree"
print(json.dumps({"markdown":"## Мои формулировки\\nI agree · translation-1"}))
'''
        config = self.root / "config.json"
        config.write_text(json.dumps({"schema_version": 1, "default_backend": "fake", "processors": ["nonexistent.json"],
            "backends": {"fake": {"type": "subscription", "provider": "fake", "model": "fake",
                "command": [sys.executable, "-c", script]}}}))
        first = self.run_call(config)
        self.assertEqual([(r.processor_id, r.status) for r in first], [("learning", "complete")])
        self.assertTrue(self.index()["learning"])
        self.assertTrue(self.run_call(config)[0].cached)
        text = (self.root / "Материалы/Переводы.md").read_text()
        self.assertIn("получено через 1.8 с", text)
        # A changed translation invalidates the derived learning output even if
        # original ASR and the processor result have not changed.
        with (self.root / "live-text.jsonl").open("a") as stream:
            stream.write('\n' + json.dumps({"session_id": self.transcript["session_id"], "kind": "source", "text": "ещё"}))
        publish(self.root, first, call=True)
        self.assertFalse(self.index()["learning"])

    def test_model_failure_keeps_canonical_transcript(self):
        self.translations()
        result = self.run_call()
        self.assertEqual(result[0].status, "error")
        self.assertEqual(self.index()["learning_status"], "unavailable")
        text = (self.root / "Материалы/Транскрипт.md").read_text()
        self.assertIn("да договорились", text)
        self.assertNotIn("LLM", text)

    def test_missing_external_consent_skips_model_but_finishes_call(self):
        self.translations()
        with patch.dict(os.environ, {"METAXY_CALL_LEARNING": "0"}):
            self.assertEqual(self.run_call(self.root / "nonexistent.json"), [])
        self.assertEqual(self.index()["learning_status"], "disabled")


if __name__ == "__main__":
    unittest.main()
