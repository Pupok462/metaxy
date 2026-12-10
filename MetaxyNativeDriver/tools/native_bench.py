#!/usr/bin/env python3
# Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original bench orchestration.
"""Run one isolated synthetic bench and collect host CPU/RSS; never install/restart.
CPU includes coreaudiod and the exact separate driver helper, not exclusive driver
attribution. Other audio activity invalidates that inference. Source and installed hashes must be retained separately.
"""
import argparse
import datetime
import hashlib
import json
import plistlib
from pathlib import Path
import signal
import subprocess
import time

UID = 'audio.between.virtual-microphone.native.v1'
BINARY = Path('/Library/Audio/Plug-Ins/HAL/BetweenNative.driver/Contents/MacOS/BetweenNative')


def write(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def host_pid():
    return int(subprocess.check_output(['pgrep', '-x', 'coreaudiod'], text=True).strip())


def driver_pid():
    lines = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True).splitlines()
    matches = [int(line.strip().split(None, 1)[0]) for line in lines
               if len(line.strip().split(None, 1)) == 2 and
               line.strip().split(None, 1)[1] == 'Core Audio Driver (BetweenNative.driver)']
    if len(matches) != 1:
        raise RuntimeError('exact separate native driver helper is not unique; attribution unknown')
    return matches[0]


def process_sample(pid):
    fields = subprocess.check_output(['ps', '-p', str(pid), '-o', 'time=,rss='], text=True).split()
    stamp, rss = fields
    days = 0
    if '-' in stamp:
        day, stamp = stamp.split('-')
        days = int(day)
    parts = [float(x) for x in stamp.split(':')]
    cpu = days * 86400
    for power, value in enumerate(reversed(parts)):
        cpu += value * 60 ** power
    return {'cpuSeconds': cpu, 'rssBytes': int(rss) * 1024}


def sample(pid, helper):
    host, driver = process_sample(pid), process_sample(helper)
    return {'monotonicSeconds': time.monotonic(), 'cpuSeconds': host['cpuSeconds'] + driver['cpuSeconds'],
            'rssBytes': host['rssBytes'] + driver['rssBytes'], 'coreaudiod': host, 'driverHelper': driver}


def isolated_activity(snapshot, owned_pid=None):
    """Reject unknown visibility and any audio outside this bench's exact bus."""
    if not all(snapshot.get(key) is True for key in
               ('readOnly', 'devicesComplete', 'processesComplete', 'defaultsComplete', 'detailsComplete')):
        raise RuntimeError('audio inventory incomplete; CPU comparison invalid')
    devices = snapshot['devices']
    native = [item['id'] for item in devices if item['uid'] == UID]
    if len(native) != 1:
        raise RuntimeError('exact native UID not unique in inventory')
    for item in devices:
        if not item['runningKnown'] or (item['running'] and not (owned_pid and item['id'] == native[0])):
            raise RuntimeError('other or unknown running audio device; CPU comparison invalid')
    for item in snapshot['processes']:
        if not item['known']:
            raise RuntimeError('unknown audio process; CPU comparison invalid')
        for active, used in ((item['input'], item['inputDevices']), (item['output'], item['outputDevices'])):
            if active and (item['pid'] != owned_pid or not used or any(value != native[0] for value in used)):
                raise RuntimeError('other or inconsistent active audio process; CPU comparison invalid')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--duration', type=int, required=True)
    parser.add_argument('--mode', choices=['baseline', 'steady', 'soak'], required=True)
    parser.add_argument('--suite', type=Path)
    parser.add_argument('--binary-sha256', required=True)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--metrics', type=Path, required=True)
    parser.add_argument('--inventory', type=Path, required=True)
    parser.add_argument('--source-manifest-sha256', required=True)
    parser.add_argument('--readers', type=int, default=1, choices=range(1, 5))
    parser.add_argument('--writers', type=int, default=1, choices=[1, 2])
    parser.add_argument('--quantum', type=int, default=256, choices=[128, 256, 512, 1024])
    parser.add_argument('--authorize-synthetic', action='store_true')
    args = parser.parse_args()
    if not 1 <= args.duration <= 28800 or args.output.exists():
        parser.error('new output directory and duration 1..28800 required')
    if len(args.binary_sha256) != 64 or hashlib.sha256(BINARY.read_bytes()).hexdigest() != args.binary_sha256:
        parser.error('installed exact executable hash mismatch')
    if args.mode != 'baseline' and (not args.authorize_synthetic or not args.suite or not args.suite.is_file()):
        parser.error('explicit synthetic authorization and existing NativeSuite required')
    args.output.mkdir(parents=True)
    pid = host_pid()
    helper = driver_pid()
    activity_count = 0
    def inventory(owned_pid=None):
        nonlocal activity_count
        result = subprocess.run([str(args.inventory.resolve())], capture_output=True, text=True, timeout=30)
        (args.output / f'activity-{activity_count:05d}.json').write_text(result.stdout)
        activity_count += 1
        if result.returncode:
            raise RuntimeError('HAL inventory failed or incomplete; see activity JSON')
        isolated_activity(json.loads(result.stdout), owned_pid)
    inventory()
    proof = args.output / 'loaded-source.plist'
    subprocess.run([str(args.metrics.resolve()), '--mode', 'dump', '--uid', UID,
                    '--plist', str(proof.resolve()), '--authorize-synthetic'], check=True)
    loaded_source = plistlib.loads(proof.read_bytes()).get('sourceManifestSha256')
    if loaded_source != args.source_manifest_sha256:
        raise RuntimeError('loaded HAL source hash differs from expected manifest')
    baseline = json.loads(args.baseline.read_text()) if args.baseline else None
    if baseline and (baseline.get('status') != 'PASS' or baseline.get('mode') != 'baseline' or
                     baseline.get('hostPID') != pid or baseline.get('driverHelperPID') != helper or baseline.get('binarySha256') != args.binary_sha256 or
                     baseline.get('loadedSourceManifestSha256') != loaded_source or
                     baseline.get('isolationChecks', 0) < 2):
        raise RuntimeError('baseline is not an isolated matching successful measurement')
    samples = [sample(pid, helper)]
    command = None
    child = awake = None
    failure = None
    began = time.monotonic()
    try:
        if args.mode != 'baseline':
            command = [str(args.suite.resolve()), '--mode', 'soak' if args.mode == 'soak' else 'multi',
                       '--duration', str(args.duration), '--readers', str(args.readers), '--writers', str(args.writers),
                       '--quantum', str(args.quantum), '--uid', UID, '--json', str((args.output / 'pcm.json').resolve()),
                       '--require-idle', '--authorize-synthetic']
            with (args.output / 'client.log').open('w') as log:
                child = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
            awake = subprocess.Popen(['/usr/bin/caffeinate', '-i', '-w', str(child.pid)])
            write(args.output / 'PROCESS.json', {'pid': child.pid, 'caffeinatePID': awake.pid, 'hostPID': pid, 'driverHelperPID': helper,
                  'command': command, 'startedUTC': datetime.datetime.now(datetime.timezone.utc).isoformat()})
        with (args.output / 'samples.jsonl').open('w') as stream:
            while (child is not None and child.poll() is None) or (child is None and time.monotonic() - began < args.duration):
                if host_pid() != pid or driver_pid() != helper:
                    raise RuntimeError('Core Audio host or exact driver helper changed; attribution invalid')
                inventory(child.pid if child is not None else None)
                value = sample(pid, helper)
                samples.append(value)
                stream.write(json.dumps(value) + '\n')
                stream.flush()
                time.sleep(min(5, max(0.01, args.duration - (time.monotonic() - began))) if child is None else 5)
        inventory()
        samples.append(sample(pid, helper))
    except (Exception, KeyboardInterrupt) as error:
        failure = str(error) or type(error).__name__
    finally:
        if child is not None and child.poll() is None:
            child.send_signal(signal.SIGTERM)
            try:
                child.wait(timeout=45)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
                failure = (failure or '') + '; forced child kill, verify saved quantum manually'
        if awake is not None:
            try:
                awake.wait(timeout=2)
            except subprocess.TimeoutExpired:
                awake.terminate()
                awake.wait()
    elapsed = samples[-1]['monotonicSeconds'] - samples[0]['monotonicSeconds']
    cpu = (samples[-1]['cpuSeconds'] - samples[0]['cpuSeconds']) * 100 / elapsed if elapsed > 0 else None
    same_hash = hashlib.sha256(BINARY.read_bytes()).hexdigest() == args.binary_sha256
    baseline_cpu = baseline['wholeHostCPUPercentOfOneCore'] if baseline else None
    pcm = json.loads((args.output / 'pcm.json').read_text()) if (args.output / 'pcm.json').is_file() else None
    report = {'schemaVersion': 1, 'status': 'PASS' if failure is None and same_hash and (child is None or child.returncode == 0) else 'FAIL',
              'mode': args.mode, 'hostPID': pid, 'driverHelperPID': helper, 'uid': UID, 'binarySha256': args.binary_sha256, 'hashUnchanged': same_hash, 'loadedSourceManifestSha256': loaded_source,
              'requestedSeconds': args.duration, 'measuredSeconds': elapsed, 'wholeHostCPUPercentOfOneCore': cpu,
              'baselineWholeHostCPUPercentOfOneCore': baseline_cpu,
              'additionalWholeHostCPUPercentOfOneCore': cpu - baseline_cpu if baseline_cpu is not None else None,
              'cpuAttribution': 'sum of whole coreaudiod and exact BetweenNative.driver helper; sampled HAL isolation with matching idle baseline, not exclusive driver CPU',
              'isolationChecks': activity_count, 'isolationLimit': 'activity between sampled inventories is not observed',
              'statusMeaning': 'measurement collection only; acceptance thresholds require separate evaluation',
              'rssStartBytes': samples[0]['rssBytes'], 'rssEndBytes': samples[-1]['rssBytes'],
              'rssGrowthBytes': samples[-1]['rssBytes'] - samples[0]['rssBytes'],
              'rssPeakBytes': max(s['rssBytes'] for s in samples), 'samples': len(samples),
              'coreaudiodCPUSeconds': samples[-1]['coreaudiod']['cpuSeconds'] - samples[0]['coreaudiod']['cpuSeconds'],
              'driverHelperCPUSeconds': samples[-1]['driverHelper']['cpuSeconds'] - samples[0]['driverHelper']['cpuSeconds'],
              'sampleIntervalSeconds': 5, 'command': command, 'exitCode': child.returncode if child else 0,
              'pcmStatus': pcm.get('status') if pcm else None, 'failure': failure}
    write(args.output / 'metrics.json', report)
    print(json.dumps(report))
    return 0 if report['status'] == 'PASS' else 1


def interrupted(signum, frame):
    raise KeyboardInterrupt('signal ' + str(signum))


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    raise SystemExit(main())
