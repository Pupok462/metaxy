#!/usr/bin/env python3
"""Actual coordinator functions with only in-memory process/power/evidence stubs."""
import ast
import copy
import datetime
import json
from pathlib import Path
import signal
import subprocess
import types
import unittest
SOURCE = Path(__file__).resolve().with_name('n07_coordinator.py')

class FakePath:
    def __init__(self, text): self.text = str(text)
    def __truediv__(self, name): return FakePath(self.text + '/' + name)
    @property
    def name(self): return self.text.rsplit('/', 1)[-1]
    @property
    def parent(self): return FakePath(self.text.rsplit('/', 1)[0])
    def __str__(self): return self.text
    def __eq__(self, other): return isinstance(other, FakePath) and self.text == other.text
    def read_text(self): return '[]\n'
    def mkdir(self, **kwargs): pass
    def absolute(self): return self

def functions(raw, names, namespace):
    body = [node for node in ast.parse(raw).body
            if isinstance(node, ast.FunctionDef) and node.name in names]
    assert len(body) == len(names)
    exec(compile(ast.Module(body=body, type_ignores=[]), str(SOURCE), 'exec'), namespace)

def fixture(options=None):
    options = options or {}
    events, writes, commands = [], {}, []
    class Child:
        pid = 777
        done = False
        def poll(self): return 0 if self.done else None
        def send_signal(self, value):
            events.append(['term', int(value)])
            if options.get('termError'): raise OSError('TERM refused')
        def wait(self, timeout):
            events.append(['wait', timeout])
            if timeout == 55 and options.get('forced'):
                raise subprocess.TimeoutExpired(['MOCK'], timeout)
            if timeout == 5 and options.get('finalWaitError'):
                raise subprocess.TimeoutExpired(['MOCK'], timeout)
            self.done = True
            return 0
    child = Child()
    def write(path, value):
        events.append(['write', path.name])
        if path.name == options.get('writeError'):
            raise OSError('mock evidence failure ' + path.name)
        writes[str(path)] = copy.deepcopy(value)
    def command(argv):
        argv = list(argv)
        commands.append(argv)
        events.append(['command', argv])
        result = {'argv': argv, 'returncode': 0, 'stdout': '', 'stderr': ''}
        if 'schedule' in argv and 'cancel' not in argv and options.get('scheduleError'):
            raise subprocess.TimeoutExpired(argv, 30)
        if 'cancel' in argv:
            if options.get('cancelError'): raise OSError('mock cancel failure')
            result['returncode'] = 1 if options.get('cancelStatus') else 0
            result['stderr'] = 'MOCK already consumed event' if options.get('cancelStatus') else ''
        if argv == ['/usr/bin/pmset', '-g', 'sched']:
            after = any('cancel' in row for row in commands)
            if after and options.get('readbackError'): raise OSError('mock readback failure')
            result['stdout'] = 'audio.between.native.qa.n07.owned' if (
                not after or options.get('remainingWake')) else ''
            if after and options.get('readbackStatus'): result['returncode'] = 1
        if 'sleepnow' in argv and options.get('sleepError'):
            result['returncode'] = 1
        return result
    def killpg(pid, value):
        # This is an in-memory stub; never the real os module.
        events.append(['kill', pid, int(value)])
        if options.get('killError'): raise OSError('mock KILL failure')
    life = types.SimpleNamespace(
        write=write, command=command, power_events=lambda _: [{'event': 'registered'}],
        evaluate_events=lambda *args: {'pairs': [1], 'powerNotificationPairPassed': True},
        filtered_powerlog=lambda _: {'actualSleepAndFullWake': True})
    ns = {'subprocess': types.SimpleNamespace(Popen=lambda *a, **k: child,
          TimeoutExpired=subprocess.TimeoutExpired), 'uuid': types.SimpleNamespace(
          uuid4=lambda: types.SimpleNamespace(hex='owned')), 'dt': datetime,
          'time': types.SimpleNamespace(time=lambda: 100.0, sleep=lambda _: None),
          'signal': signal, 'os': types.SimpleNamespace(killpg=killpg), 'life': life,
          'STOPPING': False, 'CLEANUP': {'forced': [], 'errors': []}, 'json': json,
          'read_inventory': lambda *args: ({}, []), 'defaults_equal': lambda *args: True}
    functions(SOURCE.read_bytes(), {'cleanup_error', 'cleanup_write', 'cleanup_ok',
                                  'stop_owned', 'sleep_one'}, ns)
    if options.get('stopBoundaryError'):
        def failed_stop(*args): raise RuntimeError('unexpected observer-stop failure')
        ns['stop_owned'] = failed_stop
    return ns, child, events, writes, commands

def run_sleep(options):
    ns, child, events, writes, commands = fixture(options)
    result = error = None
    try:
        result = ns['sleep_one']({'observer': 'MOCK'}, FakePath('cycle'), 30, {})
    except BaseException as value:
        error = str(value)
    return ns, events, writes, commands, result, error

def execute_case(role=None, forced=False, stop_error=False, work_error=False, stop_boundary_error=False):
    ns, child, events, writes, commands = fixture()
    ns.update({'os': types.SimpleNamespace(geteuid=lambda: 0), 'check_identity': lambda *args: {},
               'immutable': lambda *a, **k: None, 'sha': lambda _: 'image',
               'Path': FakePath, '__file__': 'MOCK',
               'SimpleNamespace': types.SimpleNamespace, 'REMAINING': []})
    ns['life'].__file__ = 'MOCK-LIFE'
    config = {'stagingBase': 'BASE', 'inventory': 'MOCK', 'probe': 'MOCK', 'bundle': 'MOCK',
              'configSHA256': 'config', 'assetSHA256': {}, 'installedBinarySHA256': 'image'}
    ns['bounded_json'] = lambda _: {'configSHA256': 'config', 'assetSHA256': {},
        'bootstrapSHA256': {name: 'image' for name in ('/usr/bin/python3', '/usr/bin/pmset',
                              'n07/n07_coordinator.py', 'n07/lifecycle_qa.py')}}
    ns['life'].base_capture = lambda *a: {'idleReasons': [], 'deviceInspectionPassed': True,
        'inventory': {}, 'bootUUID': 'boot', 'bundle': {'sha256': 'tree'}}
    ns['awake_smoke'] = lambda *a: None
    ns['start_duplex'] = lambda *a: (child, FakePath('RESULT'))
    ns['wait_ready'] = lambda *a: None
    ns['finish_duplex'] = lambda *a, **k: None
    def mark(actual_role):
        if role == actual_role:
            if forced: ns['CLEANUP']['forced'].append({'role': actual_role})
            if stop_error: ns['cleanup_error'](actual_role, 'MOCK-stop', OSError('stop failed'))
    def sleep(*a):
        mark('observer')
        if work_error: raise RuntimeError('original cycle work failed')
        return {'pairs': [1]}
    ns['sleep_one'] = sleep
    def stop(*a):
        if stop_boundary_error: raise RuntimeError('unexpected duplex-stop failure')
        mark('duplex')
        return {'forced': forced, 'role': 'duplex'}
    ns['stop_owned'] = stop
    functions(SOURCE.read_bytes(), {'cycle_plan', 'execute'}, ns)
    rc = ns['execute'](config, FakePath('BASE/lifecycle-results/run'), FakePath('REVIEW'))
    return rc, writes['BASE/lifecycle-results/run/N07-RESULT.json']

class Cleanup(unittest.TestCase):
    def test_exact_wake_cleanup_even_other_failure(self):
        options = [{}, {'forced': True}, {'forced': True, 'finalWaitError': True},
            {'termError': True}, {'forced': True, 'killError': True}, {'cancelError': True},
            {'cancelStatus': True}, {'readbackError': True}, {'readbackStatus': True},
            {'remainingWake': True}, {'writeError': 'observer-STOP-RESULT.json'},
            {'writeError': 'observer-FORCED-KILL-INTENT.json', 'forced': True},
            {'writeError': 'cancel-exact-wake-result.json'}, {'writeError': 'POWER-CLEANUP.json'},
            {'scheduleError': True}, {'sleepError': True, 'cancelError': True},
            {'writeError': 'POWER-ACTIONS.json'}, {'stopBoundaryError': True},
            {'cancelStatus': True, 'remainingWake': True}, {'cancelStatus': True, 'readbackError': True}]
        for opts in options:
            with self.subTest(opts=opts):
                ns, events, writes, commands, result, error = run_sleep(opts)
                expected = not opts or opts == {'cancelStatus': True}
                self.assertEqual(bool(result), expected)
                self.assertEqual(error is None, expected)
                if any('schedule' in row and 'cancel' not in row for row in commands):
                    last = max(i for i, row in enumerate(commands) if 'cancel' in row)
                    self.assertIn(['/usr/bin/pmset', '-g', 'sched'], commands[last + 1:])
                if opts.get('forced'):
                    self.assertTrue(ns['CLEANUP']['forced'])
                    self.assertLess(events.index(['write', 'observer-FORCED-KILL-INTENT.json']),
                                    events.index(['kill', 777, int(signal.SIGKILL)]))
                if opts == {'cancelStatus': True}:
                    self.assertEqual(writes['cycle/POWER-CLEANUP.json']['wakeOutcome'], 'ALREADY_ABSENT_VERIFIED')
                    self.assertEqual(writes['cycle/cancel-exact-wake-result.json']['returncode'], 1)

    def test_forced_or_stop_failure_prevents_terminal_pass(self):
        for role in ('observer', 'duplex'):
            for forced, stop_error in ((True, False), (False, True)):
                with self.subTest(role=role, forced=forced):
                    rc, report = execute_case(role, forced, stop_error)
                    self.assertEqual(rc, 1)
                    self.assertEqual(report['sleepDuplex20CycleComponent'], 'FAIL')
                    self.assertFalse(report['cleanupSucceeded'])
                    self.assertEqual(len(report['cycles']), 1)

    def test_original_and_cleanup_errors_both_survive(self):
        rc, report = execute_case(work_error=True, stop_boundary_error=True)
        self.assertEqual(rc, 1)
        self.assertEqual(report['workErrors'][0]['error'], 'original cycle work failed')
        self.assertEqual(report['cleanup']['errors'][0]['action'], 'stop-boundary')

    def test_full_plan_graceful_success_is_only_component(self):
        rc, report = execute_case()
        self.assertEqual(rc, 0)
        self.assertEqual(report['sleepDuplex20CycleComponent'], 'PASS')
        self.assertEqual(report['N07'], 'NOT_RUN')
        self.assertEqual(len(report['cycles']), 20)
        self.assertEqual(sum(row['seconds'] for row in report['cycles']), 1740)
        self.assertEqual(sum(row['seconds'] == 600 for row in report['cycles']), 2)


if __name__ == '__main__':
    unittest.main(verbosity=2)
