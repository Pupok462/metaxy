#!/usr/bin/env python3
"""Offline adverse evidence controls. Synthetic fixtures never prove native behavior."""
import copy
import importlib.util
import json
import pathlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('n05_report', pathlib.Path(__file__).with_name('n05_report.py'))
report = importlib.util.module_from_spec(spec); spec.loader.exec_module(report)
SOURCE, BINARY = 'a' * 64, 'b' * 64
DEFAULTS = ['approved-input', 'approved-output', 'approved-system-output']


def fixtures():
    disk = dict(path='/Library/Audio/Plug-Ins/HAL/BetweenNative.driver/Contents/MacOS/BetweenNative',
                sha256=BINARY, uid=0, mode=0o100755, inode=123, device=1, size=4096,
                mtimeSeconds=1, mtimeNanoseconds=2)
    def start(component):
        return dict(event='start', schemaVersion=2, component=component, euid=501,
                    expectedSource=SOURCE, expectedBinary=BINARY)
    def formats(key, ids):
        return [{key: ids[role], 'selector': report.SELECTORS[prop], 'asbd': dict(report.FORMAT)}
                for role in ('input', 'output') for prop in ('virtual', 'physical')]
    local = dict(device=2, input=3, output=4)
    native = dict(device=100, input=101, output=102)
    state = dict(uid=report.UID, nominalRate=48000, sourceManifestSHA256=SOURCE,
                 schemaVersion=2, telemetryEnabled=0, callbacks=0, running=0,
                 formats=formats('object', local))
    abi = [dict(start('plugin-local-abi'), imageBefore=disk, systemAudioObjectCalls=0,
                ioClients=0, ioStartCalls=0), dict(event='baseline', state=state, objects=local,
                factory='BetweenNativeFactory', interfaceQueryPassed=True)]
    nstate = dict(device=native['device'], inputStream=native['input'], outputStream=native['output'],
                  uid=report.UID, loadedSource=SOURCE, binarySHA256=BINARY, imageMetadata=disk,
                  loadedSchemaVersion=2, telemetryEnabled=0, nominalRate=48000,
                  defaults=[dict(uid=x) for x in DEFAULTS], formats=formats('stream', native))
    def snapshot(label):
        return dict(event='snapshot', label=label, state=nstate, strictIdle=True, pinnedDefaults=True,
                    devices=[dict(id=100, uid=report.UID, running=0)],
                    processes=[dict(pid=123, input=0, output=0)])
    client = [dict(start('native-client-observation'), approvedDefaults=DEFAULTS,
                   imagePath=disk['path'], nativeUID=report.UID, noAudioStreams=True,
                   defaultSetters=0, deadlineSeconds=120, observationWindowSeconds=2), snapshot('initial')]
    for i, desc in enumerate(report.matrix()):
        expected = report.UNSUPPORTED if desc['invalid'] else 0
        name = 'case-' + str(i)
        def intent(abi):
            return dict(event='setter-intent' if abi else 'write-intent',
                        **({'name': name, 'invalid': desc['invalid'], 'requestedBytes': desc['bytes']}
                           if abi else {'case': name, 'expectRejection': desc['invalid'], 'bytes': desc['bytes']}),
                        object=(local if abi else native)[desc['role']], selector=report.SELECTORS[desc['property']],
                        scope=report.GLOBAL, element=0, requested=desc['requested'], descriptor=desc)
        abi += [intent(True), dict(event='setter-return', name=name, osStatus=expected, expectedOSStatus=expected),
                dict(event='case-result', name=name, osStatus=expected, expectedOSStatus=expected,
                     invalid=desc['invalid'], unchanged=True, state=state, **{'pass': True})]
        rc = expected if desc['property'] == 'nominal' else 0
        outcome = 'SUPPORTED_NOOP' if not desc['invalid'] else 'REJECTED' if rc else 'ACK_NO_CHANGE_OBSERVED'
        client += [snapshot(name+'/before'), dict(event='settable', case=name, object=native[desc['role']],
                    selector=report.SELECTORS[desc['property']], osStatus=0, settable=True), intent(False),
                   dict(event='write-return', case=name, osStatus=rc),
                   dict(event='settle-observation', case=name, listenerNotifications=0, seconds=2.01),
                   snapshot(name+'/after'), dict(event='case-result', case=name, osStatus=rc,
                    expectedCallbackOSStatus=expected, outcome=outcome, unchanged=True,
                    listenerNotifications=0, observationSeconds=2.01, componentObservationPass=True)]
    abi += [dict(event='terminal', status='PASS_PLUGIN_LOCAL_ABI_ONLY', casesPassed=28,
                 settersAttempted=28, invalidCases=23, supportedNoopControls=5, hostCallbacks=0,
                 nativeN05Credit=0, imageAfter=disk)]
    client += [snapshot('final'), dict(event='terminal', status='PASS_CLIENT_STATE_OBSERVATION',
                casesPassed=28, writesAttempted=28, negativeCases=23, supportedNoopControls=5,
                nativeN05Credit=0, listenerCleanupFailed=False, elapsedSeconds=60)]
    return copy.deepcopy(abi), copy.deepcopy(client)


class N05EvidenceTests(unittest.TestCase):
    def check(self, abi, client):
        return report.evaluate(abi, client, SOURCE, BINARY, DEFAULTS)

    def refused(self, change):
        a, c = fixtures(); change(a, c)
        with self.assertRaises((ValueError, KeyError, TypeError)):
            self.check(a, c)

    def test_valid_ack_remains_ack_and_conversion_separate(self):
        r = self.check(*fixtures())
        self.assertEqual(r['clientOutcomes'], dict(SUPPORTED_NOOP=5, REJECTED=3, ACK_NO_CHANGE_OBSERVED=20))
        self.assertEqual(r['conversion'], 'NOT_EVALUATED'); self.assertEqual(r['overallN05'], 'NOT_CLAIMED')

    def test_settable_boolean_and_nsnumber_integer_one_accepted(self):
        for value in (True, 1):
            with self.subTest(value=value, type=type(value).__name__):
                a, c = fixtures()
                for row in c:
                    if row['event'] == 'settable':
                        row['settable'] = value
                r = self.check(a, json.loads(json.dumps(c)))
                self.assertEqual(r['status'], 'PASS_N05_SETTER_COMPONENTS_ONLY')
                self.assertEqual(r['nativeN05Credit'], 0)

    def test_settable_other_json_values_and_missing_refused(self):
        for value in (False, 0, 2, -1, 1.0, '1', None):
            with self.subTest(value=value, type=type(value).__name__):
                self.refused(lambda a, c: c[3].update(settable=value))
        self.refused(lambda a, c: c[3].pop('settable'))

    def test_callback_noerr_refused(self):
        self.refused(lambda a,c: a[6].update(osStatus=0))

    def test_ack_relabelled_rejected_refused(self):
        self.refused(lambda a,c: c[43].update(outcome='REJECTED'))

    def test_source_and_binary_mismatch(self):
        for key in ('expectedSource', 'expectedBinary'):
            self.refused(lambda a,c: c[0].update({key:'c'*64}))

    def test_missing_extra_and_duplicate_cases(self):
        self.refused(lambda a,c: a.pop(4))
        self.refused(lambda a,c: c.insert(5, dict(event='ignored-extra')))
        self.refused(lambda a,c: a[5].update(name=a[2]['name']))

    def test_partial_or_wrong_matrix(self):
        self.refused(lambda a,c: c[4]['descriptor'].update(requested=44100))
        self.refused(lambda a,c: c[4].update(scope=0))

    def test_short_observation_notifications_and_state_drift(self):
        self.refused(lambda a,c: c[6].update(seconds=1.99))
        self.refused(lambda a,c: c[6].update(listenerNotifications=1))
        self.refused(lambda a,c: c[7].update(state={}))

    def test_nominal_ack_unexpected_status_refused(self):
        self.refused(lambda a,c: c[12].update(osStatus=0))
        self.refused(lambda a,c: c[5].update(osStatus=123))

    def test_terminal_cleanup_deadline_failures(self):
        for patch in ({'status':'FAIL'}, {'listenerCleanupFailed':True}, {'elapsedSeconds':121}, {'elapsedSeconds':55}):
            self.refused(lambda a,c: c[-1].update(patch))

    def test_idle_default_and_disk_drift(self):
        self.refused(lambda a,c: c[7].update(strictIdle=False))
        self.refused(lambda a,c: c[0].update(approvedDefaults=['auto']*3))
        self.refused(lambda a,c: a[-1].update(imageAfter={}))

    def test_strict_jsonl_and_regular_file(self):
        with tempfile.TemporaryDirectory() as temp:
            p = pathlib.Path(temp)/'raw.jsonl'
            p.write_bytes(b'{"event":"one","event":"two"}\n')
            with self.assertRaises(ValueError): report.read_rows(p)
            p.write_bytes(b'{"x":NaN}\n')
            with self.assertRaises(ValueError): report.read_rows(p)
            p.write_bytes(b'{}')
            with self.assertRaises(ValueError): report.read_rows(p)
            q=pathlib.Path(temp)/'link';q.symlink_to(p)
            with self.assertRaises(OSError): report.read_rows(q)
            p.write_text(json.dumps(fixtures()[0][0])+'\n')
            self.assertEqual(len(report.read_rows(p)[0]),1)

    def test_post_return_window_cannot_be_consumed_by_delayed_setter(self):
        # Source boundary: even a setter stalled >2s must start a fresh 2s clock.
        source=pathlib.Path(__file__).with_name('NativeFormatRejection.mm').read_text()
        body=source[source.index('static void one('):source.index('static bool exactSHA256')]
        self.assertEqual(body.count('auto settleStart='),1)
        self.assertLess(body.index('AudioObjectSetPropertyData('),body.index('@"write-return"'))
        self.assertLess(body.index('@"write-return"'),body.index('auto settleStart='))
        self.assertLess(body.index('auto settleStart='),body.index('while('))
        self.assertLess(body.index('while('),body.index('listener.remove()'))
        for setter_seconds in (0.001,3.0,30.0):
            returned=10.0+setter_seconds
            self.assertEqual((returned+2.0)-returned,2.0)
            self.assertLess((returned+1.0)-returned,2.0)


if __name__ == '__main__':
    unittest.main(verbosity=2)
