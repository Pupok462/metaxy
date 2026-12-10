#!/usr/bin/env python3
"""Build, validate and optionally install a complete source-built Metaxy."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import subprocess
import sys

# -I makes the bootstrap independent of Python environment injection.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from assemble_runtime import assemble, sha, version_tuple
from runtime_validation import validate_runtime

ROOT = Path(__file__).resolve().parents[1]


def active_apps():
    """Only inspect process executable names. Never stop someone else's session."""
    processes = subprocess.check_output(['/bin/ps', '-axo', 'pid=,comm='], text=True)
    return [line.strip() for line in processes.splitlines()
            if '/Contents/MacOS/LiveCallTranslator' in line]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--prepare-only', action='store_true')
    parser.add_argument('--runtime', type=Path, help='Reuse a verified complete runtime')
    parser.add_argument('--output', type=Path, help='New output directory')
    parser.add_argument('--cache', type=Path, required=True)
    args = parser.parse_args()
    args.cache.mkdir(parents=True, exist_ok=True)
    output = (args.output or args.cache / ('build-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ'))).resolve()
    output.mkdir(parents=True, exist_ok=False)
    runtime = args.runtime.resolve() if args.runtime else output / 'runtime'
    if not args.runtime:
        assemble(runtime, args.cache.resolve(), Path('/opt/homebrew/bin/brew'))
    manifest = validate_runtime(runtime)
    if version_tuple(platform.mac_ver()[0]) < version_tuple(manifest['minimum_macos']):
        raise SystemExit('This runtime requires macOS ' + manifest['minimum_macos'] + ' or later')
    # Ignore shell aliases, developer wrappers, Python overrides and API keys.
    environment = {key: os.environ[key] for key in ('HOME', 'TMPDIR', 'USER', 'LOGNAME') if key in os.environ}
    environment.update(PATH=str(runtime / 'python/bin') + ':/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin',
                       VOICE_LAB_ASR_RUNTIME=str(runtime), VOICE_LAB_BUILD_APP=str(output / 'Metaxy.app'),
                       PYTHONDONTWRITEBYTECODE='1', LC_ALL='C')
    def run(*command):
        subprocess.run([str(p) for p in command], cwd=ROOT, env=environment, check=True)
    for target in ('verify', 'build', 'test'):
        run('/usr/bin/make', target)
    packages = output / 'installer'
    run(runtime / 'python/bin/python3', ROOT / 'scripts/package_installer.py', '--app', output / 'Metaxy.app',
        '--output', packages, '--require-complete-runtime')
    package = next(packages.glob('*.pkg'))
    receipt = {'status': 'prepared', 'package': str(package), 'sha256': sha(package),
               'runtime_profile': manifest['profile'], 'installed': False,
               'minimum_macos': manifest['minimum_macos'],
               'driver_activation_tested': False, 'notarized': False}
    report = output / 'InstallReport.json'
    report.write_text(json.dumps(receipt, indent=2) + '\n')
    print('\nПроверенный установщик:', package, flush=True)
    if args.prepare_only:
        print('Установка не выполнялась. Приложение и аудиосистема не изменены.')
        return
    if active_apps():
        raise SystemExit('Metaxy сейчас запущен. Заверши сеанс и закрой приложение. '
                         'Пакет сохранён; установи его командой: sudo /usr/sbin/installer -pkg "' + str(package) + '" -target /')
    # The package has no scripts and never restarts Core Audio automatically.
    run('/usr/bin/sudo', '/usr/sbin/installer', '-pkg', package, '-target', '/')
    receipt.update(status='installed-restart-required', installed=True)
    report.write_text(json.dumps(receipt, indent=2) + '\n')
    print('Metaxy и драйвер установлены. Перезагрузи Mac, открой /Applications/Metaxy.app '
          'и выдай запрошенные разрешения macOS. Выбери Metaxy как микрофон в приложении звонка.')


if __name__ == '__main__':
    main()
