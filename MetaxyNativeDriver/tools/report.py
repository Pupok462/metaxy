#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Offline acceptance validator. Never installs, loads or executes report commands."""
import argparse
import copy
import hashlib
import importlib.util
import json
from pathlib import Path, PurePosixPath
import re
import sys
import tempfile

REQUIREMENTS = tuple(f'{prefix}{i:02d}' for prefix, count in [('F', 12), ('L', 6), ('R', 8), ('S', 3), ('I', 3), ('D', 5)] for i in range(1, count + 1))
MANDATORY = tuple([f'TU{i:02d}' for i in range(1, 19)] + [f'TA{i:02d}' for i in range(1, 4)] + [f'N{i:02d}' for i in range(1, 13)])
GATES = {
    'G0': ['SCOPE', 'PROVENANCE'],
    'G1': [f'TU{i:02d}' for i in range(1, 11)] + ['TU16', 'TU17'],
    'G2': ['TU11', 'TU12', 'TU13', 'TU14', 'ASAN-UBSAN', 'TSAN', 'RT-REVIEW', 'TU18'],
    'G3': ['TU15', 'TA03', 'REBUILD'],
    'G4': [f'N{i:02d}' for i in range(1, 8)] + ['N09'],
    'G5': ['N03', 'N08'],
    'G6': ['TA01', 'TA02', 'APP-VERIFY', 'APP-BUILD', 'APP-TEST', 'N10', 'N11'],
    'G7': ['N12', 'PRODUCTION-SIGNING', 'NOTARIZATION', 'CLEAN-MAC', 'SYSTEM-CLEANUP'],
    'G8': ['REPORT-VALIDATOR', 'LOCAL-CLEANUP', 'HANDOFF'],
}
STATUSES = {'PASS', 'FAIL', 'NOT_RUN', 'BLOCKED', 'SKIP'}
LEVELS = ['SPECIFIED', 'LOCAL_IMPLEMENTED', 'NATIVE_VALIDATED', 'APP_VALIDATED', 'RELEASE_READY']
HEX = re.compile(r'^[0-9a-f]{64}$')


def aggregate(statuses):
    values = set(statuses)
    if not values: return 'NOT_RUN'
    if values == {'PASS'}: return 'PASS'
    if 'FAIL' in values: return 'FAIL'
    if 'BLOCKED' in values: return 'BLOCKED'
    return 'NOT_RUN'


def safe_path(root, value):
    if not isinstance(value, str) or not value or '\\' in value:
        raise ValueError('invalid evidence path')
    parts = PurePosixPath(value).parts
    if PurePosixPath(value).is_absolute() or '..' in parts or any(part.lower() in {'.ssh', '.aws', '.env', 'keychain', 'secrets'} for part in parts):
        raise ValueError('unsafe evidence path: ' + value)
    path = root.joinpath(*parts)
    current = root
    for part in parts:
        current = current / part
        if current.is_symlink(): raise ValueError('symlink evidence forbidden: ' + value)
    if not path.exists() or root not in path.resolve().parents:
        raise ValueError('missing/outside evidence: ' + value)
    return path


def unique(items, label):
    if not isinstance(items, list) or any(not isinstance(x, dict) or not isinstance(x.get('id'), str) for x in items):
        raise ValueError(label + ' must be records with IDs')
    result = {x['id']: x for x in items}
    if len(result) != len(items): raise ValueError('duplicate ' + label + ' ID')
    return result


def validate(report, root):
    root = root.resolve()
    if report.get('schemaVersion') != 1 or report.get('readiness') not in LEVELS or not report.get('runId'):
        raise ValueError('schema/version/readiness/run ID invalid')
    source = report['source']
    source_path = safe_path(root, source['manifest'])
    if hashlib.sha256(source_path.read_bytes()).hexdigest() != source['sha256']:
        raise ValueError('source manifest hash mismatch')
    if not all(report['environment'].get(k) for k in ('macOS', 'build', 'arch', 'sdk', 'clang')):
        raise ValueError('incomplete environment')
    spec = importlib.util.spec_from_file_location('native_manifest', Path(__file__).resolve().parents[1] / 'build.py')
    native = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(native)
    hashes = set()
    artifact_paths = set()
    for artifact in report['artifacts']:
        if artifact['path'] in artifact_paths: raise ValueError('duplicate artifact path')
        artifact_paths.add(artifact['path'])
        path = safe_path(root, artifact['path'])
        if not HEX.fullmatch(artifact['sha256']): raise ValueError('invalid artifact hash')
        actual = native.tree(path)['sha256'] if path.is_dir() else native.sha(path)
        if actual != artifact['sha256']: raise ValueError('artifact hash mismatch: ' + artifact['path'])
        hashes.add(actual)
    if not hashes: raise ValueError('no verified artifacts')
    cases = unique(report['cases'], 'case')
    if not set(MANDATORY).union(*GATES.values()) <= cases.keys():
        raise ValueError('mandatory cases missing')
    for case in cases.values():
        for key in ('requirements', 'status', 'command', 'exitCode', 'expected', 'observed', 'durationSeconds', 'artifactSha256', 'seed', 'evidence', 'blocker'):
            if key not in case: raise ValueError('case field missing: ' + key)
        if case['status'] not in STATUSES or not isinstance(case['durationSeconds'], (float, int)) or case['durationSeconds'] < 0:
            raise ValueError('invalid case status/duration')
        if not isinstance(case['requirements'], list) or not set(case['requirements']) <= set(REQUIREMENTS):
            raise ValueError('unknown requirement reference')
        if not isinstance(case['evidence'], list): raise ValueError('evidence must be an array')
        for evidence in case['evidence']: safe_path(root, evidence)
        if case['status'] == 'PASS':
            if not all(case[k] for k in ('command', 'expected', 'observed', 'evidence')) or case['exitCode'] != 0 or case['artifactSha256'] not in hashes:
                raise ValueError('incomplete/unbound PASS: ' + case['id'])
        elif not case['blocker']:
            raise ValueError('non-PASS needs explanation: ' + case['id'])
    requirements = unique(report['requirements'], 'requirement')
    gates = unique(report['gates'], 'gate')
    if set(requirements) != set(REQUIREMENTS) or set(gates) != set(GATES):
        raise ValueError('mandatory requirement/gate IDs differ')
    for records, gate in ((requirements, False), (gates, True)):
        for identifier, row in records.items():
            ids = row.get('caseIds')
            if not ids or len(ids) != len(set(ids)) or not set(ids) <= cases.keys():
                raise ValueError('invalid case references: ' + identifier)
            if gate and not set(GATES[identifier]) <= set(ids):
                raise ValueError('mandatory gate cases omitted: ' + identifier)
            if row['status'] != aggregate(cases[c]['status'] for c in ids):
                raise ValueError('derived status mismatch: ' + identifier)
    cleanup = report['cleanup']
    safe_path(root, cleanup['ledger'])
    if cleanup['status'] != cases['LOCAL-CLEANUP']['status']:
        raise ValueError('cleanup status mismatch')
    required = ['G0', 'G1', 'G2', 'G3', 'G8']
    highest = 0
    for level, extra in [(1, []), (2, ['G4', 'G5']), (3, ['G6']), (4, ['G7'])]:
        required += extra
        if all(gates[g]['status'] == 'PASS' for g in required): highest = level
        else: break
    if LEVELS.index(report['readiness']) > highest:
        raise ValueError('inflated readiness')
    return {'status': 'PASS', 'cases': len(cases), 'requirements': len(requirements), 'gates': len(gates), 'readiness': report['readiness']}


def self_test(output):
    """A positive fixture plus adversarial mutations; does not accept unchecked reports."""
    output = output.resolve()
    if output.exists(): raise ValueError('self-test output must be new')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='report-validator-', dir=output.parent) as temp:
        root = Path(temp)
        (root / 'evidence.txt').write_text('synthetic fixture\n')
        digest = hashlib.sha256((root / 'evidence.txt').read_bytes()).hexdigest()
        ids = sorted(set(MANDATORY).union(*GATES.values()))
        fixture = {'schemaVersion': 1, 'runId': 'validator-fixture', 'readiness': 'LOCAL_IMPLEMENTED',
                   'source': {'revision': None, 'manifest': 'evidence.txt', 'sha256': digest},
                   'environment': dict.fromkeys(('macOS', 'build', 'arch', 'sdk', 'clang'), 'fixture'),
                   'artifacts': [{'path': 'evidence.txt', 'sha256': digest, 'profile': 'test'}],
                   'cases': [{'id': c, 'requirements': [], 'status': 'PASS', 'command': 'synthetic test', 'exitCode': 0,
                              'expected': 'fixture', 'observed': 'fixture', 'durationSeconds': 0, 'artifactSha256': digest,
                              'seed': 1, 'evidence': ['evidence.txt'], 'blocker': None} for c in ids],
                   'requirements': [{'id': r, 'status': 'PASS', 'caseIds': ['TU01']} for r in REQUIREMENTS],
                   'gates': [{'id': g, 'status': 'PASS', 'caseIds': cs} for g, cs in GATES.items()],
                   'cleanup': {'ledger': 'evidence.txt', 'status': 'PASS'}}
        results = [{'id': 'positive', 'status': validate(fixture, root)['status']}]
        def mutate(label, change):
            test = copy.deepcopy(fixture)
            change(test)
            try: validate(test, root)
            except (ValueError, KeyError, TypeError):
                results.append({'id': label, 'status': 'PASS', 'observed': 'rejected'})
            else: raise ValueError('validator accepted negative control: ' + label)
        release = copy.deepcopy(fixture)
        release['readiness'] = 'RELEASE_READY'
        results.append({'id': 'positive-release', 'status': validate(release, root)['status']})
        production = ('PRODUCTION-SIGNING', 'NOTARIZATION', 'CLEAN-MAC', 'SYSTEM-CLEANUP')
        for identifier in production:
            def omitted_link(r, identifier=identifier):
                r['readiness'] = 'RELEASE_READY'
                next(g for g in r['gates'] if g['id'] == 'G7')['caseIds'].remove(identifier)
            mutate('release-omitted-link-' + identifier, omitted_link)
            def omitted_case(r, identifier=identifier):
                r['cases'] = [c for c in r['cases'] if c['id'] != identifier]
            mutate('missing-production-case-' + identifier, omitted_case)
            def release_blocked(r, identifier=identifier):
                r['readiness'] = 'RELEASE_READY'
                next(c for c in r['cases'] if c['id'] == identifier).update(status='BLOCKED', blocker='fixture pending')
                next(g for g in r['gates'] if g['id'] == 'G7')['status'] = 'BLOCKED'
            mutate('release-blocked-' + identifier, release_blocked)
        local = copy.deepcopy(fixture)
        for case in local['cases']:
            if case['id'] in production:
                case.update(status='NOT_RUN', blocker='fixture pending')
        next(g for g in local['gates'] if g['id'] == 'G7')['status'] = 'NOT_RUN'
        results.append({'id': 'local-with-production-pending', 'status': validate(local, root)['status']})
        mutate('duplicate-ID', lambda r: r['cases'].append(copy.deepcopy(r['cases'][0])))
        mutate('missing-ID', lambda r: r['cases'].pop())
        mutate('traversal', lambda r: r['cases'][0].update(evidence=['../evidence.txt']))
        mutate('absolute-path', lambda r: r['cases'][0].update(evidence=['/etc/passwd']))
        mutate('missing-evidence', lambda r: r['cases'][0].update(evidence=['missing.txt']))
        mutate('empty-PASS', lambda r: r['cases'][0].update(command=None))
        mutate('unbound-hash', lambda r: r['cases'][0].update(artifactSha256='0' * 64))
        mutate('tampered-artifact', lambda r: r['artifacts'][0].update(sha256='0' * 64))
        mutate('omitted-gate-case', lambda r: r['gates'][1].update(caseIds=['TU01']))
        mutate('blocked-PASS-gate', lambda r: next(c for c in r['cases'] if c['id'] == 'TU01').update(status='BLOCKED', blocker='test'))
        def inflated(r):
            r['readiness'] = 'NATIVE_VALIDATED'
            next(c for c in r['cases'] if c['id'] == 'N01').update(status='BLOCKED', blocker='test')
            next(g for g in r['gates'] if g['id'] == 'G4')['status'] = 'BLOCKED'
        mutate('inflated-readiness', inflated)
        (root / 'link').symlink_to(root / 'evidence.txt')
        mutate('symlink-evidence', lambda r: r['cases'][0].update(evidence=['link']))
        output.write_text(json.dumps({'status': 'PASS', 'checks': results}, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['validate', 'self-test'])
    parser.add_argument('path', type=Path)
    args = parser.parse_args()
    try:
        if args.action == 'self-test': self_test(args.path); result = {'status': 'PASS'}
        else: result = validate(json.loads(args.path.read_text()), args.path.parent)
        print(json.dumps(result))
    except (ValueError, KeyError, TypeError, OSError) as error:
        print(str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
