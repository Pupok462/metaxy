#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original controls.
"""Portable uninstall controls; optional installed integration is read-only.

No test executes privileged apply, installer, receipt forget, restart or audio.
"""
import argparse
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'tools/uninstall.py'
CONFIG = None
RUN = None
spec = importlib.util.spec_from_file_location('native_uninstall', SCRIPT)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


def idle():
    return {'schemaVersion': 1, 'readOnly': True, 'devicesComplete': True,
            'processesComplete': True, 'defaultsComplete': True, 'detailsComplete': True,
            'devices': [{'id': 1, 'uid': tool.UID, 'runningKnown': True, 'running': 0},
                        {'id': 2, 'uid': 'physical.fixture', 'runningKnown': True, 'running': 0}],
            'processes': [{'objectID': 3, 'pid': 100, 'known': True, 'input': 0, 'output': 0,
                           'inputDevices': [], 'outputDevices': []}],
            'defaultInputUID': 'physical.fixture', 'defaultOutputUID': 'physical.fixture',
            'defaultSystemOutputUID': 'physical.fixture'}


class Controls(unittest.TestCase):
    def test_complete_idle_accepted(self):
        self.assertEqual(tool.strict_idle(idle())['defaultInputUID'], 'physical.fixture')

    def test_each_visibility_gap_refused(self):
        for key in ('readOnly', 'devicesComplete', 'processesComplete', 'defaultsComplete', 'detailsComplete'):
            with self.subTest(key=key):
                value = idle(); value[key] = False
                with self.assertRaisesRegex(RuntimeError, 'visibility incomplete'):
                    tool.strict_idle(value)

    def test_active_physical_device_also_refused(self):
        value = idle(); value['devices'][1]['running'] = 1
        with self.assertRaisesRegex(RuntimeError, 'active, unknown'):
            tool.strict_idle(value)

    def test_active_native_process_refused(self):
        value = idle(); value['processes'][0].update(input=1, inputDevices=[1])
        with self.assertRaisesRegex(RuntimeError, 'audio process'):
            tool.strict_idle(value)

    def test_unknown_process_refused(self):
        value = idle(); value['processes'][0]['known'] = False
        with self.assertRaisesRegex(RuntimeError, 'audio process'):
            tool.strict_idle(value)

    def test_native_missing_duplicate_and_same_display_irrelevant(self):
        value = idle(); value['devices'][0]['uid'] = 'native-like-name'
        with self.assertRaisesRegex(RuntimeError, 'not unique'):
            tool.strict_idle(value)
        value = idle(); value['devices'].append(copy.deepcopy(value['devices'][0]))
        with self.assertRaisesRegex(RuntimeError, 'duplicate'):
            tool.strict_idle(value)

    def test_default_native_refused_in_every_direction(self):
        for key in ('defaultInputUID', 'defaultOutputUID', 'defaultSystemOutputUID'):
            with self.subTest(key=key):
                value = idle(); value[key] = tool.UID
                with self.assertRaisesRegex(RuntimeError, 'Native is a default'):
                    tool.strict_idle(value)

    def test_unknown_default_refused(self):
        value = idle(); value['defaultInputUID'] = 'unknown'
        with self.assertRaisesRegex(RuntimeError, 'defaults incomplete'):
            tool.strict_idle(value)

    def test_malformed_boolean_integer_and_process_device_refused(self):
        for mutation in ('schema', 'id', 'running', 'devices'):
            with self.subTest(mutation=mutation):
                value = idle()
                if mutation == 'schema': value['schemaVersion'] = True
                if mutation == 'id': value['devices'][0]['id'] = True
                if mutation == 'running': value['devices'][0]['running'] = False
                if mutation == 'devices': value['processes'][0]['inputDevices'] = [999]
                with self.assertRaises(RuntimeError): tool.strict_idle(value)

    def test_duplicate_json_keys_refused(self):
        with self.assertRaisesRegex(RuntimeError, 'duplicate JSON'):
            json.loads('{"schemaVersion":1,"schemaVersion":1}', object_pairs_hook=tool.unique_object)

    def test_symlink_hardlink_fifo_refused_without_hang(self):
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            directory = Path(name).resolve(); original = directory / 'original'; original.write_bytes(b'fixture')
            link = directory / 'link'; link.symlink_to(original)
            with self.assertRaisesRegex(RuntimeError, 'symlink'):
                tool.read_regular(link)
            nested = directory / 'nested'; nested.symlink_to(directory, target_is_directory=True)
            with self.assertRaisesRegex(RuntimeError, 'symlink'):
                tool.read_regular(nested / 'original')
            hard = directory / 'hard'; os.link(original, hard)
            with self.assertRaisesRegex(RuntimeError, 'single-link'):
                tool.read_regular(hard)
            fifo = directory / 'fifo'; os.mkfifo(fifo)
            with self.assertRaisesRegex(RuntimeError, 'single-link'):
                tool.read_regular(fifo)

    def test_relative_dotdot_path_refused(self):
        for value in ('relative/path', '/tmp/../unsafe'):
            with self.assertRaisesRegex(RuntimeError, 'absolute normalized'):
                tool.absolute(value)

    def test_root_protected_path_guard_refuses_writable_directory(self):
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            directory = Path(name).resolve(); directory.chmod(0o777)
            with self.assertRaisesRegex(RuntimeError, 'root-owned non-writable'):
                tool.checked_path(directory, root_owned=True)

    def test_helper_hash_mismatch_before_execution(self):
        with tempfile.TemporaryDirectory(dir=RUN) as name, patch.object(tool, 'run') as runner:
            source = Path(name).resolve() / 'helper'; source.write_bytes(b'fixture bytes')
            with self.assertRaisesRegex(RuntimeError, 'inventory SHA-256 differs'):
                tool.prepare_inventory(source, '0' * 64, Path(name).resolve())
            runner.assert_not_called()

    def test_hashed_script_helper_refused_without_execution(self):
        with tempfile.TemporaryDirectory(dir=RUN) as name, patch.object(tool, 'run') as runner:
            directory = Path(name).resolve(); source = directory / 'fake'; data = b'#!/bin/sh\nexit 0\n'
            source.write_bytes(data); source.chmod(0o755)
            with self.assertRaisesRegex(RuntimeError, 'Mach-O'):
                tool.prepare_inventory(source, hashlib.sha256(data).hexdigest(), directory)
            runner.assert_not_called()

    def test_pinned_helper_has_exact_bytes_and_private_mode(self):
        if not CONFIG.inventory:
            self.skipTest('optional reviewed NativeInventory not supplied')
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            pinned = tool.prepare_inventory(CONFIG.inventory, CONFIG.inventory_sha256, Path(name).resolve())
            self.assertEqual(hashlib.sha256(pinned.read_bytes()).hexdigest(), CONFIG.inventory_sha256)
            self.assertEqual(pinned.stat().st_mode & 0o777, 0o700)

    def test_pinned_helper_invalid_signature_refused_without_execution(self):
        if not CONFIG.inventory:
            self.skipTest('optional reviewed NativeInventory not supplied')
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            directory = Path(name).resolve(); source = directory / 'tampered-helper'
            data = bytearray(CONFIG.inventory.read_bytes()); data[4096] ^= 1
            source.write_bytes(data); source.chmod(0o755)
            with self.assertRaisesRegex(RuntimeError, 'command failed: /usr/bin/codesign'):
                tool.prepare_inventory(source, hashlib.sha256(data).hexdigest(), directory)

    def test_root_execute_denied_for_normal_user_before_output(self):
        if sys.platform != 'darwin' or os.geteuid() == 0:
            self.skipTest('normal macOS user required; apply is never run by tests')
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            destination = Path(name).resolve() / 'must-not-exist'
            result = subprocess.run([sys.executable, '-B', str(SCRIPT), '--execute',
                '--bundle-tree-sha256', '0' * 64, '--inventory', '/nonexistent-native-inventory',
                '--inventory-sha256', '0' * 64, '--output', str(destination)], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b'requires root', result.stderr)
            self.assertFalse(destination.exists())

    def test_nonempty_output_preserved(self):
        with tempfile.TemporaryDirectory(dir=RUN) as name:
            directory = Path(name).resolve(); sentinel = directory / 'sentinel'; sentinel.write_text('keep')
            with patch.object(tool.sys, 'platform', 'darwin'), patch.object(tool, 'prepare_inventory') as helper:
                code = tool.main(['--bundle-tree-sha256', '0' * 64, '--inventory', '/nonexistent-native-inventory',
                    '--inventory-sha256', '0' * 64, '--output', str(directory)])
                self.assertEqual(code, 1); helper.assert_not_called()
            self.assertEqual(sentinel.read_text(), 'keep')

    def test_receipt_wrong_identity_location_and_outside_paths_refused(self):
        base = {'pkgid': tool.PACKAGE_ID, 'volume': '/', 'install-location': ''}
        prefix = 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver'
        valid = [prefix, prefix + '/Contents/MacOS/BetweenNative', '._Library', 'Library/._Audio']
        cases = [(dict(base, pkgid='legacy.pkg'), valid),
                 (dict(base, volume='/other'), valid),
                 (base, valid + ['Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver']),
                 (base, valid + [prefix + '/../legacy']), (base, valid + ['/absolute'])]
        for metadata, paths in cases:
            with self.subTest(metadata=metadata, paths=paths):
                def fake_run(command):
                    value = plistlib.dumps(metadata) if '--pkg-info-plist' in command else ('\n'.join(paths) + '\n').encode()
                    return types.SimpleNamespace(stdout=value)
                with patch.object(tool, 'read_regular', return_value=b'receipt'), patch.object(tool, 'run', side_effect=fake_run):
                    with self.assertRaises(RuntimeError): tool.receipt_snapshot()

    def test_exact_receipt_and_appledouble_paths_accepted(self):
        prefix = 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver'
        paths = ['._Library', 'Library', 'Library/._Audio', prefix, prefix + '/._Contents', prefix + '/Contents/MacOS/BetweenNative']
        metadata = {'pkgid': tool.PACKAGE_ID, 'volume': '/', 'install-location': ''}
        def fake_run(command):
            return types.SimpleNamespace(stdout=plistlib.dumps(metadata) if '--pkg-info-plist' in command else '\n'.join(paths).encode())
        with patch.object(tool, 'read_regular', return_value=b'receipt'), patch.object(tool, 'run', side_effect=fake_run):
            self.assertEqual(tool.receipt_snapshot()[2], paths)

    def test_wrong_bundle_hash_stops_before_codesign_or_inventory(self):
        with patch.object(tool, 'bundle_tree', return_value={'sha256': 'f' * 64}), patch.object(tool, 'run') as runner:
            with self.assertRaisesRegex(RuntimeError, 'tree SHA-256 differs'):
                tool.inspect_bundle('0' * 64)
            runner.assert_not_called()


    def test_actual_installed_dry_run(self):
        if not CONFIG.inventory:
            self.skipTest('optional installed integration inputs not supplied')
        destination = RUN / 'ActualInstalledDryRun'
        result = subprocess.run([sys.executable, '-B', str(SCRIPT),
            '--bundle-tree-sha256', CONFIG.bundle_tree_sha256,
            '--inventory', str(CONFIG.inventory), '--inventory-sha256', CONFIG.inventory_sha256,
            '--output', str(destination)], capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors='replace'))
        value = json.loads((destination / 'UninstallReport.json').read_text())
        self.assertEqual(value['status'], 'DRY_RUN_READY')
        self.assertFalse(value['systemChanged'])
        self.assertFalse(value['executeRequested'])


def main():
    global CONFIG, RUN
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new evidence directory')
    parser.add_argument('--inventory', type=Path, help='optional reviewed built NativeInventory; enables integration')
    parser.add_argument('--inventory-sha256')
    parser.add_argument('--bundle-tree-sha256', help='expected installed canonical tree hash for optional integration')
    CONFIG = parser.parse_args()
    values = (CONFIG.inventory, CONFIG.inventory_sha256, CONFIG.bundle_tree_sha256)
    if any(values) and not all(values):
        parser.error('all three integration inputs are required together')
    if CONFIG.inventory and sys.platform != 'darwin':
        parser.error('installed integration requires macOS')
    if CONFIG.inventory:
        CONFIG.inventory = CONFIG.inventory.resolve(strict=True)
    RUN = CONFIG.output.resolve()
    if RUN.exists():
        parser.error('output must be new')
    RUN.mkdir(parents=True, mode=0o700)
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    summary = {'status': 'PASS' if result.wasSuccessful() else 'FAIL', 'testsRun': result.testsRun,
               'failures': len(result.failures), 'errors': len(result.errors),
               'skipped': [{'test': str(test), 'reason': reason} for test, reason in result.skipped],
               'systemMutations': False, 'privilegedApplyActuallyRun': False,
               'installedIntegrationRequested': bool(CONFIG.inventory),
               'toolSHA256': hashlib.sha256(SCRIPT.read_bytes()).hexdigest(),
               'testSourceSHA256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest()}
    (RUN / 'ControlsReport.json').write_text(json.dumps(summary, indent=2) + '\n')
    return 0 if result.wasSuccessful() else 1


if __name__ == '__main__':
    sys.exit(main())
