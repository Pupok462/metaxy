"""Pure matched guard evidence and conservative cumulative-counter arithmetic."""
import json,math,time,re,subprocess
METHOD='MATCHED_GUARD_1HZ_LOWER_IDLE_V1'
COUNTER_QUANTUM=.01 # pinned native_bench ps time= counters, centiseconds
UNCERTAINTY=4*COUNTER_QUANTUM # two processes times two endpoint errors

def need(value,reason):
    if not value:raise ValueError(reason)

def require_clock():need(time.get_clock_info('monotonic').implementation=='mach_absolute_time()','Python monotonic clock not shared mach_absolute_time')

def read_rows(path):return [json.loads(x) for x in path.read_text().splitlines()]

def guard_proof(rows,guard_only,pid,uid,minimum_seconds):
    need(len(rows)>=4,'guard evidence missing')
    first,last=rows[0],rows[-1]
    need(first=={'event':'start','pid':pid,'uid':uid,'guardOnly':guard_only,'periodSeconds':1},'guard identity/mode drift')
    need(last.get('event')=='end' and last.get('accepted') is True,'guard end missing/failed')
    ticks=[r for r in rows if r.get('event')=='tick']
    need(last.get('count')==len(ticks) and len(ticks)>=math.floor(minimum_seconds),'guard tick coverage missing')
    need([r.get('event') for r in rows]==(['start','tick','ready']+['tick']*(len(ticks)-1)+['end'] if guard_only else ['start']+['tick']*len(ticks)+['end']),'guard handshake/order invalid')
    signature=None;prior=None
    for i,r in enumerate(ticks):
        need(r['index']==i and r['accepted'] is True and r['timingOK'] is True,'guard rejected/gap')
        need(all(type(r[k]) in (int,float) and math.isfinite(r[k]) for k in ('due','begin','end','hostBegin','hostEnd')),'guard nonfinite time')
        need(r['due']<=r['begin']<=r['end']<r['due']+1,'guard late/burst')
        if prior is not None:need(abs(r['due']-prior-1)<1e-6,'guard scheduled tick missing')
        need(r['hostBegin']<=r['hostEnd'] and r['hostEnd']-r['hostBegin']<1,'guard host time invalid')
        if i:need(ticks[i-1]['hostEnd']<=r['hostBegin'] and r['hostBegin']-ticks[i-1]['hostBegin']<2,'guard host gap/order')
        prior=r['due'];foreign=sorted(r['foreign'])
        need(r['selfCount']==1 and len({p for p,n in foreign})==len(foreign),'guard census invalid')
        need(all(type(p) is int and p>0 and p!=pid and type(n) is int and 0<=n<=2 for p,n in foreign),'guard foreign census invalid')
        need(r['selfDeviceLists'] in (0,1,2),'guard self workload invalid')
        processes=len(foreign)+1
        need(r['logicalQueries']==2+5*processes and r['halCalls']==3+5*processes+sum(n for p,n in foreign)+r['selfDeviceLists'],'guard query count mismatch')
        current=(foreign,r['logicalQueries'],r['halCalls']-r['selfDeviceLists'],r['selfDeviceLists'])
        if signature is None:signature=current
        need(current==signature,'guard workload/census drift')
    need(type(last.get('time')) in (int,float) and math.isfinite(last['time']) and ticks[-1]['hostEnd']<=last['time']<ticks[-1]['hostBegin']+1,'guard end clock invalid')
    if guard_only:need(last['time']-ticks[0]['hostBegin']>=minimum_seconds,'guard lifetime short')
    return {'foreign':signature[0],'logicalQueries':signature[1],'nonSelfHALCalls':signature[2],'selfDeviceLists':signature[3],'tickCount':len(ticks),'firstTick':ticks[0]['hostBegin'],'firstTickEnd':ticks[0]['hostEnd'],'lastTick':ticks[-1]['hostEnd'],'end':last['time']}

def bounds(rows,active_seconds=None):
    need(len(rows)>=2,'CPU endpoints missing')
    for r in rows:
        need(r['cpuReadBegin']<=r['monotonicSeconds']<=r['cpuReadEnd'],'CPU read bracket invalid')
        need(all(math.isfinite(r[k]) for k in ('cpuReadBegin','cpuReadEnd','monotonicSeconds')),'CPU read time nonfinite')
        need(r['cpuCounterQuantumSeconds']==COUNTER_QUANTUM,'CPU counter resolution unproven')
        for name in ('coreaudiod','driverHelper'):
            v=r[name]['cpuSeconds'];need(math.isfinite(v) and v>=0 and abs(v*100-round(v*100))<1e-6,'CPU counter quantization mismatch')
    for key in ('coreaudiod','driverHelper'):
        need(all(r[key].get('startIdentity')==rows[0][key].get('startIdentity') and r[key].get('startIdentity') for r in rows),'CPU process birth changed/missing')
    delta=rows[-1]['cpuSeconds']-rows[0]['cpuSeconds'];need(delta>=0,'CPU regression')
    maximum_interval=rows[-1]['cpuReadEnd']-rows[0]['cpuReadBegin'];need(maximum_interval>0,'CPU time invalid')
    result={'counterUncertaintySeconds':UNCERTAINTY,'maximumEndpointIntervalSeconds':maximum_interval,'lowerIdlePercent':max(0,delta-UNCERTAINTY)*100/maximum_interval}
    if active_seconds is not None:
        need(math.isfinite(active_seconds) and 0<active_seconds<=maximum_interval,'active time invalid')
        result['upperActivePercent']=(delta+UNCERTAINTY)*100/active_seconds
    return result

def compare(active_rows,baseline_rows,active_guard,baseline_guard,active_metrics,baseline_metrics,active_process,baseline_process):
    need(active_metrics.get('cpuMethod')==METHOD==baseline_metrics.get('cpuMethod'),'unmatched CPU method')
    for key in ('uid','hostPID','driverHelperPID','binarySha256','observerInputs','defaultsExpected','latencyBinarySha256'):
        need(active_metrics.get(key)==baseline_metrics.get(key) and active_metrics.get(key) is not None,'CPU identity differs: '+key)
    need(active_metrics['kind']=='latency' and baseline_metrics['kind']=='baseline' and baseline_metrics['requestedSeconds']>=120,'CPU case/duration invalid')
    a=guard_proof(active_guard,False,active_process['clientPID'],active_metrics['uid'],active_metrics['activeSignalSeconds'])
    b=guard_proof(baseline_guard,True,baseline_process['clientPID'],baseline_metrics['uid'],baseline_metrics['requestedSeconds'])
    for key in ('foreign','logicalQueries','nonSelfHALCalls'):need(a[key]==b[key],'matched guard workload differs: '+key)
    need(b['selfDeviceLists']<=a['selfDeviceLists'],'baseline extra HAL work')
    h=baseline_metrics['baselineHandshake']
    need(b['firstTickEnd']<=h['readyObserved']<=baseline_rows[0]['cpuReadBegin'] and baseline_rows[-1]['cpuReadEnd']<=h['endRequested']<=b['end']<=h['endObserved'],'baseline endpoints outside observer handshake')
    need(active_rows[0]['cpuReadBegin']<=a['firstTick'] and a['end']<=active_rows[-1]['cpuReadEnd'],'active guard outside charged interval')
    need(h['childAliveBeforeEnd'] is True and h['exitCode']==0,'baseline observer dead/failed')
    need(baseline_rows[-1]['cpuReadBegin']-baseline_rows[0]['cpuReadEnd']>=120,'baseline steady endpoints too short')
    for key in ('coreaudiod','driverHelper'):need(active_rows[0][key].get('startIdentity')==baseline_rows[0][key].get('startIdentity'),'CPU process birth differs between phases')
    ab=bounds(active_rows,active_metrics['activeSignalSeconds']);bb=bounds(baseline_rows)
    return {'method':METHOD,'upperActivePercent':ab['upperActivePercent'],'lowerIdlePercent':bb['lowerIdlePercent'],'additionalUpperPercent':ab['upperActivePercent']-bb['lowerIdlePercent'],'counterUncertaintySecondsEachInterval':UNCERTAINTY,'activeGuard':a,'idleGuard':b,'activeOnlySelfDataQueriesPerTick':a['selfDeviceLists']-b['selfDeviceLists'],'thresholdPercentOneCore':2,'exclusiveDriverCPU':False}

def wait_ready(child,path,timeout=30):
    end=time.monotonic()+timeout
    while time.monotonic()<end:
        need(child.poll() is None,'baseline observer died before READY')
        if path.exists():
            raw=path.read_text()
            if raw.endswith('\n'):
                rows=[json.loads(s) for s in raw.splitlines()]
                if any(r.get('event')=='ready' for r in rows):return time.monotonic()
        time.sleep(.02)
    raise ValueError('baseline READY timeout')


def parse_counter(raw):
    fields=raw.split();need(len(fields)==7,'CPU ps row incomplete')
    stamp,rss=fields[:2]
    need(re.fullmatch(r'(?:[0-9]+-)?[0-9]+(?::[0-9]{2}){1,2}\.[0-9]{2}',stamp) is not None,'CPU ps counter is not centisecond precision')
    days,clock=(stamp.split('-',1) if '-' in stamp else ('0',stamp));parts=clock.split(':')
    value=int(days)*86400+sum(float(v)*60**i for i,v in enumerate(reversed(parts)))
    need(rss.isdigit(),'CPU RSS invalid')
    return dict(cpuSeconds=value,rssBytes=int(rss)*1024,startIdentity=' '.join(fields[2:]),rawPs=raw)

def sample_cpu(host,helper):
    begin=time.monotonic()
    def one(pid):return parse_counter(subprocess.check_output(['/bin/ps','-p',str(pid),'-o','time=,rss=,lstart='],text=True,timeout=5))
    a,b=one(host),one(helper);end=time.monotonic()
    return dict(monotonicSeconds=end,cpuReadBegin=begin,cpuReadEnd=end,cpuCounterQuantumSeconds=COUNTER_QUANTUM,cpuSeconds=a['cpuSeconds']+b['cpuSeconds'],rssBytes=a['rssBytes']+b['rssBytes'],coreaudiod=a,driverHelper=b)
