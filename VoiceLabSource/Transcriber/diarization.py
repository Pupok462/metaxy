"""ASR-independent acoustic speaker turns. Original capture files are read-only.

One stage serves every STT adapter (Apple, bundled Whisper, API, command).
Adapters: bundled sherpa-onnx (pyannote 3.0 + CampPlus), an owner-configured
command, or disabled. The command adapter accepts {audio_file}, {output_file},
{speakers} and {model}; it returns
JSON: {"segments": [{"start": 0, "end": 1, "speaker": "speaker-1"}]}.
Times are seconds of the supplied track WAV, never recording-clock times.

Every outcome has an explicit status. A failure is never reported as one
speaker, and failures are not cached, so a retry runs the diarizer again.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile

import stt

VERSION = 'diarization-3'
# Terminal statuses that describe the audio/configuration and may be cached.
CACHEABLE = ('complete', 'no_speech', 'silent', 'disabled', 'single_speaker_configured', 'reused_from_stt')
FAILURES = ('models_missing', 'failed')
# Every status the transcript may carry for an original track.
STATUSES = CACHEABLE + FAILURES + ('not_applicable',)
TURN_LINE = re.compile(r'([\d.]+)\s*--\s*([\d.]+)\s*speaker_?(\d+)')


class DiarizationError(stt.STTError):
    status = 'failed'


class ModelsMissing(DiarizationError):
    status = 'models_missing'


def configuration():
    try:
        value = json.loads(os.environ.get('METAXY_DIARIZATION_CONFIG') or '{"adapter":"sherpaONNX"}')
        validate(value)
        return value
    except (ValueError, TypeError) as exc:
        if isinstance(exc, DiarizationError):
            raise
        raise DiarizationError('Некорректная конфигурация разделения голосов.') from exc


def validate(config):
    if not isinstance(config, dict) or config.get('adapter') not in ('sherpaONNX', 'command', 'disabled'):
        raise DiarizationError('Неизвестный адаптер разделения голосов.')
    timeout = config.get('timeoutSeconds', 1800)
    if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or not 1 <= timeout <= 7200:
        raise DiarizationError('Некорректное время ожидания разделения голосов.')
    threshold = config.get('clusterThreshold', .8)
    if isinstance(threshold, bool) or not isinstance(threshold, (int, float)) or not .05 <= threshold <= 2:
        raise DiarizationError('Некорректный порог кластеризации голосов.')
    for key in ('segmentationModel', 'embeddingModel', 'executable', 'model'):
        if not isinstance(config.get(key, ''), str) or '\0' in config.get(key, ''):
            raise DiarizationError('Некорректный параметр разделения голосов.')
    if config['adapter'] == 'command':
        args = config.get('arguments', [])
        if (not isinstance(args, list) or len(args) > 256 or
                not all(isinstance(a, str) and '\0' not in a and len(a.encode()) <= 16384 for a in args) or
                not any('{audio_file}' in a for a in args)):
            raise DiarizationError('Для своей программы разделения голосов нужен массив аргументов с {audio_file}.')
        if not Path(config.get('executable', '')).is_absolute():
            raise DiarizationError('Укажи абсолютный путь к программе разделения голосов.')


def normalize(value, duration):
    rows = value.get('segments') if isinstance(value, dict) else None
    if not isinstance(rows, list):
        raise DiarizationError('Разделение голосов должно вернуть JSON с массивом segments.')
    result = []
    for row in rows:
        if not isinstance(row, dict):
            raise DiarizationError('Некорректная реплика разделения голосов.')
        start, end, speaker = row.get('start'), row.get('end'), row.get('speaker')
        if (any(isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) for v in (start, end)) or
                not 0 <= start < end <= duration + .025 or start >= duration or not isinstance(speaker, str) or
                not speaker.strip() or len(speaker) > 120 or any(ord(c) < 32 for c in speaker)):
            raise DiarizationError('Некорректные тайминги или метка голоса.')
        result.append((float(start), float(min(end, duration)), speaker.strip()))
    result.sort(key=lambda r: (r[0], r[1], r[2]))
    return result


def revision(path):
    path = Path(path)
    if not path.is_file():
        return {'name': path.name, 'missing': True}
    stat = path.stat()
    return {'name': path.name, 'size': stat.st_size, 'mtime_ns': stat.st_mtime_ns}


def requested_clusters(speakers_total, separate_self):
    """Clusters to request from the track; 0 means automatic.

    `speakers_total` counts every participant. Only a physically separate own
    track removes one voice from it; a mixed recording still contains the owner.
    """
    if not speakers_total or speakers_total <= 0:
        return 0
    return max(1, speakers_total - int(bool(separate_self)))


class Engine:
    def __init__(self, legacy, config=None, *, disabled=False):
        self.legacy = legacy
        self.config = dict(config if config is not None else configuration())
        if disabled:
            self.config = {'adapter': 'disabled'}
        validate(self.config)
        self.adapter = self.config['adapter']
        self.segmentation = self.config.get('segmentationModel') or legacy.SEG_MODEL
        self.embedding = self.config.get('embeddingModel') or legacy.EMB_MODEL

    @property
    def source(self):
        return {'sherpaONNX': 'sherpa-onnx', 'command': 'command', 'disabled': 'none'}[self.adapter]

    def identity(self):
        # Paths may be personal; revisions identify models without exporting them.
        identity = {'adapter': self.adapter, 'version': VERSION, 'configuration_sha256': hashlib.sha256(
            json.dumps(self.config, sort_keys=True, allow_nan=False).encode()).hexdigest()}
        if self.adapter == 'sherpaONNX':
            identity.update(segmentation=revision(self.segmentation), embedding=revision(self.embedding),
                            executable=revision(self.legacy.DIARIZE),
                            model_files=[Path(self.segmentation).name, Path(self.embedding).name])
        elif self.adapter == 'command':
            identity.update(executable=revision(self.config['executable']))
            model = self.config.get('model', '')
            if Path(model).is_absolute():
                identity['model'] = revision(model)
        return identity

    def public(self):
        """Exportable provenance: adapter and model names, no local paths."""
        result = {'adapter': self.adapter, 'source': self.source, 'version': VERSION}
        if self.adapter == 'sherpaONNX':
            result['models'] = [Path(self.segmentation).parent.name + '/' + Path(self.segmentation).name,
                                Path(self.embedding).name]
        elif self.adapter == 'command':
            result['executable'] = Path(self.config['executable']).name
        return result

    def run(self, path, work, clusters=0):
        """Return [(start, end, label)] in seconds of `path`. Raises on failure."""
        duration, _ = stt.audio_info(path)
        if self.adapter == 'command' and not os.access(self.config['executable'], os.X_OK):
            raise ModelsMissing('Программа разделения голосов не найдена.')
        if self.adapter == 'sherpaONNX' and (not os.access(self.legacy.DIARIZE, os.X_OK) or
                                             not all(Path(p).is_file() for p in (self.segmentation, self.embedding))):
            raise ModelsMissing('Установи модели и программу разделения голосов отдельно и укажи их в настройках подключения.')
        # Conversion is a disposable copy: capture clock maps still reference path.
        fd, temporary = tempfile.mkstemp(prefix='diarization-', suffix='.16k.wav', dir=work)
        os.close(fd)
        normalized = Path(temporary)
        try:
            try:
                self.legacy.to_wav(str(path), str(normalized))
            except (OSError, subprocess.CalledProcessError, SystemExit) as exc:
                raise ModelsMissing('Нет локального конвертера аудио для разделения голосов.') from exc
            if self.adapter == 'command':
                output = normalized.with_suffix('.json')
                values = {'{audio_file}': str(normalized), '{output_file}': str(output),
                          '{speakers}': str(clusters), '{model}': self.config.get('model', '')}
                argv = [self.config['executable']]
                for argument in self.config['arguments']:
                    for key, value in values.items():
                        argument = argument.replace(key, value)
                    argv.append(argument)
                try:
                    wants_file = any('{output_file}' in a for a in self.config['arguments'])
                    result = stt.run_json(argv, self.config.get('timeoutSeconds', 1800), output=output if wants_file else None)
                except stt.STTError as exc:
                    raise DiarizationError('Своя программа разделения голосов не вернула допустимый результат. ' + str(exc)) from exc
                finally:
                    output.unlink(missing_ok=True)
                return normalize(result, duration)
            argv = [self.legacy.DIARIZE, '--segmentation.pyannote-model=' + str(self.segmentation),
                    '--embedding.model=' + str(self.embedding), '--segmentation.num-threads=4', '--embedding.num-threads=4',
                    '--clustering.num-clusters=' + str(clusters) if clusters > 0
                    else '--clustering.cluster-threshold=' + str(self.config.get('clusterThreshold', .8)), str(normalized)]
            with tempfile.TemporaryFile() as log:
                proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
                try:
                    proc.wait(timeout=self.config.get('timeoutSeconds', 1800))
                except BaseException as exc:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                    if isinstance(exc, subprocess.TimeoutExpired):
                        raise DiarizationError('Разделение голосов превысило время ожидания. Запись сохранена.') from exc
                    raise
                if proc.returncode:
                    raise DiarizationError('Модель разделения голосов завершилась с ошибкой (код %s).' % proc.returncode)
                log.seek(0)
                data = log.read(8 * 1024 * 1024 + 1)
            if len(data) > 8 * 1024 * 1024:
                raise DiarizationError('Слишком большой результат разделения голосов.')
            rows = TURN_LINE.findall(data.decode('utf-8', errors='replace'))
            # Sherpa's fixed segmentation frames extend into right-side padding
            # (e.g. 3.203 s on a 3.1 s input). Only the built-in model adapter
            # discards padding; external programs keep the strict timing contract.
            return normalize({'segments': [{'start': float(a), 'end': min(float(b), duration),
                                             'speaker': 'speaker-%d' % (int(c) + 1)}
                                           for a, b, c in rows if float(a) < duration]}, duration)
        finally:
            normalized.unlink(missing_ok=True)


class Broken:
    """Stands in for an engine whose configuration is invalid: always 'failed'."""
    adapter = 'broken'
    source = 'none'

    def __init__(self, message):
        self.message = message

    def identity(self):
        return {'adapter': 'broken', 'version': VERSION, 'error': self.message}

    def public(self):
        return {'adapter': 'broken', 'source': 'none', 'version': VERSION}

    def run(self, path, work, clusters=0):
        raise DiarizationError(self.message)


def labels_from_stt(response):
    """Speaker turns already returned by the STT, or None if not usable.

    Labels are reused only when every timed segment carries one; a partial or
    text-only response cannot attribute speech and needs the diarizer.
    """
    rows = response.get('segments') if isinstance(response, dict) else None
    if not rows or response.get('timing') == 'audio-envelope':
        return None
    turns = []
    for row in rows:
        label = row.get('speaker') if isinstance(row, dict) else None
        if not isinstance(label, str) or not label.strip():
            return None
        turns.append((float(row['start']), float(row['end']), label.strip()))
    return sorted(turns)


def result(status, *, turns=(), source='none', detail='', clusters=0, identity=None):
    assert status in STATUSES
    labels = sorted({t[2] for t in turns})
    return {'schema_version': 1, 'status': status, 'source': source, 'detail': detail,
            'requested_clusters': clusters, 'speakers_found': len(labels),
            'turns': [{'start': round(a, 3), 'end': round(b, 3), 'speaker': c} for a, b, c in turns],
            'engine': identity or {}}


def turns(value):
    return [(t['start'], t['end'], t['speaker']) for t in value.get('turns', [])]


def diarize_track(engine, path, track, work, *, speakers_total=0, separate_self=True, stt_turns=None):
    """One honest result per original track. Never raises for diarizer failures."""
    if track['id'] == 'outgoing-original' and separate_self:
        return result('not_applicable', source='track', detail='Отдельная дорожка микрофона: автор — владелец.')
    clusters = requested_clusters(speakers_total, separate_self and track['id'] == 'incoming-original' and not track.get('mixed'))
    if stt_turns:
        return result('reused_from_stt', turns=stt_turns, source='stt', clusters=clusters,
                      detail='Распознаватель вернул метки говорящих; вторая диаризация не запускалась.')
    if engine.adapter == 'disabled':
        return result('disabled', clusters=clusters, detail='Разделение голосов выключено в настройках.')
    try:
        _, silent = stt.audio_info(path)
    except stt.STTError as exc:
        return result('failed', clusters=clusters, detail=str(exc), source=engine.source)
    if silent:
        return result('silent', clusters=clusters, source=engine.source, detail='Дорожка содержит только цифровую тишину.')
    if clusters == 1:
        # One voice is a user statement about the call, not a model output.
        return result('single_speaker_configured', clusters=1, source='settings',
                      detail='В настройках указан один голос на этой дорожке.')
    try:
        found = engine.run(path, work, clusters)
    except DiarizationError as exc:
        return result(exc.status, clusters=clusters, detail=str(exc), source=engine.source, identity=engine.public())
    if not found:
        return result('no_speech', clusters=clusters, source=engine.source, identity=engine.public(),
                      detail='Модель не нашла речи на дорожке.')
    return result('complete', turns=found, source=engine.source, clusters=clusters, identity=engine.public())
