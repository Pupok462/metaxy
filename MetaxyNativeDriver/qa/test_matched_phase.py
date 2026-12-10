"""Exercise actual phase orchestration with all system/audio calls mocked."""
import contextlib,io,json,plistlib,tempfile,types,unittest
from pathlib import Path
from unittest.mock import patch
import run_acceptance as A

class Clock:
    def __init__(self):self.t=0.
    def now(self):return self.t
    def sleep(self,n):self.t+=n
class Pipe:
    def __init__(self,owner,events):self.owner=owner;self.events=events
    def write(self,v):self.events.append(('end-send',self.owner.clock.t));self.owner.returncode=0
    def flush(self):pass
    def close(self):pass
class Child:
    def __init__(self,clock,events,dead=False):self.clock=clock;self.returncode=None;self.pid=123;self.dead=dead;self.events=events;self.stdin=Pipe(self,events)
    def poll(self):
        if self.dead and self.clock.t>=10:self.returncode=1
        return self.returncode
    def wait(self,timeout):return self.returncode

class PhaseHandshake(unittest.TestCase):
    def run_phase(self,dead=False,ready_fail=False,proof_fail=False):
        clock=Clock();events=[];children=[];original=Path.read_bytes
        def bytes_(p):
            if str(p).endswith('BlackHole2ch.driver/Contents/Info.plist'):return plistlib.dumps({'CFBundleExecutable':'BlackHole2ch'})
            return original(p)
        def sample(h,d):
            clock.t+=.01;events.append(('sample',clock.t));return dict(monotonicSeconds=clock.t,cpuReadBegin=clock.t,cpuReadEnd=clock.t,cpuCounterQuantumSeconds=.01,cpuSeconds=clock.t/100,rssBytes=2,coreaudiod={'cpuSeconds':clock.t/100,'rssBytes':1},driverHelper={'cpuSeconds':0,'rssBytes':1})
        def popen(cmd,**kw):
            c=Child(clock,events,dead=dead and not children);children.append(c)
            if len(children)==1:
                self.assertIn('--guard-only',cmd);self.assertNotIn('--normalize-legacy-controls',cmd);self.assertEqual(kw['stdin'],A.subprocess.PIPE)
                out=Path(cmd[cmd.index('--json')+1]);out.write_text('{"status":"PASS"}');(out.parent/'guard.jsonl').write_text('{}\n')
            return c
        def ready(child,path):
            events.append(('ready',clock.t))
            if ready_fail:raise ValueError('readiness failed')
            return clock.t
        def proof(*args):
            events.append(('proof',clock.t))
            if proof_fail:raise ValueError('missing tick')
            return {}
        with tempfile.TemporaryDirectory(prefix='metaxy-native-phase-') as temp,contextlib.ExitStack() as stack:
            for name,value in dict(wait_clean=lambda *a:1,verify_frozen_inputs=lambda:{'source':'f'},helper=lambda *a:6,sha=lambda p:'hash',telemetry=lambda *a:{'sourceManifestSha256':'source','enabled':0},sample_cpu=sample,inventory_check=lambda *a,**kw:events.append(('inventory',clock.t)),terminate_owned=lambda *a:False,wait_ready=ready,guard_proof=proof).items():stack.enter_context(patch.object(A,name,value))
            for name,value in dict(SOURCE='source',BINARY='hash',LATENCY=Path('/mock/latency'),METRICS=Path('/mock/metrics'),BENCH_PATH=Path('/mock/bench'),bench=types.SimpleNamespace(host_pid=lambda:5),stopping=False).items():stack.enter_context(patch.object(A,name,value))
            stack.enter_context(patch.object(A.time,'monotonic',clock.now));stack.enter_context(patch.object(A.time,'sleep',clock.sleep));stack.enter_context(patch.object(A.subprocess,'Popen',popen));stack.enter_context(patch.object(Path,'read_bytes',bytes_));stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            result=A.phase(Path(temp)/'run',types.SimpleNamespace(binary=Path('/mock/inventory'),expected_defaults={'defaultInputUID':'x'}),'baseline',duration=120)
        return result,events
    def test_actual_phase_endpoint_handshake_order(self):
        r,e=self.run_phase();self.assertEqual(r['status'],'PASS');names=[x[0] for x in e];self.assertLess(names.index('ready'),names.index('sample'));self.assertLess(max(i for i,n in enumerate(names) if n=='sample'),names.index('end-send'));self.assertLess(names.index('end-send'),names.index('proof'));self.assertGreaterEqual(r['measuredSeconds'],120)
    def test_dead_guard_no_pass(self):r,e=self.run_phase(dead=True);self.assertEqual(r['status'],'FAIL');self.assertNotIn('end-send',[x[0] for x in e])
    def test_missing_ready_no_endpoints(self):r,e=self.run_phase(ready_fail=True);self.assertEqual(r['status'],'FAIL');self.assertNotIn('sample',[x[0] for x in e])
    def test_invalid_end_evidence_no_pass(self):r,e=self.run_phase(proof_fail=True);self.assertEqual(r['status'],'FAIL')

if __name__=='__main__':unittest.main()
