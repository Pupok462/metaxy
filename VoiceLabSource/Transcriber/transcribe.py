#!/usr/bin/env python3
"""VoiceLab folder backend. Never captures, publishes or mutates input audio."""
import argparse


import array


import json


import math


import os


import re


import shutil


import signal


import subprocess


import sys

# A directly launched bundled CLI must leave signed app resources immutable,
# just like TranscriptHQ's PYTHONDONTWRITEBYTECODE environment already does.
if __name__ == "__main__":
    sys.dont_write_bytecode = True


import tempfile


import time


import wave


import urllib.error


import urllib.request


from pipeline import (  # noqa: E402
    HALLUCINATIONS,
    _norm_words,
    apply_remote_labels,
    counterpart_name,
    drop_echo,
    is_banned_speaker,
    is_generic_meeting_title,
    is_hallucination,
    is_local_speaker,
    llm_repair_transcript,
    looks_generic_title,
    merge_turns,
    parse_transcript_md,
    repair_transcript,
    remote_name,
    render_turns,
    sanitize_speaker,
    session_diarize_clusters,
    session_should_diarize_remote,
    strip_leak,
    unique_remote_speakers,
    validate_repair_shape,
)


def default_runtime_location(roots=None, environment=None):
    """Keep user-installed ASR tools usable across service-only app updates."""
    environment = os.environ if environment is None else environment
    if "VOICE_LAB_ASR_RUNTIME" in environment:
        return environment["VOICE_LAB_ASR_RUNTIME"]
    roots = roots if roots is not None else [
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "TranscriberRuntime"),
        os.path.expanduser("~/Library/Application Support/LiveCallTranslator/ASRRuntime"),
    ]
    for root in roots:
        executable = os.path.join(root, "whisper-server-darwin-arm64")
        if os.path.isfile(executable) and os.access(executable, os.X_OK):
            return root
    return roots[0]


BIN = default_runtime_location()


def default_model_location(roots=None):
    # Reuse existing models read-only, including turbo-only installations.
    roots = roots or [os.path.join(BIN, 'models'),
                      os.path.expanduser("~/Library/Application Support/LiveCallTranslator/Models"),
                      os.path.expanduser("~/.cache/openwhispr/whisper-models")]
    for root in roots:
        for model in ('ggml-large-v3-turbo.bin', 'ggml-large-v3.bin'):
            if os.path.isfile(os.path.join(root, model)):
                return root, model
    return roots[0], 'ggml-large-v3-turbo.bin'


MODELS, DEFAULT_MODEL = default_model_location()

WHISPER = f"{BIN}/whisper-server-darwin-arm64"


VAD_MODEL = f"{BIN}/whisper-vad/ggml-silero-v5.1.2.bin"


DIARIZE = f"{BIN}/sherpa-onnx-diarize-darwin-arm64"


SEG_MODEL = f"{BIN}/diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"


# Prefer the validated embedding when supplied by the runtime; older installed
# runtimes retain their compatible CAMPPlus model until rebuilt.
EMB_MODEL = f"{BIN}/diarization-models/nemo_en_titanet_small.onnx"
if not os.path.isfile(EMB_MODEL):
    EMB_MODEL = f"{BIN}/diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"


VAD_THRESHOLD = "0.5"


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def ffmpeg():
    exe = os.path.join(BIN, "ffmpeg")
    if os.path.isfile(exe) and os.access(exe, os.X_OK):
        return exe
    installed = shutil.which("ffmpeg")
    if installed:
        return installed
    raise FileNotFoundError("Для этой обработки нужен FFmpeg. Установи его отдельно и добавь в PATH.")


def to_wav(src, dst):
    """Любой вход -> 16 кГц моно PCM, как ждут и whisper.cpp, и sherpa."""
    try:
        converter = ffmpeg()
    except FileNotFoundError:
        # macOS supplies audio conversion independently of optional model tools.
        if os.path.isfile("/usr/bin/afconvert"):
            subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, dst], check=True)
            return dst
        raise
    subprocess.run(
        [converter, "-y", "-v", "error", "-i", src,
         "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", dst],
        check=True,
    )
    return dst


def duration(path):
    try:
        with wave.open(str(path), "rb") as audio:
            return audio.getnframes() / audio.getframerate()
    except (wave.Error, EOFError):
        pass
    bundled = os.path.join(BIN, 'ffprobe')
    exe = bundled if os.path.isfile(bundled) else shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
    out = subprocess.run(
        [exe, "-v", "error", "-show_entries", "format=duration",
         "-of", "default=nw=1:nk=1", path],
        capture_output=True, text=True, check=True,
    )
    return float(out.stdout.strip())


def dictionary():
    """Необязательный словарь VoiceLab из собственной папки настроек.

    Порядок строк важен: они склеиваются в initial_prompt, а whisper читает
    только последние 224 токена и сильнее опирается на хвост.
    """
    path = os.path.expanduser("~/Library/Application Support/LiveCallTranslator/Processing/dictionary.txt")
    if not os.path.isfile(path) or os.path.getsize(path) > 65536:
        return ""
    return open(path, encoding="utf-8").read().strip()


def free_port():
    import socket
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class WhisperServer:
    """Поднимает whisper-server на свободном порту и глушит его на выходе."""

    def __init__(self, model, language, port=None, threads=8):
        path = os.path.join(MODELS, model)
        if not os.path.exists(path):
            die("Нет модели распознавания. Выбери локальную GGML-модель в настройках обработки Metaxy.")
        if not os.path.isfile(WHISPER):
            die("Локальный Whisper недоступен. Подключи многоязычное распознавание в «Модели и подключения».")
        # Порт берём у ядра, а не из константы: фиксированный номер рано или
        # поздно совпадает с чужим сервисом, и запрос молча уходит не туда —
        # на 8791 уже сидел чужой node и отвечал 404.
        self.port = port or free_port()
        # Вывод сервера держим в файле, а не в /dev/null: когда он падает на
        # старте, это единственное место, где написана причина.
        self.log = tempfile.TemporaryFile(mode="w+")
        self.proc = subprocess.Popen(
            [WHISPER,
             "--model", path,
             "--host", "127.0.0.1", "--port", str(self.port),
             "--threads", str(threads),
             "--language", language,
             # см. шапку файла: без временных меток теряется середина записи
             "--split-on-word",
             "--suppress-nst",
             # Главное лекарство от зацикливания. По умолчанию max-context = -1:
             # whisper тащит распознанный текст как контекст из окна в окно через
             # всю запись. На часовой дорожке контекст рано или поздно схлопывается
             # в одну фразу, и дальше модель повторяет её до конца файла — 27.08
             # так было потеряно 20 минут второго созвона подряд (1120 копий одной
             # строки). Ноль означает «каждое окно с чистого листа»: связность
             # внутри окна остаётся, накопление мусора между окнами исчезает.
             "--max-context", "0",
             # Без этого словарь живёт только в первом 30-секундном окне:
             # max-context 0 обнуляет контекст между окнами, и initial_prompt
             # теряется. carry тащит словарь в каждое окно.
             "--carry-initial-prompt",
             "--vad", "--vad-model", VAD_MODEL,
             "--vad-threshold", VAD_THRESHOLD,
             "--vad-min-speech-duration-ms", "250",
             "--vad-min-silence-duration-ms", "200",
             "--vad-speech-pad-ms", "100",
             "--vad-samples-overlap", "0.5"],
            stdout=self.log, stderr=subprocess.STDOUT,
        )

    def _tail(self, n=8):
        try:
            self.log.flush()
            self.log.seek(0)
            lines = self.log.read().strip().splitlines()
            return "\n  ".join(lines[-n:])
        except Exception:
            return "(лог недоступен)"

    def wait_ready(self, timeout=180):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc.poll() is not None:
                die(f"whisper-server умер на старте:\n  {self._tail()}")
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{self.port}/", timeout=2)
                return
            except urllib.error.HTTPError:
                return
            except Exception:
                time.sleep(1)
        die("whisper-server не поднялся")

    def transcribe(self, wav, language, prompt, timeout=7200, caption_alignment=False):
        boundary = "----owmt"
        parts = []

        def field(name, value):
            parts.append(
                f"--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n"
                .encode()
            )

        field("temperature", "0.0")
        field("response_format", "verbose_json")
        field("language", language)
        if caption_alignment:
            # whisper.cpp VAD can remap segment times without remapping token
            # times. Keep the original audio clock for word-synced file captions.
            field("vad", "false")
            field("token_timestamps", "true")
        if prompt:
            field("prompt", prompt)
        head = (
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; "
            f"filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        ).encode()
        with open(wav, "rb") as audio:
            body = b"".join(parts) + head + audio.read() + \
                f"\r\n--{boundary}--\r\n".encode()
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/inference", data=body,
            headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        )
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.load(r)

    def close(self):
        try:
            self.proc.send_signal(signal.SIGTERM)
            self.proc.wait(timeout=10)
        except Exception:
            try:
                self.proc.kill()
                self.proc.wait(timeout=10)
            except Exception:
                pass
        finally:
            self.log.close()


def diarize(wav, speakers):
    """Возвращает [(start, end, speaker)] или [] если разметка не удалась."""
    if not os.path.exists(SEG_MODEL) or not os.path.exists(EMB_MODEL):
        return []
    cmd = [DIARIZE,
           f"--segmentation.pyannote-model={SEG_MODEL}",
           f"--embedding.model={EMB_MODEL}",
           "--segmentation.num-threads=4",
           "--embedding.num-threads=4"]
    if speakers and speakers > 0:
        cmd.append(f"--clustering.num-clusters={speakers}")
    else:
        cmd.append("--clustering.cluster-threshold=0.65")
    cmd.append(wav)
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=7200)
    except subprocess.TimeoutExpired:
        return []
    segs = []
    for line in (out.stdout + out.stderr).splitlines():
        m = re.search(
            r"([\d.]+)\s*--\s*([\d.]+)\s*speaker_?(\d+)", line
        )
        if m:
            segs.append((float(m.group(1)), float(m.group(2)), f"Говорящий {int(m.group(3)) + 1}"))
    return sorted(segs)


def speaker_at(segs, start, end):
    """Кто говорит в отрезке: тот, чьё перекрытие с ним больше."""
    best, best_ov = None, 0.0
    for s, e, who in segs:
        ov = min(end, e) - max(start, s)
        if ov > best_ov:
            best, best_ov = who, ov
    return best


def live_share(path, floor_db=-45.0):
    """Доля секунд, где в дорожке есть звук. Нужна, чтобы поймать отвалившийся
    системный tap: он отдаёт ровные нули, и это НЕ видно ни по размеру файла,
    ни по логу, ни по ошибкам — только по содержимому."""
    try:
        w = wave.open(path, "rb")
    except Exception:
        return None
    try:
        sr, n, ch = w.getframerate(), w.getnframes(), w.getnchannels()
        if not sr or not n:
            return None
        step = sr * ch
        live = total = 0
        while True:
            raw = w.readframes(sr)
            if not raw:
                break
            a = array.array("h")
            a.frombytes(raw[:len(raw) // 2 * 2])
            if not a:
                break
            total += 1
            peak = max(max(a), -min(a))
            if peak and 20 * math.log10(peak / 32768) > floor_db:
                live += 1
        return live / total if total else None
    finally:
        w.close()


def wav_tail_live(path, seconds=15, floor_db=-45.0):
    """Есть ли речь в хвосте файла. Нужна сторожу: человек замьютился,
    а собеседник говорит — запись нельзя останавливать."""
    try:
        w = wave.open(path, "rb")
    except Exception:
        return False
    try:
        sr, n, ch, sw = w.getframerate(), w.getnframes(), w.getnchannels(), w.getsampwidth()
        if not sr or not n or sw != 2:
            return False
        take = min(n, int(sr * seconds))
        w.setpos(n - take)
        raw = w.readframes(take)
        a = array.array("h")
        a.frombytes(raw[:len(raw) // 2 * 2])
        if not a:
            return False
        # Смотрим посекундно: одна громкая щелчок не считается речью.
        live = 0
        step = sr * ch
        for i in range(0, len(a), step):
            chunk = a[i:i + step]
            if not chunk:
                continue
            peak = max(max(chunk), -min(chunk))
            if peak and 20 * math.log10(peak / 32768) > floor_db:
                live += 1
        return live >= 2
    except Exception:
        return False
    finally:
        w.close()


def health_report(tracks, wall, lines):
    """Три числа, по которым видно, что запись цела. Все четыре поломки 27.08
    были молчаливыми: процессы живы, файлы растут, в логе чисто. Поэтому итог
    каждой расшифровки теперь сам говорит, чему верить."""
    rows, alarms = [], []
    for path, who, off, k in tracks:
        d = duration(path)
        want = wall - off
        lost = 100 * (1 - d / want) if want > 0 else 0.0
        share = live_share(path)
        row = f"{who}: {d/60:.1f} мин из {want/60:.1f}"
        if abs(lost) >= 2:
            row += f" (потеряно {lost:.0f}%)"
        if share is not None:
            row += f", звук в {100*share:.0f}% секунд"
        rows.append(row)
        if lost >= 5:
            alarms.append(f"дорожка «{who}» короче встречи на {lost:.0f}% — "
                          f"проверь ключи записи в record.py")
        if share is not None and share < 0.15:
            alarms.append(f"в дорожке «{who}» звук лишь в {100*share:.0f}% секунд — "
                          f"похоже, источник отвалился (наушники? смена выхода?)")
    # Считаем не любые повторы, а те, что бывают только у петли. Фраза,
    # встретившаяся ДВАЖДЫ, — это обычно эхо из динамиков (одна и та же реплика
    # с двух дорожек) или живой повтор человека; петля же выдаёт одну строку
    # сотнями. Порог «трижды и больше» разводит эти два случая начисто.
    keys = [" ".join(_norm_words(r[3])) for r in lines if r[3].strip()]
    seen = {}
    for k in keys:
        seen[k] = seen.get(k, 0) + 1
    looped = sum(1 for k in keys if seen[k] >= 3)
    rep = 100 * looped / len(keys) if keys else 0.0
    rows.append(f"строк из повторов: {rep:.1f}%")
    if rep > 10:
        alarms.append(f"{rep:.0f}% строк — повтор одного и того же: модель "
                      f"зацикливалась, расшифровке верить нельзя")
    return rows, alarms


def collapse_loops(lines, limit=2, max_period=4):
    """Схлопывает зацикливание whisper: повторяющийся цикл из 1-4 реплик.

    Страховка на случай, если модель всё-таки уйдёт в петлю (её основную
    причину снимает --max-context 0). Период больше единицы обязателен: 27.08
    на созвоне с Лисиным петля была двухстрочная («…это будет очень полезно» /
    «…для всех, кто будет использовать это»), и фильтр по одинаковым соседям
    поймал бы 8% вместо 92%. Оставляем две копии цикла — человек может дважды
    повторить фразу, но не двести раз, — и режем всё, что дальше.
    """
    keys = [" ".join(_norm_words(r[3])) for r in lines]
    n = len(lines)
    drop = [False] * n
    i = 0
    while i < n:
        found = None
        for period in range(1, max_period + 1):
            if i + 2 * period > n:
                continue
            cycle = keys[i:i + period]
            if not all(cycle) or keys[i + period:i + 2 * period] != cycle:
                continue
            j = i + period
            while j + period <= n and keys[j:j + period] == cycle:
                j += period
            if found is None or j - i > found[1] - found[0]:
                found = (i, j, period)
        if found:
            s0, e0, period = found
            for k in range(s0 + period * limit, e0):
                drop[k] = True
            i = e0
        else:
            i += 1
    return [r for r, d in zip(lines, drop) if not d], sum(drop)


def note_prompt(name):
    return ""

def publish_openwhispr(*args, **kwargs):
    raise RuntimeError("publishing is not part of Metaxy")

def ask_bridge(*args, **kwargs):
    raise RuntimeError("legacy cloud bridge is not part of Metaxy")

def main():
    ap = argparse.ArgumentParser(
        description="Локальная расшифровка встречи: транскрипт + протокол."
    )
    ap.add_argument("audio", nargs="?",
                    help="файл записи (любой формат, который читает ffmpeg)")
    ap.add_argument("--voicelab", help="завершённая папка VoiceLab: локальный Transcript HQ")
    ap.add_argument("--voicelab-allow-cloud-notes", action="store_true",
                    help="устарело: используйте --voicelab-processor-config")
    ap.add_argument("--voicelab-processor-config", help="JSON конфиг LLM-бэкендов и дополнительных обработчиков VoiceLab")
    ap.add_argument("--voicelab-core-only", action="store_true", help="Только транскрипт звонка без LLM-обработки")
    ap.add_argument("--voicelab-test-fixture", help=argparse.SUPPRESS)
    ap.add_argument("--voicelab-test-skip-processors", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--session", default=None,
                    help="папка записи от record.py: me.wav + them.wav двумя треками")
    ap.add_argument("-o", "--out-dir", default=None,
                    help="куда класть результат (по умолчанию рядом с записью)")
    ap.add_argument("-l", "--language", default="ru",
                    help="язык записи; 'auto' только если язык заранее неизвестен")
    ap.add_argument("-m", "--model", default=DEFAULT_MODEL,
                    help="ggml-large-v3.bin (точнее) или ggml-large-v3-turbo.bin (быстрее)")
    ap.add_argument("-s", "--speakers", type=int, default=0,
                    metavar="N",
                    help="число говорящих: в --voicelab 0 определяет автоматически; "
                         "для двух исходных треков N включает владельца, "
                         "для смешанного импорта N — все голоса. "
                         "В legacy --session 0 означает один удалённый голос")
    ap.add_argument("--no-diarize", action="store_true", help="без разметки говорящих")
    ap.add_argument("--keep-echo", action="store_true",
                    help="не убирать из моего трека реплики, пойманные микрофоном с колонок")
    ap.add_argument("--no-notes", action="store_true", help="без протокола в legacy-режимах; в --voicelab clean/review обязательны")
    ap.add_argument("--reprocess", action="store_true",
                    help="пересобрать .transcript.md без whisper: имена, склейка, утечка, ремонт")
    ap.add_argument("--no-repair", action="store_true",
                    help="не чинить ASR словарём после расшифровки")
    ap.add_argument("--action", default="Протокол встречи (RU)",
                    help="какое действие OpenWhispr взять как промпт заметки")
    ap.add_argument("--notes-model", default="claude-sonnet-5")
    args = ap.parse_args()

    if args.voicelab:
        from voicelab import run_cli
        return run_cli(args, sys.modules[__name__])
    ap.error("Metaxy requires --voicelab <session-folder>")

if __name__ == "__main__":
    sys.exit(main())
