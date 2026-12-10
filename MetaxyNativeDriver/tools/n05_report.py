#!/usr/bin/env python3
"""Validate both N05 components; never infer rejection from a client acknowledgement."""
import argparse
import hashlib
import json
import math
import os
import pathlib
import re
import stat

UID = 'audio.between.virtual-microphone.native.v1'
UNSUPPORTED = int.from_bytes(b'!dat', 'big')
GLOBAL = int.from_bytes(b'glob', 'big')
SELECTORS = {k: int.from_bytes(v, 'big') for k, v in
             [('nominal', b'nsrt'), ('virtual', b'sfmt'), ('physical', b'pft ')]}
FORMAT = dict(rate=48000, formatID=int.from_bytes(b'lpcm', 'big'), flags=9,
              bytesPerPacket=8, framesPerPacket=1, bytesPerFrame=8, channels=2,
              bits=32, reserved=0)


def need(ok, reason):
    if not ok:
        raise ValueError(reason)


def exact_sha(value):
    need(isinstance(value, str) and re.fullmatch('[0-9a-f]{64}', value), 'SHA256 required')
    return value


def matrix():
    result = []
    def add(role, prop, request, invalid):
        result.append(dict(role=role, property=prop, requested=request,
                           bytes=8 if prop == 'nominal' else 40,
                           invalid=invalid, scope=GLOBAL, element=0))
    for rate in (48000, 16000, 24000, 44100):
        add('device', 'nominal', rate, rate != 48000)
    for role in ('input', 'output'):
        for prop in ('virtual', 'physical'):
            add(role, prop, dict(FORMAT), False)
            for rate in (16000, 24000, 44100):
                add(role, prop, dict(FORMAT, rate=rate), True)
            add(role, prop, dict(FORMAT, channels=1, bytesPerFrame=4, bytesPerPacket=4), True)
            add(role, prop, dict(FORMAT, flags=12, bits=16, bytesPerFrame=4, bytesPerPacket=4), True)
    return result


def read_rows(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        before = os.fstat(fd)
        need(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and
             0 < before.st_size <= 16 * 1024 * 1024, 'bounded regular JSONL required')
        raw = b''
        while len(raw) < before.st_size:
            chunk = os.read(fd, before.st_size - len(raw))
            need(chunk, 'short JSONL')
            raw += chunk
        after = os.fstat(fd)
        need((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) ==
             (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns), 'JSONL changed')
    finally:
        os.close(fd)
    def pairs(items):
        value = {}
        for key, item in items:
            need(key not in value, 'duplicate JSON key')
            value[key] = item
        return value
    need(raw.endswith(b'\n'), 'missing complete final JSONL line')
    rows = [json.loads(line, object_pairs_hook=pairs,
                       parse_constant=lambda _: need(False, 'nonfinite JSON'))
            for line in raw.splitlines()]
    need(all(isinstance(row, dict) for row in rows), 'object rows required')
    return rows, hashlib.sha256(raw).hexdigest()


def event(row, expected):
    need(row.get('event') == expected, 'unexpected/missing/extra event: ' + expected)


def begin(rows, component, source, binary):
    start = rows[0]
    event(start, 'start')
    need(start.get('schemaVersion') == 2 and start.get('component') == component and
         start.get('expectedSource') == source and start.get('expectedBinary') == binary and
         type(start.get('euid')) is int and start['euid'] > 0, 'start binding mismatch')


def intent(row, expected, objects, abi):
    desc = row.get('descriptor')
    need(desc == expected and type(desc.get('invalid')) is bool, 'case descriptor/order mismatch')
    need(row.get('object') == objects[desc['role']] and
         row.get('selector') == SELECTORS[desc['property']] and
         row.get('scope') == GLOBAL and row.get('element') == 0 and
         row.get('requested') == desc['requested'] and
         row.get('requestedBytes' if abi else 'bytes') == desc['bytes'] and
         row.get('invalid' if abi else 'expectRejection') is desc['invalid'], 'intent mismatch')


def abi_component(rows, source, binary):
    need(len(rows) == 87, 'ABI must contain all 87 rows without extras')
    begin(rows, 'plugin-local-abi', source, binary)
    start, baseline, terminal = rows[0], rows[1], rows[-1]
    event(baseline, 'baseline'); event(terminal, 'terminal')
    disk = start['imageBefore']; state = baseline['state']
    need(disk.get('sha256') == binary and pathlib.Path(disk['path']).is_absolute() and
         disk.get('uid') == 0 and baseline.get('interfaceQueryPassed') is True and
         baseline.get('factory') == 'BetweenNativeFactory', 'ABI image/factory mismatch')
    need(start.get('systemAudioObjectCalls') == 0 and start.get('ioClients') == 0 and
         start.get('ioStartCalls') == 0, 'not plugin-local')
    need(state.get('uid') == UID and state.get('nominalRate') == 48000 and
         state.get('sourceManifestSHA256') == source and state.get('schemaVersion') == 2 and
         state.get('telemetryEnabled') == 0 and state.get('callbacks') == 0 and
         state.get('running') == 0, 'ABI initial state mismatch')
    formats = state.get('formats', [])
    need(len(formats) == 4 and all(x.get('asbd') == FORMAT for x in formats), 'ABI formats mismatch')
    objects = baseline.get('objects', {})
    need(set(objects) == {'device', 'input', 'output'} and len(set(objects.values())) == 3 and
         all(type(x) is int and x > 0 for x in objects.values()) and
         [(x['object'], x['selector']) for x in formats] ==
         [(objects[r], SELECTORS[p]) for r in ('input', 'output') for p in ('virtual', 'physical')],
         'plugin ABI object/format mapping mismatch')
    names = set()
    for i, desc in enumerate(matrix()):
        a, returned, result = rows[2 + 3*i:5 + 3*i]
        for row, kind in zip((a, returned, result), ('setter-intent', 'setter-return', 'case-result')):
            event(row, kind)
        name = a.get('name'); need(isinstance(name, str) and name not in names, 'duplicate ABI case')
        names.add(name); intent(a, desc, objects, True)
        expected = UNSUPPORTED if desc['invalid'] else 0
        need(all(x.get('name') == name and x.get('osStatus') == expected and
                 x.get('expectedOSStatus') == expected for x in (returned, result)) and
             result.get('invalid') is desc['invalid'] and result.get('unchanged') is True and
             result.get('pass') is True and result.get('state') == state, 'ABI exact return/state failure')
    need(terminal.get('status') == 'PASS_PLUGIN_LOCAL_ABI_ONLY' and
         terminal.get('casesPassed') == 28 and terminal.get('settersAttempted') == 28 and
         terminal.get('invalidCases') == 23 and terminal.get('supportedNoopControls') == 5 and
         terminal.get('hostCallbacks') == 0 and terminal.get('nativeN05Credit') == 0 and
         terminal.get('imageAfter') == disk, 'ABI terminal/image failure')
    return disk


def client_component(rows, source, binary, disk, defaults):
    need(len(rows) == 200, 'client must contain all 200 rows without extras')
    begin(rows, 'native-client-observation', source, binary)
    start, initial, final, terminal = rows[0], rows[1], rows[-2], rows[-1]
    need(start.get('approvedDefaults') == defaults and start.get('imagePath') == disk['path'] and
         start.get('nativeUID') == UID and start.get('noAudioStreams') is True and
         start.get('defaultSetters') == 0 and start.get('deadlineSeconds') == 120 and
         start.get('observationWindowSeconds') == 2, 'client policy mismatch')
    state = initial['state']
    need(state.get('uid') == UID and state.get('loadedSource') == source and
         state.get('binarySHA256') == binary and state.get('imageMetadata') == disk and
         state.get('loadedSchemaVersion') == 2 and state.get('telemetryEnabled') == 0 and
         state.get('nominalRate') == 48000 and
         [x.get('uid') for x in state.get('defaults', [])] == defaults, 'client loaded/image/default state mismatch')
    objects = {'device': state['device'], 'input': state['inputStream'], 'output': state['outputStream']}
    need(len(set(objects.values())) == 3 and all(type(x) is int and x > 0 for x in objects.values()), 'client objects invalid')
    formats = state.get('formats', [])
    need(len(formats) == 4 and all(x.get('asbd') == FORMAT for x in formats) and
         [(x['stream'], x['selector']) for x in formats] ==
         [(objects[r], SELECTORS[p]) for r in ('input', 'output') for p in ('virtual', 'physical')], 'client format mapping mismatch')
    def snapshot(row, label):
        event(row, 'snapshot')
        need(row.get('label') == label and row.get('state') == state and
             row.get('strictIdle') is True and row.get('pinnedDefaults') is True and
             isinstance(row.get('devices'), list) and len(row['devices']) > 0 and
             all(x.get('running') == 0 for x in row['devices']) and
             isinstance(row.get('processes'), list) and
             all(x.get('input') == 0 and x.get('output') == 0 for x in row['processes']), 'strict snapshot/state mismatch')
    snapshot(initial, 'initial')
    counts = dict(SUPPORTED_NOOP=0, REJECTED=0, ACK_NO_CHANGE_OBSERVED=0)
    names = set(); observed_seconds = 0.0
    for i, desc in enumerate(matrix()):
        before, writable, a, returned, settled, after, result = rows[2 + 7*i:9 + 7*i]
        for row, kind in zip((writable, a, returned, settled, result),
                             ('settable', 'write-intent', 'write-return', 'settle-observation', 'case-result')):
            event(row, kind)
        name = a.get('case'); need(isinstance(name, str) and name not in names, 'duplicate client case')
        names.add(name); snapshot(before, name + '/before'); snapshot(after, name + '/after')
        need(all(x.get('case') == name for x in (writable, returned, settled, result)), 'client case linkage mismatch')
        # NSNumber boxes the Core Audio Boolean as JSON integer 1 on macOS.
        settable = writable.get('settable')
        need(writable.get('osStatus') == 0 and
             (settable is True or (type(settable) is int and settable == 1)) and
             writable.get('object') == a.get('object') and writable.get('selector') == a.get('selector'), 'not writable')
        intent(a, desc, objects, False)
        rc = returned.get('osStatus')
        outcome = ('SUPPORTED_NOOP' if not desc['invalid'] and rc == 0 else
                   'REJECTED' if desc['invalid'] and rc == UNSUPPORTED else
                   'ACK_NO_CHANGE_OBSERVED' if desc['invalid'] and desc['property'] != 'nominal' and rc == 0 else None)
        seconds = settled.get('seconds')
        need(type(seconds) in (int, float) and math.isfinite(seconds) and seconds >= 2 and
             settled.get('listenerNotifications') == 0, 'short observation/notification')
        need(outcome is not None and result.get('outcome') == outcome and result.get('osStatus') == rc and
             result.get('expectedCallbackOSStatus') == (UNSUPPORTED if desc['invalid'] else 0) and
             result.get('unchanged') is True and result.get('listenerNotifications') == 0 and
             result.get('observationSeconds') == seconds and result.get('componentObservationPass') is True,
             'client status/state/outcome failure')
        counts[outcome] += 1; observed_seconds += seconds
    snapshot(final, 'final'); event(terminal, 'terminal')
    need(terminal.get('status') == 'PASS_CLIENT_STATE_OBSERVATION' and terminal.get('casesPassed') == 28 and
         terminal.get('writesAttempted') == 28 and terminal.get('negativeCases') == 23 and
         terminal.get('supportedNoopControls') == 5 and terminal.get('nativeN05Credit') == 0 and
         terminal.get('listenerCleanupFailed') is False and
         type(terminal.get('elapsedSeconds')) in (int, float) and
         observed_seconds <= terminal['elapsedSeconds'] < 120, 'client terminal failure')
    need(counts['SUPPORTED_NOOP'] == 5 and counts['REJECTED'] >= 3 and
         counts['REJECTED'] + counts['ACK_NO_CHANGE_OBSERVED'] == 23, 'client outcome accounting failure')
    return counts


def evaluate(abi, client, source, binary, defaults):
    exact_sha(source); exact_sha(binary)
    need(len(defaults) == 3 and all(isinstance(x, str) and x for x in defaults), 'three approved default UIDs required')
    disk = abi_component(abi, source, binary)
    counts = client_component(client, source, binary, disk, defaults)
    return dict(schemaVersion=1, status='PASS_N05_SETTER_COMPONENTS_ONLY',
                sourceManifestSHA256=source, binarySHA256=binary, image=disk,
                matrix=matrix(), matrixCases=28, unsupportedCallbackCases=23, supportedNoopControls=5,
                pluginABI='EXACT_UNSUPPORTED_ERROR_AND_UNCHANGED_STATE', clientOutcomes=counts,
                clientClaim='ACK_NO_CHANGE_OBSERVED is not REJECTED',
                conversion='NOT_EVALUATED', overallN05='NOT_CLAIMED', nativeN05Credit=0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('abi', 'client', 'source-manifest-sha256', 'binary-sha256',
                   'default-input-uid', 'default-output-uid', 'default-system-output-uid', 'output'):
        parser.add_argument('--' + option, required=True)
    args = parser.parse_args()
    abi, abi_sha = read_rows(args.abi); client, client_sha = read_rows(args.client)
    result = evaluate(abi, client, args.source_manifest_sha256, args.binary_sha256,
                      [args.default_input_uid, args.default_output_uid, args.default_system_output_uid])
    result['rawEvidence'] = dict(abiSHA256=abi_sha, clientSHA256=client_sha)
    with open(args.output, 'x', encoding='utf-8') as output:
        json.dump(result, output, sort_keys=True, indent=2, allow_nan=False); output.write('\n')
    print(result['status'])


if __name__ == '__main__':
    main()
