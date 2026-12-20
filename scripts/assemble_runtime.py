#!/usr/bin/env python3
"""Prepare the model-free application runtime from verified public inputs.

Downloads are cached by digest. Nothing is installed in /Applications or HAL.
Only portable Python is downloaded. Providers and models are managed by the user.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / 'scripts/runtime-lock.json'
MACHO_MAGIC = (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf')
PYTHON_LAYOUT = 'service-v1'
# Only trim the newly extracted, pinned service runtime, never a user's Python.
# Keep the standard library and extension modules used by the file/API backend.
PYTHON_EXCLUSIONS = (
    'include', 'lib/pkgconfig', '**/*.a',
    'bin/pip*', 'bin/idle3*', 'bin/python*-config',
    'lib/python3.12/config-*', 'lib/python3.12/ensurepip',
    'lib/python3.12/idlelib', 'lib/python3.12/tkinter',
    'lib/python3.12/site-packages/pip', 'lib/python3.12/site-packages/pip-*.dist-info',
    'lib/python3.12/lib-dynload/_tkinter.*.so',
    'lib/libtcl*.dylib', 'lib/tcl[0-9]*', 'lib/tk[0-9]*',
    'lib/itcl[0-9]*', 'lib/thread[0-9]*',
)


def version_tuple(value):
    if not re.fullmatch(r'\d+(?:\.\d+){0,2}', value):
        raise ValueError('Invalid macOS version: ' + value)
    return tuple(int(part) for part in value.split('.')) + (0,) * (3 - len(value.split('.')))


def minimum_macos(root):
    """Derive deployment requirements from every bundled Mach-O, including dlopen libraries."""
    minimum = '15.0'
    for path in root.rglob('*'):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open('rb') as stream:
            if stream.read(4) not in MACHO_MAGIC:
                continue
        commands = subprocess.check_output(['/usr/bin/otool', '-l', str(path)], text=True)
        versions = re.findall(r'^\s*minos\s+(\d+(?:\.\d+){0,2})\s*$', commands, re.MULTILINE)
        versions += re.findall(r'cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\d+(?:\.\d+){0,2})', commands)
        if not versions:
            raise ValueError('Missing macOS deployment target: ' + str(path))
        minimum = max([minimum, *versions], key=version_tuple)
    return minimum


def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for chunk in iter(lambda: stream.read(8 * 1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def run(*args, **kwargs):
    return subprocess.run([str(a) for a in args], check=True, **kwargs)


def clone(source, destination):
    """APFS clone when possible; preserve ordinary file behavior elsewhere."""
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    result = subprocess.run(['/bin/cp', '-c', str(source), str(destination)], capture_output=True)
    if result.returncode:
        shutil.copy2(source, destination)
    return str(destination)


def fetch(name, asset, cache):
    path = cache / name
    if path.is_file() and sha(path) == asset['sha256']:
        return path
    # Never execute or extract an unverified cached/downloaded input.
    partial = cache / (name + '.part')
    run('/usr/bin/curl', '--fail', '--location', '--proto', '=https', '--proto-redir', '=https', '--tlsv1.2',
        '--retry', '3', '--continue-at', '-', '--output', partial, asset['url'])
    if sha(partial) != asset['sha256']:
        raise ValueError('SHA-256 mismatch: ' + name + '; cached partial retained for inspection')
    partial.replace(path)
    return path


def extract(archive, destination):
    destination.mkdir(parents=True)
    with tarfile.open(archive) as source:
        # Python 3.12's data filter rejects traversal, devices and escaping links.
        source.extractall(destination, filter='data')
    roots = list(destination.iterdir())
    if len(roots) != 1 or not roots[0].is_dir():
        raise ValueError('Expected one archive root')
    return roots[0]


def prune_python(destination):
    """Remove build/package-manager/Tk tools from a new runtime; retain notices."""
    python = destination / 'python'
    for pattern in PYTHON_EXCLUSIONS:
        for path in sorted(python.glob(pattern)):
            if path.is_dir() and not path.is_symlink():
                for notice in path.rglob('*'):
                    if (notice.is_file() and not notice.is_symlink()
                            and any(word in notice.name.lower()
                                    for word in ('licens', 'copying', 'copyright', 'notice', 'authors'))):
                        target = python / 'licenses/omitted-components' / notice.relative_to(python)
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(notice, target)
                shutil.rmtree(path)
            else:
                path.unlink()


def assemble(destination, cache):
    """Only Python for the API/file pipeline. No models, inference engines or package managers."""
    lock = json.loads(LOCK.read_text())
    archive = fetch('python', lock['assets']['python'], cache)
    destination.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='metaxy-runtime-', dir=destination.parent) as temporary:
        work = Path(temporary)
        python = extract(archive, work / 'python')
        shutil.copytree(python, destination / 'python', symlinks=True, copy_function=clone)
        prune_python(destination)
        finalize(destination, lock, work / 'empty-home')


def finalize(destination, lock, empty_home):
    for path in destination.rglob('*'):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open('rb') as stream:
            magic = stream.read(4)
        if magic in MACHO_MAGIC:
            run('codesign', '--force', '--sign', '-', path, capture_output=True)
    environment = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(empty_home),
                   'TMPDIR': tempfile.gettempdir()}
    empty_home.mkdir(exist_ok=True)
    run(destination / 'python/bin/python3', '-I', '-B', '-c',
        'import ssl,sqlite3,asyncio,urllib.request,ctypes,concurrent.futures,multiprocessing; '
        'print("Bundled Python OK")', env=environment)
    shutil.copy2(LOCK, destination / 'runtime-lock.json')
    manifest = {'schema_version': 1, 'profile': 'application-macos-arm64',
                'python_available': True, 'models_included': False,
                'python_layout': PYTHON_LAYOUT,
                'minimum_macos': minimum_macos(destination), 'assets': lock['assets'],
                'files': {p.relative_to(destination).as_posix(): sha(p) for p in sorted(destination.rglob('*'))
                          if p.is_file() and p.relative_to(destination).as_posix() not in ('app-runtime.json', 'runtime.json')}}
    (destination / 'app-runtime.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print('Application runtime verified (no models):', destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--cache', type=Path, default=Path.home() / 'Library/Caches/Metaxy/installer')
    args = parser.parse_args()
    if args.output.exists():
        parser.error('Choose a new runtime output; existing contents are preserved')
    args.cache.mkdir(parents=True, exist_ok=True)
    assemble(args.output.resolve(), args.cache.resolve())


if __name__ == '__main__':
    main()
