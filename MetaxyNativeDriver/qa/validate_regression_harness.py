#!/usr/bin/env python3
"""Offline QA-oracle checks. Fixtures never qualify a new installed driver."""
import argparse
import ast
import copy
import importlib.util
import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--fixtures', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    a = p.parse_args()
    spec = importlib.util.spec_from_file_location('regression', HERE/'run_native_regression.py')
    r = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(r)
    ast.parse((HERE/'run_native_regression.py').read_text())
    checks = []
    for row in r.plan():
        kind = row['kind']
        if kind == 'latency':
            name = ('legacy' if row['legacy'] else 'native')+'-final-native-latency-q'+str(row['quantum'])+'.json'
            if row['legacy'] and row['quantum'] == 256:
                name = 'legacy-final-latency-q256-repeat.json'
        elif kind == 'multi':
            name = 'final-'+row['label']+'.json'
        else:
            name = {'crash': 'final-native-crash.json', 'silence-cycle': 'final-native-silence-epoch-60s.json', 'cycles': 'final-native-cycles-1000.json', 'conversion': 'final-native-conversion.json'}[kind]
        value = json.loads((a.fixtures/name).read_text())
        adaptations = []
        if kind in ('multi', 'latency'):
            value['activeSignalSeconds'] = row['duration']
            adaptations.append('Synthetic activeSignalSeconds field absent from historical schema; duration predicate tested separately')
        if kind == 'silence-cycle':
            # The old writer trace had six-significant-digit double rounding.
            # Construct exact synthetic clock coordinates from the reported
            # uint64 writer interval origin for evaluator testing only.
            for client in value['clients']:
                if client['role'] == 'writer':
                    first = value['writers'][0][0]['first']
                    for i, point in enumerate(client['trace']):
                        point['sample'] = first+i*row['quantum']
            adaptations.append('Exact synthetic writer trace from uint64 interval start, replacing rounded historical double JSON; not new native evidence')
        try:
            r.evaluate_pcm(row, value, (125, 3))
            checks.append({'case': row['label'], 'status': 'PASS', 'fixture': name, 'adaptations': adaptations})
        except Exception as error:
            checks.append({'case': row['label'], 'status': 'FAIL', 'error': repr(error)})
    row = next(x for x in r.plan() if x['kind'] == 'multi')
    value = json.loads((a.fixtures/('final-'+row['label']+'.json')).read_text())
    value['activeSignalSeconds'] = row['duration']
    negatives = []
    def reject(label, callback):
        try:
            callback()
            negatives.append({'control': label, 'status': 'FAIL', 'reason': 'Accepted invalid input'})
        except (AssertionError, RuntimeError):
            negatives.append({'control': label, 'status': 'PASS'})
    for label, mutation in [('wrong_pcm', lambda x: x['clients'][0].update(mismatches=1)), ('clock_drift', lambda x: x['clients'][0]['trace'][1].update(host=x['clients'][0]['trace'][1]['host']+100)), ('short_duration', lambda x: x.update(activeSignalSeconds=9.99)), ('nonrestored_quantum', lambda x: x.update(quantumRestored=False))]:
        bad = copy.deepcopy(value)
        mutation(bad)
        reject(label, lambda: r.evaluate_pcm(row, bad, (125, 3)))
    legacy = json.loads((a.fixtures/'legacy-final-native-latency-q256.json').read_text())
    reject('historical_guard_rejection_stays_fail', lambda: r.evaluate_pcm(dict(kind='latency'), legacy, (125, 3)))
    rounded = json.loads((a.fixtures/'final-native-silence-epoch-60s.json').read_text())
    silence = next(x for x in r.plan() if x['kind'] == 'silence-cycle')
    reject('rounded_clock_trace_not_accepted', lambda: r.evaluate_pcm(silence, rounded, (125, 3)))
    snapshot = dict(readOnly=True, devicesComplete=True, processesComplete=True, defaultsComplete=True, detailsComplete=True, devices=[dict(id=1, uid='u', runningKnown=True, running=False)], processes=[])
    r.strict_activity(snapshot, 'u')
    for label, mutation in [('incomplete', lambda x: x.update(processesComplete=False)), ('foreign_audio', lambda x: x['processes'].append(dict(known=True, input=True, inputDevices=[1], output=False, outputDevices=[], pid=999))), ('unknown_device_running', lambda x: x['devices'][0].update(runningKnown=False))]:
        bad = copy.deepcopy(snapshot)
        mutation(bad)
        reject(label, lambda: r.strict_activity(bad, 'u', {123}))
    result = {'status': 'PASS' if all(c['status'] == 'PASS' for c in checks+negatives) else 'FAIL', 'audioStarted': False, 'syntax': 'PASS', 'caseCount': len(r.plan()), 'compatibility': checks, 'negativeControls': negatives, 'timebase': {'numer': 125, 'denom': 3}, 'scope': 'Offline oracle tests only. Adapted historical fixtures and synthetic fields cannot qualify any new native driver identity.'}
    a.output.write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps(result, indent=2))
    return 0 if result['status'] == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(main())
