"""Shared diarization stage for every STT adapter, on synthetic WAVs (no paid services)."""
import json
import math
import os
from pathlib import Path
import struct
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import wave

import alignment
import diarization
import stt
import transcribe
import voicelab as V

RATE = 16000


def write_wav(path, seconds, speech=None):
    """Sine where `speech` (list of (start, end) seconds) says so, digital silence elsewhere."""
    speech = [(0, seconds)] if speech is None else speech
    frames = bytearray()
    for i in range(int(seconds * RATE)):
        t = i / RATE
        value = int(4000 * math.sin(2 * math.pi * 200 * t)) if any(a <= t < b for a, b in speech) else 0
        frames += struct.pack('<h', value)
    with wave.open(str(path), 'wb') as out:
        out.setnchannels(1); out.setsampwidth(2); out.setframerate(RATE)
        out.writeframes(bytes(frames))


def session(folder, *, incoming=4.0, outgoing=4.0, mixed=False, clock=None, speech=None, own_speech=None):
    tracks = []
    if outgoing:
        write_wav(folder / 'outgoing-original.wav', outgoing, own_speech)
        count = int(outgoing * RATE)
        tracks.append({'id': 'outgoing-original', 'role': 'self_original', 'file': 'outgoing-original.wav',
                       'sample_rate': RATE, 'channels': 1, 'sample_format': 'pcm_s16le', 'sample_count': count,
                       'clock_map': [{'sample_start': 0, 'sample_end': count, 'session_start_ms': 0,
                                      'session_end_ms': outgoing * 1000}]})
    write_wav(folder / 'incoming-original.wav', incoming, speech)
    count = int(incoming * RATE)
    track = {'id': 'incoming-original', 'role': 'peer_original', 'file': 'incoming-original.wav',
             'sample_rate': RATE, 'channels': 1, 'sample_format': 'pcm_s16le', 'sample_count': count,
             'clock_map': clock or [{'sample_start': 0, 'sample_end': count, 'session_start_ms': 0,
                                     'session_end_ms': incoming * 1000}]}
    if mixed:
        track['mixed'] = True
    tracks.append(track)
    duration = max(span['session_end_ms'] for t in tracks for span in t['clock_map'])
    manifest = {'schema_version': 1, 'session_id': 'diarization-stage-session', 'complete': True,
                'recording_failed': False, 'duration_ms': duration, 'source': 'manual_import' if mixed else 'capture',
                'tracks': tracks}
    (folder / 'manifest.json').write_text(json.dumps(manifest))
    return manifest


def args(**overrides):
    value = dict(no_repair=True, keep_echo=True, no_diarize=False, speakers=0, model='ggml-large-v3.bin', language='ru')
    value.update(overrides)
    return SimpleNamespace(**value)


class FakeEngine:
    """Stands in for sherpa-onnx: records calls, returns turns or fails."""
    adapter, source = 'sherpaONNX', 'sherpa-onnx'

    def __init__(self, turns=(), error=None, config='default'):
        self.turns, self.error, self.config, self.calls = list(turns), error, config, []

    def identity(self):
        return {'adapter': self.adapter, 'fake': self.config}

    def public(self):
        return {'adapter': self.adapter, 'source': self.source}

    def run(self, path, work, clusters=0):
        self.calls.append(clusters)
        if self.error:
            raise self.error
        return list(self.turns)


TWO_VOICES = [(0.0, 1.9, 'speaker-1'), (2.0, 4.0, 'speaker-2')]


def fixture_backend(tracks, calls=None):
    """ASR fixture: rows as dicts or (start, end, text) tuples per track."""
    class Backend:
        dictionary = ''
        def identity(self):
            return {'backend': 'fixture', 'tracks': json.dumps(tracks, sort_keys=True, default=str)}
        def transcribe(self, path, track, work):
            if calls is not None:
                calls.append(track['id'])
            rows = tracks.get(track['id'], [{'start': .5, 'end': 1.5, 'text': 'моя реплика'}])
            rows = [r if isinstance(r, dict) else {'start': r[0], 'end': r[1], 'text': r[2]} for r in rows]
            return {'segments': rows}, []
        def close(self):
            pass
    return Backend()


class StageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='diarization-stage-')
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)

    def hashes(self):
        return {p.name: V.digest_file(p) for p in self.folder.glob('*.wav')} | {'manifest': V.digest_file(self.folder / 'manifest.json')}

    def process(self, backend, engine, **options):
        events = []
        run = V.process(self.folder, backend, transcribe, args(**options), events.append, diarizer=engine)
        return json.loads((run / 'transcript.json').read_text()), events, run

    def peers(self, document):
        return [s for s in document['segments'] if s['track'] == 'incoming-original']

    def assert_two_remote_voices(self, document):
        peers = self.peers(document)
        self.assertEqual([s['speaker_id'] for s in peers], ['peer-cluster-1', 'peer-cluster-2'])
        self.assertTrue(all(s['speaker_attribution']['method'] == 'diarization' for s in peers))
        own = [s for s in document['segments'] if s['track'] == 'outgoing-original']
        self.assertTrue(own and all(s['speaker_id'] == 'self' for s in own))
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'complete')
        self.assertEqual(document['provenance']['diarization']['outgoing-original']['status'], 'not_applicable')

    # -- every STT adapter reaches the same independent diarizer --------------

    def test_apple_stt_with_independent_diarizer(self):
        session(self.folder)
        before = self.hashes()
        engine = FakeEngine(TWO_VOICES)
        timed = {'segments': [{'start': .2, 'end': 1.7, 'text': 'первая реплика'}, {'start': 2.2, 'end': 3.8, 'text': 'вторая реплика'}]}
        backend = stt.Backend({'adapter': 'appleSpeech', 'locale': 'ru-RU'})
        with patch.dict(os.environ, METAXY_STT_APP=sys.executable), patch.object(stt, 'run_json', return_value=timed):
            document, events, _ = self.process(backend, engine)
        self.assert_two_remote_voices(document)
        self.assertEqual(engine.calls, [0])
        self.assertIn('stt:appleSpeech', document['provenance']['processors'])
        self.assertIn('diarization:sherpa-onnx', document['provenance']['processors'])
        self.assertIn('diarize:incoming-original', [e['stage'] for e in events])
        self.assertEqual(before, self.hashes())

    def test_api_with_timed_segments_and_independent_diarizer(self):
        session(self.folder)
        engine = FakeEngine(TWO_VOICES)
        config = {'adapter': 'openAITranscription', 'endpoint': 'http://127.0.0.1:9/v1', 'model': 'whisper-1'}
        timed = {'segments': [{'start': .2, 'end': 1.7, 'text': 'one'}, {'start': 2.2, 'end': 3.8, 'text': 'two'}]}
        with patch.object(stt, 'request_api', return_value=timed) as api:
            document, _, _ = self.process(stt.Backend(config), engine)
        self.assert_two_remote_voices(document)
        self.assertEqual(api.call_count, 2)  # one full-track request per original track

    def test_text_only_api_keeps_full_track_text_without_a_second_pass(self):
        session(self.folder)
        engine = FakeEngine(TWO_VOICES)
        config = {'adapter': 'openAITranscription', 'endpoint': 'http://127.0.0.1:9/v1', 'model': 'gpt-4o-transcribe'}
        calls = []
        def recognize(path, config, locale):
            calls.append(stt.audio_info(path)[0])
            return {'text': 'complete text'}
        with patch.object(stt, 'request_api', side_effect=recognize):
            document, _, _ = self.process(stt.Backend(config), engine)
        self.assertEqual(calls, [4, 4])
        self.assertEqual(engine.calls, [0])
        (peer,) = self.peers(document)
        self.assertEqual(peer['text_raw'], 'complete text')
        self.assertEqual(peer['timing_precision'], 'audio-envelope')
        self.assertEqual(peer['speaker_attribution']['reason'], 'coarse_timing')
        self.assertEqual(len(peer['speaker_attribution']['candidates']), 2)
        self.assertEqual(document['provenance']['asr_stage']['incoming-original']['strategy'], 'independent_full_track')

    def test_text_only_command_never_gets_a_second_recognition_pass(self):
        session(self.folder)
        engine = FakeEngine(TWO_VOICES)
        log = self.folder / 'calls.txt'
        script = self.folder / 'stt-command.py'
        script.write_text('import json,sys\nopen(%r,"a").write("x")\nprint(json.dumps({"text":"text only"}))\n' % str(log))
        config = {'adapter': 'command', 'executable': sys.executable, 'arguments': [str(script), '{audio_file}']}
        document, _, _ = self.process(stt.Backend(config), engine)
        self.assertEqual(len(log.read_text()), 2)
        self.assertEqual(self.peers(document)[0]['speaker_attribution']['reason'], 'coarse_timing')
        self.assertEqual(document['provenance']['asr_stage']['incoming-original']['strategy'], 'independent_full_track')

    def test_builtin_whisper_runs_diarization_once_in_the_shared_stage(self):
        session(self.folder)
        engine = FakeEngine(TWO_VOICES)
        server = Mock()
        server.transcribe.return_value = {'segments': [{'start': .2, 'end': 1.7, 'text': 'one'}, {'start': 2.2, 'end': 3.8, 'text': 'two'}]}
        def copy(src, dst):
            Path(dst).write_bytes(Path(src).read_bytes())
        with patch.object(transcribe, 'WhisperServer', return_value=server), patch.object(transcribe, 'to_wav', side_effect=copy), \
             patch.object(transcribe, 'diarize', side_effect=AssertionError('second diarization')):
            backend = stt.Backend({'adapter': 'whisperCLI', 'model': 'ggml-large-v3.bin'}, transcribe, args())
            document, _, _ = self.process(backend, engine)
        self.assertEqual(engine.calls, [0])
        self.assert_two_remote_voices(document)

    def test_stt_labels_are_preserved_but_do_not_replace_independent_diarization(self):
        session(self.folder)
        engine = FakeEngine(TWO_VOICES)
        script = self.folder / 'stt-command.py'
        script.write_text('import json\nprint(json.dumps({"segments":[{"start":0.2,"end":1.7,"text":"a","speaker":"A"},'
                          '{"start":2.2,"end":3.8,"text":"b","speaker":"A"}]}))\n')
        config = {'adapter': 'command', 'executable': sys.executable, 'arguments': [str(script), '{audio_file}']}
        document, _, run = self.process(stt.Backend(config), engine)
        self.assertEqual(engine.calls, [0])
        self.assert_two_remote_voices(document)
        raw = json.loads((run / 'incoming-original.raw.json').read_text())
        self.assertEqual([s['speaker'] for s in raw['segments']], ['A', 'A'])
        self.assertIn('diarization:sherpa-onnx', document['provenance']['processors'])

    def test_api_chunk_offsets_apply_to_words_and_namespace_speaker_labels(self):
        path = self.folder / 'long.wav'
        with wave.open(str(path), 'wb') as out:
            out.setnchannels(1); out.setsampwidth(2); out.setframerate(1000)
            out.writeframes(b'\x01\x00' * 301000)
        responses = iter([
            {'segments': [{'start': 299, 'end': 300, 'text': 'tail', 'speaker': 'A',
                           'words': [{'word': 'tail', 'start': 299.1, 'end': 299.9}]}]},
            {'segments': [{'start': 0, 'end': 1, 'text': 'head', 'speaker': 'A',
                           'words': [{'word': 'head', 'start': .1, 'end': .9}]}]}])
        config = {'adapter': 'openAITranscription', 'endpoint': 'http://127.0.0.1:9/v1', 'model': 'gpt-4o-transcribe-diarize'}
        self.assertEqual(stt.response_format(config), 'diarized_json')
        with patch.object(stt, 'request_api', side_effect=lambda *a: next(responses)):
            result, _ = stt.Backend(config).transcribe(path, {'id': 'incoming-original'}, self.folder)
        second = result['segments'][1]
        self.assertEqual((second['start'], second['end']), (300, 301))
        self.assertEqual((second['words'][0]['start'], second['words'][0]['end']), (300.1, 300.9))
        # The same letter in two requests is not proven to be the same person.
        self.assertEqual([s['speaker'] for s in result['segments']], ['chunk1:A', 'chunk2:A'])

    # -- tracks, counts and timing --------------------------------------------

    def test_separate_own_track_two_remote_voices_and_explicit_count(self):
        session(self.folder)
        backend = fixture_backend({'incoming-original': [(.2, 1.7, 'первый'), (2.2, 3.8, 'второй')]})
        engine = FakeEngine(TWO_VOICES)
        document, _, _ = self.process(backend, engine, speakers=3)
        self.assertEqual(engine.calls, [2])  # three people in total, one on the own track
        self.assert_two_remote_voices(document)
        engine = FakeEngine(TWO_VOICES)
        self.process(backend, engine, speakers=0)
        self.assertEqual(engine.calls, [0])  # automatic count is preserved

    def test_mixed_import_keeps_owner_among_voices_and_does_not_subtract(self):
        session(self.folder, outgoing=0, mixed=True)
        engine = FakeEngine(TWO_VOICES)
        backend = fixture_backend({'incoming-original': [(.2, 1.7, 'а'), (2.2, 3.8, 'б')]})
        document, _, _ = self.process(backend, engine, speakers=2)
        self.assertEqual(engine.calls, [2])
        self.assertEqual([s['speaker_id'] for s in document['segments']], ['voice-1', 'voice-2'])
        self.assertFalse(any(s['id'] == 'self' for s in document['speakers']))
        labels = {s['id']: s['label'] for s in document['speakers']}
        self.assertEqual(labels, {'voice-1': 'Голос 1', 'voice-2': 'Голос 2'})

    def test_voice_change_inside_segment_splits_by_words_or_stays_ambiguous(self):
        session(self.folder)
        words = [{'word': ' первая', 'start': .3, 'end': .9}, {'word': ' часть', 'start': 1.0, 'end': 1.6},
                 {'word': ' вторая', 'start': 2.2, 'end': 2.9}, {'word': ' часть', 'start': 3.0, 'end': 3.6}]
        row = {'start': .2, 'end': 3.8, 'text': 'первая часть вторая часть'}
        backend = fixture_backend({'incoming-original': [dict(row, words=words)]})
        document, _, _ = self.process(backend, FakeEngine(TWO_VOICES))
        peers = self.peers(document)
        self.assertEqual([(s['id'], s['speaker_id'], s['text']) for s in peers],
                         [('incoming-original-1.1', 'peer-cluster-1', 'первая часть'),
                          ('incoming-original-1.2', 'peer-cluster-2', 'вторая часть')])
        self.assertTrue(all(s['timing_precision'] == 'word' and s['split_from'] == 'incoming-original-1' for s in peers))
        backend = fixture_backend({'incoming-original': [row]})
        document, _, _ = self.process(backend, FakeEngine(TWO_VOICES, config='no-words'))
        (piece,) = self.peers(document)
        attribution = piece['speaker_attribution']
        self.assertEqual((piece['speaker_id'], attribution['method'], attribution['reason']),
                         ('peer', 'ambiguous', 'speaker_change_inside_segment'))
        self.assertEqual([c['speaker_id'] for c in attribution['candidates']], ['peer-cluster-2', 'peer-cluster-1'])
        self.assertEqual(attribution['change_points_ms'], [2000.0])

    def test_clock_map_offsets_and_gaps_apply_to_turns_and_change_points(self):
        count = 4 * RATE
        clock = [{'sample_start': 0, 'sample_end': 2 * RATE, 'session_start_ms': 10000, 'session_end_ms': 12000},
                 {'sample_start': 2 * RATE, 'sample_end': count, 'session_start_ms': 20000, 'session_end_ms': 22000}]
        session(self.folder, clock=clock)
        row = {'start': 1.0, 'end': 3.0, 'text': 'через разрыв часов'}
        document, _, _ = self.process(fixture_backend({'incoming-original': [row]}),
                                      FakeEngine([(0, 1.5, 'speaker-1'), (2.5, 4, 'speaker-2')]))
        (piece,) = self.peers(document)
        self.assertEqual([(s['start_ms'], s['end_ms']) for s in piece['timing_spans']], [(11000, 12000), (20000, 21000)])
        self.assertEqual(piece['speaker_attribution']['change_points_ms'], [20500.0])

    def test_incoming_branches_start_independently_on_identical_original_audio(self):
        session(self.folder)
        gate = threading.Barrier(2, timeout=5)
        original = (self.folder / 'incoming-original.wav').resolve()
        expected_hash = V.digest_file(original)
        seen = []
        backend = fixture_backend({'incoming-original': [(.2, 1.7, 'a'), (2.2, 3.8, 'b')]})
        recognize = backend.transcribe
        def transcribe_track(path, track, work):
            if track['id'] == 'incoming-original':
                seen.append(('asr', path, V.digest_file(path)))
                gate.wait()
            return recognize(path, track, work)
        backend.transcribe = transcribe_track
        class Engine(FakeEngine):
            def run(self, path, work, clusters=0):
                seen.append(('diarization', path, V.digest_file(path)))
                gate.wait()
                return super().run(path, work, clusters)
        document, _, _ = self.process(backend, Engine(TWO_VOICES))
        self.assertEqual({stage for stage, _, _ in seen}, {'asr', 'diarization'})
        self.assertTrue(all(path == original and digest == expected_hash for _, path, digest in seen))
        self.assert_two_remote_voices(document)

    # -- honest statuses -------------------------------------------------------

    def test_silence_short_speech_overlap_missing_models_and_failure(self):
        session(self.folder, speech=[])
        engine = FakeEngine(TWO_VOICES)
        document, _, _ = self.process(fixture_backend({'incoming-original': []}), engine)
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'silent')
        self.assertEqual(engine.calls, [])

        # One second of speech in a 20 s track (5% < the old 15% gate) is still diarized.
        session(self.folder, incoming=20, speech=[(10, 11)])
        engine = FakeEngine([(10, 11, 'speaker-1')])
        document, _, _ = self.process(fixture_backend({'incoming-original': [(10.0, 11.0, 'да')]}), engine)
        self.assertEqual(engine.calls, [0])
        self.assertEqual(self.peers(document)[0]['speaker_id'], 'peer')  # one voice on a peer track
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'complete')

        session(self.folder)
        overlap = [(0, 3, 'speaker-1'), (1, 4, 'speaker-2')]
        document, _, _ = self.process(fixture_backend({'incoming-original': [(.5, 3.5, 'одновременно')]}), FakeEngine(overlap))
        (piece,) = self.peers(document)
        self.assertEqual((piece['speaker_id'], piece['speaker_attribution']['reason']), ('peer', 'overlap'))
        self.assertEqual(len(piece['speaker_attribution']['candidates']), 2)

        for error, status in ((diarization.ModelsMissing('нет моделей'), 'models_missing'),
                              (diarization.DiarizationError('код 1'), 'failed')):
            with self.subTest(status=status):
                document, _, run = self.process(fixture_backend({'incoming-original': [(.5, 1.5, 'текст')]}),
                                                FakeEngine(error=error, config=status))
                result = document['provenance']['diarization']['incoming-original']
                self.assertEqual(result['status'], status)
                self.assertEqual(self.peers(document)[0]['speaker_id'], 'peer')  # track role, not a fake cluster
                self.assertEqual(self.peers(document)[0]['speaker_attribution']['diarization_status'], status)
                self.assertNotIn('diarization:sherpa-onnx', document['provenance']['processors'])
                health = json.loads((run / 'health.json').read_text())
                self.assertTrue(any('не разделены' in w for w in health['warnings']))

    def test_retry_after_failure_reruns_only_diarization_and_settings_invalidate_cache(self):
        session(self.folder)
        transcribe_calls = []
        backend = fixture_backend({'incoming-original': [(.2, 1.7, 'а'), (2.2, 3.8, 'б')]}, calls=transcribe_calls)
        _, _, first = self.process(backend, FakeEngine(error=diarization.ModelsMissing('нет'), config='v1'))
        self.assertEqual(len(transcribe_calls), 2)
        engine = FakeEngine(TWO_VOICES, config='v1')
        fixed, events, second = self.process(backend, engine)
        self.assertEqual(engine.calls, [0])                 # failure was not cached
        self.assertEqual(len(transcribe_calls), 2)          # ASR reused
        self.assertNotEqual(first, second)                  # new transcript revision
        self.assert_two_remote_voices(fixed)
        engine = FakeEngine(error=AssertionError('cached'), config='v1')
        _, events, third = self.process(backend, engine)
        self.assertEqual((third, events[-1]['stage']), (second, 'cached'))
        changed = FakeEngine(TWO_VOICES, config='v2')       # e.g. another threshold or model
        _, _, fourth = self.process(backend, changed)
        self.assertEqual(changed.calls, [0])
        self.assertNotEqual(fourth, second)
        counted = FakeEngine(TWO_VOICES, config='v2')
        self.process(backend, counted, speakers=3)
        self.assertEqual(counted.calls, [2])                # speaker count is part of the key
        self.assertEqual(len(transcribe_calls), 2)

    def test_broken_configuration_and_disabled_are_explicit(self):
        session(self.folder)
        with patch.dict(os.environ, METAXY_DIARIZATION_CONFIG='{"adapter":"magic"}'):
            run = V.process(self.folder, fixture_backend({'incoming-original': [(.5, 1.5, 'а')]}), transcribe, args(), lambda e: None)
        document = json.loads((run / 'transcript.json').read_text())
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'failed')
        with patch.dict(os.environ, METAXY_DIARIZATION_CONFIG='{"adapter":"disabled"}'):
            run = V.process(self.folder, fixture_backend({'incoming-original': [(.5, 1.5, 'а')]}), transcribe, args(), lambda e: None)
        document = json.loads((run / 'transcript.json').read_text())
        self.assertEqual(document['provenance']['diarization']['incoming-original']['status'], 'disabled')

    def test_command_diarizer_contract_and_real_engine_error_paths(self):
        session(self.folder)
        script = self.folder / 'dia.py'
        script.write_text('import json,sys\njson.dump({"segments":[{"start":0,"end":1.9,"speaker":"x"},'
                          '{"start":2,"end":4,"speaker":"y"}]},open(sys.argv[2],"w"))\n')
        legacy = SimpleNamespace(SEG_MODEL='/missing/seg.onnx', EMB_MODEL='/missing/emb.onnx', DIARIZE='/missing/diarize',
                                 to_wav=lambda src, dst: Path(dst).write_bytes(Path(src).read_bytes()))
        engine = diarization.Engine(legacy, {'adapter': 'command', 'executable': sys.executable,
                                             'arguments': [str(script), '{audio_file}', '{output_file}']})
        track = {'id': 'incoming-original'}
        result = diarization.diarize_track(engine, self.folder / 'incoming-original.wav', track, self.folder)
        self.assertEqual((result['status'], result['speakers_found']), ('complete', 2))
        self.assertEqual(list(self.folder.glob('diarization-*')), [])  # disposable copies removed
        missing = diarization.Engine(legacy, {'adapter': 'sherpaONNX'})
        self.assertEqual(diarization.diarize_track(missing, self.folder / 'incoming-original.wav', track, self.folder)['status'],
                         'models_missing')
        script.write_text('import sys\nsys.exit(3)\n')
        self.assertEqual(diarization.diarize_track(engine, self.folder / 'incoming-original.wav', track, self.folder)['status'], 'failed')
        script.write_text('import json,sys\njson.dump({"segments":[{"start":3,"end":99,"speaker":"x"}]},open(sys.argv[2],"w"))\n')
        self.assertEqual(diarization.diarize_track(engine, self.folder / 'incoming-original.wav', track, self.folder)['status'], 'failed')


class AlignmentTests(unittest.TestCase):
    def test_word_timings_outside_segment_never_escape_capture(self):
        # Actual Whisper regression: words at 42..44 s on a 39.42..41.45 s
        # segment from a 43.8 s capture. Use the segment's proven bounds.
        row = {'start': 39.42, 'end': 41.45, 'text': 'one two', 'words': [
            {'word': 'one', 'start': 42.03, 'end': 42.68},
            {'word': 'two', 'start': 43.36, 'end': 44.0}]}
        self.assertIsNone(alignment.words_of(row))
        pieces = alignment.attribute(row, [(39.42, 40.4, 'a'), (40.4, 43.8, 'b')])
        self.assertEqual(len(pieces), 1)
        self.assertEqual((pieces[0]['start'], pieces[0]['end']), (39.42, 41.45))
        self.assertEqual(pieces[0]['attribution']['method'], 'ambiguous')

    def test_overlapping_word_does_not_borrow_neighbouring_voice(self):
        row = {'start': 0, 'end': 3, 'text': 'Привет да продолжай', 'words': [
            {'word': 'Привет', 'start': .1, 'end': .8},
            {'word': 'да', 'start': .94, 'end': 1.06},
            {'word': 'продолжай', 'start': 1.2, 'end': 2.8}]}
        pieces = alignment.attribute(row, [(0, 1.1, 'a'), (.9, 3, 'b')])
        self.assertEqual(len(pieces), 1)
        self.assertIsNone(pieces[0]['label'])
        self.assertEqual(pieces[0]['attribution']['method'], 'ambiguous')
        self.assertEqual({c['label'] for c in pieces[0]['attribution']['candidates']}, {'a', 'b'})

    def test_dominant_minor_overlap_and_coarse(self):
        row = {'start': 0, 'end': 4, 'text': 'x'}
        self.assertEqual(alignment.attribute(row, [(0, 3.8, 'a'), (3.8, 4, 'b')])[0]['label'], 'a')
        self.assertEqual(alignment.attribute(row, [(0, 4, 'a'), (0.5, 3, 'b')])[0]['attribution']['reason'], 'overlap')
        coarse = alignment.attribute(row, [(0, 3.2, 'a'), (3.2, 4, 'b')], precision='audio-envelope')
        self.assertEqual(coarse[0]['attribution']['reason'], 'coarse_timing')
        self.assertIsNone(coarse[0]['label'])

    def test_word_split_requires_matching_words(self):
        row = {'start': 0, 'end': 4, 'text': 'one two', 'words': [{'word': 'one', 'start': .1, 'end': 1}, {'word': 'three', 'start': 2.5, 'end': 3}]}
        pieces = alignment.attribute(row, [(0, 2, 'a'), (2, 4, 'b')])
        self.assertEqual(pieces[0]['attribution']['reason'], 'speaker_change_inside_segment')

    def test_equal_coverage_does_not_assign_a_speaker(self):
        balanced = {'start': 0, 'end': 4, 'text': 'we agree now', 'words': [
            {'word': 'we', 'start': .25, 'end': .75},
            {'word': ' agree', 'start': 1.75, 'end': 2.25},
            {'word': ' now', 'start': 3, 'end': 3.5}]}
        decimal = dict(balanced, words=[
            balanced['words'][0], {'word': ' agree', 'start': 1.7, 'end': 2.3}, balanced['words'][2]])
        short = {'start': 1.75, 'end': 2.25, 'text': 'agree', 'words': [balanced['words'][1]]}
        dominant = dict(balanced, words=[
            balanced['words'][0], {'word': ' agree', 'start': 3.625, 'end': 3.875},
            {'word': ' now', 'start': 3.9, 'end': 3.99}])
        for first, second in [('a', 'b'), ('z', 'a')]:
            for name, row, boundary in [
                ('exact', balanced, 2), ('decimal', decimal, 2), ('single word', short, 2),
                ('no words', dict(short, words=[]), 2), ('dominant voice', dominant, 3.75),
            ]:
                with self.subTest(case=name, first=first, second=second):
                    pieces = alignment.attribute(row, [(0, boundary, first), (boundary, 4, second)])
                    self.assertEqual(len(pieces), 1)
                    piece = pieces[0]
                    self.assertEqual((piece['start'], piece['end'], piece['text']),
                                     (row['start'], row['end'], row['text']))
                    self.assertIsNone(piece['label'])
                    self.assertEqual(piece['attribution']['method'], 'ambiguous')
                    self.assertEqual(piece['attribution']['reason'], 'speaker_change_inside_segment')
                    self.assertEqual({candidate['label'] for candidate in piece['attribution']['candidates']},
                                     {first, second})
                    self.assertEqual(piece['attribution']['change_points'], [boundary])

            with self.subTest(case='unique winner', first=first, second=second):
                pieces = alignment.attribute(balanced, [(0, 1.875, first), (1.875, 4, second)])
                self.assertEqual([(piece['label'], piece['text']) for piece in pieces],
                                 [(first, 'we'), (second, 'agree now')])

    def test_word_timing_preserves_short_second_voice_inside_dominant_segment(self):
        row = {'start': 0, 'end': 4, 'text': 'one two', 'words': [
            {'word': 'one', 'start': .1, 'end': 3.5}, {'word': 'two', 'start': 3.65, 'end': 3.95}]}
        pieces = alignment.attribute(row, [(0, 3.6, 'a'), (3.6, 4, 'b')])
        self.assertEqual([p['label'] for p in pieces], ['a', 'b'])
        self.assertEqual([p['text'] for p in pieces], ['one', 'two'])

    def test_uncertainty_is_bounded_evidence(self):
        row = {'start': 0, 'end': 20, 'avg_logprob': -1.4, 'words': [{'word': 'w%d' % i, 'start': i, 'end': i + .5, 'probability': .1} for i in range(20)]}
        value = alignment.asr_uncertainty(row)
        self.assertEqual(value['avg_logprob'], -1.4)
        self.assertEqual(len(value['low_confidence_words']), alignment.MAX_FLAGGED_WORDS)


if __name__ == '__main__':
    unittest.main()
