"""Join ASR text with acoustic speaker turns on one track's sample clock.

Obvious cases are decided here. Overlapping speech, coarse (text-only) timing
and a voice change inside an ASR segment without word timings stay explicitly
ambiguous: they carry candidates and evidence for the reconcile stage instead of
a confident guess. Word timings are used only when the ASR returned them and
they spell the same text as the segment.
"""
from __future__ import annotations

import math
import re

VERSION = 'alignment-4'
DOMINANT_SHARE = .8        # share of attributed speech for a confident choice
MINOR_VOICE_SECONDS = .5   # a second voice shorter than this is boundary noise
OVERLAP_SECONDS = .3       # simultaneous voices longer than this are ambiguous
OVERLAP_SHARE = .25
LOW_LOGPROB = -1.0
LOW_WORD_PROBABILITY = .25
MAX_FLAGGED_WORDS = 8


def _number(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def words_of(row):
    """Validated word timings from a raw ASR segment, or None."""
    values = row.get('words')
    if not isinstance(values, list) or not values:
        return None
    result = []
    lower, upper = row.get('start'), row.get('end')
    if not _number(lower) or not _number(upper) or not 0 <= lower < upper:
        return None
    for item in values:
        if not isinstance(item, dict):
            return None
        text = item.get('word', item.get('text'))
        start, end = item.get('start'), item.get('end')
        if (not isinstance(text, str) or not _number(start) or not _number(end)
                or not lower <= start < end <= upper):
            return None
        if result and start < result[-1]['end']:
            return None
        probability = item.get('probability', item.get('p'))
        result.append({'text': text, 'start': float(start), 'end': float(end),
                       'probability': float(probability) if _number(probability) else None})
    return result


def _letters(text):
    return re.sub(r'[\W_]+', '', text.casefold())


def join_words(words):
    if any(w['text'][:1].isspace() for w in words[1:]):
        return ''.join(w['text'] for w in words).strip()
    return ' '.join(w['text'].strip() for w in words).strip()


def coverage(start, end, turns):
    """Seconds per label inside [start, end], plus seconds with 2+ voices."""
    points = {start, end}
    clipped = []
    for a, b, label in turns:
        a, b = max(a, start), min(b, end)
        if b > a:
            clipped.append((a, b, label))
            points.update((a, b))
    exclusive, total, overlap, changes = {}, {}, 0.0, []
    ordered = sorted(points)
    previous = None
    for a, b in zip(ordered, ordered[1:]):
        active = {label for x, y, label in clipped if x <= a and y >= b}
        width = b - a
        for label in active:
            total[label] = total.get(label, 0.0) + width
        if len(active) == 1:
            label = next(iter(active))
            exclusive[label] = exclusive.get(label, 0.0) + width
            if previous is not None and previous != label:
                changes.append(round(a, 3))
            previous = label
        elif len(active) > 1:
            overlap += width
    return exclusive, total, overlap, changes


def _candidates(total):
    return [{'label': label, 'seconds': round(seconds, 3)}
            for label, seconds in sorted(total.items(), key=lambda kv: (-kv[1], kv[0]))]


def _coverage_tied(ranked):
    return len(ranked) > 1 and math.isclose(ranked[0][1], ranked[1][1], rel_tol=0, abs_tol=1e-9)


def asr_uncertainty(row):
    """Bounded confidence evidence kept with the segment for the reconcile stage."""
    result = {}
    if _number(row.get('avg_logprob')) and row['avg_logprob'] < LOW_LOGPROB:
        result['avg_logprob'] = round(row['avg_logprob'], 3)
    words = words_of(row) or []
    weak = [w for w in words if w['probability'] is not None and w['probability'] < LOW_WORD_PROBABILITY]
    if weak:
        result['low_confidence_words'] = [{'text': w['text'].strip(), 'probability': round(w['probability'], 3)}
                                          for w in weak[:MAX_FLAGGED_WORDS]]
    return result or None


def attribute(row, turns, *, precision='segments', single_voice=None):
    """Return one or more attributed pieces of a raw ASR row (track seconds).

    `single_voice` is the only label on the track, when diarization found one.
    """
    start, end = float(row['start']), float(row['end'])
    base = {'start': start, 'end': end, 'text': row['text'].strip()}
    exclusive, total, overlap, changes = coverage(start, end, turns)
    speech = sum(exclusive.values()) + overlap
    if speech <= 0:
        if single_voice is not None:
            return [dict(base, label=single_voice, attribution={'method': 'diarization', 'confidence': None,
                                                                 'reason': 'single_voice_on_track'})]
        near = sorted({label for a, b, label in turns if b >= start - 1 and a <= end + 1})
        return [dict(base, label=None, attribution={
            'method': 'ambiguous', 'reason': 'no_turn_overlap',
            'candidates': [{'label': label, 'seconds': 0.0} for label in near]})]
    ranked = sorted(exclusive.items(), key=lambda kv: (-kv[1], kv[0]))
    top_label, top = ranked[0] if ranked else (None, 0.0)
    second = ranked[1][1] if len(ranked) > 1 else 0.0
    attributed = sum(exclusive.values())
    if overlap >= max(OVERLAP_SECONDS, OVERLAP_SHARE * speech) or top_label is None:
        return [dict(base, label=None, attribution={
            'method': 'ambiguous', 'reason': 'overlap', 'overlap_seconds': round(overlap, 3),
            'candidates': _candidates(total)})]
    share = top / attributed if attributed else 0.0
    ambiguous_coverage = _coverage_tied(ranked)
    # Proven word boundaries take precedence over segment-level dominance:
    # even a short acknowledgement by a second voice must keep its speaker.
    words = words_of(row)
    if precision != 'audio-envelope' and words and _letters(join_words(words)) == _letters(base['text']):
        pieces, tied_word = _split_by_words(words, turns)
        if pieces and len(pieces) > 1:
            return pieces
        ambiguous_coverage = ambiguous_coverage or tied_word
    if (not ambiguous_coverage and second < MINOR_VOICE_SECONDS
            and (precision != 'audio-envelope' or len(ranked) == 1)):
        return [dict(base, label=top_label, attribution={'method': 'diarization', 'confidence': round(share, 3)})]
    if precision == 'audio-envelope':
        # Text spans the whole audio chunk: no evidence where each voice's words are.
        return [dict(base, label=None, attribution={
            'method': 'ambiguous', 'reason': 'coarse_timing', 'candidates': _candidates(total)})]
    if not ambiguous_coverage and share >= DOMINANT_SHARE:
        return [dict(base, label=top_label, attribution={'method': 'diarization', 'confidence': round(share, 3)})]
    return [dict(base, label=None, attribution={
        'method': 'ambiguous', 'reason': 'speaker_change_inside_segment',
        'candidates': _candidates(total), 'change_points': changes})]


def _split_by_words(words, turns):
    """Return possible pieces and whether a word had tied exclusive coverage."""
    labels = []
    for word in words:
        a, b = word['start'], max(word['end'], word['start'] + 1e-3)
        exclusive, _, overlap, _ = coverage(a, b, turns)
        if not exclusive or overlap > (b - a) / 2:
            labels.append(None)
            continue
        ranked = sorted(exclusive.items(), key=lambda kv: -kv[1])
        if _coverage_tied(ranked):
            return None, True
        labels.append(ranked[0][0])
    # An overlapping or unaligned word has no proven voice. Keep the whole
    # segment disputed rather than borrowing a neighbouring speaker's label.
    if any(label is None for label in labels):
        return None, False
    groups = []
    for word, label in zip(words, labels):
        if groups and groups[-1][0] == label:
            groups[-1][1].append(word)
        else:
            groups.append((label, [word]))
    pieces = []
    for index, (label, group) in enumerate(groups):
        text = join_words(group)
        if not text:
            return None, False
        pieces.append({'start': group[0]['start'], 'end': max(group[-1]['end'], group[0]['start'] + 1e-3),
                       'text': text, 'label': label, 'piece': index + 1, 'timing_precision': 'word',
                       'attribution': {'method': 'diarization_word_split', 'confidence': None}})
    return pieces, False
