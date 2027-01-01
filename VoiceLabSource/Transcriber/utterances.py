"""Readable utterances built only from measured word clocks, never guessed times."""
import copy
import math
import re
import captioning

VERSION = 'utterances-2'
MAX_MS = 12000
PAUSE_MS = 800
TURN_PAUSE_MS = 1200
TURN_MAX_MS = 45000


def split(segment):
    words = captioning.match_words(segment['text_raw'], segment.get('words'),
                                   segment['start_ms'], segment['end_ms'],
                                   include_separators=True)
    if not words:
        return [segment]
    groups, group = [], []
    for word in words:
        if group and (word['start_ms'] - group[-1]['end_ms'] >= PAUSE_MS
                      or word['end_ms'] - group[0]['start_ms'] > MAX_MS
                      or len(group) >= 40
                      or (group[-1]['end_ms'] - group[0]['start_ms'] >= 2000
                          and re.search(r'[.!?…][»"”)]*$', group[-1]['text']))):
            groups.append(group)
            group = []
        group.append(word)
    groups.append(group)
    if len(groups) == 1:
        return [segment]
    result = []
    for i, words in enumerate(groups, 1):
        text = ''.join(word['separator'] + word['text'] for word in words).lstrip(' ')
        for word in words:
            del word['separator']
        row = copy.deepcopy(segment)
        row.update(id=segment['id'] + '.u' + str(i), utterance_parent=segment['id'],
                   start_ms=words[0]['start_ms'], end_ms=words[-1]['end_ms'], words=words,
                   text_raw=text, text=text, timing_precision='words')
        spans = []
        for span in segment.get('timing_spans', []):
            a, b = max(span['start_ms'], row['start_ms']), min(span['end_ms'], row['end_ms'])
            if b <= a:
                continue
            ratio = (span['sample_end'] - span['sample_start']) / (span['end_ms'] - span['start_ms'])
            spans.append(dict(start_ms=a, end_ms=b,
                              sample_start=span['sample_start'] + (a-span['start_ms'])*ratio,
                              sample_end=span['sample_start'] + (b-span['start_ms'])*ratio))
        row['timing_spans'] = spans
        result.append(row)
    return result


def group_turns(segments, *, separate_ids=()):
    """Compact reading view; preserve source order, text and exact interval bounds.

    A speaker/track change always breaks a turn, even for a one-word reply.
    Uncertain attribution stays separate. No word clocks or audio are rewritten;
    a single coarse segment longer than the limit is kept rather than guessed apart.
    """
    separate_ids = set(separate_ids)
    turns = []
    previous = None
    previous_separate = False
    for segment in segments:
        separate = (segment['id'] in separate_ids
                    or segment.get('speaker_attribution', {}).get('method') == 'ambiguous')
        if (turns and not separate and not previous_separate
                and segment['speaker_id'] == previous['speaker_id']
                and segment.get('track') == previous.get('track')
                and 0 <= segment['start_ms'] - turns[-1]['start_ms']
                and segment['start_ms'] - turns[-1]['end_ms'] <= TURN_PAUSE_MS
                and max(segment['end_ms'], turns[-1]['end_ms']) - turns[-1]['start_ms'] <= TURN_MAX_MS):
            turn = turns[-1]
            turn['end_ms'] = max(turn['end_ms'], segment['end_ms'])
            turn['text'] += captioning.fragment_separator(turn['text'], segment['text']) + segment['text']
            turn['segment_ids'].append(segment['id'])
        else:
            turns.append(dict(start_ms=segment['start_ms'], end_ms=segment['end_ms'],
                              speaker_id=segment['speaker_id'], text=segment['text'],
                              segment_ids=[segment['id']]))
        previous, previous_separate = segment, separate
    return turns


def format_turn(turn, names, *, uncertain=False):
    """Whole-second reading bounds; exact milliseconds remain in transcript.json."""
    start = math.floor(turn['start_ms'] / 1000)
    end = math.ceil(turn['end_ms'] / 1000)
    def stamp(seconds):
        minutes = f'{seconds // 60 % 60:02}:{seconds % 60:02}'
        return f'{seconds // 3600:02}:' + minutes if end >= 3600 else minutes
    name = names.get(turn['speaker_id'], turn['speaker_id'])
    doubt = ' (?)' if uncertain else ''
    return f'[{stamp(start)}–{stamp(end)}] **{name}{doubt}**: {turn["text"]}'


def quality(segments, report, *, capture_tracks=True):
    missing = report.get('missing_tracks', [])
    gaps = sum(c['gap_ms'] for c in report.get('coverage', []))
    coarse = sum(not s.get('words') for s in segments)
    long = sum(s['end_ms'] - s['start_ms'] > MAX_MS for s in segments)
    issues = list(report.get('warnings', []))
    if coarse:
        issues.append(f'У {coarse} фрагментов нет подтверждённых времён слов; использованы интервалы ASR.')
    if long:
        issues.append(f'{long} длинных фрагментов требуют проверки временных меток.')
    if gaps > 100:
        issues.append(f'В записи есть разрывы захвата: {gaps / 1000:.2f} с суммарно по дорожкам.')
    if not segments:
        issues.append('Речь не распознана; проверь исходную запись.')
    return dict(status='incomplete' if missing or not segments else 'with_issues' if issues else 'ready',
                issues=issues, segments=len(segments), segments_without_words=coarse,
                long_segments=long, capture_gap_ms=round(gaps, 3),
                speaker_scope='capture_tracks' if capture_tracks else 'imported_audio',
                note=('Входящая дорожка может содержать несколько людей. ' if capture_tracks else '')
                     + 'Автоматическая точность текста не подтверждена.')
