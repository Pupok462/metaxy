#!/usr/bin/env python3
"""Bounded offline controls. No compiler, native process, HAL or audio invocation."""
import argparse,ast,copy,hashlib,importlib.util,json,subprocess,sys,tempfile
from pathlib import Path
from unittest.mock import patch
HERE=Path(__file__).resolve().parent
sys.dont_write_bytecode=True

def module(name):
    spec=importlib.util.spec_from_file_location('qa_test_'+name,HERE/(name+'.py'));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def main():
    p=argparse.ArgumentParser();p.add_argument('--approved-assets',type=Path,required=True);p.add_argument('--output',type=Path,required=True);a=p.parse_args()
    a.output=a.output.resolve()
    if a.output.exists():p.error('New output required')
    a.output.mkdir(parents=True);checks=[]
    def check(label,value):
        if not value:raise AssertionError(label)
        checks.append({'id':label,'status':'PASS'})
    def refuses(label,call):
        try:call()
        except (ValueError,RuntimeError,KeyError):check(label,True)
        else:check(label,False)
    def forbidden(*args,**kwargs):raise AssertionError('Unexpected subprocess/native call')
    with patch.object(subprocess,'run',forbidden),patch.object(subprocess,'Popen',forbidden),patch.object(subprocess,'check_output',forbidden):
        expected=json.loads((HERE/'TestedDerivedSources.json').read_text())['files']
        expected.update(json.loads((HERE/'MatchedMethodSources.json').read_text())['files'])
        for n,h in expected.items():check('tested-source-'+n,hashlib.sha256((HERE/n).read_bytes()).hexdigest()==h)
        def funcs(p):return {n.name:ast.dump(n,include_attributes=False) for n in ast.parse(p.read_text()).body if isinstance(n,(ast.FunctionDef,ast.ClassDef))}
        for n in ['run_acceptance','run_native_regression','run_pipeline','evaluate','coverage_accounting','owned_session','rss_accounting']:
            before=funcs(a.approved_assets/(n+'.py'));after=funcs(HERE/(n+'.py'))
            if n=='run_acceptance':
                for key in ['configure','verify_frozen_inputs','main','phase']:before.pop(key);after.pop(key)
            if n=='evaluate':before.pop('evaluate');after.pop('evaluate')
            check('functional-AST-'+n,before==after)
        A=module('run_acceptance');refuses('no-implicit-config',lambda:A.configure())
        p=module('run_pipeline');check('full-duration-plan',p.plan()[-1]['maximumSeconds']==50400)
        check('hour-and-8h-preserved',[r['duration'] for r in A.plan('acceptance')]==[3600,3600,3600,3600,120,28800])
        e=module('evaluate')
        defaults={'defaultInputUID':'i','defaultOutputUID':'BuiltInSpeakerDevice','defaultSystemOutputUID':'BuiltInSpeakerDevice'}
        s=dict(readOnly=True,devicesComplete=True,processesComplete=True,defaultsComplete=True,detailsComplete=True,**defaults,devices=[dict(id=1,uid=A.NATIVE_UID,runningKnown=True,running=0),dict(id=2,uid='BuiltInSpeakerDevice',runningKnown=True,running=0)],processes=[])
        e.n09_activity(s,None,defaults);check('n09-known-idle',True)
        for label,change in [('unknown-device',lambda x:x['devices'][0].update(runningKnown=False)),('default-drift',lambda x:x.update(defaultInputUID='changed')),('unowned-native-active',lambda x:x['devices'][0].update(running=1))]:
            bad=copy.deepcopy(s);change(bad);refuses(label,lambda:e.n09_activity(bad,None,defaults))
        build=module('build_qa_clients');commands=build.commands(Path('/synthetic/source'),Path('/synthetic/output'),'clang','sdk');check('direct-build-three',len(commands)==3 and all('derive_' not in ' '.join(c) for c in commands.values()))
        runner=module('run_owned_pipeline')
        launch_source=a.output/'launch-source';launch_source.mkdir();launch_config=a.output/'launch-config.json';launch_config.write_text(json.dumps({'sourceTree':str(launch_source)}))
        for status,expected_rc in [('PASS',0),('FAIL',1)]:
            out=a.output/('mock-owned-'+status)
            with patch.object(sys,'argv',['runner','--config',str(launch_config),'--output',str(out),'--execute','--authorize-synthetic']),patch.object(runner,'run_owned',return_value={'status':status}) as owned,patch.object(runner.os,'geteuid',return_value=501):
                check('owned-terminal-'+status,runner.main()==expected_rc);check('owned-bound-'+status,owned.call_args.args[2]==57600)
        for label,uid,output in [('root',0,a.output/'no-root'),('source-output',501,launch_source/'results'),('qa-output',501,HERE/'never-created-results')]:
            with patch.object(sys,'argv',['runner','--config',str(launch_config),'--output',str(output),'--execute','--authorize-synthetic']),patch.object(runner.os,'geteuid',return_value=uid),patch.object(runner,'run_owned',side_effect=AssertionError('No child may launch')):
                try:runner.main()
                except SystemExit as ex:check('launcher-refuse-'+label,ex.code==2 and not output.exists())
                else:check('launcher-refuse-'+label,False)
    # Filesystem-only synthetic binding controls. No binaries are executed.
    cfg=module('configure');fixture=a.output/'binding-fixture';fixture.mkdir();tree=fixture/'source';tree.mkdir();(tree/'tools').mkdir();(tree/'include').mkdir();qsource=tree/'qa';qsource.mkdir();
    for name in ['Core.hpp','ProbeHAL.hpp','ProbeSupport.hpp']:(tree/'include'/name).write_text('// fixture header\n')
    for name in [n+'.cpp' for n in build.CLIENTS]+['QACoverage.hpp','ProbeHALQA.hpp','build_qa_clients.py']:(qsource/name).write_text('// fixture source\n')
    qa=fixture/'build';qa.mkdir();nt=fixture/'tools';nt.mkdir()
    for name in ['build.py','tools/native_bench.py']:(tree/name).write_text('# synthetic fixture\n')
    (tree/'build.py').write_bytes((a.approved_assets/'frozen-source/build.py').read_bytes());(tree/'resources').mkdir();(tree/'resources/provenance.json').write_text('{}')
    (tree/'resources/provenance.json').write_text(json.dumps({'files':[{'pattern':str(x.relative_to(tree)),'origin':'synthetic fixture','license':'test'} for x in sorted(tree.rglob('*')) if x.is_file()]}))
    spec=importlib.util.spec_from_file_location('fixture_canonical_builder',tree/'build.py');fixture_builder=importlib.util.module_from_spec(spec);spec.loader.exec_module(fixture_builder)
    package=fixture/'package';package.write_bytes(b'synthetic package')
    sha=lambda x:hashlib.sha256(x.read_bytes()).hexdigest()
    manifest=fixture/'SourceManifest.json';manifest.write_text(json.dumps(fixture_builder.sources()))
    names=['NativeSuiteLongTimedGuard','NativeLatencyTimedGuard','NativeInventoryWatch']
    for name in names:(qa/name).write_bytes(b'non-executable synthetic client')
    for name in ['NativeMetrics','NativeProbe','NativeCrash','NativeConversion']:(nt/name).write_bytes(b'non-executable synthetic tool')
    buildreport=qa/'FinalQABuildReport.json';rows=build.snapshot(tree,qsource);build_value={'status':'PASS','sourceTree':str(tree),'qaSource':str(qsource),'inputs':rows,'inputsBefore':rows,'inputsAfter':rows,'inputDigest':build.digest(rows),'clients':[{'name':n,'exitCode':0,'binarySha256':sha(qa/n)} for n in names]};buildreport.write_text(json.dumps(build_value))
    identity=fixture/'reviewed.json';identity_value=dict(sourceManifestSha256=sha(manifest),packageSha256=sha(package),binarySha256='a'*64,bundleTreeSha256='b'*64);identity.write_text(json.dumps(identity_value))
    counter=[0]
    def bind(reject=False,output_override=None):
        counter[0]+=1;out=output_override or fixture/('config'+str(counter[0])+'.json')
        argv=['configure','--source-tree',str(tree),'--source-manifest',str(manifest),'--package',str(package),'--native-bundle',str(fixture/'not-read-installed-bundle'),'--qa-build',str(qa),'--native-tools',str(nt),'--reviewed-identity',str(identity),'--output',str(out)]
        with patch.object(sys,'argv',argv),patch.object(cfg,'HERE',qsource):
            try:cfg.main()
            except SystemExit as e:
                if reject and e.code==2:return True
                raise
        return out.exists() and not reject
    check('explicit-reviewed-binding',bind())
    check('config-refuse-source-output',bind(True,tree/'config.json'))
    check('config-refuse-qa-output',bind(True,qsource/'config.json'))
    for label,target in [('source',tree/'build-output'),('qa',qsource/'build-output')]:
        with patch.object(build,'HERE',qsource),patch.object(sys,'argv',['build','--source-tree',str(tree),'--output',str(target)]),patch.object(subprocess,'check_output',side_effect=AssertionError('No compiler lookup allowed')):
            try:build.main()
            except SystemExit as ex:check('build-refuse-'+label+'-output',ex.code==2 and not target.exists())
            else:check('build-refuse-'+label+'-output',False)
    for label,link in [('added-source',False),('added-symlink',True)]:
        extra=tree/'extra-source.hpp'
        if link:extra.symlink_to(tree/'include/Core.hpp')
        else:extra.write_text('// unmanifested fixture')
        check('config-refuse-'+label,bind(True))
        with patch.multiple(A,QA_INPUTS=[],SUITE=qa/names[0],LATENCY=qa/names[1],SOURCE_MANIFEST=manifest,SOURCE=sha(manifest),SOURCE_TREE=tree,builder=fixture_builder):
            refuses('collection-refuse-'+label,A.verify_frozen_inputs)
        extra.unlink()
    identity.write_text(json.dumps({}));check('reject-missing-reviewed-identity',bind(True));identity.write_text(json.dumps(identity_value))
    (qa/names[0]).write_bytes(b'changed');check('reject-changed-QA-binary',bind(True));(qa/names[0]).write_bytes(b'non-executable synthetic client')
    incomplete=copy.deepcopy(build_value);incomplete['clients'].pop();buildreport.write_text(json.dumps(incomplete));check('reject-incomplete-QA-build',bind(True));buildreport.write_text(json.dumps(build_value))
    for label,mutate in [
        ('empty-inputs',lambda b:b.update(inputs=[])),
        ('missing-input',lambda b:b['inputs'].pop()),
        ('duplicate-input',lambda b:b['inputs'].append(b['inputs'][0])),
        ('wrong-tree',lambda b:b.update(sourceTree=str(fixture/'other'))),
        ('foreign-input-path',lambda b:b['inputs'][0].update(path=str(fixture/'foreign'))),
        ('pre-post-drift',lambda b:b['inputsBefore'][0].update(sha256='0'*64)),
        ('digest-drift',lambda b:b.update(inputDigest='0'*64)),
        ('failed-client',lambda b:b['clients'][0].update(exitCode=1))]:
        bad=json.loads(json.dumps(build_value));mutate(bad);buildreport.write_text(json.dumps(bad));check('reject-'+label,bind(True))
    buildreport.write_text(json.dumps(build_value))
    refuses('reject-foreign-QA-root',lambda:build.snapshot(tree,HERE))
    # Real main flow with mocked compiler only: mutate input during a mocked compile.
    for changed in (False,True):
        bout=fixture/('mock-compile-drift' if changed else 'mock-compile-stable')
        original=(qsource/'QACoverage.hpp').read_bytes()
        def fake_compile(cmd,**kwargs):
            Path(cmd[-1]).write_bytes(b'mock binary')
            if changed:(qsource/'QACoverage.hpp').write_bytes(b'changed during mock compile')
            return subprocess.CompletedProcess(cmd,0,'','')
        with patch.object(build,'HERE',qsource),patch.object(sys,'argv',['build','--source-tree',str(tree),'--output',str(bout)]),patch.object(subprocess,'check_output',return_value='mock'),patch.object(subprocess,'run',side_effect=fake_compile):
            rc=build.main()
        actual=json.loads((bout/'FinalQABuildReport.json').read_text())
        check('mock-build-'+('drift-refused' if changed else 'stable-pass'),rc==(1 if changed else 0) and actual['status']==('FAIL' if changed else 'PASS'))
        (qsource/'QACoverage.hpp').write_bytes(original)
    saved_manifest=manifest.read_bytes();omitted=json.loads(saved_manifest);omitted['files']=[r for r in omitted['files'] if r['path']!='qa/QACoverage.hpp'];manifest.write_text(json.dumps(omitted));updated=dict(identity_value,sourceManifestSha256=sha(manifest));identity.write_text(json.dumps(updated));check('reject-QA-input-not-in-reviewed-manifest',bind(True));manifest.write_bytes(saved_manifest);identity.write_text(json.dumps(identity_value))
    (tree/'build.py').write_text('# changed');check('reject-canonical-source-drift',bind(True))
    result={'status':'PASS','audioStarted':False,'nativeProcesses':0,'compiles':0,'checks':checks}
    (a.output/'Controls.json').write_text(json.dumps(result,indent=2)+'\n');print(json.dumps({'status':'PASS','checks':len(checks)}))
if __name__=='__main__':main()
