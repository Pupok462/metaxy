#!/usr/bin/env python3
"""Offline oracle and whole-HAL guard controls; no audio/power/account calls."""
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import lifecycle_qa as l
import n07_coordinator as n

class PowerOracle(unittest.TestCase):

    def valid(self):
        return [{'event': 'registered', 'timebaseNumer': 1, 'timebaseDenom': 1}, {'event': 'willSleep', 'wallSeconds': 100, 'absoluteTicks': 1000000000, 'continuousTicks': 1000000000}, {'event': 'willPowerOn', 'wallSeconds': 161, 'absoluteTicks': 2000000000, 'continuousTicks': 62000000000}, {'event': 'hasPoweredOn', 'wallSeconds': 162, 'absoluteTicks': 3000000000, 'continuousTicks': 63000000000}, {'event': 'stopped', 'overflow': False}]

    def test_real_suspended_clock_pair(self):
        self.assertTrue(l.evaluate_events(self.valid(), 59)['powerNotificationPairPassed'])

    def test_wall_gap_is_not_sleep(self):
        events = self.valid()
        events[3]['absoluteTicks'] = events[3]['continuousTicks']
        self.assertFalse(l.evaluate_events(events, 59)['powerNotificationPairPassed'])

    def test_missing_pair_overflow_duplicate_rejected(self):
        for events in (self.valid()[:-1], [v for v in self.valid() if v['event'] != 'willPowerOn'], self.valid() + [{'event': 'registered', 'timebaseNumer': 1, 'timebaseDenom': 1}], self.valid() + [{'event': 'stopped', 'overflow': True}]):
            self.assertFalse(l.evaluate_events(events, 59)['powerNotificationPairPassed'])

    def test_duplicate_power_transition_and_bad_clock_rejected(self):
        for event in ('willSleep', 'willPowerOn', 'hasPoweredOn', 'willNotSleep'):
            events = self.valid()
            events.insert(2, dict(events[1], event=event))
            self.assertFalse(l.evaluate_events(events, 59)['powerNotificationPairPassed'])
        events = self.valid()
        events[2]['absoluteTicks'] = float('nan')
        self.assertFalse(l.evaluate_events(events, 59)['powerNotificationPairPassed'])

    def test_strict_visibility_and_activity(self):
        good = {'readOnly': True, 'devicesComplete': True, 'processesComplete': True, 'defaultsComplete': True, 'detailsComplete': True, 'devices': [{'uid': l.UID, 'runningKnown': True, 'running': 0}], 'processes': [{'known': True, 'input': 0, 'output': 0}]}
        self.assertEqual(l.strict_idle(good), [])
        for key in ('readOnly', 'devicesComplete', 'processesComplete', 'defaultsComplete', 'detailsComplete'):
            bad = copy.deepcopy(good)
            bad[key] = False
            self.assertTrue(l.strict_idle(bad))
        bad = copy.deepcopy(good)
        bad['processes'][0]['input'] = 1
        self.assertTrue(l.strict_idle(bad))

class N07Offline(unittest.TestCase):

    def test_mutable_json_rejects_hardlink_and_midread_change(self):
        with tempfile.TemporaryDirectory(dir=str(Path(tempfile.gettempdir()).resolve()), prefix='offline-mutable-') as directory:
            root = Path(directory)
            path = root / 'RESULT.json'
            path.write_text('{"ok":true}')
            self.assertEqual(n.bounded_json(path, mutable=True), {'ok': True})
            os.link(path, root / 'alias.json')
            with self.assertRaises(RuntimeError):
                n.bounded_json(path, mutable=True)
            (root / 'alias.json').unlink()
            original_fstat = os.fstat
            calls = []

            def mutate(fd):
                before = original_fstat(fd)
                calls.append(before)
                if len(calls) == 1:
                    path.write_text('{"ok":false}')
                return before
            with patch.object(n.os, 'fstat', side_effect=mutate):
                with self.assertRaisesRegex(RuntimeError, 'changed during bounded read'):
                    n.bounded_json(path, mutable=True)
            self.assertEqual(len(calls), 2)

    def test_nofollow_raw_names_and_bounded_json(self):
        with tempfile.TemporaryDirectory(dir=str(Path(tempfile.gettempdir()).resolve()), prefix='offline-nofollow-') as directory:
            root = Path(directory)
            (root / 'real').mkdir()
            (root / 'real/value.json').write_text('{"ok":true}')
            self.assertEqual(n.bounded_json(root / 'real/value.json'), {'ok': True})
            (root / 'leaf.json').symlink_to(root / 'real/value.json')
            (root / 'parent').symlink_to(root / 'real', target_is_directory=True)
            for path in (root / 'leaf.json', root / 'parent/value.json'):
                with self.assertRaises(RuntimeError):
                    n.bounded_json(path)
            with self.assertRaises(RuntimeError):
                n.bounded_file(root / 'real/value.json', 3)

    def test_exact_twenty_cycle_plan(self):
        plan = n.cycle_plan()
        self.assertEqual(len(plan), 20)
        for mode in ('idle', 'duplex'):
            group = [cycle for cycle in plan if cycle['mode'] == mode]
            self.assertEqual([cycle['number'] for cycle in group], list(range(1, 11)))
            self.assertEqual([cycle['seconds'] for cycle in group], [30] * 9 + [600])

    def test_owned_whole_hal_guard_has_no_unknown_exception(self):
        good = {'readOnly': True, 'devicesComplete': True, 'processesComplete': True, 'defaultsComplete': True, 'detailsComplete': True, 'devices': [{'uid': l.UID, 'id': 80, 'runningKnown': True, 'running': 1}], 'processes': [{'known': True, 'pid': 4321, 'input': 1, 'output': 1, 'inputDevices': [80], 'outputDevices': [80]}]}
        self.assertEqual(n.strict_owned(good, 4321), [])
        for key in l.COMPLETE_KEYS:
            bad = copy.deepcopy(good)
            bad[key] = False
            self.assertTrue(n.strict_owned(bad, 4321))
        for key, value in (('pid', 43210), ('inputDevices', []), ('outputDevices', [81]), ('known', False)):
            bad = copy.deepcopy(good)
            bad['processes'][0][key] = value
            self.assertTrue(n.strict_owned(bad, 4321))
        bad = copy.deepcopy(good)
        bad['devices'].append({'uid': 'foreign', 'id': 81, 'runningKnown': True, 'running': 1})
        self.assertTrue(n.strict_owned(bad, 4321))

    def test_duplex_result_rejects_missing_epoch_and_false_pass(self):
        good = {'status': 'PASS', 'componentStatus': 'PASS', 'sourceManifestSHA256': 'a' * 64, 'realUID': 511, 'effectiveUID': 511, 'cleanupSucceeded': True, 'telemetryRestoredDisabled': True, 'awakePhasesPassed': True, 'postWakeOnly': True, 'warmupFramesExcludedFromAwakePhases': 0, 'freshLeaseSeed': 2, 'freshLeaseIOEpoch': 2, 'addingWriterSeed': 2, 'addingWriterIOEpoch': 2}
        with tempfile.TemporaryDirectory(dir=str(Path(tempfile.gettempdir()).resolve()), prefix='offline-n07-') as directory:
            output = Path(directory)
            process = type('Ended', (), {'returncode': 0, 'poll': lambda self: 0})()
            for index, report in enumerate((good, dict(good, freshLeaseIOEpoch=1), dict(good, awakePhasesPassed=False), dict(good, realUID=501), dict(good, effectiveUID=0))):
                cycle = output / str(index)
                cycle.mkdir()
                (cycle / 'RESULT.json').write_text(json.dumps(report))
                if index == 0:
                    n.finish_duplex({'sourceManifestSHA256': 'a' * 64, 'executionIdentity': {'uid': 511}}, process, cycle, cycle, idle=True)
                else:
                    with self.assertRaises(RuntimeError):
                        n.finish_duplex({'sourceManifestSHA256': 'a' * 64, 'executionIdentity': {'uid': 511}}, process, cycle, cycle, idle=True)

if __name__ == '__main__':
    unittest.main(verbosity=2)
