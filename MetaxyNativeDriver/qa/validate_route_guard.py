#!/usr/bin/env python3
"""Offline controls for complete, immutable default routes and strict activity."""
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
    p.add_argument('--config', type=Path, required=True)
    p.add_argument('--artifacts', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    a = p.parse_args()
    if a.artifacts.exists() or a.output.exists():
        p.error('New artifacts and output paths required')
    a.artifacts.mkdir(parents=True)
    spec = importlib.util.spec_from_file_location('acceptance', HERE/'run_acceptance.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.configure(a.config)
    ast.parse((HERE/'run_acceptance.py').read_text())
    snapshot = dict(readOnly=True, devicesComplete=True, processesComplete=True,
                    defaultsComplete=True, detailsComplete=True,
                    defaultInputUID='input-A', defaultOutputUID='output-A',
                    defaultSystemOutputUID='system-A',
                    devices=[dict(id=1, uid=module.NATIVE_UID, runningKnown=True, running=False)],
                    processes=[])

    class FakeInventory:
        def __init__(self, label, value):
            self.out = a.artifacts/label
            self.out.mkdir()
            self.value = copy.deepcopy(value)
            self.expected_defaults = None

        def snapshot(self):
            return copy.deepcopy(self.value)

    results = []

    def reject(label, action, error_type=RuntimeError):
        try:
            action()
        except error_type as error:
            results.append(dict(control=label, status='PASS', rejection=str(error)))
        else:
            results.append(dict(control=label, status='FAIL', reason='Invalid input accepted'))

    tool = FakeInventory('steady', snapshot)
    module.inventory_check(tool, tool.out, 0, module.NATIVE_UID)
    module.inventory_check(tool, tool.out, 1, module.NATIVE_UID)
    assert json.loads((tool.out/'DEFAULTS-EXPECTED.json').read_text()) == tool.expected_defaults
    results.append(dict(control='first_complete_snapshot_pins_three_defaults', status='PASS'))
    for i, key in enumerate(module.DEFAULT_KEYS):
        tool.value[key] += '-changed'
        reject('reject_changed_'+key,
               lambda: module.inventory_check(tool, tool.out, i+2, module.NATIVE_UID),
               module.DefaultRouteChanged)
        tool.value = copy.deepcopy(snapshot)
    tool.value['defaultOutputUID'] = 'output-B'
    reject('idle_wait_cannot_hide_route_change',
           lambda: module.wait_clean(tool, tool.out, module.NATIVE_UID, 30, 60),
           module.DefaultRouteChanged)
    for label, mutation in [('missing_default_uid', lambda v: v.pop('defaultOutputUID')),
                            ('empty_default_uid', lambda v: v.update(defaultInputUID='')),
                            ('incomplete_default_visibility', lambda v: v.update(defaultsComplete=False)),
                            ('foreign_audio', lambda v: v['processes'].append(dict(known=True, pid=999, input=True, inputDevices=[1], output=False, outputDevices=[]))),
                            ('unknown_device_activity', lambda v: v['devices'][0].update(runningKnown=False))]:
        bad = copy.deepcopy(snapshot)
        mutation(bad)
        other = FakeInventory(label, bad)
        reject(label, lambda: module.inventory_check(other, other.out, 0, module.NATIVE_UID))
    result = dict(status='PASS' if all(row['status'] == 'PASS' for row in results) else 'FAIL',
                  audioStarted=False, syntax='PASS', controls=results,
                  observerCadence='Unchanged: external snapshots every 5 seconds, original client strict guard every 1 second.',
                  scope='Synthetic inventory only. No HAL tools, installed driver or audio callbacks executed.')
    a.output.write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps(result, indent=2))
    return 0 if result['status'] == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(main())
