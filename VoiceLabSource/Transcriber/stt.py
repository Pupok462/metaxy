"""Batch STT adapters shared by dictation and recording processing.

Configuration and credentials arrive in child-only environment variables. Audio
is uploaded only by an explicitly enabled remote HTTP connection. Commands use
argv, never a shell. Apple runs the app's native SpeechAnalyzer entry point.
"""
from __future__ import annotations
import contextlib
import hashlib
import json
import math
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid
import wave

import alignment
import captioning


class STTError(ValueError):
    pass


def configuration():
    try:
        config = json.loads(os.environ['METAXY_STT_CONFIG'])
        validate(config)
        return config
    except (KeyError, TypeError, ValueError) as exc:
        if isinstance(exc, STTError):
            raise
        raise STTError('Некорректная конфигурация распознавания.') from exc


def local_endpoint(endpoint):
    url = urllib.parse.urlsplit(endpoint)
    return url.hostname in ('localhost', '127.0.0.1', '::1')


def validate(config):
    if not isinstance(config, dict) or config.get('adapter') not in ('appleSpeech', 'whisperCLI', 'openAITranscription', 'command'):
        raise STTError('Неизвестный адаптер распознавания.')
    timeout = config.get('timeoutSeconds', 300)
    if isinstance(timeout, bool) or not isinstance(timeout, (float, int)) or not math.isfinite(timeout) or not 1 <= timeout <= 7200:
        raise STTError('Таймаут распознавания должен быть от 1 до 7200 секунд.')
    for name in ('locale', 'model', 'endpoint', 'executable'):
        if not isinstance(config.get(name, ''), str):
            raise STTError('Некорректный параметр распознавания: ' + name)
    if config['adapter'] == 'openAITranscription':
        try:
            url = urllib.parse.urlsplit(config.get('endpoint', ''))
            _ = url.port
        except ValueError as exc:
            raise STTError('Некорректный адрес STT API.') from exc
        if not url.hostname or url.username or url.password or url.query or url.fragment or (url.scheme != 'https' and not (url.scheme == 'http' and local_endpoint(config['endpoint']))):
            raise STTError('STT API требует HTTPS или локальный HTTP без ключа в адресе.')
        if not local_endpoint(config['endpoint']) and config.get('cloudAllowed') is not True:
            raise STTError('Передача аудио этому API не разрешена в настройках подключения.')
        if not config.get('model', '').strip():
            raise STTError('Укажи модель распознавания.')
    if config['adapter'] == 'command' or (config['adapter'] == 'whisperCLI' and config.get('executable')):
        executable = config.get('executable', '')
        args = config.get('arguments', [])
        if not Path(executable).is_absolute() or not os.access(executable, os.X_OK):
            raise STTError('Исполняемый файл распознавания не найден.')
        if not isinstance(args, list) or not all(isinstance(a, str) for a in args) or not any('{audio_file}' in a for a in args):
            raise STTError('Аргументы команды должны содержать {audio_file}.')


def audio_info(path):
    try:
        with wave.open(str(path), 'rb') as audio:
            if audio.getcomptype() != 'NONE' or audio.getsampwidth() != 2 or audio.getnchannels() != 1:
                raise STTError('Для распознавания требуется WAV PCM16 mono.')
            duration = audio.getnframes() / audio.getframerate()
            silent = True
            while silent:
                data = audio.readframes(65536)
                if not data:
                    break
                silent = not any(data)
            return duration, silent
    except (wave.Error, EOFError) as exc:
        raise STTError('Аудиофайл повреждён или имеет неподдерживаемый формат.') from exc


def normalize(response, duration, engine, locale, *, model_padding=False):
    if not isinstance(response, dict):
        raise STTError('Распознаватель вернул не JSON-объект.')
    timing = 'segments'
    if 'segments' in response:
        rows = response['segments']
        if not isinstance(rows, list):
            raise STTError('Поле segments должно быть массивом.')
    elif isinstance(response.get('text'), str):
        timing = 'audio-envelope'
        rows = [{'start': 0, 'end': duration, 'text': response['text']}]
    else:
        raise STTError('В ответе нет text или segments.')
    result, adjustments = [], []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get('text'), str):
            raise STTError('Некорректный сегмент распознавания.')
        start, end = row.get('start'), row.get('end')
        if (any(isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) for v in (start, end)) or
                not 0 <= start <= end or (not model_padding and end > duration + .025)):
            raise STTError('Распознаватель вернул некорректные тайминги.')
        if model_padding and end > duration:
            adjustments.append({'start': start, 'end': end, 'captured_end': duration,
                                'adjustment': 'local_model_padding_clipped'})
            if start >= duration:
                continue
        if row['text'].strip():
            item = {'start': min(start, duration), 'end': min(end, duration), 'text': row['text'].strip()}
            # Optional evidence is kept verbatim when valid: speaker labels from a
            # diarizing STT, word timings and confidence. Invalid extras are dropped,
            # never guessed; required fields above stay strict.
            speaker = row.get('speaker')
            if isinstance(speaker, (str, int)) and not isinstance(speaker, bool) and 0 < len(str(speaker).strip()) <= 120 \
                    and not any(ord(c) < 32 for c in str(speaker)):
                item['speaker'] = str(speaker).strip()
            # OpenAI puts words beside segments; whisper.cpp puts tokenizer
            # pieces inside them (including zero-duration punctuation).
            evidence = row.get('words')
            if evidence is None and isinstance(response.get('words'), list):
                evidence = [w for w in response['words'] if isinstance(w, dict)
                            and alignment._number(w.get('start')) and alignment._number(w.get('end'))
                            and start <= w['start'] <= w['end'] <= min(end, duration)]
            word_row = dict(row, words=evidence)
            words = alignment.words_of(word_row)
            if words and all(start <= w['start'] < w['end'] <= min(end, duration) for w in words):
                item['words'] = [{k: v for k, v in w.items() if v is not None} for w in words]
            elif isinstance(evidence, list):
                mapped = captioning.match_words(item['text'], [
                    {'text': w.get('word', w.get('text')), 'start_ms': w.get('start'), 'end_ms': w.get('end')}
                    if isinstance(w, dict) else {} for w in evidence], item['start'], item['end'])
                if mapped:
                    item['words'] = [{'text': w['text'], 'start': w['start_ms'], 'end': w['end_ms']} for w in mapped]
            for key in ('avg_logprob', 'no_speech_prob'):
                if alignment._number(row.get(key)):
                    item[key] = float(row[key])
            result.append(item)
    language = response.get('language', locale)
    normalized = {'segments': result, 'engine': engine, 'language': language if isinstance(language, str) else locale,
                  'timing': response.get('timing', timing) if response.get('timing', timing) in ('segments', 'audio-envelope') else timing}
    if adjustments:
        normalized['model_boundary_adjustments'] = adjustments
    return normalized


def run_json(argv, timeout, *, output=None, credential=False):
    env = {k: v for k, v in os.environ.items() if k in ('HOME', 'PATH', 'TMPDIR', 'LANG', 'LC_ALL', 'USER', 'SHELL')}
    # A Python adapter may use our signed interpreter; keep its bundle immutable.
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    if credential and os.environ.get('METAXY_STT_KEY'):
        env['METAXY_STT_KEY'] = os.environ['METAXY_STT_KEY']
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        try:
            proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, env=env, start_new_session=True)
            try:
                proc.wait(timeout=timeout)
            except BaseException:
                # Commands may spawn workers; terminate the complete operation.
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
                raise
        except subprocess.TimeoutExpired as exc:
            raise STTError('Распознавание превысило время ожидания. Запись сохранена.') from exc
        if proc.returncode:
            # Never copy arbitrary command output (possibly a secret) into logs.
            raise STTError('Распознаватель завершился с ошибкой (код %s).' % proc.returncode)
        if output is not None:
            if not output.is_file() or output.is_symlink() or output.stat().st_size > 8 * 1024 * 1024:
                raise STTError('Команда не создала допустимый JSON-результат.')
            data = output.read_bytes()
        else:
            stdout.seek(0)
            data = stdout.read(8 * 1024 * 1024 + 1)
        if len(data) > 8 * 1024 * 1024:
            raise STTError('Ответ распознавания слишком большой.')
        try:
            return json.loads(data)
        except (ValueError, UnicodeError) as exc:
            raise STTError('Распознаватель вернул некорректный JSON.') from exc


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise STTError('STT API вернул перенаправление. Укажи конечный адрес в настройках.')


def response_format(config):
    """Timed segments where the API offers them; speaker labels for diarize models."""
    model = config.get('model', '').lower()
    return 'diarized_json' if 'diarize' in model else 'verbose_json' if 'whisper' in model else 'json'


def request_api(path, config, locale):
    boundary = 'Metaxy' + uuid.uuid4().hex
    data = bytearray()
    model = config['model'].lower()
    fields = [('model', config['model']), ('response_format', response_format(config))]
    if response_format(config) == 'verbose_json':
        fields += [('timestamp_granularities[]', 'word'), ('timestamp_granularities[]', 'segment')]
    if 'diarize' in model:
        fields.append(('chunking_strategy', 'auto'))
    if locale != 'auto':
        fields.append(('language', locale.replace('_', '-').split('-')[0]))
    for name, value in fields:
        data.extend(('--' + boundary + '\r\nContent-Disposition: form-data; name="' + name + '"\r\n\r\n' + value + '\r\n').encode())
    data.extend(('--' + boundary + '\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\nContent-Type: audio/wav\r\n\r\n').encode())
    data.extend(path.read_bytes())
    data.extend(('\r\n--' + boundary + '--\r\n').encode())
    endpoint = config['endpoint'].rstrip('/')
    if not endpoint.endswith('/audio/transcriptions'):
        endpoint += '/audio/transcriptions'
    headers = {'Content-Type': 'multipart/form-data; boundary=' + boundary}
    if os.environ.get('METAXY_STT_KEY'):
        headers['Authorization'] = 'Bearer ' + os.environ['METAXY_STT_KEY']
    request = urllib.request.Request(endpoint, data=data, headers=headers, method='POST')
    # Loopback does not use a system HTTP proxy. Redirects never forward audio/keys.
    handlers = [NoRedirect()]
    if local_endpoint(endpoint):
        handlers.append(urllib.request.ProxyHandler({}))
    try:
        with urllib.request.build_opener(*handlers).open(request, timeout=config.get('timeoutSeconds', 300)) as response:
            payload = response.read(8 * 1024 * 1024 + 1)
        if len(payload) > 8 * 1024 * 1024:
            raise STTError('Ответ STT API слишком большой.')
        return json.loads(payload)
    except urllib.error.HTTPError as exc:
        raise STTError('STT API вернул HTTP %s. Проверь модель, адрес и ключ подключения.' % exc.code) from exc
    except (urllib.error.URLError, TimeoutError) as exc:
        raise STTError('STT API недоступен или превысил время ожидания.') from exc
    except (ValueError, UnicodeError) as exc:
        if isinstance(exc, STTError):
            raise
        raise STTError('STT API вернул некорректный JSON.') from exc


class Backend:
    def __init__(self, config, legacy=None, args=None):
        validate(config)
        self.config = dict(config)
        self.legacy, self.args = legacy, args
        self.dictionary = legacy.dictionary() if legacy else ''
        self.local = None
        self.processor_name = 'stt:' + config['adapter']
        if config['adapter'] == 'whisperCLI' and not config.get('executable'):
            import copy
            import transcribe
            import voicelab
            from types import SimpleNamespace
            runtime = legacy or transcribe
            options = copy.copy(args) if args else SimpleNamespace(language=config.get('locale', 'auto'), no_diarize=True, speakers=0, no_repair=True, keep_echo=True)
            requested_model = config.get('model')
            options.model = runtime.DEFAULT_MODEL if requested_model in (None, '', 'auto') else requested_model
            options.stt_timeout = config.get('timeoutSeconds', 300)
            if '/' not in options.model and not options.model.endswith('.bin'):
                options.model = 'ggml-' + options.model.removeprefix('ggml-') + '.bin'
            self.local = voicelab.LocalBackend(runtime, options)
            self.dictionary = self.local.dictionary

    def identity(self):
        # Endpoint/argv can contain personal paths. Hash the complete non-secret
        # configuration for cache invalidation; export only model/adapter labels.
        result = {'backend': self.processor_name, 'model': self.config.get('model', ''),
                  'configuration_revision': hashlib.sha256(json.dumps(self.config, sort_keys=True).encode()).hexdigest()}
        if self.local:
            result['local_runtime'] = self.local.identity()
        executable = os.environ.get('METAXY_STT_APP', '') if self.config['adapter'] == 'appleSpeech' else self.config.get('executable', '')
        if executable and Path(executable).is_file():
            metadata = Path(executable).stat()
            result['runtime_revision'] = {'size': metadata.st_size, 'mtime_ns': metadata.st_mtime_ns}
        return result

    def text_only(self):
        """True when this connection is known to return text without timings."""
        return self.config['adapter'] == 'openAITranscription' and response_format(self.config) == 'json'

    def transcribe(self, path, track, work):
        duration, silent = audio_info(path)
        locale = track.get('language') or self.config.get('incomingLocale' if track['id'] == 'incoming-original' else 'locale', 'auto')
        if silent:
            return {'segments': [], 'engine': self.processor_name, 'language': locale, 'timing': 'segments'}, []
        if self.local:
            self.local.separate_self = getattr(self, 'separate_self', not track.get('mixed', False))
            result, clusters = self.local.transcribe(path, dict(track, language=locale.replace('_', '-').split('-')[0]), work)
            # Bundled whisper.cpp/VAD pads final windows beyond the WAV length.
            # Keep the reported boundaries for diagnostics and constrain text
            # to captured audio. External adapter responses remain strict.
            return normalize(result, duration, self.processor_name, locale, model_padding=True), clusters
        kind = self.config['adapter']
        if kind in ('command', 'whisperCLI'):
            with tempfile.TemporaryDirectory(prefix='stt-command-', dir=work) as temp:
                output = Path(temp) / 'result.json'
                replacements = {'{audio_file}': str(path), '{model}': self.config.get('model', ''), '{locale}': locale, '{output_file}': str(output)}
                argv = [self.config['executable']]
                for argument in self.config['arguments']:
                    for key, value in replacements.items():
                        argument = argument.replace(key, value)
                    argv.append(argument)
                wants_file = any('{output_file}' in x for x in self.config['arguments'])
                response = run_json(argv, self.config.get('timeoutSeconds', 300), output=output if wants_file else None, credential=True)
                return normalize(response, duration, self.processor_name, locale), []
        # Keep HTTP payloads below typical 25 MB limits and bound native sessions.
        # Every chunk is a disposable copy, and segment offsets refer to its source.
        merged = {'segments': [], 'engine': self.processor_name, 'language': locale, 'timing': 'segments'}
        with wave.open(str(path), 'rb') as source, tempfile.TemporaryDirectory(prefix='stt-chunks-', dir=work) as temp:
            offset, chunk_index = 0.0, 0
            while True:
                frames = source.readframes(source.getframerate() * 300)
                if not frames:
                    break
                chunk = Path(temp) / 'audio.wav'
                with wave.open(str(chunk), 'wb') as audio:
                    audio.setparams(source.getparams())
                    audio.writeframes(frames)
                seconds = len(frames) / (source.getframerate() * 2)
                if any(frames):
                    if kind == 'appleSpeech':
                        executable = os.environ.get('METAXY_STT_APP', '')
                        if not Path(executable).is_absolute() or not os.access(executable, os.X_OK):
                            raise STTError('Нативный обработчик Apple не найден. Запусти обработку из Metaxy.')
                        response = run_json([executable, '--apple-transcribe', str(chunk), locale], self.config.get('timeoutSeconds', 300))
                    else:
                        response = request_api(chunk, self.config, locale)
                    result = normalize(response, seconds, self.processor_name, locale)
                    if result['timing'] == 'audio-envelope':
                        merged['timing'] = 'audio-envelope'
                    chunk_index += 1
                    for row in result['segments']:
                        row = dict(row, start=row['start'] + offset, end=row['end'] + offset)
                        if 'words' in row:
                            row['words'] = [dict(w, start=w['start'] + offset, end=w['end'] + offset) for w in row['words']]
                        if 'speaker' in row:
                            # Labels are only consistent inside one request.
                            row['speaker'] = 'chunk%d:%s' % (chunk_index, row['speaker'])
                        merged['segments'].append(row)
                    merged['language'] = result['language']
                offset += seconds
        return merged, []

    def close(self):
        if self.local:
            self.local.close()


def main():
    backend = None
    def interrupted(signum, frame):
        raise STTError('Распознавание остановлено. Запись сохранена.')
    signal.signal(signal.SIGTERM, interrupted)
    try:
        if len(sys.argv) != 2:
            raise STTError('Ожидался путь к WAV-файлу.')
        backend = Backend(configuration())
        with tempfile.TemporaryDirectory(prefix='between-stt-') as directory:
            result, _ = backend.transcribe(Path(sys.argv[1]).resolve(strict=True), {'id': 'outgoing-original'}, Path(directory))
        print(json.dumps(result, ensure_ascii=False, allow_nan=False))
        return 0
    except STTError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    except Exception:
        print('Не удалось распознать запись. Проверь подключение и аудиофайл.', file=sys.stderr)
        return 2
    finally:
        if backend:
            backend.close()


if __name__ == '__main__':
    sys.exit(main())
