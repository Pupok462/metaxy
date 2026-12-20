"""VoiceLab folder processor. Capture inputs are immutable; no legacy publish path.

ASR reuses local whisper.cpp, sherpa, dictionary and quality algorithms.
The core transcript is usable independently of optional LLM derivatives.
"""
from __future__ import annotations

import contextlib
from concurrent.futures import ThreadPoolExecutor
import asyncio
import fcntl
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import wave

import alignment
import diarization
import pipeline
import stt
import utterances

SCHEMA_VERSION = 1
PROCESSOR = 'meeting-transcribe'
PROCESSOR_VERSION = 'voicelab-2'
# Raw ASR responses are reused across revisions while these stay unchanged.
ASR_STAGE_VERSION = 'asr-4-independent'
ROLES = {
    'outgoing-original': 'self_original', 'incoming-original': 'peer_original',
    'outgoing-translation': 'self_translation', 'incoming-translation': 'peer_translation',
}
ORIGINALS = ('outgoing-original', 'incoming-original')


class InvalidSession(ValueError):
    pass


class SessionBusy(RuntimeError):
    pass


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, allow_nan=False,
                      separators=(',', ':')).encode('utf-8')


def digest_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def numeric(value, label, minimum=0):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < minimum:
        raise InvalidSession(f'invalid {label}')
    return value


def integer(value, label, minimum=0):
    numeric(value, label, minimum)
    if not isinstance(value, int):
        raise InvalidSession(f'invalid integer {label}')
    return value


def local_file(folder, name):
    if not isinstance(name, str) or not name or name in ('.', '..') or Path(name).name != name or '/' in name or '\\' in name:
        raise InvalidSession('track file must be a local basename')
    path = folder / name
    if path.is_symlink() or not path.is_file():
        raise InvalidSession('missing or symlink input file')
    return path


def read_manifest(folder):
    path = local_file(folder, 'manifest.json')
    try:
        manifest = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as exc:
        raise InvalidSession('manifest is not valid JSON') from exc
    if not isinstance(manifest, dict) or type(manifest.get('schema_version')) is not int or manifest['schema_version'] != 1:
        raise InvalidSession('manifest schema_version=1 with explicit clock_map is required')
    if manifest.get('complete') is not True or manifest.get('recording_failed') is not False:
        raise InvalidSession('recording must be closed successfully before processing')
    sid = manifest.get('session_id')
    if not isinstance(sid, str) or not sid.strip() or len(sid) > 256:
        raise InvalidSession('invalid session_id')
    duration = numeric(manifest.get('duration_ms'), 'duration_ms')
    tracks = manifest.get('tracks')
    if not isinstance(tracks, list) or not tracks:
        raise InvalidSession('tracks must be a nonempty array')
    seen, files = set(), set()
    for track in tracks:
        if not isinstance(track, dict):
            raise InvalidSession('invalid track')
        tid = track.get('id')
        if tid not in ROLES or tid in seen or track.get('role') != ROLES[tid]:
            raise InvalidSession('unknown, duplicate or mismatched track role')
        seen.add(tid)
        path = local_file(folder, track.get('file'))
        if path.name in files or path.suffix.lower() != '.wav':
            raise InvalidSession('tracks require distinct WAV files')
        files.add(path.name)
        rate = integer(track.get('sample_rate'), 'sample_rate', 1)
        count = integer(track.get('sample_count'), 'sample_count', 1)
        if type(track.get('channels')) is not int or track.get('channels') != 1 or track.get('sample_format') != 'pcm_s16le':
            raise InvalidSession('only mono PCM16LE is supported')
        try:
            with wave.open(str(path), 'rb') as wav:
                if (wav.getframerate(), wav.getnchannels(), wav.getsampwidth(), wav.getnframes(), wav.getcomptype()) != (rate, 1, 2, count, 'NONE'):
                    raise InvalidSession('WAV metadata differs from manifest')
                remaining = count
                while remaining:
                    frames = min(remaining, 65536)
                    if len(wav.readframes(frames)) != frames * 2:
                        raise InvalidSession('truncated WAV data')
                    remaining -= frames
        except (wave.Error, EOFError) as exc:
            raise InvalidSession('invalid PCM WAV') from exc
        clock = track.get('clock_map')
        clock_status = track.get('clock_status', 'known')
        if clock_status == 'unknown':
            if (tid in ORIGINALS or clock != []
                    or track.get('clock_source') != 'playback_callback_nominal'
                    or track.get('clock_reason') != 'playback_rate_or_callback_alignment_unproven'):
                raise InvalidSession('unknown clock requires a translation track and explicit nominal playback reason')
            # The WAV is still validated and hashed, but has no proven session time.
            continue
        if clock_status != 'known':
            raise InvalidSession('invalid clock_status')
        if not isinstance(clock, list) or not clock:
            raise InvalidSession('clock_map is required')
        sample_end, time_end = 0, 0
        for span in clock:
            if not isinstance(span, dict):
                raise InvalidSession('invalid clock interval')
            a = integer(span.get('sample_start'), 'sample_start')
            b = integer(span.get('sample_end'), 'sample_end', 1)
            start = numeric(span.get('session_start_ms'), 'session_start_ms')
            end = numeric(span.get('session_end_ms'), 'session_end_ms')
            if a != sample_end or b <= a or b > count or start < time_end or end <= start or end > duration + 1:
                raise InvalidSession('clock_map has overlap, missing samples or invalid session bounds')
            if abs((end - start) - (b - a) * 1000 / rate) > 1.0:
                raise InvalidSession('clock_map may not stretch PCM duration')
            sample_end, time_end = b, end
        if sample_end != count:
            raise InvalidSession('clock_map must cover all WAV samples')
    if not seen.intersection(ORIGINALS):
        raise InvalidSession('at least one original track is required')
    return manifest


def map_interval(track, start_seconds, end_seconds):
    """Map captured samples, allowing one Whisper timestamp tick at the tail.

    Whisper emits 20 ms timestamp tokens; a final token can exceed the WAV by
    less than one tick. Clip that boundary only. Never accept a wholly outside
    segment or extend captured audio, and never bridge a clock discontinuity.
    """
    start = numeric(start_seconds, 'ASR start') * track['sample_rate']
    end = numeric(end_seconds, 'ASR end') * track['sample_rate']
    if end <= start or start >= track['sample_count'] or end > track['sample_count'] + track['sample_rate'] * .020 + 1e-6:
        raise InvalidSession('ASR segment lies outside captured samples')
    end = min(end, track['sample_count'])
    spans = []
    for clock in track['clock_map']:
        a, b = max(start, clock['sample_start']), min(end, clock['sample_end'])
        if b <= a:
            continue
        ratio = (clock['session_end_ms'] - clock['session_start_ms']) / (clock['sample_end'] - clock['sample_start'])
        spans.append({
            'sample_start': a, 'sample_end': b,
            'start_ms': round(clock['session_start_ms'] + (a - clock['sample_start']) * ratio, 6),
            'end_ms': round(clock['session_start_ms'] + (b - clock['sample_start']) * ratio, 6),
        })
    if not spans:
        raise InvalidSession('ASR segment has no mapped audio')
    return spans


def atomic_bytes(path, data):
    if path.is_symlink():
        raise InvalidSession('output symlinks are not permitted')
    fd, temp = tempfile.mkstemp(prefix='.' + path.name + '-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def atomic_json(path, value):
    atomic_bytes(path, canonical(value) + b'\n')


def output_directory(path):
    if path.is_symlink():
        raise InvalidSession('processor output directory must not be a symlink')
    path.mkdir(mode=0o700, exist_ok=True)
    if not path.is_dir():
        raise InvalidSession('invalid processor directory')
    return path


@contextlib.contextmanager
def session_lock(folder):
    flags = os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0)
    fd = os.open(folder / '.voicelab.lock', flags, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise SessionBusy('session already has an active processor') from exc
        yield
    finally:
        os.close(fd)  # No unlink: a stable inode prevents a second-lock race.


class LocalBackend:
    def __init__(self, legacy, args):
        self.legacy, self.args, self.server = legacy, args, None
        self.dictionary = legacy.dictionary()

    def identity(self):
        def model_identity(path):
            p = Path(path)
            return {'name': p.name, 'size': p.stat().st_size if p.is_file() else None,
                    'mtime_ns': p.stat().st_mtime_ns if p.is_file() else None}
        return {
            'backend': 'local', 'model': model_identity(Path(self.legacy.MODELS) / self.args.model),
            'language': self.args.language,
            'dictionary_digest': hashlib.sha256(self.dictionary.encode()).hexdigest(),
            'whisper_binary': model_identity(self.legacy.WHISPER),
            'model_families': ['whisper.cpp large-v3'],
        }

    def transcribe(self, path, track, work):
        # A passive call track can contain only digital silence (e.g. no peer
        # audio). It is a valid empty transcript, not a failed recognition.
        with wave.open(str(path), 'rb') as audio:
            silent = audio.getsampwidth() == 2 and audio.getcomptype() == 'NONE'
            while silent:
                chunk = audio.readframes(65536)
                if not chunk:
                    return {'segments': []}, []
                silent = not any(chunk)
        # Existing backend prints diagnostics; progress stdout remains machine-readable.
        with contextlib.redirect_stdout(sys.stderr):
            if self.server is None:
                self.server = self.legacy.WhisperServer(self.args.model, self.args.language)
                self.server.wait_ready(**({'timeout': self.args.stt_timeout} if hasattr(self.args, 'stt_timeout') else {}))
            normalized = work / (track['id'] + '.16k.wav')
            self.legacy.to_wav(str(path), str(normalized))
            try:
                try:
                    request_options = {'timeout': self.args.stt_timeout} if hasattr(self.args, 'stt_timeout') else {}
                    if track.get('caption_alignment'):
                        request_options['caption_alignment'] = True
                    result = self.server.transcribe(str(normalized), track.get('language', self.args.language), self.dictionary,
                                                    **request_options)
                except (http.client.RemoteDisconnected, urllib.error.URLError, ConnectionResetError):
                    # Bundled whisper.cpp can dereference a null language name
                    # in verbose_json when VAD found no speech and language=auto.
                    # Recover only this proven empty result, never another crash.
                    try:
                        self.server.proc.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        raise
                    log = self.server._tail(32)
                    if (self.server.proc.returncode is None
                            or 'Final speech segments after filtering: 0' not in log
                            or 'whisper_lang_str_full: unknown language id -2' not in log):
                        raise
                    self.server.close()
                    self.server = None  # The next nonempty track gets a fresh server.
                    return {'segments': []}, []
                # Speaker turns come from the shared diarization stage for every
                # STT adapter; Whisper never runs a second, private diarization.
                return stt.normalize(result, stt.audio_info(path)[0], 'whisper.cpp',
                                     track.get('language', self.args.language), model_padding=True), []
            finally:
                if normalized.exists():
                    normalized.unlink()  # Disposable converted copy; input WAV remains untouched.

    def close(self):
        if self.server is not None:
            server, self.server = self.server, None
            server.close()


class FixtureBackend:
    """Explicit synthetic-only harness. Never selected by normal CLI or W9."""
    dictionary = ''

    def __init__(self, path):
        self.fixture = json.loads(Path(path).read_text(encoding='utf-8'))
        if self.fixture.get('synthetic') is not True:
            raise InvalidSession('test fixture must declare synthetic=true')

    def identity(self):
        return {'backend': 'synthetic-fixture', 'fixture_digest': hashlib.sha256(canonical(self.fixture)).hexdigest()}

    def transcribe(self, path, track, work):
        data = self.fixture['tracks'][track['id']]
        return {'segments': data['segments']}, data.get('diarization', [])

    def close(self):
        pass


def track_kind(track, separate_self=True):
    """'self' for the microphone track, 'mixed' for an imported recording that
    can contain the owner's voice, otherwise 'peer' (call audio)."""
    if track['id'] == 'outgoing-original':
        return 'self'
    return 'mixed' if track.get('mixed') else 'peer'


TRACK_SPEAKERS = {
    'self': {'id': 'self', 'source': 'track', 'name': 'Я', 'name_source': 'track_role', 'confidence': None},
    'peer': {'id': 'peer', 'source': 'track', 'name': 'Собеседник', 'name_source': 'track_role', 'confidence': None},
    'mixed': {'id': 'unknown', 'source': 'none', 'label': 'Говорящий не определён', 'name_source': 'unknown',
              'confidence': None},
}


def make_segments(manifest, responses, legacy, dictionary, repair=True, keep_echo=False, diarized=None, separate_self=None):
    """Structural segments with explicit speaker attribution per original track.

    `diarized[tid]` is the shared diarization result. Without usable turns the
    track role is the only evidence; ambiguous pieces keep candidates instead of
    a confident assignment.
    """
    diarized = diarized or {}
    if separate_self is None:
        separate_self = any(t['id'] == 'outgoing-original' for t in manifest['tracks'] if t['id'] in responses)
    segments, speakers = [], {'self': dict(TRACK_SPEAKERS['self'])}
    counts = {'hallucinations': 0, 'loops': 0, 'leak': 0}
    for track in manifest['tracks']:
        tid = track['id']
        if tid not in responses:
            continue
        response, provided = responses[tid]
        raw = response.get('segments')
        if not isinstance(raw, list):
            raise InvalidSession('ASR must return structural segments, not Markdown or plain text')
        kind = track_kind(track, separate_self)
        result = diarized.get(tid)
        if result is None and provided:
            result = diarization.result('reused_from_stt', turns=[tuple(x) for x in provided], source='stt')
        turns = diarization.turns(result) if result and result['status'] in ('complete', 'reused_from_stt') else []
        labels = sorted({t[2] for t in turns})
        single = labels[0] if len(labels) == 1 else None
        precision = response.get('timing', 'segments')
        fallback = dict(TRACK_SPEAKERS[kind])
        aliases = {}
        def alias(label):
            if label not in aliases:
                number = len(aliases) + 1
                ident = ('voice-%d' if kind == 'mixed' else 'peer-cluster-%d') % number
                aliases[label] = ident
                source = 'stt_label' if result and result['source'] == 'stt' else 'cluster'
                speakers[ident] = {'id': ident, 'source': source, 'name_source': 'unknown', 'confidence': None,
                                   'label': ('Голос %d' if kind == 'mixed' else 'Собеседник %d') % number,
                                   'track': tid}
            return aliases[label]
        for label in labels:
            alias(label)
        if kind == 'peer' and single is not None:
            # One voice on a separate peer track is the track role itself.
            aliases[single] = 'peer'
            speakers.pop('peer-cluster-1', None)
        group = []
        for index, item in enumerate(raw):
            text = item.get('text')
            if not isinstance(text, str):
                raise InvalidSession('ASR segment text must be a string')
            text = text.strip()
            if pipeline.is_hallucination(text):
                counts['hallucinations'] += 1
                continue
            row = dict(item, text=text)
            if kind == 'self':
                pieces = [dict(start=item.get('start'), end=item.get('end'), text=text, label=None,
                               attribution={'method': 'track_role'})]
            elif not turns:
                status = result['status'] if result else 'not_run'
                pieces = [dict(start=item.get('start'), end=item.get('end'), text=text, label=None,
                               attribution={'method': 'track_role' if kind == 'peer' else 'unattributed',
                                            'diarization_status': status})]
            else:
                numeric(item.get('start'), 'ASR start')
                numeric(item.get('end'), 'ASR end')
                pieces = alignment.attribute(row, turns, precision=precision, single_voice=single)
            uncertainty = alignment.asr_uncertainty(item)
            for piece in pieces:
                spans = map_interval(track, piece['start'], piece['end'])
                attribution = dict(piece['attribution'])
                if kind == 'self':
                    who = 'self'
                elif piece.get('label') is not None:
                    who = aliases[piece['label']]
                    if who == 'peer':
                        speakers['peer'] = dict(TRACK_SPEAKERS['peer'])
                else:
                    who = fallback['id']
                    speakers[who] = dict(fallback)
                if 'candidates' in attribution:
                    attribution['candidates'] = [{'speaker_id': aliases.get(c['label']) or alias(c['label']),
                                                  'seconds': c['seconds']} for c in attribution['candidates']]
                if 'change_points' in attribution:
                    attribution['change_points_ms'] = [map_interval(track, p, min(p + 1e-3, track['sample_count'] / track['sample_rate']))[0]['start_ms']
                                                       for p in attribution.pop('change_points')]
                ident = f'{tid}-{index + 1}' + (f'.{piece["piece"]}' if 'piece' in piece else '')
                segment = {'id': ident, 'track': tid, 'speaker_id': who,
                           'start_ms': spans[0]['start_ms'], 'end_ms': spans[-1]['end_ms'],
                           'text_raw': piece['text'], 'text': piece['text'], 'timing_spans': spans,
                           'speaker_attribution': attribution}
                # Keep the measured word clock through speaker splitting and
                # capture gaps, for speech-synchronous video captions.
                words = alignment.words_of(row) or []
                words = [w for w in words if piece['start'] <= w['start'] < w['end'] <= piece['end']]
                if words and alignment._letters(alignment.join_words(words)) == alignment._letters(piece['text']):
                    segment['words'] = []
                    for word in words:
                        word_spans = map_interval(track, word['start'], word['end'])
                        if any(b['start_ms'] - a['end_ms'] > 25 for a, b in zip(word_spans, word_spans[1:])):
                            segment.pop('words')  # a word across missing samples has no continuous wall clock
                            break
                        segment['words'].append({'text': word['text'], 'start_ms': word_spans[0]['start_ms'],
                                                 'end_ms': word_spans[-1]['end_ms']})
                if 'piece' in piece:
                    segment['split_from'] = f'{tid}-{index + 1}'
                if piece.get('timing_precision') or precision in ('audio-envelope', 'speaker-window'):
                    segment['timing_precision'] = piece.get('timing_precision') or precision
                if uncertainty:
                    segment['asr_uncertainty'] = uncertainty
                if piece['end'] * track['sample_rate'] > track['sample_count']:
                    segment['asr_boundary'] = {'start_seconds': piece['start'], 'end_seconds': piece['end'],
                                               'adjustment': 'end_clipped_to_captured_samples',
                                               'tolerance_ms': 20}
                group.append(segment)
        rows = [(s['start_ms'] / 1000, s['end_ms'] / 1000, s['speaker_id'], s['text_raw']) for s in group]
        kept, removed = legacy.collapse_loops(rows)
        keep_ids = {id(row) for row in kept}
        counts['loops'] += removed
        segments.extend(s for s, row in zip(group, rows) if id(row) in keep_ids)
    segments.sort(key=lambda s: (s['start_ms'], s['track'], s['id']))
    if not keep_echo:
        # Reuse the proven leak filter with its legacy local label, never expose it as identity.
        rows = [(s['start_ms'] / 1000, s['end_ms'] / 1000,
                 'Владимир' if s['track'] == 'outgoing-original' else s['speaker_id'], s['text_raw']) for s in segments]
        kept, counts['leak'] = pipeline.strip_leak(rows)
        keep_ids = {id(row) for row in kept}
        segments = [s for s, row in zip(segments, rows) if id(row) in keep_ids]
    segments = [piece for segment in segments for piece in utterances.split(segment)]
    segments.sort(key=lambda s: (s['start_ms'], s['track'], s['id']))
    if repair:
        for segment in segments:
            segment['text'] = pipeline.repair_text(segment['text_raw'], dictionary)
        segments = [s for s in segments if s['text'] and not pipeline.is_hallucination(s['text'])]
    referenced = {s['speaker_id'] for s in segments}
    for segment in segments:
        referenced.update(c['speaker_id'] for c in segment['speaker_attribution'].get('candidates', []))
    return segments, [s for key, s in speakers.items() if key in referenced], counts


def make_turns(segments):
    return utterances.group_turns(segments)


def markdown(transcript):
    names = {s['id']: s.get('name') or s.get('label') or s['id'] for s in transcript['speakers']}
    lines = ['# Транскрипт', '', 'Время от начала записи округлено до секунд. Пересечения речи сохранены.', '']
    uncertain = {s['id'] for s in transcript['segments']
                 if s.get('speaker_attribution', {}).get('method') == 'ambiguous'}
    for turn in transcript['turns']:
        lines.extend([utterances.format_turn(turn, names, uncertain=bool(uncertain.intersection(turn['segment_ids']))), ''])
    return '\n'.join(lines) + '\n'


def health(manifest, folder, segments, legacy, counts):
    rows = [(s['start_ms'] / 1000, s['end_ms'] / 1000, s['speaker_id'], s['text']) for s in segments]
    tracks = [t for t in manifest['tracks'] if t['id'] in ORIGINALS]
    old_tracks = [(str(folder / t['file']), 'Я' if t['id'] == 'outgoing-original' else 'Собеседник',
                   t['clock_map'][0]['session_start_ms'] / 1000, 1.0) for t in tracks]
    report, alarms = legacy.health_report(old_tracks, manifest['duration_ms'] / 1000, rows)
    coverage = []
    for track in tracks:
        spans = track['clock_map']
        gap_ms = sum(max(0, b['session_start_ms'] - a['session_end_ms']) for a, b in zip(spans, spans[1:]))
        coverage.append({'track': track['id'], 'audio_ms': track['sample_count'] * 1000 / track['sample_rate'],
                         'first_ms': spans[0]['session_start_ms'], 'last_ms': spans[-1]['session_end_ms'],
                         'gap_ms': gap_ms, 'live_share': legacy.live_share(str(folder / track['file']))})
    missing = [] if manifest.get('source') == 'manual_import' else [tid for tid in ORIGINALS if not any(t['id'] == tid for t in tracks)]
    if missing:
        alarms.append('Отсутствует оригинальная дорожка: ' + ', '.join(missing))
    unknown_clocks = unmapped_translation_tracks(manifest)
    return {'schema_version': 1, 'rows': report, 'warnings': alarms, 'coverage': coverage,
            'missing_tracks': missing, 'filters': counts,
            'unmapped_translation_tracks': unknown_clocks,
            'note': 'Coverage and sound energy are not ASR accuracy or speaker identity validation.'}


def unmapped_translation_tracks(manifest):
    return [{'track': track['id'], 'clock_status': 'unknown',
             'clock_source': track['clock_source'], 'clock_reason': track['clock_reason'],
             'processing': 'preserved_without_asr_or_alignment'}
            for track in manifest['tracks'] if track.get('clock_status') == 'unknown']


def publish_root(folder, run):
    for name in ('transcript.json', 'transcript.md'):
        data = (run / name).read_bytes()
        target = folder / name
        if target.is_symlink():
            raise InvalidSession('output symlinks are not permitted')
        if not target.exists() or target.read_bytes() != data:
            atomic_bytes(target, data)


def _cached_json(directory, name):
    """A completed stage result, verified against its receipt; None if absent."""
    receipt = directory / 'complete.json'
    if directory.is_symlink() or not receipt.is_file() or receipt.is_symlink():
        return None
    try:
        saved = json.loads(receipt.read_text(encoding='utf-8'))
        path = local_file(directory, name)
        if saved.get('sha256') != digest_file(path):
            return None
        return json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError, InvalidSession):
        return None


def _store_json(parent, key, name, value):
    """Atomically publish one immutable stage result under parent/key."""
    target = parent / key
    if target.exists():
        return
    temporary = Path(tempfile.mkdtemp(prefix='.pending-', dir=parent))
    try:
        atomic_json(temporary / name, value)
        atomic_json(temporary / 'complete.json', {'sha256': digest_file(temporary / name)})
        try:
            os.rename(temporary, target)
        except OSError:
            if not target.exists():
                raise
    finally:
        if temporary.exists():
            shutil.rmtree(temporary)


def recognize_import(backend, path, track, work, report):
    """Bound local Whisper memory and publish actual audio-clock progress."""
    with wave.open(str(path), 'rb') as source:
        rate, total = source.getframerate(), source.getnframes()
        if total <= rate * 120:
            return backend.transcribe(path, track, work)
        merged = None
        chunk = work / 'import-part.wav'
        while source.tell() < total:
            start = source.tell()
            frames = source.readframes(rate * 120)
            if not frames:
                raise InvalidSession('truncated import')
            # Prefer a quiet boundary in the last two seconds.
            if source.tell() < total and source.getnchannels() == 1 and source.getsampwidth() == 2:
                samples = memoryview(frames).cast('h')
                step = max(1, rate // 50)
                cut = min(range(len(samples) - step, len(samples) - 2 * rate, -step),
                          key=lambda i: sum(abs(x) for x in samples[i:i+step]))
                source.setpos(start + cut)
                frames = frames[:cut * 2]
            with wave.open(str(chunk), 'wb') as out:
                out.setparams(source.getparams())
                out.writeframes(frames)
            part, _ = backend.transcribe(chunk, track, work)
            if merged is None:
                merged = dict(part, segments=[])
            for row in part['segments']:
                for item in [row, *row.get('words', [])]:
                    item['start'] += start / rate
                    item['end'] += start / rate
                merged['segments'].append(row)
            report(source.tell() / total)
        return merged, []


def process(folder, backend, legacy, args, emit, *, lock_held=False, diarizer=None):
    """ASR + shared diarization stage; public run_cli owns the lock across this and auto-processors.

    Raw ASR and diarization results are cached per track and reused when only a
    later stage changes. Diarization failures are recorded honestly and never
    cached, so a retry reruns only the diarizer.
    """
    folder = Path(folder).resolve(strict=True)
    if not folder.is_dir():
        raise InvalidSession('session must be a directory')
    with contextlib.nullcontext() if lock_held else session_lock(folder):
        manifest = read_manifest(folder)
        sid = manifest['session_id']
        if isinstance(backend, FixtureBackend) and manifest.get('source') != 'synthetic_fixture':
            raise InvalidSession('fixture backend requires source=synthetic_fixture')
        input_hashes = {t['id']: digest_file(folder / t['file']) for t in manifest['tracks']}
        identity = backend.identity()
        try:
            engine = diarizer or diarization.Engine(legacy, disabled=getattr(args, 'no_diarize', False))
        except diarization.DiarizationError as exc:
            # A broken diarization setting must not cost the transcript.
            engine = diarization.Broken(str(exc))
        speakers_total = getattr(args, 'speakers', 0) or 0
        code = {name: digest_file(Path(__file__).with_name(name))
                for name in ('voicelab.py', 'pipeline.py', 'transcribe.py', 'stt.py', 'alignment.py', 'diarization.py', 'captioning.py', 'utterances.py')}
        asr_code = {name: code[name] for name in ('stt.py', 'transcribe.py', 'captioning.py')}
        options = {'repair': not args.no_repair, 'keep_echo': args.keep_echo, 'speakers': speakers_total}
        # Effective repair terms affect a revision, but machine-local config and
        # its contents must never appear in logs or exported provenance.
        options['repair_terms_revision'] = hashlib.sha256(canonical(pipeline.dictionary_words(backend.dictionary))).hexdigest()
        root = output_directory(output_directory(folder / 'processors') / PROCESSOR)
        stages = {'asr': output_directory(root / 'asr'), 'diarization': output_directory(root / 'diarization')}
        run_id = None
        def progress(stage, amount, status='running', **extra):
            emit(dict({'event': 'voicelab_progress', 'session_id': sid, 'run_id': run_id,
                       'stage': stage, 'progress': amount, 'status': status}, **extra))
        progress('validated', 0.05)
        work = Path(tempfile.mkdtemp(prefix='.work-', dir=root))
        try:
            originals = [t for t in manifest['tracks'] if t['id'] in ORIGINALS]
            separate_self = any(t['id'] == 'outgoing-original' for t in originals)
            if isinstance(backend, (LocalBackend, stt.Backend)):
                backend.separate_self = separate_self
            responses, diarized, stage_record = {}, {}, {}

            def asr(track):
                # Word clocks must stay on the original audio timeline, including calls.
                track = dict(track, caption_alignment=True)
                key = hashlib.sha256(canonical({'audio': input_hashes[track['id']], 'backend': identity,
                                                'track': {k: track.get(k) for k in ('id', 'language', 'mixed', 'caption_alignment')},
                                                'code': asr_code, 'version': ASR_STAGE_VERSION})).hexdigest()[:24]
                cached = _cached_json(stages['asr'] / key, 'response.json')
                if cached is None:
                    if manifest.get('original_import') and (isinstance(backend, LocalBackend)
                            or isinstance(getattr(backend, 'local', None), LocalBackend)):
                        response, provided = recognize_import(
                            backend, folder / track['file'], track, work,
                            lambda f: progress('transcribe:' + tid, base + share * f, stage_fraction=f))
                    else:
                        response, provided = backend.transcribe(folder / track['file'], track, work)
                    value = {'response': response, 'provided_turns': [list(x) for x in provided]}
                    _store_json(stages['asr'], key, 'response.json', value)
                    cached = _cached_json(stages['asr'] / key, 'response.json') or value
                return key, cached

            def diarize(track):
                clusters = diarization.requested_clusters(
                    speakers_total, separate_self and track['id'] == 'incoming-original' and not track.get('mixed'))
                key = hashlib.sha256(canonical({'audio': input_hashes[track['id']], 'engine': engine.identity(),
                                                'clusters': clusters, 'track': track['id'], 'mixed': bool(track.get('mixed')),
                                                'separate_self': separate_self})).hexdigest()[:24]
                if engine.adapter != 'disabled':
                    cached = _cached_json(stages['diarization'] / key, 'result.json')
                    if cached is not None:
                        return dict(cached, cached=True)
                value = diarization.diarize_track(engine, folder / track['file'], track, work,
                                                  speakers_total=speakers_total, separate_self=separate_self)
                if value['status'] in diarization.CACHEABLE and value['status'] != 'disabled':
                    _store_json(stages['diarization'], key, 'result.json', value)
                return dict(value, cached=False)

            for i, track in enumerate(originals):
                tid = track['id']
                share = .55 / len(originals)
                base = 0.1 + i * share
                kind = track_kind(track, separate_self)
                record = {'strategy': 'full_track'}
                progress('transcribe:' + tid, base, stage_fraction=0)
                if kind == 'self':
                    key, value = asr(track)
                    result = diarization.diarize_track(engine, folder / track['file'], track, work,
                                                       speakers_total=speakers_total, separate_self=separate_self)
                    result['cached'] = False
                else:
                    # Both branches read the complete immutable track. Neither
                    # speaker boundaries nor STT labels can alter the other pass.
                    progress('diarize:' + tid, base)
                    with ThreadPoolExecutor(max_workers=2, thread_name_prefix='meeting-audio') as pool:
                        recognized = pool.submit(asr, track)
                        voices = pool.submit(diarize, track)
                        key, value = recognized.result()
                        result = voices.result()
                    record = {'strategy': 'independent_full_track'}
                record['asr_revision'] = key
                responses[tid] = (value['response'], [])
                diarized[tid] = result
                stage_record[tid] = record
                progress('diarized:' + tid, base + share, diarization_status=result['status'])
            progress('align', 0.7)
            diarization_digest = {tid: hashlib.sha256(canonical({k: v for k, v in r.items() if k != 'cached'})).hexdigest()
                                  for tid, r in diarized.items()}
            digest = hashlib.sha256(canonical({'manifest': manifest, 'inputs': input_hashes, 'backend': identity,
                                               'asr': {tid: r['asr_revision'] for tid, r in stage_record.items()},
                                               'diarization': diarization_digest, 'diarization_engine': engine.identity(),
                                               'code': code,
                                               'options': options})).hexdigest()
            run_id = digest[:24]
            run = root / run_id
            if run.is_symlink():
                raise InvalidSession('run directory must not be a symlink')
            receipt = run / 'complete.json'
            if receipt.is_file():
                saved = json.loads(local_file(run, 'complete.json').read_text())
                local_file(run, 'transcript.json')
                local_file(run, 'transcript.md')
                if saved.get('input_digest') == digest and saved.get('transcript_sha256') == digest_file(run / 'transcript.json'):
                    publish_root(folder, run)
                    progress('cached', 1, 'complete')
                    return run
                raise InvalidSession('completed processor output has been modified')
            segments, speakers, counts = make_segments(manifest, responses, legacy, backend.dictionary,
                                                       repair=not args.no_repair, keep_echo=args.keep_echo,
                                                       diarized=diarized, separate_self=separate_self)
            progress('quality', 0.8)
            report = health(manifest, folder, segments, legacy, counts)
            for tid, result in diarized.items():
                if result['status'] in diarization.FAILURES:
                    report['warnings'].append('Голоса на дорожке ' + tid + ' не разделены: ' + result['detail']
                                              + ' Текст сохранён с ролью дорожки; повтори обработку.')
            ambiguous = sum(s['speaker_attribution']['method'] == 'ambiguous' for s in segments)
            if ambiguous:
                report['warnings'].append(f'Говорящий не определён однозначно в {ambiguous} репликах; они отмечены для сверки.')
            if any(response.get('timing') == 'audio-envelope' for response, _ in responses.values()):
                report['warnings'].append('Модель вернула текст без таймингов: время относится ко всему аудиофрагменту, а не к отдельной реплике.')
            report['diarization'] = {tid: {k: r[k] for k in ('status', 'source', 'detail', 'requested_clusters', 'speakers_found')}
                                     for tid, r in diarized.items()}
            if any(response.get('model_boundary_adjustments') for response, _ in responses.values()):
                report['warnings'].append('Метки локальной модели за концом аудиофрагмента ограничены захваченным звуком; исходные границы сохранены в raw.json.')
            analysis = {'status': 'disabled', 'reason': 'optional derivative processor'}
            processors = ['synthetic_fixture' if isinstance(backend, FixtureBackend) else getattr(backend, 'processor_name', 'whisper.cpp'),
                          'collapse_loops', 'split_utterances', 'group_readable_turns', 'health_report']
            for source in sorted({r['source'] for r in diarized.values() if r['status'] in ('complete', 'reused_from_stt')}):
                processors.append('diarization:' + source)
            processors.append(alignment.VERSION)
            if not args.keep_echo:
                processors.append('strip_leak')
            if not args.no_repair:
                processors.append('dictionary_repair')
            methods = {}
            for segment in segments:
                method = segment['speaker_attribution']['method']
                methods[method] = methods.get(method, 0) + 1
            transcript = {
                'schema_version': SCHEMA_VERSION, 'session_id': sid, 'segments': segments,
                'speakers': speakers, 'turns': make_turns(segments),
                'quality': utterances.quality(segments, report, capture_tracks=manifest.get('source') != 'manual_import'),
                'attribution_summary': {'by_method': methods, 'ambiguous_segments': ambiguous},
                'provenance': {'processor': PROCESSOR, 'version': PROCESSOR_VERSION, 'run_id': run_id,
                               'input_digest': digest, 'models': identity, 'code_revisions': code,
                               'timing': 'manifest.clock_map',
                               'attribution': 'track role; shared diarization; ambiguous pieces keep candidates',
                               'diarization': {tid: {k: r[k] for k in ('status', 'source', 'detail', 'requested_clusters',
                                                                       'speakers_found', 'engine', 'cached')}
                                               for tid, r in diarized.items()},
                               'asr_stage': stage_record,
                               'unmapped_translation_tracks': unmapped_translation_tracks(manifest),
                               'processors': processors,
                               'analysis_status': analysis['status'],
                               'synthetic': isinstance(backend, FixtureBackend)},
            }
            # Revalidate immutable capture inputs before committing any result.
            if read_manifest(folder) != manifest or any(digest_file(folder / t['file']) != input_hashes[t['id']] for t in manifest['tracks']):
                raise InvalidSession('capture inputs changed during processing')
            temporary = Path(tempfile.mkdtemp(prefix='.pending-', dir=root))
            try:
                for tid, (response, _) in responses.items():
                    atomic_json(temporary / (tid + '.raw.json'), response)
                    atomic_json(temporary / (tid + '.diarization.json'), {k: v for k, v in diarized[tid].items() if k != 'cached'})
                atomic_json(temporary / 'health.json', report)
                atomic_json(temporary / 'review.json', analysis)
                atomic_json(temporary / 'transcript.json', transcript)
                atomic_bytes(temporary / 'transcript.md', markdown(transcript).encode())
                atomic_json(temporary / 'complete.json', {'status': 'complete', 'input_digest': digest,
                                                        'transcript_sha256': digest_file(temporary / 'transcript.json')})
                os.rename(temporary, run)
            finally:
                if temporary.exists():
                    shutil.rmtree(temporary)
            publish_root(folder, run)
            progress('complete', 1, 'complete', diarization={tid: r['status'] for tid, r in diarized.items()})
            return run
        except BaseException:
            progress('failed', 0, 'error')
            raise
        finally:
            # Only disposable copies created by this run; never capture inputs.
            shutil.rmtree(work, ignore_errors=True)
            backend.close()


def run_cli(args, legacy):
    backend = None
    try:
        if args.audio or args.session or args.out_dir or args.reprocess:
            raise InvalidSession('--voicelab cannot combine with audio, --session, --out-dir or --reprocess')
        if args.voicelab_allow_cloud_notes:
            raise InvalidSession('use --voicelab-processor-config instead of legacy cloud notes')
        skip = getattr(args, 'voicelab_test_skip_processors', False)
        if skip and (not args.voicelab_test_fixture or os.environ.get('VOICELAB_ALLOW_TEST_FIXTURES') != '1'):
            raise InvalidSession('processor bypass is only allowed for explicit synthetic ASR tests')
        if args.voicelab_test_fixture:
            if os.environ.get('VOICELAB_ALLOW_TEST_FIXTURES') != '1' or args.voicelab_allow_cloud_notes:
                raise InvalidSession('synthetic fixtures require explicit test opt-in and prohibit cloud notes')
            backend = FixtureBackend(args.voicelab_test_fixture)
        else:
            backend = stt.Backend(stt.configuration(), legacy, args) if os.environ.get('METAXY_STT_CONFIG') else LocalBackend(legacy, args)
        # Local Whisper redirects sys.stdout while running, including worker threads.
        progress_stream = sys.stdout
        emit = lambda event: print(json.dumps(event, ensure_ascii=False, allow_nan=False), file=progress_stream, flush=True)
        def asr_progress(event):
            if skip:
                emit(event)
                return
            scaled = dict(event, progress=.6 * event['progress'])
            if event['status'] == 'complete':
                scaled.update(status='running', stage='transcript-cached' if event['stage'] == 'cached' else 'transcript-ready')
            emit(scaled)
        folder = Path(args.voicelab).resolve(strict=True)
        with session_lock(folder):
            run = process(folder, backend, legacy, args, asr_progress, lock_held=True)
            if skip:
                return 0
            from meeting_exports import publish
            call = not (folder / 'file-job.json').is_file()
            publish(folder, [], call=call)  # Durable usable transcript before optional model work.
            if getattr(args, 'voicelab_core_only', False):
                if (folder / 'file-job.json').exists():
                    raise InvalidSession('--voicelab-core-only is for call transcripts')
                emit({'event': 'voicelab_progress', 'session_id': read_manifest(folder)['session_id'],
                      'run_id': run.name, 'stage': 'complete', 'progress': 1, 'status': 'complete'})
                return 0
            from builtin_processors import run_chain
            results = asyncio.run(run_chain(
                folder, config_path=getattr(args, 'voicelab_processor_config', None) or os.environ.get('VOICE_LAB_PROCESSOR_CONFIG'),
                dictionary=backend.dictionary, review_prompt=legacy.note_prompt(args.action), emit=emit,
                session_id=read_manifest(folder)['session_id'], run_id=run.name, file_aligner=backend.transcribe, call=call))
            return 0 if not (folder / 'file-job.json').exists() or all(result.status == 'complete' for result in results) else 2
    except SessionBusy as exc:
        print(json.dumps({'event': 'voicelab_progress', 'status': 'error', 'stage': 'busy', 'progress': 0}), flush=True)
        print(str(exc), file=sys.stderr)
        return 3
    except (Exception, SystemExit) as exc:
        print(json.dumps({'event': 'voicelab_progress', 'status': 'error', 'stage': 'failed', 'progress': 0}), flush=True)
        # Error types are safe for logs; ASR responses/personal dictionaries are never printed.
        message = str(exc) if isinstance(exc, (InvalidSession, stt.STTError)) else type(exc).__name__
        print('VoiceLab processing failed: ' + message, file=sys.stderr)
        return 2
    finally:
        if backend:
            backend.close()
