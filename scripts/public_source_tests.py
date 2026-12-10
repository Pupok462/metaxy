"""Publication checks: tampered/missing audio and matching source sidecars."""
import hashlib
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import package_installer
import public_source
import build_status

class AudioProvenanceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.resources = self.root / 'VoiceLabSource/Resources'
        self.resources.mkdir(parents=True)
        self.names = ['Monologue-ru.pcm', 'ProviderSmoke-ru.pcm', 'ProviderSmoke-en.pcm', 'SwitchSmoke.wav', 'drop-on.wav', 'drop-off.wav']
        self.entries = []
        for name in self.names:
            data = name.encode()
            (self.resources / name).write_bytes(data)
            self.entries.append({'file': name, 'sha256': hashlib.sha256(data).hexdigest()})
        self.write_ledger()

    def write_ledger(self):
        (self.resources / 'TestAudioProvenance.json').write_text(json.dumps({'fixtures': self.entries}))

    def test_matching_inputs(self):
        self.assertEqual(public_source.check_audio(self.root), [])

    def test_changed_audio_is_rejected(self):
        (self.resources / self.names[0]).write_bytes(b'changed')
        self.assertIn('differs', public_source.check_audio(self.root)[0])

    def test_missing_audio_is_rejected(self):
        (self.resources / self.names[0]).unlink()
        self.assertTrue(public_source.check_audio(self.root))

    def test_duplicate_or_unapproved_entry_is_rejected(self):
        self.entries[-1]['file'] = self.entries[0]['file']
        self.write_ledger()
        self.assertIn('exactly once', public_source.check_audio(self.root)[0])
        self.entries[-1]['file'] = '../unapproved.wav'
        self.write_ledger()
        self.assertIn('exactly once', public_source.check_audio(self.root)[0])

    def test_invalid_ledger_is_rejected(self):
        (self.resources / 'TestAudioProvenance.json').write_text('{}')
        self.assertTrue(public_source.check_audio(self.root))

class ApplicationSourceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        (self.root / 'VoiceLabSource').mkdir()
        self.input = self.root / 'VoiceLabSource/build.sh'
        self.input.write_text('source input\n')
        self.app = self.root / 'Metaxy.app'
        resources = self.app / 'Contents/Resources'
        resources.mkdir(parents=True)
        self.manifest = resources / 'BuildInputs.sha256'
        self.manifest.write_text(hashlib.sha256(self.input.read_bytes()).hexdigest() + '  build.sh\n')
        self.output = self.root / 'output'; self.output.mkdir()
        self.root_patch = patch.object(package_installer, 'ROOT', self.root)
        self.approved_patch = patch.object(public_source, 'check', return_value=[self.input])
        self.manifest_patch = patch.object(build_status, 'current_manifest', return_value=self.manifest.read_text())
        self.root_patch.start(); self.approved_patch.start()
        self.manifest_mock = self.manifest_patch.start()
        self.addCleanup(self.root_patch.stop); self.addCleanup(self.approved_patch.stop)
        self.addCleanup(self.manifest_patch.stop)

    def test_matching_source_and_evidence_are_archived(self):
        archive = package_installer.application_source(self.app, self.output, '1.0', '1')
        with tarfile.open(archive) as tar:
            self.assertEqual(set(tar.getnames()), {'Metaxy-1.0-1-source/VoiceLabSource/build.sh', 'Metaxy-1.0-1-source/BUILD-INPUTS.sha256'})
            self.assertEqual(tar.extractfile('Metaxy-1.0-1-source/VoiceLabSource/build.sh').read(), self.input.read_bytes())

    def test_changed_source_cannot_accompany_old_binary(self):
        self.input.write_text('changed source\n')
        with self.assertRaisesRegex(ValueError, 'rebuild first'):
            package_installer.application_source(self.app, self.output, '1.0', '1')
        self.assertEqual(list(self.output.iterdir()), [])

    def test_manifest_cannot_leave_source_root(self):
        self.manifest.write_text('0' * 64 + '  ../../outside\n')
        with self.assertRaisesRegex(ValueError, 'Unsafe'):
            package_installer.application_source(self.app, self.output, '1.0', '1')

    def test_added_build_input_requires_rebuild(self):
        self.manifest_mock.return_value = self.manifest.read_text() + '0' * 64 + '  Sources/New.swift\n'
        with self.assertRaisesRegex(ValueError, 'rebuild first'):
            package_installer.application_source(self.app, self.output, '1.0', '1')

if __name__ == '__main__': unittest.main()
