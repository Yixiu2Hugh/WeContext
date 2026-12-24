"""Run from the package root with an empty scratch directory as argument.
Copies the sources into scratch, injects the UI check, builds there and runs it under an isolated HOME.
The shared tree's .build and the real user defaults are never touched."""
import os, pathlib, shutil, subprocess, sys

d = pathlib.Path(sys.argv[1]).resolve()
assert d.is_dir() and not list(d.iterdir())
for path in ["Sources", "Resources", "ImporterKit/Sources"]:
    shutil.copytree(path, d / path)
for path in ["Package.swift", "ImporterKit/Package.swift"]:
    shutil.copy(path, d / path)
app = d / "Sources/App"
shutil.copy("UIOnlyTests/Check.swift", app)
root_view = app / "RootView.swift"
root_view.write_text(root_view.read_text().replace("private struct SessionCell: View {", "struct SessionCell: View {"))
entry = app / "AIConversationSyncApp.swift"
entry.write_text(entry.read_text().replace(
    'if CommandLine.arguments.contains("--render-fixtures")',
    'if CommandLine.arguments.contains("--ui-only") { try! UICheck.main(); return }\n        if CommandLine.arguments.contains("--render-fixtures")'))
home = d / ".scratch/preview-home"
home.mkdir(parents=True)
(d / "out").mkdir()
subprocess.run(["swift", "build", "--product", "AIConversationSync", "-j", "3"], cwd=d, check=True)
subprocess.run([".build/debug/AIConversationSync", "--ui-only", "Resources/icon.png", str(d / "out")],
               env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home)), cwd=d, check=True)
