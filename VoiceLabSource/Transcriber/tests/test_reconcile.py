"""Joint LLM review of disputed speakers and words, via a synthetic local CLI."""
import asyncio
import copy
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import builtin_processors as B
import reconcile
import transcribe
import voicelab as V
from tests.test_diarization_stage import FakeEngine, args, fixture_backend, session

TURNS = [(0.0, 1.9, 'speaker-1'), (2.0, 4.0, 'speaker-2'), (4.5, 6.0, 'speaker-1'),
         (6.5, 8.0, 'speaker-1'), (6.5, 8.0, 'speaker-2')]
ROWS = [(0.2, 1.0, 'привет'), (1.2, 3.0, 'да я начну'), (4.6, 5.9, 'нормально'), (6.6, 7.9, 'одновременно говорим')]
FAKE_CLI = r'''import json,sys,time
p=sys.stdin.read(); e=json.loads(p.split("INPUT_JSON:\n",1)[1])
log, answers = LOG, ANSWERS
if e.get("task") == "reconcile_speakers_and_disputed_words":
    open(log, "a").write("reconcile\n")
    text = open(answers).read()
    if text == "SLEEP":
        time.sleep(30)
    print(text)
elif e["dependency_outputs"]:
    open(log, "a").write("review\n")
    print(json.dumps({"markdown": "# Разбор\n" + e["dependency_outputs"]["clean"]["clean.json"]["segments"][0]["text"]}, ensure_ascii=False))
else:
    open(log, "a").write("clean\n")
    print(json.dumps({"segments": [{"id": s["id"], "text": s["text"] + "."} for s in e["transcript"]["segments"]]}, ensure_ascii=False))
'''


def reconcile_sha(results):
    return hashlib.sha256(results['reconcile'].outputs['reconcile.json'].read_bytes()).hexdigest()


class ReconcileTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='reconcile-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.folder = self.root / 'session'; self.folder.mkdir()
        session(self.folder, incoming=8.0)
        own = {'start': .5, 'end': 1.5, 'text': 'моя рейлика', 'avg_logprob': -1.6}
        V.process(self.folder, fixture_backend({'incoming-original': ROWS, 'outgoing-original': [own]}), transcribe,
                  args(), lambda e: None, diarizer=FakeEngine(TURNS))
        self.raw = (self.folder / 'transcript.json').read_bytes()
        self.transcript = json.loads(self.raw)
        self.log, self.answers = self.root / 'calls.log', self.root / 'answers.json'
        self.log.write_text('')
        script = FAKE_CLI.replace('LOG, ANSWERS', repr(str(self.log)) + ', ' + repr(str(self.answers)))
        self.config = self.root / 'processors.json'
        self.config.write_text(json.dumps({'schema_version': 1, 'default_backend': 'cli', 'processors': [], 'backends': {
            'cli': {'type': 'subscription', 'provider': 'synthetic-cli', 'model': 'synthetic', 'timeout_seconds': 2,
                    'command': [sys.executable, '-c', script]}}}))

    def segment(self, ident):
        return next(s for s in self.transcript['segments'] if s['id'] == ident)

    def answer(self, decisions):
        self.answers.write_text(decisions if isinstance(decisions, str) else json.dumps({'decisions': decisions}, ensure_ascii=False))

    def chain(self, reconcile_llm=True):
        with patch.dict(os.environ, {'METAXY_RECONCILE': '1' if reconcile_llm else '0'}):
            results = asyncio.run(B.run_chain(self.folder, config_path=self.config, session_id=self.transcript['session_id'],
                                              run_id='synthetic', emit=lambda e: None))
        self.assertEqual((self.folder / 'transcript.json').read_bytes(), self.raw)  # raw never changes
        return {r.processor_id: r for r in results}

    def calls(self):
        return self.log.read_text().split()

    def good(self):
        return [
            {'segment_id': 'outgoing-original-1', 'action': 'set', 'text': 'моя реплика',
             'basis': ['asr_uncertainty', 'dialogue_context'], 'reason': 'Опечатка распознавания.'},
            {'segment_id': 'incoming-original-2', 'action': 'split', 'basis': ['turn_taking'],
             'reason': 'Ответ на приветствие начинается со второй фразы.',
             'parts': [{'speaker_id': 'peer-cluster-1', 'text': 'да'}, {'speaker_id': 'peer-cluster-2', 'text': 'я начну'}]},
            {'segment_id': 'incoming-original-4', 'action': 'set', 'speaker_id': 'peer-cluster-2',
             'basis': ['dialogue_context'], 'reason': 'Продолжает свою предыдущую мысль.'}]

    def test_fixture_marks_only_disputed_passages(self):
        disputed = [s['id'] for s in self.transcript['segments'] if reconcile.disputed(s)]
        self.assertEqual(disputed, ['outgoing-original-1', 'incoming-original-2', 'incoming-original-4'])
        self.assertEqual(self.segment('incoming-original-2')['speaker_attribution']['reason'], 'speaker_change_inside_segment')
        self.assertEqual(self.segment('incoming-original-4')['speaker_attribution']['reason'], 'overlap')
        self.assertEqual(reconcile.allowed_speakers(self.segment('outgoing-original-1'), self.transcript), ['self'])
        self.assertNotIn('self', reconcile.allowed_speakers(self.segment('incoming-original-4'), self.transcript))

    def test_invalid_basis_retry_names_the_allowed_values(self):
        payload, items = next(reconcile.batches(self.transcript))
        self.assertEqual(payload['allowed_basis'], list(reconcile.BASIS))
        bad = self.good()
        bad[0]['basis'] = ['coarse_timing']
        with self.assertRaisesRegex(ValueError, 'diarization_candidates; speaker_question'):
            reconcile.validate_decisions({'decisions': bad},
                [dict(s, _allowed=reconcile.allowed_speakers(s, self.transcript)) for s in items])

    def test_valid_joint_correction_flows_to_clean_review_and_exports(self):
        self.answer(self.good())
        results = self.chain()
        self.assertEqual({k: r.status for k, r in results.items()}, {'reconcile': 'complete', 'clean': 'complete', 'review': 'complete'})
        derived = json.loads(results['reconcile'].outputs['reconcile.json'].read_text())
        self.assertEqual(derived['llm']['status'], 'complete')
        self.assertEqual(derived['llm']['acoustic_evidence'], 'not_available')
        pieces = [s for s in derived['segments'] if s.get('split_from') == 'incoming-original-2']
        self.assertEqual([(s['id'], s['speaker_id'], s['start_ms'], s['end_ms']) for s in pieces],
                         [('incoming-original-2~1', 'peer-cluster-1', 1200, 2000.0), ('incoming-original-2~2', 'peer-cluster-2', 2000.0, 3000)])
        self.assertTrue(all(s['source_ids'] == ['incoming-original-2'] and s['timing_precision'] == 'diarization-boundary' for s in pieces))
        overlap = next(s for s in derived['segments'] if s['id'] == 'incoming-original-4')
        self.assertEqual((overlap['speaker_id'], overlap['speaker_attribution']['method']), ('peer-cluster-2', 'llm_reconciled'))
        own = next(s for s in derived['segments'] if s['id'] == 'outgoing-original-1')
        self.assertEqual((own['speaker_id'], own['text'], own['text_raw']), ('self', 'моя реплика', 'моя рейлика'))
        self.assertEqual(len(derived['edits']), 3)
        status = json.loads((results['clean'].run_dir / 'status.json').read_text())
        self.assertEqual(status['base']['sha256'], reconcile_sha(results))
        clean = json.loads(results['clean'].outputs['clean.json'].read_text())
        self.assertEqual([s['speaker_id'] for s in clean['segments']], [s['speaker_id'] for s in derived['segments']])
        exported = (self.folder / 'Материалы' / 'Транскрипт.md').read_text()
        self.assertIn('правок 3, не решено 0', exported)
        self.assertNotIn('(?)**', exported)
        self.assertNotIn('«(?)»', exported)
        self.assertIn('Собеседник 2**: я начну.', exported)
        # The raw version keeps the original evidence for audit.
        self.assertEqual(self.segment('incoming-original-4')['speaker_attribution']['method'], 'ambiguous')

    def test_invalid_answers_are_rejected_and_clean_uses_raw(self):
        bad = {
            'invented id': lambda d: d[:2] + [dict(d[2], segment_id='incoming-original-99')],
            'missing decision': lambda d: d[:2],
            'owner track reassigned': lambda d: [dict(d[0], speaker_id='peer')] + d[1:],
            'self for call audio': lambda d: d[:2] + [dict(d[2], speaker_id='self')],
            'split changes words': lambda d: [d[0], dict(d[1], parts=[{'speaker_id': 'peer-cluster-1', 'text': 'да'},
                                                                        {'speaker_id': 'peer-cluster-2', 'text': 'я закончу'}]), d[2]],
            'boundary change': lambda d: d[:2] + [dict(d[2], start_ms=1)],
            'acoustic claim': lambda d: d[:2] + [dict(d[2], basis=['voice_timbre'])],
            'repeated id': lambda d: d + [d[2]],
        }
        for name, change in bad.items():
            with self.subTest(name):
                self.answer(change(copy.deepcopy(self.good())))
                results = self.chain()
                self.assertEqual(results['reconcile'].status, 'error')
                self.assertEqual(results['reconcile'].error['code'], 'invalid_output')
                self.assertEqual(results['clean'].status, 'complete')
                status = json.loads((results['clean'].run_dir / 'status.json').read_text())
                self.assertEqual((status['base']['status'], status['base']['fallback']), ('unavailable', 'transcript'))
                exported = (self.folder / 'Материалы' / 'Транскрипт.md').read_text()
                self.assertIn('Сверка спорных мест не завершена', exported)
                self.assertIn('(?)**', exported)
        for text in ('not json', '{"decisions": "none"}', '```json\n{"decisions": []}\n```'):
            with self.subTest(text):
                self.answer(text)
                self.assertEqual(self.chain()['reconcile'].status, 'error')

    def test_timeout_keeps_usable_result_and_retry_upgrades_clean(self):
        self.answer('SLEEP')
        results = self.chain()
        self.assertEqual((results['reconcile'].status, results['reconcile'].error['code']), ('error', 'timeout'))
        self.assertEqual(results['reconcile'].error['attempts'], 2)
        self.assertEqual((results['clean'].status, results['review'].status), ('complete', 'complete'))
        first_clean = results['clean'].run_id
        self.log.write_text('')
        self.answer(self.good())
        results = self.chain()
        self.assertEqual(results['reconcile'].status, 'complete')
        self.assertNotEqual(results['clean'].run_id, first_clean)  # now derived from the reconciled version
        self.assertEqual(self.calls(), ['reconcile', 'clean', 'review'])
        self.log.write_text('')
        cached = self.chain()
        self.assertTrue(all(r.cached for r in cached.values()))
        self.assertEqual(self.calls(), [])  # no repeated expensive calls

    def test_disabled_setting_and_no_backend_are_explicit(self):
        self.answer(self.good())
        results = self.chain(reconcile_llm=False)
        derived = json.loads(results['reconcile'].outputs['reconcile.json'].read_text())
        self.assertEqual(derived['llm']['status'], 'disabled')
        self.assertEqual(derived['unresolved'], ['outgoing-original-1', 'incoming-original-2', 'incoming-original-4'])
        self.assertNotIn('reconcile', self.calls())
        enabled = self.chain()
        self.assertNotEqual(enabled['reconcile'].run_id, results['reconcile'].run_id)  # setting is part of the job id
        self.config.write_text(json.dumps({'schema_version': 1, 'processors': [], 'backends': {}}))
        results = self.chain()
        self.assertEqual((results['reconcile'].status, results['reconcile'].error['code']), ('error', 'backend_not_configured'))

    def test_output_validator_rejects_tampering(self):
        derived = reconcile.apply(self.transcript, {}, llm={'status': 'disabled'})
        reconcile.validate_output(derived, self.transcript)
        for change in (lambda d: d['segments'][0].update(start_ms=-5),
                       lambda d: d['segments'].pop(),
                       lambda d: d['segments'][0].update(source_ids=['unknown']),
                       lambda d: d['segments'][0].update(text_raw='changed'),
                       lambda d: next(s for s in d['segments'] if s['track'] == 'outgoing-original').update(speaker_id='peer')):
            tampered = copy.deepcopy(derived)
            change(tampered)
            with self.assertRaises(ValueError):
                reconcile.validate_output(tampered, self.transcript)


if __name__ == '__main__':
    unittest.main()
