#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Independent standalone source export/rebuild with explicit normalization."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys


def digest(data):
    return hashlib.sha256(data).hexdigest()


def normalized(binary, temporary):
    shutil.copy2(binary, temporary)
    subprocess.run(['codesign', '--remove-signature', temporary], check=True, capture_output=True)
    data = bytearray(temporary.read_bytes())
    if struct.unpack_from('<I', data)[0] != 0xfeedfacf:
        raise ValueError('expected thin little-endian Mach-O64')
    ncmds = struct.unpack_from('<I', data, 16)[0]
    pos = 32
    uuids = 0
    for _ in range(ncmds):
        command, size = struct.unpack_from('<II', data, pos)
        if size < 8 or pos + size > len(data):
            raise ValueError('invalid Mach-O load commands')
        if command == 0x1b:  # LC_UUID: build identity, not executable semantics
            if size != 24:
                raise ValueError('invalid UUID command')
            data[pos+8:pos+24] = bytes(16)
            uuids += 1
        if command == 0x1d:
            raise ValueError('code signature command survived --remove-signature')
        pos += size
    if uuids != 1:
        raise ValueError('expected one linker UUID')
    return digest(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    output = args.output.resolve()
    if output == root or root in output.parents or (output.exists() and any(output.iterdir())):
        parser.error('new/empty output outside source tree required')
    output.mkdir(parents=True, exist_ok=True)
    spec = importlib.util.spec_from_file_location('native_build', root / 'build.py')
    native = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(native)
    manifest = native.sources()
    source = output / 'export/MetaxyNativeDriver'
    for entry in manifest['files']:
        target = source / entry['path']
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / entry['path'], target)
        if native.sha(target) != entry['sha256']:
            raise ValueError('export differs from source manifest')
    for origin, destination in [(root, output / 'original'), (source, output / 'rebuilt')]:
        native.run([sys.executable, origin / 'build.py', 'build', '--output', destination])
    hashes = [normalized(output / name / 'BetweenNative.driver/Contents/MacOS/BetweenNative', output / (name + '.unsigned'))
              for name in ('original', 'rebuilt')]
    resource_sets = []
    for name in ('original', 'rebuilt'):
        bundle = output / name / 'BetweenNative.driver'
        resource_sets.append({p.relative_to(bundle).as_posix(): native.sha(p) for p in bundle.rglob('*')
                              if p.is_file() and '_CodeSignature' not in p.parts and p.name != 'BetweenNative'})
    source_a = json.loads((output / 'original/SourceManifest.json').read_text())
    source_b = json.loads((output / 'rebuilt/SourceManifest.json').read_text())
    same = hashes[0] == hashes[1] and resource_sets[0] == resource_sets[1] and manifest == source_a == source_b
    native.write_json(output / 'RebuildReport.json', {
        'status': 'PASS' if same else 'FAIL', 'exportedSourceFiles': len(manifest['files']),
        'sourceManifestSha256': native.sha(output / 'original/SourceManifest.json'),
        'normalizedUnsignedBinarySha256': hashes, 'resourcesEqual': resource_sets[0] == resource_sets[1],
        'sourceManifestsEqual': manifest == source_a == source_b,
        'normalization': 'codesign --remove-signature on copies; zero only 16-byte LC_UUID payload; compare all other bytes. Raw signed bundle/package hashes are separate, not claimed reproducible.',
        'commands': ['python3 MetaxyNativeDriver/build.py build --output original',
                     'python3 export/MetaxyNativeDriver/build.py build --output rebuilt']})
    print('PASS' if same else 'FAIL')
    return 0 if same else 1


if __name__ == '__main__':
    sys.exit(main())
