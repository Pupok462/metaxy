#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Standalone, offline build/test/package. Never installs or restarts services."""
import argparse
import hashlib
import fnmatch
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import time
import zlib
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent
BUNDLE_ID = 'audio.between.VirtualMicrophone.Native'
PACKAGE_ID = BUNDLE_ID + '.pkg'
VERSION = '1.0.0'
BUNDLE_PATH = 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver'


def component_policy():
    # Install the explicitly selected known-good version, including rollback.
    # Keep replacement atomic and confined to this exact HAL component.
    return [{'RootRelativeBundlePath': BUNDLE_PATH, 'BundleIsRelocatable': False,
             'BundleIsVersionChecked': False, 'BundleHasStrictIdentifier': True,
             'BundleOverwriteAction': 'upgrade'}]


def audit_component_policy(info):
    expected = [{'id': BUNDLE_ID}]
    bundles = info.findall('bundle')
    if (info.get('relocatable') != 'false' or info.get('install-location') != '/'
            or len(bundles) != 1 or bundles[0].get('id') != BUNDLE_ID
            or bundles[0].get('path') != './' + BUNDLE_PATH):
        raise RuntimeError('actual package component path/identity differs')
    for tag, required in [('bundle-version', []), ('upgrade-bundle', expected),
                          ('update-bundle', []), ('atomic-update-bundle', []),
                          ('strict-identifier', expected), ('relocate', [])]:
        nodes = info.findall(tag)
        if len(nodes) != 1 or [dict(b.attrib) for b in nodes[0]] != required:
            raise RuntimeError('actual package replacement policy differs: ' + tag)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write_json(path, value):
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def run(args, timeout=180, env=None):
    result = subprocess.run([str(a) for a in args], text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout, env=env)
    if result.returncode:
        raise RuntimeError(f'command failed ({result.returncode}): {args}\n{result.stdout}')
    return result.stdout


def tree(path):
    entries = []
    for p in sorted(Path(path).rglob('*')):
        mode = stat.S_IMODE(p.lstat().st_mode)
        item = {'path': p.relative_to(path).as_posix(), 'mode': f'{mode:04o}'}
        if p.is_symlink():
            item.update(type='symlink', target=os.readlink(p))
        elif p.is_file():
            item.update(type='file', size=p.stat().st_size, sha256=sha(p))
        else:
            item.update(type='directory')
        entries.append(item)
    canonical = json.dumps(entries, sort_keys=True, separators=(',', ':'), ensure_ascii=True).encode()
    return {'serialization': 'UTF-8 JSON array sorted relative POSIX path; sort_keys=True separators=(comma,colon) ensure_ascii=True no newline; mode octal includes directories/symlink target',
            'entries': entries, 'sha256': hashlib.sha256(canonical).hexdigest()}


def sources():
    if any(p.is_symlink() for p in ROOT.rglob('*')):
        raise RuntimeError('source symlinks forbidden')
    paths = [p for p in ROOT.rglob('*') if p.is_file() and '__pycache__' not in p.parts and '.DS_Store' not in p.parts]
    if any(p.is_symlink() for p in paths):
        raise RuntimeError('source symlinks forbidden')
    provenance = json.loads((ROOT / 'resources/provenance.json').read_text())
    files = []
    for p in sorted(paths):
        rel = p.relative_to(ROOT).as_posix()
        matches = [item for item in provenance['files'] if fnmatch.fnmatchcase(rel, item['pattern']) and rel.count('/') == item['pattern'].count('/')]
        if len(matches) != 1:
            raise RuntimeError('source needs exactly one provenance entry: ' + rel)
        files.append({'path': rel, 'size': p.stat().st_size, 'sha256': sha(p),
                      'origin': matches[0]['origin'], 'license': matches[0]['license']})
    return {'schemaVersion': 1, 'files': files}


def icon(path):
    # Original geometric icon; generated losslessly with Python standard library.
    n = 128
    rows = bytearray()
    for y in range(n):
        rows.append(0)
        for x in range(n):
            inside = (36 <= x < 50 or 78 <= x < 92) and 25 <= y < 103
            rows.extend((235, 239, 246, 255) if inside else (41, 45, 56, 255))
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', n, n, 8, 6, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(bytes(rows))) + chunk(b'IEND', b'')
    image = b'ic07' + struct.pack('>I', len(png) + 8) + png
    path.write_bytes(b'icns' + struct.pack('>I', len(image) + 8) + image)


def flags(args):
    result = ['-std=c++20', '-arch', args.arch, '-mmacosx-version-min=15.0', '-fno-exceptions', '-fno-rtti',
              '-fvisibility=hidden', '-Wall', '-Wextra', '-Werror', '-Wno-deprecated-declarations',
              '-I', str(ROOT / 'include'), f'-ffile-prefix-map={ROOT}=MetaxyNativeDriver']
    result += ['-O2'] if args.configuration == 'release' else ['-O0', '-g']
    if args.sanitizer != 'none':
        result += ['-g', '-fno-omit-frame-pointer', '-fsanitize=' + {'address-undefined': 'address,undefined', 'thread': 'thread'}[args.sanitizer]]
    return result


def build(args, output):
    if args.arch != 'arm64':
        raise RuntimeError('only arm64 is implemented/validated; do not imply x86 validation')
    sdk = run(['xcrun', '--sdk', 'macosx', '--show-sdk-path']).strip()
    clang = run(['xcrun', '--find', 'clang++']).strip()
    bundle = output / 'BetweenNative.driver'
    (bundle / 'Contents/MacOS').mkdir(parents=True)
    (bundle / 'Contents/Resources').mkdir()
    shutil.copy2(ROOT / 'resources/Info.plist', bundle / 'Contents/Info.plist')
    compatibility = json.loads((ROOT / 'resources/compatibility.json').read_text())
    if compatibility['bundleID'] != BUNDLE_ID or compatibility['driverVersion'] != VERSION or compatibility['releaseDefault']:
        raise RuntimeError('compatibility manifest identity/default mismatch')
    shutil.copy2(ROOT / 'resources/compatibility.json', bundle / 'Contents/Resources/compatibility.json')
    shutil.copy2(ROOT / 'LICENSE', bundle / 'Contents/Resources/LICENSE')
    icon(bundle / 'Contents/Resources/Metaxy.icns')
    binary = bundle / 'Contents/MacOS/BetweenNative'
    manifest = sources()
    write_json(output / 'SourceManifest.json', manifest)
    source_define = '-DBETWEEN_NATIVE_SOURCE_SHA256=\"' + sha(output / 'SourceManifest.json') + '\"'
    command = [clang, *flags(args), source_define, '-isysroot', sdk, '-bundle', ROOT / 'src/Plugin.cpp', ROOT / 'src/Properties.cpp',
               '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', binary]
    started = time.monotonic()
    run(command)
    for p in bundle.rglob('*'):
        p.chmod(0o755 if p.is_dir() or p == binary else 0o644)
    if args.identity:
        if args.sanitizer != 'none':
            raise RuntimeError('sanitizer artifact cannot be signed for delivery')
        run(['codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', args.identity, bundle])
    if not args.identity:
        run(['codesign', '--force', '--sign', '-', '--timestamp=none', bundle])
    run(['codesign', '--verify', '--strict', bundle])
    if sources() != manifest:
        raise RuntimeError('source inputs changed during driver compilation; discard mixed snapshot')
    write_json(output / 'BundleManifest.json', tree(bundle))
    report = {'schemaVersion': 1, 'version': VERSION, 'profile': 'instrumented' if args.sanitizer != 'none' else ('production' if args.identity else 'development'),
              'architecture': args.arch, 'configuration': args.configuration, 'sanitizer': args.sanitizer,
              'sdk': sdk, 'clang': run([clang, '--version']).strip(), 'command': [str(x) for x in command],
              'durationSeconds': time.monotonic() - started, 'binarySha256': sha(binary),
              'sourceManifestSha256': sha(output / 'SourceManifest.json'), 'bundleTreeSha256': tree(bundle)['sha256'],
              'signedIdentity': args.identity, 'installed': False}
    try:
        report['revision'] = run(['git', '-C', ROOT, 'rev-parse', 'HEAD']).strip()
        report['dirty'] = bool(run(['git', '-C', ROOT, 'status', '--porcelain']))
    except RuntimeError:
        report.update(revision=None, dirty=None)
    def redact(value):
        if isinstance(value, str):
            return value.replace(str(output), '$OUTPUT').replace(str(ROOT), '$SOURCE')
        if isinstance(value, list): return [redact(v) for v in value]
        if isinstance(value, dict): return {k: redact(v) for k, v in value.items()}
        return value
    write_json(output / 'BuildReport.json', redact(report))
    audit = {'file': run(['file', binary]).strip(), 'architectures': run(['lipo', '-archs', binary]).strip(),
             'symbols': run(['nm', '-gU', binary]).strip(), 'dependencies': run(['otool', '-L', binary]).strip(),
             'plist': plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())}
    if audit['architectures'] != args.arch or audit['symbols'].count('_BetweenNativeFactory') != 1:
        raise RuntimeError('architecture/factory audit failed')
    if audit['plist']['CFBundleIdentifier'] != BUNDLE_ID:
        raise RuntimeError('bundle identity mismatch')
    if args.sanitizer == 'none' and ('san' in audit['dependencies'].lower() or 'VoiceLab' in audit['dependencies']):
        raise RuntimeError('unexpected runtime dependency')
    write_json(output / 'BinaryAudit.json', redact(audit))
    probe = output / 'NativeProbe'
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeProbe.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', probe])
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeSuite.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', output / 'NativeSuite'])
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeCrash.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', output / 'NativeCrash'])
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeLatency.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', output / 'NativeLatency'])
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeMetrics.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', output / 'NativeMetrics'])
    run([clang, *flags(args), '-isysroot', sdk, ROOT / 'tools/NativeInventory.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', output / 'NativeInventory'])
    run([clang, *flags(args), '-fobjc-arc', '-isysroot', sdk, ROOT / 'tools/NativeConversion.mm',
         '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-framework', 'AVFoundation',
         '-framework', 'AudioToolbox', '-o', output / 'NativeConversion'])
    return bundle, binary


def tests(args, output):
    bundle, binary = build(args, output)
    suites = args.suite.split(',')
    if not suites or any(s not in ('core', 'host', 'stress', 'fuzz') for s in suites):
        raise RuntimeError('unknown or empty suite')
    clang = run(['xcrun', '--find', 'clang++']).strip()
    command = [clang, *flags(args), '-isysroot', run(['xcrun', '--sdk', 'macosx', '--show-sdk-path']).strip()]
    if args.sanitizer == 'none':
        command += ['-DMETAXY_RT_HOOKS=1']
    executable = output / 'Tests'
    command += [ROOT / 'tests/Tests.cpp', '-framework', 'CoreAudio', '-framework', 'CoreFoundation', '-o', executable]
    run(command)
    sentinel = '-'
    if args.sanitizer == 'none':
        sentinel = output / 'RTSentinel.dylib'
        run([clang, *flags(args), '-isysroot', run(['xcrun', '--sdk', 'macosx', '--show-sdk-path']).strip(),
             '-dynamiclib', ROOT / 'tests/RTSentinel.cpp', '-o', sentinel])
    env = dict(os.environ)
    env['ASAN_OPTIONS'] = 'detect_leaks=0:abort_on_error=1'
    env['UBSAN_OPTIONS'] = 'halt_on_error=1:print_stacktrace=1'
    env['TSAN_OPTIONS'] = 'halt_on_error=1'
    if args.sanitizer == 'none':
        hooks = output / 'RTHooks.dylib'
        run([clang, *flags(args), '-isysroot', run(['xcrun', '--sdk', 'macosx', '--show-sdk-path']).strip(),
             '-dynamiclib', ROOT / 'tests/RTHooks.cpp', '-o', hooks])
        # dyld interposition is applied to images loaded at/after launch. The
        # sentinel must prove the injected library is effective before zero PASS.
        env['DYLD_INSERT_LIBRARIES'] = str(hooks)
    began = time.monotonic()
    execution = [executable, binary, args.suite, str(args.seed), sentinel]
    try:
        completed = subprocess.run([str(x) for x in execution], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300, env=env)
        (output / 'test-output.jsonl').write_text(completed.stdout)
        cases = [json.loads(line) for line in completed.stdout.splitlines() if line.startswith('{') and '"id"' in line]
        report = {'command': [str(x).replace(str(output), '$OUTPUT').replace(str(ROOT), '$SOURCE') for x in execution], 'exitCode': completed.returncode, 'seed': args.seed,
                  'durationSeconds': time.monotonic() - began, 'binarySha256': sha(binary), 'testBinarySha256': sha(executable),
                  'sanitizer': args.sanitizer, 'rtHooks': args.sanitizer == 'none', 'leakSanitizer': 'unsupported on Darwin; disabled explicitly', 'cases': cases}
        write_json(output / 'TestRun.json', report)
        print(completed.stdout, end='')
        expected = {'core': {'TU02', 'TU03', 'TU04', 'TU05', 'TU06', 'TU07', 'TU17'}, 'host': {'TU01', 'TU08', 'TU09', 'TU10', 'TU12', 'TU16', 'TU18'}, 'stress': {'TU11'}, 'fuzz': {'TU13', 'TU14'}}
        if completed.returncode or {c['id'] for c in cases} != set.union(*(expected[s] for s in suites)):
            raise RuntimeError('test failed or mandatory cases missing; see TestRun.json')
    except subprocess.TimeoutExpired as error:
        (output / 'test-output.jsonl').write_text(str(error.stdout))
        write_json(output / 'TestRun.json', {'exitCode': None, 'status': 'FAIL', 'blocker': 'timeout 300 seconds'})
        raise RuntimeError('tests timed out') from error


def package(args, output):
    if args.sanitizer != 'none':
        raise RuntimeError('cannot package instrumented bundle')
    if args.profile == 'production' and (not args.identity or not args.installer_identity):
        raise RuntimeError('production requires explicit Developer ID Application and Installer identities; notarization remains separate')
    bundle, binary = build(args, output)
    payload = output / 'payload'
    target = payload / BUNDLE_PATH
    target.parent.mkdir(parents=True)
    shutil.copytree(bundle, target)
    pkg = output / f'BetweenNative-{VERSION}-{args.arch}-{args.profile}.pkg'
    components = output / 'ComponentPolicy.plist'
    components.write_bytes(plistlib.dumps(component_policy()))
    command = ['pkgbuild', '--root', payload, '--identifier', PACKAGE_ID, '--version', VERSION,
               '--install-location', '/', '--ownership', 'recommended', '--component-plist', components]
    if args.installer_identity:
        command += ['--sign', args.installer_identity]
    command += [pkg]
    run(command)
    expanded = output / 'expanded'
    run(['pkgutil', '--expand-full', pkg, expanded])
    candidates = list(expanded.rglob('BetweenNative.driver'))
    if len(candidates) != 1:
        raise RuntimeError('package payload driver count mismatch')
    actual = candidates[0]
    if tree(actual)['sha256'] != tree(bundle)['sha256']:
        raise RuntimeError('actual package bundle differs from built bundle')
    payload_roots = [p for p in expanded.rglob('Payload') if p.is_dir()]
    if not payload_roots and (expanded / 'Payload').is_dir():
        payload_roots = [expanded / 'Payload']
    if len(payload_roots) != 1:
        raise RuntimeError('expected one actual expanded payload')
    allowed = 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver/'
    for p in payload_roots[0].rglob('*'):
        rel = p.relative_to(payload_roots[0]).as_posix()
        if p.is_symlink() or (p.is_file() and not rel.startswith(allowed)):
            raise RuntimeError('unexpected file or symlink in actual payload: ' + rel)
        if p.is_file() and p.suffix in {'.c', '.cpp', '.h', '.hpp', '.swift', '.py', '.tgz'}:
            raise RuntimeError('source in installer payload')
    info = ET.parse(expanded / 'PackageInfo').getroot()
    if info.attrib.get('identifier') != PACKAGE_ID or info.attrib.get('version') != VERSION:
        raise RuntimeError('actual package identity mismatch')
    audit_component_policy(info)
    bom = run(['lsbom', '-p', 'fug', expanded / 'Bom'])
    (output / 'ownership.txt').write_text(bom)
    if any(line.split()[-2:] != ['0', '0'] for line in bom.splitlines() if line.strip()):
        raise RuntimeError('payload ownership is not root:wheel')
    write_json(output / 'PackageReport.json', {'status': 'PASS', 'profile': args.profile, 'package': pkg.name,
               'packageID': PACKAGE_ID, 'version': VERSION, 'sha256': sha(pkg), 'bundleTreeSha256': tree(bundle)['sha256'],
               'binarySha256': sha(binary), 'expandedBundle': str(actual.relative_to(output)), 'payloadFiles': tree(actual)['entries'],
               'componentPolicy': component_policy(), 'explicitVersionRollback': True,
               'installed': False, 'notarized': False, 'automaticRestart': False, 'sourceIncluded': False})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['build', 'test', 'package'])
    parser.add_argument('--configuration', choices=['release', 'debug'], default='release')
    parser.add_argument('--arch', default='arm64')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--suite', default='core,host,stress,fuzz')
    parser.add_argument('--seed', type=int, default=20261204)
    parser.add_argument('--sanitizer', choices=['none', 'address-undefined', 'thread'], default='none')
    parser.add_argument('--profile', choices=['development', 'production'])
    parser.add_argument('--identity')
    parser.add_argument('--installer-identity')
    args = parser.parse_args()
    if args.action == 'package' and args.profile is None:
        parser.error('package requires explicit --profile development|production')
    output = args.output.expanduser().resolve()
    if output == ROOT or ROOT in output.parents or (output.exists() and any(output.iterdir())):
        parser.error('output must be new/empty and outside source tree')
    output.mkdir(parents=True, exist_ok=True)
    try:
        input_snapshot = sources()
        {'build': build, 'test': tests, 'package': package}[args.action](args, output)
        if sources() != input_snapshot or json.loads((output / 'SourceManifest.json').read_text()) != input_snapshot:
            raise RuntimeError('source inputs changed during build/test/package; mixed snapshot rejected')
        print(json.dumps({'status': 'PASS', 'output': str(output), 'action': args.action}))
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        write_json(output / 'Failure.json', {'status': 'FAIL', 'error': str(error)})
        print(str(error), file=sys.stderr)
        return 1
    return 0

if __name__ == '__main__':
    sys.exit(main())
