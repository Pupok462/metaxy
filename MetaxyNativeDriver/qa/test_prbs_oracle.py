#!/usr/bin/env python3
"""Compile and run only the two original pure PRBS/Oracle controls. No HAL/audio."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-tree', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    tree = args.source_tree.resolve()
    out = args.output.resolve()
    if HERE != tree / 'qa' or (tree / 'qa').is_symlink():
        parser.error('Runner must be selected source-tree/qa')
    if out.exists() or args.output.is_symlink() or out == tree or tree in out.parents:
        parser.error('Fresh output outside source tree required')
    spec = importlib.util.spec_from_file_location('prbs_qa_build', HERE / 'build_qa_clients.py')
    builder = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(builder)
    before = builder.snapshot(tree, HERE)
    runner_before = sha(Path(__file__))
    # All paths are source-bound. Neither native suite main nor any valid native
    # CLI is invoked. test_suite_oracle includes it only under a renamed main.
    cases = [('prbs-sequence', HERE / 'test_prbs_sequence.cpp', []),
             ('suite-oracle', HERE / 'test_suite_oracle.cpp',
              ['-framework', 'CoreAudio', '-framework', 'CoreFoundation'])]
    for _, source, _ in cases:
        if not source.is_file() or source.resolve() != source:
            parser.error('Missing or linked pure control source')
    compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'clang++'], text=True).strip()
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    flags = [compiler, '-std=c++20', '-O2', '-Wall', '-Wextra', '-Werror',
             '-arch', 'arm64', '-mmacosx-version-min=15.0', '-isysroot', sdk,
             '-I', str(HERE), '-I', str(tree / 'include')]
    out.mkdir(parents=True)
    rows = []
    failure = None
    after = None
    try:
        for name, source, frameworks in cases:
            binary = out / name
            command = flags + [str(source)] + frameworks + ['-o', str(binary)]
            row = {'name': name, 'compileArgv': command}
            rows.append(row)
            for phase, argv, timeout in [('compile', command, 90), ('test', [str(binary)], 10)]:
                with (out / (name + '.' + phase + '.stdout')).open('wb') as stdout, \
                     (out / (name + '.' + phase + '.stderr')).open('wb') as stderr:
                    result = subprocess.run(argv, stdout=stdout, stderr=stderr, timeout=timeout)
                row[phase + 'ExitCode'] = result.returncode
                if result.returncode:
                    raise RuntimeError(name + ' ' + phase + ' failed')
                if phase == 'compile':
                    row['binarySHA256'] = sha(binary)
                else:
                    value = json.loads((out / (name + '.test.stdout')).read_text())
                    if value.get('status') != 'PASS' or value.get('HALCalls') != 0 or value.get('audioStarted') is not False or value.get('assertions', 0) <= 0:
                        raise RuntimeError(name + ' pure report invalid')
                    row['pureReport'] = value
    except Exception as error:
        failure = repr(error)
    try:
        after = builder.snapshot(tree, HERE)
        if after != before or sha(Path(__file__)) != runner_before:
            raise RuntimeError('Source inputs changed during pure build/test')
    except Exception as error:
        failure = (failure + '; ' if failure else '') + repr(error)
    report = {'status': 'FAIL' if failure else 'PASS', 'failure': failure,
              'sourceTree': str(tree), 'inputsBefore': before, 'inputsAfter': after,
              'runnerSHA256': runner_before, 'steps': rows,
              'HALCalls': 0, 'audioStarted': False}
    (out / 'RESULT.json').write_text(json.dumps(report, indent=2) + '\n')
    return 1 if failure else 0


if __name__ == '__main__':
    raise SystemExit(main())
