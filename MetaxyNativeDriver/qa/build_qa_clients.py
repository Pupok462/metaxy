#!/usr/bin/env python3
"""Build original final QA clients directly, without loading audio or patch stacks."""
import argparse,hashlib,json,subprocess
from pathlib import Path
HERE=Path(__file__).resolve().parent
CLIENTS=('NativeSuiteLongTimedGuard','NativeLatencyTimedGuard','NativeInventoryWatch')
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def expected_inputs(tree,qa_root):
    tree=tree.resolve();qa_root=qa_root.resolve()
    if qa_root!=tree/'qa' or (tree/'qa').is_symlink():raise ValueError('QA source must be selected source-tree/qa')
    required=[qa_root/(n+'.cpp') for n in CLIENTS]+[qa_root/'QACoverage.hpp',qa_root/'ProbeHALQA.hpp',qa_root/'build_qa_clients.py']+[tree/'include'/n for n in ('Core.hpp','ProbeHAL.hpp','ProbeSupport.hpp')]
    paths=sorted(set(required+list(qa_root.rglob('*.cpp'))+list(qa_root.rglob('*.hpp'))+list((tree/'include').rglob('*.hpp'))))
    for x in paths:
        if not x.is_file() or x.resolve()!=x or tree not in x.parents:raise ValueError('Missing, linked or foreign QA build input: '+str(x))
    return paths

def snapshot(tree,qa_root):return [{'path':str(x),'sha256':sha(x)} for x in expected_inputs(tree,qa_root)]
def digest(rows):return hashlib.sha256(json.dumps(rows,sort_keys=True,separators=(',',':')).encode()).hexdigest()

def validate_build_inputs(build,tree,qa_root):
    current=snapshot(tree,qa_root)
    if build.get('sourceTree')!=str(tree.resolve()) or build.get('qaSource')!=str(qa_root.resolve()):raise ValueError('QA build source tree differs')
    if any(build.get(k)!=current for k in ('inputs','inputsBefore','inputsAfter')):raise ValueError('QA build exact input set/content differs')
    if build.get('inputDigest')!=digest(current):raise ValueError('QA build input digest differs')

def commands(tree,out,compiler,sdk):
    return {name:[compiler,'-std=c++20','-O2','-Wall','-Wextra','-Werror','-arch','arm64','-mmacosx-version-min=15.0','-isysroot',sdk,'-I',str(tree/'include'),str(HERE/(name+'.cpp')),'-framework','CoreAudio','-framework','CoreFoundation','-o',str(out/name)] for name in CLIENTS}
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--source-tree',type=Path,required=True);p.add_argument('--output',type=Path,required=True);a=p.parse_args()
    tree=a.source_tree.resolve();out=a.output.resolve()
    if out.exists():p.error('New output required; prior evidence is immutable')
    if out==tree or tree in out.parents or out==HERE or HERE in out.parents:p.error('Build output must be outside source tree')
    try:before=snapshot(tree,HERE)
    except ValueError as e:p.error(str(e))
    compiler=subprocess.check_output(['xcrun','--find','clang++'],text=True).strip();sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
    out.mkdir(parents=True);reports=[];failure=None
    try:
        for name,cmd in commands(tree,out,compiler,sdk).items():
            r=subprocess.run(cmd,capture_output=True,text=True,timeout=180)
            (out/(name+'.stdout')).write_text(r.stdout);(out/(name+'.stderr')).write_text(r.stderr)
            reports.append({'name':name,'command':cmd,'exitCode':r.returncode,'binarySha256':sha(out/name) if r.returncode==0 else None})
            if r.returncode:raise RuntimeError('Compile failed: '+name)
    except Exception as e:failure=str(e)
    after=None
    try:
        after=snapshot(tree,HERE)
        if after!=before:raise ValueError('QA inputs changed during build')
    except Exception as e:failure=str(e) if failure is None else failure+'; '+str(e)
    report={'sourceTree':str(tree),'qaSource':str(HERE),'inputsBefore':before,'inputsAfter':after,'inputDigest':digest(before),'status':'FAIL' if failure else 'PASS','failure':failure,'audioStarted':False,'inputs':before,'clients':reports}
    (out/'FinalQABuildReport.json').write_text(json.dumps(report,indent=2)+'\n')
    return 1 if failure else 0
if __name__=='__main__':raise SystemExit(main())
