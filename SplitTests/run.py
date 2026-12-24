"""Run from the package root with an empty scratch directory as argument."""
import os, pathlib, shutil, subprocess, sys
d = pathlib.Path(sys.argv[1]).resolve()
assert d.is_dir() and not list(d.iterdir())
for path in ["Sources", "Resources", "ImporterKit/Sources"]:
    shutil.copytree(path, d / path)
for path in ["Package.swift", "ImporterKit/Package.swift"]:
    shutil.copy(path, d / path)
app = d / "Sources/App"
shutil.copy("SplitTests/Check.swift", app)
split = app / "LibrarySplit.swift"
split.write_text(split.read_text().replace("UserDefaults = .standard", "UserDefaults = .splitTest"))
fixture = app / "RenderFixtures.swift"
s = fixture.read_text()
a = s.index("    for name in continuationCheck ? ")
b = s.index("        let dark = name.hasPrefix(\"Dark\")", a)
s = s[:a] + """    for name in ["Library","Narrow","DarkNarrow"] {
        UserDefaults.splitTest.removeObject(forKey: LibrarySplit.key)
""" + s[b:]
s = s.replace("        let bitmap =", "        checkSplit(host, model, name)\n        let bitmap =")
fixture.write_text(s)
home = d / ".scratch/preview-home"
home.mkdir(parents=True)
(d / "out").mkdir()
subprocess.run(["swift","build","--product","AIConversationSync","-j","3"],cwd=d,check=True)
subprocess.run([".build/debug/AIConversationSync","--render-fixtures","Resources/icon.png",str(d/"out")],
               env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home)), cwd=d,check=True)
