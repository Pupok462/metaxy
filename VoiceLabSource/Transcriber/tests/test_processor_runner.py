"""Durable runner checks on synthetic sessions; no provider generation."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from llm_backends import BackendConfig
from processor_runner import ProcessorError, ProcessorRunner
from tests.test_llm_backends import FakeHTTP


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class RunnerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.session = self.root / "session"
        self.session.mkdir()
        self.transcript = {"schema_version": 1, "session_id": "synthetic-session", "segments": [{"id": "s1", "speaker_id": "self", "start_ms": 10, "end_ms": 20, "text_raw": "hello", "text": "hello"}]}
        self.raw = self.session / "transcript.json"
        self.raw.write_text(json.dumps(self.transcript))
        (self.session / "original.wav").write_bytes(b"synthetic-wav-preserved")
        self.original = {p.name: digest(p) for p in self.session.iterdir()}
        self.config_path = self.root / "config.json"
        self.http = FakeHTTP()
        self.backend = {"type": "local", "provider": "synthetic", "protocol": "openai", "model": "synthetic", "base_url": self.http.url}
        self.config = {"schema_version": 1, "default_backend": "main", "backends": {"main": self.backend}, "processors": []}
    def tearDown(self):
        self.http.close()
        self.temp.cleanup()
    def add(self, name="first", after=None, **overrides):
        directory = self.root / name
        directory.mkdir(exist_ok=True)
        (directory / "prompt.txt").write_text("Return the declared JSON response only.")
        spec = {"id": name, "name": name, "trigger": "auto", "after": after,
                "backend": "default", "prompt": {"file": "prompt.txt", "version": "1"},
                "outputs": [{"file": name + ".json", "format": "json"}]}
        if "command" in overrides:
            spec.pop("prompt")
        spec.update(overrides)
        path = directory / "processor.json"
        path.write_text(json.dumps(spec))
        self.config["processors"].append(str(path.relative_to(self.root)))
        return path
    def runner(self, **kwargs):
        self.config_path.write_text(json.dumps(self.config))
        return ProcessorRunner.from_config(self.config_path, **kwargs)
    def assert_raw_untouched(self):
        for name, original in self.original.items():
            self.assertEqual(digest(self.session / name), original)
    def status(self, result):
        return json.loads((result.run_dir / "status.json").read_text())

    async def test_auto_dag_three_backend_types_and_provenance(self):
        self.add("second", "first")
        self.add("first")
        for kind in ("api", "local", "subscription"):
            session = self.root / kind
            session.mkdir()
            (session / "transcript.json").write_bytes(self.raw.read_bytes())
            backend = dict(self.backend, type=kind)
            if kind == "api":
                backend["credential_env"] = "VOICE_LAB_LLM_KEY_SYNTHETIC"
            elif kind == "subscription":
                backend = {"type": kind, "provider": "synthetic-cli", "model": "synthetic", "command": [sys.executable, "-c", "import sys; sys.stdin.read(); print('{\"ok\":true}')"]}
            self.config["backends"]["main"] = backend
            progress = []
            runner = self.runner(credentials={"VOICE_LAB_LLM_KEY_SYNTHETIC": "synthetic-private-key"}, progress=progress.append)
            results = await runner.run_auto(session)
            self.assertEqual([r.processor_id for r in results], ["first", "second"])
            self.assertTrue(all(r.status == "complete" for r in results))
            for result in results:
                provenance = self.status(result)["provenance"]
                self.assertEqual(provenance["backend_type"], kind)
                self.assertEqual(provenance["model"], "synthetic")
                self.assertEqual(provenance["prompt_version"], "1")
                self.assertNotIn("synthetic-private-key", (result.run_dir / "status.json").read_text())
            self.assertEqual([p["status"] for p in progress], ["running", "complete", "running", "complete"])
            self.assertEqual((session / "transcript.json").read_bytes(), self.raw.read_bytes())
        self.assert_raw_untouched()

    async def test_idempotent_cache_then_new_prompt_revision(self):
        path = self.add()
        runner = self.runner()
        first = (await runner.run_auto(self.session))[0]
        again = (await runner.run_auto(self.session))[0]
        self.assertEqual(first.run_id, again.run_id)
        self.assertTrue(again.cached)
        self.assertEqual(len(self.http.requests), 1)
        path.with_name("prompt.txt").write_text("A new version of prompt content.")
        changed = (await self.runner().run_auto(self.session))[0]
        self.assertNotEqual(first.run_id, changed.run_id)
        self.assertEqual(len(self.http.requests), 2)
        self.assert_raw_untouched()

    async def test_translation_context_reaches_every_processor_and_invalidates_cache(self):
        self.add("first")
        self.add("second", "first")
        manifest = {"schema_version": 1, "session_id": self.transcript["session_id"], "tracks": [
            {"id": "outgoing-translation", "file": "outgoing-translation.wav", "role": "self_translation", "clock_status": "unknown"}]}
        (self.session / "manifest.json").write_text(json.dumps(manifest))
        text = self.session / "live-text.jsonl"
        row = {"session_id": self.transcript["session_id"], "kind": "translation", "direction": "outgoing", "flow": "one", "text": "Hello", "received_at_ms": 15, "audio_alignment": "unknown"}
        text.write_text(json.dumps(row) + "\n")
        runner = self.runner()
        first = await runner.run_auto(self.session)
        cached = await runner.run_auto(self.session)
        self.assertTrue(all(item.cached for item in cached))
        for request in self.http.requests:
            envelope = json.loads(request[2]["messages"][-1]["content"].split("INPUT_JSON:\n", 1)[1])
            self.assertEqual(envelope["meeting_context"]["live_text"][0]["text"], "Hello")
            self.assertEqual(envelope["meeting_context"]["tracks"][0]["clock_status"], "unknown")
        row["text"] = "Goodbye"
        text.write_text(json.dumps(row) + "\n")
        changed = await runner.run_auto(self.session)
        self.assertTrue(all(a.run_id != b.run_id and not b.cached for a, b in zip(first, changed)))
        self.assert_raw_untouched()

    async def test_foreign_translation_context_and_symlinks_rejected(self):
        self.add()
        text = self.session / "live-text.jsonl"
        text.write_text(json.dumps({"session_id": "foreign", "kind": "translation", "text": "foreign"}))
        with self.assertRaises(ProcessorError):
            await self.runner().run_auto(self.session)
        text.unlink()
        text.symlink_to(self.raw)
        with self.assertRaises(ProcessorError):
            await self.runner().run_auto(self.session)
        self.assertEqual(len(self.http.requests), 0)

    async def test_backend_change_invalidates_cache_and_corrupt_output_is_rebuilt(self):
        self.add()
        first = (await self.runner().run_auto(self.session))[0]
        first.outputs["first.json"].write_text("corrupt")
        rebuilt = (await self.runner().run_auto(self.session))[0]
        self.assertFalse(rebuilt.cached)
        self.assertEqual(json.loads(rebuilt.outputs["first.json"].read_text()), {"ok": True})
        self.config["backends"]["main"]["model"] = "changed-model"
        changed = (await self.runner().run_auto(self.session))[0]
        self.assertNotEqual(first.run_id, changed.run_id)

    async def test_execution_probe_excludes_unused_manual_and_command_backends(self):
        self.config["backends"]["named"] = dict(self.backend, provider="named")
        self.config["backends"]["unused"] = {"type": "subscription", "provider": "unused", "model": "synthetic", "command": ["must-not-probe"]}
        self.add("first")
        self.add("named", backend="named")
        self.add("inline", backend=dict(self.backend, provider="inline"))
        self.add("manual", trigger="manual", backend="unused")
        self.add("command", command=[sys.executable, "-c", "print('{}')"], backend="unused")
        runner = self.runner()
        called = []
        async def probe(client):
            called.append(client.config.provider)
            return {"available": True}
        with patch("processor_runner.BackendClient.probe", new=probe):
            result = await runner.probe([name for name in runner.order if runner.specs[name].trigger == "auto"])
            self.assertEqual(called, ["synthetic", "named", "inline"])
            self.assertEqual(set(result), {"main", "named", "processor:inline"})
            called.clear()
            await runner.probe(["manual"])
            self.assertEqual(called, ["unused"])
            called.clear()
            await runner.probe()  # Explicit setup inventory remains available.
            self.assertEqual(called, ["synthetic", "named", "unused"])

    async def test_unconfigured_selected_probe_preserves_durable_run_error(self):
        self.add("missing", backend="not-configured")
        runner = self.runner()
        self.assertEqual(await runner.probe(["missing"]), {})
        result = await runner.run_auto(self.session)
        self.assertEqual(result[0].status, "error")
        self.assertEqual(result[0].error["code"], "backend_not_configured")
        self.assert_raw_untouched()

    async def test_malformed_probe_does_not_abort_other_backends(self):
        self.http.probe_payloads["/models"] = {"data": [{"id": []}]}
        self.config["backends"]["healthy"] = dict(self.backend, protocol="ollama")
        results = await self.runner().probe()
        self.assertEqual(results["main"]["reason"], "invalid_output")
        self.assertFalse(results["main"]["available"])
        self.assertTrue(results["healthy"]["available"])
        self.assertTrue(all(item[0] == "GET" for item in self.http.requests))

    async def test_malformed_dependency_status_blocks_only_dependent(self):
        self.add("first", trigger="manual")
        self.add("second", "first")
        self.add("independent")
        runner = self.runner()
        first = await runner.run("first", self.session)
        original = self.status(first)
        status_path = self.session / "processors" / "first" / "status.json"
        malformed = [[], None, "wrong", {}, dict(original, output_sha256=[]),
                     dict(original, output_sha256={"first.json": []})]
        for value in malformed:
            with self.subTest(status=value):
                status_path.write_text(json.dumps(value))
                results = await runner.run_auto(self.session)
                self.assertEqual([r.status for r in results], ["blocked", "complete"])
                self.assertEqual(results[0].error["code"], "dependency_invalid_status")
                self.assertEqual(self.status(results[0])["error"]["code"], "dependency_invalid_status")
                self.assert_raw_untouched()

    async def test_malformed_cached_status_is_rebuilt_and_queue_continues(self):
        self.add("first")
        self.add("second", "first")
        runner = self.runner()
        first = (await runner.run_auto(self.session))[0]
        original = self.status(first)
        malformed = [[], None, "wrong", {}, dict(original, output_sha256=[]),
                     dict(original, output_sha256={"first.json": []})]
        for value in malformed:
            with self.subTest(status=value):
                (first.run_dir / "status.json").write_text(json.dumps(value))
                requests_before = len(self.http.requests)
                results = await runner.run_auto(self.session)
                self.assertEqual([r.status for r in results], ["complete", "complete"])
                self.assertFalse(results[0].cached)
                self.assertEqual(results[0].run_id, first.run_id)
                self.assertEqual(len(self.http.requests), requests_before + 1)
                self.assertEqual(self.status(results[0])["cache_rebuild_reason"], "invalid_status")
                self.assert_raw_untouched()

    async def test_disabled_broken_and_unconfigured_backend_status_raw_intact(self):
        self.add()
        self.add("second", "first")
        for mode in ("disabled", "broken", "unconfigured"):
            self.config["backends"]["main"]["enabled"] = mode != "disabled"
            self.config["default_backend"] = None if mode == "unconfigured" else "main"
            self.http.failures = 5 if mode == "broken" else 0
            results = await self.runner().run_auto(self.session)
            self.assertEqual([r.status for r in results], ["error", "blocked"])
            self.assertIn(self.status(results[0])["error"]["code"], ("disabled", "http_error", "backend_not_configured"))
            self.assertEqual(self.status(results[1])["error"]["code"], "dependency_not_complete")
            self.assert_raw_untouched()

    async def test_corrupt_llm_json_and_validator_rejection_produce_no_output(self):
        self.add()
        self.http.text = "not JSON"
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "error")
        self.assertFalse((result.run_dir / "first.json").exists())
        self.http.text = '{"ok":true}'
        def reject(output, transcript):
            raise ValueError("private diagnostic not persisted")
        result = (await self.runner(validators={"first": reject}).run_auto(self.session))[0]
        self.assertEqual(result.status, "error")
        self.assertNotIn("private diagnostic", (result.run_dir / "status.json").read_text())
        self.assert_raw_untouched()

    async def test_validator_can_preserve_segment_contract(self):
        self.add()
        self.http.text = json.dumps({"segments": [{"id": "s1", "text": "Hello."}]})
        def clean(output, transcript):
            self.assertEqual([s["id"] for s in output["segments"]], [s["id"] for s in transcript["segments"]])
            return {"segments": [{**transcript["segments"][0], "text": output["segments"][0]["text"]}]}
        result = (await self.runner(validators={"first": clean}).run_auto(self.session))[0]
        self.assertEqual(result.status, "complete")
        segment = json.loads(result.outputs["first.json"].read_text())["segments"][0]
        self.assertEqual((segment["id"], segment["start_ms"], segment["speaker_id"], segment["text_raw"]), ("s1", 10, "self", "hello"))
        self.assert_raw_untouched()

    async def test_config_only_new_cli_and_new_processor(self):
        code = "import json,sys; text=sys.stdin.read(); print(json.dumps({'custom': 'INPUT_JSON:' in text}))"
        self.config["backends"]["new-cli"] = {"type": "subscription", "provider": "new-cli", "model": "configured", "command": [sys.executable, "-c", code]}
        self.add("new-workflow", backend="new-cli")
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "complete")
        self.assertEqual(json.loads(result.outputs["new-workflow.json"].read_text()), {"custom": True})
        self.assert_raw_untouched()

    async def test_command_input_is_private_copy_and_output_only_in_run(self):
        code = "import pathlib,sys,json; p=pathlib.Path(sys.argv[1]); (p/'transcript.json').write_text('modified copy'); out=pathlib.Path(sys.argv[2]); (out/'first.json').write_text(json.dumps({'copy':True,'version':sys.argv[3]}))"
        self.add(command=[sys.executable, "-c", code, "{session}", "{output_dir}", "{transcript_version}"])
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "complete")
        self.assertEqual(json.loads(result.outputs["first.json"].read_text())["version"], self.original["transcript.json"])
        self.assertFalse(list(result.run_dir.glob(".workspace-*")))
        self.assert_raw_untouched()

    async def test_command_multiple_outputs(self):
        code = "import pathlib,sys; p=pathlib.Path(sys.argv[1]); (p/'a.json').write_text('{\"ok\":true}'); (p/'b.md').write_text('synthetic export')"
        self.add(command=[sys.executable, "-c", code, "{output_dir}"], outputs=["a.json", "b.md"])
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "complete")
        self.assertEqual(set(result.outputs), {"a.json", "b.md"})

    async def test_command_symlink_output_rejected(self):
        code = "import pathlib,sys; (pathlib.Path(sys.argv[1])/'first.json').symlink_to(pathlib.Path(sys.argv[2])/'transcript.json')"
        self.add(command=[sys.executable, "-c", code, "{output_dir}", "{session}"])
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "error")
        self.assertEqual(result.error["attempts"], 2)
        self.assert_raw_untouched()

    async def test_concurrent_same_session_is_locked(self):
        code = "import time,sys; sys.stdin.read(); time.sleep(.25); print('{\"ok\":true}')"
        self.add(command=[sys.executable, "-c", code])
        runner = self.runner()
        first = asyncio.create_task(runner.run_auto(self.session))
        await asyncio.sleep(.05)
        with self.assertRaises(ProcessorError) as ctx:
            await self.runner().run_auto(self.session)
        self.assertEqual(ctx.exception.code, "session_locked")
        self.assertEqual((await first)[0].status, "complete")

    async def test_manual_is_not_run_automatically(self):
        self.add(trigger="manual")
        runner = self.runner()
        self.assertEqual(await runner.run_auto(self.session), [])
        self.assertEqual(self.http.requests, [])
        self.assertEqual((await runner.run("first", self.session)).status, "complete")

    async def test_version_mismatch_and_symlink_transcript_rejected(self):
        self.add()
        with self.assertRaises(ProcessorError) as ctx:
            await self.runner().run_auto(self.session, "bad-version")
        self.assertEqual(ctx.exception.code, "transcript_version_mismatch")
        moved = self.root / "real.json"
        self.raw.rename(moved)
        self.raw.symlink_to(moved)
        with self.assertRaises(ProcessorError):
            await self.runner().run_auto(self.session)
        self.assertEqual(self.http.requests, [])

    async def test_processor_directory_symlink_does_not_write_outside(self):
        self.add()
        target = self.root / "outside"
        target.mkdir()
        (self.session / "processors").symlink_to(target)
        with self.assertRaises(ProcessorError):
            await self.runner().run_auto(self.session)
        self.assertEqual(list(target.iterdir()), [])

    def test_cycles_missing_dependency_and_output_escape_rejected(self):
        path = self.add(after="second")
        with self.assertRaises(ProcessorError) as ctx:
            self.runner()
        self.assertEqual(ctx.exception.code, "unknown_dependency")
        self.add("second", "first")
        with self.assertRaises(ProcessorError) as ctx:
            self.runner()
        self.assertEqual(ctx.exception.code, "dependency_cycle")
        spec = json.loads(path.read_text())
        spec["outputs"] = ["../transcript.json"]
        path.write_text(json.dumps(spec))
        with self.assertRaises(ProcessorError):
            self.runner()

    async def test_dependency_result_passed_as_data(self):
        self.add("first")
        self.add("second", "first")
        results = await self.runner().run_auto(self.session)
        self.assertTrue(all(r.status == "complete" for r in results))
        prompt = self.http.requests[1][2]["messages"][0]["content"]
        envelope = json.loads(prompt.split("INPUT_JSON:\n", 1)[1])
        self.assertEqual(envelope["dependency_outputs"], {"first": {"first.json": {"ok": True}}})
        self.assert_raw_untouched()

    async def test_changed_ancestor_blocks_manual_descendant_until_chain_rerun(self):
        first_path = self.add("first")
        self.add("second", "first")
        self.add("third", "second", trigger="manual")
        runner = self.runner()
        await runner.run_auto(self.session)
        self.assertEqual((await runner.run("third", self.session)).status, "complete")
        first_path.with_name("prompt.txt").write_text("Changed ancestor prompt")
        runner = self.runner()
        self.assertEqual((await runner.run("third", self.session)).status, "blocked")
        await runner.run_auto(self.session)
        self.assertEqual((await runner.run("third", self.session)).status, "complete")

    async def test_command_timeout_status_and_raw_preservation(self):
        code = "import time,sys; sys.stdin.read(); time.sleep(2)"
        self.add(command=[sys.executable, "-c", code], timeout_seconds=.03)
        result = (await self.runner().run_auto(self.session))[0]
        self.assertEqual(result.status, "error")
        self.assertEqual(result.error["code"], "timeout")
        self.assertEqual(result.error["attempts"], 2)
        self.assert_raw_untouched()


if __name__ == "__main__":
    unittest.main()
