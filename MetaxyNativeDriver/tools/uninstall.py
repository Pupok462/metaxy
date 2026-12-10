#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original tooling.
"""Remove only the exact Native HAL bundle/receipt; default is read-only dry-run.

No audio, route changes, service restart, reboot or legacy removal. An execute
requires root and a new root-protected, same-volume output directory. Retained
backup/receipt/manifests are never deleted by this tool.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys

TARGET = Path('/Library/Audio/Plug-Ins/HAL/BetweenNative.driver')
BUNDLE_ID = 'audio.between.VirtualMicrophone.Native'
PACKAGE_ID = BUNDLE_ID + '.pkg'
UID = 'audio.between.virtual-microphone.native.v1'
RECEIPTS = Path('/private/var/db/receipts')
ENV = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LANG': 'C', 'LC_ALL': 'C'}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def absolute(path):
    path = Path(path)
    require(path.is_absolute() and '..' not in path.parts and str(path) == os.path.normpath(path),
            'absolute normalized path required')
    require(not any(ord(character) < 32 for character in str(path)), 'control characters in path refused')
    return path


def checked_path(path, root_owned=False):
    """Reject symlink components, including a dangling final link."""
    path = absolute(path)
    for part in reversed([path, *path.parents]):
        info = part.lstat()
        require(not stat.S_ISLNK(info.st_mode), 'symlink path refused: ' + str(part))
        if root_owned:
            require(info.st_uid == 0 and not info.st_mode & 0o022,
                    'root-owned non-writable path required: ' + str(part))
    return path


def read_regular(path, limit=32 * 1024 * 1024, root_owned=False):
    checked_path(path, root_owned)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        before = os.fstat(descriptor)
        require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and before.st_size <= limit,
                'single-link regular file within size limit required: ' + str(path))
        with os.fdopen(descriptor, 'rb', closefd=False) as stream:
            data = stream.read(limit + 1)
        after = os.fstat(descriptor)
        require(len(data) == before.st_size and
                (before.st_ino, before.st_dev, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
                (after.st_ino, after.st_dev, after.st_size, after.st_mtime_ns, after.st_ctime_ns),
                'file changed while reading: ' + str(path))
        return data
    finally:
        os.close(descriptor)


def write_new(path, data, mode=0o600):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode), 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def report(path, value):
    temporary = path.with_suffix('.new')
    write_new(temporary, (json.dumps(value, indent=2, sort_keys=True) + '\n').encode())
    os.replace(temporary, path)


def run(command, allow_failure=False):
    result = subprocess.run([str(value) for value in command], capture_output=True, env=ENV,
                            timeout=30, close_fds=True)
    if not allow_failure:
        require(result.returncode == 0,
                'command failed: ' + str(command[0]) + ': ' + result.stderr.decode(errors='replace')[:2048])
    return result


def bundle_tree(path):
    """Same canonical serialization as build.py; symlinks/special files fail."""
    checked_path(path, root_owned=True)
    require(path.is_dir(), 'bundle is not a directory')
    entries = []
    for item in sorted(path.rglob('*')):
        info = item.lstat()
        require(not stat.S_ISLNK(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                'bundle has symlink, non-root ownership or writable entry: ' + str(item))
        entry = {'path': item.relative_to(path).as_posix(), 'mode': f'{stat.S_IMODE(info.st_mode):04o}'}
        if stat.S_ISREG(info.st_mode):
            data = read_regular(item, root_owned=True)
            entry.update(type='file', size=len(data), sha256=digest(data))
        else:
            require(stat.S_ISDIR(info.st_mode), 'bundle has special file: ' + str(item))
            entry.update(type='directory')
        entries.append(entry)
    canonical = json.dumps(entries, sort_keys=True, separators=(',', ':'), ensure_ascii=True).encode()
    return {'serialization': 'build.py canonical sorted tree JSON', 'entries': entries, 'sha256': digest(canonical)}


def inspect_bundle(expected):
    manifest = bundle_tree(TARGET)
    require(manifest['sha256'] == expected, 'installed bundle tree SHA-256 differs')
    info = plistlib.loads(read_regular(TARGET / 'Contents/Info.plist', root_owned=True))
    require(info.get('CFBundleIdentifier') == BUNDLE_ID and info.get('CFBundleExecutable') == 'BetweenNative',
            'installed bundle identity differs')
    run(['/usr/bin/codesign', '--verify', '--strict', TARGET])
    signature = run(['/usr/bin/codesign', '--display', '--verbose=4', TARGET]).stderr.decode(errors='replace')
    require(('Identifier=' + BUNDLE_ID) in signature.splitlines(), 'code signing identifier differs')
    return manifest, {'version': info.get('CFBundleShortVersionString'), 'signature': signature}


def receipt_snapshot():
    files = {suffix: read_regular(RECEIPTS / (PACKAGE_ID + suffix), root_owned=True)
             for suffix in ('.plist', '.bom')}
    metadata = run(['/usr/sbin/pkgutil', '--pkg-info-plist', PACKAGE_ID]).stdout
    info = plistlib.loads(metadata)
    require(info.get('pkgid') == PACKAGE_ID and info.get('volume') == '/' and
            info.get('install-location') in ('', '/'), 'receipt identity/location differs')
    paths = run(['/usr/sbin/pkgutil', '--files', PACKAGE_ID]).stdout.decode().splitlines()
    prefix = 'Library/Audio/Plug-Ins/HAL/BetweenNative.driver'
    ancestors = {'Library', 'Library/Audio', 'Library/Audio/Plug-Ins', 'Library/Audio/Plug-Ins/HAL'}
    # pkgbuild may record AppleDouble resource metadata for the exact payload
    # and its ancestor directories. Permit only those corresponding paths.
    normalized = [str(Path(value).with_name(Path(value).name[2:]))
                  if Path(value).name.startswith('._') else value for value in paths]
    require(prefix + '/Contents/MacOS/BetweenNative' in paths and all(
        value in ancestors or value == prefix or value.startswith(prefix + '/') for value in normalized) and all(
        '..' not in Path(value).parts and not Path(value).is_absolute() for value in paths),
        'receipt contains unexpected payload paths')
    return files, metadata, paths


def strict_idle(snapshot):
    require(isinstance(snapshot, dict) and type(snapshot.get('schemaVersion')) is int and
            snapshot['schemaVersion'] == 1, 'inventory schema differs')
    require(all(snapshot.get(key) is True for key in
                ('readOnly', 'devicesComplete', 'processesComplete', 'defaultsComplete', 'detailsComplete')),
            'HAL inventory visibility incomplete')
    devices, processes = snapshot.get('devices'), snapshot.get('processes')
    require(isinstance(devices, list) and devices and isinstance(processes, list), 'inventory lists missing')
    ids, uids = [], []
    for device in devices:
        require(isinstance(device, dict) and type(device.get('id')) is int and device['id'] > 0 and
                isinstance(device.get('uid'), str) and device['uid'] and device.get('runningKnown') is True and
                type(device.get('running')) is int and device['running'] == 0,
                'active, unknown or malformed audio device')
        ids.append(device['id'])
        uids.append(device['uid'])
    require(len(set(ids)) == len(ids) and len(set(uids)) == len(uids) and uids.count(UID) == 1,
            'duplicate device identity or exact Native UID not unique')
    for process in processes:
        require(isinstance(process, dict) and process.get('known') is True and
                type(process.get('objectID')) is int and process['objectID'] > 0 and
                type(process.get('pid')) is int and process['pid'] > 0 and
                type(process.get('input')) is int and process['input'] == 0 and
                type(process.get('output')) is int and process['output'] == 0,
                'active, unknown or malformed audio process')
        for key in ('inputDevices', 'outputDevices'):
            require(isinstance(process.get(key), list) and all(type(value) is int and value in ids
                    for value in process[key]), 'process device visibility inconsistent')
    defaults = {key: snapshot.get(key) for key in ('defaultInputUID', 'defaultOutputUID', 'defaultSystemOutputUID')}
    require(all(isinstance(value, str) and value in uids and value != UID for value in defaults.values()),
            'defaults incomplete or Native is a default; explicitly select another route before uninstall')
    return defaults


def unique_object(items):
    value = {}
    for key, item in items:
        require(key not in value, 'duplicate JSON inventory key')
        value[key] = item
    return value


def prepare_inventory(source, expected, output):
    """Pin exact bytes into protected output before root executes any helper."""
    data = read_regular(source)
    require(digest(data) == expected, 'inventory SHA-256 differs')
    require(data[:4] in (b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca'),
            'inventory must be the reviewed native Mach-O executable, not a script')
    require(source.stat().st_mode & 0o111 and not source.stat().st_mode & 0o022,
            'inventory must be executable and not group/world writable')
    tools = output / 'Tools'
    tools.mkdir(mode=0o700)
    pinned = tools / 'NativeInventory'
    write_new(pinned, data, mode=0o700)
    run(['/usr/bin/codesign', '--verify', '--strict', pinned])
    return pinned


def inventory(pinned, expected, output, name):
    require(digest(read_regular(pinned)) == expected, 'pinned inventory changed')
    result = run([pinned], allow_failure=True)
    require(len(result.stdout) <= 1024 * 1024, 'inventory output too large')
    write_new(output / name, result.stdout)
    require(result.returncode == 0, 'HAL inventory failed')
    snapshot = json.loads(result.stdout, object_pairs_hook=unique_object)
    return strict_idle(snapshot)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle-tree-sha256', required=True)
    parser.add_argument('--inventory', type=Path, required=True)
    parser.add_argument('--inventory-sha256', required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--execute', action='store_true', help='root only; otherwise dry-run')
    args = parser.parse_args(argv)
    for value in (args.bundle_tree_sha256, args.inventory_sha256):
        if not re.fullmatch('[0-9a-f]{64}', value):
            parser.error('SHA-256 must be exactly 64 lowercase hexadecimal characters')
    state = {'schemaVersion': 1, 'status': 'REFUSED', 'executeRequested': args.execute,
             'checkedUTC': datetime.datetime.now(datetime.timezone.utc).isoformat(),
             'target': str(TARGET), 'bundleID': BUNDLE_ID, 'receiptID': PACKAGE_ID,
             'expectedBundleTreeSHA256': args.bundle_tree_sha256, 'inventorySHA256': args.inventory_sha256,
             'systemChanged': False, 'defaultsChangedByTool': False, 'restartPerformed': False,
             'postRestartValidation': 'NOT_RUN',
             'limitations': ['Inventory is sampled; keep all audio clients closed until a separately authorized restart.',
                             'HAL registration may remain resident until that restart; absence is not claimed here.']}
    output = None
    try:
        require(sys.platform == 'darwin', 'macOS required')
        require(not args.execute or os.geteuid() == 0, '--execute requires root; no sudo is invoked automatically')
        destination = absolute(args.output)
        checked_path(destination.parent, root_owned=args.execute)
        if args.execute:
            ancestors = [destination.parent, *destination.parent.parents]
            listing = run(['/bin/ls', '-lde', *ancestors]).stdout.decode().splitlines()
            require(len(listing) == len(ancestors) and all(not line.split()[0].endswith('+') for line in listing),
                    'execute output ancestry must have no extended ACL; use a controlled root directory')
        require(not destination.exists() and not destination.is_symlink(), 'output must be a new directory')
        destination.mkdir(mode=0o700)
        output = destination
        pinned = prepare_inventory(absolute(args.inventory), args.inventory_sha256, output)
        manifest, identity = inspect_bundle(args.bundle_tree_sha256)
        files, receipt, receipt_paths = receipt_snapshot()
        report(output / 'BundleManifest.json', manifest)
        report(output / 'Identity.json', identity)
        write_new(output / 'ReceiptInfo.plist', receipt)
        report(output / 'ReceiptPaths.json', receipt_paths)
        receipt_manifest = []
        for suffix, data in files.items():
            write_new(output / ('Receipt' + suffix), data)
            item = (RECEIPTS / (PACKAGE_ID + suffix)).stat()
            receipt_manifest.append({'name': PACKAGE_ID + suffix, 'sha256': digest(data),
                                     'size': len(data), 'mode': f'{stat.S_IMODE(item.st_mode):04o}',
                                     'uid': item.st_uid, 'gid': item.st_gid, 'mtimeNS': item.st_mtime_ns})
        report(output / 'ReceiptManifest.json', receipt_manifest)
        state['receiptSHA256'] = {suffix: digest(data) for suffix, data in files.items()}
        state['defaultsBefore'] = inventory(pinned, args.inventory_sha256, output, 'InventoryBefore.json')
        state['status'] = 'DRY_RUN_READY'
        state['next'] = 'Close clients and rerun --execute as root with new root-protected same-volume output; review hashes first.'
        report(output / 'UninstallReport.json', state)
        if not args.execute:
            print(json.dumps(state, indent=2))
            return 0

        require(output.stat().st_dev == TARGET.parent.stat().st_dev, 'execute output must be on target volume')
        backup = output / 'Backup'
        backup.mkdir(mode=0o700)
        saved_bundle = backup / TARGET.name
        run(['/usr/bin/ditto', '--rsrc', '--extattr', TARGET, saved_bundle])
        require(bundle_tree(saved_bundle)['sha256'] == args.bundle_tree_sha256, 'backup tree hash differs')
        run(['/usr/bin/codesign', '--verify', '--strict', saved_bundle])
        inspect_bundle(args.bundle_tree_sha256)
        current_files, current_receipt, current_paths = receipt_snapshot()
        require(current_files == files and current_receipt == receipt and current_paths == receipt_paths,
                'receipt changed since preparation')
        require(inventory(pinned, args.inventory_sha256, output, 'InventoryFinalIdle.json') == state['defaultsBefore'],
                'defaults changed since preparation')
        inspect_bundle(args.bundle_tree_sha256)
        require(receipt_snapshot() == (files, receipt, receipt_paths), 'receipt changed before removal')
        state['status'] = 'BACKUP_VERIFIED_READY_TO_REMOVE'
        state['backupBundle'] = str(saved_bundle)
        state['rollback'] = ('Keep clients closed. If the exact HAL target is absent, restore the retained original bundle '
                             'to that path. Retained raw receipt plist/BOM and ReceiptManifest describe the prior receipt; '
                             'prefer reinstalling the exact retained prior package, or reviewed root restoration of only '
                             'those two receipt files. Restart and verify the exact UID/defaults/legacy separately.')
        report(output / 'UninstallReport.json', state)
        removed = output / 'RemovedBundle'
        removed.mkdir(mode=0o700)
        os.rename(TARGET, removed / TARGET.name)
        state.update(systemChanged=True, status='BUNDLE_RETAINED_RECEIPT_PENDING',
                     retainedOriginalBundle=str(removed / TARGET.name))
        report(output / 'UninstallReport.json', state)
        run(['/usr/sbin/pkgutil', '--forget', PACKAGE_ID])
        require(not TARGET.exists() and not TARGET.is_symlink(), 'target reappeared after removal')
        require(not any((RECEIPTS / (PACKAGE_ID + suffix)).exists() for suffix in files), 'receipt files remain')
        require(run(['/usr/sbin/pkgutil', '--pkg-info-plist', PACKAGE_ID], allow_failure=True).returncode != 0,
                'receipt is still registered')
        state.update(status='REMOVED_RESTART_REQUIRED', receiptForgotten=True,
                     next='Retain this directory. Restart Core Audio/reboot only under separate authorization; then verify exact UID absent, defaults/legacy/app data unchanged.')
        report(output / 'UninstallReport.json', state)
        print(json.dumps(state, indent=2))
        return 0
    except (OSError, RuntimeError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        state['status'] = 'PARTIAL_RETAINED_REVIEW_REQUIRED' if state['systemChanged'] else 'REFUSED'
        state['error'] = str(error)
        if state['systemChanged']:
            state['next'] = 'Retain all evidence. Review rollback and retainedOriginalBundle before any further system action.'
        if output is not None:
            report(output / 'UninstallReport.json', state)
        print(json.dumps(state, indent=2), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
