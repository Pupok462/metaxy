"""Failure-path tests for the source installer's verified input boundary."""
import hashlib
import io
import json
from pathlib import Path
import plistlib
import tarfile
import tempfile
import sys
import unittest
from unittest.mock import patch

import assemble_runtime as assembly
import install_macos
import package_installer
from runtime_validation import REQUIRED, validate_runtime


class PackageSelfTestTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name) / 'Metaxy.app'
        resources = self.app / 'Contents/Resources'
        self.executable = self.app / 'Contents/MacOS/LiveCallTranslator'
        resources.mkdir(parents=True)
        self.executable.parent.mkdir()
        self.metadata = {'CFBundleIdentifier': package_installer.APP_ID}
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.metadata))
        manifest = b'synthetic build evidence\n'
        (resources / 'BuildInputs.sha256').write_bytes(manifest)
        (resources / 'SelfTests.txt').write_text(
            'PASS: signed offline assertion\nPassed assertions: 1\n'
            f'BuildInputs.sha256 digest: {hashlib.sha256(manifest).hexdigest()}\n'
        )

    def validate(self, script):
        self.executable.write_text('#!/bin/sh\n[ "$1" = "--self-test" ] || exit 99\n' + script)
        self.executable.chmod(0o700)
        with patch.object(package_installer, 'run'):
            return package_installer.validate_app(self.app)

    def test_failed_self_tests_report_only_failed_assertions_and_exit_code(self):
        with self.assertRaisesRegex(ValueError, 'return code 1') as error:
            self.validate(
                "printf '%s\\n' 'PASS: unrelated success'\n"
                "printf '%s' 'FAIL: first assertion'\n"
                "printf '%s\\n' 'FAIL: second assertion' 'unrelated log' >&2\nexit 1\n"
            )
        message = str(error.exception)
        self.assertIn('FAIL: first assertion', message)
        self.assertIn('FAIL: second assertion', message)
        self.assertNotIn('unrelated', message)

    def test_failed_self_tests_without_assertion_report_the_exit_code(self):
        with self.assertRaisesRegex(ValueError, 'return code 7') as error:
            self.validate("printf '%s\\n' 'unrelated log' >&2\nexit 7\n")
        self.assertIn('No failing assertion reported', str(error.exception))
        self.assertNotIn('unrelated log', str(error.exception))

    def test_successful_self_tests_still_have_to_match_signed_evidence(self):
        self.assertEqual(self.validate("printf '%s\\n' 'PASS: offline assertion'\n"), self.metadata)
        with self.assertRaisesRegex(ValueError, 'differ from signed evidence'):
            self.validate('exit 0\n')
        with self.assertRaisesRegex(ValueError, 'differ from signed evidence'):
            self.validate("printf '%s\\n' 'PASS: offline assertion' 'prefix FAIL: assertion'\n")


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        files = {}
        for name in REQUIRED:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'fixture')
            files[name] = assembly.sha(path)
        self.manifest = {'schema_version': 1, 'profile': 'application-macos-arm64', 'python_available': True, 'models_included': False,
                         'minimum_macos': '15.0', 'files': files}
        self.save()

    def save(self):
        (self.root / 'app-runtime.json').write_text(json.dumps(self.manifest))

    def test_application_runtime_and_corrupt_python(self):
        validate_runtime(self.root)
        (self.root / 'python/bin/python3').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'changed'):
            validate_runtime(self.root)

    def test_highest_binary_deployment_target_is_required(self):
        binary = self.root / 'ffmpeg'
        binary.write_bytes(assembly.MACHO_MAGIC[0])
        with patch.object(assembly.subprocess, 'check_output', return_value='cmd LC_BUILD_VERSION\n minos 26.0\n'):
            self.assertEqual(assembly.minimum_macos(self.root), '26.0')
        with patch.object(assembly.subprocess, 'check_output', return_value='cmd LC_VERSION_MIN_MACOSX\n cmdsize 16\n version 14.0\n'):
            self.assertEqual(assembly.minimum_macos(self.root), '15.0')
        self.assertGreater(assembly.version_tuple('26.0'), assembly.version_tuple('15.10.1'))

    def test_required_python_cannot_be_removed_from_manifest(self):
        del self.manifest['files']['python/bin/python3']
        self.save()
        with self.assertRaisesRegex(ValueError, 'Incomplete'):
            validate_runtime(self.root)

    def test_even_recorded_model_weights_are_rejected(self):
        model = self.root / 'python/model.gguf'
        model.write_bytes(b'weights')
        self.manifest['files']['python/model.gguf'] = assembly.sha(model)
        self.save()
        with self.assertRaisesRegex(ValueError, 'Model weights'):
            validate_runtime(self.root)

    def test_default_build_does_not_discover_local_models(self):
        destination = self.root / 'default-runtime'
        environment = {'PATH': '/usr/bin:/bin', 'PYTHONDONTWRITEBYTECODE': '1'}
        assembly.subprocess.run([sys.executable,
            str(assembly.ROOT / 'scripts/prepare_transcriber_runtime.py'), str(destination)],
            env=environment, capture_output=True, text=True, check=True)
        self.assertFalse(json.loads((destination / 'runtime.json').read_text())['available'])
        self.assertEqual(set(p.name for p in destination.iterdir()), {'runtime.json'})

    def test_unrecorded_file_is_rejected(self):
        (self.root / 'extra').write_text('unexpected')
        with self.assertRaisesRegex(ValueError, 'Unrecorded'):
            validate_runtime(self.root)

    def test_escaping_symlink_is_rejected(self):
        (self.root / 'escape').symlink_to('/etc/hosts')
        self.manifest['files']['escape'] = assembly.sha('/etc/hosts')
        self.save()
        with self.assertRaisesRegex(ValueError, 'Unsafe'):
            validate_runtime(self.root)

    def test_archive_traversal_is_rejected(self):
        archive = self.root / 'unsafe.tar'
        with tarfile.open(archive, 'w') as target:
            member = tarfile.TarInfo('../outside')
            member.size = 3
            target.addfile(member, io.BytesIO(b'bad'))
        with self.assertRaises(tarfile.FilterError):
            assembly.extract(archive, self.root / 'extracted')
        self.assertFalse((self.root / 'outside').exists())

    def test_cache_digest_failure_does_not_publish_input(self):
        with patch.object(assembly, 'run', side_effect=lambda *a, **k: (self.root / 'asset.part').write_bytes(b'bad')):
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                assembly.fetch('asset', {'sha256': '0' * 64, 'url': 'https://example.invalid/asset'}, self.root)
        self.assertFalse((self.root / 'asset').exists())

    def test_bootstrap_python_matches_runtime_lock(self):
        lock = json.loads(assembly.LOCK.read_text())['assets']['python']
        script = (assembly.ROOT / 'install.sh').read_text()
        self.assertIn(lock['url'], script)
        self.assertIn(lock['sha256'], script)

    def test_service_python_keeps_backend_and_component_notices(self):
        removed = {
            'lib/python3.12/site-packages/pip/__init__.py': 'package manager',
            'lib/python3.12/site-packages/pip-1.dist-info/licenses/LICENSE.txt': 'pip license',
            'lib/python3.12/ensurepip/__init__.py': 'package installer',
            'lib/python3.12/idlelib/idle.py': 'editor',
            'lib/python3.12/tkinter/__init__.py': 'GUI',
            'lib/python3.12/lib-dynload/_tkinter.cpython-312-darwin.so': 'GUI extension',
            'lib/libtcl9.0.dylib': 'GUI library',
            'lib/tcl9.0/license.terms': 'Tcl license',
            'include/python3.12/Python.h': 'build header',
            'lib/libpython3.12.a': 'static build library',
        }
        kept = {
            'lib/python3.12/ssl.py': 'TLS',
            'lib/python3.12/asyncio/__init__.py': 'async backend',
            'lib/python3.12/lib-dynload/_sqlite3.cpython-312-darwin.so': 'database',
            'lib/python3.12/site-packages/custom_provider/__init__.py': 'custom provider',
        }
        for name, contents in {**removed, **kept}.items():
            path = self.root / 'python' / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(contents)
        outside = self.root / 'user-python'
        outside.write_text('user-managed executable')
        (self.root / 'python/bin/pip3').symlink_to(outside)
        assembly.prune_python(self.root)
        assembly.prune_python(self.root)  # No second-pass removal of saved notices.
        for name in removed:
            self.assertFalse((self.root / 'python' / name).exists(), name)
        for name, contents in kept.items():
            self.assertEqual((self.root / 'python' / name).read_text(), contents)
        for name in ('lib/python3.12/site-packages/pip-1.dist-info/licenses/LICENSE.txt',
                     'lib/tcl9.0/license.terms'):
            self.assertEqual((self.root / 'python/licenses/omitted-components' / name).read_text(), removed[name])
        self.assertTrue((self.root / 'python/lib/python3.12/LICENSE.txt').is_file())
        self.assertFalse((self.root / 'python/bin/pip3').is_symlink())
        self.assertEqual(outside.read_text(), 'user-managed executable')

    def test_active_app_is_only_inspected(self):
        with patch.object(install_macos.subprocess, 'check_output', return_value=' 123 /Applications/Metaxy.app/Contents/MacOS/LiveCallTranslator\n 456 /bin/zsh\n'):
            self.assertEqual(len(install_macos.active_apps()), 1)


if __name__ == '__main__':
    unittest.main()
