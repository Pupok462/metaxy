#!/usr/bin/env python3
"""One held session anchor owns all QA subprocesses until bounded cleanup.

No PID-name discovery or arbitrary PID signalling. The Popen anchor is never
polled/waited/reaped before cleanup, reserving its PID/PGID against reuse. All
reviewed QA descendants must inherit its session and group. Root is not needed.
"""
import argparse,json,os,select,signal,subprocess,sys,time
from pathlib import Path

def write(path,value):
    with Path(path).open('x') as f:
        json.dump(value,f,indent=2,sort_keys=True);f.write('\n');f.flush();os.fsync(f.fileno())

def processes():
    rows={}
    observer=subprocess.Popen(['/bin/ps','-axo','pid=,ppid=,pgid=,uid=,stat=,lstart='],stdout=subprocess.PIPE,text=True)
    try:raw=observer.communicate(timeout=10)[0]
    except BaseException:
        observer.kill();observer.wait();raise
    if observer.returncode:raise RuntimeError('Process snapshot failed')
    for line in raw.splitlines():
        fields=line.split(None,5)
        if len(fields)!=6:raise RuntimeError('Incomplete process identity snapshot')
        pid,parent,group,uid=map(int,fields[:4])
        if pid==observer.pid:continue
        rows[pid]={'pid':pid,'ppid':parent,'pgid':group,'uid':uid,'state':fields[4],'start':fields[5]}
    return rows

def live_group(pgid):
    return [v for v in processes().values() if v['pgid']==pgid and not v['state'].startswith('Z')]

def capture(child):
    value=processes().get(child.pid)
    if value is None or value['ppid']!=os.getpid() or value['pgid']!=child.pid or value['uid']!=os.geteuid() or os.getsid(child.pid)!=child.pid:
        raise RuntimeError('New session anchor identity unavailable')
    value['sid']=os.getsid(child.pid)
    return value

def verify(child,identity):
    # returncode changes only after our Popen is reaped. Never signal afterwards.
    if child.returncode is not None:raise RuntimeError('Anchor already reaped; refusing PID/PGID reuse')
    now=processes().get(child.pid)
    if now is None or any(now[k]!=identity[k] for k in ('pid','ppid','pgid','uid','start')) or os.getsid(child.pid)!=identity['sid'] or identity['pid']!=identity['pgid'] or identity['pid']!=identity['sid']:
        raise RuntimeError('Anchor ownership changed; refusing signals')
    if identity['ppid']!=os.getpid() or identity['uid']!=os.geteuid():raise RuntimeError('Anchor is not this process own child')
    return now

def guarded_signal(child,identity,sig):
    verify(child,identity)
    os.killpg(identity['pgid'],sig)

def send(fd,value):
    os.write(fd,(json.dumps(value,separators=(',',':'))+'\n').encode())

def receive(fd,buffer,timeout=.1):
    if not select.select([fd],[],[],timeout)[0]:return [],buffer,False
    data=os.read(fd,65536)
    if not data:return [],buffer,True
    buffer+=data;parts=buffer.split(b'\n');buffer=parts.pop()
    return [json.loads(line) for line in parts],buffer,False

def cleanup(child,identity,control,output,grace,kill_grace):
    verify(child,identity)
    before=live_group(identity['pgid']);others=[v for v in before if v['pid']!=child.pid]
    forced=False;signals=[]
    if others:
        guarded_signal(child,identity,signal.SIGTERM);signals.append('SIGTERM')
        deadline=time.monotonic()+grace
        while time.monotonic()<deadline:
            if not [v for v in live_group(identity['pgid']) if v['pid']!=child.pid]:break
            time.sleep(.05)
        remaining=[v for v in live_group(identity['pgid']) if v['pid']!=child.pid]
        if remaining:
            guarded_signal(child,identity,signal.SIGKILL);signals.append('SIGKILL');forced=True
    if not forced:
        # Anchor can be an unreaped zombie after an unexpected external death.
        if not verify(child,identity)['state'].startswith('Z'):
            try:send(control,{'action':'EXIT'})
            except BrokenPipeError:pass
    deadline=time.monotonic()+kill_grace
    while time.monotonic()<deadline and live_group(identity['pgid']):time.sleep(.05)
    remaining=live_group(identity['pgid'])
    if remaining:
        # An unresponsive anchor is also ours, held and never reaped.
        guarded_signal(child,identity,signal.SIGKILL);signals.append('SIGKILL');forced=True
        deadline=time.monotonic()+kill_grace
        while time.monotonic()<deadline and live_group(identity['pgid']):time.sleep(.05)
        remaining=live_group(identity['pgid'])
    report={'status':'PASS' if not remaining else 'FAIL','anchor':identity,'before':before,'remainingLive':remaining,'signals':signals,'forcedKill':forced,'groupLeaderHeldUntilVerifiedEmpty':True,'unrelatedSignals':0}
    write(Path(output)/'OWNED-SESSION-CLEANUP.json',report)
    if remaining:raise RuntimeError('Owned session still has live members; anchor intentionally not reaped')
    # With no live members left, reap only our anchor. No PGID signal after this.
    child.wait(timeout=kill_grace)
    return report

def run_owned(argv,output,max_wall,stopping=lambda:False,grace=180,kill_grace=10):
    output=Path(output);control_read,control_write=os.pipe();event_read,event_write=os.pipe()
    child=None;identity=None;buffer=b'';code=None;deadline_reached=False;interrupted=False;error=None;clean=None
    try:
        with (output/'client.log').open('x') as log:
            child=subprocess.Popen([sys.executable,'-I','-B',str(Path(__file__).resolve()),'--anchor','--control-fd',str(control_read),'--event-fd',str(event_write),'--grace',str(grace),'--kill-grace',str(kill_grace),'--output',str(output),'--',*argv],stdout=log,stderr=subprocess.STDOUT,start_new_session=True,pass_fds=(control_read,event_write))
        os.close(control_read);control_read=-1;os.close(event_write);event_write=-1
        start=time.monotonic();wall=time.time();ready=False
        while not ready:
            events,buffer,eof=receive(event_read,buffer)
            if eof:raise RuntimeError('Anchor exited before ownership handshake')
            ready=any(e.get('event')=='READY' for e in events)
            if time.monotonic()-start>10:raise RuntimeError('Anchor handshake timeout')
        identity=capture(child);write(output/'OWNED-SESSION.json',{'anchor':identity,'argv':argv,'protocol':'held session anchor; no descendant setsid/setpgid; parent-death pipe cleanup'})
        if stopping():interrupted=True
        else:send(control_write,{'action':'START'})
        while not interrupted and code is None:
            events,buffer,eof=receive(event_read,buffer)
            for event in events:
                if event.get('event')=='STARTED':write(output/'PROCESS.json',event)
                elif event.get('event')=='RESULT':code=event['returncode']
                elif event.get('event')=='ERROR':raise RuntimeError(event['error'])
            if eof:raise RuntimeError('Anchor died before releasing ownership')
            interrupted=bool(stopping());deadline_reached=(time.monotonic()-start>=max_wall or time.time()-wall>=max_wall)
            if deadline_reached:break
    except BaseException as exc:error=str(exc) or type(exc).__name__
    finally:
        try:
            if child is not None:
                if identity is None:
                    # No approved argv starts before successful ownership capture.
                    identity=capture(child)
                clean=cleanup(child,identity,control_write,output,grace,kill_grace)
        finally:
            # On a rejected identity, closing this pipe still lets our exact
            # anchor perform its own cleanup; never signal a mismatched PID.
            for fd in (control_read,control_write,event_read,event_write):
                if fd>=0:
                    try:os.close(fd)
                    except OSError:pass
    unexpected=bool(code is not None and clean and any(r['pid']!=identity['pid'] for r in clean['before']))
    report={'status':'PASS' if code==0 and not unexpected and not interrupted and not deadline_reached and not error and clean and not clean['forcedKill'] else 'FAIL','collectionExitCode':code,'unexpectedLiveAtCommandExit':unexpected,'deadlineReached':deadline_reached,'interrupted':interrupted,'error':error,'cleanup':clean}
    write(output/'OWNED-SESSION-RESULT.json',report)
    return report

def anchor_main(control,event,argv,output,grace,kill_grace):
    if os.getpid()!=os.getpgrp() or os.getpid()!=os.getsid(0):raise RuntimeError('Anchor must own fresh session and process group')
    signal.signal(signal.SIGTERM,lambda *_:None);signal.signal(signal.SIGINT,lambda *_:None)
    send(event,{'event':'READY'});buffer=b'';child=None;sent=False
    while True:
        commands,buffer,eof=receive(control,buffer)
        if eof:
            # Parent writer is CLOEXEC and is never inherited by the command.
            # This process is still its own live group leader: PID reuse is impossible.
            own=os.getpid();os.killpg(own,signal.SIGTERM);deadline=time.monotonic()+grace
            while time.monotonic()<deadline:
                if child is not None:child.poll()
                if not [r for r in live_group(own) if r['pid']!=own]:break
                time.sleep(.05)
            remaining=[r for r in live_group(own) if r['pid']!=own]
            write(Path(output)/'PARENT-DEATH-CLEANUP.json',{'status':'FORCED_GROUP_KILL' if remaining else 'PASS','anchorPID':own,'remainingBeforeKill':remaining})
            if remaining:os.killpg(own,signal.SIGKILL)
            return 1
        for command in commands:
            if command['action']=='START':
                if child is not None:raise RuntimeError('Duplicate START')
                env=dict(os.environ,METAXY_QA_OWNED_PGID=str(os.getpid()))
                child=subprocess.Popen(argv,env=env,close_fds=True)
                send(event,{'event':'STARTED','actualCommandPID':child.pid,'ownedProcessGroup':os.getpgrp(),'sessionAnchorPID':os.getpid(),'parentPID':os.getpid(),'startIdentity':processes().get(child.pid),'argv':argv})
            elif command['action']=='EXIT':
                if [r for r in live_group(os.getpgrp()) if r['pid']!=os.getpid()]:raise RuntimeError('Refusing EXIT with live descendants')
                return 0
            else:raise RuntimeError('Unknown anchor command')
        if child is not None and not sent and child.poll() is not None:
            send(event,{'event':'RESULT','returncode':child.returncode});sent=True

def anchor(control,event,argv,output,grace,kill_grace):
    try:return anchor_main(control,event,argv,output,grace,kill_grace)
    except BaseException as error:
        # An event-pipe failure or another unexpected anchor exception must not
        # bypass parent-death cleanup. We are still our own live session leader.
        own=os.getpid()
        if os.getpgrp()!=own or os.getsid(0)!=own:raise
        signal.signal(signal.SIGTERM,lambda *_:None)
        os.killpg(own,signal.SIGTERM)
        remaining=None;deadline=time.monotonic()+grace
        try:
            while time.monotonic()<deadline:
                remaining=[r for r in live_group(own) if r['pid']!=own]
                if not remaining:break
                time.sleep(.05)
        except BaseException:remaining=None
        try:write(Path(output)/'ANCHOR-ERROR-CLEANUP.json',{'status':'FORCED_GROUP_KILL' if remaining is None or remaining else 'PASS','error':str(error),'anchorPID':own,'remainingBeforeKill':remaining})
        finally:
            if remaining is None or remaining:os.killpg(own,signal.SIGKILL)
        return 1

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--anchor',action='store_true',required=True);p.add_argument('--control-fd',type=int,required=True);p.add_argument('--event-fd',type=int,required=True);p.add_argument('--grace',type=float,required=True);p.add_argument('--kill-grace',type=float,required=True);p.add_argument('--output',type=Path,required=True);p.add_argument('argv',nargs=argparse.REMAINDER);a=p.parse_args();argv=a.argv[1:] if a.argv[:1]==['--'] else a.argv
    raise SystemExit(anchor(a.control_fd,a.event_fd,argv,a.output,a.grace,a.kill_grace))
