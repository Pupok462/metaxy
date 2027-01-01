#!/usr/bin/env python3
"""Create a local installer; legacy is default, original native is explicit opt-in."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import xml.etree.ElementTree as ET

from assemble_runtime import sha
from runtime_validation import validate_runtime

ROOT = Path(__file__).resolve().parents[1]
APP_ID = 'local.vladimir.livecalltranslator.studio.next'
DRIVER_ID = 'audio.between.VirtualMicrophone.pkg'


def run(*args: str | Path, **kwargs) -> None:
    subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def validate_app(app: Path) -> dict:
    metadata = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if app.is_symlink() or metadata.get('CFBundleIdentifier') != APP_ID:
        raise ValueError('Expected a regular Metaxy.app with its existing bundle identity')
    run('codesign', '--verify', '--strict', app)
    resources = app / 'Contents/Resources'
    manifest = (resources / 'BuildInputs.sha256').read_bytes()
    report = (resources / 'SelfTests.txt').read_text()
    expected = hashlib.sha256(manifest).hexdigest()
    count = sum(line.startswith('PASS:') for line in report.splitlines())
    if not count or 'FAIL:' in report or f'Passed assertions: {count}' not in report or f'BuildInputs.sha256 digest: {expected}' not in report:
        raise ValueError('Missing or inconsistent signed application test evidence; rebuild first')
    # Run only offline tests, never the GUI or any live audio route.
    result = subprocess.run([str(app / 'Contents/MacOS/LiveCallTranslator'), '--self-test'],
                            capture_output=True, text=True)
    if result.returncode:
        failures = [line for stream in (result.stdout, result.stderr)
                    for line in stream.splitlines() if line.startswith('FAIL:')]
        detail = '\n'.join(failures) or 'No failing assertion reported.'
        raise ValueError(f'Application self-tests failed (return code {result.returncode}).\n{detail}')
    actual = sum(line.startswith('PASS:') for line in result.stdout.splitlines())
    if actual != count or 'FAIL:' in result.stdout + result.stderr:
        raise ValueError('Application self-tests differ from signed evidence')
    return metadata


def application_source(app: Path, output: Path, version: str, build: str) -> Path:
    """Supply reviewed matching application source beside every local package."""
    import public_source
    import build_status
    approved = public_source.check(ROOT)
    manifest = app / 'Contents/Resources/BuildInputs.sha256'
    expected = build_status.manifest_entries(build_status.current_manifest(ROOT), ROOT)
    built = build_status.manifest_entries(manifest.read_text(), ROOT)
    if build_status.differences(expected, built):
        raise ValueError('Application build inputs changed; rebuild first')
    for line in manifest.read_text().splitlines():
        digest, name = line.split('  ', 1)
        path = (ROOT / 'VoiceLabSource' / name).resolve()
        if ROOT not in path.parents or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError(f'Application source differs from signed build input: {name}; rebuild first')
    prefix = f'Metaxy-{version}-{build}-source'
    target = output / (prefix + '.tar.gz')
    with tarfile.open(target, 'w:gz') as archive:
        for path in approved:
            archive.add(path, arcname=prefix + '/' + path.relative_to(ROOT).as_posix(), recursive=False)
        archive.add(manifest, arcname=prefix + '/BUILD-INPUTS.sha256')
    return target


def check_payload(expanded: Path, expected_app: Path, source: Path) -> None:
    distribution = ET.parse(expanded / 'Distribution').getroot()
    options = distribution.find('options')
    choices = distribution.findall('choice')
    if (options is None or options.get('customize') != 'never'
            or {choice.get('id') for choice in choices} != {APP_ID + '.pkg', DRIVER_ID}
            or any(choice.get('visible') != 'false' or choice.get('selected') != 'true'
                   or choice.get('enabled') != 'false' for choice in choices)):
        raise ValueError('Application and driver must install together without optional components')
    resource_files = [path for path in (expanded / 'Resources').rglob('*') if path.is_file()]
    if len(resource_files) != 1 or resource_files[0].name != 'ReadMe.txt':
        raise ValueError('Installer resources must contain only the customer readme')
    payloads = list(expanded.glob('*.pkg/Payload'))
    if len(payloads) != 2:
        raise ValueError('Expected exactly two separate installer components')
    application_payload = next(p for p in payloads if (p / 'Applications/Metaxy.app').is_dir())
    driver_payload = next(p for p in payloads if (p / 'Library/Audio/Plug-Ins/HAL/Between.driver').is_dir())
    allowed_roots = {
        application_payload: ('Applications/Metaxy.app/',),
        driver_payload: ('Library/Audio/Plug-Ins/HAL/Between.driver/',
                         'Library/Application Support/Metaxy/Driver/'),
    }
    for payload, prefixes in allowed_roots.items():
        for path in payload.rglob('*'):
            if path.is_dir() and not path.is_symlink():
                continue
            relative = path.relative_to(payload).as_posix()
            if not relative.startswith(prefixes):
                raise ValueError(f'Unexpected installer payload: {relative}')
            # The bundled Python transcriber remains a runtime resource. No Swift
            # application sources or repository export belong in customer packages.
            python_runtime_source = '/TranscriberRuntime/python/' in relative and path.suffix in ('.c', '.h')
            if path.suffix in ('.swift', '.c', '.h') and not python_runtime_source:
                raise ValueError(f'Application/development source leaked into installer: {relative}')
    packaged_app = application_payload / 'Applications/Metaxy.app'
    run('codesign', '--verify', '--strict', packaged_app)
    run('codesign', '--verify', '--strict', driver_payload / 'Library/Audio/Plug-Ins/HAL/Between.driver')
    for name in ('MacOS/LiveCallTranslator', 'Resources/BuildInputs.sha256', 'Resources/SelfTests.txt'):
        if (expected_app / 'Contents' / name).read_bytes() != (packaged_app / 'Contents' / name).read_bytes():
            raise ValueError(f'Packaged app changed: {name}')
    embedded = driver_payload / 'Library/Application Support/Metaxy/Driver' / source.name
    if embedded.read_bytes() != source.read_bytes():
        raise ValueError('Embedded driver source differs from sidecar source')
    with tarfile.open(embedded) as archive:
        source_members = [member.name for member in archive.getmembers()]
        if not source_members or any(not name.startswith('MetaxyDriver-') or '/VoiceLabSource/' in name for name in source_members):
            raise ValueError('Unexpected source archive boundary')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=Path(os.environ.get('VOICE_LAB_BUILD_APP', ROOT / 'Metaxy.app')))
    parser.add_argument('--output', type=Path, help='New or empty output directory')
    parser.add_argument('--installer-identity', help='Optional Developer ID Installer identity; does not notarize the product')
    parser.add_argument('--driver-profile', choices=['legacy', 'native'], default='legacy', help='Native requires explicit opt-in; legacy remains the release default')
    parser.add_argument('--profile', choices=['development', 'production'], default='development')
    parser.add_argument('--driver-identity', help='Developer ID Application identity for explicit native production builds')
    parser.add_argument('--require-app-runtime', action='store_true', help='Require model-free Python runtime and reject extra components')
    args = parser.parse_args()
    app = args.app.resolve()
    metadata = validate_app(app)
    runtime = app / 'Contents/Resources/TranscriberRuntime'
    application = validate_runtime(runtime) if args.require_app_runtime else None
    minimum_os = metadata['LSMinimumSystemVersion']
    if application and minimum_os != application['minimum_macos']:
        raise ValueError('Application and runtime macOS requirements differ')
    version, build = metadata['CFBundleShortVersionString'], metadata['CFBundleVersion']
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    output = (args.output or ROOT / 'dist' / f'Metaxy-{version}-{build}-local-{stamp}').resolve()
    output.mkdir(parents=True, exist_ok=True)
    if any(output.iterdir()):
        parser.error('Choose an empty --output directory; existing artifacts are never overwritten')
    if args.driver_profile == 'native':
        import runpy
        runpy.run_path(str(ROOT / 'MetaxyNativeDriver/tools/combined.py'))['package'](args, app, metadata, output)
        application_source(app, output, version, build)
        shutil.copy2(ROOT / 'LICENSE', output / 'LICENSE')
        shutil.copy2(ROOT / 'THIRD_PARTY_NOTICES.md', output / 'THIRD_PARTY_NOTICES.md')
        return
    with tempfile.TemporaryDirectory(prefix='between-installer-') as temporary:
        work = Path(temporary)
        components = work / 'packages'
        components.mkdir()
        driver_build = work / 'driver-build'
        run(sys.executable, ROOT / 'MetaxyDriver/build.py', 'package', '--output', driver_build)
        driver_package = next(driver_build.glob('*.pkg'))
        source = next(driver_build.glob('*-source.tar.gz'))
        shutil.copy2(driver_package, components / driver_package.name)
        root = work / 'app-root'
        (root / 'Applications').mkdir(parents=True)
        # Copy only the verified app bundle. Do not call public_source.py export.
        run('ditto', app, root / 'Applications/Metaxy.app')
        component_plist = work / 'app-components.plist'
        run('pkgbuild', '--analyze', '--root', root, component_plist)
        items = plistlib.loads(component_plist.read_bytes())
        for item in items:
            item['BundleIsRelocatable'] = False
            item['BundleIsVersionChecked'] = True
        component_plist.write_bytes(plistlib.dumps(items))
        app_package = components / 'MetaxyApplication.pkg'
        run('pkgbuild', '--root', root, '--component-plist', component_plist,
            '--identifier', APP_ID + '.pkg', '--version', version + '.' + build,
            '--install-location', '/', '--ownership', 'recommended', app_package)
        installer_resources = work / 'resources'
        installer_resources.mkdir()
        readme = installer_resources / 'ReadMe.txt'
        readme.write_text('Metaxy installs the app in /Applications and the separate GPLv3 Metaxy virtual microphone in /Library/Audio/Plug-Ins/HAL.\n'
                          'Matching driver source, license and attribution: /Library/Application Support/Metaxy/Driver.\n'
                          'Close audio apps and restart your Mac after installation/update. Existing BlackHole and default audio devices are preserved.\n'
                          'Select Metaxy as the microphone in Zoom/Meet. Physical microphone and playback follow the call or macOS automatically; manual overrides are in Advanced settings.\n'
                          'No models or inference engines are installed. Connect your chosen local or remote provider in Models / Connections.\n'
                          'This is a local development package, not a notarized public release.\n')
        distribution = ET.Element('installer-gui-script', {'minSpecVersion': '2'})
        ET.SubElement(distribution, 'title').text = 'Metaxy'
        ET.SubElement(distribution, 'options', {'customize': 'never', 'require-scripts': 'false', 'hostArchitectures': 'arm64'})
        ET.SubElement(distribution, 'domains', {'enable_localSystem': 'true', 'enable_currentUserHome': 'false', 'enable_anywhere': 'false'})
        ET.SubElement(distribution, 'volume-check').append(ET.Element('allowed-os-versions'))
        ET.SubElement(distribution.find('volume-check/allowed-os-versions'), 'os-version', {'min': minimum_os})
        ET.SubElement(distribution, 'readme', {'file': 'ReadMe.txt', 'mime-type': 'text/plain'})
        outline = ET.SubElement(distribution, 'choices-outline')
        for identifier, filename, label in ((APP_ID + '.pkg', app_package.name, 'Metaxy application'),
                                             (DRIVER_ID, driver_package.name, 'Metaxy virtual microphone (GPLv3 + source)')):
            ET.SubElement(outline, 'line', {'choice': identifier})
            choice = ET.SubElement(distribution, 'choice', {'id': identifier, 'title': label,
                                                          'visible': 'false', 'selected': 'true', 'enabled': 'false'})
            ET.SubElement(choice, 'pkg-ref', {'id': identifier})
            ET.SubElement(distribution, 'pkg-ref', {'id': identifier, 'onConclusion': 'RequireRestart'}).text = filename
        xml = work / 'Distribution.xml'
        ET.ElementTree(distribution).write(xml, encoding='utf-8', xml_declaration=True)
        product = work / f'Metaxy-{version}-{build}-local.pkg'
        command = ['productbuild', '--distribution', str(xml), '--resources', str(installer_resources), '--package-path', str(components)]
        if args.installer_identity:
            command += ['--sign', args.installer_identity]
        run(*command, product)
        expanded = work / 'expanded'
        run('pkgutil', '--expand-full', product, expanded)
        check_payload(expanded, app, source)
        if application:
            payload = next(p for p in expanded.glob('*.pkg/Payload') if (p / 'Applications/Metaxy.app').is_dir())
            validate_runtime(payload / 'Applications/Metaxy.app/Contents/Resources/TranscriberRuntime')
        shutil.copy2(product, output / product.name)
        shutil.copy2(source, output / source.name)
        application_source(app, output, version, build)
        shutil.copy2(ROOT / 'LICENSE', output / 'LICENSE')
        shutil.copy2(ROOT / 'THIRD_PARTY_NOTICES.md', output / 'THIRD_PARTY_NOTICES.md')
        artifacts = {p.name: sha(p) for p in output.iterdir()}
        report = {'status': 'local-package-verified', 'app_version': version, 'app_build': build,
                  'driver_version': '0.1.0', 'driver_name': 'Metaxy', 'swift_application_source_included': False,
                  'application_source_sidecar': True, 'source_license': 'GPL-3.0-only',
                  'bundled_python_transcriber_included': (app / 'Contents/Resources/Transcriber').is_dir(),
                  'bundled_asr_runtime_available': json.loads((app / 'Contents/Resources/TranscriberRuntime/runtime.json').read_text()).get('available', False),
                  'driver_source_included': True, 'components': 2, 'driver_required': True, 'installed_on_this_mac': False,
                  'application_runtime': bool(application), 'runtime_profile': application['profile'] if application else 'development',
                  'bundled_python': bool(application), 'models_included': False if application else None,
                  'package_bytes': product.stat().st_size,
                  'minimum_macos': minimum_os,
                  'public_distribution_licensing': 'GPL-3.0-only; portable Python retains its component licenses', 'notarized': False, 'sha256': artifacts}
        (output / 'PackageReport.json').write_text(json.dumps(report, indent=2) + '\n')
    print(output)


if __name__ == '__main__':
    main()
