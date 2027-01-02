"""Offline synthetic WAV contract and CLI isolation tests, no paid services."""
import contextlib
import copy
import hashlib
import http.client
import io
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import wave

import transcribe
import voicelab as V

ROOT = Path(__file__).resolve().parents[1]


def wav(path, seconds=2, rate=24000):
    with wave.open(str(path), 'wb') as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(b''.join(struct.pack('<h', int(5000 * math.sin(2 * math.pi * 180 * i / rate)))
                                 for i in range(int(seconds * rate))))


def fixture(folder):
    tracks = []
    for tid in V.ORIGINALS:
        wav(folder / (tid + '.wav'))
        clock = [{'sample_start': 0, 'sample_end': 48000, 'session_start_ms': 0, 'session_end_ms': 2000}]
        if tid == 'outgoing-original':
            clock = [{'sample_start': 0, 'sample_end': 24000, 'session_start_ms': 1000, 'session_end_ms': 2000},
                     {'sample_start': 24000, 'sample_end': 48000, 'session_start_ms': 5000, 'session_end_ms': 6000}]
        tracks.append({'id': tid, 'role': V.ROLES[tid], 'file': tid + '.wav', 'sample_rate': 24000,
                       'channels': 1, 'sample_format': 'pcm_s16le', 'sample_count': 48000, 'clock_map': clock})
    manifest = {'schema_version': 1, 'session_id': 'synthetic-session-001', 'complete': True,
                'recording_failed': False, 'duration_ms': 6000, 'source': 'synthetic_fixture', 'tracks': tracks}
    (folder / 'manifest.json').write_text(json.dumps(manifest))
    # Sentinel from another recorder: the adapter must not edit/rename it.
    (folder / 'session.json').write_text('{"title":"synthetic room, not a person"}\n')
    data = {'synthetic': True, 'tracks': {
        'outgoing-original': {'segments': [
            {'start': .25, 'end': .75, 'text': 'Моя исходная фраза'},
            {'start': .75, 'end': 1.25, 'text': 'Пауза потом продолжение'},
            {'start': 1.5, 'end': 1.75, 'text': 'мастер-майнд'}]},
        'incoming-original': {'segments': [{'start': 1.25, 'end': 1.75, 'text': 'Ответ собеседника'}],
                              'diarization': [[1, 2, 'Говорящий 1']]},
    }}
    source = folder / 'synthetic-asr.json'
    source.write_text(json.dumps(data, ensure_ascii=False))
    return manifest, source


def args(**overrides):
    result = dict(no_repair=False, keep_echo=False, no_diarize=False, speakers=0,
                  voicelab_allow_cloud_notes=False, notes_model='test-unused', action='test-unused',
                  model='ggml-large-v3.bin', language='ru', voicelab_test_fixture=None,
                  audio=None, session=None, out_dir=None, reprocess=False, no_notes=True)
    result.update(overrides)
    return SimpleNamespace(**result)


class VoiceLabTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='voicelab-test-')
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)
        self.manifest, self.source = fixture(self.folder)
        self.hashes = {p.name: V.digest_file(p) for p in self.folder.glob('*.wav')}
        self.original_manifest = (self.folder / 'manifest.json').read_bytes()
        self.original_session = (self.folder / 'session.json').read_bytes()

    def test_long_import_preserves_word_offsets_and_reports_audio_clock(self):
        path = self.folder / "long.wav"
        with wave.open(str(path), "wb") as audio:
            audio.setparams((1, 2, 8000, 0, "NONE", ""))
            audio.writeframes(bytes(8000 * 2 * 245))
        class Fake:
            def transcribe(self, *args):
                return {"segments": [{"start": 0, "end": 1, "words": [{"start": .1, "end": .9}]}]}, []
        progress = []
        result, _ = V.recognize_import(Fake(), path, {}, self.folder, progress.append)
        self.assertEqual(len(progress), 3)
        self.assertEqual(progress[-1], 1)
        for row, start in zip(result["segments"], [0] + progress):
            self.assertAlmostEqual(row["start"], start * 245)
            self.assertAlmostEqual(row["words"][0]["end"], start * 245 + .9)

    def write_manifest(self, manifest):
        (self.folder / 'manifest.json').write_text(json.dumps(manifest))

    def run_processor(self, backend=None, **options):
        events = []
        backend = backend or V.FixtureBackend(self.source)
        with patch.object(transcribe, 'publish_openwhispr', side_effect=AssertionError('publish forbidden')), \
             patch.object(transcribe, 'ask_bridge', side_effect=AssertionError('cloud forbidden')):
            from test_diarization_stage import FakeEngine
            run = V.process(self.folder, backend, transcribe, args(**options), events.append,
                            diarizer=FakeEngine([(0, 2, 'synthetic-voice')]))
        return run, events

    def test_import_and_calls_request_original_word_clock(self):
        backend = V.FixtureBackend(self.source)
        backend.transcribe = Mock(wraps=backend.transcribe)
        self.run_processor(backend)
        self.assertTrue(backend.transcribe.call_args_list)
        self.assertTrue(all(call.args[1].get('caption_alignment') for call in backend.transcribe.call_args_list))
        backend.transcribe.reset_mock()
        self.write_manifest(dict(self.manifest, original_import={'file': 'original.mp4', 'name': 'synthetic.mp4'}))
        self.run_processor(backend)
        self.assertFalse(backend.transcribe.call_args_list)  # Calls and imports now share the measured word clock.
        self.assertTrue(all(call.args[1]['caption_alignment'] for call in backend.transcribe.call_args_list))

    def cli(self, *extra, enabled=True):
        env = dict(os.environ, VOICELAB_ALLOW_TEST_FIXTURES='1' if enabled else '0')
        return subprocess.run([sys.executable, str(ROOT / 'transcribe.py'), '--voicelab', str(self.folder),
                               '--voicelab-test-fixture', str(self.source), '--no-notes',
                               '--voicelab-test-skip-processors', *extra],
                              capture_output=True, text=True, env=env, timeout=30)

    def assert_capture_unchanged(self):
        self.assertEqual(self.hashes, {p.name: V.digest_file(p) for p in self.folder.glob('*.wav')})
        self.assertEqual(self.original_manifest, (self.folder / 'manifest.json').read_bytes())
        self.assertEqual(self.original_session, (self.folder / 'session.json').read_bytes())

    def test_structural_alignment_gap_raw_and_no_invented_delta(self):
        run, events = self.run_processor()
        result = json.loads((self.folder / 'transcript.json').read_text())
        self.assertEqual(result['session_id'], self.manifest['session_id'])
        own = next(s for s in result['segments'] if s['id'] == 'outgoing-original-1')
        peer = next(s for s in result['segments'] if s['track'] == 'incoming-original')
        self.assertEqual((own['start_ms'], own['end_ms']), (1250, 1750))
        self.assertEqual((peer['start_ms'], peer['end_ms']), (1250, 1750))
        gap = next(s for s in result['segments'] if s['id'] == 'outgoing-original-2')
        self.assertEqual([(r['start_ms'], r['end_ms']) for r in gap['timing_spans']], [(1750, 2000), (5000, 5250)])
        repaired = next(s for s in result['segments'] if s['id'] == 'outgoing-original-3')
        self.assertEqual(repaired['text_raw'], 'мастер-майнд')
        self.assertEqual(repaired['text'], 'мастермайнд')
        self.assertTrue(all('delta_ms' not in s and 'translation_of' not in s for s in result['segments']))
        # An independent synthetic diarizer finds one peer voice; STT labels are not reused.
        self.assertEqual(peer['speaker_id'], 'peer')
        self.assertEqual(peer['speaker_attribution']['method'], 'diarization')
        self.assertEqual(result['provenance']['diarization']['incoming-original']['status'], 'complete')
        self.assertEqual(result['provenance']['diarization']['outgoing-original']['status'], 'not_applicable')
        self.assertEqual(events[-1]['status'], 'complete')
        self.assertEqual(json.loads((run / 'review.json').read_text())['status'], 'disabled')
        health = json.loads((run / 'health.json').read_text())
        self.assertEqual(health['coverage'][0]['gap_ms'], 3000)
        self.assertTrue((run / 'outgoing-original.raw.json').exists())
        self.assert_capture_unchanged()

    def test_whisper_final_timestamp_tick_clips_only_captured_tail(self):
        # Real whisper.cpp output for the repository's 3.053458 s RU fixture
        # ends at 3.07 s. Timestamp quantization must not lose the whole call.
        track = dict(sample_rate=24000, sample_count=73283, clock_map=[dict(
            sample_start=0, sample_end=73283, session_start_ms=500,
            session_end_ms=500 + 73283 / 24)])
        spans = V.map_interval(track, 0, 3.07)
        self.assertEqual(spans[-1]['sample_end'], 73283)
        self.assertAlmostEqual(spans[-1]['end_ms'], 500 + 73283 / 24, places=5)
        for start, end in ((0, 3.074), (3.06, 3.07), (73283 / 24000, 3.07), (1, 1)):
            with self.subTest(start=start, end=end), self.assertRaises(V.InvalidSession):
                V.map_interval(track, start, end)
        data = json.loads(self.source.read_text())
        data['tracks']['outgoing-original']['segments'] = [{'start': 1.9, 'end': 2.02, 'text': 'Хвост записи'}]
        self.source.write_text(json.dumps(data))
        run, _ = self.run_processor()
        result = json.loads((run / 'transcript.json').read_text())
        segment = next(s for s in result['segments'] if s['track'] == 'outgoing-original')
        self.assertEqual(segment['end_ms'], 6000)
        self.assertEqual(segment['asr_boundary']['end_seconds'], 2.02)
        self.assertEqual(segment['asr_boundary']['adjustment'], 'end_clipped_to_captured_samples')
        raw = json.loads((run / 'outgoing-original.raw.json').read_text())
        self.assertEqual(raw['segments'][0]['end'], 2.02)
        self.assert_capture_unchanged()

    def test_full_cli_json_progress_and_idempotency(self):
        first = self.cli()
        self.assertEqual(first.returncode, 0, first.stderr)
        events = [json.loads(line) for line in first.stdout.splitlines()]
        self.assertTrue(all(e['event'] == 'voicelab_progress' for e in events))
        self.assertEqual(events[-1]['progress'], 1)
        output = self.folder / 'transcript.json'
        before = (V.digest_file(output), output.stat().st_mtime_ns)
        second = self.cli()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(second.stdout.splitlines()[-1])['stage'], 'cached')
        self.assertEqual(before, (V.digest_file(output), output.stat().st_mtime_ns))
        runs = [p for p in (self.folder / 'processors' / V.PROCESSOR).iterdir() if p.name not in ('asr', 'diarization')]
        self.assertEqual(len(runs), 1)
        self.assert_capture_unchanged()

    def test_cross_process_session_lock(self):
        code = "import fcntl,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_EX); print('locked',flush=True); sys.stdin.read()"
        holder = subprocess.Popen([sys.executable, '-c', code, str(self.folder / '.voicelab.lock')],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(holder.stdout.readline().strip(), 'locked')
            result = self.cli()
            self.assertEqual(result.returncode, 3, result.stderr)
            self.assertFalse((self.folder / 'transcript.json').exists())
        finally:
            holder.communicate('', timeout=5)
        self.assertEqual(self.cli().returncode, 0)

    def test_failure_preserves_previous_transcript_and_inputs(self):
        old = b'{"previous":"valid result"}\n'
        (self.folder / 'transcript.json').write_bytes(old)
        backend = V.FixtureBackend(self.source)
        backend.transcribe = Mock(side_effect=RuntimeError('synthetic failure'))
        with self.assertRaises(RuntimeError):
            self.run_processor(backend)
        self.assertEqual((self.folder / 'transcript.json').read_bytes(), old)
        # Only empty stage caches remain: no revision, pending or work directory.
        root = self.folder / 'processors' / V.PROCESSOR
        self.assertEqual(sorted(p.name for p in root.iterdir()), ['asr', 'diarization'])
        self.assertEqual([list(p.iterdir()) for p in root.iterdir()], [[], []])
        self.assert_capture_unchanged()

    def test_stale_root_is_repaired_from_completed_run_without_asr(self):
        run, _ = self.run_processor()
        (self.folder / 'transcript.json').write_text('old')
        backend = V.FixtureBackend(self.source)
        backend.transcribe = Mock(side_effect=AssertionError('cached run must not transcribe'))
        again, events = self.run_processor(backend)
        self.assertEqual(run, again)
        self.assertEqual(events[-1]['stage'], 'cached')
        self.assertEqual((run / 'transcript.json').read_bytes(), (self.folder / 'transcript.json').read_bytes())

    def test_fixture_requires_two_explicit_test_guards(self):
        self.assertEqual(self.cli(enabled=False).returncode, 2)
        manifest = copy.deepcopy(self.manifest)
        manifest['source'] = 'real_live_session'
        self.write_manifest(manifest)
        self.assertEqual(self.cli().returncode, 2)

    def test_invalid_capture_states_and_no_legacy_inference(self):
        for mutation in ({'complete': False}, {'recording_failed': True}, {'schema_version': 0}, {'schema_version': True}):
            with self.subTest(mutation=mutation):
                self.write_manifest({**self.manifest, **mutation})
                with self.assertRaises(V.InvalidSession):
                    V.read_manifest(self.folder)
        del self.manifest['schema_version']
        self.write_manifest(self.manifest)
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)

    def test_clock_map_rejects_missing_overlapping_stretched_and_nonfinite(self):
        for key, value in [('sample_start', 3), ('sample_end', 50000), ('session_start_ms', -1),
                           ('session_end_ms', 4500), ('session_end_ms', float('nan'))]:
            manifest = copy.deepcopy(self.manifest)
            manifest['tracks'][0]['clock_map'][0][key] = value
            self.write_manifest(manifest)
            with self.subTest(key=key, value=value), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)
        manifest = copy.deepcopy(self.manifest)
        manifest['tracks'][0]['clock_map'][1]['session_start_ms'] = 1500
        self.write_manifest(manifest)
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)

    def add_translation(self, tid='incoming-translation', clock_status='unknown'):
        track = {'id': tid, 'role': V.ROLES[tid], 'file': tid + '.wav',
                 'sample_rate': 24000, 'channels': 1, 'sample_format': 'pcm_s16le',
                 'sample_count': 48000}
        wav(self.folder / track['file'])
        if clock_status == 'unknown':
            track.update(clock_status='unknown', clock_map=[],
                         clock_source='playback_callback_nominal',
                         clock_reason='playback_rate_or_callback_alignment_unproven')
        else:
            track['clock_map'] = [{'sample_start': 0, 'sample_end': 48000,
                                   'session_start_ms': 0, 'session_end_ms': 2000}]
            if clock_status is not None:
                track['clock_status'] = clock_status
        self.manifest['tracks'].append(track)
        self.write_manifest(self.manifest)
        return track

    def test_unknown_original_clocks_are_rejected(self):
        for tid in V.ORIGINALS:
            manifest = copy.deepcopy(self.manifest)
            track = next(t for t in manifest['tracks'] if t['id'] == tid)
            track.update(clock_status='unknown', clock_map=[],
                         clock_source='playback_callback_nominal',
                         clock_reason='playback_rate_or_callback_alignment_unproven')
            self.write_manifest(manifest)
            with self.subTest(track=tid), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)

    def test_unknown_translation_preserves_wav_without_asr_or_pairing(self):
        for tid in ('outgoing-translation', 'incoming-translation'):
            self.add_translation(tid)
        before = {p.name: p.read_bytes() for p in self.folder.iterdir() if p.is_file()}
        backend = V.FixtureBackend(self.source)
        backend.transcribe = Mock(wraps=backend.transcribe)
        run, _ = self.run_processor(backend)
        self.assertEqual([call.args[1]['id'] for call in backend.transcribe.call_args_list], list(V.ORIGINALS))
        result = json.loads((run / 'transcript.json').read_text())
        self.assertTrue(result['segments'])
        self.assertTrue(all(s['track'] in V.ORIGINALS for s in result['segments']))
        self.assertTrue(all('delta_ms' not in s and 'translation_of' not in s for s in result['segments']))
        report = json.loads((run / 'health.json').read_text())
        unknown = result['provenance']['unmapped_translation_tracks']
        self.assertEqual(report['unmapped_translation_tracks'], unknown)
        self.assertEqual({t['track'] for t in unknown}, {'outgoing-translation', 'incoming-translation'})
        self.assertTrue(all(t['processing'] == 'preserved_without_asr_or_alignment' for t in unknown))
        self.assertTrue(all(t['clock_source'] == 'playback_callback_nominal' and
                            t['clock_reason'] == 'playback_rate_or_callback_alignment_unproven' for t in unknown))
        self.assertEqual(sum('Тайминг перевода не подтверждён:' in w for w in report['warnings']), 0)
        self.assertEqual({t['track'] for t in report['coverage']}, set(V.ORIGINALS))
        self.assertEqual(before, {name: (self.folder / name).read_bytes() for name in before})
        self.assertFalse(any(run.glob('*translation.raw.json')))

    def test_translation_known_and_legacy_clocks_keep_previous_path(self):
        self.add_translation('outgoing-translation', clock_status=None)
        self.add_translation('incoming-translation', clock_status='known')
        self.manifest['tracks'][0]['clock_status'] = 'known'
        self.write_manifest(self.manifest)
        self.assertEqual(V.read_manifest(self.folder), self.manifest)
        run, _ = self.run_processor()
        result = json.loads((run / 'transcript.json').read_text())
        self.assertEqual(result['provenance']['unmapped_translation_tracks'], [])
        self.assertEqual(json.loads((run / 'health.json').read_text())['unmapped_translation_tracks'], [])
        self.assertTrue(all(s['track'] in V.ORIGINALS for s in result['segments']))

    def test_unknown_translation_requires_exact_clock_contract(self):
        self.add_translation()
        for key, value in [('clock_status', 'estimated'), ('clock_status', None), ('clock_status', False),
                           ('clock_status', 'known'), ('clock_map', None), ('clock_map', {}),
                           ('clock_map', [{'sample_start': 0}]), ('clock_source', 'render_clock'),
                           ('clock_reason', ''), ('clock_source', None), ('clock_reason', None)]:
            manifest = copy.deepcopy(self.manifest)
            manifest['tracks'][-1][key] = value
            self.write_manifest(manifest)
            with self.subTest(key=key, value=value), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)
        for key in ('clock_map', 'clock_status', 'clock_source', 'clock_reason'):
            manifest = copy.deepcopy(self.manifest)
            del manifest['tracks'][-1][key]
            self.write_manifest(manifest)
            with self.subTest(missing=key), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)

    def test_unknown_translation_still_validates_paths_roles_and_wav(self):
        track = self.add_translation()
        for key, value in [('role', 'peer_original'), ('file', '../outside.wav'), ('file', '/outside.wav'),
                           ('file', 'incoming-original.wav'), ('channels', 2), ('sample_count', 12),
                           ('sample_count', False), ('sample_rate', 0), ('sample_format', 'pcm_float32')]:
            manifest = copy.deepcopy(self.manifest)
            manifest['tracks'][-1][key] = value
            self.write_manifest(manifest)
            with self.subTest(key=key, value=value), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)
        self.write_manifest(self.manifest)
        link = self.folder / 'translation-link.wav'
        link.symlink_to(track['file'])
        manifest = copy.deepcopy(self.manifest)
        manifest['tracks'][-1]['file'] = link.name
        self.write_manifest(manifest)
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)
        self.write_manifest(self.manifest)
        path = self.folder / track['file']
        path.write_bytes(path.read_bytes()[:-20])
        truncated = path.read_bytes()
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)
        self.assertEqual(path.read_bytes(), truncated)

    def test_role_path_format_and_truncated_wav_rejected(self):
        for key, value in [('role', 'peer_original'), ('file', '../outside.wav'), ('file', '/outside.wav'),
                           ('channels', 2), ('sample_count', 12), ('sample_rate', 0)]:
            manifest = copy.deepcopy(self.manifest)
            manifest['tracks'][0][key] = value
            self.write_manifest(manifest)
            with self.subTest(key=key, value=value), self.assertRaises(V.InvalidSession):
                V.read_manifest(self.folder)
        self.write_manifest(self.manifest)
        path = self.folder / self.manifest['tracks'][0]['file']
        path.write_bytes(path.read_bytes()[:-20])
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)

    def test_input_and_output_symlinks_rejected(self):
        original = self.folder / self.manifest['tracks'][0]['file']
        saved = self.folder / 'saved.wav'
        original.rename(saved)
        original.symlink_to(saved.name)
        with self.assertRaises(V.InvalidSession):
            V.read_manifest(self.folder)
        original.unlink()
        saved.rename(original)
        (self.folder / 'processors').symlink_to(self.folder, target_is_directory=True)
        with self.assertRaises(V.InvalidSession):
            self.run_processor()

    def test_missing_track_is_explicit_health_warning(self):
        self.manifest['tracks'] = self.manifest['tracks'][:1]
        self.write_manifest(self.manifest)
        run, _ = self.run_processor()
        health = json.loads((run / 'health.json').read_text())
        self.assertEqual(health['missing_tracks'], ['incoming-original'])

    def test_structural_timing_required(self):
        backend = V.FixtureBackend(self.source)
        backend.fixture['tracks']['outgoing-original']['segments'][0]['start'] = None
        with self.assertRaises(V.InvalidSession):
            self.run_processor(backend)
        self.assertFalse((self.folder / 'transcript.json').exists())

    def test_filter_loops_leak_and_turns_preserve_segment_provenance(self):
        manifest = V.read_manifest(self.folder)
        own = {'segments': [{'start': .25, 'end': .75, 'text': 'Совпадающая чужая реплика'},
                            {'start': .8, 'end': .9, 'text': 'Продолжение следует...'}]}
        peer = {'segments': [{'start': 1.25, 'end': 1.4, 'text': 'Совпадающая чужая реплика'},
                             {'start': 1.4, 'end': 1.5, 'text': 'повтор цикла'},
                             {'start': 1.5, 'end': 1.6, 'text': 'повтор цикла'},
                             {'start': 1.6, 'end': 1.7, 'text': 'повтор цикла'}]}
        segments, _, counts = V.make_segments(manifest, {'outgoing-original': (own, []), 'incoming-original': (peer, [])}, transcribe, '')
        self.assertEqual(counts, {'hallucinations': 1, 'loops': 1, 'leak': 1})
        self.assertTrue(all(s['track'] == 'incoming-original' for s in segments))
        turns = V.make_turns(segments)
        self.assertEqual(len(turns), 1)
        self.assertEqual([identifier for t in turns for identifier in t['segment_ids']], [s['id'] for s in segments])
        self.assertEqual(' '.join(t['text'] for t in turns), ' '.join(s['text'] for s in segments))

    def test_transcript_turn_preserves_cjk_sentence_spacing(self):
        cases = [
            ('設定を保存しました。', '次の画面を開きます。', ''),
            ('準備できた｡', 'つぎへ進もう｡', ''),
            ('可以开始了吗？', '现在开始。', ''),
            ('保存成功！', '现在关闭。', ''),
            ('保存しました。', 'Open the next screen', ' '),
            ('彼は「了解」', 'と続けた。', ''),
            ('彼は『確認済み』', 'と答えた。', ''),
            ('「了解」', 'Next screen', ' '),
            ('“Metaxy”', '字幕を保存。', ' '),
        ]
        for first, second, separator in cases:
            with self.subTest(first=first, second=second):
                fixture = json.loads(self.source.read_bytes())
                fixture['tracks']['outgoing-original']['segments'] = [
                    {'start': .1, 'end': .4, 'text': first},
                    {'start': .5, 'end': .9, 'text': second},
                ]
                fixture['tracks']['incoming-original']['segments'] = []
                self.source.write_text(json.dumps(fixture, ensure_ascii=False), encoding='utf-8')
                self.run_processor()

                result = json.loads((self.folder / 'transcript.json').read_bytes())
                segments = result['segments']
                self.assertEqual([(row['start_ms'], row['end_ms'], row['text_raw'], row['text'])
                                  for row in segments],
                                 [(1100, 1400, first, first), (1500, 1900, second, second)])
                turn, = result['turns']
                self.assertEqual(turn['segment_ids'], [row['id'] for row in segments])
                self.assertEqual((turn['start_ms'], turn['end_ms']), (1100, 1900))
                expected = first + separator + second
                self.assertEqual(turn['text'], expected)
                markdown = (self.folder / 'transcript.md').read_text(encoding='utf-8')
                self.assertIn(f'[00:01–00:02] **Я**: {expected}\n', markdown)
                self.assert_capture_unchanged()

    def test_word_timestamps_project_to_session_clock_without_spanning_capture_gap(self):
        manifest = V.read_manifest(self.folder)
        def recognize(words):
            own = {'segments': [{'start': .7, 'end': 1.3, 'text': 'До после', 'words': words}]}
            segments, _, _ = V.make_segments(manifest, {'outgoing-original': (own, [])}, transcribe, '')
            return segments
        segments = recognize([{'text': 'До', 'start': .7, 'end': .9},
                             {'text': 'после', 'start': 1.1, 'end': 1.3}])
        self.assertEqual([(w['start_ms'], w['end_ms']) for segment in segments for w in segment['words']], [(1700, 1900), (5100, 5300)])
        broken = recognize([{'text': 'До', 'start': .7, 'end': 1.1},
                            {'text': 'после', 'start': 1.1, 'end': 1.3}])
        self.assertTrue(all('words' not in segment for segment in broken))

    def test_processing_option_changes_create_new_revision(self):
        run, _ = self.run_processor()
        changed, _ = self.run_processor(no_repair=True)
        self.assertNotEqual(run, changed)
        result = json.loads((self.folder / 'transcript.json').read_text())
        item = next(s for s in result['segments'] if s['id'] == 'outgoing-original-3')
        self.assertEqual(item['text'], item['text_raw'])

    def test_effective_repair_dictionary_invalidates_cached_revision_without_export(self):
        run, _ = self.run_processor()
        with patch.object(V.pipeline, 'PIPELINE_TERMS', ['SyntheticPrivateTerm']):
            changed, _ = self.run_processor()
        self.assertNotEqual(run, changed)
        result = (self.folder / 'transcript.json').read_text()
        self.assertNotIn('SyntheticPrivateTerm', result)
        self.assertNotIn('local-personalization', result)
        self.assertNotIn('whisper.cpp', json.loads(result)['provenance']['processors'])

    def test_cli_cannot_escape_hq_via_legacy_flags(self):
        for flag in ('--session', '--out-dir'):
            result = self.cli(flag, str(self.folder))
            self.assertEqual(result.returncode, 2)
        self.assertEqual(self.cli('--reprocess').returncode, 2)
        self.assertEqual(self.cli('--voicelab-allow-cloud-notes').returncode, 2)

    def test_capture_mutation_before_commit_rejected(self):
        backend = V.FixtureBackend(self.source)
        original = backend.transcribe
        def changed(path, track, work):
            result = original(path, track, work)
            if track['id'] == 'incoming-original':
                (self.folder / 'manifest.json').write_text(json.dumps({**self.manifest, 'duration_ms': 7000}))
            return result
        backend.transcribe = changed
        with self.assertRaises(V.InvalidSession):
            self.run_processor(backend)
        self.assertFalse((self.folder / 'transcript.json').exists())

    def test_local_backend_uses_existing_whisper_dictionary_and_sherpa(self):
        """Whisper keeps the dictionary; sherpa runs once, in the shared stage only."""
        server = Mock()
        server.transcribe.return_value = {'segments': [{'start': 1.25, 'end': 1.75, 'text': 'Ответ'}]}
        def normalize(src, dst):
            Path(dst).write_bytes(Path(src).read_bytes())
            return dst
        with patch.object(transcribe, 'dictionary', return_value='ExampleTerm'), \
             patch.object(transcribe, 'WhisperServer', return_value=server), \
             patch.object(transcribe, 'to_wav', side_effect=normalize), \
             patch.object(transcribe, 'diarize', side_effect=AssertionError('private diarization')), \
             patch('diarization.Engine.run', return_value=[(0, 2, 'speaker-1')]) as shared:
            backend = V.LocalBackend(transcribe, args())
            result, clusters = backend.transcribe(self.folder / 'incoming-original.wav', self.manifest['tracks'][1], self.folder)
            self.assertEqual(clusters, [])
            self.manifest['source'] = 'capture'
            self.write_manifest(self.manifest)
            run = V.process(self.folder, backend, transcribe, args(), lambda event: None)
            backend.close()
            backend.close()  # Both process() and the CLI own cleanup paths.
        server.wait_ready.assert_called_once()
        self.assertEqual(server.transcribe.call_args.args[2], 'ExampleTerm')
        self.assertEqual(shared.call_count, 1)  # incoming only; never inside Whisper
        self.assertEqual(shared.call_args.args[2], 0)  # auto speaker count
        server.close.assert_called_once()
        document = json.loads((run / 'transcript.json').read_text())
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'complete')
        self.assertIn('diarization:sherpa-onnx', document['provenance']['processors'])
        self.assertFalse((self.folder / 'incoming-original.16k.wav').exists())
        self.hashes = {p.name: V.digest_file(p) for p in self.folder.glob('*.wav')}

    def test_digital_silence_does_not_launch_whisper(self):
        path = self.folder / 'silent.wav'
        with wave.open(str(path), 'wb') as audio:
            audio.setparams((1, 2, 24000, 0, 'NONE', 'not compressed'))
            audio.writeframes(bytes(24000 * 2))
        before = path.read_bytes()
        with patch.object(transcribe, 'WhisperServer') as server:
            backend = V.LocalBackend(transcribe, args())
            self.assertEqual(backend.transcribe(path, self.manifest['tracks'][1], self.folder), ({'segments': []}, []))
            backend.close()
        server.assert_not_called()
        self.assertEqual(path.read_bytes(), before)

    def test_empty_vad_auto_language_crash_recovers_and_next_track_restarts(self):
        failed, healthy = Mock(), Mock()
        failed.transcribe.side_effect = http.client.RemoteDisconnected('synthetic empty VAD')
        failed.proc.returncode = -11
        failed._tail.return_value = 'Final speech segments after filtering: 0\nwhisper_lang_str_full: unknown language id -2'
        healthy.transcribe.return_value = {'segments': [{'start': 0, 'end': 1, 'text': 'Speech'}]}
        with patch.object(transcribe, 'WhisperServer', side_effect=[failed, healthy]) as launch, \
             patch.object(transcribe, 'to_wav'), patch.object(transcribe, 'live_share', return_value=0):
            backend = V.LocalBackend(transcribe, args())
            track = self.manifest['tracks'][1]
            self.assertEqual(backend.transcribe(self.folder / track['file'], track, self.folder), ({'segments': []}, []))
            self.assertIsNone(backend.server)
            response, turns = backend.transcribe(self.folder / track['file'], track, self.folder)
            self.assertEqual(response['segments'], healthy.transcribe.return_value['segments'])
            self.assertEqual(response['engine'], 'whisper.cpp')
            self.assertEqual(turns, [])
            backend.close()
        self.assertEqual(launch.call_count, 2)
        failed.close.assert_called_once()
        self.assert_capture_unchanged()

    def test_unrelated_whisper_crash_remains_an_error(self):
        server = Mock()
        server.transcribe.side_effect = http.client.RemoteDisconnected('synthetic unrelated crash')
        server.proc.returncode = -11
        server._tail.return_value = 'model inference failed'
        with patch.object(transcribe, 'WhisperServer', return_value=server), patch.object(transcribe, 'to_wav'):
            backend = V.LocalBackend(transcribe, args())
            track = self.manifest['tracks'][1]
            with self.assertRaises(http.client.RemoteDisconnected):
                backend.transcribe(self.folder / track['file'], track, self.folder)
            backend.close()
        self.assert_capture_unchanged()

    def test_mixed_import_explicit_speakers_does_not_subtract_self(self):
        import diarization
        self.assertEqual(diarization.requested_clusters(3, separate_self=False), 3)
        self.assertEqual(diarization.requested_clusters(3, separate_self=True), 2)
        self.assertEqual(diarization.requested_clusters(0, separate_self=True), 0)
        self.assertEqual(diarization.requested_clusters(1, separate_self=True), 1)
        engine = Mock(adapter='sherpaONNX', source='sherpa-onnx')
        engine.run.return_value = []
        engine.public.return_value = {}
        mixed = dict(self.manifest['tracks'][1], mixed=True)
        diarization.diarize_track(engine, self.folder / 'incoming-original.wav', mixed, self.folder,
                                  speakers_total=3, separate_self=False)
        self.assertEqual(engine.run.call_args.args[2], 3)
        diarization.diarize_track(engine, self.folder / 'incoming-original.wav', self.manifest['tracks'][1], self.folder,
                                  speakers_total=3, separate_self=True)
        self.assertEqual(engine.run.call_args.args[2], 2)

    def test_atomic_write_error_preserves_existing_file(self):
        path = self.folder / 'transcript.json'
        path.write_bytes(b'old')
        with patch('voicelab.os.replace', side_effect=OSError('synthetic IO failure')):
            with self.assertRaises(OSError):
                V.atomic_bytes(path, b'new')
        self.assertEqual(path.read_bytes(), b'old')
        self.assertEqual(list(self.folder.glob('.transcript.json-*')), [])


if __name__ == '__main__':
    unittest.main()
