#!/usr/bin/env python3
"""Serial collection sequence on an explicitly reviewed installed identity. Plan only unless execution explicitly enabled.

Each retry needs a NEW output directory; no hour/8h window may be resumed by
stitching fragments. This wrapper performs no install, reload or defaults set.
"""
import argparse,importlib.util,json,math,os,signal,subprocess,sys,time
from pathlib import Path
sys.dont_write_bytecode=True
HERE=Path(__file__).resolve().parent
STOP=False
def stop(signum,frame):
    global STOP
    STOP=True
signal.signal(signal.SIGINT,stop);signal.signal(signal.SIGTERM,stop)
def write(p,v):p.write_text(json.dumps(v,indent=2,sort_keys=True)+'\n')
def plan():return [dict(profile='validation',runner='run_acceptance.py',maximumSeconds=1800),dict(profile='cpu-preflight',runner='run_acceptance.py',maximumSeconds=1800),dict(profile='regression',runner='run_native_regression.py',maximumSeconds=3600),dict(profile='acceptance',runner='run_acceptance.py',maximumSeconds=50400)]
def evaluate_collection(directory, profile):
    if profile not in ('validation','cpu-preflight','acceptance'):raise ValueError('Unknown collection profile')
    cpu_cases=0
    spec=importlib.util.spec_from_file_location('pipeline_evaluate',HERE/'evaluate.py');module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    found=[]
    for path in sorted(directory.glob('*/metrics.json')):
        value=module.evaluate(path.parent);write(path.parent/'EVALUATION.json',value);found.append(value)
        if value['evidenceCompletenessStatus']!='PASS':raise RuntimeError('Incomplete raw evidence: '+str(path.parent))
        latency=value.get('latency')
        if latency and value['identity']['uid']=='audio.between.virtual-microphone.native.v1' and not (latency['p95AtMost20'] and latency['p99AtMost30']):raise RuntimeError('Native measured latency exceeds R03 bounds')
        callback=value.get('driverCallbacks')
        if callback and callback.get('fullCountComplete') is not True:raise RuntimeError('Incomplete driver callback counters: '+json.dumps(callback))
        if callback and value['identity']['kind']=='latency' and callback.get('status')!='PASS':raise RuntimeError('Clean driver callback thresholds require PASS: '+json.dumps(callback))
        cpu=value.get('R05WholeHostConservativeCheck')
        cpu_case=(value['identity']['uid']=='audio.between.virtual-microphone.native.v1' and value['identity']['kind']=='latency' and value['identity']['quantum']==256)
        if cpu_case and profile=='validation':
            # This short functional run deliberately has no idle baseline.
            # Preserve its null/failed CPU result; it is never an R05 pass.
            value['pipelineCPUAssessment']={'status':'NOT_APPLICABLE_FUNCTIONAL_VALIDATION','R05Accepted':False}
            write(path.parent/'EVALUATION.json',value)
        elif cpu_case:
            cpu_cases+=1
            baseline=value.get('baselineIndependentCheck')
            if not cpu or not baseline or baseline.get('status')!='PASS' or baseline.get('recomputedAdditionalActivePercentOneCore') is None:
                raise RuntimeError('R05 requires independently verified matched idle baseline and CPU measurement')
            extra=cpu.get('additionalPercentOneCore');recomputed=baseline['recomputedAdditionalActivePercentOneCore']
            if not isinstance(extra,(int,float)) or not isinstance(recomputed,(int,float)) or not math.isfinite(extra) or not math.isfinite(recomputed) or abs(extra-recomputed)>1e-9 or cpu.get('thresholdPercentOneCore')!=2 or cpu.get('withinThreshold') is not True or extra>2:
                raise RuntimeError('Native one-core CPU preflight/full measurement exceeds or cannot prove R05 bound')
            minimum=120 if profile=='cpu-preflight' else 3600
            if value.get('requestedSeconds',0)<minimum or value.get('durationComplete') is not True or (profile=='acceptance' and cpu.get('fullRequired60min') is not True):
                raise RuntimeError('R05 required measurement duration incomplete')
            value['pipelineCPUAssessment']={'status':'PREFLIGHT_ONLY' if profile=='cpu-preflight' else 'NUMERIC_BOUND_PASS_REVIEW_REQUIRED','R05Accepted':False}
            write(path.parent/'EVALUATION.json',value)
        elif cpu:
            raise RuntimeError('Unexpected R05 measurement identity')
    if not found:raise RuntimeError('No raw metrics found for collection profile')
    if profile in ('cpu-preflight','acceptance') and cpu_cases!=1:raise RuntimeError('Exactly one native Q256 R05 measurement required')
    return found
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--config',type=Path,required=True);p.add_argument('--output',type=Path);p.add_argument('--execute',action='store_true');p.add_argument('--authorize-synthetic',action='store_true');a=p.parse_args()
    if not a.execute:print(json.dumps({'audioStarted':False,'plan':plan(),'resumability':'No stitching; NEW attempt/output for every retry','remainingReview':'Native/legacy p95 comparison, complete N09 latency/clock/CPU/RSS trends, R07 native RSS, APP/release gates'},indent=2));return 0
    if not a.authorize_synthetic or not a.output or a.output.exists():p.error('Explicit authorization and NEW output required')
    owned_group=int(os.environ.get('METAXY_QA_OWNED_PGID','0'))
    if owned_group<=0 or os.getpgrp()!=owned_group or os.getsid(0)!=owned_group:raise RuntimeError('Reviewed held session anchor required')
    a.output.mkdir(parents=True);write(a.output/'PLAN.json',plan());rows=[];failure=None;child=None
    try:
        for row in plan():
            if STOP:raise RuntimeError('Pipeline interrupted')
            profile=row['profile'];cmd=['/usr/bin/python3',str(HERE/row['runner']),'--config',str(a.config.resolve()),'--execute','--authorize-synthetic','--output',str(a.output/profile)]
            if profile!='regression':cmd+=['--profile',profile]
            with (a.output/(profile+'.log')).open('w') as log:
                child=subprocess.Popen(cmd,stdout=log,stderr=subprocess.STDOUT,start_new_session=False)
                write(a.output/'ACTIVE-PROCESS.json',{'profile':profile,'pid':child.pid,'ownedPGID':os.getpgrp(),'command':cmd});began=time.monotonic()
                while child.poll() is None:
                    if STOP or time.monotonic()-began>row['maximumSeconds']:raise RuntimeError('Interrupted or bounded phase timeout: '+profile)
                    time.sleep(1)
            entry={'profile':profile,'exitCode':child.returncode,'seconds':time.monotonic()-began};rows.append(entry);write(a.output/'PROGRESS.json',rows)
            if child.returncode:raise RuntimeError('Profile failed: '+profile)
            if profile!='regression':evaluate_collection(a.output/profile,profile)
        status='COLLECTED_REVIEW_REQUIRED'
    except BaseException as e:failure=str(e) or type(e).__name__;status='FAIL'
    finally:
        if child is not None and child.poll() is None:
            child.terminate()
            try:child.wait(timeout=55)
            except subprocess.TimeoutExpired:child.kill();child.wait();failure=(failure or '')+'; forced direct child kill; outer held session must clean all descendants; recovery/quantum review required';status='FAIL'
    write(a.output/'RESULT.json',{'status':status,'failure':failure,'profiles':rows,'nativeAcceptance':'NOT_DECIDED; review complete trends, R07 RSS and matched legacy comparison. No APP/release claim.'})
    return 1 if failure else 0
if __name__=='__main__':raise SystemExit(main())
