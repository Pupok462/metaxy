#!/usr/bin/env python3
"""Isolated N08/N09 orchestration. Default is a nonexecuting plan.

Only an explicit --execute --authorize-synthetic starts clients. No install,
restart, defaults change, or unrelated process termination is implemented.
Every attempt gets its own immutable output; interrupted evidence is retained.
"""
import argparse,datetime,hashlib,importlib.util,json,os,plistlib,signal,subprocess,sys,time,traceback,selectors
from pathlib import Path
from coverage_accounting import endpoint_cpu
from evaluate import n09_activity
from matched_cpu import METHOD,COUNTER_QUANTUM,wait_ready,read_rows,guard_proof,compare,sample_cpu,require_clock
sys.dont_write_bytecode=True
HERE=Path(__file__).resolve().parent
NATIVE_UID='audio.between.virtual-microphone.native.v1'
LEGACY_UID='BlackHole2ch_UID'
SOURCE=TREE=BINARY=PKG=None
SOURCE_TREE=SOURCE_MANIFEST=PACKAGE=NATIVE_BUNDLE=None
BENCH_PATH=BUILD_PATH=METRICS=SUITE=LATENCY=None
QA_INPUTS=None
CONFIG_PATH=None
bench=builder=None
DEFAULT_KEYS=('defaultInputUID','defaultOutputUID','defaultSystemOutputUID')

class DefaultRouteChanged(RuntimeError):
    """An attempt invariant changed; waiting cannot make this attempt clean."""

def default_routes(snapshot,expected=None):
    if snapshot.get('defaultsComplete') is not True:raise RuntimeError('Incomplete default-device visibility')
    routes={key:snapshot.get(key) for key in DEFAULT_KEYS}
    if not all(isinstance(value,str) and value for value in routes.values()):raise RuntimeError('Missing default-device UID')
    if expected is not None and routes!=expected:raise DefaultRouteChanged('Default audio routes changed: '+json.dumps({'expected':expected,'observed':routes},sort_keys=True))
    return routes

def configure(config_path=None):
    global SOURCE,TREE,BINARY,PKG,SOURCE_TREE,SOURCE_MANIFEST,PACKAGE,NATIVE_BUNDLE,BENCH_PATH,BUILD_PATH,METRICS,SUITE,LATENCY,QA_INPUTS,CONFIG_PATH,bench,builder
    if config_path is None:raise ValueError('Explicit reviewed config required; no historical fallback')
    if config_path:
        CONFIG_PATH=config_path.resolve();config=json.loads(CONFIG_PATH.read_text());base=CONFIG_PATH.parent
        require_clock()
        if config.get('cpuMethod')!=METHOD:raise ValueError('Explicit matched CPU method required')
        def path(key):
            value=Path(config[key]);return value if value.is_absolute() else base/value
        SOURCE_TREE=path('sourceTree');SOURCE_MANIFEST=path('sourceManifest');PACKAGE=path('package');NATIVE_BUNDLE=path('nativeBundle');BENCH_PATH=path('nativeBench');BUILD_PATH=path('buildModule');METRICS=path('metrics');SUITE=path('suite');LATENCY=path('latency')
        if not config.get('qaInputs'):raise ValueError('Nonempty pinned qaInputs required')
        expected=config['expected'];SOURCE=expected['sourceManifestSha256'];BINARY=expected['binarySha256'];TREE=expected['bundleTreeSha256'];PKG=expected['packageSha256']
        QA_INPUTS=[{'path':str(base/item['path']) if not Path(item['path']).is_absolute() else item['path'],'sha256':item['sha256']} for item in config['qaInputs']]
    for name,path_ in [('canonical_bench',BENCH_PATH),('canonical_build',BUILD_PATH)]:
        spec=importlib.util.spec_from_file_location(name,path_);module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        if name=='canonical_bench':bench=module
        else:builder=module

stopping=False
attempt_output=None
def interrupt(signum,frame):
    global stopping
    stopping=True
signal.signal(signal.SIGTERM,interrupt);signal.signal(signal.SIGINT,interrupt)

def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def write(p,value):p.write_text(json.dumps(value,indent=2,sort_keys=True)+'\n')
def utc():return datetime.datetime.now(datetime.timezone.utc).isoformat()
def helper(bundle):
    expected='Core Audio Driver ('+bundle+'.driver)'
    lines=subprocess.check_output(['ps','-axo','pid=,comm='],text=True).splitlines()
    rows=[int(s.strip().split(None,1)[0]) for s in lines if len(s.strip().split(None,1))==2 and s.strip().split(None,1)[1]==expected]
    if len(rows)!=1:raise RuntimeError('Exact helper not unique: '+expected)
    return rows[0]

def verify_frozen_inputs():
    qa_identity={}
    if QA_INPUTS is not None:
        for item in QA_INPUTS:
            if sha(item['path'])!=item['sha256']:raise RuntimeError('Frozen staged QA input changed: '+item['path'])
        qa_identity={'qaSuiteBinarySha256':sha(SUITE),'qaLatencyBinarySha256':sha(LATENCY)}
    else:raise RuntimeError('Explicit pinned configuration required')
    manifest=SOURCE_MANIFEST
    if sha(manifest)!=SOURCE:raise RuntimeError('Source manifest mismatch')
    if builder.ROOT.resolve()!=SOURCE_TREE.resolve() or builder.sources()!=json.loads(manifest.read_text()):raise RuntimeError('Exact driver source inventory/provenance drift')
    if sha(NATIVE_BUNDLE/'Contents/MacOS/BetweenNative')!=BINARY or builder.tree(NATIVE_BUNDLE)['sha256']!=TREE:raise RuntimeError('Installed driver identity mismatch')
    if sha(PACKAGE)!=PKG:raise RuntimeError('Retained package changed')
    subprocess.run(['/usr/bin/codesign','--verify','--strict',str(NATIVE_BUNDLE)],check=True,capture_output=True)
    return {'sourceManifestSha256':SOURCE,'binarySha256':BINARY,'bundleTreeSha256':TREE,'packageSha256':PKG,**qa_identity}

def telemetry(mode,out):
    cmd=[str(METRICS),'--mode',mode,'--uid',NATIVE_UID,'--authorize-synthetic']
    if mode=='dump':cmd+=['--plist',str(out)]
    else:cmd+=['--require-idle']
    r=subprocess.run(cmd,capture_output=True,text=True,timeout=40)
    if mode!='dump':out.write_text(r.stdout+r.stderr)
    if r.returncode:raise RuntimeError('Telemetry '+mode+' failed: '+r.stdout+r.stderr)
    return plistlib.loads(out.read_bytes()) if mode=='dump' else None

class PersistentInventory:
    """One read-only HAL process for the entire attempt, including idle guard."""
    def __init__(self,binary,out):
        self.binary=Path(binary).resolve();self.sequence=0;self.out=out;self.expected_defaults=None;self.log=(out/'inventory-watch.log').open('w')
        self.proc=subprocess.Popen([str(self.binary),'--watch-stdin'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=self.log,text=True,bufsize=1)
        self.selector=selectors.DefaultSelector();self.selector.register(self.proc.stdout,selectors.EVENT_READ)
        write(out/'INVENTORY-PROCESS.json',{'pid':self.proc.pid,'binary':str(self.binary),'sha256':sha(self.binary),'readOnly':True,'lifetime':'Before all idle guards through all client teardown; no PID exemptions'})
    def snapshot(self):
        if self.proc.poll() is not None:raise RuntimeError('Persistent inventory exited')
        self.sequence+=1;self.proc.stdin.write(str(self.sequence)+'\n');self.proc.stdin.flush()
        if not self.selector.select(30):raise RuntimeError('Persistent inventory response timeout')
        line=self.proc.stdout.readline();snap=json.loads(line)
        if snap.get('observerPID')!=self.proc.pid or snap.get('sequence')!=self.sequence:raise RuntimeError('Persistent inventory response identity mismatch')
        return snap
    def close(self):
        try:
            if self.proc.stdin:self.proc.stdin.close()
            try:self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:terminate_owned(self.proc,5)
        finally:self.selector.close();self.log.close()

def inventory_check(tool,out,count,uid,pid=None,prefix='activity',n09_samples=None):
    snap=tool.snapshot()
    write(out/(prefix+'-%05d.json'%count),snap)
    routes=default_routes(snap,tool.expected_defaults)
    if tool.expected_defaults is None:
        tool.expected_defaults=routes
        write(tool.out/'DEFAULTS-EXPECTED.json',routes)
    if n09_samples is not None:
        if uid!=NATIVE_UID:raise RuntimeError('N09 selected UID differs')
        foreign=n09_activity(snap,pid,tool.expected_defaults)
        path=prefix+'-%05d.json'%count
        n09_samples.append({'path':path,'sha256':sha(out/path),'ownedPID':pid,'foreignOutputPIDs':foreign,'UTC':utc()})
        return snap
    previous=bench.UID
    try:bench.UID=uid;bench.isolated_activity(snap,pid)
    finally:bench.UID=previous
    return snap

def wait_clean(tool,out,uid,seconds,limit):
    began=stable=time.monotonic();n=0;last=None
    while time.monotonic()-began<limit:
        if stopping:raise RuntimeError('Interrupted while waiting for clean stand')
        try:
            inventory_check(tool,out,n,uid)
            if time.monotonic()-stable>=seconds:return n+1
        except DefaultRouteChanged:raise
        except Exception as e:
            stable=time.monotonic()
            if str(e)!=last:print(json.dumps({'waitingForCleanStand':str(e),'UTC':utc()}),flush=True);last=str(e)
        n+=1;time.sleep(5)
    raise RuntimeError('Clean uninterrupted preflight not obtained before wait limit')

def terminate_owned(proc,grace=45):
    if proc is None:return False
    if proc.poll() is not None:return False
    proc.terminate()
    try:proc.wait(timeout=grace);return False
    except subprocess.TimeoutExpired:proc.kill();proc.wait();return True

def phase(out,inventory_tool,kind,bus='native',duration=120,quantum=256,readers=1,writers=1,baseline=None,stress=False,clean_seconds=30,wait_limit=21600,allow_n09_builtin_output=False):
    if clean_seconds<30:raise RuntimeError('At least30s strict idle required')
    if allow_n09_builtin_output and (kind,bus,duration,quantum,readers,writers,stress)!=('soak','native',28800,256,4,1,False):raise RuntimeError('Only exact N09 case permits independent built-in output')
    n09_samples=[] if allow_n09_builtin_output else None
    out.mkdir(parents=True,exist_ok=False)
    uid=NATIVE_UID if bus=='native' else LEGACY_UID
    counts=wait_clean(inventory_tool,out,uid,clean_seconds,wait_limit)
    n09_start_index=counts
    frozen=verify_frozen_inputs();host=bench.host_pid();driver=helper('BetweenNative' if bus=='native' else 'BlackHole2ch')
    legacy_bundle=Path('/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver')
    legacy_name=plistlib.loads((legacy_bundle/'Contents/Info.plist').read_bytes())['CFBundleExecutable']
    if Path(legacy_name).name!=legacy_name:raise RuntimeError('Invalid legacy executable name')
    legacy_binary=legacy_bundle/'Contents/MacOS'/legacy_name
    legacy_sha=sha(legacy_binary)
    loaded=telemetry('dump',out/'loaded-before.plist')
    if loaded.get('sourceManifestSha256')!=SOURCE:raise RuntimeError('Loaded source not frozen source')
    if loaded.get('enabled')!=0:raise RuntimeError('Telemetry must be disabled before baseline or phase setup')
    observer_inputs={str(Path(__file__).resolve()):sha(__file__),str(inventory_tool.binary):sha(inventory_tool.binary),str(METRICS.resolve()):sha(METRICS),str(BENCH_PATH.resolve()):sha(BENCH_PATH)}
    base=json.loads(baseline.read_text()) if baseline else None
    if base and any((base.get('status')!='PASS',base.get('kind')!='baseline',base.get('hostPID')!=host,base.get('driverHelperPID')!=driver,base.get('uid')!=uid,base.get('binarySha256')!= (BINARY if bus=='native' else legacy_sha))):raise RuntimeError('Baseline does not match successful isolated same-host/bus measurement')
    handshake={};guard_path=out/'guard.jsonl'
    child=awake=None;workers=[];failure=None;forced=False;samples=[];exitcode=0;telemetry_on=False;sample_stream=None;command=None;started=utc();began=time.monotonic()
    try:
        if kind!='baseline' and bus=='native':
            telemetry_on=True
            telemetry('enable',out/'telemetry-enable.log')
        if stress:
            cores=int(subprocess.check_output(['/usr/sbin/sysctl','-n','hw.logicalcpu'],text=True))
            for _ in range(cores):workers.append(subprocess.Popen(['/usr/bin/yes'],stdout=subprocess.DEVNULL))
        if kind in ('latency','baseline'):
            command=[str(LATENCY),'--uid',uid,'--json',str(out/'pcm.json'),'--duration',str(duration),'--quantum',str(quantum),'--require-idle','--authorize-synthetic']
            command+=['--guard-log',str(guard_path)]
            if kind=='baseline':command+=['--guard-only']
            if bus=='legacy':command+=['--legacy-baseline']+(['--normalize-legacy-controls'] if kind!='baseline' else [])
        elif kind in ('soak','multi'):
            if bus!='native':raise RuntimeError('Suite only supports exact native UID')
            command=[str(SUITE),'--uid',uid,'--json',str(out/'pcm.json'),'--mode',kind,'--duration',str(duration),'--quantum',str(quantum),'--readers',str(readers),'--writers',str(writers),'--require-idle','--authorize-synthetic']
        sample_stream=(out/'samples.jsonl').open('x')
        def record_sample(role):
            value=sample_cpu(host,driver)
            value.update(sampleIndex=len(samples),sampleRole=role,hostPID=host,driverHelperPID=driver,UTC=utc())
            sample_stream.write(json.dumps(value)+'\n');sample_stream.flush();samples.append(value)
            return value
        if kind!='baseline':record_sample('initial')
        if command:
            with (out/'client.log').open('w') as f:child=subprocess.Popen(command,stdin=subprocess.PIPE if kind=='baseline' else subprocess.DEVNULL,stdout=f,stderr=subprocess.STDOUT)
            awake=subprocess.Popen(['/usr/bin/caffeinate','-i','-w',str(child.pid)])
        if kind=='baseline':
            handshake['readyObserved']=wait_ready(child,guard_path)
            record_sample('initial')
        began=time.monotonic()
        write(out/'PROCESS.json',{'orchestratorPID':os.getpid(),'clientPID':child.pid if child else None,'caffeinatePID':awake.pid if awake else None,'cpuWorkers':[p.pid for p in workers],'hostPID':host,'driverHelperPID':driver,'command':command,'startedUTC':started,'owner':'this exact attempt only'})
        if sample_stream is not None:
            while (time.monotonic()-began<duration if kind=='baseline' else child is not None and child.poll() is None):
                if kind=='baseline' and child.poll() is not None:raise RuntimeError('Baseline guard died')
                if stopping:raise RuntimeError('Owner/orchestrator interruption')
                if time.monotonic()-began>duration+90:raise RuntimeError('Client exceeded requested window+90s teardown allowance')
                if bench.host_pid()!=host or helper('BetweenNative' if bus=='native' else 'BlackHole2ch')!=driver:raise RuntimeError('HAL host/helper changed during measurement')
                inventory_check(inventory_tool,out,counts,uid,child.pid if child else None,n09_samples=n09_samples);counts+=1
                record_sample('periodic')
                time.sleep(min(5,max(0.01,duration-(time.monotonic()-began))) if child is None else 5)
        if child:exitcode=child.returncode
        inventory_check(inventory_tool,out,counts,uid,n09_samples=n09_samples);counts+=1;record_sample('final')
        if kind=='baseline':
            handshake['childAliveBeforeEnd']=child.poll() is None
            if not handshake['childAliveBeforeEnd']:raise RuntimeError('Baseline guard dead before final endpoint')
            handshake['endRequested']=time.monotonic();child.stdin.write(b'E');child.stdin.flush();child.stdin.close()
            exitcode=child.wait(timeout=5);handshake['exitCode']=exitcode;handshake['endObserved']=time.monotonic()
        if kind in ('baseline','latency'):
            guard_proof(read_rows(guard_path),kind=='baseline',child.pid,uid,duration)

    except BaseException as e:failure=str(e) or type(e).__name__
    finally:
        if sample_stream is not None:sample_stream.close()
        forced=terminate_owned(child)
        for p in workers:terminate_owned(p,10)
        terminate_owned(awake,2)
        if child:exitcode=child.returncode
        if telemetry_on:
            try:telemetry('dump',out/'telemetry-final.plist')
            except Exception as e:failure=(failure+'; ' if failure else '')+'telemetry dump: '+str(e)
            try:telemetry('disable',out/'telemetry-disable.log')
            except Exception as e:failure=(failure+'; ' if failure else '')+'telemetry disable: '+str(e)
    elapsed=samples[-1]['monotonicSeconds']-samples[0]['monotonicSeconds'] if len(samples)>1 else 0
    cpu=(samples[-1]['cpuSeconds']-samples[0]['cpuSeconds'])*100/elapsed if elapsed else None
    pcm=json.loads((out/'pcm.json').read_text()) if (out/'pcm.json').exists() else None
    try:
        inventory_check(inventory_tool,out,counts,uid,prefix='postflight-activity',n09_samples=n09_samples);counts+=1
        verify_frozen_inputs()
        if sha(legacy_binary)!=legacy_sha:raise RuntimeError('Legacy binary drift')
        for input_path,input_hash in observer_inputs.items():
            if sha(input_path)!=input_hash:raise RuntimeError('Observer input drift: '+input_path)
        after=telemetry('dump',out/'loaded-after.plist')
        if after.get('sourceManifestSha256')!=SOURCE:raise RuntimeError('Loaded source changed')
        if after.get('enabled')!=0:raise RuntimeError('Telemetry remains enabled')
    except Exception as e:failure=(failure+'; ' if failure else '')+str(e)
    active_seconds=pcm.get('activeSignalSeconds',0) if pcm and kind!='baseline' else None
    active_cpu_upper=(samples[-1]['cpuSeconds']-samples[0]['cpuSeconds'])*100/active_seconds if active_seconds and len(samples)>1 else None
    duration_ok=elapsed>=duration and (kind=='baseline' or (pcm is not None and active_seconds>=duration))
    passed=not failure and not forced and exitcode==0 and duration_ok and (kind=='baseline' or pcm.get('status')=='PASS')
    report={'status':'PASS' if passed else 'FAIL','statusMeaning':'Collection only; separate acceptance evaluates latency/CPU/callback/memory thresholds and complete8h trend.','kind':kind,'uid':uid,'requestedSeconds':duration,'measuredSeconds':elapsed,'durationComplete':duration_ok,'quantum':quantum,'readers':readers,'writers':writers,'stress':stress,'startedUTC':started,'completedUTC':utc(),'hostPID':host,'driverHelperPID':driver,'binarySha256':BINARY if bus=='native' else legacy_sha,'identity':frozen,'observerInputs':observer_inputs,'isolationChecks':counts,'isolationLimit':'Full strict inventory sampled every5s; client strict guard every1s. Activity between checks not directly observable.','wholeHostCPUPercentOfOneCore':cpu,'activeSignalSeconds':active_seconds,'activeWindowWholeHostCPUUpperPercentOneCore':active_cpu_upper,'activeWindowAdditionalWholeHostCPUUpperPercentOneCore':active_cpu_upper-base['wholeHostCPUPercentOfOneCore'] if active_cpu_upper is not None and base else None,'additionalWholeHostCPUPercentOfOneCore':cpu-base['wholeHostCPUPercentOfOneCore'] if cpu is not None and base else None,'cpuAttribution':'Whole coreaudiod plus exact per-driver helper; matching isolated idle baseline, never claimed exclusive driver CPU. Callback histogram is independent driver execution-time evidence.','rssStartBytes':samples[0]['rssBytes'] if samples else None,'rssEndBytes':samples[-1]['rssBytes'] if samples else None,'rssPeakBytes':max(s['rssBytes'] for s in samples) if samples else None,'processSamples':len(samples),'failure':failure,'forcedKill':forced,'exitCode':exitcode,'command':command,'pcmStatus':pcm.get('status') if pcm else None}
    if n09_samples is not None:
        foreign=sum(bool(row['foreignOutputPIDs']) for row in n09_samples)
        report['N09Isolation']={'policy':'SELECTED_UID_PLUS_EXACT_BUILTIN_OUTPUT_ONLY','samples':n09_samples,'firstSampleIndex':n09_start_index,'foreignSamples':foreign,'cpuAttributionValid':foreign==0,'R05Accepted':False}
        report['isolationLimit']='Strict whole-HAL prestart; selected-UID isolation every5s plus client guard every1s. Sole reviewed unrelated BuiltInSpeakerDevice output retained. Between-sample activity not observable.'
        if foreign:report['cpuAttribution']='INVALID_FOR_ACCEPTANCE: foreign BuiltInSpeakerDevice output observed; whole-host CPU retained only as raw observation'
    report['rawProcessSamples']={'path':'samples.jsonl','sha256':sha(out/'samples.jsonl') if (out/'samples.jsonl').exists() else None,'initialFinalIncluded':bool(samples and samples[0].get('sampleRole')=='initial' and samples[-1].get('sampleRole')=='final'),'sampleIntervalSeconds':5,'cpuUnit':'percent of one core; cumulative per-process counters'}
    report['cpuMethod']=METHOD
    report['latencyBinarySha256']=sha(LATENCY)
    report['baselineHandshake']=handshake if kind=='baseline' else None
    report['guardEvidence']={'path':'guard.jsonl','sha256':sha(guard_path)} if guard_path.exists() else None
    report['baselineMetricsRelativePath']=os.path.relpath(baseline,out) if baseline else None
    report['baselineWholeHostCPUPercentOfOneCore']=base['wholeHostCPUPercentOfOneCore'] if base else None
    report['defaultsExpected']=inventory_tool.expected_defaults
    report['defaultsPreserved']=failure is None
    report['rawEndpointAccounting']=endpoint_cpu(samples,report)
    if report['rawEndpointAccounting']['status']!='PASS':report['status']='FAIL'
    if kind=='latency' and baseline:
        try:
            matched=compare(samples,read_rows(baseline.parent/'samples.jsonl'),read_rows(guard_path),read_rows(baseline.parent/'guard.jsonl'),report,base,json.loads((out/'PROCESS.json').read_text()),json.loads((baseline.parent/'PROCESS.json').read_text()))
            report['matchedCPU']=matched
            report['activeWindowAdditionalWholeHostCPUUpperPercentOneCore']=matched['additionalUpperPercent']
        except Exception as e:
            report['status']='FAIL';report['matchedCPU']={'status':'FAIL','error':str(e)}
    write(out/'metrics.json',report);print(json.dumps(report),flush=True)
    return report

def plan(profile='acceptance'):
    if profile=='validation':
        return [
          {'label':'validation-suite-steady','bus':'native','kind':'multi','quantum':256,'duration':15},
          {'label':'validation-suite-churn','bus':'native','kind':'soak','quantum':256,'duration':75,'readers':4,'writers':1},
          {'label':'validation-native-latency','bus':'native','kind':'latency','quantum':256,'duration':15},
          {'label':'validation-legacy-latency','bus':'legacy','kind':'latency','quantum':256,'duration':15},
        ]
    if profile=='cpu-preflight':
        return [
          {'label':'preflight-native-q256','bus':'native','kind':'latency','quantum':256,'duration':120,'baseline':120},
          {'label':'preflight-legacy-q256','bus':'legacy','kind':'latency','quantum':256,'duration':120,'baseline':120},
        ]
    return [
      {'label':'native-q128','bus':'native','kind':'latency','quantum':128,'duration':3600,'baseline':120},
      {'label':'native-q256','bus':'native','kind':'latency','quantum':256,'duration':3600,'baseline':120},
      {'label':'legacy-q128','bus':'legacy','kind':'latency','quantum':128,'duration':3600,'baseline':120},
      {'label':'legacy-q256','bus':'legacy','kind':'latency','quantum':256,'duration':3600,'baseline':120},
      {'label':'native-cpu-stress','bus':'native','kind':'multi','quantum':128,'duration':120,'readers':4,'writers':2,'stress':True},
      {'label':'native-soak8h','bus':'native','kind':'soak','quantum':256,'duration':28800,'readers':4,'writers':1,'baseline':120},
    ]

def main():
    global attempt_output
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--config',type=Path,required=True,help='Explicit reviewed paths and hashes; ordinary non-admin execution');p.add_argument('--output',type=Path);p.add_argument('--execute',action='store_true');p.add_argument('--authorize-synthetic',action='store_true');p.add_argument('--inventory',type=Path,default=HERE/'NativeInventoryWatch')
    p.add_argument('--profile',choices=['acceptance','validation','cpu-preflight'],default='acceptance')
    p.add_argument('--only',default='all');p.add_argument('--clean-seconds',type=int,default=30);p.add_argument('--wait-limit',type=int,default=21600)
    a=p.parse_args()
    configure(a.config)
    if a.config and a.inventory==HERE/'NativeInventoryWatch':
        value=Path(json.loads(a.config.read_text())['inventory']);a.inventory=value if value.is_absolute() else a.config.resolve().parent/value
    selected=plan(a.profile)
    if a.only!='all' and a.only not in [row['label'] for row in selected]:p.error('--only is not in selected profile')
    if not a.execute:
        print(json.dumps({'audioStarted':False,'profile':a.profile,'plan':selected,'minimumActiveSeconds':sum(x['duration']+x.get('baseline',0) for x in selected),'sharedProof':'N08 native60min1r1w also supplies N09 minimum steady1r1w run. No audio runs overlap.'},indent=2));return 0
    if not a.authorize_synthetic or a.output is None or a.output.exists() or a.clean_seconds<30 or a.wait_limit<1:p.error('Explicit authorization and new output path required')
    a.output.mkdir(parents=True);attempt_output=a.output;write(a.output/'PLAN.json',selected);write(a.output/'Identity.json',verify_frozen_inputs());results=[]
    inventory=PersistentInventory(a.inventory,a.output)
    try:
        for row in selected:
            if a.only!='all' and row['label']!=a.only:continue
            label=row['label'];base=None
            if row.get('baseline'):
                result=phase(a.output/(label+'-baseline'),inventory,'baseline',row['bus'],row['baseline'],row['quantum'],clean_seconds=a.clean_seconds,wait_limit=a.wait_limit);results.append(result);base=a.output/(label+'-baseline/metrics.json')
                if result['status']!='PASS':write(a.output/'RESULTS.json',results);return 1
            result=phase(a.output/label,inventory,row['kind'],row['bus'],row['duration'],row['quantum'],row.get('readers',1),row.get('writers',1),base,row.get('stress',False),a.clean_seconds,a.wait_limit,allow_n09_builtin_output=(a.profile=='acceptance' and label=='native-soak8h'))
            results.append(result);write(a.output/'RESULTS.json',results)
            if result['status']!='PASS':return 1
    finally:inventory.close()
    return 0
if __name__=='__main__':
    try:raise SystemExit(main())
    except Exception as error:
        if attempt_output is not None:
            write(attempt_output/'ERROR.json',{'status':'FAIL','UTC':utc(),'error':str(error),'traceback':traceback.format_exc(),'evidenceRetained':True})
        raise
