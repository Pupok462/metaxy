"""A passing test suite must belong to the exact current build inputs."""
from pathlib import Path
import plistlib
import tempfile
import unittest

import build_status


class BuildStatusTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.app = self.root / 'Metaxy.app'
        (self.app / 'Contents/Resources').mkdir(parents=True)
        self.expected = 'a' * 64 + '  Sources/App.swift\n'
        (self.app / 'Contents/Resources/BuildInputs.sha256').write_text(self.expected)
        self.metadata = {'CFBundleIdentifier': 'local.vladimir.livecalltranslator.studio.next',
                         'CFBundleShortVersionString': '0.14.7', 'CFBundleVersion': '115'}
        self.write_metadata()

    def write_metadata(self):
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.metadata))

    def test_matching_build(self):
        self.assertTrue(build_status.inspect_app(self.root, self.app, self.expected, '0.14.7', '115')[0])

    def test_same_number_different_source_is_stale(self):
        changed = 'b' * 64 + '  Sources/App.swift\n'
        self.assertFalse(build_status.inspect_app(self.root, self.app, changed, '0.14.7', '115')[0])

    def test_added_and_removed_inputs_are_stale(self):
        expected = 'b' * 64 + '  ../LICENSE\n'
        current, lines = build_status.inspect_app(self.root, self.app, expected, '0.14.7', '115')
        self.assertFalse(current)
        self.assertIn('  ../LICENSE', lines)
        self.assertIn('  Sources/App.swift', lines)

    def test_different_build_number_is_stale(self):
        self.metadata['CFBundleVersion'] = '114'
        self.write_metadata()
        self.assertFalse(build_status.inspect_app(self.root, self.app, self.expected, '0.14.7', '115')[0])

    def test_other_app_is_rejected(self):
        self.metadata['CFBundleIdentifier'] = 'other.app'
        self.write_metadata()
        with self.assertRaisesRegex(ValueError, 'not Metaxy'):
            build_status.inspect_app(self.root, self.app, self.expected, '0.14.7', '115')

    def test_invalid_unsafe_empty_duplicate_manifests_are_rejected(self):
        for text in ('', 'bad', 'a' * 64 + '  ../../outside\n', self.expected * 2):
            with self.subTest(text=text), self.assertRaises(ValueError):
                build_status.manifest_entries(text, self.root)


if __name__ == '__main__':
    unittest.main()
