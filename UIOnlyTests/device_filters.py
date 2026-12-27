"""Run at package root: python3 UIOnlyTests/device_filters.py /new/output/dir.
--observe replays only the cross-version steps on an unmodified old app copy.
"""
import argparse, os, pathlib, platform, subprocess, tempfile
P = pathlib.Path
parser = argparse.ArgumentParser()
parser.add_argument('output',type=P)
parser.add_argument('--observe',action='store_true')
args = parser.parse_args()
root, here, out = P.cwd(), P(__file__).resolve().parent, args.output.resolve()
assert (root/'Sources/App/AppModel.swift').is_file() and os.geteuid() != 0
out.mkdir(parents=True, exist_ok=False)
with tempfile.TemporaryDirectory(dir=out,prefix='wc-device-') as work, \
     tempfile.TemporaryDirectory(dir='/private/tmp',prefix='wc-compile-') as tmp:
    # Only the compiler needs a short temporary path. A library under /tmp can
    # enumerate as /private/tmp, which is deliberately outside checked(root:).
    t=P(work)
    assert t.resolve()==t and not t.is_relative_to('/private/tmp'), 'Use a normal, local output directory outside /tmp'
    home=t/'.scratch/preview-home'
    home.mkdir(parents=True)
    env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=tmp+'/')
    env.pop('CODEX_HOME',None)
    env.pop('ICON_REPORT',None)
    scratch=P(env.get('SWIFT_SCRATCH_PATH',P(tmp)/'build')).resolve()
    def run(*cmd,cwd=root):
        subprocess.run(cmd,env=env,cwd=cwd,check=True)
    run('swift','build','-j','1','--scratch-path',scratch,'--target','SyncCore')
    b=(scratch/'debug').resolve()
    objects=[p for name in ['SyncCore','ImporterKit','CZstd'] for p in (b/(name+'.build')).rglob('*.o')]
    app=[p for p in sorted((root/'Sources/App').glob('*.swift')) if p.name not in ('AIConversationSyncApp.swift','ReaderCheck.swift')]
    flags=['-DDEVICE_OBSERVE'] if args.observe else []
    binary=t/('filter-'+t.name)
    run('swiftc','-j','1','-whole-module-optimization','-Onone','-DDEBUG','-parse-as-library',*flags,
        '-target',platform.machine()+'-apple-macosx13.0','-I',b/'Modules',
        '-Xcc','-fmodule-map-file='+str(b/'CZstd.build/module.modulemap'),
        '-Xcc','-fmodule-map-file='+str(root/'Sources/CSQLite/module.modulemap'),
        *objects,*app,here/'DeviceFilters.swift','-o',binary)
    (t/'Resources').symlink_to(root/'Resources')
    run(binary,out,cwd=t)
    if not args.observe:
        target=out/'original-source-check'
        target.mkdir()
        # The existing source checks run unmodified under another, clean test HOME.
        source_home=t/'original' / '.scratch/preview-home'
        source_home.mkdir(parents=True)
        env.update(HOME=str(source_home), CFFIXED_USER_HOME=str(source_home))
        run(binary,'--render-fixtures','Resources/icon.png','--source-check',target,cwd=t)
