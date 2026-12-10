"""Pure controls: no Core Audio, subprocess launch, compile or system mutation."""
import copy,unittest
from matched_cpu import METHOD,compare,guard_proof,bounds,parse_counter

def guard(idle,pid,n=120,self_lists=0):
    rows=[dict(event='start',pid=pid,uid='native',guardOnly=idle,periodSeconds=1)]
    for i in range(n):
        due=float(i if idle else i+1)
        rows.append(dict(event='tick',index=i,due=due,begin=due+.001,end=due+.01,hostBegin=due+9.001,hostEnd=due+9.01,accepted=True,timingOK=True,logicalQueries=12,halCalls=13+self_lists,selfCount=1,selfDeviceLists=self_lists,foreign=[[42,0]]))
        if idle and i==0:rows.append(dict(event='ready'))
    rows.append(dict(event='end',count=n,time=float(n)+(8.1 if idle else 9.1),accepted=True));return rows

def samples(delta):
    return [dict(cpuReadBegin=t,cpuReadEnd=t+.01,monotonicSeconds=t+.005,cpuCounterQuantumSeconds=.01,cpuSeconds=c,coreaudiod={'cpuSeconds':c,'startIdentity':'birth1'},driverHelper={'cpuSeconds':0,'startIdentity':'birth2'}) for t,c in ((10.,10.),(130.02,10.+delta))]

def fixture():
    common=dict(cpuMethod=METHOD,uid='native',hostPID=5,driverHelperPID=6,binarySha256='a',observerInputs={'x':'a'},defaultsExpected={'input':'x'},latencyBinarySha256='b',requestedSeconds=120)
    a=dict(common,kind='latency',activeSignalSeconds=120.)
    b=dict(common,kind='baseline',baselineHandshake=dict(readyObserved=9.02,endRequested=131.,endObserved=132.2,childAliveBeforeEnd=True,exitCode=0))
    return [samples(4),samples(2),guard(False,100,120,2),guard(True,101,123,0),a,b,{'clientPID':100},{'clientPID':101}]

class MatchedCPU(unittest.TestCase):
    def changed(self,fn):
        x=fixture();fn(x)
        with self.assertRaises((ValueError,KeyError,TypeError)):compare(*x)
    def test_active_shifted_outside_cpu(self):
        def change(x):
            for r in x[2]:
                if r['event']=='tick':r['hostBegin']+=200;r['hostEnd']+=200
            x[2][-1]['time']+=200
        self.changed(change)
    def test_raw_guard_end_before_cpu(self):self.changed(lambda x:x[3][-1].update(time=120.))
    def test_guard_trailing_gap(self):self.changed(lambda x:x[3][-1].update(time=139.))
    def test_shifted_host_clock(self):
        def change(x):
            for r in x[3]:
                if r['event']=='tick':r['hostBegin']-=20;r['hostEnd']-=20
            x[3][-1]['time']-=20
        self.changed(change)
    def test_counter_actual_format(self):
        r=parse_counter('  1:02.34 123 Fri Dec  5 11:22:33 2026\n');self.assertEqual(r['cpuSeconds'],62.34);self.assertEqual(r['rssBytes'],123*1024)
    def test_counter_unknown_precision(self):
        with self.assertRaises(ValueError):parse_counter(' 1:02 123 Fri Dec 5 11:22:33 2026')
    def test_pid_reuse(self):self.changed(lambda x:x[0][-1]['coreaudiod'].update(startIdentity='new'))
    def test_positive_conservative(self):
        r=compare(*fixture());self.assertAlmostEqual(r['upperActivePercent'],4.04/120*100);self.assertAlmostEqual(r['lowerIdlePercent'],1.96/120.03*100);self.assertEqual(r['thresholdPercentOneCore'],2);self.assertEqual(r['activeOnlySelfDataQueriesPerTick'],2)
    def test_no_fixed_offset(self):
        x=fixture();x[0]=samples(8);self.assertGreater(compare(*x)['additionalUpperPercent'],2)
    def test_idle_lower_clamps_zero(self):self.assertEqual(bounds(samples(.01))['lowerIdlePercent'],0)
    def test_missing_ready(self):self.changed(lambda x:x[3].pop(2))
    def test_missing_end(self):self.changed(lambda x:x[3].pop())
    def test_failed_end(self):self.changed(lambda x:x[3][-1].update(accepted=False))
    def test_dead_before_end(self):self.changed(lambda x:x[5]['baselineHandshake'].update(childAliveBeforeEnd=False))
    def test_failed_exit(self):self.changed(lambda x:x[5]['baselineHandshake'].update(exitCode=1))
    def test_initial_before_ready(self):self.changed(lambda x:x[5]['baselineHandshake'].update(readyObserved=11))
    def test_final_after_stop(self):self.changed(lambda x:x[5]['baselineHandshake'].update(endRequested=129))
    def test_short_interval(self):self.changed(lambda x:x[1][-1].update(cpuReadBegin=129.))
    def test_tick_missing(self):self.changed(lambda x:x[3].pop(10))
    def test_tick_late(self):self.changed(lambda x:x[3][5].update(end=1000))
    def test_tick_burst(self):self.changed(lambda x:x[3][5].update(due=0))
    def test_tick_rejected_read_failure(self):self.changed(lambda x:x[3][5].update(accepted=False))
    def test_foreign_changed(self):self.changed(lambda x:x[3][5].update(foreign=[[43,0]]))
    def test_foreign_changed_between_phases(self):
        def change(x):
            for r in x[3]:
                if r['event']=='tick':r['foreign']=[[43,0]]
        self.changed(change)
    def test_baseline_extra(self):
        def change(x):x[2]=guard(False,100,120,0);x[3]=guard(True,101,123,2)
        self.changed(change)
    def test_workload_count_forged(self):self.changed(lambda x:x[3][5].update(halCalls=1))
    def test_census_missing_self(self):self.changed(lambda x:x[3][5].update(selfCount=0))
    def test_self_pid_not_normalized(self):self.changed(lambda x:x[3][0].update(pid=100))
    def test_method_old(self):self.changed(lambda x:x[4].update(cpuMethod='old'))
    def test_host_changed(self):self.changed(lambda x:x[5].update(hostPID=77))
    def test_binary_changed(self):self.changed(lambda x:x[5].update(latencyBinarySha256='c'))
    def test_default_changed(self):self.changed(lambda x:x[5].update(defaultsExpected={'input':'other'}))
    def test_observer_changed(self):self.changed(lambda x:x[5].update(observerInputs={'x':'b'}))
    def test_counter_precision_unknown(self):self.changed(lambda x:x[1][0].update(cpuCounterQuantumSeconds=1))
    def test_counter_not_quantized(self):self.changed(lambda x:x[1][0]['coreaudiod'].update(cpuSeconds=10.001))
    def test_nonfinite(self):self.changed(lambda x:x[3][5].update(end=float('nan')))
    def test_active_interval_invalid(self):self.changed(lambda x:x[4].update(activeSignalSeconds=999))
    def test_baseline_still_120_required(self):self.changed(lambda x:x[5].update(requestedSeconds=119))
    def test_guard_only_no_audio_source_branch(self):
        from pathlib import Path
        s=(Path(__file__).parent/'NativeLatencyTimedGuard.cpp').read_text();a=s.index('if(guardOnly){const bool ok=');b=s.index('    LegacyControls controls;',a)
        self.assertIn('return ok&&',s[a:b]);self.assertNotIn('AudioDevice',s[a:b]);self.assertNotIn('State state',s[:a])
        h=(Path(__file__).parent/'MatchedGuard.hpp').read_text().split('inline bool guardOnly(',1)[1]
        for bad in ('AudioDeviceStart','AudioDeviceCreateIOProcID','AudioObjectSetPropertyData','LegacyControls','Client '):self.assertNotIn(bad,h.replace('// Reached before any LegacyControls, State, Client, setter or IOProc construction.',''))

if __name__=='__main__':unittest.main()
