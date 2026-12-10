#!/usr/bin/env python3
"""Run serial collection in an exact held session; no installation or authorization UI."""
import argparse,json,os,signal,sys
from pathlib import Path
from owned_session import run_owned
HERE=Path(__file__).resolve().parent
stopped=False
def stop(signum,frame):
    global stopped
    stopped=True
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--config',type=Path,required=True);p.add_argument('--output',type=Path,required=True);p.add_argument('--execute',action='store_true');p.add_argument('--authorize-synthetic',action='store_true');a=p.parse_args()
    if os.geteuid()==0:p.error('Run QA as the ordinary audio-authorized user, never root')
    if not a.execute:print(json.dumps({'audioStarted':False,'maximumSeconds':57600,'sequence':['validation','cpu-preflight','regression','acceptance'],'nativeAcceptance':'NOT_DECIDED'}));return 0
    if not a.authorize_synthetic or a.output.exists():p.error('Explicit synthetic authorization and new output required')
    try:
        config=json.loads(a.config.read_text());source=Path(config['sourceTree']).resolve()
        if not isinstance(config['sourceTree'],str) or not source.is_dir():raise ValueError('Source tree required')
    except (ValueError,KeyError,TypeError,OSError) as e:p.error('Explicit source-tree config required: '+str(e))
    output=a.output.resolve()
    if output in (HERE,source) or HERE in output.parents or source in output.parents:p.error('Results must stay outside QA and driver source trees')
    signal.signal(signal.SIGINT,stop);signal.signal(signal.SIGTERM,stop)
    a.output.mkdir(parents=True)
    argv=[sys.executable,'-B',str(HERE/'run_pipeline.py'),'--config',str(a.config.resolve()),'--output',str(a.output.resolve()/'pipeline'),'--execute','--authorize-synthetic']
    result=run_owned(argv,a.output,57600,stopping=lambda:stopped)
    print(json.dumps(result));return 0 if result['status']=='PASS' else 1
if __name__=='__main__':raise SystemExit(main())
