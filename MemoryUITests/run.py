"""Run with Python 3.11+ from the package root and an empty temporary directory. Append --sheet-only for layout checks."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tomllib

root = Path(sys.argv[1]).resolve()
assert root.is_relative_to("/private/tmp") or root.is_relative_to("/Users/Shared")
assert root.is_dir() and not list(root.iterdir())
for path in ["Sources", "Resources", "ImporterKit/Sources"]:
    shutil.copytree(path, root / path)
for path in ["Package.swift", "ImporterKit/Package.swift"]:
    shutil.copy(path, root / path)
app = root / "Sources/App"
shutil.copy("MemoryUITests/Check.swift", app)
entry = app / "AIConversationSyncApp.swift"
source = entry.read_text()
assert source.count("@main") == 1
entry.write_text(source.replace("@main", ""))
home = root / ".scratch/preview-home"
home.mkdir(parents=True)
out = root / "out"
out.mkdir()
env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
env.pop("CODEX_HOME", None)
sheet_only = sys.argv[2:] == ["--sheet-only"]
env["WECONTEXT_SHEET_ONLY"] = "1" if sheet_only else "0"
subprocess.run(["swift", "build", "--product", "AIConversationSync", "-j", "3"], cwd=root, env=env, check=True)
subprocess.run([".build/debug/AIConversationSync", "--memory-offscreen"], cwd=root, env=env, check=True)
if sheet_only:
    sys.exit(0)
endpoint = "http://127.0.0.1:19327/mcp"
for name in ["WorkBuddy", "Codex", "Doubao", "DoubaoWork"]:
    path = home / name
    data = path.read_text()
    headers = {"Authorization": "Bearer fixture-" + name}
    if name == "Codex":
        assert tomllib.loads(data) == {"mcp_servers": {"wecontext": {"url": endpoint, "http_headers": headers}}}
    elif name == "WorkBuddy":
        assert json.loads(data) == {"mcpServers": {"wecontext": {"type": "streamableHttp", "url": endpoint, "headers": headers}}}
        entry = home / "entry"
        fragment = entry.read_text()
        expected = json.loads(data)["mcpServers"]
        assert json.loads("{" + fragment + "}") == expected
        old = {"other": {"command": "fixture"}}
        merged = json.loads('{"mcpServers": {' + json.dumps(old)[1:-1] + "," + fragment + '}}')
        assert merged == {"mcpServers": {**old, **expected}}
        entry.unlink()
        print("PASS WorkBuddy entry preserves existing service")
    else:
        assert data.splitlines() == [endpoint, "Authorization", headers["Authorization"]]
    path.unlink()
    print("PASS", name, "configuration")

import hashlib
import zipfile
payload = (home / "payload.md").read_bytes()
assert hashlib.sha256(payload).hexdigest() == "9ab9b450350710088643265c08c555acda100292d4f263e73be982769bff199a"
with zipfile.ZipFile(home / "export.zip") as archive:
    assert archive.namelist() == ["wecontext-recall/SKILL.md"]
    assert archive.read(archive.namelist()[0]) == payload
print("PASS approved v2 and export byte parity")
