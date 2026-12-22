#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build, test, supply corresponding source and package the separate HAL driver."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent
VERSION = '0.1.0'
BUNDLE_ID = 'audio.between.VirtualMicrophone'
FACTORY = '47CD49D8-97C9-4A24-A91A-4FA57239276E'
SOURCE_FILES = ('MetaxyConfig.h', 'GenerateIcon.swift', 'SmokeTest.c', 'build.py',
                'LICENSE', 'README.md', 'UPSTREAM.md', 'upstream/BlackHole.c', 'upstream/VERSION')


def run(*args: str | Path) -> None:
    subprocess.run([str(arg) for arg in args], check=True)


def source_manifest() -> bytes:
    return ''.join(f'{hashlib.sha256((ROOT / name).read_bytes()).hexdigest()}  {name}\n'
                   for name in SOURCE_FILES).encode()


def source_archive(destination: Path) -> Path:
    archive = destination / f'MetaxyDriver-{VERSION}-source.tar.gz'
    with tarfile.open(archive, 'w:gz') as out:
        for name in SOURCE_FILES:
            path = ROOT / name
            if not path.is_file() or path.is_symlink():
                raise ValueError(f'Expected regular source file: {name}')
            out.add(path, arcname=f'MetaxyDriver-{VERSION}/{name}', recursive=False)
    return archive


def write_icon(iconset: Path, destination: Path) -> None:
    """Pack the rendered PNGs directly, as in the app's Orbit icon generator."""
    variants = (('icp4', 16, 1), ('icp5', 32, 1), ('icp6', 32, 2),
                ('ic07', 128, 1), ('ic08', 256, 1), ('ic09', 512, 1),
                ('ic10', 512, 2), ('ic11', 16, 2), ('ic12', 32, 2),
                ('ic13', 128, 2), ('ic14', 256, 2))
    chunks = []
    for code, size, scale in variants:
        suffix = '@2x' if scale == 2 else ''
        path = iconset / f'icon_{size}x{size}{suffix}.png'
        png = path.read_bytes()
        if (not png.startswith(b'\x89PNG\r\n\x1a\n') or png[12:16] != b'IHDR'
                or png[16:24] != struct.pack('>II', size * scale, size * scale)):
            raise ValueError(f'Invalid icon or dimensions: {path.name}')
        chunks.append(struct.pack('>4sI', code.encode('ascii'), len(png) + 8) + png)
    payload = b''.join(chunks)
    destination.write_bytes(struct.pack('>4sI', b'icns', len(payload) + 8) + payload)


def build(destination: Path, work: Path) -> Path:
    before = source_manifest()
    driver = work / 'Between.driver'
    contents = driver / 'Contents'
    resources = contents / 'Resources'
    executable = contents / 'MacOS' / 'Metaxy'
    resources.mkdir(parents=True)
    executable.parent.mkdir()
    metadata = dict(CFBundleDevelopmentRegion='en', CFBundleExecutable='Metaxy',
                    CFBundleIdentifier=BUNDLE_ID, CFBundleName='Metaxy',
                    CFBundlePackageType='BNDL', CFBundleShortVersionString=VERSION,
                    CFBundleVersion='1', CFBundleInfoDictionaryVersion='6.0',
                    CFPlugInFactories={FACTORY: 'Between_Create'},
                    CFPlugInTypes={'443ABAB8-E7B3-491A-B985-BEB9187030DB': [FACTORY]})
    (contents / 'Info.plist').write_bytes(plistlib.dumps(metadata))
    for name in ('LICENSE', 'UPSTREAM.md', 'README.md'):
        shutil.copy2(ROOT / name, resources / name)
    (resources / 'SourceInputs.sha256').write_bytes(before)
    compiled = work / 'Metaxy.c'
    original = (ROOT / 'upstream/BlackHole.c').read_text()
    assert original.count('CFSTR("BlackHole Box")') == 1
    compiled.write_text(original.replace('CFSTR("BlackHole Box")', 'CFSTR("Metaxy Box")'))
    sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()
    slices = []
    for architecture in ('arm64', 'x86_64'):
        output = work / f'Metaxy-{architecture}'
        run('xcrun', 'clang', '-arch', architecture, '-isysroot', sdk,
            '-mmacosx-version-min=15.0', '-O2', '-std=gnu11', '-fblocks', '-bundle',
            '-Wno-format-extra-args',  # Upstream formatter also accepts names without %i.
            '-include', ROOT / 'MetaxyConfig.h', compiled,
            '-framework', 'CoreAudio', '-framework', 'CoreFoundation',
            '-framework', 'Accelerate', '-o', output)
        slices.append(output)
    run('xcrun', 'lipo', '-create', *slices, '-output', executable)
    run('xcrun', 'swift', ROOT / 'GenerateIcon.swift', work / 'Metaxy.iconset')
    write_icon(work / 'Metaxy.iconset', resources / 'Metaxy.icns')
    identity = os.environ.get('METAXY_DRIVER_SIGN_IDENTITY', '-')
    run('codesign', '--force', '--timestamp=none' if identity == '-' else '--timestamp',
        '--sign', identity, driver)
    run('codesign', '--verify', '--strict', driver)
    smoke = work / 'driver-smoke'
    run('xcrun', 'clang', '-O2', ROOT / 'SmokeTest.c', '-framework', 'CoreAudio',
        '-framework', 'CoreFoundation', '-o', smoke)
    run(smoke, driver)
    if before != source_manifest():
        raise ValueError('Driver sources changed during build; rerun')
    target = destination / driver.name
    if target.exists():
        raise ValueError(f'Refusing to replace an existing driver output: {target}')
    shutil.copytree(driver, target)
    source_archive(destination)
    if before != source_manifest():
        raise ValueError('Driver source changed while supplying corresponding source; rerun')
    print(f'Built and tested {target}')
    return target


def package(destination: Path, work: Path, driver: Path) -> Path:
    root = work / 'payload'
    installed = root / 'Library/Audio/Plug-Ins/HAL/Between.driver'
    installed.parent.mkdir(parents=True)
    shutil.copytree(driver, installed)
    documentation = root / 'Library/Application Support/Metaxy/Driver'
    documentation.mkdir(parents=True)
    for source in (destination / f'MetaxyDriver-{VERSION}-source.tar.gz',
                   ROOT / 'LICENSE', ROOT / 'UPSTREAM.md', ROOT / 'README.md'):
        shutil.copy2(source, documentation / source.name)
    components = work / 'components.plist'
    run('pkgbuild', '--analyze', '--root', root, components)
    items = plistlib.loads(components.read_bytes())
    for item in items:
        item['BundleIsRelocatable'] = False
        item['BundleIsVersionChecked'] = True
    components.write_bytes(plistlib.dumps(items))
    result = destination / f'MetaxyDriver-{VERSION}.pkg'
    run('pkgbuild', '--root', root, '--component-plist', components,
        '--identifier', BUNDLE_ID + '.pkg', '--version', VERSION,
        '--install-location', '/', '--ownership', 'recommended', result)
    # Inspect the actual expanded package, including the embedded source archive.
    expanded = work / 'expanded-driver'
    run('pkgutil', '--expand-full', result, expanded)
    payload = expanded / 'Payload'
    run('codesign', '--verify', '--strict', payload / 'Library/Audio/Plug-Ins/HAL/Between.driver')
    embedded = payload / 'Library/Application Support/Metaxy/Driver' / f'MetaxyDriver-{VERSION}-source.tar.gz'
    if embedded.read_bytes() != (destination / embedded.name).read_bytes():
        raise ValueError('Packaged driver source differs from supplied archive')
    print(f'Packaged {result} (no installation performed)')
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('build', 'package'))
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    destination = (args.output or ROOT / 'dist' / stamp).resolve()
    destination.mkdir(parents=True, exist_ok=True)
    # Use a fresh output per release; never remove an unknown directory.
    for name in ('Between.driver', f'MetaxyDriver-{VERSION}-source.tar.gz', f'MetaxyDriver-{VERSION}.pkg'):
        if (destination / name).exists():
            parser.error(f'Output already exists; choose a fresh --output: {destination / name}')
    with tempfile.TemporaryDirectory(prefix='between-driver-') as scratch:
        work = Path(scratch)
        driver = build(destination, work)
        if args.command == 'package':
            package(destination, work, driver)


if __name__ == '__main__':
    main()
