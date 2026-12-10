"""The job-owned server releases resources after success, error and cancellation."""
import asyncio
import os
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

import bundled_text
import file_modes


class BundledTextTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        text = self.root / 'text'
        text.mkdir()
        (text / 'Qwen3-4B-Q4_K_M.gguf').write_bytes(b'fixture')
        executable = text / 'llama-server'
        executable.write_text('#!' + sys.executable + '\n' + '''
import http.server, json, os, pathlib, sys
pathlib.Path(__file__).with_suffix('.pid').write_text(str(os.getpid()))
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
 def log_message(self, *args): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[sys.argv.index('--port')+1])), Handler).serve_forever()
''')
        executable.chmod(0o755)
        environment = patch.dict(os.environ, {'VOICE_LAB_ASR_RUNTIME': str(self.root)})
        environment.start()
        self.addCleanup(environment.stop)

    def assert_server_stopped(self):
        pid = int((self.root / 'text/llama-server.pid').read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_server_stops_on_success_and_has_private_endpoint(self):
        with bundled_text.serve(timeout=10) as (config, keys):
            self.assertTrue(config['base_url'].startswith('http://127.0.0.1:'))
            self.assertTrue(keys[config['credential_env']])
            self.assertNotIn(keys[config['credential_env']], str(config))
        self.assert_server_stopped()

    def test_server_stops_and_restores_signal_handler_on_failure(self):
        previous = signal.getsignal(signal.SIGTERM)
        with self.assertRaisesRegex(RuntimeError, 'fixture failure'):
            with bundled_text.serve(timeout=10):
                raise RuntimeError('fixture failure')
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous)
        self.assert_server_stopped()

    def test_sigterm_unwinds_job_and_stops_server(self):
        with self.assertRaises(SystemExit):
            with bundled_text.serve(timeout=10):
                signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
        self.assert_server_stopped()

    def test_explicit_backend_wins_and_default_does_not_probe_ollama(self):
        explicit = {'type': 'local', 'provider': 'fixture'}
        self.assertIs(file_modes.translation_backend({'translation': {'provider': 'backend', 'backend': explicit}}), explicit)
        with patch.object(file_modes, 'detect_ollama', side_effect=AssertionError('must use installed model')):
            self.assertEqual(file_modes.translation_backend({'translation': {'provider': 'auto'}})['provider'], bundled_text.PROVIDER)


if __name__ == '__main__':
    unittest.main()
