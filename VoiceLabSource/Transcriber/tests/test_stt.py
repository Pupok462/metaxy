"""Offline adapter contracts: real subprocesses and a local HTTP server only."""
import copy
import hashlib
import http.server
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch
import wave

import stt
import transcribe
import voicelab
from test_voicelab import fixture, args


class STTTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='stt-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.audio = self.root / 'voice.wav'
        self.wav(self.audio, 1)
        self.config = dict(adapter='command', executable=sys.executable,
                           arguments=['-c', 'import json,sys;print(json.dumps({"text":"Пример речи"}))', '{audio_file}'],
                           model='fixture', locale='ru-RU', incomingLocale='en-US', timeoutSeconds=2,
                           cloudAllowed=False, endpoint='')

    def wav(self, file, seconds, rate=24000, silent=False):
        with wave.open(str(file), 'wb') as output:
            output.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
            output.writeframes((b'\0\0' if silent else b'\1\0') * int(seconds * rate))

    def run_adapter(self, config=None, track=None):
        backend = stt.Backend(config or self.config)
        self.addCleanup(backend.close)
        return backend.transcribe(self.audio, track or {'id': 'outgoing-original'}, self.root)[0]

    def test_command_stdout_and_coarse_timing(self):
        response = self.run_adapter()
        self.assertEqual(response['segments'], [{'start': 0, 'end': 1, 'text': 'Пример речи'}])
        self.assertEqual(response['timing'], 'audio-envelope')

    def test_command_file_output_literal_argv_and_key_only_environment(self):
        config = dict(self.config, arguments=['-c', 'import json,sys,os;open(sys.argv[2],"w").write(json.dumps({"text":sys.argv[3]+":"+os.environ.get("METAXY_STT_KEY","")+":"+str("UNRELATED_SECRET" in os.environ)+":"+str(sys.dont_write_bytecode)}))', '{audio_file}', '{output_file}', '$(touch unexpected)'])
        with patch.dict(os.environ, METAXY_STT_KEY='synthetic-key', UNRELATED_SECRET='do-not-inherit'):
            result = self.run_adapter(config)
        self.assertEqual(result['segments'][0]['text'], '$(touch unexpected):synthetic-key:False:True')
        self.assertFalse((self.root / 'unexpected').exists())

    def test_timeout_failure_and_invalid_json_are_errors(self):
        for code, timeout in [('import time;time.sleep(3)', 1), ('raise SystemExit(3)', 2), ('print("not json")', 2)]:
            with self.subTest(code=code), self.assertRaises(stt.STTError):
                self.run_adapter(dict(self.config, arguments=['-c', code, '{audio_file}'], timeoutSeconds=timeout))

    def test_silence_does_not_launch_engine(self):
        self.wav(self.audio, 1, silent=True)
        with patch.object(stt, 'run_json', side_effect=AssertionError('must not run')):
            self.assertEqual(self.run_adapter()['segments'], [])

    def test_timeout_terminates_command_workers(self):
        marker = self.root / 'orphan-worker'
        worker = 'import time,pathlib;time.sleep(2);pathlib.Path(%r).touch()' % str(marker)
        code = 'import subprocess,sys,time;subprocess.Popen([sys.executable,"-c",%r]);time.sleep(5)' % worker
        with self.assertRaises(stt.STTError):
            self.run_adapter(dict(self.config, arguments=['-c', code, '{audio_file}'], timeoutSeconds=1))
        time.sleep(1.3)
        self.assertFalse(marker.exists())

    def test_bundled_whisper_receives_configured_timeout(self):
        legacy = Mock()
        legacy.dictionary.return_value = ''
        legacy.WhisperServer.return_value.transcribe.return_value = {'segments': []}
        backend = stt.Backend(dict(self.config, adapter='whisperCLI', executable='', timeoutSeconds=17), legacy)
        try:
            backend.transcribe(self.audio, {'id': 'outgoing-original'}, self.root)
            legacy.WhisperServer.return_value.wait_ready.assert_called_once_with(timeout=17)
            self.assertEqual(legacy.WhisperServer.return_value.transcribe.call_args.kwargs['timeout'], 17)
        finally:
            backend.close()

    def test_automatic_file_recognition_uses_available_default_model_and_returns_language(self):
        legacy = Mock()
        legacy.DEFAULT_MODEL = 'ggml-available.bin'
        legacy.dictionary.return_value = ''
        legacy.WhisperServer.return_value.transcribe.return_value = {'segments': [], 'language': 'en'}
        backend = stt.Backend(dict(self.config, adapter='whisperCLI', executable='', model='auto',
                                   locale='auto', incomingLocale='auto'), legacy)
        try:
            response, _ = backend.transcribe(self.audio, {'id': 'incoming-original', 'mixed': True}, self.root)
            legacy.WhisperServer.assert_called_once_with('ggml-available.bin', 'auto')
            self.assertEqual(legacy.WhisperServer.return_value.transcribe.call_args.args[1], 'auto')
            self.assertEqual(response['language'], 'en')
        finally:
            backend.close()

    def test_service_only_update_keeps_external_asr_and_explicit_override(self):
        bundled, existing = self.root / 'service-only', self.root / 'user-asr'
        bundled.mkdir(); existing.mkdir()
        (bundled / 'python').mkdir()
        tool = existing / 'whisper-server-darwin-arm64'
        tool.write_text('#!/bin/sh\nexit 0\n'); tool.chmod(0o700)
        roots = [str(bundled), str(existing)]
        self.assertEqual(transcribe.default_runtime_location(roots, {}), str(existing))
        override = str(self.root / 'explicit-missing-runtime')
        self.assertEqual(transcribe.default_runtime_location(roots, {'VOICE_LAB_ASR_RUNTIME': override}), override)
        bundled_tool = bundled / tool.name
        bundled_tool.write_bytes(tool.read_bytes()); bundled_tool.chmod(0o700)
        self.assertEqual(transcribe.default_runtime_location(roots, {}), str(bundled))
        bundled_tool.chmod(0o600); tool.chmod(0o600)
        self.assertEqual(transcribe.default_runtime_location(roots, {}), str(bundled))

    def test_default_model_discovery_accepts_turbo_only_in_existing_storage(self):
        bundled, existing = self.root / 'bundled', self.root / 'existing'
        bundled.mkdir(); existing.mkdir()
        (existing / 'ggml-large-v3-turbo.bin').write_bytes(b'synthetic-model-marker')
        self.assertEqual(transcribe.default_model_location([str(bundled), str(existing)]),
                         (str(existing), 'ggml-large-v3-turbo.bin'))
        (bundled / 'ggml-large-v3.bin').write_bytes(b'synthetic-model-marker')
        self.assertEqual(transcribe.default_model_location([str(bundled), str(existing)]),
                         (str(bundled), 'ggml-large-v3.bin'))

    def test_response_validation(self):
        for response in [[], {}, {'segments': 'no'}, {'segments': [{'text': 'x', 'start': 0, 'end': float('nan')}]}, {'segments': [{'text': 'x', 'start': 0, 'end': 3}]}, {'segments': [{'text': 'x', 'start': True, 'end': 1}]}]:
            with self.subTest(response=response), self.assertRaises(stt.STTError):
                stt.normalize(response, 1, 'test', 'ru')
        valid = stt.normalize({'segments': [{'text': ' x ', 'start': 0, 'end': 1.01}]}, 1, 'test', 'ru')
        self.assertEqual(valid['segments'][0]['end'], 1)

    def test_file_alignment_preserves_original_clock_in_bundled_whisper(self):
        legacy = Mock()
        legacy.dictionary.return_value = ''
        legacy.WhisperServer.return_value.transcribe.return_value = {'segments': []}
        backend = stt.Backend(dict(self.config, adapter='whisperCLI', executable=''), legacy)
        try:
            backend.transcribe(self.audio, {'id': 'incoming-original', 'caption_alignment': True}, self.root)
            self.assertTrue(legacy.WhisperServer.return_value.transcribe.call_args.kwargs['caption_alignment'])
        finally:
            backend.close()
        server = transcribe.WhisperServer.__new__(transcribe.WhisperServer)
        endpoint, calls = self.server()
        server.port = int(endpoint.split(':')[-1].split('/')[0])
        server.transcribe(self.audio, 'ru', '', caption_alignment=True)
        self.assertIn(b'name="vad"\r\n\r\nfalse\r\n', calls[0][2])
        self.assertIn(b'name="token_timestamps"\r\n\r\ntrue\r\n', calls[0][2])
        server.transcribe(self.audio, 'ru', '')
        self.assertNotIn(b'name="vad"', calls[1][2])

    def test_unsafe_endpoint_and_missing_cloud_consent(self):
        for endpoint in ['http://example.com', 'https://user:password@example.com/v1', 'https://example.com/v1?key=secret', 'https://example.com/v1#secret', 'file:///tmp/model']:
            with self.subTest(endpoint=endpoint), self.assertRaises(stt.STTError):
                stt.validate(dict(self.config, adapter='openAITranscription', endpoint=endpoint, cloudAllowed=True))
        with self.assertRaises(stt.STTError):
            stt.validate(dict(self.config, adapter='openAITranscription', endpoint='https://example.com/v1'))
        stt.validate(dict(self.config, adapter='openAITranscription', endpoint='http://127.0.0.1:9000/v1'))

    def test_top_level_and_tokenized_word_timestamps_survive(self):
        top = {'segments': [{'text': 'Hello world!', 'start': 0, 'end': 1}],
               'words': [{'word': 'Hello', 'start': .1, 'end': .4}, {'word': 'world', 'start': .5, 'end': .9}]}
        result = stt.normalize(top, 1, 'api', 'en')['segments'][0]
        self.assertEqual([(w['text'], w['start'], w['end']) for w in result['words']],
                         [('Hello', .1, .4), ('world', .5, .9)])
        row = {'text': 'Привет, мир!', 'start': 0, 'end': 1, 'words': [
            {'word': ' При', 'start': .1, 'end': .2}, {'word': 'вет', 'start': .2, 'end': .35},
            {'word': ',', 'start': .35, 'end': .35}, {'word': ' мир', 'start': .5, 'end': .8},
            {'word': '!', 'start': .8, 'end': .8}]}
        result = stt.normalize({'segments': [row]}, 1, 'whisper', 'ru')['segments'][0]
        self.assertEqual([(w['text'], w['start'], w['end']) for w in result['words']],
                         [('Привет,', .1, .35), ('мир!', .5, .8)])

    def server(self, redirect=False):
        calls = []
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                calls.append((self.path, dict(self.headers), body))
                if redirect:
                    self.send_response(307); self.send_header('Location', '/should-not-follow'); self.end_headers(); return
                self.send_response(200); self.end_headers(); self.wfile.write(b'{"text":"synthetic transcript"}')
        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        worker = threading.Thread(target=server.serve_forever, daemon=True); worker.start()
        self.addCleanup(server.server_close); self.addCleanup(server.shutdown)
        return 'http://127.0.0.1:%s/v1' % server.server_port, calls

    def test_http_multipart_credential_and_peer_locale(self):
        endpoint, calls = self.server()
        with patch.dict(os.environ, METAXY_STT_KEY='synthetic-key'):
            result = self.run_adapter(dict(self.config, adapter='openAITranscription', endpoint=endpoint), {'id': 'incoming-original'})
        self.assertEqual(result['language'], 'en-US')
        self.assertEqual(calls[0][0], '/v1/audio/transcriptions')
        self.assertEqual(calls[0][1]['Authorization'], 'Bearer synthetic-key')
        self.assertIn(b'name="language"\r\n\r\nen\r\n', calls[0][2])
        self.assertIn(b'RIFF', calls[0][2])

    def test_http_redirect_never_forwards_audio_or_key(self):
        endpoint, calls = self.server(redirect=True)
        with self.assertRaises(stt.STTError):
            self.run_adapter(dict(self.config, adapter='openAITranscription', endpoint=endpoint))
        self.assertEqual(len(calls), 1)

    def test_whisper_api_requests_both_word_and_segment_timestamps(self):
        endpoint, calls = self.server()
        self.run_adapter(dict(self.config, adapter='openAITranscription', model='whisper-1', endpoint=endpoint))
        for granularity in (b'word', b'segment'):
            self.assertIn(b'name="timestamp_granularities[]"\r\n\r\n' + granularity + b'\r\n', calls[0][2])

    def test_long_audio_chunks_preserve_offsets(self):
        self.wav(self.audio, 301, rate=100)
        config = dict(self.config, adapter='openAITranscription', endpoint='http://127.0.0.1:9000/v1')
        calls = []
        def recognize(path, config, locale):
            seconds, _ = stt.audio_info(path); calls.append(seconds)
            return {'segments': [{'start': 0, 'end': seconds, 'text': 'chunk',
                                  'words': [{'text': 'chunk', 'start': .1, 'end': .9}]}]}
        with patch.object(stt, 'request_api', side_effect=recognize):
            result = self.run_adapter(config)
        self.assertEqual(calls, [300, 1])
        self.assertEqual([(r['start'], r['end']) for r in result['segments']], [(0, 300), (300, 301)])
        self.assertEqual([(r['words'][0]['start'], r['words'][0]['end']) for r in result['segments']],
                         [(.1, .9), (300.1, 300.9)])

    def test_native_entry_point_and_language(self):
        config = dict(self.config, adapter='appleSpeech')
        with patch.dict(os.environ, METAXY_STT_APP=sys.executable), patch.object(stt, 'run_json', return_value={'text': 'native'}) as runner:
            self.run_adapter(config)
        argv = runner.call_args.args[0]
        self.assertEqual(argv[:2], [sys.executable, '--apple-transcribe'])
        self.assertEqual(argv[-1], 'ru-RU')

    def test_adapter_pipeline_provenance_cache_and_immutable_recording(self):
        manifest, _ = fixture(self.root)
        original = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.root.glob('*.wav')}
        # This contract exercises ASR provenance, not an installed diarizer.
        # Do not inherit the machine's model/adapter configuration.
        options = args(no_repair=True, keep_echo=True, no_diarize=True)
        backend = stt.Backend(self.config, transcribe, options)
        events = []
        run = voicelab.process(self.root, backend, transcribe, options, events.append)
        document = json.loads((run / 'transcript.json').read_text())
        self.assertIn('stt:command', document['provenance']['processors'])
        self.assertNotIn('whisper.cpp', document['provenance']['processors'])
        self.assertTrue(all(s['timing_precision'] == 'audio-envelope' for s in document['segments']))
        self.assertEqual(original, {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.root.glob('*.wav')})
        again = voicelab.process(self.root, stt.Backend(self.config, transcribe, options), transcribe, options, events.append)
        self.assertEqual(again, run); self.assertEqual(events[-1]['stage'], 'cached')
        changed = dict(self.config, locale='de-DE')
        self.assertNotEqual(stt.Backend(changed).identity(), stt.Backend(self.config).identity())


if __name__ == '__main__': unittest.main()
