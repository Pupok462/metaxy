#!/usr/bin/env python3
"""Evaluate explicit N08 bounds and expose N09 raw trends without inventing limits."""
from pathlib import Path
import argparse,json,plistlib,statistics,hashlib
from matched_cpu import compare,read_rows
from coverage_accounting import endpoint_cpu,minute_coverage,latency_zero_coverage


def n09_activity(snapshot, owned_pid, expected_defaults):
    """Exact selected-UID isolation; sole reviewed unrelated built-in output."""
    if not all(snapshot.get(k) is True for k in ('readOnly','devicesComplete','processesComplete','defaultsComplete','detailsComplete')):
        raise RuntimeError('N09 incomplete HAL visibility')
    if any(snapshot.get(k)!=v for k,v in expected_defaults.items()) or snapshot.get('defaultOutputUID')!='BuiltInSpeakerDevice' or snapshot.get('defaultSystemOutputUID')!='BuiltInSpeakerDevice':
        raise RuntimeError('N09 changed/unreviewed defaults')
    devices=snapshot['devices']; by_id={d['id']:d for d in devices}
    if len(by_id)!=len(devices) or len({d['uid'] for d in devices})!=len(devices):raise RuntimeError('N09 duplicate device identity')
    selected=[d['id'] for d in devices if d['uid']=='audio.between.virtual-microphone.native.v1']
    physical=[d['id'] for d in devices if d['uid']=='BuiltInSpeakerDevice']
    if len(selected)!=1 or len(physical)!=1:raise RuntimeError('N09 exact native/builtin UID missing')
    selected,physical=selected[0],physical[0]; foreign=[]
    for d in devices:
        if d.get('runningKnown') is not True or type(d.get('running')) is not int or d['running'] not in (0,1):raise RuntimeError('N09 unknown device activity')
        if d['running'] and d['id'] not in ({selected,physical} if owned_pid else {physical}):raise RuntimeError('N09 other running device')
    seen=set()
    for p in snapshot['processes']:
        if p.get('known') is not True or type(p.get('pid')) is not int or p['pid']<=0 or p['pid'] in seen:raise RuntimeError('N09 unknown/duplicate process')
        seen.add(p['pid'])
        for flag,used in (('input','inputDevices'),('output','outputDevices')):
            if type(p.get(flag)) is not int or p[flag] not in (0,1) or not isinstance(p.get(used),list) or any(type(x) is not int or x not in by_id for x in p[used]):raise RuntimeError('N09 unknown process device visibility')
            if p[flag]:
                ids=p[used]
                if not ids or len(set(ids))!=len(ids):raise RuntimeError('N09 inconsistent active devices')
                if p['pid']==owned_pid:
                    if ids!=[selected]:raise RuntimeError('N09 owned client escaped selected UID')
                elif flag=='output' and ids==[physical] and p['input']==0:
                    foreign.append(p['pid'])
                else:raise RuntimeError('N09 foreign selected/input/virtual consumer')
    if by_id[physical]['running'] and not foreign:raise RuntimeError('N09 unaccounted built-in output activity')
    return sorted(foreign)

def n09_cpu_assessment(directory,metrics):
    policy=metrics.get('N09Isolation')
    if policy is None:return None
    if metrics.get('kind')!='soak' or metrics.get('uid')!='audio.between.virtual-microphone.native.v1' or metrics.get('requestedSeconds')!=28800 or metrics.get('readers')!=4 or metrics.get('writers')!=1 or metrics.get('quantum')!=256:raise RuntimeError('N09 policy outside exact8h case')
    if policy.get('policy')!='SELECTED_UID_PLUS_EXACT_BUILTIN_OUTPUT_ONLY':raise RuntimeError('N09 unknown isolation policy')
    rows=policy['samples']; seen=set(); foreign=0
    process=json.loads((directory/'PROCESS.json').read_text()); client=process['clientPID']
    first=policy['firstSampleIndex']
    if type(first) is not int or first<1 or len(rows)!=metrics['isolationChecks']-first:raise RuntimeError('N09 missing sample accounting')
    for index,row in enumerate(rows,first):
        path=row['path']
        expected=('postflight-activity-' if index==metrics['isolationChecks']-1 else 'activity-')+'%05d.json'%index
        if path!=expected:raise RuntimeError('N09 omitted/reordered sample')
        if Path(path).name!=path or path in seen or not (path.startswith('activity-') or path.startswith('postflight-activity-')) or not path.endswith('.json'):raise RuntimeError('N09 unsafe/duplicate sample')
        seen.add(path);raw=(directory/path).read_bytes()
        if hashlib.sha256(raw).hexdigest()!=row['sha256']:raise RuntimeError('N09 raw activity hash differs')
        if row['ownedPID'] not in (None,client):raise RuntimeError('N09 arbitrary owned PID')
        actual=n09_activity(json.loads(raw),row['ownedPID'],metrics['defaultsExpected'])
        if actual!=row['foreignOutputPIDs']:raise RuntimeError('N09 foreign evidence differs')
        foreign+=bool(actual)
    if not rows or foreign!=policy['foreignSamples'] or policy['cpuAttributionValid']!=(foreign==0):raise RuntimeError('N09 incomplete/false foreign accounting')
    return {'status':'INVALID_FOREIGN_AUDIO_CPU' if foreign else 'ISOLATED_OBSERVATIONAL_ONLY','R05Accepted':False,'foreignSamples':foreign,'rawActivitySamples':len(rows),'exclusiveDriverCPU':False,'PCMClockMemoryAcceptance':'UNCHANGED; separate complete8h review required'}

def latency_bounds(values):
    # NativeLatency publishes the lower edge of 10us bins; equality at a limit
    # cannot prove compliance unless its bin upper edge also fits. The >=100ms
    # last bin is unbounded. Do not pretend its published100ms is an upper bound.
    return {key:{'lowerMilliseconds':values[key],'upperMilliseconds':None if values[key]>=100 else values[key]+.01} for key in ('p50','p95','p99')}

def driver_callback_bounds(path,quantum):
    v=plistlib.loads(path.read_bytes());h=v['histogram'];count=v['count'];scale=v['timebaseNumer']/v['timebaseDenom'];target=(count*99+99)//100;running=0;upper=None
    for i,n in enumerate(h):
        running+=n
        if running>=target and count:
            upper=None if i==len(h)-1 else (i+1)*v['histogramBinTicks']*scale/1000
            break
    maximum=v['maximumUpperBoundTicks']*scale/1000
    q=quantum/48000*1e6
    complete=count>0 and sum(h)==count and v['lostTraceEvents']==0
    passed=complete and upper is not None and upper<q*.1 and maximum<q*.5
    return {'status':'PASS' if passed else 'FAIL','callbackCount':count,'histogramSum':sum(h),'lostPublishEvents':v['lostTraceEvents'],'eventRingRetained':len(v['events']),'eventRingMeaning':'Rolling final4096metadata events, not the entire run; histogram/count/maximum cover all callbacks. Snapshot is not a drain.','p99UpperMicroseconds':upper,'maximumUpperMicroseconds':maximum,'p99RequiredStrictlyBelowMicroseconds':q*.1,'maxRequiredStrictlyBelowMicroseconds':q*.5,'timingBoundary':v['timingBoundary'],'fullCountComplete':complete}

def slope(rows,key):
    data=[(r['minute'],r[key]) for r in rows if r.get(key) is not None]
    if len(data)<2:return None
    xs,ys=zip(*data);xm,ym=statistics.mean(xs),statistics.mean(ys)
    den=sum((x-xm)**2 for x in xs)
    return sum((x-xm)*(y-ym) for x,y in data)/den if den else None

def evaluate(directory):
    m=json.loads((directory/'metrics.json').read_text());p=directory/'pcm.json';pcm=json.loads(p.read_text()) if p.exists() else None
    result={'collectionStatus':m['status'],'requestedSeconds':m['requestedSeconds'],'measuredSeconds':m['measuredSeconds'],'durationComplete':m['durationComplete'],'wholeHostCPUPercentOfOneCore':m['wholeHostCPUPercentOfOneCore'],'additionalWholeHostCPUPercentOfOneCore':m['additionalWholeHostCPUPercentOfOneCore'],'cpuAttribution':m['cpuAttribution'],'observationalRSS':{k:m[k] for k in ('rssStartBytes','rssEndBytes','rssPeakBytes')},'meaning':'No acceptance claim for a shorter preflight. Performance measurements include observer activity and metadata instrumentation.'}
    raw_path=directory/'samples.jsonl'
    raw=[json.loads(line) for line in raw_path.read_text().splitlines()] if raw_path.exists() else []
    result['rawEndpointCPU']=endpoint_cpu(raw,m)
    result['identity']={k:m.get(k) for k in ('uid','quantum','readers','writers','kind','hostPID','driverHelperPID','binarySha256','identity','pcmStatus','defaultsExpected','defaultsPreserved','startedUTC','completedUTC')}
    result['baselineIndependentCheck']=None
    baseline=m.get('baselineMetricsRelativePath')
    if baseline:
        bp=directory/baseline;bm=json.loads(bp.read_text());br=[json.loads(line) for line in (bp.parent/'samples.jsonl').read_text().splitlines()]
        check=endpoint_cpu(br,bm);additional=None;errors=[]
        if check['status']!='PASS':errors.append('baseline endpoint accounting failed')
        if any(bm.get(k)!=m.get(k) for k in ('uid','hostPID','driverHelperPID','binarySha256')) or bm.get('status')!='PASS' or bm.get('kind')!='baseline':errors.append('matched idle baseline identity/status invalid')
        if not (bp.parent/'samples.jsonl').exists() or hashlib.sha256((bp.parent/'samples.jsonl').read_bytes()).hexdigest()!=bm.get('rawProcessSamples',{}).get('sha256'):errors.append('baseline raw sample hash mismatch')
        if result['rawEndpointCPU']['status']=='PASS' and check['status']=='PASS':
            cpu=check['recomputedPercentOfOneCore'];upper=result['rawEndpointCPU']['recomputedActiveWindowUpperPercentOneCore']
            additional=upper-cpu if upper is not None else None
            if m.get('kind')!='latency' and additional is not None and (m.get('activeWindowAdditionalWholeHostCPUUpperPercentOneCore') is None or abs(additional-m['activeWindowAdditionalWholeHostCPUUpperPercentOneCore'])>1e-9):errors.append('additional CPU recompute mismatch')
        if m.get('kind')=='latency':
            try:
                for d,mm in ((directory,m),(bp.parent,bm)):
                    evidence=mm['guardEvidence']
                    if evidence['path']!='guard.jsonl' or hashlib.sha256((d/'guard.jsonl').read_bytes()).hexdigest()!=evidence['sha256']:raise ValueError('guard raw hash differs')
                matched=compare(raw,br,read_rows(directory/'guard.jsonl'),read_rows(bp.parent/'guard.jsonl'),m,bm,json.loads((directory/'PROCESS.json').read_text()),json.loads((bp.parent/'PROCESS.json').read_text()))
                additional=matched['additionalUpperPercent'];result['matchedCPU']=matched
                if m.get('matchedCPU')!=matched or m.get('activeWindowAdditionalWholeHostCPUUpperPercentOneCore')!=additional:raise ValueError('matched CPU report differs from raw')
            except Exception as e:errors.append('matched CPU evidence: '+str(e))
        result['baselineIndependentCheck']={'status':'FAIL' if errors else 'PASS','errors':errors,'rawBaseline':check,'recomputedAdditionalActivePercentOneCore':additional}
    rawsha=hashlib.sha256(raw_path.read_bytes()).hexdigest() if raw_path.exists() else None
    result['rawSamplesHashMatches']=m.get('rawProcessSamples',{}).get('sha256')==rawsha and rawsha is not None
    if m['kind']=='latency' and pcm:
        result['zeroPCMCoverage']=latency_zero_coverage(pcm)
        lat=pcm['clientDeliveryLatencyMilliseconds'];bounds=latency_bounds(lat);p95=bounds['p95']['upperMilliseconds'];p99=bounds['p99']['upperMilliseconds']
        result['latency']={'publishedLowerBinMilliseconds':lat,'conservativeBinBounds':bounds,'p95AtMost20':p95 is not None and p95<=20,'p99AtMost30':p99 is not None and p99<=30,'steady60minDuration':m['requestedSeconds']>=3600 and m['durationComplete'],'timelineGaps':pcm['timelineGaps'],'mismatches':pcm['mismatches'],'invalid':pcm['invalid']}
        if m['uid']=='audio.between.virtual-microphone.native.v1' and m['quantum']==256:
            extra=result.get('matchedCPU',{}).get('additionalUpperPercent');result['R05WholeHostConservativeCheck']={'thresholdPercentOneCore':2,'additionalPercentOneCore':extra,'withinThreshold':None if extra is None else extra<=2,'fullRequired60min':m['requestedSeconds']>=3600 and m['durationComplete'],'exclusiveDriverCPU':False,'definition':'All sampled host+helper CPU including setup/teardown/poll tail charged to exact activeSignalSeconds; subtract lower matched-guard idle bound only for active seconds; two-process endpoint counter uncertainty charged in both directions. Conservative upper prevents idle-tail dilution.'}
    t=directory/'telemetry-final.plist'
    if t.exists():result['driverCallbacks']=driver_callback_bounds(t,m['quantum'])
    if pcm and 'longMetrics' in pcm:
        trends=[]
        for reader in pcm['longMetrics']['readers']:
            coverage=minute_coverage(pcm['longMetrics'],reader,m['quantum'])
            trends.append({'label':reader['label'],'coverage':coverage})
        complete=all(r['coverage']['status']=='PASS' for r in trends) and len(trends)==m['readers']
        result['N09Trends']={'coverageStatus':'PASS' if complete else 'FAIL','observed':trends,'complete28800s':m['requestedSeconds']==28800 and m['durationComplete'],'readerReopens':pcm['readerReopens'],'trendAcceptance':'REVIEW_REQUIRED only after complete coverage PASS. Review all latency/clock/CPU/RSS rows. No numeric trend tolerance invented. Fixed source allocation proof remains separate.'}
    evidence=[m['status']=='PASS',m.get('pcmStatus')=='PASS' or m['kind']=='baseline',m.get('defaultsPreserved') is True,result['rawEndpointCPU']['status']=='PASS',result['rawSamplesHashMatches']]
    if result['baselineIndependentCheck'] is not None:evidence.append(result['baselineIndependentCheck']['status']=='PASS')
    if 'zeroPCMCoverage' in result:evidence.append(result['zeroPCMCoverage']['status']=='PASS')
    if 'N09Trends' in result:evidence.append(result['N09Trends']['coverageStatus']=='PASS')
    result['evidenceCompletenessStatus']='PASS' if all(evidence) else 'FAIL'
    assessment=n09_cpu_assessment(directory,m)
    if assessment is not None:
        result['N09CPUAssessment']=assessment
        if assessment['foreignSamples']:
            result['cpuAttribution']='INVALID_FOR_ACCEPTANCE: foreign BuiltInSpeakerDevice output observed; whole-host CPU retained only as raw observation'
    result['releaseAcceptance']='NOT_DECIDED; required duration, numeric bounds, matched native/legacy comparison and complete no-growth review are separate gates'
    return result

if __name__=='__main__':
    a=argparse.ArgumentParser();a.add_argument('directory',type=Path);args=a.parse_args();print(json.dumps(evaluate(args.directory),indent=2))
