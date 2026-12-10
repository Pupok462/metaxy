#!/usr/bin/env python3
"""Сверка движков на живом голосе Владимира.

Публичные бенчмарки меряют дикторов, читающих Википедию. У Владимира речь
другая: русская, быстрая, вперемешку с английскими терминами и фамилиями. На
FLEURS GigaAM выигрывает у whisper (1.9% против 2.2%), но там почти нет
латиницы — а именно на ней движки и расходятся. Решает эту задачу только запись
его собственного голоса с его собственной лексикой.

Как пользоваться:
    calibrate            прочитать текст на экране вслух, Enter — стоп
    calibrate --free     говорить свободно, WER не считается — только сравнение

Эталон подобран так, чтобы в нём были ровно те слова, на которых движки
ошибаются: аббревиатуры, названия инструментов, фамилии.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import transcribe as T  # noqa: E402
from pipeline import PERSONALIZATION

BIN = T.BIN
PARAKEET_MODELS = os.path.expanduser("~/.cache/openwhispr/parakeet-models")
GIGA_DIR = os.environ.get(
    "GIGAAM_DIR",
    os.path.expanduser("~/.cache/openwhispr/parakeet-models/gigaam-v3"),
)

SCRIPT = PERSONALIZATION.get("calibration_script", 'Так, давай по делу. По GEO у нас сейчас основная задача — чтобы\nассистенты нас цитировали, поэтому нужен аудит и разметка JSON-LD, плюс\nllms.txt на домене. Семантику я собираю через Вордстат, а лиды ищу в LinkedIn.\nClaude Code использую каждый день, MCP-серверы подключены, RAG пока не трогаю —\nэмбеддинги там не нужны. С Ивановым из ECTEM обсуждали академию, Петрова\nберём третьим. По Artmodule ждём договор. В сообществе HegAI есть подходящие\nлюди, но конверсия там ниже, чем я ожидал. Открытый вопрос — цена: тридцать\nтысяч он называет нормальной, шестьдесят уже дорого.')


def norm(s):
    return re.sub(r"[^\w\s]", " ", s.lower().replace("ё", "е")).split()


def wer(ref, hyp):
    r, h = norm(ref), norm(hyp)
    d = [[0] * (len(h) + 1) for _ in range(len(r) + 1)]
    for i in range(len(r) + 1):
        d[i][0] = i
    for j in range(len(h) + 1):
        d[0][j] = j
    for i in range(1, len(r) + 1):
        for j in range(1, len(h) + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1,
                          d[i - 1][j - 1] + (r[i - 1] != h[j - 1]))
    return 100.0 * d[len(r)][len(h)] / max(len(r), 1)


TERMS = PERSONALIZATION.get("calibration_terms", ['GEO', 'JSON-LD', 'llms.txt', 'Вордстат', 'LinkedIn', 'Claude Code', 'MCP', 'RAG', 'эмбеддинги', 'ECTEM', 'Artmodule', 'HegAI'])


def term_hits(text):
    low = text.lower()
    return [t for t in TERMS if t.lower() in low]


def record(path, seconds=None):
    """Пишем только микрофон: калибруется голос Владимира, не звук звонка."""
    idx, name = __import__("record").find_mic()
    if idx is None:
        T.die("не нашёл микрофон")
    print(f"микрофон: [{idx}] {name}\n")
    print("=" * 68)
    print(SCRIPT.strip())
    print("=" * 68)
    print("\nчитай вслух в обычном темпе. Enter — закончить.\n")
    proc = subprocess.Popen(
        [T.ffmpeg(), "-y", "-loglevel", "error", "-f", "avfoundation",
         "-i", f":{idx}", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", path],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    t0 = time.time()
    try:
        input()
    except (EOFError, KeyboardInterrupt):
        pass
    try:
        proc.stdin.write(b"q")
        proc.stdin.flush()
        proc.wait(timeout=8)
    except Exception:
        proc.terminate()
    return time.time() - t0


class Sherpa:
    def __init__(self, model_dir, port=None):
        self.dir = model_dir
        self.port = port or T.free_port()
        enc = os.path.join(model_dir, "encoder.int8.onnx")
        dec = os.path.join(model_dir, "decoder.onnx")
        if not os.path.exists(dec):
            dec = os.path.join(model_dir, "decoder.int8.onnx")
        joi = os.path.join(model_dir, "joiner.onnx")
        if not os.path.exists(joi):
            joi = os.path.join(model_dir, "joiner.int8.onnx")
        self.proc = subprocess.Popen(
            [f"{BIN}/sherpa-onnx-ws-darwin-arm64",
             f"--tokens={os.path.join(model_dir, 'tokens.txt')}",
             f"--encoder={enc}", f"--decoder={dec}", f"--joiner={joi}",
             f"--port={self.port}", "--num-threads=6"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        time.sleep(18)

    def run(self, wav):
        out = subprocess.run(
            [sys.executable, os.path.join(HERE, "sherpa_client.py"),
             "offline", str(self.port), wav],
            capture_output=True, text=True, timeout=600)
        if out.returncode != 0 or not out.stdout.strip():
            return ""
        return json.loads(out.stdout)["text"].strip()

    def close(self):
        self.proc.terminate()


def main():
    ap = argparse.ArgumentParser(description="Сверка движков на живом голосе.")
    ap.add_argument("--free", action="store_true",
                    help="свободная речь: WER не считается, только сравнение выводов")
    ap.add_argument("--wav", default=None, help="взять готовую запись, не писать новую")
    args = ap.parse_args()

    tmpdir = tempfile.mkdtemp(prefix="calibrate-")
    wav = args.wav or os.path.join(tmpdir, "voice.wav")
    if not args.wav:
        if args.free:
            global SCRIPT
            SCRIPT = ("Говори свободно про текущую работу минуту-полторы: "
                      "что делаешь, с кем, какими инструментами.")
        secs = record(wav)
        print(f"записано {secs:.0f}с\n")
    peak, dur = 0, 0
    try:
        import wave, array
        with wave.open(wav) as w:
            dur = w.getnframes() / w.getframerate()
            a = array.array("h")
            a.frombytes(w.readframes(w.getnframes()))
            peak = max(abs(x) for x in a) if a else 0
    except Exception:
        pass
    if peak < 200:
        T.die("микрофон записал тишину — проверь разрешение и что не выключен mute")
    print(f"запись: {dur:.0f}с, пик {peak}\n")

    dic = T.dictionary()
    results = {}

    srv = T.WhisperServer("ggml-large-v3.bin", "ru")
    try:
        srv.wait_ready()
        t0 = time.time()
        results["whisper large-v3 + словарь"] = (
            (srv.transcribe(wav, "ru", dic).get("text") or "").strip(), time.time() - t0)
        t0 = time.time()
        results["whisper large-v3 без словаря"] = (
            (srv.transcribe(wav, "ru", None).get("text") or "").strip(), time.time() - t0)
    finally:
        srv.close()

    for label, path in (("GigaAM v3", GIGA_DIR),
                        ("parakeet-tdt-v3",
                         os.path.join(PARAKEET_MODELS, "parakeet-tdt-0.6b-v3"))):
        if not os.path.isdir(path):
            print(f"(пропускаю {label}: нет {path})")
            continue
        s = Sherpa(path)
        try:
            t0 = time.time()
            results[label] = (s.run(wav), time.time() - t0)
        finally:
            s.close()

    print("\n" + "=" * 70)
    for name, (text, took) in results.items():
        hits = term_hits(text)
        line = f"{name:30s} {took:5.1f}с"
        if not args.free:
            line += f"  WER {wer(SCRIPT, text):5.1f}%"
        line += f"  терминов {len(hits)}/{len(TERMS)}"
        print(line)
        print(f"    {text[:300]}")
        missed = [t for t in TERMS if t not in hits]
        if missed and not args.free:
            print(f"    не распознал: {', '.join(missed)}")
        print()
    print(f"запись осталась тут: {wav}")


if __name__ == "__main__":
    main()
