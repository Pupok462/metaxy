"""Shared speaker turns: every ASR adapter, strict contracts, immutable inputs."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from test_diarization_stage import FakeEngine
import diarization as D
import stt
import transcribe
import voicelab
from test_voicelab import args, fixture


class SharedDiarizationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.manifest, _ = fixture(self.root)
        self.path = self.root / 'incoming-original.wav'
        self.clusters = [(0, .9, 'A'), (1, 2, 'B')]

    def engine(self):
        return FakeEngine(self.clusters)

    def test_all_asr_adapters_recognize_full_tracks_independently(self):
        for index, adapter in enumerate(('appleSpeech', 'whisperCLI', 'openAITranscription', 'command')):
            calls = []
            config = dict(adapter=adapter, executable=sys.executable, arguments=['{audio_file}'],
                          endpoint='http://127.0.0.1:9000/v1', model='fixture', timeoutSeconds=3)
            def recognize(argv, *args, **kwargs):
                path = Path(argv[argv.index('--apple-transcribe') + 1]) if '--apple-transcribe' in argv else Path(argv[-1])
                calls.append(stt.audio_info(path)[0])
                return {'text': 'one turn'}
            def api(path, *args):
                calls.append(stt.audio_info(path)[0])
                return {'text': 'one turn'}
            backend = stt.Backend(config)
            engine = self.engine()
            engine.config = adapter
            with patch.dict(os.environ, METAXY_STT_APP=sys.executable), patch.object(stt, 'run_json', side_effect=recognize), patch.object(stt, 'request_api', side_effect=api):
                run = voicelab.process(self.root, backend, transcribe, args(no_repair=True, keep_echo=True), lambda e: None, diarizer=engine)
            result = json.loads((run / 'transcript.json').read_text())
            peers = [s for s in result['segments'] if s['track'] == 'incoming-original']
            self.assertEqual(len(calls), 2, adapter)  # one full pass per physical track
            self.assertTrue(all(duration == 2 for duration in calls))
            self.assertEqual(len(peers), 1, adapter)
            self.assertEqual(peers[0]['speaker_attribution']['reason'], 'coarse_timing')
            self.assertTrue(all(s['timing_precision'] == 'audio-envelope' for s in peers))
            self.assertEqual(engine.calls, [0])
        self.assertFalse(list(self.root.glob('speaker-window-*')))

    def test_one_speaker_and_own_track_do_not_fragment_asr(self):
        engine = self.engine()
        engine.turns = [(0, 2, 'A')]
        config = dict(adapter='command', executable=sys.executable,
                      arguments=['-c', 'import json;print(json.dumps({"text":"one voice"}))', '{audio_file}'])
        run = voicelab.process(self.root, stt.Backend(config), transcribe, args(no_repair=True, keep_echo=True), lambda e: None, diarizer=engine)
        document = json.loads((run / 'transcript.json').read_text())
        self.assertEqual(engine.calls, [0])  # own track never invokes acoustic model
        self.assertEqual(document['provenance']['asr_stage']['incoming-original']['strategy'], 'independent_full_track')
        self.assertEqual(document['provenance']['diarization']['outgoing-original']['status'], 'not_applicable')

    def test_command_real_subprocess_stdout_and_file(self):
        config = dict(adapter='command', executable=sys.executable, timeoutSeconds=3,
                      arguments=['-c', 'import json;print(json.dumps({"segments":[{"start":0,"end":1,"speaker":"A"},{"start":1,"end":2,"speaker":"B"}]}))', '{audio_file}'])
        result = D.Engine(transcribe, config).run(self.path, self.root, 2)
        self.assertEqual(result, [(0, 1, 'A'), (1, 2, 'B')])
        config['arguments'] = ['-c', 'import json,sys;json.dump({"segments":[{"start":0,"end":2,"speaker":"voice-"+sys.argv[3]}]},open(sys.argv[2],"w"))', '{audio_file}', '{output_file}', '{speakers}']
        self.assertEqual(D.Engine(transcribe, config).run(self.path, self.root, 3), [(0, 2, 'voice-3')])

    def test_pipeline_provenance_clock_map_cache_and_input_hash(self):
        config = dict(adapter='command', executable=sys.executable,
                      arguments=['-c', 'import json;print(json.dumps({"text":"Synthetic spoken answer"}))', '{audio_file}'], timeoutSeconds=3)
        hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.root.glob('*.wav')}
        engine = self.engine()
        with patch.object(D, 'Engine', return_value=engine):
            backend = stt.Backend(config, transcribe, args())
            run = voicelab.process(self.root, backend, transcribe, args(no_repair=True, keep_echo=True), lambda e: None)
            document = json.loads((run / 'transcript.json').read_text())
            remote = [s for s in document['segments'] if s['track'] == 'incoming-original']
            self.assertEqual(len(remote), 1)
            self.assertEqual(len(remote[0]['speaker_attribution']['candidates']), 2)
            self.assertTrue(all(s['timing_precision'] == 'audio-envelope' for s in remote))
            self.assertIn('diarization:sherpa-onnx', document['provenance']['processors'])
            again = voicelab.process(self.root, stt.Backend(config, transcribe, args()), transcribe, args(no_repair=True, keep_echo=True), lambda e: None)
            self.assertEqual(again, run)
            self.assertEqual(len(engine.calls), 1)
        self.assertEqual(hashes, {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.root.glob('*.wav')})

    def test_missing_or_broken_engine_never_silently_succeeds(self):
        missing = Mock(SEG_MODEL='/missing/model.onnx', EMB_MODEL='/missing/embedding.onnx', DIARIZE='/missing/diarize')
        missing.to_wav = transcribe.to_wav
        with self.assertRaises(D.DiarizationError):
            D.Engine(missing, {'adapter': 'sherpaONNX'}).run(self.path, self.root)
        for code in ('raise SystemExit(2)', 'print("invalid")', 'import time;time.sleep(2)'):
            with self.subTest(code=code), self.assertRaises(stt.STTError):
                D.Engine(transcribe, dict(adapter='command', executable=sys.executable, arguments=['-c', code, '{audio_file}'], timeoutSeconds=1)).run(self.path, self.root)

    def test_invalid_bounds_and_speaker_contract(self):
        for row in ({'start': False, 'end': 1, 'speaker': 'A'}, {'start': 0, 'end': 3, 'speaker': 'A'},
                    {'start': 2.01, 'end': 2.02, 'speaker': 'A'},
                    {'start': 0, 'end': 1, 'speaker': ''}, {'start': 0, 'end': float('nan'), 'speaker': 'A'}):
            with self.assertRaises(D.DiarizationError): D.normalize({'segments': [row]}, 2)


    def test_diarization_config_changes_cache_identity(self):
        a = D.Engine(transcribe, {'adapter': 'sherpaONNX'})
        b = D.Engine(transcribe, {'adapter': 'sherpaONNX', 'segmentationModel': '/other.onnx'})
        self.assertNotEqual(a.identity(), b.identity())

    def test_bundled_segmentation_padding_is_clipped(self):
        # Observed sherpa-onnx output on exactly 2 s of input.
        legacy = Mock(SEG_MODEL=transcribe.SEG_MODEL, EMB_MODEL=transcribe.EMB_MODEL,
                      DIARIZE='/fake/sherpa')
        legacy.to_wav = transcribe.to_wav
        class Process:
            returncode = 0
            def __init__(self, argv, **kwargs):
                kwargs['stdout'].write(b'0.031 -- 2.208 speaker_01\n2.21 -- 2.31 speaker_02\n')
            def wait(self, **kwargs): pass
        with patch.object(D.os, 'access', return_value=True), patch.object(D.Path, 'is_file', return_value=True), patch.object(D.subprocess, 'Popen', Process):
            legacy.to_wav = lambda source, dest: None
            self.assertEqual(D.Engine(legacy).run(self.path, self.root), [(.031, 2, 'speaker-2')])

    def test_local_whisper_padding_preserved_but_external_timing_strict(self):
        response = {'segments': [{'start': 3.96, 'end': 4.06, 'text': 'tail'},
                                 {'start': 4.06, 'end': 4.2, 'text': 'outside'}]}
        with self.assertRaises(stt.STTError): stt.normalize(response, 3.967, 'external', 'en')
        normalized = stt.normalize(response, 3.967, 'whisper.cpp', 'en', model_padding=True)
        self.assertEqual(normalized['segments'], [{'start': 3.96, 'end': 3.967, 'text': 'tail'}])
        self.assertEqual(normalized['model_boundary_adjustments'][0]['end'], 4.06)


if __name__ == '__main__': unittest.main()
