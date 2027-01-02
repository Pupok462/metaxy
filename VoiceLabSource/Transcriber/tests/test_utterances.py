import copy
import unittest
from utterances import split, quality, group_turns, format_turn
from voicelab import make_turns


class UtteranceTests(unittest.TestCase):
    def row(self, starts):
        words = [dict(text='слово'+str(i), start_ms=t, end_ms=t+300) for i,t in enumerate(starts)]
        end=words[-1]['end_ms']
        return dict(id='own-1', speaker_id='self', track='outgoing-original', start_ms=0, end_ms=end,
                    text_raw=' '.join(w['text'] for w in words), text=' '.join(w['text'] for w in words), words=words,
                    timing_spans=[dict(start_ms=0,end_ms=end,sample_start=0,sample_end=end*24)],
                    speaker_attribution={'method':'track_role'})

    def test_long_speech_preserves_words_ids_and_measured_samples(self):
        source=self.row(range(0,60000,400)); result=split(source)
        self.assertGreater(len(result),4)
        self.assertEqual([w for r in result for w in r['words']],source['words'])
        self.assertEqual(len({r['id'] for r in result}),len(result))
        for r in result:
            self.assertLessEqual(r['end_ms']-r['start_ms'],12000)
            self.assertEqual(r['timing_spans'][0]['sample_start'],r['start_ms']*24)
            self.assertEqual(r['utterance_parent'],source['id'])
        self.assertEqual([i for turn in make_turns(result) for i in turn['segment_ids']],
                         [row['id'] for row in result])

    def test_pause_and_capture_gap_do_not_collapse(self):
        row=self.row([0,400,5000,5400]); row['timing_spans']=[
            dict(start_ms=0,end_ms=700,sample_start=0,sample_end=16800),
            dict(start_ms=5000,end_ms=5700,sample_start=16800,sample_end=33600)]
        result=split(row)
        self.assertEqual([(r['start_ms'],r['end_ms']) for r in result],[(0,700),(5000,5700)])
        self.assertEqual(result[1]['timing_spans'][0]['sample_start'],16800)

    def test_split_preserves_source_spacing_and_word_clocks(self):
        cases = [
            (('字幕同步。', '测试成功。'),
             (list('字幕同步。'), list('测试成功。'))),
            (('音声Hello world を再生。', '字幕を表示。'),
             (['音', '声', 'Hello', ' world', ' を', '再', '生', '。'],
              [' 字', '幕', 'を', '表', '示', '。'])),
            (('음성 재생.', '자막 표시.'),
             (['음', '성', ' 재', '생', '.'], [' 자', '막', ' 표', '시', '.'])),
        ]
        for expected_texts, tokens_by_group in cases:
            with self.subTest(text=expected_texts[0]):
                word_groups = [
                    [dict(text=token, start_ms=offset + index * 200,
                          end_ms=offset + index * 200 + 150)
                     for index, token in enumerate(tokens)]
                    for offset, tokens in zip((100, 3100), tokens_by_group)
                ]
                words = [word for group in word_groups for word in group]
                source_text = ''.join(word['text'] for word in words)
                source = dict(id='own-1', start_ms=0, end_ms=5000, words=words,
                              text_raw=source_text, text=source_text)
                before = copy.deepcopy(source)

                result = split(source)

                self.assertEqual(source, before)
                self.assertEqual([row['text_raw'] for row in result], list(expected_texts))
                self.assertEqual([row['text'] for row in result], list(expected_texts))
                for row, group in zip(result, word_groups):
                    expected_words = [dict(word, text=word['text'].lstrip(' '))
                                      for word in group[:-1]]
                    expected_words[-1]['text'] += group[-1]['text']
                    self.assertEqual(row['words'], expected_words)
                    self.assertEqual((row['start_ms'], row['end_ms']),
                                     (expected_words[0]['start_ms'], expected_words[-1]['end_ms']))

    def test_no_invented_timing_when_words_missing_or_wrong(self):
        row=self.row([0,30000]);row.pop('words')
        self.assertEqual(split(row),[row])
        row['words']=[dict(text='другой текст',start_ms=0,end_ms=300)]
        self.assertEqual(split(row),[row])

    def test_overlap_of_tracks_kept(self):
        own=self.row([0,400]); peer=dict(own,id='peer-1',speaker_id='peer',track='incoming-original')
        self.assertEqual(len(make_turns([own,peer])),2)

    def test_quality_is_not_text_accuracy_claim(self):
        row=self.row([0,400]); report=dict(warnings=[],missing_tracks=[],coverage=[])
        self.assertEqual(quality([row],report)['status'],'ready')
        row.pop('words');self.assertEqual(quality([row],report)['status'],'with_issues')
        self.assertEqual(quality([],report)['status'],'incomplete')

    def test_import_does_not_claim_microphone_roles(self):
        result = quality([self.row([0, 400])], dict(warnings=[], coverage=[]), capture_tracks=False)
        self.assertEqual(result['speaker_scope'], 'imported_audio')
        self.assertNotIn('Входящая дорожка', result['note'])


class TurnTests(unittest.TestCase):
    def row(self, identifier, start, end, text, speaker='self', **extra):
        return dict(id=identifier, start_ms=start, end_ms=end, speaker_id=speaker,
                    track=speaker + '-original', text=text, text_raw=text, **extra)

    def test_join_short_pauses_without_changing_source_or_losing_words(self):
        rows = [self.row('a', 125, 1000, 'Начали.'),
                self.row('b', 2200, 3500, 'Продолжаем.',
                         words=[dict(text='Продолжаем.', start_ms=2200, end_ms=3500)])]
        before = copy.deepcopy(rows)
        self.assertEqual(group_turns(rows), [dict(start_ms=125, end_ms=3500, speaker_id='self',
                                                text='Начали. Продолжаем.', segment_ids=['a', 'b'])])
        self.assertEqual(rows, before)

    def test_join_supplementary_han_after_corner_quote(self):
        rows = [self.row('a', 0, 1000, '「はい」'),
                self.row('b', 1100, 2000, '𠮷'),
                self.row('c', 2100, 3000, '田です。')]
        turn, = group_turns(rows)
        self.assertEqual(turn['text'], '「はい」𠮷田です。')
        self.assertEqual(turn['segment_ids'], ['a', 'b', 'c'])

    def test_turn_attaches_leading_cjk_sentence_stops(self):
        for first, second, separator in (
            ("会议推迟了", "！请大家周五再来。", ""),
            ("姓は葛\U000e0100", "？読みを教えてください。", ""),
            ("必要なのはPDF", "。", ""),
            ("Meeting", "starts now.", " "),
        ):
            with self.subTest(first=first, second=second):
                rows = [self.row("a", 100, 1000, first), self.row("b", 1100, 1800, second)]
                self.assertEqual(group_turns(rows), [
                    dict(start_ms=100, end_ms=1800, speaker_id="self",
                         text=first + separator + second, segment_ids=["a", "b"]),
                ])

    def test_join_turn_fragments_after_han_variation_selectors(self):
        for first, second, separator in (
            ('葛', '飾です', ''),
            ('葛\ufe00', '飾です', ''),
            ('葛\U000e0100', '飾です', ''),
            ('𠮷\U000e0100', '田です', ''),
            ('☕\ufe0f', 'です', ' '),
            ('葛\U000e0100', 'Metaxy', ' '),
            ('\U000e0100', '飾です', ' '),
        ):
            with self.subTest(first=ascii(first), second=second):
                turn, = group_turns([self.row('a', 100, 1000, first),
                                     self.row('b', 1000, 1800, second)])
                self.assertEqual(turn['text'], first + separator + second)
                self.assertEqual((turn['start_ms'], turn['end_ms']), (100, 1800))
                self.assertEqual(turn['segment_ids'], ['a', 'b'])

    def test_brief_interruption_keeps_both_turn_boundaries_and_overlap(self):
        rows = [self.row('a', 100, 2000, 'Предложение.'),
                self.row('b', 1800, 2100, 'Нет.', 'peer'),
                self.row('c', 2000, 2600, 'Уточнение.')]
        turns = group_turns(rows)
        self.assertEqual([t['text'] for t in turns], ['Предложение.', 'Нет.', 'Уточнение.'])
        self.assertEqual([(t['start_ms'], t['end_ms']) for t in turns], [(100, 2000), (1800, 2100), (2000, 2600)])

    def test_long_pause_and_monologue_length_start_new_paragraphs(self):
        rows = [self.row('a', 0, 20000, 'Первое.'), self.row('b', 20000, 45000, 'Второе.'),
                self.row('c', 45000, 46000, 'Третье.'), self.row('d', 47201, 48000, 'Четвёртое.')]
        self.assertEqual([t['segment_ids'] for t in group_turns(rows)], [['a', 'b'], ['c'], ['d']])

    def test_coarse_long_segment_keeps_its_original_interval(self):
        row = self.row('a', 0, 90000, 'Нет измеренных времён слов.')
        turn, = group_turns([row])
        self.assertEqual((turn['start_ms'], turn['end_ms'], turn['text']), (0, 90000, row['text']))

    def test_overlapping_same_voice_keeps_outer_bounds_and_full_text(self):
        rows = [self.row('a', 0, 4000, 'Один.'), self.row('b', 1000, 2000, 'Два.')]
        self.assertEqual(group_turns(rows)[0]['end_ms'], 4000)
        self.assertEqual(group_turns(rows)[0]['text'], 'Один. Два.')

    def test_uncertain_attribution_and_track_changes_are_not_hidden(self):
        rows = [self.row('a', 0, 500, 'Да.'), self.row('b', 500, 1000, 'Возможно.'),
                self.row('c', 1000, 1500, 'Нет.')]
        self.assertEqual(len(group_turns(rows, separate_ids={'b'})), 3)
        rows[1]['speaker_attribution'] = {'method': 'ambiguous'}
        self.assertEqual(len(group_turns(rows)), 3)
        rows[1].pop('speaker_attribution')
        rows[1]['track'] = 'another-track'
        self.assertEqual(len(group_turns(rows)), 3)

    def test_reading_clock_bounds_and_hour_rollover(self):
        row = self.row('private-id', 59999, 60001, 'Да.')
        self.assertEqual(format_turn(row, {'self': 'Я'}), '[00:59–01:01] **Я**: Да.')
        row.update(start_ms=3599999, end_ms=3600001)
        self.assertEqual(format_turn(row, {'self': 'Я'}, uncertain=True),
                         '[00:59:59–01:00:01] **Я (?)**: Да.')

    def test_empty_transcript(self):
        self.assertEqual(group_turns([]), [])
