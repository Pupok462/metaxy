#!/usr/bin/env python3
"""N07 component coordinator. --plan never opens audio or requests sleep.

Execution is a parent-reviewed root operation with an explicit standard account.
The child audio process drops all root identity before exec; only the root
controller schedules/cancels its exact dated wake and requests system sleep.
No route, assertion, foreign process, account or power preference is changed.
"""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import signal
import stat
import subprocess
import time
import uuid
from types import SimpleNamespace

import lifecycle_qa as life

STOPPING = False
CLEANUP = {'forced': [], 'errors': []}  # One execution; never cleared after failure.
REMAINING = ['actual GUI lock/unlock', 'ordinary test-account GUI logout/login',
             'app route and consent revalidation after each lifecycle change']


def sha(path):
    return hashlib.sha256(bounded_file(path, 32 * 1024 * 1024)).hexdigest()


def bounded_file(path, maximum, require_single_link=False):
    # Inspect the raw name before any resolve() can hide a symlink. The fd
    # check also bounds JSON/binary inputs if a reviewed file was replaced.
    raw = Path(path).absolute()
    named = None
    for part in (raw,) + tuple(raw.parents):
        entry = part.lstat()
        if part == raw:
            named = entry
        if stat.S_ISLNK(entry.st_mode):
            raise RuntimeError('Symlink input forbidden: ' + str(part))
    # FIFO/device replacement must not block the root coordinator before fstat.
    fd = os.open(str(raw), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        metadata = os.fstat(stream.fileno())
        if (not stat.S_ISREG(metadata.st_mode) or metadata.st_size > maximum or
                (metadata.st_dev, metadata.st_ino) != (named.st_dev, named.st_ino) or
                (require_single_link and metadata.st_nlink != 1)):
            raise RuntimeError('Bounded regular input required: ' + str(raw))
        value = stream.read(maximum + 1)
        after = os.fstat(stream.fileno())
        stable = ('st_dev', 'st_ino', 'st_mode', 'st_uid', 'st_gid', 'st_nlink',
                  'st_size', 'st_mtime_ns', 'st_ctime_ns')
        if (len(value) > maximum or len(value) != metadata.st_size or
                any(getattr(metadata, key) != getattr(after, key) for key in stable) or
                (require_single_link and after.st_nlink != 1)):
            raise RuntimeError('Input changed during bounded read: ' + str(raw))
        return value


def bounded_json(path, mutable=False):
    return json.loads(bounded_file(path, 1024 * 1024, require_single_link=mutable))


def immutable(path, regular=True):
    path = Path(path).absolute()
    for part in (path,) + tuple(path.parents):
        metadata = part.lstat()
        if stat.S_ISLNK(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_mode & 0o022:
            raise RuntimeError('Immutable root-owned non-symlink path required: ' + str(part))
    if regular and not path.is_file():
        raise RuntimeError('Regular file required: ' + str(path))


def strict_owned(inventory, pid):
    """Complete whole-HAL visibility. Only this exact PID on native UID may run."""
    reasons = [key + ' is not true' for key in life.COMPLETE_KEYS if inventory.get(key) is not True]
    native = [item for item in inventory.get('devices', []) if item.get('uid') == life.UID]
    if len(native) != 1:
        return reasons + ['exact native UID count is not one']
    target = native[0].get('id')
    for device in inventory.get('devices', []):
        if device.get('runningKnown') is not True or device.get('running') not in (0, 1):
            reasons.append('unknown device state')
        elif device['running'] and device.get('id') != target:
            reasons.append('foreign running device')
    for process in inventory.get('processes', []):
        if process.get('known') is not True or process.get('input') not in (0, 1) or process.get('output') not in (0, 1):
            reasons.append('unknown process state')
            continue
        if process['input'] or process['output']:
            if process.get('pid') != pid:
                reasons.append('foreign active process')
            for flag, devices in (('input', 'inputDevices'), ('output', 'outputDevices')):
                if process[flag] and process.get(devices) != [target]:
                    reasons.append('unknown/foreign active process direction')
    return reasons


def cycle_plan():
    # At least one explicitly long (10 min) sleep for EACH mode; no shortened
    # debugging profile is allowed to report completion of the 10+10 gate.
    return [{'number': index + 1, 'mode': mode, 'seconds': 600 if index == 9 else 30}
            for mode in ('idle', 'duplex') for index in range(10)]


def staging_paths(config):
    staging, root = Path(config['stagingBase']), Path(config['assetRoot'])
    if (not staging.is_absolute() or '..' in staging.parts or
            staging.parent != Path('/Library/Application Support/MetaxyNativeQA') or
            not root.is_absolute() or '..' in root.parts or root != staging / 'n07-assets'):
        raise RuntimeError('Explicit direct-child staging base and exact n07-assets root required')
    return staging, root


def loaded_config(path, executing):
    path = Path(path).absolute()
    if executing:
        immutable(path)
    elif path.is_symlink():
        raise RuntimeError('Raw config symlink forbidden')
    config = bounded_json(path)
    path = path.resolve(strict=True)
    required = ('assetRoot', 'assetSHA256', 'sourceManifestSHA256', 'installedBinarySHA256',
                'inventory', 'probe', 'observer', 'duplex', 'bundle', 'executionIdentity', 'stagingBase')
    if any(key not in config for key in required):
        raise RuntimeError('Incomplete reviewed config')
    for key in ('sourceManifestSHA256', 'installedBinarySHA256'):
        if len(config[key]) != 64 or any(c not in '0123456789abcdef' for c in config[key]):
            raise RuntimeError('Exact lowercase SHA-256 required')
    execution_identity(config['executionIdentity'])
    root = Path(config['assetRoot']).absolute()
    if executing:
        immutable(root, regular=False)
    elif root.is_symlink():
        raise RuntimeError('Raw asset-root symlink forbidden')
    root = root.resolve(strict=True)
    staging, approved_root = staging_paths(config)
    if root != approved_root:
        raise RuntimeError('Resolved asset root differs from explicit reviewed path')
    if executing:
        immutable(staging, regular=False)
    config['stagingBase'] = str(staging)
    for relative, expected in config['assetSHA256'].items():
        r = Path(relative)
        if r.is_absolute() or not r.parts or '..' in r.parts:
            raise RuntimeError('Unsafe asset path')
        item = root / r
        if executing:
            immutable(item)
        if item.is_symlink() or sha(item) != expected:
            raise RuntimeError('Frozen asset mismatch: ' + relative)
    if executing:
        for raw_source in (Path(__file__).absolute(), Path(life.__file__).absolute()):
            immutable(raw_source)
            source = raw_source.resolve(strict=True)
            relative = source.relative_to(root).as_posix()
            if relative not in config['assetSHA256'] or sha(source) != config['assetSHA256'][relative]:
                raise RuntimeError('Controller/import must be among approved immutable staged assets')
    for key in ('inventory', 'probe', 'observer', 'duplex'):
        item = Path(config[key])
        if not item.is_absolute():
            item = root / item
        if executing:
            immutable(item)
        elif item.is_symlink():
            raise RuntimeError('Raw tool symlink forbidden')
        item = item.resolve(strict=True)
        relative = item.relative_to(root).as_posix()
        if relative not in config['assetSHA256'] or sha(item) != config['assetSHA256'][relative]:
            raise RuntimeError('Tool is not an approved frozen asset')
        config[key] = str(item)
    if config['bundle'] != '/Library/Audio/Plug-Ins/HAL/BetweenNative.driver':
        raise RuntimeError('Only the installed native bundle is eligible')
    config['configSHA256'] = sha(path)
    return config


def execution_identity(value):
    """Explicit policy only; an identity is not a GUI/TCC or authorization proof."""
    keys = {'name', 'uid', 'gid', 'home', 'contextClaim'}
    if (not isinstance(value, dict) or set(value) != keys or
            not isinstance(value['name'], str) or
            re.fullmatch(r'[a-z][a-z0-9_]{0,63}', value['name']) is None or
            type(value['uid']) is not int or not 500 <= value['uid'] < 2**31 or
            type(value['gid']) is not int or not 0 < value['gid'] < 2**31 or
            value['home'] != '/Users/' + value['name'] or
            value['contextClaim'] != 'UNPROVEN_UNTIL_SAME_SPAWN_AWAKE_SMOKE'):
        raise RuntimeError('Exact standard-account execution policy required')
    return dict(value)


def account_command(argv):
    result = life.command(argv, timeout=15)
    if result['returncode'] or len(result['stdout']) > 16384:
        raise RuntimeError('Account identity query failed or exceeded bound')
    return result['stdout'].strip()


def account_fields(text):
    required = {'RecordName', 'UniqueID', 'PrimaryGroupID', 'NFSHomeDirectory', 'UserShell'}
    fields = {}
    for line in text.splitlines():
        if ':' not in line:
            raise RuntimeError('Malformed account record')
        key, value = line.split(':', 1)
        if key not in required or key in fields or not value.strip() or len(value.split()) != 1:
            raise RuntimeError('Missing, duplicate, alias or unknown account field')
        fields[key] = value.strip()
    if set(fields) != required:
        raise RuntimeError('Incomplete account record')
    return fields


def check_identity(config):
    target = execution_identity(config['executionIdentity'])
    name, uid, gid, home = (target[key] for key in ('name', 'uid', 'gid', 'home'))
    expected = (name, uid, gid, home)
    def pw_check():
        records = (pwd.getpwnam(name), pwd.getpwuid(uid))
        for record in records:
            if (record.pw_name, record.pw_uid, record.pw_gid, record.pw_dir) != expected:
                raise RuntimeError('Account name/UID/GID/HOME differs from reviewed policy')
        if records[0].pw_shell != records[1].pw_shell:
            raise RuntimeError('Account lookup shell differs')
        return records[0].pw_shell
    shell = pw_check()
    if not shell.startswith('/') or shell in ('/usr/bin/false', '/bin/false', '/usr/sbin/nologin'):
        raise RuntimeError('Ordinary login account required; GUI/TCC access remains unproven')
    fields = account_fields(account_command(['/usr/bin/dscl', '.', '-read', '/Users/' + name,
        'RecordName', 'UniqueID', 'PrimaryGroupID', 'NFSHomeDirectory', 'UserShell']))
    if fields != dict(RecordName=name, UniqueID=str(uid), PrimaryGroupID=str(gid),
                      NFSHomeDirectory=home, UserShell=shell):
        raise RuntimeError('Directory Services identity differs from reviewed policy')
    search = account_command(['/usr/bin/dscl', '.', '-search', '/Users', 'UniqueID', str(uid)])
    compact = re.fullmatch(re.escape(name) + r'[ \t]+' + str(uid), search)
    multiline = re.fullmatch(re.escape(name) + r'[ \t]+UniqueID[ \t]*=[ \t]*\(\s*' +
                             str(uid) + r'\s*\)', search)
    if not compact and not multiline:
        raise RuntimeError('Account UID is not uniquely bound to reviewed name')
    membership = account_command(['/usr/bin/dsmemberutil', 'checkmembership', '-U', name, '-G', 'admin'])
    if membership != 'user is not a member of the group':
        raise RuntimeError('Standard non-admin account proof required')
    metadata = Path(home).lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != uid or metadata.st_mode & 0o022:
        raise RuntimeError('HOME is linked/non-directory, writable by others, or wrong owner')
    if pw_check() != shell:
        raise RuntimeError('Account changed during identity proof')
    return dict(target, nonAdminClaim=True, guiLoginClaim=False, microphoneAccessClaim=False,
                directoryServicesExact=True, uidUnique=True)


def drop_identity(value):
    target = execution_identity(value)
    os.setgroups([target['gid']])
    os.setgid(target['gid'])
    os.setuid(target['uid'])
    os.umask(0o077)
    if (os.getuid(), os.geteuid(), os.getgid(), os.getegid(), os.getgroups()) != (
            target['uid'], target['uid'], target['gid'], target['gid'], [target['gid']]):
        raise RuntimeError('Exact non-root child identity was not established before exec')


def start_duplex(config, cycle, post_wake_only):
    identity = check_identity(config)  # Recheck immediately before every child spawn.
    sandbox = cycle / 'qa'
    sandbox.mkdir(mode=0o700)
    os.chown(sandbox, identity['uid'], identity['gid'])
    result = sandbox / 'run'
    argv = [config['duplex'], '--uid', life.UID, '--out', str(result),
            '--source-manifest-sha256', config['sourceManifestSHA256'], '--max-seconds', '1200',
            '--require-idle', '--authorize-synthetic']
    if post_wake_only:
        argv.append('--post-wake-only')
    temporary = sandbox / 'tmp'
    temporary.mkdir(mode=0o700)
    os.chown(temporary, identity['uid'], identity['gid'])
    env = {'HOME': identity['home'], 'TMPDIR': str(temporary),
           'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
    # This controller is single-threaded; no shell/sudo wrapper owns a different
    # PID. Popen.pid is the process which drops UID then execs the exact binary.
    stdout = (cycle / 'qa-stdout.log').open('xb')
    stderr = (cycle / 'qa-stderr.log').open('xb')
    try:
        process = subprocess.Popen(argv, env=env, cwd=identity['home'], preexec_fn=lambda: drop_identity(config['executionIdentity']),
                                   stdout=stdout, stderr=stderr, start_new_session=True)
    finally:
        stdout.close()
        stderr.close()
    life.write(cycle / 'qa-process.json', {'argv': argv, 'pid': process.pid,
               'realAndEffectiveUIDBeforeExec': identity['uid'], 'supplementalGroups': [identity['gid']],
               'expectedExecutableSHA256': sha(config['duplex'])})
    return process, result


def cleanup_error(role, action, error):
    item = {'role': role, 'action': action, 'type': type(error).__name__,
            'error': str(error) or type(error).__name__}
    CLEANUP['errors'].append(item)
    return item


def cleanup_write(path, value, role):
    # Evidence failures must never prevent the remaining owned cleanup actions.
    try:
        life.write(path, value)
        return True
    except BaseException as error:
        cleanup_error(role, 'evidence:' + path.name, error)
        return False


def cleanup_ok():
    return not CLEANUP['forced'] and not CLEANUP['errors']


def stop_owned(child, cycle, role):
    result = {'role': role, 'ownedPID': child.pid if child is not None else None,
              'forced': False, 'stopped': child is None}
    if child is not None:
        try:
            if child.poll() is None:
                try:
                    child.send_signal(signal.SIGTERM)
                except BaseException as error:
                    cleanup_error(role, 'SIGTERM', error)
                try:
                    child.wait(timeout=55)
                except subprocess.TimeoutExpired:
                    # Latch/record intent BEFORE escalation or final wait can fail.
                    # Only this controller's unreaped Popen child/owned session.
                    result['forced'] = True
                    intent = {'role': role, 'ownedPID': child.pid, 'gateStatus': 'FAIL',
                              'manualTelemetryRestorationRequired': True}
                    CLEANUP['forced'].append(intent)
                    cleanup_write(cycle / (role + '-FORCED-KILL-INTENT.json'), intent, role)
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except BaseException as error:
                        cleanup_error(role, 'SIGKILL', error)
                    try:
                        child.wait(timeout=5)
                    except BaseException as error:
                        cleanup_error(role, 'final-wait', error)
                except BaseException as error:
                    cleanup_error(role, 'SIGTERM-wait', error)
            result['stopped'] = child.poll() is not None
            if not result['stopped']:
                cleanup_error(role, 'still-running', RuntimeError('Owned child is not proved stopped'))
        except BaseException as error:
            cleanup_error(role, 'stop-owned', error)
    result['cleanupErrors'] = [dict(item) for item in CLEANUP['errors'] if item['role'] == role]
    cleanup_write(cycle / (role + '-STOP-RESULT.json'), result, role)
    return result


def read_inventory(config, cycle, name, allowed_pid=None):
    result = life.command([config['inventory']])
    life.write(cycle / (name + '-command.json'), result)
    value = json.loads(result['stdout'])
    reasons = life.strict_idle(value) if allowed_pid is None else strict_owned(value, allowed_pid)
    if result['returncode']:
        reasons.append('inventory executable failed')
    life.write(cycle / (name + '.json'), value)
    return value, reasons


def defaults_equal(a, b):
    return all(a.get(key) == b.get(key) for key in life.DEFAULT_KEYS)


def wait_ready(config, child, result, cycle, baseline):
    deadline = time.time() + 25
    counter = 0
    while time.time() < deadline and child.poll() is None and not STOPPING:
        if (result / 'READY.json').exists():
            ready = bounded_json(result / 'READY.json', mutable=True)
            if ready.get('status') != 'READY' or ready.get('pid') != child.pid or (
                    ready.get('realUID'), ready.get('effectiveUID')) != (config['executionIdentity']['uid'], config['executionIdentity']['uid']):
                raise RuntimeError('READY does not prove the owned ordinary QA child')
            if ready.get('readers') != 2 or ready.get('writers') != 1 or not ready.get('seed'):
                raise RuntimeError('READY has no exact duplex/seed proof')
            inventory, reasons = read_inventory(config, cycle, 'ready-inventory', child.pid)
            if reasons or not defaults_equal(inventory, baseline):
                raise RuntimeError('Whole HAL isolation/defaults changed before sleep: ' + repr(reasons))
            return ready
        inventory, reasons = read_inventory(config, cycle, 'pre-ready-%03d' % counter, child.pid)
        counter += 1
        if reasons or not defaults_equal(inventory, baseline):
            raise RuntimeError('Whole HAL isolation/defaults changed preparing duplex: ' + repr(reasons))
        time.sleep(.25)
    raise RuntimeError('Owned duplex did not become READY in bounded time')


def sleep_one(config, cycle, seconds, baseline, child=None):
    observer_log = cycle / 'power-events.jsonl'
    observer = subprocess.Popen([config['observer'], '--jsonl', str(observer_log),
                                 '--timeout', str(seconds + 180)], start_new_session=True)
    owner = 'audio.between.native.qa.n07.' + uuid.uuid4().hex
    wake_at = dt.datetime.now().astimezone() + dt.timedelta(seconds=seconds + 15)
    wake_text = wake_at.strftime('%m/%d/%y %H:%M:%S')
    schedule = ['/usr/bin/pmset', 'schedule', 'wake', wake_text, owner]
    cancel = ['/usr/bin/pmset', 'schedule', 'cancel', 'wake', wake_text, owner]
    schedule_attempted = False
    work_error = None
    began = time.time()
    request = None
    try:
        deadline = time.time() + 8
        while time.time() < deadline and observer.poll() is None:
            if any(event.get('event') == 'registered' for event in life.power_events(observer_log)):
                break
            time.sleep(.1)
        else:
            raise RuntimeError('Passive power observer did not register')
        life.write(cycle / 'POWER-ACTIONS.json', {'schedule': schedule, 'cancelExactOwnWake': cancel,
                   'sleep': ['/usr/bin/pmset', 'sleepnow'], 'owner': owner, 'seconds': seconds,
                   'noForeignAssertionOrScheduleMutation': True})
        schedule_attempted = True  # Command timeout/evidence failure may still leave our wake.
        response = life.command(schedule)
        life.write(cycle / 'schedule-result.json', response)
        if response['returncode']:
            raise RuntimeError('Exact wake scheduling failed; no sleep requested')
        readback = life.command(['/usr/bin/pmset', '-g', 'sched'])
        life.write(cycle / 'schedule-readback.json', readback)
        if readback['returncode'] or owner not in readback['stdout']:
            raise RuntimeError('Exact owned wake is not observable; no sleep requested')
        current, reasons = read_inventory(config, cycle, 'immediate-pre-sleep', child.pid if child else None)
        if reasons or not defaults_equal(current, baseline) or STOPPING:
            raise RuntimeError('Immediate pre-sleep isolation/defaults check failed')
        request = life.command(['/usr/bin/pmset', 'sleepnow'])
        life.write(cycle / 'sleep-request-result.json', request)
        if request['returncode']:
            raise RuntimeError('System rejected explicit sleep')
        deadline = time.time() + seconds + 120
        while time.time() < deadline and not STOPPING and observer.poll() is None:
            events = life.power_events(observer_log)
            if life.evaluate_events(events, seconds - 3)['pairs']:
                break
            # No HAL sampling between willSleep and full wake. The immutable
            # observer records the actual suspended interval; it cannot prove
            # or assert PCM continuity across that interval.
            time.sleep(.25)
        else:
            raise RuntimeError('No bounded complete sleep/full-wake notification pair')
    except BaseException as error:
        work_error = {'type': type(error).__name__, 'error': str(error) or type(error).__name__}
    finally:
        try:
            observer_cleanup = stop_owned(observer, cycle, 'observer')
        except BaseException as error:
            # Defensive boundary: an unexpected stop-helper error still cannot
            # suppress removal/readback of the exact wake already attempted.
            cleanup_error('observer', 'stop-boundary', error)
            observer_cleanup = {'role': 'observer', 'stopped': False, 'error': str(error)}
        cancelled = None
        wake_outcome = 'NOT_ATTEMPTED'
        if schedule_attempted:
            # Every action is independent: stop/evidence/cancel failures cannot
            # skip exact-own cancellation OR its bounded readback. No global cancel.
            try:
                cancelled = life.command(cancel)
                cleanup_write(cycle / 'cancel-exact-wake-result.json', cancelled, 'wake')
            except BaseException as error:
                cleanup_error('wake', 'cancel-command', error)
            try:
                remaining = life.command(['/usr/bin/pmset', '-g', 'sched'])
                cleanup_write(cycle / 'cancel-exact-wake-readback.json', remaining, 'wake')
                if remaining['returncode'] or owner in remaining['stdout']:
                    wake_outcome = 'UNPROVEN_FAIL'
                    cleanup_error('wake', 'cancel-readback', RuntimeError(
                        'Exact owned wake removal was not verified; manual recovery required'))
                elif cancelled is None:
                    wake_outcome = 'ABSENT_AFTER_CANCEL_COMMAND_ERROR'
                else:
                    # A one-time wake may already have fired. Preserve its
                    # cancel rc/stderr; successful exact-absence readback is
                    # the cleanup postcondition, never an assumed success.
                    wake_outcome = ('ALREADY_ABSENT_VERIFIED' if cancelled['returncode']
                                    else 'CANCELLED_ABSENT_VERIFIED')
            except BaseException as error:
                wake_outcome = 'UNPROVEN_FAIL'
                cleanup_error('wake', 'readback-command', error)
        cleanup_write(cycle / 'POWER-CLEANUP.json', {'workError': work_error,
                      'observer': observer_cleanup, 'scheduleAttempted': schedule_attempted,
                      'cancelExactOwnWake': cancel, 'wakeOutcome': wake_outcome,
                      'cleanup': CLEANUP}, 'wake')
    if work_error is not None or not cleanup_ok():
        raise RuntimeError('Sleep work/owned cleanup failed: ' + json.dumps(
            {'workError': work_error, 'cleanup': CLEANUP}, sort_keys=True))
    events = [json.loads(line) for line in observer_log.read_text().splitlines()]
    evaluation = life.evaluate_events(events, seconds - 3)
    log = life.filtered_powerlog(began)
    life.write(cycle / 'power-log-events.json', log)
    life.write(cycle / 'power-evaluation.json', evaluation)
    if request is None or request['returncode'] or not evaluation['powerNotificationPairPassed'] or not log['actualSleepAndFullWake']:
        raise RuntimeError('Actual sleep/full-wake or minimum suspended duration not proved')
    if child is not None and child.poll() is not None:
        raise RuntimeError('Owned duplex stopped unexpectedly across suspend')
    current, reasons = read_inventory(config, cycle, 'immediate-post-wake', child.pid if child else None)
    if reasons or not defaults_equal(current, baseline):
        raise RuntimeError('Whole HAL isolation/defaults changed after wake: ' + repr(reasons))
    return evaluation


def finish_duplex(config, child, result, cycle, idle=False):
    deadline = time.time() + 35
    while child.poll() is None and time.time() < deadline and not STOPPING:
        time.sleep(.25)
    if child.poll() is None:
        raise RuntimeError('Owned post-wake validation exceeded deadline')
    report_path = result / 'RESULT.json'
    if report_path.is_symlink() or not report_path.is_file():
        raise RuntimeError('Owned child produced no regular RESULT')
    report = bounded_json(report_path, mutable=True)
    checks = {'exitZero': child.returncode == 0, 'status': report.get('status') == 'PASS',
              'componentStatus': report.get('componentStatus') == 'PASS',
              'source': report.get('sourceManifestSHA256') == config['sourceManifestSHA256'],
              'ordinaryUID': (report.get('realUID'), report.get('effectiveUID')) == (config['executionIdentity']['uid'], config['executionIdentity']['uid']),
              'cleanup': report.get('cleanupSucceeded') is True,
              'telemetryDisabled': report.get('telemetryRestoredDisabled') is True,
              'awakePCMClock': report.get('awakePhasesPassed') is True,
              'postWakeOnly': report.get('postWakeOnly') is idle,
              'noHiddenWarmupExclusion': report.get('warmupFramesExcludedFromAwakePhases') == 0}
    fresh = report.get('freshLeaseSeed')
    checks['nonzeroFreshSeedAndEpoch'] = isinstance(fresh, int) and fresh > 0 and report.get('freshLeaseIOEpoch') == fresh
    checks['writerRetainsFreshEpoch'] = report.get('addingWriterSeed') == fresh and report.get('addingWriterIOEpoch') == fresh
    if not idle:
        checks['fullPowerPairInDuplexChild'] = all(report.get(key) == 1 for key in ('willSleep', 'willPowerOn', 'hasPoweredOn'))
        checks['newEpochAfterBalancedStop'] = fresh != report.get('preSleepSeed') and fresh != report.get('heldAfterWakeSeed')
        checks['heldPCMAndClockEpochAgree'] = report.get('heldAfterWakeIOEpoch') == report.get('heldAfterWakeSeed')
    life.write(cycle / 'duplex-evaluation.json', {'checks': checks, 'componentStatus': 'PASS' if all(checks.values()) else 'FAIL'})
    if not all(checks.values()):
        raise RuntimeError('Fresh lease, exact first-frame silence, bit PCM or clock recovery failed')


def awake_smoke(config, out, baseline_args, initial, executable):
    # Same root -> non-root spawn/env as every cycle. This is ZERO sleep credit:
    # a working UID alone does not establish this child's TCC/audit-session path.
    cycle = out / 'awake-smoke'
    cycle.mkdir(mode=0o755)
    child = None
    work_error = None
    try:
        child, result = start_duplex(config, cycle, True)
        finish_duplex(config, child, result, cycle, idle=True)
    except Exception as error:
        work_error = str(error)
    finally:
        try:
            stopped = stop_owned(child, cycle, 'duplex')
        except BaseException as error:
            cleanup_error('duplex', 'awake-smoke-stop', error)
            stopped = {'stopped': False, 'error': str(error)}
    after = life.base_capture(baseline_args, cycle, 'after')
    checks = {'awakeWorkSucceeded': work_error is None,
              'noForcedKill': not CLEANUP['forced'], 'cleanupSucceeded': cleanup_ok(),
              'ownedChildStopped': stopped.get('stopped') is True,
              'strictIdleAfter': not after['idleReasons'],
              'validDeviceAfter': after['deviceInspectionPassed'],
              'sameBoot': after['bootUUID'] == initial['bootUUID'],
              'sameBundle': after['bundle']['sha256'] == initial['bundle']['sha256'],
              'sameExecutable': sha(executable) == config['installedBinarySHA256'],
              'sameDefaults': defaults_equal(after['inventory'], initial['inventory'])}
    passed = all(checks.values()) and not STOPPING
    life.write(cycle / 'AWAKE-SMOKE-RESULT.json', {
        'status': 'PASS' if passed else 'FAIL', 'checks': checks, 'error': work_error,
        'ownedChildCleanup': stopped, 'sleepCredit': 0, 'N07': 'NOT_RUN'})
    if not passed:
        raise RuntimeError('Awake smoke failed before any wake schedule/sleep request')


def execute(config, out, review):
    if os.geteuid() != 0:
        raise RuntimeError('Only parent-reviewed root execution can request system power')
    identity = check_identity(config)
    immutable(review)
    reviewed = bounded_json(review)
    bootstrap = {'/usr/bin/python3': sha('/usr/bin/python3'),
                 '/usr/bin/pmset': sha('/usr/bin/pmset'),
                 'n07/n07_coordinator.py': sha(Path(__file__).absolute()),
                 'n07/lifecycle_qa.py': sha(Path(life.__file__).absolute())}
    if (reviewed.get('configSHA256') != config['configSHA256'] or
            reviewed.get('assetSHA256') != config['assetSHA256'] or
            reviewed.get('bootstrapSHA256') != bootstrap):
        raise RuntimeError('Immutable review/config/assets/bootstrap hashes do not match')
    expected_root = Path(config['stagingBase']) / 'lifecycle-results'
    if out.parent != expected_root:
        raise RuntimeError('Output must be a NEW direct child of the reviewed staging lifecycle-results directory')
    immutable(expected_root, regular=False)
    out.mkdir(mode=0o755)
    baseline_args = SimpleNamespace(inventory=config['inventory'], probe=config['probe'], bundle=config['bundle'])
    initial = life.base_capture(baseline_args, out, 'initial')
    executable = Path(config['bundle']) / 'Contents/MacOS/BetweenNative'
    if initial['idleReasons'] or not initial['deviceInspectionPassed'] or sha(executable) != config['installedBinarySHA256']:
        raise RuntimeError('Frozen installed binary/device/whole HAL idle did not match; no sleep or audio launched')
    life.write(out / 'EXECUTION.json', {'identity': identity, 'configSHA256': config['configSHA256'],
               'reviewSHA256': sha(review), 'plan': cycle_plan(), 'continuityAcrossSleepRequired': False})
    cycles = []
    work_errors = []
    error = None
    try:
        if STOPPING:
            raise RuntimeError('Coordinator interrupted before awake smoke')
        awake_smoke(config, out, baseline_args, initial, executable)
        for item in cycle_plan():
            if STOPPING:
                raise RuntimeError('Coordinator interrupted')
            cycle = out / ('%s-%02d' % (item['mode'], item['number']))
            cycle.mkdir(mode=0o755)
            child = None
            result = None
            cycle_error = None
            evaluation = None
            duplex_cleanup = None
            try:
                before = life.base_capture(baseline_args, cycle, 'before')
                if before['idleReasons'] or not before['deviceInspectionPassed'] or not defaults_equal(before['inventory'], initial['inventory']):
                    raise RuntimeError('Stand changed before cycle')
                if item['mode'] == 'duplex':
                    child, result = start_duplex(config, cycle, False)
                    wait_ready(config, child, result, cycle, initial['inventory'])
                evaluation = sleep_one(config, cycle, item['seconds'], initial['inventory'], child)
                if item['mode'] == 'duplex':
                    # O_EXCL prevents overwriting; this marker authorizes recovery
                    # only AFTER independent real full-wake proof above.
                    life.write(result / 'AFTER_WAKE.json', {'independentPowerOracle': 'PASS', 'continuityClaim': False})
                else:
                    child, result = start_duplex(config, cycle, True)
                finish_duplex(config, child, result, cycle, idle=item['mode'] == 'idle')
            except Exception as exc:
                cycle_error = str(exc)
                work_errors.append({'mode': item['mode'], 'number': item['number'], 'error': cycle_error})
            finally:
                try:
                    duplex_cleanup = stop_owned(child, cycle, 'duplex')
                except BaseException as exc:
                    cleanup_error('duplex', 'stop-boundary', exc)
                    duplex_cleanup = {'role': 'duplex', 'stopped': False, 'error': str(exc)}
            after = life.base_capture(baseline_args, cycle, 'after')
            checks = {'cycleWorkSucceeded': cycle_error is None, 'noForcedKill': not CLEANUP['forced'], 'cleanupSucceeded': cleanup_ok(),
                      'strictIdleAfter': not after['idleReasons'], 'validDeviceAfter': after['deviceInspectionPassed'],
                      'sameBoot': after['bootUUID'] == initial['bootUUID'],
                      'sameBundle': after['bundle']['sha256'] == initial['bundle']['sha256'],
                      'sameExecutable': sha(executable) == config['installedBinarySHA256'],
                      'sameDefaults': defaults_equal(after['inventory'], initial['inventory'])}
            record = dict(item, status='PASS' if all(checks.values()) else 'FAIL', checks=checks,
                          error=cycle_error, notificationEvaluation=evaluation, duplexCleanup=duplex_cleanup,
                          cleanup={key: list(value) for key, value in CLEANUP.items()})
            cycles.append(record)
            life.write(cycle / 'CYCLE-RESULT.json', record)
            if record['status'] != 'PASS':
                raise RuntimeError('Stop after failed cycle; preserve evidence and recover the stand: ' + str(cycle_error))
    except Exception as exc:
        error = str(exc)
    complete = len(cycles) == 20 and all(item['status'] == 'PASS' for item in cycles) and not STOPPING and cleanup_ok()
    life.write(out / 'N07-RESULT.json', {'sleepDuplex20CycleComponent': 'PASS' if complete else 'FAIL',
               'N07': 'NOT_RUN', 'remaining': REMAINING, 'error': error, 'cycles': cycles,
               'workErrors': work_errors, 'cleanup': CLEANUP, 'cleanupSucceeded': cleanup_ok(),
               'continuityAcrossSleepClaimed': False, 'guiTestAccountLoginClaimed': False})
    return 0 if complete else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument('--plan', action='store_true')
    choice.add_argument('--execute-sleep', action='store_true')
    parser.add_argument('--authorize-synthetic', action='store_true')
    parser.add_argument('--review-evidence', type=Path)
    args = parser.parse_args()
    config = loaded_config(args.config, args.execute_sleep)
    out = args.out.absolute()
    if out.exists() or out.is_symlink():
        parser.error('New evidence output required')
    if args.plan:
        out.mkdir(parents=True)
        life.write(out / 'PLAN.json', {'status': 'PREPARED_NOT_EXECUTED', 'plan': cycle_plan(),
                   'configSHA256': config['configSHA256'], 'wholeHALVisibility': 'strict, no exceptions',
                   'rootActions': ['exact owned absolute RTC wake', 'explicit system sleep', 'cancel exact owned wake'],
                   'qaActions': ['synthetic exact-native-UID duplex as the explicit standard-account executionIdentity; mandatory awake smoke before sleep'],
                   'N07': 'NOT_RUN', 'remaining': REMAINING})
        return 0
    if not args.authorize_synthetic or not args.review_evidence:
        parser.error('Explicit synthetic authorization and reviewed immutable evidence required')
    immutable(args.review_evidence.absolute())
    return execute(config, out, args.review_evidence.resolve(strict=True))


if __name__ == '__main__':
    def interrupted(signum, frame):
        global STOPPING
        STOPPING = True
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    raise SystemExit(main())
