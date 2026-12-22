#!/usr/bin/env python3
"""Explicit source publication boundary for archives, CI and local checks.

This is a guardrail, not a replacement for reviewing a public Git diff.
Only approved source files and fixed synthetic fixtures may be exported.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REQUIRED = (
    '.gitignore', '.gitattributes', '.editorconfig', 'agentsmesh.yaml', '.agentsmesh/rules/_root.md', 'README.md', 'DESIGN.md', 'CHANGELOG.md',
    'CONTRIBUTING.md', 'SECURITY.md', 'LICENSE', 'README.ru.md', 'THIRD_PARTY_NOTICES.md', 'Makefile', 'Install_BlackHole.command', 'install.sh',
    'MetaxyNativeDriver/LICENSE', 'VoiceLabSource/build.sh', 'VoiceLabSource/package-release.sh',
    'VoiceLabSource/prepare-ui-qa.sh', 'VoiceLabSource/Tools/GenerateOrbitIcon.swift',
    'VoiceLabSource/Tools/generate-orbit-icon.sh', 'VoiceLabSource/Resources/Monologue-ru.pcm',
    'VoiceLabSource/Resources/ProviderSmoke-ru.pcm', 'VoiceLabSource/Resources/ProviderSmoke-en.pcm',
    'VoiceLabSource/Resources/drop-on.wav', 'VoiceLabSource/Resources/drop-off.wav',
    'VoiceLabSource/Resources/SwitchSmoke.wav', 'VoiceLabSource/Resources/Metaxy.icns',
    'VoiceLabSource/Resources/Orbit.svg', 'VoiceLabSource/Resources/Orbit-Blue.svg',
    'VoiceLabSource/Resources/Metaxy-Black.icns', 'docs/assets/Orbit.png', 'docs/assets/Orbit-Black.png',
    'VoiceLabSource/Resources/Localizations.json',
    'VoiceLabSource/Resources/SileroVAD.mlmodel', 'VoiceLabSource/Resources/SileroVAD.json',
    'VoiceLabSource/Resources/SileroVAD-LICENSE.txt',
    'scripts/public_source.py', 'scripts/review_monitor.py', '.github/workflows/ci.yml',
    'VoiceLabSource/Resources/TestAudioProvenance.json', 'scripts/generate_test_audio.py',
)
OPTIONAL = ('LICENSE.md', 'docs/assets/metaxy-interface.png', 'docs/assets/social-preview.png',
            'docs/assets/metaxy-demo.jpg',
            'docs/assets/metaxy-conversations-en.png',
            'docs/assets/metaxy-orbiz-en.gif',
            'docs/assets/metaxy-captions-en.png',
            'docs/assets/metaxy-captions-en.gif',
            'docs/assets/metaxy-files-en.png',
            'docs/assets/metaxy-api-en.png',
            'docs/assets/metaxy-meetings-en.png',
            'docs/assets/metaxy-meetings-ru.png',
            'docs/assets/metaxy-conversations-ru.png',
            'docs/assets/metaxy-captions-ru.png',
            'docs/assets/metaxy-files-ru.png',
            'docs/assets/metaxy-api-ru.png')
PATTERNS = ('VoiceLabSource/Sources/*.swift', 'VoiceLabSource/Resources/*.lproj/InfoPlist.strings', 'VoiceLabSource/Transcriber/*.py',
            'VoiceLabSource/Transcriber/*.md', 'VoiceLabSource/Transcriber/processors/*/*.json',
            'VoiceLabSource/Transcriber/processors/*/*.txt', 'VoiceLabSource/Transcriber/tests/*.py',
            'VoiceLabSource/Transcriber/tests/fixtures/*.md',
            'docs/*.md', 'docs/own-driver/*.md',
            'MetaxyNativeDriver/*.md', 'MetaxyNativeDriver/*.py',
            'MetaxyNativeDriver/include/*.hpp', 'MetaxyNativeDriver/src/*.cpp',
            'MetaxyNativeDriver/tests/*.cpp', 'MetaxyNativeDriver/tests/*.py', 'MetaxyNativeDriver/tools/*.py', 'MetaxyNativeDriver/tools/*.cpp', 'MetaxyNativeDriver/tools/*.mm',
            'MetaxyNativeDriver/resources/*.plist', 'MetaxyNativeDriver/resources/*.json',
            'MetaxyNativeDriver/qa/*.py', 'MetaxyNativeDriver/qa/*.cpp',
            'MetaxyNativeDriver/qa/*.hpp', 'MetaxyNativeDriver/qa/*.md',
            'MetaxyNativeDriver/qa/*.json', 'MetaxyNativeDriver/qa/coverage-revision-03/*.md',
            'MetaxyNativeDriver/tools/lifecycle/*.py', 'MetaxyNativeDriver/tools/lifecycle/*.cpp',
            'MetaxyNativeDriver/tools/lifecycle/*.mm', 'MetaxyNativeDriver/tools/lifecycle/*.md',
            'scripts/*.py', 'scripts/*.json', '.github/workflows/*.yml', '.github/ISSUE_TEMPLATE/*.yml',
            '.github/PULL_REQUEST_TEMPLATE.md', '.github/dependabot.yml', '.github/release.yml')
DRIVER_FILES = ('MetaxyConfig.h', 'GenerateIcon.swift', 'SmokeTest.c', 'build.py',
                'LICENSE', 'README.md', 'UPSTREAM.md', 'upstream/BlackHole.c', 'upstream/VERSION')
TEXT = {'.swift', '.c', '.cpp', '.mm', '.h', '.hpp', '.plist', '.strings', '.py', '.sh', '.command', '.md', '.yml', '.svg', '.json', '.txt', ''}
LOCAL_ONLY_DIRS = frozenset({
    'local-research', 'research', 'experiments', 'local-tests',
    '.runs', '.local-qa', 'output', 'local-archive',
})
SECRET_PATTERNS = {
    'provider token': re.compile(r'\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}'),
    'GitHub token': re.compile(r'\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})'),
    'Google API key': re.compile(r'\bAIza[A-Za-z0-9_-]{35}'),
    'AWS key': re.compile(r'\b(?:AKIA|ASIA)[A-Z0-9]{16}'),
    'private key': re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----'),
    'personal filesystem path': re.compile(r'/Users/[^/\s]+/'),
}


def files(root: Path) -> list[Path]:
    result = {root / name for name in REQUIRED}
    result.update(root / 'MetaxyDriver' / name for name in DRIVER_FILES)
    missing = [str(p.relative_to(root)) for p in result if not p.is_file()]
    if missing:
        raise ValueError(f'Missing publication inputs: {", ".join(sorted(missing))}')
    result.update(root / item for item in OPTIONAL if (root/item).is_file())
    for pattern in PATTERNS:
        result.update(root.glob(pattern))
    # Export also runs without .git (e.g. from a source archive). Never let a
    # broad source glob promote local experiments into a release sidecar.
    return sorted(path for path in result
                  if path.name.casefold() not in {"credentials.json", "local-personalization.json"}
                  and not path.name.casefold().startswith(".env.")
                  and not LOCAL_ONLY_DIRS.intersection(path.relative_to(root).parts[:-1]))


def check(root: Path) -> list[Path]:
    approved = files(root)
    errors = []
    errors.extend(check_audio(root))
    errors.extend(check_vad(root))
    for path in approved:
        rel = str(path.relative_to(root))
        if not path.is_file() or path.is_symlink() or any(p.is_symlink() for p in path.parents if p != root and root in p.parents):
            errors.append(f'{rel}: expected a regular file without symlink ancestors')
            continue
        if path.stat().st_size > 10 * 1024 * 1024:
            errors.append(f'{rel}: exceeds 10 MiB source limit')
        if path.suffix in TEXT and rel != 'scripts/public_source.py':
            for i, line in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
                for description, pattern in SECRET_PATTERNS.items():
                    if pattern.search(line):
                        errors.append(f'{rel}:{i}: possible {description} (value omitted)')
    # If an actual Git repository exists, guard against checked-in ignored files.
    if (root / '.git').exists():
        tracked = subprocess.check_output(['git','-C',str(root),'ls-files','-z']).decode().split('\0')
        allowed = {str(p.relative_to(root)) for p in approved}
        errors += [f'{name}: tracked outside publication allowlist' for name in tracked if name and name not in allowed]
        # Check unignored candidates too, not just already tracked files.
        candidates = subprocess.check_output(['git','-C',str(root),'ls-files','--others','--exclude-standard','-z']).decode().split('\0')
        errors += [f'{name}: unignored outside publication allowlist' for name in candidates if name and name not in allowed]
    if errors:
        raise ValueError('\n'.join(errors))
    return approved


def check_vad(root: Path) -> list[str]:
    """Only this pinned, licensed VAD is bundled; arbitrary models remain excluded."""
    resources = root / 'VoiceLabSource/Resources'
    try:
        ledger = json.loads((resources / 'SileroVAD.json').read_text())
        if ledger['file'] != 'SileroVAD.mlmodel' or ledger['license'] != 'MIT':
            return ['VAD provenance must identify the approved MIT model']
        if hashlib.sha256((resources / ledger['file']).read_bytes()).hexdigest() != ledger['sha256']:
            return ['SileroVAD.mlmodel differs from provenance SHA-256']
        if 'Permission is hereby granted' not in (resources / 'SileroVAD-LICENSE.txt').read_text():
            return ['Silero VAD upstream MIT license is missing']
        return []
    except (OSError, ValueError, KeyError, TypeError) as error:
        return [f'Invalid VAD provenance: {error}']


def check_audio(root: Path) -> list[str]:
    """Reject unrecorded replacements of the fixed public audio fixtures."""
    resources = root / 'VoiceLabSource/Resources'
    expected = {'Monologue-ru.pcm', 'ProviderSmoke-ru.pcm', 'ProviderSmoke-en.pcm',
                'SwitchSmoke.wav', 'drop-on.wav', 'drop-off.wav'}
    try:
        ledger = json.loads((resources / 'TestAudioProvenance.json').read_text())
        entries = ledger['fixtures']
        names = [entry['file'] for entry in entries]
        if len(names) != len(expected) or set(names) != expected:
            return ['Audio provenance must name each approved fixture exactly once']
        return [f'{entry["file"]}: audio differs from provenance SHA-256'
                for entry in entries
                if hashlib.sha256((resources / entry['file']).read_bytes()).hexdigest() != entry['sha256']]
    except (OSError, ValueError, KeyError, TypeError) as error:
        return [f'Invalid audio provenance: {error}']


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest='command', required=True)
    subs.add_parser('check')
    subs.add_parser('list')
    export = subs.add_parser('export')
    export.add_argument('destination', type=Path)
    args = parser.parse_args()
    try:
        approved = check(ROOT)
        if args.command == 'list':
            print('\n'.join(str(p.relative_to(ROOT)) for p in approved))
        elif args.command == 'export':
            dest = args.destination.resolve()
            dest.mkdir(parents=True, exist_ok=True)
            if any(dest.iterdir()):
                raise ValueError('Export destination must be empty')
            for src in approved:
                target = dest / src.relative_to(ROOT)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, target)
        print(f'Publication check: {len(approved)} files, {sum(p.stat().st_size for p in approved):,} bytes', file=sys.stderr)
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
