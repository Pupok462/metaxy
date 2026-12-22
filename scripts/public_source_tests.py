"""Publication checks: tampered/missing audio and matching source sidecars."""
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import package_installer
import public_source
import build_status

class LocalResearchBoundaryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        (self.root / '.gitignore').write_bytes((public_source.ROOT / '.gitignore').read_bytes())
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        required = patch.object(public_source, 'REQUIRED', ('.gitignore',))
        driver = patch.object(public_source, 'DRIVER_FILES', ())
        audio = patch.object(public_source, 'check_audio', return_value=[])
        vad = patch.object(public_source, 'check_vad', return_value=[])
        for item in (required, driver, audio, vad):
            item.start()
            self.addCleanup(item.stop)

    def write(self, name):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('synthetic test input\n')
        return path

    def test_local_research_is_ignored_and_excluded_without_git(self):
        local = []
        for directory in sorted(public_source.LOCAL_ONLY_DIRS):
            for name in (f'{directory}/trial.py',
                         f'VoiceLabSource/Transcriber/processors/{directory}/prompt.txt'):
                local.append(self.write(name))
                ignored = subprocess.run(
                    ['git', '-C', str(self.root), 'check-ignore', '--no-index', '-q', name])
                self.assertEqual(ignored.returncode, 0, name)
        # files() must protect exports independently of Git ignore processing.
        git_directory = self.root / '.git'
        git_directory.rename(self.root / '.git-disabled')
        approved = public_source.check(self.root)
        self.assertFalse(set(local).intersection(approved))

    def test_private_settings_are_excluded_even_without_git(self):
        names = ("scripts/credentials.json", "scripts/.env.local.json",
                 "VoiceLabSource/Transcriber/processors/clean/local-personalization.json",
                 "MetaxyNativeDriver/resources/Credentials.json")
        private = {self.write(name) for name in names}
        (self.root / ".git").rename(self.root / ".git-disabled")
        self.assertTrue(private.isdisjoint(public_source.check(self.root)))

    def test_application_and_maintained_tests_stay_publishable(self):
        names = ('VoiceLabSource/Sources/App.swift',
                 'VoiceLabSource/Sources/CallReadinessTests.swift',
                 'VoiceLabSource/Transcriber/tests/test_application.py',
                 'MetaxyNativeDriver/qa/test_application.py',
                 'scripts/application_tests.py')
        expected = {self.write(name) for name in names}
        approved = set(public_source.check(self.root))
        self.assertTrue(expected.issubset(approved))
        for name in names:
            ignored = subprocess.run(
                ['git', '-C', str(self.root), 'check-ignore', '--no-index', '-q', name])
            self.assertEqual(ignored.returncode, 1, name)

    def test_force_added_research_is_rejected(self):
        name = 'VoiceLabSource/Transcriber/processors/local-research/prompt.txt'
        path = self.write(name)
        subprocess.run(['git', '-C', str(self.root), 'add', '-f', name], check=True)
        with self.assertRaisesRegex(ValueError, 'tracked outside publication allowlist'):
            public_source.check(self.root)
        self.assertTrue(path.is_file())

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



class VADProvenanceTests(unittest.TestCase):
    def test_bundled_model_and_license_match_ledger(self):
        self.assertEqual(public_source.check_vad(public_source.ROOT), [])

    def test_changed_model_is_rejected(self):
        import shutil
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            resources = root / 'VoiceLabSource/Resources'
            resources.mkdir(parents=True)
            for name in ('SileroVAD.mlmodel', 'SileroVAD.json', 'SileroVAD-LICENSE.txt'):
                shutil.copy2(public_source.ROOT / 'VoiceLabSource/Resources' / name, resources / name)
            with (resources / 'SileroVAD.mlmodel').open('ab') as handle:
                handle.write(b'tampered')
            self.assertTrue(any('SHA-256' in item for item in public_source.check_vad(root)))

if __name__ == '__main__': unittest.main()
