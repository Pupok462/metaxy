#!/usr/bin/env python3
"""Reproduce neutral public fixtures with eSpeak NG 1.52.0 and ffmpeg.

Run explicitly; not part of a normal build. No microphone, cloud or cloned voice.
Use --output to compare in a scratch directory before replacing resource files.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import wave

ROOT = Path(__file__).resolve().parents[1]
QUESTION_RU = 'Можете объяснить, почему вы выбрали эту архитектуру?'
QUESTION_EN = 'Could you explain why you chose this architecture?'
MONOLOGUE = '''В январе мы начинаем учебный проект. Это вымышленный рассказ для проверки перевода речи. Здесь нет настоящих имён, встреч или личной информации. Сначала команда обсуждает задачу и выбирает простую архитектуру. Один компонент получает данные, другой проверяет их, а третий показывает результат. Важно сохранить исходный материал и отдельно записать все изменения. Если возникает ошибка, нужно объяснить причину и предложить понятный следующий шаг. В четверг мы проводим небольшую проверку. Каждый участник задаёт вопрос и получает время для ответа. Мы сравниваем несколько вариантов, измеряем задержку и проверяем, что длинные предложения не теряют смысл. Затем делаем паузу, пересматриваем план и продолжаем работу. Никто не обязан соглашаться с первым предложением. Полезно сначала уточнить ограничения и только потом выбирать решение. Для этой проверки достаточно обычной синтетической речи. Она не изображает голос конкретного человека и не содержит запись разговора. Мы проверяем начало, середину и конец сообщения. В конце нужно убедиться, что последняя фраза тоже переведена полностью. В сентябре команда возвращается к результатам учебного проекта и обсуждает, какие изменения стоит сохранить. Это завершение вымышленного рассказа.'''

def run(*args: str) -> None:
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)

def write_wave(path: Path, data: bytes, rate: int) -> None:
    # Canonical 44-byte PCM WAV header: LiveSwitchSmoke consumes this format.
    with wave.open(str(path), 'wb') as out:
        out.setnchannels(1); out.setsampwidth(2); out.setframerate(rate)
        out.writeframes(data)

def generate(output: Path) -> None:
    version = subprocess.check_output(['espeak-ng', '--version'], text=True).splitlines()[0]
    if '1.52.0 ' not in version:
        raise ValueError('Use eSpeak NG 1.52.0 for these published fixture inputs')
    output.mkdir(parents=True, exist_ok=True)
    entries = []
    with tempfile.TemporaryDirectory(prefix='metaxy-fixtures-') as tmp:
        for name, voice, text, speed in (
            ('ProviderSmoke-ru.pcm', 'ru', QUESTION_RU, 155),
            ('ProviderSmoke-en.pcm', 'en-us', QUESTION_EN, 155),
            ('Monologue-ru.pcm', 'ru', MONOLOGUE, 155),
            ('SwitchSmoke.wav', 'ru', QUESTION_RU, 155),
        ):
            wav = Path(tmp) / 'speech.wav'; pcm = Path(tmp) / 'speech.pcm'
            subprocess.run(['espeak-ng', '-v', voice, '-s', str(speed), '-p', '50', '-a', '90', '-w', str(wav), '--stdin'], input=text, text=True, check=True)
            run('ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-i', str(wav), '-ar', '24000', '-ac', '1', '-f', 's16le', str(pcm))
            data = pcm.read_bytes()
            if name == 'Monologue-ru.pcm':
                if len(data) > 48_000 * 100:
                    raise ValueError('Monologue exceeds the 100-second fixture contract')
                data += bytes(max(0, 48_000 * 65 - len(data)))
            elif not 48_000 < len(data) < 48_000 * 10:
                raise ValueError(f'{name}: expected 1–10 seconds')
            target = output / name
            if name.endswith('.wav'): write_wave(target, data, 24000)
            else: target.write_bytes(data)
            entries.append({'file': name, 'origin': 'eSpeak NG 1.52.0; neutral original text', 'voice': voice,
                            'speed': speed, 'pitch': 50, 'amplitude': 90, 'text': text,
                            'sampleRate': 24000, 'durationSeconds': len(data) / 48000})
    for name, frequencies in (('drop-on.wav', (540, 810)), ('drop-off.wav', (810, 540))):
        rate = 48000; count = int(rate * .16)
        samples = []
        for i in range(count):
            t = i / rate; half = min(1, int(t / .08))
            local = (t % .08) / .08
            envelope = math.sin(math.pi * local) ** 2
            samples.append(int(2400 * envelope * math.sin(2 * math.pi * frequencies[half] * t)))
        write_wave(output / name, struct.pack('<' + 'h' * len(samples), *samples), rate)
        entries.append({'file': name, 'origin': 'original mathematical sine tones; no sampled recording', 'sampleRate': rate, 'durationSeconds': .16})
    for entry in entries:
        entry['sha256'] = hashlib.sha256((output / entry['file']).read_bytes()).hexdigest()
    ffmpeg = subprocess.check_output(['ffmpeg', '-version'], text=True).splitlines()[0]
    ledger = {'schemaVersion': 1, 'license': 'GPL-3.0-only', 'generator': 'scripts/generate_test_audio.py',
              'engine': 'eSpeak NG 1.52.0 (GPL-3.0-or-later; not bundled)',
              'resampler': ffmpeg, 'format': 'mono signed 16-bit little-endian; WAV is canonical PCM', 'fixtures': entries}
    (output / 'TestAudioProvenance.json').write_text(json.dumps(ledger, ensure_ascii=False, indent=2) + '\n')
    print(f'Generated {len(entries)} synthetic fixtures in {output}')

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    generate(parser.parse_args().output)
