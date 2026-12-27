"""From a dedicated source copy, run python3 UIOnlyTests/review.py /path/to/new-evidence.
Build serially. App sources stay untouched. Check.swift uses the same SessionCell visibility
adjustment as run.py. All temporary preferences, mocks, and test output stay in scratch.
"""
import os, pathlib, subprocess, sys, tempfile
P = pathlib.Path
root = P.cwd()
assert (root / 'UIOnlyTests/Review.swift').is_file()
out = P(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=False)
modes = sys.argv[2:] or ['scenes','ui','memory','keyboard','regression']
with tempfile.TemporaryDirectory(prefix='wc-ui-', dir='/private/tmp') as work:
    d = P(work)
    home = d/'.scratch/preview-home'
    home.mkdir(parents=True)
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=work+'/', WECONTEXT_SHEET_ONLY='1')
    env.pop('CODEX_HOME',None)
    env.pop('ICON_REPORT',None)
    def run(*args,cwd=root):
        subprocess.run(args, cwd=cwd, env=env, check=True)
    scratch = P(env.get('SWIFT_SCRATCH_PATH', d/'build')).resolve()
    run('swift','build','--scratch-path',scratch,'-j','1','--product','AIConversationSync')
    b = (scratch/'debug').resolve()
    app = root/'Sources/App'
    files = []
    for f in sorted(app.glob('*.swift')):
        if f.name == 'AIConversationSyncApp.swift':
            continue
        if f.name == 'RootView.swift':
            (d/f.name).write_text(f.read_text().replace('private struct SessionCell:', 'struct SessionCell:'))
            f = d/f.name
        files.append(f)
    (d/'MemoryCheck.swift').write_text((root/'MemoryUITests/Check.swift').read_text().replace('@main @MainActor enum MemoryCheck','@MainActor enum MemoryCheck'))
    objects = [p for module in ['SyncCore','ImporterKit','CZstd'] for p in (b/(module+'.build')).rglob('*.o')]
    extra = ['-DUI_REGRESSION'] if 'regression' in modes else []
    run('swiftc','-j','1','-whole-module-optimization','-Onone','-DDEBUG','-parse-as-library',*extra,
        '-target',os.uname().machine+'-apple-macosx13.0','-I',b/'Modules',
        '-Xcc','-fmodule-map-file='+str(b/'CZstd.build/module.modulemap'),
        '-Xcc','-fmodule-map-file='+str(root/'Sources/CSQLite/module.modulemap'),
        *objects,*files,root/'UIOnlyTests/Check.swift',d/'MemoryCheck.swift',root/'UIOnlyTests/Review.swift','-o',d/'review')
    (d/'Resources').symlink_to(root/'Resources')
    for mode in modes:
        target = out/mode
        target.mkdir()
        if mode == 'memory':
            (d/'out').mkdir()
            run(d/'review','--memory-offscreen',cwd=d)
            for f in (d/'out').glob('*.png'):
                f.rename(target/f.name)
        else:
            run(d/'review',mode,'Resources/icon.png',target,cwd=d)
