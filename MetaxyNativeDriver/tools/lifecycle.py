#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Read-only review plan for an exact standalone package. No privileged actions."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['plan'])
    parser.add_argument('--package', type=Path, required=True)
    parser.add_argument('--sha256', required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    package = args.package.resolve(strict=True)
    digest = hashlib.sha256(package.read_bytes()).hexdigest()
    if digest != args.sha256:
        parser.error('package SHA-256 differs; no plan created')
    root = Path(__file__).resolve().parents[1]
    spec = importlib.util.spec_from_file_location('native_build', root / 'build.py')
    native = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(native)
    output = args.output.resolve()
    if output.exists() and any(output.iterdir()):
        parser.error('output must be new/empty')
    target = Path('/Library/Audio/Plug-Ins/HAL/BetweenNative.driver')
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='between-native-plan-', dir=output) as scratch:
        expanded = Path(scratch) / 'expanded'
        native.run(['pkgutil', '--expand-full', package, expanded])
        info = ET.parse(expanded / 'PackageInfo').getroot()
        if info.get('identifier') != native.PACKAGE_ID:
            parser.error('expected standalone Native component package')
        bundle = expanded / 'Payload/Library/Audio/Plug-Ins/HAL/BetweenNative.driver'
        metadata = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
        if metadata['CFBundleIdentifier'] != native.BUNDLE_ID:
            parser.error('payload identity mismatch')
        if list(expanded.rglob('Scripts')):
            parser.error('unexpected installer scripts')
        native.run(['codesign', '--verify', '--strict', bundle])
        for path in (expanded / 'Payload').rglob('*'):
            if path.is_symlink() or (path.is_file() and bundle not in path.parents):
                parser.error('unexpected actual payload file')
        payload_hash = native.tree(bundle)['sha256']
    installed = None
    if target.exists():
        if target.is_symlink():
            parser.error('installed target is a symlink; manual investigation required')
        old = plistlib.loads((target / 'Contents/Info.plist').read_bytes())
        if old.get('CFBundleIdentifier') != native.BUNDLE_ID:
            parser.error('installed target identity differs; manual investigation required')
        installed = {'version': old.get('CFBundleShortVersionString'), 'treeSha256': native.tree(target)['sha256']}
    receipt = subprocess.run(['pkgutil', '--pkg-info-plist', native.PACKAGE_ID], capture_output=True)
    report = {'status': 'PREPARED_NOT_EXECUTED', 'package': package.name, 'sha256': digest,
              'bundleTreeSha256': payload_hash, 'version': info.get('version'),
              'target': str(target), 'installedTarget': installed, 'receiptPresent': receipt.returncode == 0,
              'requires': ['owner confirmation', 'known idle test bench', 'backup of existing Native bundle/receipt',
                           'separately authorized reboot', 'exact-UID native validation'],
              'systemChanged': False, 'defaultsChanged': False,
              'installCommandTemplate': 'sudo /usr/sbin/installer -pkg "$REVIEWED_PACKAGE" -target /',
              'rollback': 'Stop authorized test clients. Restore verified prior Native package/bundle if present; otherwise move only the new Native bundle to the retained rollback directory. Reboot only after confirmation. Verify exact UID/defaults/legacy state. No automatic removal.'}
    output.mkdir(parents=True, exist_ok=True)
    native.write_json(output / 'InstallPlan.json', report)
    if receipt.returncode == 0:
        # Receipt metadata has no call content. Retain exact bytes for rollback.
        (output / 'PriorReceipt.plist').write_bytes(receipt.stdout)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
