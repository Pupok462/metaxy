#!/usr/bin/env python3
"""Prepare the complete, offline macOS runtime from verified public inputs.

Downloads are cached by digest. Nothing is installed in /Applications or HAL.
Homebrew is a build prerequisite for FFmpeg and CMake, not an app prerequisite.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / 'scripts/runtime-lock.json'
MACHO_MAGIC = (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf')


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


def dependencies(path):
    lines = subprocess.check_output(['otool', '-L', str(path)], text=True).splitlines()
    return [line.strip().split(' (', 1)[0] for line in lines if ' (compatibility' in line]


def rpaths(path):
    lines = subprocess.check_output(['otool', '-l', str(path)], text=True).splitlines()
    return [lines[i + 2].strip().split(' ', 2)[1] for i, line in enumerate(lines)
            if line.strip() == 'cmd LC_RPATH']


def system_library(name):
    return name.startswith(('/System/Library/', '/usr/lib/'))


def resolve_library(name, origin):
    if name.startswith('/'):
        return Path(name).resolve(strict=True)
    if name.startswith('@loader_path/'):
        return (origin.parent / name.removeprefix('@loader_path/')).resolve(strict=True)
    if name.startswith('@rpath/'):
        for prefix in rpaths(origin):
            prefix = prefix.replace('@loader_path', str(origin.parent)).replace('@executable_path', str(origin.parent))
            candidate = Path(prefix) / name.removeprefix('@rpath/')
            if candidate.is_file():
                return candidate.resolve()
    raise ValueError('Unresolved runtime library: ' + name)


def bundle_ffmpeg(prefix, destination, brew=Path('/opt/homebrew/bin/brew')):
    """Copy the exact dependency closure; rewrite every non-system load path."""
    ffmpeg = prefix / 'bin/ffmpeg'
    version = subprocess.check_output([str(ffmpeg), '-version'], text=True)
    if '--enable-nonfree' in version:
        raise ValueError('Non-redistributable FFmpeg builds cannot be packaged')
    libraries = destination / 'lib'
    libraries.mkdir(exist_ok=True)
    pending = [(ffmpeg.resolve(), destination / 'ffmpeg'),
               ((prefix / 'bin/ffprobe').resolve(), destination / 'ffprobe')]
    copied, owners = {}, {}
    while pending:
        origin, target = pending.pop()
        if target in copied:
            if copied[target] != origin:
                raise ValueError('Conflicting library basenames: ' + target.name)
            continue
        copied[target] = origin
        clone(origin, target)
        target.chmod(0o755)
        # The Cellar receipt and formula record exact source versions/options.
        parts = origin.parts
        if 'Cellar' in parts:
            index = parts.index('Cellar')
            owner = Path(*parts[:index + 3])
            owners[parts[index + 1]] = owner
        for name in dependencies(origin):
            if system_library(name):
                continue
            dependency = resolve_library(name, origin)
            # A dylib's own ID is also present in otool -L.
            if dependency == origin:
                continue
            installed = libraries / dependency.name
            pending.append((dependency, installed))
            relative = '@loader_path/' + ('lib/' if target.parent == destination else '') + installed.name
            run('install_name_tool', '-change', name, relative, target, capture_output=True)
        # Modern Homebrew sdl2-compat loads SDL3 with dlopen, so it is absent
        # from otool -L. Its loader-relative name must be preserved as an alias.
        if origin.name.startswith('libSDL2') and b'libSDL3.dylib' in origin.read_bytes():
            sdl3_prefix = Path(subprocess.check_output([str(brew), '--prefix', 'sdl3'], text=True).strip())
            pending.append(((sdl3_prefix / 'lib/libSDL3.dylib').resolve(), libraries / 'libSDL3.dylib'))
        if target.suffix == '.dylib':
            run('install_name_tool', '-id', '@rpath/' + target.name, target, capture_output=True)
        for name in rpaths(origin):
            if name.startswith('/') and not system_library(name):
                run('install_name_tool', '-delete_rpath', name, target, capture_output=True)
    provenance = destination / 'licenses/homebrew'
    provenance.mkdir(parents=True, exist_ok=True)
    inventory = {}
    for name, owner in sorted(owners.items()):
        folder = provenance / name
        folder.mkdir(exist_ok=True)
        for source in list(owner.glob('INSTALL_RECEIPT.json')) + list(owner.glob('.brew/*.rb')):
            shutil.copy2(source, folder / source.name)
        for source in owner.rglob('*'):
            if source.is_file() and source.name.upper().startswith(('LICENSE', 'COPYING', 'NOTICE')):
                target = folder / source.relative_to(owner)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, target)
        inventory[name] = {'version': owner.name, 'formula': name,
                           'source_instructions': 'See bundled .rb formula and INSTALL_RECEIPT.json; brew fetch --build-from-source ' + name}
    (destination / 'ffmpeg.LICENSE').write_text('FFmpeg: GPL version 3 or later in this configuration. '
        'Dependency licenses, exact receipts and corresponding source recipes: licenses/homebrew/.\n')
    return {'ffmpeg_version': version.splitlines()[0], 'homebrew_components': inventory}


def assemble(destination, cache, brew):
    lock = json.loads(LOCK.read_text())
    assets = {name: fetch(name, item, cache) for name, item in lock['assets'].items()}
    destination.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='metaxy-runtime-', dir=destination.parent) as temporary:
        work = Path(temporary)
        python = extract(assets['python'], work / 'python')
        shutil.copytree(python, destination / 'python', symlinks=True, copy_function=clone)
        # No headers/static libraries or package manager are used at runtime.
        # Their source archive remains pinned in runtime-lock.json.
        for path in (destination / 'python/include', destination / 'python/share', destination / 'python/lib/pkgconfig'):
            if path.exists():
                shutil.rmtree(path)
        for path in (destination / 'python').rglob('*.a'):
            path.unlink()
        source = extract(assets['whisper-source'], work / 'whisper')
        build = work / 'whisper-build'
        run('cmake', '-S', source, '-B', build, '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0', '-DBUILD_SHARED_LIBS=OFF',
            '-DCMAKE_C_COMPILER=/usr/bin/clang', '-DCMAKE_CXX_COMPILER=/usr/bin/clang++',
            '-DCMAKE_MAKE_PROGRAM=/usr/bin/make',
            '-DGGML_OPENMP=OFF', '-DGGML_NATIVE=OFF',
            '-DGGML_METAL_EMBED_LIBRARY=ON', '-DWHISPER_BUILD_TESTS=OFF',
            '-DWHISPER_BUILD_EXAMPLES=ON', '-DWHISPER_BUILD_SERVER=ON', '-DWHISPER_CURL=OFF')
        run('cmake', '--build', build, '--target', 'whisper-server', '-j', '2')
        clone(build / 'bin/whisper-server', destination / 'whisper-server-darwin-arm64')
        sherpa = extract(assets['sherpa'], work / 'sherpa')
        clone(sherpa / 'bin/sherpa-onnx-offline-speaker-diarization', destination / 'sherpa-onnx-diarize-darwin-arm64')
        # Rewrite the entire Sherpa closure, including transitive ONNX loads.
        shutil.copytree(sherpa / 'lib', destination / 'sherpa-lib', symlinks=True)
        server = destination / 'sherpa-onnx-diarize-darwin-arm64'
        for binary in [server, *sorted((destination / 'sherpa-lib').glob('*.dylib'))]:
            if binary.is_symlink():
                continue
            for dep in dependencies(binary):
                if dep.startswith('@rpath/'):
                    relative = '@loader_path/' + ('sherpa-lib/' if binary == server else '') + Path(dep).name
                    run('install_name_tool', '-change', dep, relative, binary, capture_output=True)
        llama = extract(assets['llama'], work / 'llama')
        text = destination / 'text'
        text.mkdir()
        for path in llama.iterdir():
            if path.name == 'llama-server' or path.suffix == '.dylib' or path.name == 'LICENSE':
                if path.is_symlink():
                    (text / path.name).symlink_to(os.readlink(path))
                elif path.is_file():
                    clone(path, text / path.name)
        targets = {
            'whisper-model': 'models/ggml-large-v3-turbo.bin',
            'local-text-model': 'text/Qwen3-4B-Q4_K_M.gguf',
            'vad-model': 'whisper-vad/ggml-silero-v5.1.2.bin',
            'segmentation-model': 'diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx',
            'speaker-model': 'diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx',
        }
        for name, relative in targets.items():
            clone(assets[name], destination / relative)
        licenses = destination / 'licenses'
        licenses.mkdir(exist_ok=True)
        for name, asset in assets.items():
            if name.endswith('-license'):
                clone(asset, licenses / (name + '.txt'))
        prefix = Path(subprocess.check_output([str(brew), '--prefix', 'ffmpeg'], text=True).strip())
        inventory = bundle_ffmpeg(prefix, destination, brew)
        finalize(destination, inventory, lock, work / 'empty-home')


def finalize(destination, inventory, lock, empty_home):
    # Sign inner Mach-O files before the final app signature; no global policy changes.
    for path in destination.rglob('*'):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open('rb') as stream:
            magic = stream.read(4)
        if magic in MACHO_MAGIC:
            run('codesign', '--force', '--sign', '-', path, capture_output=True)
    # Test the assembled, relocated tools without the developer's Python/PATH.
    environment = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(empty_home),
                   'PYTHONDONTWRITEBYTECODE': '1', 'TMPDIR': tempfile.gettempdir()}
    environment['HOME'] = str(empty_home)
    Path(environment['HOME']).mkdir(exist_ok=True)
    run(destination / 'python/bin/python3', '-I', '-B', '-c', 'import ssl,sqlite3,asyncio,urllib.request; print("Bundled Python OK")', env=environment)
    for tool, option in [('ffmpeg', '-version'), ('ffprobe', '-version'),
                         ('whisper-server-darwin-arm64', '--help'), ('text/llama-server', '--version')]:
        result = subprocess.run([str(destination / tool), option], env=environment, capture_output=True, timeout=60)
        if result.returncode:
            raise RuntimeError(tool + ' failed: ' + result.stderr.decode(errors='replace')[-4000:])
    shutil.copy2(LOCK, destination / 'runtime-lock.json')
    manifest = {'schema_version': 1, 'profile': 'complete-macos-arm64', 'available': True,
                'minimum_macos': minimum_macos(destination),
                'default_asr_model': 'ggml-large-v3-turbo.bin', 'assets': lock['assets'], **inventory,
                'files': {p.relative_to(destination).as_posix(): sha(p) for p in sorted(destination.rglob('*'))
                          if p.is_file() and p.relative_to(destination).as_posix() not in ('full-runtime.json', 'runtime.json')}}
    (destination / 'full-runtime.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print('Complete runtime verified:', destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--cache', type=Path, default=Path.home() / 'Library/Caches/Metaxy/installer')
    parser.add_argument('--brew', type=Path, default=Path('/opt/homebrew/bin/brew'))
    args = parser.parse_args()
    if args.output.exists():
        parser.error('Choose a new runtime output; existing contents are preserved')
    args.cache.mkdir(parents=True, exist_ok=True)
    assemble(args.output.resolve(), args.cache.resolve(), args.brew)


if __name__ == '__main__':
    main()
