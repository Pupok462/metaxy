#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Explicit native profile for the app packager; never installs or restarts."""
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET


def package(args, app, metadata, output):
    root = Path(__file__).resolve().parents[1]
    spec = importlib.util.spec_from_file_location('native_build', root / 'build.py')
    native = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(native)
    if args.profile == 'production':
        signature = native.run(['codesign', '-d', '--verbose=4', app])
        if 'Authority=Developer ID Application:' not in signature or 'TeamIdentifier=not set' in signature:
            raise ValueError('production requires a verified Developer ID Application signature on the app')
    work = output / 'work'
    work.mkdir()
    driver_output = work / 'driver'
    command = [sys.executable, root / 'build.py', 'package', '--profile', args.profile, '--output', driver_output]
    if args.driver_identity:
        command += ['--identity', args.driver_identity]
    if args.installer_identity:
        command += ['--installer-identity', args.installer_identity]
    native.run(command)
    driver_report = json.loads((driver_output / 'PackageReport.json').read_text())
    driver_pkg = driver_output / driver_report['package']
    if native.sha(driver_pkg) != driver_report['sha256']:
        raise ValueError('native component checksum mismatch')
    components = work / 'packages'
    components.mkdir()
    shutil.copy2(driver_pkg, components / driver_pkg.name)
    app_root = work / 'app-root'
    (app_root / 'Applications').mkdir(parents=True)
    native.run(['ditto', app, app_root / 'Applications/Metaxy.app'])
    component_plist = work / 'components.plist'
    native.run(['pkgbuild', '--analyze', '--root', app_root, component_plist])
    items = plistlib.loads(component_plist.read_bytes())
    for item in items:
        item['BundleIsRelocatable'] = False
        item['BundleIsVersionChecked'] = True
    component_plist.write_bytes(plistlib.dumps(items))
    app_id = metadata['CFBundleIdentifier'] + '.pkg'
    version = metadata['CFBundleShortVersionString'] + '.' + metadata['CFBundleVersion']
    app_pkg = components / 'MetaxyApplication.pkg'
    native.run(['pkgbuild', '--root', app_root, '--component-plist', component_plist,
                '--identifier', app_id, '--version', version, '--install-location', '/',
                '--ownership', 'recommended', app_pkg])
    resources = work / 'resources'
    resources.mkdir()
    (resources / 'ReadMe.txt').write_text(
        f'Metaxy + original Metaxy Native virtual microphone (experimental {args.profile} profile).\n'
        'Installs /Applications/Metaxy.app and /Library/Audio/Plug-Ins/HAL/BetweenNative.driver.\n'
        'Native is opt-in in the app. Saved legacy routes, existing drivers and system defaults are preserved.\n'
        'Close audio clients and arrange a separately authorized restart after installation. No install script restarts Core Audio.\n'
        'A shared virtual bus is not a private per-call channel. Observed unrelated or unidentified consumers of this bus block transmission; incomplete observation cannot prove exclusivity. Initial use requires shared-bus disclosure; handoff requires confirmed exclusive routing.\n'
        'Native/call/release acceptance is pending. This package is not a notarized public release.\n')
    distribution = ET.Element('installer-gui-script', {'minSpecVersion': '2'})
    ET.SubElement(distribution, 'title').text = 'Metaxy Native (experimental)'
    ET.SubElement(distribution, 'options', {'customize': 'never', 'require-scripts': 'false', 'hostArchitectures': 'arm64'})
    ET.SubElement(distribution, 'domains', {'enable_localSystem': 'true', 'enable_currentUserHome': 'false', 'enable_anywhere': 'false'})
    ET.SubElement(ET.SubElement(ET.SubElement(distribution, 'volume-check'), 'allowed-os-versions'), 'os-version', {'min': '15.0'})
    ET.SubElement(distribution, 'readme', {'file': 'ReadMe.txt', 'mime-type': 'text/plain'})
    outline = ET.SubElement(distribution, 'choices-outline')
    for identifier, filename, label in [(app_id, app_pkg.name, 'Metaxy app'),
                                         (native.PACKAGE_ID, driver_pkg.name, 'Metaxy Native (original)')]:
        ET.SubElement(outline, 'line', {'choice': identifier})
        choice = ET.SubElement(distribution, 'choice', {'id': identifier, 'title': label, 'visible': 'false', 'selected': 'true'})
        ET.SubElement(choice, 'pkg-ref', {'id': identifier})
        ET.SubElement(distribution, 'pkg-ref', {'id': identifier, 'onConclusion': 'RequireRestart'}).text = filename
    xml = work / 'Distribution.xml'
    ET.ElementTree(distribution).write(xml, encoding='utf-8', xml_declaration=True)
    product = output / f'Metaxy-{version}-native-{args.profile}.pkg'
    command = ['productbuild', '--distribution', xml, '--resources', resources, '--package-path', components]
    if args.installer_identity:
        command += ['--sign', args.installer_identity]
    native.run([*command, product])
    expanded = work / 'expanded'
    native.run(['pkgutil', '--expand-full', product, expanded])
    payloads = list(expanded.glob('*.pkg/Payload'))
    if len(payloads) != 2 or list(expanded.rglob('Scripts')):
        raise ValueError('unexpected component count or installer scripts')
    actual_app = next(p / 'Applications/Metaxy.app' for p in payloads if (p / 'Applications/Metaxy.app').is_dir())
    actual_driver = next(p / 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver' for p in payloads if (p / 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver').is_dir())
    if native.tree(actual_app)['sha256'] != native.tree(app)['sha256']:
        raise ValueError('actual packaged app differs from verified app')
    if native.tree(actual_driver)['sha256'] != driver_report['bundleTreeSha256']:
        raise ValueError('actual packaged native driver differs from audited driver')
    ownership = []
    for payload in payloads:
        prefix = 'Applications/Metaxy.app/' if (payload / 'Applications').is_dir() else 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver/'
        info = ET.parse(payload.parent / 'PackageInfo').getroot()
        expected_id = app_id if prefix.startswith('Applications') else native.PACKAGE_ID
        expected_version = version if expected_id == app_id else native.VERSION
        if info.get('identifier') != expected_id or info.get('version') != expected_version:
            raise ValueError('component identity/version mismatch')
        for p in payload.rglob('*'):
            if p.is_dir() and not p.is_symlink():
                continue
            rel = p.relative_to(payload).as_posix()
            if not rel.startswith(prefix) or p.suffix in {'.swift', '.cpp', '.c', '.hpp', '.h', '.tgz', '.gz'}:
                raise ValueError('unexpected source or payload: ' + rel)
        bom = native.run(['lsbom', '-p', 'fug', payload.parent / 'Bom'])
        if any(line.split()[-2:] != ['0', '0'] for line in bom.splitlines() if line.strip()):
            raise ValueError('component ownership must be root:wheel')
        ownership.append(bom)
    resource_files = [p.name for p in (expanded / 'Resources').rglob('*') if p.is_file()]
    if resource_files != ['ReadMe.txt']:
        raise ValueError('unexpected product resources')
    native.run(['codesign', '--verify', '--strict', actual_app])
    native.run(['codesign', '--verify', '--strict', actual_driver])
    (output / 'ownership.txt').write_text('\n'.join(ownership))
    native.write_json(output / 'PackageReport.json', {
        'status': 'PASS', 'driverProfile': 'native', 'profile': args.profile,
        'package': product.name, 'sha256': native.sha(product), 'components': 2,
        'appVersion': version, 'appTreeSha256': native.tree(actual_app)['sha256'],
        'driverBundleTreeSha256': native.tree(actual_driver)['sha256'],
        'driverPackageSha256': native.sha(driver_pkg), 'driverPackageID': native.PACKAGE_ID,
        'legacyComponentIncluded': False, 'legacySourceAndNoticesUntouched': True,
        'swiftSourceIncluded': False, 'installed': False, 'notarized': False,
        'releaseAccepted': False, 'automaticRestart': False,
        'payloadManifests': {'app': native.tree(actual_app), 'driver': native.tree(actual_driver)}})
    print(output)
