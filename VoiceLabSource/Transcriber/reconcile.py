"""Joint review of disputed words and speaker assignment (built-in `reconcile`).

Algorithms already decided every obvious passage. Only segments marked as
ambiguous by alignment (overlap, coarse timing, a voice change inside one ASR
segment, no turn overlap) or with weak ASR confidence go to the configured LLM,
with neighbouring context, track roles, candidates and change points.

The model answers with structured decisions bound to source segment ids. Each
decision is validated: known ids only, every disputed segment exactly once,
speakers from that segment's candidates, a split only at diarization change
points with the same words, text-only evidence. The raw transcript is never
modified; the output is a derived version with an edit log, and every segment
keeps `source_ids` back to the raw transcript. A failure leaves the raw
transcript usable and is retried by the next processing run.
"""
from __future__ import annotations

import copy
import json
import re

from llm_backends import BackendClient
from processor_runner import ProcessorError

VERSION = 'reconcile-1'
BATCH_ITEMS = 24
CONTEXT_SEGMENTS = 3
MAX_REASON = 300
BASIS = ('dialogue_context', 'turn_taking', 'addressing', 'asr_uncertainty', 'terminology', 'diarization_candidates')
ACTIONS = ('keep', 'set', 'split', 'uncertain')
TRACK_ROLES = {'outgoing-original': 'self_original_separate_microphone', 'incoming-original': 'call_audio'}


def _letters(text):
    return re.sub(r'[\W_]+', '', text.casefold())


def disputed(segment):
    attribution = segment.get('speaker_attribution') or {}
    return attribution.get('method') == 'ambiguous' or bool(segment.get('asr_uncertainty'))


def allowed_speakers(segment, transcript):
    """Speakers a decision may assign. The owner's separate track is fixed."""
    if segment['track'] == 'outgoing-original':
        return ['self']
    attribution = segment.get('speaker_attribution') or {}
    ids = [c['speaker_id'] for c in attribution.get('candidates', [])]
    if segment['speaker_id'] not in ids:
        ids.append(segment['speaker_id'])
    known = {s['id'] for s in transcript.get('speakers', [])}
    # Never offer "self" for call or mixed audio: a topic guess is not a voice match.
    return [i for i in ids if i in known and i != 'self']


def _track_role(segment, transcript):
    if segment['track'] == 'outgoing-original':
        return 'self_original_separate_microphone'
    speakers = {s['id']: s for s in transcript.get('speakers', [])}
    mixed = segment['speaker_id'] == 'unknown' or segment['speaker_id'].startswith('voice-') or any(
        c['speaker_id'].startswith('voice-') for c in segment.get('speaker_attribution', {}).get('candidates', []))
    return 'mixed_recording_owner_may_be_any_voice' if mixed else TRACK_ROLES.get(
        speakers.get(segment['speaker_id'], {}).get('track', segment['track']), 'call_audio')


def _item(segment, transcript):
    attribution = segment.get('speaker_attribution') or {}
    item = {'segment_id': segment['id'], 'track': segment['track'], 'track_role': _track_role(segment, transcript),
            'start_ms': segment['start_ms'], 'end_ms': segment['end_ms'],
            'speaker_id': segment['speaker_id'], 'allowed_speakers': allowed_speakers(segment, transcript),
            'text': segment['text'], 'text_raw': segment['text_raw'],
            'speaker_question': attribution.get('reason') if attribution.get('method') == 'ambiguous' else None,
            'candidates': attribution.get('candidates', []),
            'change_points_ms': attribution.get('change_points_ms', []),
            'can_split': bool(attribution.get('change_points_ms')) and 'timing_precision' not in segment}
    if segment.get('asr_uncertainty'):
        item['asr_uncertainty'] = segment['asr_uncertainty']
    return item


def batches(transcript):
    segments = transcript['segments']
    indices = [i for i, s in enumerate(segments) if disputed(s)]
    for start in range(0, len(indices), BATCH_ITEMS):
        chosen = indices[start:start + BATCH_ITEMS]
        context = sorted({j for i in chosen for j in range(max(0, i - CONTEXT_SEGMENTS), min(len(segments), i + CONTEXT_SEGMENTS + 1))}
                         - set(chosen))
        yield ({'task': 'reconcile_speakers_and_disputed_words', 'version': VERSION,
                'acoustic_evidence': 'not_available', 'allowed_basis': list(BASIS),
                'speakers': [{k: s[k] for k in ('id', 'source', 'name', 'label', 'track') if k in s}
                             for s in transcript.get('speakers', [])],
                'items': [_item(segments[i], transcript) for i in chosen],
                'context': [{'segment_id': segments[j]['id'], 'track': segments[j]['track'],
                             'speaker_id': segments[j]['speaker_id'], 'start_ms': segments[j]['start_ms'],
                             'end_ms': segments[j]['end_ms'], 'text': segments[j]['text']} for j in context]},
               [segments[i] for i in chosen])


def parse(text):
    """Strict JSON; one surrounding Markdown fence is tolerated, nothing else."""
    value = text.strip()
    fence = re.fullmatch(r'```(?:json)?\s*\n(.*)\n```', value, re.S)
    if fence:
        value = fence.group(1)
    try:
        return json.loads(value)
    except ValueError:
        raise ValueError('reconcile response is not JSON') from None


def _spans_between(segment, start_ms, end_ms):
    spans = []
    for span in segment['timing_spans']:
        a, b = max(span['start_ms'], start_ms), min(span['end_ms'], end_ms)
        if b <= a:
            continue
        ratio = (span['sample_end'] - span['sample_start']) / (span['end_ms'] - span['start_ms'])
        spans.append({'sample_start': span['sample_start'] + (a - span['start_ms']) * ratio,
                      'sample_end': span['sample_start'] + (b - span['start_ms']) * ratio,
                      'start_ms': a, 'end_ms': b})
    return spans


def validate_decisions(value, items):
    """Return {segment_id: decision} or raise ValueError for any invalid answer."""
    if not isinstance(value, dict) or set(value) != {'decisions'} or not isinstance(value['decisions'], list):
        raise ValueError('reconcile requires {"decisions": [...]}')
    by_id = {s['id']: s for s in items}
    result = {}
    for decision in value['decisions']:
        if not isinstance(decision, dict) or not set(decision) <= {'segment_id', 'action', 'speaker_id', 'text', 'parts', 'basis', 'reason'}:
            raise ValueError('unexpected decision fields')
        ident = decision.get('segment_id')
        if ident not in by_id or ident in result:
            raise ValueError('decision refers to an unknown or repeated segment')
        action = decision.get('action')
        basis, reason = decision.get('basis'), decision.get('reason')
        if action not in ACTIONS:
            raise ValueError('unknown action')
        if (not isinstance(basis, list) or not basis or len(basis) > len(BASIS)
                or any(b not in BASIS for b in basis) or len(set(basis)) != len(basis)):
            raise ValueError('decision basis must contain only: ' + ', '.join(BASIS)
                             + '; speaker_question is not an allowed basis')
        if not isinstance(reason, str) or not reason.strip() or len(reason) > MAX_REASON:
            raise ValueError('decision requires a short reason')
        segment = by_id[ident]
        allowed = segment['_allowed']
        if action == 'set':
            if 'parts' in decision or ('speaker_id' not in decision and 'text' not in decision):
                raise ValueError('set changes speaker_id and/or text')
            if 'speaker_id' in decision and decision['speaker_id'] not in allowed:
                raise ValueError('speaker is not a candidate for this segment')
            if 'text' in decision:
                text = decision['text']
                if not isinstance(text, str) or not text.strip() or len(text) > 2 * len(segment['text']) + 80:
                    raise ValueError('replacement text is empty or not a correction')
        elif action == 'split':
            points = segment.get('speaker_attribution', {}).get('change_points_ms', [])
            parts = decision.get('parts')
            if (not points or 'timing_precision' in segment or 'speaker_id' in decision or 'text' in decision
                    or not isinstance(parts, list) or len(parts) != len(points) + 1):
                raise ValueError(f'split for {ident} needs exactly {len(points) + 1} parts '
                                 'at the supplied change points; use uncertain if the text cannot be split reliably')
            for index, part in enumerate(parts):
                if (not isinstance(part, dict) or set(part) != {'speaker_id', 'text'} or part['speaker_id'] not in allowed
                        or not isinstance(part['text'], str) or not part['text'].strip()):
                    raise ValueError('invalid split part')
                if index and part['speaker_id'] == parts[index - 1]['speaker_id']:
                    raise ValueError('adjacent split parts need different speakers')
            if _letters(''.join(p['text'] for p in parts)) != _letters(segment['text']):
                raise ValueError('split may move the boundary, not change words')
        elif {'speaker_id', 'text', 'parts'} & set(decision):
            raise ValueError(action + ' cannot change the segment')
        result[ident] = decision
    if set(result) != set(by_id):
        raise ValueError('every disputed segment needs exactly one decision')
    return result


def decision_schema(items):
    """Constrain the transport; validate_decisions still owns semantic checks."""
    ids = [s['id'] for s in items]
    speakers = sorted({speaker for s in items for speaker in s['_allowed']})
    common = {'segment_id': {'type': 'string', 'enum': ids},
              'basis': {'type': 'array', 'minItems': 1, 'maxItems': len(BASIS),
                        'items': {'type': 'string', 'enum': list(BASIS)}},
              'reason': {'type': 'string', 'minLength': 1, 'maxLength': MAX_REASON}}
    variants = []
    for action in ACTIONS:
        if not speakers and action in ('set', 'split'):
            continue
        properties = dict(common, action={'type': 'string', 'enum': [action]})
        required = ['segment_id', 'action', 'basis', 'reason']
        extra = {}
        if action == 'set':
            properties.update(speaker_id={'type': 'string', 'enum': speakers},
                              text={'type': 'string', 'minLength': 1})
            extra['anyOf'] = [{'required': ['speaker_id']}, {'required': ['text']}]
        elif action == 'split':
            properties['parts'] = {'type': 'array', 'minItems': 2, 'items': {
                'type': 'object', 'properties': {'speaker_id': {'type': 'string', 'enum': speakers},
                                               'text': {'type': 'string', 'minLength': 1}},
                'required': ['speaker_id', 'text'], 'additionalProperties': False}}
            required.append('parts')
        variants.append({'type': 'object', 'properties': properties, 'required': required,
                         'additionalProperties': False, **extra})
    return {'type': 'object', 'properties': {'decisions': {
        'type': 'array', 'minItems': len(items), 'maxItems': len(items), 'items': {'oneOf': variants}}},
        'required': ['decisions'], 'additionalProperties': False}


def apply(transcript, decisions, *, llm):
    """Derived transcript: raw segments with validated decisions applied."""
    segments, edits, unresolved = [], [], []
    for segment in transcript['segments']:
        decision = decisions.get(segment['id'])
        base = copy.deepcopy(segment)
        base['source_ids'] = [segment['id']]
        if decision is None:
            if disputed(segment):
                unresolved.append(segment['id'])
            segments.append(base)
            continue
        record = {'segment_id': segment['id'], 'action': decision['action'], 'basis': decision['basis'],
                  'reason': decision['reason'].strip(),
                  'before': {'speaker_id': segment['speaker_id'], 'text': segment['text']}}
        if decision['action'] == 'set':
            if 'speaker_id' in decision and decision['speaker_id'] != segment['speaker_id']:
                base['speaker_id'] = decision['speaker_id']
                base['speaker_attribution'] = {'method': 'llm_reconciled', 'evidence': 'text_only',
                                               'basis': decision['basis'], 'previous': segment['speaker_attribution']}
            if 'text' in decision:
                base['text'] = decision['text'].strip()
                base['text_source'] = 'reconcile'
            record['after'] = {'speaker_id': base['speaker_id'], 'text': base['text']}
            segments.append(base)
        elif decision['action'] == 'split':
            points = segment['speaker_attribution']['change_points_ms']
            bounds = [segment['start_ms']] + points + [segment['end_ms']]
            record['after'] = []
            for index, part in enumerate(decision['parts']):
                piece = copy.deepcopy(base)
                start, end = max(bounds[index], segment['start_ms']), min(bounds[index + 1], segment['end_ms'])
                if end <= start:
                    raise ValueError('split boundary outside the segment')
                piece.update(id=segment['id'] + '~' + str(index + 1), speaker_id=part['speaker_id'],
                             start_ms=start, end_ms=end, text=part['text'].strip(), text_raw=part['text'].strip(),
                             split_from=segment['id'], timing_spans=_spans_between(segment, start, end),
                             timing_precision='diarization-boundary',
                             text_raw_source={'segment_id': segment['id'], 'text_raw': segment['text_raw']},
                             speaker_attribution={'method': 'llm_reconciled', 'evidence': 'text_only',
                                                  'basis': decision['basis'], 'text_boundary': 'llm',
                                                  'time_boundary': 'diarization_change_point',
                                                  'previous': segment['speaker_attribution']})
                record['after'].append({'segment_id': piece['id'], 'speaker_id': piece['speaker_id'],
                                        'start_ms': start, 'end_ms': end, 'text': piece['text']})
                segments.append(piece)
        else:
            if decision['action'] == 'uncertain' or segment.get('speaker_attribution', {}).get('method') == 'ambiguous':
                unresolved.append(segment['id'])
            base['review_status'] = decision['action']
            segments.append(base)
        edits.append(record)
    used = {s['speaker_id'] for s in segments}
    for segment in segments:
        used.update(c['speaker_id'] for c in segment.get('speaker_attribution', {}).get('candidates', []))
    return {'schema_version': 1, 'session_id': transcript['session_id'],
            'derived_from': {'kind': 'transcript.json', 'version': VERSION},
            'segments': segments,
            'speakers': [copy.deepcopy(s) for s in transcript.get('speakers', []) if s['id'] in used],
            'edits': edits, 'unresolved': unresolved, 'llm': llm}


def validate_output(value, transcript):
    """Independent structural check of the derived version against raw."""
    if not isinstance(value, dict) or value.get('schema_version') != 1 or value.get('session_id') != transcript['session_id']:
        raise ValueError('foreign or invalid reconcile output')
    raw = {s['id']: s for s in transcript['segments']}
    covered, previous = [], None
    known = {s['id'] for s in value.get('speakers', [])}
    for segment in value.get('segments', []):
        sources = segment.get('source_ids')
        if not isinstance(sources, list) or len(sources) != 1 or sources[0] not in raw:
            raise ValueError('segment without a valid source id')
        source = raw[sources[0]]
        if segment['speaker_id'] not in known:
            raise ValueError('unknown speaker')
        if source['track'] == 'outgoing-original' and segment['speaker_id'] != 'self':
            raise ValueError('separate microphone track must stay with its owner')
        if segment['track'] != source['track'] or not source['start_ms'] <= segment['start_ms'] < segment['end_ms'] <= source['end_ms']:
            raise ValueError('derived timing outside the source segment')
        if segment['id'] == source['id']:
            keep = {k: v for k, v in source.items() if k not in ('speaker_id', 'speaker_attribution', 'text')}
            if any(segment.get(k) != v for k, v in keep.items()):
                raise ValueError('reconcile may change only speaker and text of unsplit segments')
        elif segment.get('split_from') != source['id'] or not segment['id'].startswith(source['id'] + '~'):
            raise ValueError('split provenance mismatch')
        if previous is not None and previous != sources[0]:
            covered.append(previous)
        previous = sources[0]
    if previous is not None:
        covered.append(previous)
    if covered != [s['id'] for s in transcript['segments']]:
        raise ValueError('reconcile must keep every source segment once and in order')
    return value


def handler(enabled):
    async def run(*, spec, envelope, backend, backend_error, credentials):
        transcript = envelope['transcript']
        work = list(batches(transcript))
        base = {'status': 'not_needed', 'batches': 0, 'acoustic_evidence': 'not_available',
                'prompt_version': spec.prompt_version, 'disputed_segments': sum(len(b[1]) for b in work)}
        if not work:
            return {spec.outputs[0].file: json.dumps(apply(transcript, {}, llm=base), ensure_ascii=False)}, 0, {}
        if not enabled:
            llm = dict(base, status='disabled')
            return {spec.outputs[0].file: json.dumps(apply(transcript, {}, llm=llm), ensure_ascii=False)}, 0, {}
        if backend_error is not None:
            raise backend_error
        if backend is None:
            raise ProcessorError('backend_not_configured')
        client = BackendClient(backend, credentials)
        decisions, attempts = {}, 0
        for payload, segments in work:
            items = [dict(s, _allowed=allowed_speakers(s, transcript)) for s in segments]
            response = await client.generate(spec.prompt_text + '\n\nINPUT_JSON:\n'
                                             + json.dumps(payload, ensure_ascii=False, sort_keys=True),
                                             json_output=True,
                                             json_schema=decision_schema(items),
                                             validate=lambda text: validate_decisions(parse(text), items))
            attempts += response.attempts
            decisions.update(validate_decisions(parse(response.text), items))
        llm = dict(base, status='complete', batches=len(work), provenance=backend.public_provenance())
        return {spec.outputs[0].file: json.dumps(apply(transcript, decisions, llm=llm), ensure_ascii=False)}, attempts, {}
    return run
