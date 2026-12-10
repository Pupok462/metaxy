#!/usr/bin/env python3
"""Build N07 tools and external, review-required bindings. No HAL/power actions.

SourceManifest and BuildReport must come from the finished driver build after
these sources were integrated. All generated files stay outside that source.
This command neither stages root assets nor grants execution authorization.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import time

import n07_coordinator as n

HERE = Path(__file__).resolve().parent
SOURCE_FILES = ('NativeSleepDuplex.cpp', 'PowerEvents.cpp', 'n07_coordinator.py',
                'lifecycle_qa.py', 'prepare_n07_assets.py', 'test_lifecycle_helpers.py',
                'test_portability.py', 'test_cleanup.py', 'N07-MEMORY-TIMING.md', 'PROTOCOL.md')
HEADERS = ('Core.hpp', 'ProbeHAL.hpp', 'ProbeSupport.hpp')



def sha(path):
    return hashlib.sha256(n.bounded_file(path, 32 * 1024 * 1024)).hexdigest()


def write(path, value):
    with Path(path).open('x') as stream:
        json.dump(value, stream, indent=2, sort_keys=True)
        stream.write('\n')


def raw_path(path, existing=True):
    path = Path(path)
    if not path.is_absolute() or '..' in path.parts:
        raise RuntimeError('Absolute path without parent traversal required')
    for part in (path,) + tuple(path.parents):
        try:
            entry = part.lstat()
        except FileNotFoundError:
            if existing and part == path:
                raise
            continue
        if stat.S_ISLNK(entry.st_mode):
            raise RuntimeError('Raw symlink input/output forbidden: ' + str(part))
    if existing and not path.exists():
        raise RuntimeError('Missing explicit input: ' + str(path))
    return path


def outside(path, source):
    if path == source or source in path.parents:
        raise RuntimeError('Generated outputs and runtime bindings must be outside source')


def json_pin(path):
    data = n.bounded_file(path, 1024 * 1024)
    return json.loads(data), hashlib.sha256(data).hexdigest()


def source_inventory(source):
    actual = {}
    for path in source.rglob('*'):
        raw_path(path)  # Match build.py: reject symlinks even in excluded caches.
        if '__pycache__' in path.parts or path.name == '.DS_Store':
            continue
        if path.is_file():
            actual[path.relative_to(source).as_posix()] = {'size': path.stat().st_size, 'sha256': sha(path)}
        elif not path.is_dir():
            raise RuntimeError('Non-regular source entry')
    return actual


def verify_frozen(inputs):
    for path, expected in inputs['inputHashes'].items():
        if sha(path) != expected:
            raise RuntimeError('Frozen preparation input changed: ' + path)
    if source_inventory(inputs['source']) != inputs['expectedSources']:
        raise RuntimeError('Complete source inventory changed during preparation')


def copy_frozen(source, target, expected):
    data = n.bounded_file(source, 32 * 1024 * 1024)
    if hashlib.sha256(data).hexdigest() != expected:
        raise RuntimeError('Refuse changed input at copy boundary: ' + str(source))
    with Path(target).open('xb') as stream:
        stream.write(data)


def validate_inputs(args, here=None):
    here = HERE if here is None else here
    source = raw_path(args.source_tree)
    if not source.is_dir() or here != source / 'tools/lifecycle':
        raise RuntimeError('Run the helper from the exact manifested tools/lifecycle source')
    manifest_path = raw_path(args.source_manifest)
    report_path = raw_path(args.build_report)
    policy_path = raw_path(args.execution_policy)
    metadata = raw_path(args.metadata_tools)
    for path in (manifest_path, report_path, policy_path, metadata):
        outside(path, source)
    manifest, manifest_sha = json_pin(manifest_path)
    rows = manifest.get('files')
    if not isinstance(rows, list) or not rows:
        raise RuntimeError('Complete source manifest required')
    expected = {}
    for row in rows:
        relative = Path(row['path'])
        if (relative.is_absolute() or not relative.parts or '..' in relative.parts or
                relative.as_posix() in expected):
            raise RuntimeError('Unsafe/duplicate manifest path')
        expected[relative.as_posix()] = {'size': row['size'], 'sha256': row['sha256']}
    if source_inventory(source) != expected:
        raise RuntimeError('Manifest must cover exact source bytes, sizes and file set')
    for name in SOURCE_FILES:
        if 'tools/lifecycle/' + name not in expected:
            raise RuntimeError('Maintained lifecycle source missing from manifest: ' + name)
    report, report_sha = json_pin(report_path)
    if report.get('sourceManifestSha256') != manifest_sha:
        raise RuntimeError('BuildReport/SourceManifest identity mismatch')
    binary = raw_path(metadata / 'BetweenNative.driver/Contents/MacOS/BetweenNative')
    binary_sha = sha(binary)
    if report.get('binarySha256') != binary_sha:
        raise RuntimeError('BuildReport actual driver binary mismatch')
    for name in ('NativeInventory', 'NativeProbe'):
        raw_path(metadata / name)
        sha(metadata / name)
    architecture = report.get('architecture')
    minimum = [value.split('=', 1)[1] for value in report.get('command', [])
               if value.startswith('-mmacosx-version-min=')]
    if architecture not in ('arm64', 'x86_64') or len(minimum) != 1 or not re.fullmatch(r'[0-9]+\.[0-9]+', minimum[0]):
        raise RuntimeError('Explicit driver architecture/minimum OS binding required')
    compiler = Path(report['command'][0])
    sdk = Path(report['sdk'])
    if not compiler.is_absolute() or not sdk.is_absolute() or not compiler.is_file() or not sdk.is_dir():
        raise RuntimeError('BuildReport toolchain must exist at its explicit absolute paths')
    # Xcode clang++ is a legitimate toolchain symlink. Its spelling and resolved
    # target are both recorded; source/config/output inputs never allow symlinks.
    sha(compiler.resolve(strict=True))
    sha(sdk / 'SDKSettings.json')
    policy, policy_sha = json_pin(policy_path)
    n.execution_identity(policy.get('executionIdentity'))
    staging = Path(policy.get('stagingBase', ''))
    root = Path(policy.get('assetRoot', ''))
    if (policy.get('schemaVersion') != 1 or
            not staging.is_absolute() or '..' in staging.parts or
            staging.parent != Path('/Library/Application Support/MetaxyNativeQA') or
            root != staging / 'n07-assets'):
        raise RuntimeError('Explicit account policy and fresh direct-child staging layout required')
    build = raw_path(args.build_dir, existing=False)
    output = raw_path(args.output, existing=False)
    for path in (build, output):
        outside(path, source)
        if path.exists():
            raise RuntimeError('NEW build and output directories required')
        for input_path in (manifest_path, report_path, policy_path, metadata):
            if path == input_path or path in input_path.parents or input_path in path.parents:
                raise RuntimeError('Outputs must not overlap any explicit input')
    if build == output or build in output.parents or output in build.parents:
        raise RuntimeError('Build and staging output directories must be disjoint')
    pins = {str(path): sha(path) for path in (binary, metadata / 'NativeInventory', metadata / 'NativeProbe',
            compiler.resolve(strict=True), sdk / 'SDKSettings.json')}
    pins.update({str(manifest_path): manifest_sha, str(report_path): report_sha, str(policy_path): policy_sha})
    if pins[str(binary)] != binary_sha:
        raise RuntimeError('Driver binary changed while binding')
    return {'inputHashes': pins, 'source': source, 'manifest': manifest_path, 'reportPath': report_path,
            'policyPath': policy_path, 'metadata': metadata, 'report': report,
            'policy': policy, 'compiler': compiler, 'sdk': sdk,
            'architecture': architecture, 'minimumOS': minimum[0],
            'build': build, 'output': output, 'expectedSources': expected}


def build_assets(args):
    inputs = validate_inputs(args)
    build, out = inputs['build'], inputs['output']
    build.mkdir(parents=True, mode=0o700)
    (out / 'n07/bindings').mkdir(parents=True, mode=0o700)
    (out / 'qa-tools').mkdir()
    commands = []
    def run(argv, cwd=None, timeout=120):
        started = time.monotonic()
        try:
            result = subprocess.run(list(map(str, argv)), cwd=cwd, text=True,
                                    capture_output=True, timeout=timeout)
            record = {'argv': list(map(str, argv)), 'returncode': result.returncode,
                      'stdout': result.stdout, 'stderr': result.stderr,
                      'durationSeconds': time.monotonic() - started}
        except subprocess.TimeoutExpired as exc:
            commands.append({'argv': list(map(str, argv)), 'timedOut': True,
                             'durationSeconds': time.monotonic() - started,
                             'stdout': (exc.stdout or b'').decode(errors='replace') if isinstance(exc.stdout, bytes) else exc.stdout,
                             'stderr': (exc.stderr or b'').decode(errors='replace') if isinstance(exc.stderr, bytes) else exc.stderr})
            raise
        commands.append(record)
        if result.returncode:
            raise RuntimeError('Build/offline command failed; see external BuildCommands.json')
        return record
    try:
        for name, frameworks in (('NativeSleepDuplex', ('CoreAudio', 'CoreFoundation', 'IOKit')),
                                 ('PowerEvents', ('CoreFoundation', 'IOKit'))):
            argv = [inputs['compiler'], '-std=c++20', '-Wall', '-Wextra', '-Werror', '-O2',
                    '-arch', inputs['architecture'], '-mmacosx-version-min=' + inputs['minimumOS'],
                    '-isysroot', inputs['sdk'], HERE / (name + '.cpp')]
            if name == 'NativeSleepDuplex':
                argv += ['-I', inputs['source'] / 'include']
            for framework in frameworks:
                argv += ['-framework', framework]
            argv += ['-o', build / name]
            run(argv)
        # These are offline-only: no stream, HAL query, power or account API.
        run(['/usr/bin/python3', '-B', '-m', 'unittest', '-v', 'test_lifecycle_helpers', 'test_portability', 'test_cleanup'], HERE, 30)
        run([build / 'NativeSleepDuplex', '--offline-self-test'], timeout=5)
        verify_frozen(inputs)
        for name in SOURCE_FILES:
            copy_frozen(HERE / name, out / 'n07' / name,
                        inputs['expectedSources']['tools/lifecycle/' + name]['sha256'])
        for name in ('NativeSleepDuplex', 'PowerEvents'):
            copy_frozen(build / name, out / 'n07' / name, sha(build / name))
            os.chmod(out / 'n07' / name, 0o755)
        for name in ('NativeInventory', 'NativeProbe'):
            copy_frozen(inputs['metadata'] / name, out / 'qa-tools' / name,
                        inputs['inputHashes'][str(inputs['metadata'] / name)])
            os.chmod(out / 'qa-tools' / name, 0o755)
        for key, name in (('manifest', 'SourceManifest.json'), ('reportPath', 'BuildReport.json'), ('policyPath', 'ExecutionPolicy.json')):
            copy_frozen(inputs[key], out / 'n07/bindings' / name,
                        inputs['inputHashes'][str(inputs[key])])
        headers = out / 'n07/qa-source/include'
        headers.mkdir(parents=True)
        for name in HEADERS:
            copy_frozen(inputs['source'] / 'include' / name, headers / name,
                        inputs['expectedSources']['include/' + name]['sha256'])
        verify_frozen(inputs)
        proof = {'schemaVersion': 1, 'status': 'PASS_BUILD_OFFLINE_ONLY', 'nativeN07': 'NOT_RUN',
                 'sourceManifestSHA256': inputs['inputHashes'][str(inputs['manifest'])],
                 'installedBinarySHA256': inputs['report']['binarySha256'],
                 'executionPolicySHA256': inputs['inputHashes'][str(inputs['policyPath'])],
                 'buildReportSHA256': inputs['inputHashes'][str(inputs['reportPath'])],
                 'architecture': inputs['architecture'], 'minimumOS': inputs['minimumOS'],
                 'compiler': {'path': str(inputs['compiler']), 'resolved': str(inputs['compiler'].resolve()),
                              'sha256': sha(inputs['compiler'].resolve()), 'version': run([inputs['compiler'], '--version'])['stdout']},
                 'sdk': {'path': str(inputs['sdk']), 'settingsSHA256': sha(inputs['sdk'] / 'SDKSettings.json')},
                 'frozenHeaders': {name: sha(inputs['source'] / 'include' / name) for name in HEADERS},
                 'originalSources': {name: sha(HERE / name) for name in SOURCE_FILES},
                 'outputs': {name: sha(build / name) for name in ('NativeSleepDuplex', 'PowerEvents')},
                 'commands': commands, 'audioOpened': False, 'powerRequested': False}
        write(out / 'n07/N07-BUILD-PROOF.json', proof)
        assets = {path.relative_to(out).as_posix(): sha(path) for path in sorted(out.rglob('*')) if path.is_file()}
        config = {'schemaVersion': 1, 'assetRoot': inputs['policy']['assetRoot'],
                  'stagingBase': inputs['policy']['stagingBase'], 'assetSHA256': assets,
                  'sourceManifestSHA256': proof['sourceManifestSHA256'],
                  'installedBinarySHA256': proof['installedBinarySHA256'],
                  'executionIdentity': dict(inputs['policy']['executionIdentity']), 'inventory': 'qa-tools/NativeInventory',
                  'probe': 'qa-tools/NativeProbe', 'observer': 'n07/PowerEvents',
                  'duplex': 'n07/NativeSleepDuplex', 'bundle': '/Library/Audio/Plug-Ins/HAL/BetweenNative.driver'}
        write(out / 'n07/N07-FrozenInputs.json', config)
        review = {'status': 'REVIEW_REQUIRED_NOT_AUTHORIZATION', 'nativeN07': 'NOT_RUN',
                  'assetSHA256': assets, 'configSHA256': sha(out / 'n07/N07-FrozenInputs.json'),
                  'bootstrapSHA256': {'/usr/bin/python3': sha('/usr/bin/python3'), '/usr/bin/pmset': sha('/usr/bin/pmset'),
                                     'n07/n07_coordinator.py': sha(out / 'n07/n07_coordinator.py'),
                                     'n07/lifecycle_qa.py': sha(out / 'n07/lifecycle_qa.py')},
                  'audioOpened': False, 'powerRequested': False,
                  'requiredParentGuard': 'fresh approved default UIDs, protected process/preservation split proof, ended/exported QA workers; no automatic baseline adoption'}
        write(out / 'n07/REVIEW-REQUIRED-N07.json', review)
        verify_frozen(inputs)
        write(out / 'StagingAssets.json', {'status': 'BUILT_REVIEW_REQUIRED_NOT_EXECUTED',
              'files': [{'path': path.relative_to(out).as_posix(), 'sha256': sha(path), 'bytes': path.stat().st_size}
                        for path in sorted(out.rglob('*')) if path.is_file()], 'nativeN07': 'NOT_RUN'})
        return out
    finally:
        write(build / 'BuildCommands.json', {'commands': commands, 'audioOpened': False, 'powerRequested': False})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('source-tree', 'source-manifest', 'build-report', 'metadata-tools', 'build-dir', 'output', 'execution-policy'):
        parser.add_argument('--' + option, required=True, type=Path)
    args = parser.parse_args()
    print(build_assets(args))


if __name__ == '__main__':
    main()
