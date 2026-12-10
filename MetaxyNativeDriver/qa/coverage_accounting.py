#!/usr/bin/env python3
"""Pure independent evidence accounting; never activates Core Audio."""
import math
import statistics

def endpoint_cpu(rows,metrics):
    errors=[]
    if len(rows)<2:return {'status':'FAIL','errors':['fewer than two raw process samples']}
    if rows[0].get('sampleRole')!='initial' or rows[-1].get('sampleRole')!='final':errors.append('initial/final raw endpoint missing')
    previous=None
    for i,row in enumerate(rows):
        if row.get('sampleIndex')!=i:errors.append('raw sample index missing/out of order '+str(i))
        if row.get('hostPID')!=metrics.get('hostPID') or row.get('driverHelperPID')!=metrics.get('driverHelperPID'):errors.append('raw sample process identity mismatch '+str(i))
        try:
            nums=[row['monotonicSeconds'],row['cpuSeconds'],row['coreaudiod']['cpuSeconds'],row['driverHelper']['cpuSeconds']]
            if not all(isinstance(v,(int,float)) and math.isfinite(v) and v>=0 for v in nums):raise ValueError()
            if not math.isclose(row['cpuSeconds'],row['coreaudiod']['cpuSeconds']+row['driverHelper']['cpuSeconds'],abs_tol=1e-9,rel_tol=1e-12):errors.append('combined CPU not sum of raw process counters '+str(i))
            if row['rssBytes']!=row['coreaudiod']['rssBytes']+row['driverHelper']['rssBytes']:errors.append('combined RSS not sum of raw process counters '+str(i))
            if previous:
                if row['monotonicSeconds']<=previous['monotonicSeconds']:errors.append('non-increasing raw sample time '+str(i))
                if any(row[key]['cpuSeconds']<previous[key]['cpuSeconds'] for key in ('coreaudiod','driverHelper')):errors.append('process CPU counter regression '+str(i))
        except (KeyError,TypeError,ValueError):errors.append('invalid raw sample '+str(i))
        if i not in (0,len(rows)-1) and row.get('sampleRole')!='periodic':errors.append('unexpected interior raw sample role '+str(i))
        previous=row
    try:
        elapsed=rows[-1]['monotonicSeconds']-rows[0]['monotonicSeconds']
        delta=rows[-1]['cpuSeconds']-rows[0]['cpuSeconds']
        if elapsed<=0 or delta<0:raise ValueError()
        cpu=delta*100/elapsed;active=metrics.get('activeSignalSeconds')
        upper=delta*100/active if active and active>0 else None
        comparisons={'measuredSeconds':elapsed,'wholeHostCPUPercentOfOneCore':cpu,'activeWindowWholeHostCPUUpperPercentOneCore':upper,'rssStartBytes':rows[0]['rssBytes'],'rssEndBytes':rows[-1]['rssBytes'],'rssPeakBytes':max(r['rssBytes'] for r in rows),'processSamples':len(rows)}
        for key,value in comparisons.items():
            actual=metrics.get(key)
            if value is None:
                if actual is not None:errors.append('endpoint recompute mismatch '+key)
            elif not isinstance(actual,(int,float)) or not math.isclose(actual,value,abs_tol=1e-9,rel_tol=1e-12):errors.append('endpoint recompute mismatch '+key)
        return {'status':'FAIL' if errors else 'PASS','errors':errors,'rawSampleCount':len(rows),'initial':rows[0],'final':rows[-1],'endpointCPUSeconds':delta,'endpointElapsedSeconds':elapsed,'recomputedPercentOfOneCore':cpu,'recomputedActiveWindowUpperPercentOneCore':upper,'cpuUnit':'100 percent = one fully occupied core; sum of coreaudiod + exact plug-in helper, not whole-machine utilization','allRawRowsAccounted':len(rows)}
    except (KeyError,TypeError,ValueError,ZeroDivisionError):return {'status':'FAIL','errors':errors+['endpoint calculation unavailable']}

def trend_slope(rows,key):
    # Caller passes an explicit complete set. Never silently drop null samples.
    if len(rows)<2 or any(r.get(key) is None for r in rows):return None
    xs=[r['minute'] for r in rows];ys=[r[key] for r in rows];xm=statistics.mean(xs);ym=statistics.mean(ys);den=sum((x-xm)**2 for x in xs)
    return sum((x-xm)*(y-ym) for x,y in zip(xs,ys))/den if den else None

def minute_coverage(long,reader,quantum):
    errors=[]
    try:
        fixed=long['fixedWindows'];origin=long['windowOriginHostTicks'];start=long['activeStartHostTicks'];end=long['activeEndHostTicks'];numer=long['timebaseNumer'];denom=long['timebaseDenom'];seconds=long['windowSeconds']
        if not (fixed==482 and seconds==60 and numer>0 and denom>0 and origin<=start<end):raise ValueError()
        unit=denom*seconds*1_000_000_000
        first=((start-origin)*numer)//unit;last=((end-origin-1)*numer)//unit
        expected=list(range(first,last+1))
        if not expected or expected[0]<0 or expected[-1]>=fixed:errors.append('active interval exceeds fixed windows')
    except (KeyError,TypeError,ValueError,ZeroDivisionError):return {'status':'FAIL','errors':['missing/invalid exact active minute bounds']}
    rows=reader.get('windows',[]);by={r['minute']:r for r in rows}
    if len(by)!=len(rows):errors.append('duplicate minute rows')
    missing=sorted(set(range(fixed))-set(by));unexpected=sorted(set(by)-set(range(fixed)))
    if missing:errors.append('missing fixed minute rows')
    if unexpected:errors.append('out of range minute rows')
    if reader.get('windowOverflowCallbacks')!=0:errors.append('minute index overflow/unreported counter')
    if reader.get('timingTagMisses')!=0:errors.append('missing producer timing tags')
    sumcallbacks=sum(r.get('callbacks',0) for r in rows);sumframes=sum(r.get('frames',0) for r in rows)
    if sumcallbacks!=reader.get('callbackCount') or sumframes!=reader.get('frameCount'):errors.append('window totals do not match independent callback/frame totals')
    required=[];nearfull=[];excluded=[]
    for minute in range(fixed):
        row=by.get(minute)
        if row is None:continue
        counts={h['bin']:h['count'] for h in row.get('latencyHistogram100us',[])}
        if len(counts)!=len(row.get('latencyHistogram100us',[])) or any(not 0<=h<=500 or n<=0 for h,n in counts.items()):errors.append('invalid histogram at minute '+str(minute))
        if sum(counts.values())!=row.get('latencySamples'):errors.append('histogram/sample mismatch at minute '+str(minute))
        if counts.get(500,0)!=row.get('overflowSamples'):errors.append('overflow counter mismatch at minute '+str(minute))
        if any(row.get(k) is None for k in ('zeroFrames','mismatchedNonzeroFrames','timingTagMissFrames')) or row.get('frames')!=sum(row.get(k,0) for k in ('latencySamples','zeroFrames','mismatchedNonzeroFrames','timingTagMissFrames')):errors.append('frame/latency/zero/mismatch/tag partition incomplete at minute '+str(minute))
        for pct in (50,95,99):
            samples=row.get('latencySamples',0);upper=None;running=0;target=(samples*pct+99)//100
            for b,n in sorted(counts.items()):
                running+=n
                if samples and running>=target:upper=None if b==500 else (b+1)*100;break
            if row.get('p'+str(pct)+'UpperMicroseconds')!=upper:errors.append('percentile recompute mismatch at minute '+str(minute))
        if minute in expected:
            required.append(row)
            if row.get('callbacks',0)<=0:errors.append('zero callbacks in active minute '+str(minute))
            if row.get('latencySamples',0)<=0:errors.append('zero latency samples in active minute '+str(minute))
            if row.get('overflowSamples',0)>0:errors.append('unbounded latency overflow in active minute '+str(minute))
            if row.get('p95UpperMicroseconds') is None or row.get('p99UpperMicroseconds') is None:errors.append('unavailable percentile in active minute '+str(minute))
            if row.get('callbacks',0)>=48000*55/quantum:nearfull.append(row)
            else:excluded.append({'minute':minute,'reason':'active boundary/churn partial minute; retained and coverage checked, excluded only from near-full slope','callbacks':row.get('callbacks')})
        elif row.get('callbacks',0):excluded.append({'minute':minute,'reason':'outside exact active interval; setup/drain callback row retained','callbacks':row['callbacks']})
    absent_active=sorted(set(expected)-set(by))
    if absent_active:errors.append('active minute rows absent')
    return {'status':'FAIL' if errors else 'PASS','errors':errors,'expectedActiveMinuteRangeInclusive':[first,last],'expectedActiveMinutes':len(expected),'requiredRowsPresent':len(required),'fixedRowsExpected':fixed,'rowsPresent':len(rows),'missingFixedMinuteRows':missing,'unexpectedMinuteRows':unexpected,'absentActiveMinuteRows':absent_active,'zeroCallbackActiveMinutes':[r['minute'] for r in required if not r.get('callbacks')],'zeroLatencyActiveMinutes':[r['minute'] for r in required if not r.get('latencySamples')],'totalCallbacks':sumcallbacks,'totalFrames':sumframes,'totalLatencySamples':sum(r['latencySamples'] for r in rows),'overflowSamples':sum(r['overflowSamples'] for r in rows),'nearFullMinutes':[r['minute'] for r in nearfull],'excludedFromNearFullSlope':excluded,'allActiveP95SlopeMicrosecondsPerMinute':trend_slope(required,'p95UpperMicroseconds') if not errors else None,'nearFullP95SlopeMicrosecondsPerMinute':trend_slope(nearfull,'p95UpperMicroseconds') if not errors else None,'nearFullClockResidualSlopeNanosecondsPerMinute':trend_slope(nearfull,'lastClockResidualNanoseconds') if not errors else None,'allRowsLocation':'pcm.json longMetrics.readers.windows; every fixed minute serialized, no rows silently discarded','noGrowthDecision':'REVIEW_REQUIRED; complete raw latency/clock/CPU/RSS trend review, no invented numeric tolerance'}

def latency_zero_coverage(pcm):
    errors=[];c=pcm.get('zeroCoverage',{});ranges=c.get('ranges',[])
    try:
        first=c['producerFirstSample'];end=c['producerEndExclusiveSample'];rf=c['readerFirstSample'];re=c['readerEndExclusiveSample'];frames=c['producerFrames']
        if not (0<=rf<=first<end<=re and end-first==frames and re-rf==c['readerFrames']):errors.append('producer/reader exact contiguous coverage invalid')
        recorded=active=startup=drain=0;previous=rf
        for r in ranges:
            a=r['firstSample'];b=r['endExclusiveSample']
            if not (rf<=a<b<=re and a>=previous):errors.append('invalid/overlapping/out-of-reader zero range')
            previous=b;recorded+=b-a;active+=max(0,min(b,end)-max(a,first));startup+=max(0,min(b,first)-a);drain+=max(0,b-max(a,end))
        if c['overflowFrames']!=0 or len(ranges)>c['rangeCapacity']:errors.append('zero range overflow')
        for key,value in {'recordedZeroFrames':recorded,'activeZeroFrames':active,'startupZeroFrames':startup,'drainZeroFrames':drain,'zeroFrames':recorded}.items():
            if c[key]!=value:errors.append('zero range accounting mismatch '+key)
        if active:errors.append('zero PCM during active producer interval')
        if c['warmupFramesExcluded']!=0:errors.append('warmup PCM excluded')
        if pcm['silentFrames']!=recorded or pcm['matchedFrames']+recorded+pcm['mismatches']!=c['readerFrames']:errors.append('reader frame accounting incomplete')
        lag=pcm.get('lagHistogram',[])
        if sum(r['count'] for r in lag)!=pcm['matchedFrames'] or any(r['frames']!=0 for r in lag):errors.append('exact zero-delay mapping unproven')
        if pcm.get('zeroCoverageComplete') is not True:errors.append('client zero coverage rejected')
        return {'status':'FAIL' if errors else 'PASS','errors':errors,'activeZeroFrames':active,'zeroRangeCount':len(ranges),'allZeroFramesAccounted':recorded,'warmupFramesExcluded':0,'producerSampleRangeHalfOpen':[first,end],'readerSampleRangeHalfOpen':[rf,re],'startupZeroFrames':startup,'drainZeroFrames':drain}
    except (KeyError,TypeError,ValueError):return {'status':'FAIL','errors':errors+['missing/invalid loss accounting report']}
