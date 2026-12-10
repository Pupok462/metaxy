#!/usr/bin/env python3
"""Repeat final N02-N06 native correctness; planning never starts audio.

Uses the frozen original or QA-derived tools, preserving their PCM predicates.
No installation, host reload, default-route mutation or foreign termination.
"""
import argparse
import ctypes
from fractions import Fraction
import importlib.util
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import traceback

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('long_acceptance', HERE/'run_acceptance.py')
A = importlib.util.module_from_spec(spec)
spec.loader.exec_module(A)
DEFAULT_KEYS = ('defaultInputUID', 'defaultOutputUID', 'defaultSystemOutputUID')


def plan():
    rows = []
    for quantum in (128, 256):
        for legacy in (False, True):
            rows.append(dict(label=('legacy' if legacy else 'native')+'-latency-q'+str(quantum), kind='latency', legacy=legacy, quantum=quantum, duration=20, timeout=100))
    for quantum in (128, 256, 512, 1024):
        for writers in (1, 2):
            rows.append(dict(label=f'native-matrix-q{quantum}-4r{writers}w', kind='multi', quantum=quantum, readers=4, writers=writers, duration=10, timeout=100))
    rows.extend([
        dict(label='native-controlled-crash', kind='crash', timeout=180),
        dict(label='native-silence-epoch-60s', kind='silence-cycle', quantum=256, readers=4, writers=1, duration=60, timeout=600),
        dict(label='native-cycles-1000', kind='cycles', quantum=256, readers=4, writers=2, duration=20, cycles=1000, timeout=240),
        dict(label='native-conversion-16', kind='conversion', duration=5, timeout=240),
    ])
    return rows


def strict_activity(snapshot, uid, owned=()):
    """Same complete-visibility rules as native_bench, with explicit owned set.

    NativeCrash alone spawns clients: its original internal idle guard also uses
    its exact owned children. No observer/account/foreign PID is exempted.
    """
    if not all(snapshot.get(k) is True for k in ('readOnly', 'devicesComplete', 'processesComplete', 'defaultsComplete', 'detailsComplete')):
        raise RuntimeError('Audio inventory incomplete')
    ids = [r['id'] for r in snapshot['devices'] if r['uid'] == uid]
    if len(ids) != 1:
        raise RuntimeError('Exact selected UID is not unique')
    for row in snapshot['devices']:
        if not row['runningKnown'] or (row['running'] and not (owned and row['id'] == ids[0])):
            raise RuntimeError('Other or unknown running audio device')
    for row in snapshot['processes']:
        if not row['known']:
            raise RuntimeError('Unknown HAL process')
        for active, used in ((row['input'], row['inputDevices']), (row['output'], row['outputDevices'])):
            if active and (row['pid'] not in owned or not used or any(d != ids[0] for d in used)):
                raise RuntimeError('Other or inconsistent active audio process: '+json.dumps(row, sort_keys=True))


def process_rows():
    rows = {}
    observer=subprocess.Popen(['/bin/ps','-axo','pid=,ppid=,pgid='],stdout=subprocess.PIPE,text=True)
    try:raw=observer.communicate(timeout=10)[0]
    except BaseException:
        observer.kill();observer.wait();raise
    if observer.returncode:raise RuntimeError('Process snapshot failed')
    for line in raw.splitlines():
        pid, parent, group = map(int, line.split())
        if pid!=observer.pid:rows[pid] = (parent, group)
    return rows


def owned_crash_pids(root_pid, binary, rows=None):
    """Only live exact-image direct children inside the held QA session group."""
    rows = process_rows() if rows is None else rows
    if root_pid not in rows:
        return set()
    expected_group=int(os.environ.get('METAXY_QA_OWNED_PGID','0'))
    if expected_group<=0 or rows[root_pid][1]!=expected_group or os.getpgrp()!=expected_group or os.getsid(0)!=expected_group:
        raise RuntimeError('Owned child is outside the held QA session group')
    lib = ctypes.CDLL('/usr/lib/libproc.dylib')
    lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    lib.proc_pidpath.restype = ctypes.c_int
    owned = set()
    for pid, (parent, group) in rows.items():
        if group != expected_group or (pid != root_pid and parent != root_pid):
            continue
        buffer = ctypes.create_string_buffer(4096)
        if lib.proc_pidpath(pid, buffer, len(buffer)) <= 0:
            continue  # A disappearing PID is never granted an exemption.
        if Path(os.fsdecode(buffer.value)).resolve() == binary.resolve():
            owned.add(pid)
    return owned


def clock_quantum():
    class Timebase(ctypes.Structure):
        _fields_ = [('numer', ctypes.c_uint32), ('denom', ctypes.c_uint32)]
    lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
    value = Timebase()
    if lib.mach_timebase_info(ctypes.byref(value)) != 0 or not value.numer or not value.denom:
        raise RuntimeError('Mach timebase unavailable')
    return value.numer, value.denom


def evaluate_pcm(row, pcm, timebase):
    if pcm.get('status') != 'PASS':
        raise RuntimeError('Native tool did not report PASS')
    kind = row['kind']
    proof = {'originalToolStatus': pcm['status']}
    if kind in ('multi', 'silence-cycle', 'cycles'):
        assert pcm['mode'] == kind and pcm['quantum'] == row['quantum']
        assert pcm['quantumRestored'] is True and pcm['otherConsumerDetected'] is False
        assert pcm['osStatus'] == 0 and pcm['interrupted'] is False
        assert pcm['warmupFramesExcluded'] == 0 and pcm['overloadNotifications'] == 0
        assert len(pcm['clients']) == row['readers']+row['writers']
        numer, denom = timebase
        tick_ns = Fraction(numer, denom)
        clock = []
        for client in pcm['clients']:
            assert client['callbacks'] > 0 and client['frames'] > 0
            assert client['streamUsageVerified'] is True
            assert client['mismatches'] == client['invalidBuffers'] == client['timelineGaps'] == 0
            # Adjacent rationally quantized timestamps can differ by <1 host tick.
            assert client['maxHostSlopeErrorNanoseconds'] <= math.ceil(tick_ns)
            trace = client['trace']
            assert len(trace) >= 2
            for before, after in zip(trace, trace[1:]):
                frames = int(after['sample']-before['sample'])
                ticks = int(after['host']-before['host'])
                # Reopened readers intentionally omit callbacks while stopped.
                # The original oracle resets continuity at each start; the
                # retained trace still spans that commanded pause. Check its
                # rational clock across all elapsed frames, preserving zero
                # within-generation timelineGaps as a separate hard predicate.
                assert frames >= before['frames'] if kind == 'cycles' else frames == before['frames']
                assert ticks > 0
                assert abs(ticks*tick_ns-Fraction(frames*1000000000, 48000)) <= tick_ns
            clock.append({'role': client['role'], 'label': client['label'], 'maxHostSlopeErrorNanoseconds': client['maxHostSlopeErrorNanoseconds'], 'tracePoints': len(trace)})
        assert sum(c['role'] == 'reader' for c in pcm['clients']) == row['readers']
        assert sum(c['role'] == 'writer' for c in pcm['clients']) == row['writers']
        if kind == 'cycles':
            assert pcm['readerReopens'] == 1000
        elif kind == 'multi':
            assert pcm['activeSignalSeconds'] >= row['duration']
        if kind == 'silence-cycle':
            assert len(pcm['writers']) == 1
            assert [v['generation'] for v in pcm['writers'][0]] == [1, 2, 3]
            assert [v['epoch'] for v in pcm['writers'][0]] == [0, 0, 1]
            assert all(c['zeroFrames'] > 0 for c in pcm['clients'] if c['role'] == 'reader')
            assert pcm['durationSeconds'] >= 5*row['duration']+30
        proof['nativeClock'] = {'timebaseNumer': numer, 'timebaseDenom': denom, 'quantizationBoundNanoseconds': float(tick_ns), 'clients': clock}
    elif kind == 'latency':
        assert pcm['otherConsumerDetected'] is False and pcm['osStatus'] == 0
        assert pcm['quantumRestored'] is True and pcm['legacyControlsRestored'] is True
        assert pcm['quantum'] == row['quantum'] and pcm['activeSignalSeconds'] >= row['duration']
        assert pcm['matchedFrames'] > 0 and pcm['mismatches'] == pcm['invalid'] == pcm['timelineGaps'] == 0
        if not row['legacy']:
            bounds = E.latency_bounds(pcm['clientDeliveryLatencyMilliseconds'])
            assert bounds['p95']['upperMilliseconds'] is not None and bounds['p95']['upperMilliseconds'] <= 20
            assert bounds['p99']['upperMilliseconds'] is not None and bounds['p99']['upperMilliseconds'] <= 30
            proof['shortLatencyBounds'] = bounds
    elif kind == 'crash':
        assert pcm['producerSIGKILL'] is True and pcm['consumerSIGKILL'] is True
        assert pcm['negativeControl'] is False and pcm['transitionWindowSeconds'] == 1
        assert len(pcm['reports']) >= 7
        for report in pcm['reports']:
            assert report['pass'] is True and report['callbacks'] > 0
            assert report['invalid'] == report['gaps'] == 0 and not any(report['mismatches'])
        proof['transitionPolicy'] = pcm['transitionPolicy']
    elif kind == 'conversion':
        assert pcm['casesRun'] == 16 and len(pcm['cases']) == 16
        expected = {(rate, channels, encoding) for rate in (16000, 24000, 44100, 48000) for channels in (1, 2) for encoding in ('Int16', 'Float32')}
        assert {(r['clientRate'], r['channels'], r['encoding']) for r in pcm['cases']} == expected
        for case in pcm['cases']:
            assert case['status'] == 'PASS' and case['errors'] == case['nonfinite'] == 0
            assert case['frames'] >= case['clientRate']*(row['duration']-1)
            assert .015 < case['rms'] < .03 and 980 < case['measuredFrequencyHz'] < 1020
    return proof


espec = importlib.util.spec_from_file_location('long_evaluate', HERE/'evaluate.py')
E = importlib.util.module_from_spec(espec)
espec.loader.exec_module(E)


def inspect(tool, path):
    r = subprocess.run([str(tool), 'inspect', '--uid', A.NATIVE_UID, '--json', str(path)], capture_output=True, text=True, timeout=40)
    path.with_suffix('.log').write_text(r.stdout+r.stderr)
    if r.returncode:
        raise RuntimeError('Native capability/quantum inspection failed')
    value = json.loads(path.read_text())
    if value['status'] != 'PASS' or value['sampleRate'] != 48000:
        raise RuntimeError('Native public capability mismatch')
    return value


def run_case(row, out, inventory, tools, expected_defaults, timebase, wait_limit):
    out.mkdir()
    failure = None
    child = awake = None
    group = None
    group_before = set()
    forced = False
    pcm = None
    proof = None
    observations = 0
    uid = A.LEGACY_UID if row.get('legacy') else A.NATIVE_UID
    command = None
    began = time.monotonic()
    before = None
    after = None
    process_evidence = []
    rss_samples = []
    rss_coverage = None
    def record_rss(role):
        value = A.bench.sample(host, helper)
        value.update(sampleIndex=len(rss_samples), sampleRole=role, hostPID=host, driverHelperPID=helper, sourceManifestSha256=A.SOURCE, binarySha256=A.BINARY, UTC=A.utc())
        with (out/"native-rss.jsonl").open("a") as stream:
            stream.write(json.dumps(value)+"\n"); stream.flush()
        rss_samples.append(value)
        return value
    try:
        identity = A.verify_frozen_inputs()
        A.write(out/'Identity.json', identity)
        before = inspect(tools['probe'], out/'native-before.json')
        loaded = A.telemetry('dump', out/'loaded-before.plist')
        if loaded.get('sourceManifestSha256') != A.SOURCE or loaded.get('enabled') != 0:
            raise RuntimeError('Loaded source or disabled telemetry mismatch')
        A.wait_clean(inventory, out, uid, 30, wait_limit)
        initial = inventory.snapshot()
        strict_activity(initial, uid)
        if any(initial[k] != expected_defaults[k] for k in DEFAULT_KEYS):
            raise RuntimeError('Default route changed before case')
        host, helper = A.bench.host_pid(), A.helper('BetweenNative')
        selected_helper = A.helper('BlackHole2ch') if row.get('legacy') else helper
        kind = row['kind']
        if kind == 'cycles':
            record_rss('initial')
        if kind == 'latency':
            command = [str(A.LATENCY), '--duration', str(row['duration']), '--quantum', str(row['quantum'])]
            if row.get('legacy'):
                command += ['--legacy-baseline', '--normalize-legacy-controls']
        elif kind == 'crash':
            command = [str(tools['crash'])]
        elif kind == 'conversion':
            command = [str(tools['conversion']), '--duration', str(row['duration'])]
        else:
            command = [str(A.SUITE), '--mode', kind, '--duration', str(row['duration']), '--quantum', str(row['quantum']), '--readers', str(row['readers']), '--writers', str(row['writers'])]
            if 'cycles' in row:
                command += ['--cycles', str(row['cycles'])]
        command += ['--uid', uid, '--json', str(out/'pcm.json'), '--require-idle', '--authorize-synthetic']
        group=os.getpgrp()
        if group!=int(os.environ.get('METAXY_QA_OWNED_PGID','0')) or os.getsid(0)!=group:raise RuntimeError('Reviewed held session anchor required')
        group_before={pid for pid,(_,pgid) in process_rows().items() if pgid==group}
        with (out/'client.log').open('w') as log:
            child = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, start_new_session=False)
        awake = subprocess.Popen(['/usr/bin/caffeinate', '-i', '-w', str(child.pid)])
        A.write(out/'PROCESS.json', {'parentPID': os.getpid(), 'childPID': child.pid, 'ownedPGID': group, 'caffeinatePID': awake.pid, 'command': command, 'hostPID': host, 'nativeHelperPID': helper, 'selectedHelperPID': selected_helper})
        active_began = time.monotonic()
        while child.poll() is None:
            if A.stopping:
                raise RuntimeError('Regression interrupted')
            if time.monotonic()-active_began > row['timeout']:
                raise RuntimeError('Owned case exceeded bounded timeout')
            if A.bench.host_pid() != host or A.helper('BetweenNative') != helper:
                raise RuntimeError('Core Audio host/helper changed')
            if row.get('legacy') and A.helper('BlackHole2ch') != selected_helper:
                raise RuntimeError('Legacy Core Audio helper changed')
            snap = inventory.snapshot()
            A.write(out/('activity-active-%05d.json' % observations), snap)
            observations += 1
            owned = owned_crash_pids(child.pid, tools['crash']) if kind == 'crash' else {child.pid}
            strict_activity(snap, uid, owned)
            if any(snap[k] != expected_defaults[k] for k in DEFAULT_KEYS):
                raise RuntimeError('Default route changed during case')
            process_evidence.append({'monotonicSeconds': time.monotonic(), 'ownedPIDs': sorted(owned)})
            if kind == 'cycles':
                record_rss('active')
            time.sleep(1)
        if child.returncode != 0:
            raise RuntimeError('Owned native tool exit '+str(child.returncode))
        pcm = json.loads((out/'pcm.json').read_text())
        proof = evaluate_pcm(row, pcm, timebase)
        if kind == 'cycles':
            record_rss('client-final')
            drain_end = time.monotonic()+120
            while True:
                if A.stopping:
                    raise RuntimeError('Interrupted during RSS drain')
                if A.bench.host_pid() != host or A.helper('BetweenNative') != helper:
                    raise RuntimeError('Host/helper changed during RSS drain')
                snap = inventory.snapshot()
                A.write(out/('activity-drain-%05d.json' % observations), snap)
                observations += 1
                strict_activity(snap, uid)
                if any(snap[k] != expected_defaults[k] for k in DEFAULT_KEYS):
                    raise RuntimeError('Defaults changed during RSS drain')
                final_drain = time.monotonic() >= drain_end
                record_rss('drain-final' if final_drain else 'drain')
                if final_drain:
                    break
                time.sleep(min(5, max(.01, drain_end-time.monotonic())))
            from rss_accounting import evaluate as evaluate_rss
            rss_coverage = evaluate_rss(rss_samples)
            rss_coverage.update(rawPath='native-rss.jsonl', rawSha256=A.sha(out/'native-rss.jsonl'))
            A.write(out/'NATIVE-RSS-REVIEW.json', rss_coverage)
            if rss_coverage['status'] != 'PASS':
                raise RuntimeError('Native1000cycles RSS coverage incomplete')
    except BaseException as error:
        failure = str(error) or type(error).__name__
    finally:
        forced = A.terminate_owned(child, 45)
        # All descendants share the held outer session. Never kill its group
        # here (it includes this phase and the pipeline). Any residual case
        # child fails the phase and is collected by the outermost owner.
        A.terminate_owned(awake, 2)
        if group is not None:
            remaining=[pid for pid,(_,pgid) in process_rows().items() if pgid==group and pid not in group_before]
            if remaining:
                failure=(failure+'; ' if failure else '')+'case descendants remain; outer session cleanup required'
            A.write(out/'PROCESS-CLEANUP.json', {'ownedPGID':group,'remainingAfterDirectCleanup':remaining,'forcedKill':forced,'outerHeldSessionCleanupRequired':bool(remaining)})
        try:
            A.verify_frozen_inputs()
            after = inspect(tools['probe'], out/'native-after.json')
            if before is not None and after['quantum'] != before['quantum']:
                raise RuntimeError('Native quantum was not restored')
            final = inventory.snapshot()
            A.write(out/'activity-final.json', final)
            strict_activity(final, uid)
            if any(final[k] != expected_defaults[k] for k in DEFAULT_KEYS):
                raise RuntimeError('Default route was not preserved')
            loaded = A.telemetry('dump', out/'loaded-after.plist')
            if loaded.get('sourceManifestSha256') != A.SOURCE or loaded.get('enabled') != 0:
                raise RuntimeError('Loaded source changed or telemetry remains enabled')
        except BaseException as error:
            failure = (failure+'; ' if failure else '')+'postflight: '+(str(error) or type(error).__name__)
    result = {'status': 'PASS' if failure is None and not forced else 'FAIL', 'case': row, 'command': command, 'seconds': time.monotonic()-began, 'exitCode': child.returncode if child else None, 'failure': failure, 'forcedKill': forced, 'activeInventoryChecks': observations, 'originalPCMStatus': pcm.get('status') if pcm else None, 'proof': proof, 'nativeQuantumBefore': before.get('quantum') if before else None, 'nativeQuantumAfter': after.get('quantum') if after else None, 'defaultsExpected': expected_defaults, 'completedUTC': A.utc()}
    A.write(out/'OWNED-PROCESSES.json', process_evidence)
    result['nativeRSSCollection'] = rss_coverage
    result['R07Acceptance'] = 'REVIEW_REQUIRED; combine native RSS with fixed source layout and exact-bundle host allocation proof' if row['kind'] == 'cycles' else 'Not this case'
    A.write(out/'RESULT.json', result)
    print(json.dumps(result), flush=True)
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--config', type=Path, required=True)
    p.add_argument('--output', type=Path)
    p.add_argument('--execute', action='store_true')
    p.add_argument('--authorize-synthetic', action='store_true')
    p.add_argument('--wait-limit', type=int, default=21600)
    a = p.parse_args()
    if not __debug__:
        p.error('Python optimization disables required assertions; run without -O/PYTHONOPTIMIZE')
    if not a.execute:
        print(json.dumps({'audioStarted': False, 'plan': plan(), 'durationEstimate': 'About22min including16 strict30s idle guards and120s RSS drain; all audio serial', 'hostReload': 'Separate parent-coordinated N12 evidence required; never performed by this runner'}, indent=2))
        return 0
    if not a.authorize_synthetic or a.output is None or a.output.exists() or a.wait_limit < 1:
        p.error('Explicit synthetic authorization and NEW output directory required')
    owned_group=int(os.environ.get('METAXY_QA_OWNED_PGID','0'))
    if owned_group<=0 or os.getpgrp()!=owned_group or os.getsid(0)!=owned_group:raise RuntimeError('Reviewed held session anchor required')
    a.output.mkdir(parents=True)
    A.attempt_output = a.output
    A.configure(a.config)
    config = json.loads(a.config.read_text())
    base = a.config.resolve().parent
    tools = {key: base/path for key, path in config['regressionTools'].items()}
    A.verify_frozen_inputs()
    A.write(a.output/'PLAN.json', plan())
    rows = []
    inventory = A.PersistentInventory(base/config['inventory'], a.output)
    try:
        initial = inventory.snapshot()
        A.write(a.output/'activity-initial.json', initial)
        strict_activity(initial, A.NATIVE_UID)
        defaults = {k: initial[k] for k in DEFAULT_KEYS}
        timebase = clock_quantum()
        A.write(a.output/'TIMEBASE.json', {'numer': timebase[0], 'denom': timebase[1]})
        for case in plan():
            result = run_case(case, a.output/case['label'], inventory, tools, defaults, timebase, a.wait_limit)
            rows.append(result)
            A.write(a.output/'RESULTS.json', rows)
            if result['status'] != 'PASS':
                return 1
        comparison = []
        for quantum in (128, 256):
            native = json.loads((a.output/f'native-latency-q{quantum}'/'pcm.json').read_text())
            legacy = json.loads((a.output/f'legacy-latency-q{quantum}'/'pcm.json').read_text())
            upper = E.latency_bounds(native['clientDeliveryLatencyMilliseconds'])['p95']['upperMilliseconds']
            legacy_lower = legacy['clientDeliveryLatencyMilliseconds']['p95']
            delta = upper-legacy_lower if upper is not None else None
            comparison.append({'quantum': quantum, 'nativeP95ConservativeUpperMilliseconds': upper, 'legacyP95LowerMilliseconds': legacy_lower, 'p95RegressionUpperMilliseconds': delta, 'status': 'PASS' if delta is not None and delta <= 5 else 'FAIL'})
        passed = all(r['status'] == 'PASS' for r in comparison)
        report = {'status': 'PASS' if passed else 'FAIL', 'identity': A.verify_frozen_inputs(), 'cases': len(rows), 'caseStatuses': {r['case']['label']: r['status'] for r in rows}, 'latencyComparisons': comparison, 'scope': 'Fresh N02/N03-short/N04/N05/N06-client correctness on this exact installed identity. R03/N08 sustained and N09 not covered.', 'hostReload': {'status': 'NOT_RUN_HERE', 'requiredEvidence': 'Parent final N12 authorized reinstall/reload with same source/binary identity; never inferred from unit tests'}, 'defaultsPreserved': True, 'allOwnedAudioProcessesClosed': True, 'completedUTC': A.utc()}
        A.write(a.output/'REPORT.json', report)
        print(json.dumps(report), flush=True)
        return 0 if passed else 1
    finally:
        inventory.close()


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        if A.attempt_output is not None:
            A.write(A.attempt_output/'ERROR.json', {'status': 'FAIL', 'error': str(error), 'traceback': traceback.format_exc(), 'UTC': A.utc(), 'evidenceRetained': True})
        raise
