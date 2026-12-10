#!/usr/bin/env python3
"""Read-only check that a Metaxy app matches this checkout's build inputs."""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def current_manifest(root: Path) -> str:
    return subprocess.check_output(['zsh', './build.sh', '--manifest'],
                                   cwd=root / 'VoiceLabSource', text=True)


def manifest_entries(text: str, root: Path) -> dict[str, str]:
    entries = {}
    for line in text.splitlines():
        match = re.fullmatch(r'([0-9a-f]{64}) [ *](.+)', line)
        if not match:
            raise ValueError('Invalid build manifest')
        digest, name = match.groups()
        path = (root / 'VoiceLabSource' / name).resolve()
        if not path.is_relative_to(root.resolve()) or name in entries:
            raise ValueError('Unsafe or duplicate build manifest entry')
        entries[name] = digest
    if not entries:
        raise ValueError('Empty build manifest')
    return entries


def differences(expected: dict[str, str], built: dict[str, str]) -> list[str]:
    return sorted(name for name in expected.keys() | built.keys()
                  if expected.get(name) != built.get(name))


def inspect_app(root: Path, app: Path, expected_text: str,
                version: str, number: str) -> tuple[bool, list[str]]:
    metadata = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if metadata.get('CFBundleIdentifier') != 'local.vladimir.livecalltranslator.studio.next':
        raise ValueError('Selected app is not Metaxy')
    built_text = (app / 'Contents/Resources/BuildInputs.sha256').read_text()
    expected = manifest_entries(expected_text, root)
    built = manifest_entries(built_text, root)
    changed = differences(expected, built)
    actual_version = str(metadata.get('CFBundleShortVersionString', '?'))
    actual_number = str(metadata.get('CFBundleVersion', '?'))
    lines = [f'Source: Metaxy {version} ({number})',
             f'App:    Metaxy {actual_version} ({actual_number})',
             f'Source input digest: {hashlib.sha256(expected_text.encode()).hexdigest()}',
             f'App input digest:    {hashlib.sha256(built_text.encode()).hexdigest()}']
    current = not changed and (actual_version, actual_number) == (version, number)
    lines.append('Build matches this checkout.' if current else 'Build differs from this checkout; rebuild before testing or packaging.')
    lines.extend(f'  {name}' for name in changed)
    return current, lines


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=Path(os.environ.get('VOICE_LAB_BUILD_APP', ROOT / 'Metaxy.app')))
    parser.add_argument('--require-current', action='store_true')
    args = parser.parse_args()
    try:
        def source_value(flag: str) -> str:
            return subprocess.check_output(['zsh', './build.sh', flag], cwd=ROOT / 'VoiceLabSource', text=True).strip()
        version = source_value('--version')
        number = source_value('--build-number')
        expected = current_manifest(ROOT)
        if not args.app.exists():
            print(f'Source: Metaxy {version} ({number})\nApp has not been built: {args.app}')
            return int(args.require_current)
        current, lines = inspect_app(ROOT, args.app, expected, version, number)
        print('\n'.join(lines))
        return int(args.require_current and not current)
    except (OSError, ValueError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        print(f'Cannot verify build: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
