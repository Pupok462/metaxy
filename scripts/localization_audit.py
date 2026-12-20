#!/usr/bin/env python3
"""Inventory Russian Swift literals and verify the bundled interface catalog.

Run with --report for a source-location inventory. Speech prompts, transcripts,
fixtures, language recognition patterns and technical glossaries are data, not UI.
Interpolation is normalized to numbered placeholders without evaluating Swift.
"""
from __future__ import annotations

import argparse
import collections
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / 'VoiceLabSource/Resources/Localizations.json'
LANGUAGES = ['ru', 'en', 'es', 'fr', 'de', 'pt', 'it', 'zh-Hans', 'ja', 'ko']
DATA_FILES = {'TechnicalGlossary.swift', 'SpeechActGuard.swift', 'RecordingReview.swift'}
PROTECTED_NAMES = ('OpenAI', 'ElevenLabs', 'Metaxy', 'BlackHole', 'Whisper', 'Zoom',
                   'Chrome', 'Apple', 'macOS', 'Google', 'Deepgram', 'Soniox',
                   'AssemblyAI', 'DeepL', 'OpenRouter', 'Pinch', 'Pinch Relay 2',
                   'Teams', 'Meet', 'GPT', 'ChatGPT', 'Python', 'WebSocket')


def literals(source: str):
    """Yield (start, end, decoded template, interpolation expressions)."""
    n = len(source)

    def string(start):
        i = start
        while i < n and source[i] == '#':
            i += 1
        hashes = source[start:i]
        if i >= n or source[i] != '"':
            return None
        quote = '"""' if source.startswith('"""', i) else '"'
        i += len(quote)
        close, escape = quote + hashes, '\\' + hashes
        value, arguments = [], []
        while i < n:
            if source.startswith(close, i):
                return i + len(close), ''.join(value), arguments
            if source.startswith(escape + '(', i):
                begin = i + len(escape) + 1
                j, depth = begin, 1
                while j < n and depth:
                    nested = string(j) if source[j] in '"#' else None
                    if nested:
                        j = nested[0]
                        continue
                    if source[j] == '(':
                        depth += 1
                    elif source[j] == ')':
                        depth -= 1
                    j += 1
                value.append('{' + str(len(arguments)) + '}')
                arguments.append(source[begin:j-1])
                i = j
            elif source.startswith(escape, i):
                i += len(escape)
                if i < n:
                    value.append({'n':'\n', 't':'\t', 'r':'\r', '0':'\0'}.get(source[i], source[i]))
                    i += 1
            else:
                value.append(source[i])
                i += 1
        return None

    i = 0
    while i < n:
        if source.startswith('//', i):
            end = source.find('\n', i)
            i = end if end >= 0 else n
        elif source.startswith('/*', i):
            depth, i = 1, i + 2
            while i < n and depth:
                if source.startswith('/*', i):
                    depth, i = depth + 1, i + 2
                elif source.startswith('*/', i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
        elif source[i] in '"#' and (result := string(i)):
            end, value, arguments = result
            yield i, end, value, arguments
            search = i
            for argument in arguments:
                offset = source.find(argument, search, end)
                if offset >= 0:
                    for a, b, v, args in literals(argument):
                        yield offset + a, offset + b, v, args
                    search = offset + len(argument)
            i = end
        else:
            i += 1


def inventory():
    for path in sorted((ROOT / 'VoiceLabSource/Sources').glob('*.swift')):
        if any(word in path.stem for word in ('Tests', 'Smoke', 'Benchmark')) or path.name == 'SelfTests.swift':
            continue
        source = path.read_text()
        for start, end, value, arguments in literals(source):
            if not re.search('[А-Яа-яЁё]', value):
                continue
            line = source.count('\n', 0, start) + 1
            context = source[source.rfind('\n', 0, start)+1:source.find('\n', end)]
            reason = None
            if path.name in DATA_FILES:
                reason = 'speech or transcript data'
            elif path.name == 'AppLocalization.swift':
                reason = 'native language names and language selector'
            elif path.name == 'App.swift' and line >= 420:
                reason = 'command-line fixture or diagnostic'
            elif path.name == 'MeetingDetection.swift' and line >= 220:
                reason = 'call detection patterns'
            elif path.name == 'AudioBackend.swift' and line < 40:
                reason = 'device recognition patterns'
            elif path.name == 'LiveCaptionStack.swift' and line < 50:
                reason = 'speech punctuation patterns'
            elif path.name == 'NotebookReview.swift' and value.lstrip().startswith('Ты тренер'):
                reason = 'review model instructions'
            elif path.name == 'FileDrop.swift' and value == 'Транскрипт.md':
                reason = 'stable storage filename'
            elif path.name == 'TranscriptHQ.swift' and value in {'Материалы/.exports.json', 'Материалы/Разбор переводов.md', 'Разбор переводов.md'}:
                reason = 'stable storage filename'
            elif path.name == 'MeetingRecordingImport.swift' and value in {'Импорт-', 'Исходник.'}:
                reason = 'stable storage filename'
            elif path.name in {'Realtime.swift', 'Cascade.swift', 'StreamingProviders.swift'} and len(value) > 500:
                reason = 'speech model instructions'
            elif 'regularExpression' in context or value.startswith(('(?', '^')):
                reason = 'recognition pattern'
            yield {'file':str(path.relative_to(ROOT)), 'line':line, 'source':value,
                   'arguments':arguments, 'excluded':reason}


def placeholders(value):
    return collections.Counter(re.findall(r'\{[0-9]+\}', value))


def printf_tokens(value):
    return re.findall(r'(?<!%)%[-+0#]*\d*(?:\.\d+)?[diufFeEgG@]', value)


def check(catalog):
    errors = []
    if catalog['languages'] != LANGUAGES:
        errors.append('Language order differs from AppLanguage.allCases')
    for key, values in catalog['entries'].items():
        if len(values) != len(LANGUAGES) or any(not isinstance(v, str) or not v for v in values):
            errors.append(f'Incomplete translation: {key!r}')
        elif values[0] != key or any(placeholders(v) != placeholders(key) for v in values):
            errors.append(f'Changed source or interpolation placeholders: {key!r}')
        elif any(printf_tokens(v) != printf_tokens(key) for v in values):
            errors.append(f'Changed diagnostic format tokens: {key!r}')
        for name in PROTECTED_NAMES:
            if re.search(r'(?<!\w)' + re.escape(name) + r'(?!\w)', key):
                for language, value in zip(LANGUAGES, values):
                    if name not in value:
                        errors.append(f'Changed product name {name!r} in {language}: {key!r}')
    for language in LANGUAGES:
        path = ROOT / f'VoiceLabSource/Resources/{language}.lproj/InfoPlist.strings'
        if not path.is_file():
            errors.append(f'Missing system permission localization: {language}')
        elif not all(key in path.read_text() for key in ('NSMicrophoneUsageDescription',
                         'NSAudioCaptureUsageDescription', 'NSScreenCaptureUsageDescription')):
            errors.append(f'Incomplete system permission localization: {language}')
    for item in inventory():
        if not item['excluded'] and item['source'] not in catalog['entries']:
            errors.append(f"{item['file']}:{item['line']}: missing {item['source']!r}")
    # A catalog entry alone cannot translate a control that bypasses L10n.
    controls = re.compile(r'\b(Text|Button|Toggle|Picker|Label|help|accessibilityLabel|accessibilityHint)\s*\(\s*"([^"\n]*)')
    for path in (ROOT / 'VoiceLabSource/Sources').glob('*.swift'):
        if any(word in path.stem for word in ('Tests', 'Smoke', 'Benchmark')) or path.name == 'SelfTests.swift':
            continue
        source = path.read_text()
        for match in controls.finditer(source):
            if re.search('[А-Яа-яЁё]', match[2]):
                line = source.count('\n', 0, match.start()) + 1
                errors.append(f'{path.relative_to(ROOT)}:{line}: {match[1]} bypasses L10n')
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    catalog = json.loads(CATALOG.read_text())
    items = list(inventory())
    if args.report:
        args.report.write_text(json.dumps(items, ensure_ascii=False, indent=2) + '\n')
    errors = check(catalog)
    for error in errors:
        print(error)
    print(f"Localization: {len(catalog['entries'])} entries × {len(LANGUAGES)} languages; "
          f"{len(items)} source mentions, {sum(bool(i['excluded']) for i in items)} data exclusions; {len(errors)} errors")
    return bool(errors)


if __name__ == '__main__':
    raise SystemExit(main())
