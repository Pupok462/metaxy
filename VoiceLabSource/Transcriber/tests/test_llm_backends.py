"""Offline adapter contract tests: loopback HTTP and synthetic executables only."""
import asyncio
from dataclasses import replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from llm_backends import BackendClient, BackendConfig, BackendError


class FakeHTTP:
    def __init__(self):
        self.requests = []
        self.failures = 0
        self.corrupt = False
        self.delay = 0
        self.text = '{"ok":true}'
        self.texts = []
        self.probe_payloads = {}
        owner = self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                owner.requests.append(("GET", self.path, None, self.headers.get("Authorization")))
                payload = {"models": [{"name": "synthetic"}]} if self.path.endswith("tags") else {"data": [{"id": "synthetic"}]}
                payload = owner.probe_payloads.get(self.path, payload)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(payload).encode())
            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.requests.append(("POST", self.path, payload, self.headers.get("Authorization")))
                if owner.delay:
                    time.sleep(owner.delay)
                if owner.failures:
                    owner.failures -= 1
                    self.send_response(503)
                    self.end_headers()
                    return
                self.send_response(200)
                self.end_headers()
                text = owner.texts.pop(0) if owner.texts else owner.text
                response = {"message": {"content": text}} if self.path.endswith("/api/chat") else {"choices": [{"message": {"content": text}}]}
                try:
                    self.wfile.write(b"bad json" if owner.corrupt else json.dumps(response).encode())
                except (BrokenPipeError, ConnectionResetError):
                    pass
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"
    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


class BackendTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.http = FakeHTTP()
    def tearDown(self):
        self.http.close()
        self.temp.cleanup()
    def config(self, kind="api", **overrides):
        data = {"type": kind, "provider": "synthetic", "model": "synthetic", "base_url": self.http.url,
                "protocol": "openai", "timeout_seconds": 1}
        if kind == "api":
            data["credential_env"] = "VOICE_LAB_LLM_KEY_SYNTHETIC"
        data.update(overrides)
        return BackendConfig.from_dict(data)
    def cli(self, code, **overrides):
        data = {"type": "subscription", "provider": "synthetic-cli", "model": "synthetic", "command": [sys.executable, "-c", code], "timeout_seconds": 1}
        data.update(overrides)
        return BackendConfig.from_dict(data)

    async def test_api_key_is_header_only_and_not_provenance(self):
        secret = "synthetic-private-key"
        client = BackendClient(self.config(), {"VOICE_LAB_LLM_KEY_SYNTHETIC": secret})
        response = await client.generate("synthetic transcript")
        self.assertEqual(response.text, '{"ok":true}')
        self.assertEqual(response.attempts, 1)
        method, path, body, auth = self.http.requests[0]
        self.assertEqual((method, path, auth), ("POST", "/chat/completions", "Bearer " + secret))
        self.assertNotIn(secret, json.dumps(body))
        self.assertNotIn(secret, repr(response.provenance))
        self.http.text = secret
        self.assertEqual((await client.generate("test")).text, "[REDACTED]")

    async def test_local_ollama_and_openai_protocols(self):
        for protocol, path in (("ollama", "/api/chat"), ("openai", "/chat/completions")):
            response = await BackendClient(self.config("local", protocol=protocol)).generate("local text")
            self.assertEqual(response.text, '{"ok":true}')
            self.assertEqual(self.http.requests[-1][1], path)
            self.assertIsNone(self.http.requests[-1][3])
            self.assertFalse(self.http.requests[-1][2]["stream"])
            if protocol == "ollama":
                self.assertEqual(self.http.requests[-1][2]["options"], {"num_ctx": 16384})
            else:
                self.assertNotIn("options", self.http.requests[-1][2])

    async def test_ollama_context_is_configurable_and_part_of_cache_identity(self):
        config = self.config("local", protocol="ollama", context_tokens=32768)
        await BackendClient(config).generate("task")
        self.assertEqual(self.http.requests[-1][2]["options"]["num_ctx"], 32768)
        self.assertNotEqual(config.fingerprint(), replace(config, context_tokens=16384).fingerprint())
        for value in (True, 1024, 131073, 8192.5):
            with self.assertRaises(BackendError):
                self.config("local", context_tokens=value)

    async def test_exactly_one_retry_then_success(self):
        self.http.failures = 1
        result = await BackendClient(self.config("local")).generate("x")
        self.assertEqual(result.attempts, 2)
        self.assertEqual(len(self.http.requests), 2)

    async def test_json_validation_retry_uses_ollama_format_and_original_task(self):
        self.http.texts = ['not json', '{"ok":true}']
        result = await BackendClient(self.config("local", protocol="ollama")).generate(
            "Original task\nINPUT_JSON:\n{}", json_output=True, validate=json.loads)
        self.assertEqual((result.text, result.attempts), ('{"ok":true}', 2))
        for request in self.http.requests:
            self.assertEqual(request[2]["format"], "json")
            self.assertFalse(request[2]["think"])
        retry = self.http.requests[1][2]["messages"][0]["content"]
        self.assertIn("failed output validation", retry)
        self.assertTrue(retry.endswith("Original task\nINPUT_JSON:\n{}"))
        self.assertNotIn("not json", retry)

    async def test_invalid_contract_stops_after_one_retry(self):
        def reject(text):
            json.loads(text)
            raise ValueError("segment coverage changed")
        with self.assertRaises(BackendError) as raised:
            await BackendClient(self.config("local")).generate("task", json_output=True, validate=reject)
        self.assertEqual((raised.exception.code, raised.exception.attempts), ("invalid_output", 2))
        self.assertEqual(len(self.http.requests), 2)
        self.assertNotIn("format", self.http.requests[0][2])
        self.assertNotIn("think", self.http.requests[0][2])

    async def test_ollama_structured_schema_is_transmitted(self):
        schema = {"type": "object", "properties": {"ok": {"type": "boolean"}},
                  "required": ["ok"], "additionalProperties": False}
        result = await BackendClient(self.config("local", protocol="ollama")).generate(
            "task", json_output=True, json_schema=schema, validate=json.loads)
        body = self.http.requests[0][2]
        self.assertEqual(body["format"], schema)
        self.assertEqual(body["options"], {"num_ctx": 16384, "temperature": 0})
        self.assertEqual(body["messages"][0]["role"], "system")
        self.assertIn(json.dumps(schema, sort_keys=True), body["messages"][0]["content"])
        self.assertEqual(body["messages"][1], {"role": "user", "content": "task"})
        self.assertEqual(result.attempts, 1)

    async def test_exactly_two_attempts_on_failure(self):
        self.http.failures = 5
        with self.assertRaises(BackendError) as ctx:
            await BackendClient(self.config("local")).generate("x")
        self.assertEqual(ctx.exception.code, "http_error")
        self.assertEqual(ctx.exception.attempts, 2)
        self.assertEqual(len(self.http.requests), 2)

    async def test_http_corruption_and_timeout(self):
        self.http.corrupt = True
        with self.assertRaises(BackendError) as ctx:
            await BackendClient(self.config("local")).generate("x")
        self.assertEqual((ctx.exception.code, ctx.exception.attempts), ("invalid_output", 2))
        self.http.corrupt = False
        self.http.delay = .2
        with self.assertRaises(BackendError) as ctx:
            await BackendClient(self.config("local", timeout_seconds=.03)).generate("x")
        self.assertEqual((ctx.exception.code, ctx.exception.attempts), ("timeout", 2))

    async def test_missing_key_and_disabled_never_request(self):
        for config, reason in ((self.config(), "missing_credential"), (self.config("local", enabled=False), "disabled")):
            with self.assertRaises(BackendError) as ctx:
                await BackendClient(config, {}).generate("x")
            self.assertEqual(ctx.exception.code, reason)
        self.assertEqual(self.http.requests, [])

    async def test_http_probes_only_get_and_check_model(self):
        for protocol in ("openai", "ollama"):
            client = BackendClient(self.config("local", protocol=protocol))
            result = await client.probe()
            self.assertTrue(result["available"])
            result = await BackendClient(replace(client.config, model="missing")).probe()
            self.assertFalse(result["available"])
            self.assertEqual(result["reason"], "model_unavailable")
        self.assertTrue(all(item[0] == "GET" for item in self.http.requests))

    async def test_malformed_model_lists_are_unavailable_without_raising(self):
        for protocol, collection, field, endpoint in (
            ("openai", "data", "id", "/models"),
            ("ollama", "models", "name", "/api/tags"),
        ):
            client = BackendClient(self.config("local", protocol=protocol))
            malformed = [[], None, "wrong", {}, {collection: None}, {collection: {}},
                         {collection: "wrong"}, {collection: [None]}, {collection: [[]]},
                         {collection: ["synthetic"]}, {collection: [{}]}]
            malformed += [{collection: [{field: value}]} for value in ([], {}, None, 1, True, "", " ")]
            malformed += [{collection: [{field: "synthetic"}, {field: []}]}]
            for payload in malformed:
                with self.subTest(protocol=protocol, payload=payload):
                    self.http.probe_payloads[endpoint] = payload
                    result = await client.probe()
                    self.assertFalse(result["available"])
                    self.assertEqual(result["reason"], "invalid_output")
                    self.assertEqual(result["authentication"], "unverified")
            self.http.probe_payloads[endpoint] = {collection: []}
            result = await client.probe()
            self.assertEqual(result["reason"], "model_unavailable")
        self.assertTrue(all(item[0] == "GET" for item in self.http.requests))

    async def test_subscription_stdin_output_and_api_environment_isolation(self):
        code = "import os,sys,json; print(json.dumps({'input':sys.stdin.read(),'secret':os.environ.get('OPENAI_API_KEY'),'injected':os.environ.get('VOICE_LAB_LLM_KEY_TEST'),'no_bytecode':sys.dont_write_bytecode}))"
        with patch.dict(os.environ, {"OPENAI_API_KEY": "must-not-leak", "VOICE_LAB_LLM_KEY_TEST": "also-secret"}):
            response = await BackendClient(self.cli(code)).generate("hello stdin")
        payload = json.loads(response.text)
        self.assertEqual(payload, {"input": "hello stdin", "secret": None, "injected": None, "no_bytecode": True})

    async def test_cli_file_output_and_literal_shell_characters(self):
        marker = self.root / "must-not-exist"
        model = f"$(touch {marker})"
        code = "import pathlib,sys; pathlib.Path(sys.argv[1]).write_text(sys.argv[2]+':'+sys.stdin.read())"
        config = self.cli(code, model=model, command=[sys.executable, "-c", code, "{output_file}", "{model}"], output="file")
        result = await BackendClient(config).generate("data")
        self.assertEqual(result.text, model + ":data")
        self.assertFalse(marker.exists())

    async def test_cli_timeout_retry_and_safe_error(self):
        counter = self.root / "count"
        code = "import pathlib,time,sys; p=pathlib.Path(sys.argv[1]); p.write_text(p.read_text()+'x' if p.exists() else 'x'); time.sleep(2)"
        # Allow Python to start even while a native build is using the CPU.
        # The child still sleeps well beyond each attempt's timeout.
        config = self.cli(code, command=[sys.executable, "-c", code, str(counter)], timeout_seconds=.5)
        started = time.monotonic()
        with self.assertRaises(BackendError) as ctx:
            await BackendClient(config).generate("private transcript")
        self.assertEqual((ctx.exception.code, ctx.exception.attempts), ("timeout", 2))
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(counter.read_text(), "xx")
        self.assertNotIn("private transcript", str(ctx.exception))

    async def test_cli_error_stderr_is_not_exposed(self):
        config = self.cli("import sys; sys.stderr.write('PRIVATE_KEY secret'); sys.exit(3)")
        with self.assertRaises(BackendError) as ctx:
            await BackendClient(config).generate("x")
        self.assertEqual(ctx.exception.code, "process_error")
        self.assertNotIn("secret", json.dumps(ctx.exception.as_dict()))

    async def test_cli_probe_does_not_run_and_auth_is_unverified(self):
        marker = self.root / "called"
        config = self.cli(f"open({str(marker)!r},'w').write('called')")
        result = await BackendClient(config).probe()
        self.assertTrue(result["available"])
        self.assertEqual(result["authentication"], "unverified")
        self.assertFalse(marker.exists())
        result = await BackendClient(replace(config, command=("/no/such/synthetic-cli",))).probe()
        self.assertFalse(result["available"])

    def test_claude_isolation_is_required(self):
        data = {"type": "subscription", "provider": "claude", "model": "synthetic", "command": ["claude", "-p"]}
        with self.assertRaises(BackendError):
            BackendConfig.from_dict(data)
        data["command"] += ["--setting-sources", "", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}']
        self.assertEqual(BackendConfig.from_dict(data).provider, "claude")
        data["command"] += ["--mcp-config", '{"mcpServers":{"bad":{}}}']
        with self.assertRaises(BackendError):
            BackendConfig.from_dict(data)

    def test_secret_config_and_insecure_api_url_are_rejected(self):
        for override in ({"api_key": "inline-secret"}, {"base_url": "http://example.org/v1"},
                         {"base_url": "https://u:password@example.org/v1"}, {"base_url": "https://example.org/v1?key=secret"},
                         {"timeout_seconds": float("nan")}, {"enabled": "true"}):
            with self.assertRaises(BackendError):
                self.config(**override)


if __name__ == "__main__":
    unittest.main()
