#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original controls.
"""Real offline pkgbuild policy regression; never installs or restarts audio."""
import copy
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('native_build', ROOT / 'build.py')
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


class PackagePolicy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix='metaxy-package-policy-')
        cls.addClassCleanup(cls.temp.cleanup)
        root = Path(cls.temp.name)
        payload = root / 'payload'
        contents = payload / tool.BUNDLE_PATH / 'Contents'
        contents.mkdir(parents=True)
        (contents / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': tool.BUNDLE_ID, 'CFBundleVersion': '1',
            'CFBundleShortVersionString': '1.0.0', 'CFBundlePackageType': 'BNDL'}))
        policy = root / 'components.plist'
        policy.write_bytes(plistlib.dumps(tool.component_policy()))
        pkg = root / 'policy.pkg'
        subprocess.run(['pkgbuild', '--root', str(payload), '--identifier', tool.PACKAGE_ID,
                        '--version', '1.0.0', '--install-location', '/', '--ownership',
                        'recommended', '--component-plist', str(policy), str(pkg)],
                       check=True, capture_output=True, timeout=60)
        expanded = root / 'expanded'
        subprocess.run(['pkgutil', '--expand-full', str(pkg), str(expanded)],
                       check=True, capture_output=True, timeout=60)
        cls.info = ET.parse(expanded / 'PackageInfo').getroot()

    def test_actual_pkgbuild_allows_exact_version_rollback(self):
        tool.audit_component_policy(self.info)

    def test_original_version_skip_regression_refused(self):
        info = copy.deepcopy(self.info)
        ET.SubElement(info.find('bundle-version'), 'bundle', id=tool.BUNDLE_ID)
        with self.assertRaisesRegex(RuntimeError, 'bundle-version'):
            tool.audit_component_policy(info)

    def test_relocation_overlay_or_loose_identity_refused(self):
        for tag in ('relocate', 'update-bundle', 'atomic-update-bundle', 'strict-identifier', 'upgrade-bundle'):
            with self.subTest(tag=tag):
                info = copy.deepcopy(self.info)
                node = info.find(tag)
                if list(node): node.clear()
                else: ET.SubElement(node, 'bundle', id=tool.BUNDLE_ID)
                with self.assertRaisesRegex(RuntimeError, tag): tool.audit_component_policy(info)

    def test_foreign_bundle_path_or_duplicate_refused(self):
        for mutation in ('path', 'id', 'duplicate'):
            with self.subTest(mutation=mutation):
                info = copy.deepcopy(self.info)
                if mutation == 'duplicate': info.append(copy.deepcopy(info.find('bundle')))
                else: info.find('bundle').set(mutation, 'foreign')
                with self.assertRaisesRegex(RuntimeError, 'component path/identity'):
                    tool.audit_component_policy(info)


if __name__ == '__main__':
    unittest.main()
