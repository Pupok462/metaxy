#!/usr/bin/env python3
"""Write explicit reviewed QA binding; hashes files, never queries/loads HAL."""
import argparse,hashlib,importlib.util,json,sys
from build_qa_clients import validate_build_inputs
from pathlib import Path
from matched_cpu import METHOD
HERE=Path(__file__).resolve().parent
KEYS=('sourceManifestSha256','binarySha256','bundleTreeSha256','packageSha256')
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def main():
    p=argparse.ArgumentParser(description=__doc__)
    for n in ('source-tree','source-manifest','native-bundle','package','qa-build','native-tools','reviewed-identity','output'):p.add_argument('--'+n,type=Path,required=True)
    a=p.parse_args()
    if a.output.exists():p.error('New config path required')
    if a.output.resolve()==HERE or HERE in a.output.resolve().parents:p.error('Config must stay outside maintained QA source')
    expected=json.loads(a.reviewed_identity.read_text())
    if set(expected)!=set(KEYS) or any(not isinstance(v,str) or len(v)!=64 or any(c not in '0123456789abcdef' for c in v) for v in expected.values()):p.error('Reviewed identity must contain exactly four lowercase SHA256 fields')
    tree=a.source_tree.resolve();tools=a.native_tools.resolve();qa=a.qa_build.resolve()
    if tree==a.output.resolve() or tree in a.output.resolve().parents:p.error('Config must stay outside canonical source tree')
    paths=dict(sourceTree=tree,sourceManifest=a.source_manifest.resolve(),nativeBundle=a.native_bundle.resolve(),package=a.package.resolve(),nativeBench=tree/'tools/native_bench.py',buildModule=tree/'build.py',metrics=tools/'NativeMetrics',suite=qa/'NativeSuiteLongTimedGuard',latency=qa/'NativeLatencyTimedGuard',inventory=qa/'NativeInventoryWatch')
    regression={k:tools/n for k,n in [('probe','NativeProbe'),('crash','NativeCrash'),('conversion','NativeConversion')]}
    if sha(paths['sourceManifest'])!=expected['sourceManifestSha256'] or sha(paths['package'])!=expected['packageSha256']:p.error('Reviewed source/package identity differs')
    source_rows=json.loads(paths['sourceManifest'].read_text())['files']
    source_hashes={r['path']:r['sha256'] for r in source_rows}
    if len(source_hashes)!=len(source_rows):p.error('Duplicate source manifest paths')
    for row in source_rows:
        relative=Path(row['path'])
        if relative.is_absolute() or '..' in relative.parts or sha(tree/relative)!=row['sha256']:p.error('Source manifest entry differs')
    if source_hashes.get('build.py')!=sha(tree/'build.py'):p.error('Canonical build module must be pinned in source manifest')
    spec=importlib.util.spec_from_file_location('qa_configure_builder',tree/'build.py');builder=importlib.util.module_from_spec(spec)
    previous_bytecode=sys.dont_write_bytecode;sys.dont_write_bytecode=True
    try:
        spec.loader.exec_module(builder)
        if builder.ROOT.resolve()!=tree or builder.sources()!=json.loads(paths['sourceManifest'].read_text()):p.error('Exact source inventory/provenance differs')
    except (RuntimeError,ValueError,OSError) as e:p.error('Exact source inventory refused: '+str(e))
    finally:sys.dont_write_bytecode=previous_bytecode
    build=json.loads((qa/'FinalQABuildReport.json').read_text())
    if build['status']!='PASS':p.error('QA build must pass')
    if {r['name'] for r in build['clients']}!={'NativeSuiteLongTimedGuard','NativeLatencyTimedGuard','NativeInventoryWatch'} or len(build['clients'])!=3:p.error('Complete unique final QA clients required')
    try:validate_build_inputs(build,tree,HERE)
    except (ValueError,OSError) as e:p.error(str(e))
    for row in build['inputs']:
        if source_hashes.get(str(Path(row['path']).relative_to(tree)))!=row['sha256']:p.error('QA input omitted from reviewed source manifest')
    for row in build['clients']:
        if row.get('exitCode')!=0:p.error('QA client compilation did not pass')
        if sha(qa/row['name'])!=row['binarySha256']:p.error('QA build binary changed')
    files=set(x for x in HERE.rglob('*') if x.is_file() and '__pycache__' not in x.parts)
    files.update(paths[k] for k in ('nativeBench','buildModule','metrics','suite','latency','inventory'));files.update(regression.values())
    config={'schemaVersion':1,'cpuMethod':METHOD,**{k:str(v) for k,v in paths.items()},'expected':expected,'regressionTools':{k:str(v) for k,v in regression.items()},'qaInputs':[{'path':str(x),'sha256':sha(x)} for x in sorted(files)]}
    a.output.parent.mkdir(parents=True,exist_ok=True)
    with a.output.open('x') as f:json.dump(config,f,indent=2);f.write('\n')
if __name__=='__main__':main()
