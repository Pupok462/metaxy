#!/usr/bin/env python3
"""Offline adverse evidence controls for production coverage/endpoint evaluator."""
import argparse,copy,hashlib,json,subprocess,os
from pathlib import Path
from coverage_accounting import endpoint_cpu,minute_coverage,latency_zero_coverage
HERE=Path(__file__).resolve().parent

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--qa-root',type=Path,required=True);p.add_argument('--source-tree',type=Path,required=True);p.add_argument('--output',type=Path,required=True);a=p.parse_args()
 if a.output.exists():p.error('Fresh evidence path required')
 a.output.mkdir(parents=True);checks=[]
 def expect(label,test):
  if not test:raise RuntimeError(label+' failed')
  checks.append({'label':label,'status':'PASS'})
 compiler=subprocess.check_output(['xcrun','--find','clang++'],text=True).strip();sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
 # Compile actual derived callback into a no-audio synthetic control. All HAL start entry points are never invoked.
 source=a.output/'CoverageControls.cpp';source.write_text((HERE/'CoverageControls.cpp').read_text());binary=a.output/'CoverageControls'
 cmd=[compiler,'-std=c++20','-O2','-Wall','-Wextra','-Werror','-arch','arm64','-mmacosx-version-min=15.0','-isysroot',sdk,'-I',str(a.qa_root.resolve()),'-I',str((a.source_tree/'include').resolve()),str(source),'-framework','CoreAudio','-framework','CoreFoundation','-o',str(binary)]
 built=subprocess.run(cmd,capture_output=True,text=True);(a.output/'compile.log').write_text(built.stdout+built.stderr);expect('Actual derived callback control compiles',built.returncode==0)
 run=subprocess.run([str(binary)],capture_output=True,text=True,timeout=10);(a.output/'callback-controls.json').write_text(run.stdout);expect('Actual callback first/middle/last isolated zero and all-zero producer fail; startup/drain pass',run.returncode==0)
 row=lambda i,t,c,h,r:{'sampleIndex':i,'sampleRole':r,'hostPID':11,'driverHelperPID':12,'monotonicSeconds':t,'cpuSeconds':c+h,'rssBytes':300,'coreaudiod':{'cpuSeconds':c,'rssBytes':100},'driverHelper':{'cpuSeconds':h,'rssBytes':200}}
 raw=[row(0,100,10,2,'initial'),row(1,105,10.03,2.01,'periodic'),row(2,110,10.06,2.02,'final')]
 m={'hostPID':11,'driverHelperPID':12,'measuredSeconds':10,'activeSignalSeconds':8,'wholeHostCPUPercentOfOneCore':.8,'activeWindowWholeHostCPUUpperPercentOneCore':1,'rssStartBytes':300,'rssEndBytes':300,'rssPeakBytes':300,'processSamples':3}
 expect('Independent raw endpoint recompute matches CPU/RSS/active upper',endpoint_cpu(raw,m)['status']=='PASS')
 for label,mutate in [('omitted initial endpoint',lambda x:x.pop(0)),('omitted final endpoint',lambda x:x.pop()),('counter regression',lambda x:x[1]['coreaudiod'].update(cpuSeconds=0)),('helper PID drift',lambda x:x[1].update(driverHelperPID=13)),('fabricated combined CPU',lambda x:x[1].update(cpuSeconds=999))]:
  x=copy.deepcopy(raw);mutate(x);expect('Reject '+label,endpoint_cpu(x,m)['status']=='FAIL')
 wrong=copy.deepcopy(m);wrong['wholeHostCPUPercentOfOneCore']=.4;expect('Reject reported CPU inconsistent with endpoints',endpoint_cpu(raw,wrong)['status']=='FAIL')
 long={'fixedWindows':482,'windowSeconds':60,'windowOriginHostTicks':0,'activeStartHostTicks':1,'activeEndHostTicks':120_000_000_000,'timebaseNumer':1,'timebaseDenom':1}
 rows=[]
 for minute in range(482):
  active=minute<2
  rows.append({'minute':minute,'callbacks':11250 if active else 0,'frames':2880000 if active else 0,'latencySamples':2880000 if active else 0,'zeroFrames':0,'mismatchedNonzeroFrames':0,'timingTagMissFrames':0,'p50UpperMicroseconds':200 if active else None,'p95UpperMicroseconds':200 if active else None,'p99UpperMicroseconds':200 if active else None,'overflowSamples':0,'latencyHistogram100us':[{'bin':1,'count':2880000}] if active else [],'lastClockResidualNanoseconds':minute})
 reader={'windowOverflowCallbacks':0,'timingTagMisses':0,'callbackCount':22500,'frameCount':5760000,'windows':rows}
 expect('Complete exact active minute range and every fixed row pass',minute_coverage(long,reader,256)['status']=='PASS')
 for label,mutate in [('unaccounted latency frame',lambda x:x['windows'][1].update(frames=2880001)),('missing minute',lambda x:x['windows'].pop(1)),('zero callback active minute',lambda x:x['windows'][1].update(callbacks=0)),('zero latency active minute',lambda x:x['windows'][1].update(latencySamples=0)),('duplicate minute',lambda x:x['windows'].append(copy.deepcopy(x['windows'][1]))),('minute index overflow',lambda x:x.update(windowOverflowCallbacks=1)),('unbounded histogram overflow',lambda x:x['windows'][1].update(latencyHistogram100us=[{'bin':500,'count':2880000}],p50UpperMicroseconds=None,p95UpperMicroseconds=None,p99UpperMicroseconds=None,overflowSamples=2880000)),('tampered percentile',lambda x:x['windows'][1].update(p99UpperMicroseconds=100)),('dropped timing tag',lambda x:x.update(timingTagMisses=1))]:
  x=copy.deepcopy(reader);mutate(x)
  if label=='zero callback active minute':x['callbackCount']=11250
  if label=='missing minute':x.update(callbackCount=11250,frameCount=2880000)
  if label=='unaccounted latency frame':x['frameCount']=5760001
  if label=='zero latency active minute':x['windows'][1].update(zeroFrames=2880000,latencyHistogram100us=[],p50UpperMicroseconds=None,p95UpperMicroseconds=None,p99UpperMicroseconds=None)
  check=minute_coverage(long,x,256)
  expect('Reject '+label,check['status']=='FAIL')
  if label=='zero callback active minute':expect('Zero callback minute fails independently of correct total callbacks',any('zero callbacks in active minute' in e for e in check['errors']))
  if label=='unaccounted latency frame':expect('Unaccounted frame fails independently of correct total frame count',any('partition incomplete' in e for e in check['errors']))
 c={'producerFirstSample':100,'producerEndExclusiveSample':108,'producerFrames':8,'readerFirstSample':90,'readerEndExclusiveSample':118,'readerFrames':28,'zeroFrames':20,'recordedZeroFrames':20,'activeZeroFrames':0,'startupZeroFrames':10,'drainZeroFrames':10,'rangeCapacity':4096,'overflowFrames':0,'warmupFramesExcluded':0,'ranges':[{'firstSample':90,'endExclusiveSample':100},{'firstSample':108,'endExclusiveSample':118}]}
 pcm={'zeroCoverage':c,'zeroCoverageComplete':True,'matchedFrames':8,'silentFrames':20,'mismatches':0,'lagHistogram':[{'frames':0,'count':8}]}
 expect('Independent raw ranges permit exact startup/drain boundaries',latency_zero_coverage(pcm)['status']=='PASS')
 x=copy.deepcopy(pcm);x['zeroCoverage']['ranges'].insert(1,{'firstSample':103,'endExclusiveSample':104});x['matchedFrames']=7;x['silentFrames']=21;x['zeroCoverage'].update(zeroFrames=21,recordedZeroFrames=21,activeZeroFrames=1);x['lagHistogram'][0]['count']=7
 expect('Independent evaluator rejects isolated single silent frame despite claimed PASS',latency_zero_coverage(x)['status']=='FAIL')
 x=copy.deepcopy(pcm);x['lagHistogram'][0]['frames']=1;expect('Reject unproven zero delay mapping',latency_zero_coverage(x)['status']=='FAIL')
 inputs=[HERE/'coverage_accounting.py',HERE/'QACoverage.hpp',HERE/'CoverageControls.cpp',HERE/'validate_coverage.py',a.qa_root/'NativeLatencyTimedGuard.cpp',a.qa_root/'NativeSuiteLongTimedGuard.cpp']
 report={'status':'PASS','audioStarted':False,'checks':checks,'actualCallbackControls':json.loads(run.stdout),'command':cmd,'binarySha256':hashlib.sha256(binary.read_bytes()).hexdigest(),'inputs':[{'path':str(x.resolve()),'sha256':hashlib.sha256(x.read_bytes()).hexdigest()} for x in inputs]}
 (a.output/'CoverageValidation.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps({'status':'PASS','checks':len(checks),'audioStarted':False,'report':str(a.output/'CoverageValidation.json')},indent=2))
if __name__=='__main__':main()
