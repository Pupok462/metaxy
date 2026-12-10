"""Failure-path tests for the source installer's verified input boundary."""
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import assemble_runtime as assembly
import install_macos
from runtime_validation import REQUIRED, validate_runtime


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
        self.manifest = {'schema_version': 1, 'profile': 'complete-macos-arm64', 'available': True,
                         'minimum_macos': '15.0', 'files': files}
        self.save()

    def save(self):
        (self.root / 'full-runtime.json').write_text(json.dumps(self.manifest))

    def test_complete_and_corrupt_model(self):
        validate_runtime(self.root)
        (self.root / 'models/ggml-large-v3-turbo.bin').write_bytes(b'changed')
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

    def test_required_model_cannot_be_removed_from_manifest(self):
        del self.manifest['files']['text/Qwen3-4B-Q4_K_M.gguf']
        self.save()
        with self.assertRaisesRegex(ValueError, 'Incomplete'):
            validate_runtime(self.root)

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

    def test_active_app_is_only_inspected(self):
        with patch.object(install_macos.subprocess, 'check_output', return_value=' 123 /Applications/Metaxy.app/Contents/MacOS/LiveCallTranslator\n 456 /bin/zsh\n'):
            self.assertEqual(len(install_macos.active_apps()), 1)


if __name__ == '__main__':
    unittest.main()
