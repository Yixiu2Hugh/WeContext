"""Run from the package root with a new scratch directory. No real host, library, keychain or release endpoint."""
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import uuid

src = Path.cwd()
work = Path(sys.argv[1]).resolve()
assert not work.exists(), "Use an unused directory for each run."
work.mkdir(mode=0o700, parents=True)
os.umask(0o077)
home = work / ".scratch/preview-home"
home.mkdir(parents=True)
(work / "tmp").mkdir()
env = {key: os.environ[key] for key in ("PATH", "HTTP_PROXY", "HTTPS_PROXY", "LANG") if key in os.environ}
env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), XDG_CACHE_HOME=str(work / "cache"),
           GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0",
           GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="credential.helper", GIT_CONFIG_VALUE_0="",
           SWIFTPM_MODULECACHE_OVERRIDE=str(work / "modules"), CLANG_MODULE_CACHE_PATH=str(work / "clang"),
           WECONTEXT_ENABLE_SPARKLE="1", TMPDIR="tmp/")
sandbox = ["/usr/bin/sandbox-exec", "-p",
           "(version 1) (allow default) (deny network-outbound (remote ip)) (deny network-bind (local ip))"]


def run(args, **kwargs):
    return subprocess.run(args, check=True, cwd=work, env=env, **kwargs)


pin = src / "Packaging/Sparkle/Package.resolved"
expected = {"revision": "7653e0fd5fedeac1951de8059ca891396f8b808c", "version": "2.11.1"}
assert json.loads(pin.read_text())["pins"] == [{"identity": "sparkle", "kind": "remoteSourceControl",
    "location": "https://github.com/sparkle-project/Sparkle.git", "state": expected}]
# Permit reuse of the exact already-resolved SwiftPM build to iterate locally.
build = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else work / "build"
if len(sys.argv) < 3:
    package = work / "package"
    package.mkdir()
    for directory in ("ImporterKit/Sources", "Sources"):
        shutil.copytree(src / directory, package / directory, ignore=shutil.ignore_patterns(".DS_Store"))
    for manifest in ("Package.swift", "ImporterKit/Package.swift"):
        shutil.copyfile(src / manifest, package / manifest)
    shutil.copyfile(pin, package / "Package.resolved")
    (package / "tmp").mkdir()
    run(["swift", "build", "--package-path", package, "--disable-keychain", "--disable-netrc",
         "--force-resolved-versions", "--scratch-path", build, "-j", "3", "--product", "AIConversationSync"])
bin_dir = build / "debug"
artifact = build / "artifacts/sparkle/Sparkle"
tool = artifact / "bin/sign_update"
assert run(["git", "-C", build / "checkouts/Sparkle", "rev-parse", "HEAD"], stdout=subprocess.PIPE).stdout.strip().decode() == expected["revision"]
assert "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628" in (build / "checkouts/Sparkle/Package.swift").read_text()
assert b"Sparkle.framework" in run(["otool", "-L", bin_dir / "AIConversationSync"], stdout=subprocess.PIPE).stdout

app = work / "UpdateFixture.app/Contents"
(app / "MacOS").mkdir(parents=True)
(app / "Resources").mkdir()
(app / "Frameworks").mkdir()
run(["ditto", bin_dir / "Sparkle.framework", app / "Frameworks/Sparkle.framework"])
binary = app / "MacOS/UpdateFixture"
bundle_id = "org.example.wecontext-update-fixture." + uuid.uuid4().hex
feed = "https://github.com/Yixiu2Hugh/WeContext/releases/latest/download/appcast.xml"
with (src / "Resources/Info.plist").open("rb") as file:
    info = plistlib.load(file)
assert info["CFBundleIdentifier"] == "com.wshoto.ai-conversation-sync"
# No keychain and no private key on disk or in arguments. sign_update takes its seed from stdin.
seed = base64.b64encode(os.urandom(32)) + b"\n"
(work / "public.swift").write_text("""import CryptoKit
import Foundation
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: readLine()!)!)
print(key.publicKey.rawRepresentation.base64EncodedString())
""")
run(["swiftc", "public.swift", "-o", "public"])
public = run(sandbox + ["./public"], input=seed, stdout=subprocess.PIPE).stdout.strip().decode()
info.update(CFBundleIdentifier=bundle_id, CFBundleExecutable=binary.name, CFBundleName="UpdateFixture",
            CFBundleDisplayName="UpdateFixture", LSBackgroundOnly=True, SUFeedURL=feed, SUPublicEDKey=public,
            SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False, SUAllowsAutomaticUpdates=False,
            SUSendProfileInfo=False, SURequireSignedFeed=True, SURequireFeedBundleIdentifier=True,
            SUSignedFeedFailureExpirationInterval=0, SUVerifyUpdateBeforeExtraction=True,
            SUAllowsKeyRotationBeforeExtraction=False, SUAllowsPackageUpdates=False)
with (app / "Info.plist").open("wb") as file:
    plistlib.dump(info, file)
shutil.copyfile(src / "Resources/icon.png", app / "Resources/icon.png")
archive = work / "Synthetic.zip"
archive.write_bytes(b"NOT AN INSTALLABLE APPLICATION. SYNTHETIC UPDATE.")
signature = run(sandbox + [tool, "--ed-key-file", "-", archive], input=seed, stdout=subprocess.PIPE).stdout.strip().decode()
assert "edSignature" in signature
archive_signature = signature.split('edSignature="', 1)[1].split('"', 1)[0]
verify = sandbox + [tool, "--verify", "--ed-key-file", "-", archive, archive_signature]
run(verify, input=seed, stdout=subprocess.DEVNULL)
original = archive.read_bytes()
archive.write_bytes(original + b"tamper")
refused = subprocess.run(verify, cwd=work, env=env, input=seed, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
assert refused.returncode != 0 and b"failed to pass signing verification" in refused.stdout.lower()
archive.write_bytes(original)
print("PASS official sign_update accepts original archive bytes and rejects modified bytes", flush=True)
for variant in ["latest", "old", "new", "incompatible", "wrongID", "beta", "badURL", "badSignature", "unsigned"]:
    version = int(info["CFBundleVersion"]) + {"latest": 0, "old": -1}.get(variant, 1)
    identifier = "org.example.other" if variant == "wrongID" else bundle_id
    url = "https://github.com/Yixiu2Hugh/WeContext/releases/download/fixture/Synthetic.zip"
    if variant == "badURL":
        url = "http://example.invalid/package.zip"
    channel = "<sparkle:channel>beta</sparkle:channel>" if variant == "beta" else ""
    minimum = "99.0" if variant == "incompatible" else "13.0"
    path = work / (variant + ".xml")
    path.write_text(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Test</title><sparkle:bundleIdentifier>{identifier}</sparkle:bundleIdentifier>
<item><title>Test</title><sparkle:version>{version}</sparkle:version>{channel}
<sparkle:shortVersionString>1.5.7</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">新增启动时检查更新。更新前会等待归档完成，并保留当前资料库。</description>
<enclosure url="{url}" {signature} type="application/octet-stream"/></item></channel></rss>
""")
    if variant != "unsigned":
        run(sandbox + [tool, "--ed-key-file", "-", path], input=seed, stdout=subprocess.DEVNULL)
    if variant == "badSignature":
        path.write_bytes(path.read_bytes().replace(b"Test", b"Fake"))
del seed
# Only change the bundle identity and replace this Mac's hardware identity in a test-only copy.
files = []
for path in (src / "Sources/App").glob("*.swift"):
    if path.name == "AIConversationSyncApp.swift":
        continue
    if path.name in ("UpdatePolicy.swift", "AppModel.swift"):
        code = path.read_text()
        if path.name == "UpdatePolicy.swift":
            code = code.replace('"com.wshoto.ai-conversation-sync"', '"' + bundle_id + '"')
        else:
            code = code.replace("DeviceIdentityResolver.current()", 'DeviceIdentity(id: "fixture-mac", name: "测试 Mac")')
        path = work / path.name
        path.write_text(code)
    files.append(path)
objects = [obj for module in ("SyncCore", "ImporterKit", "CZstd")
           for obj in (bin_dir / (module + ".build")).rglob("*.o")]
run(["swiftc", "-parse-as-library", "-j", "3", "-module-name", "UpdateFixture",
     "-target", "arm64-apple-macosx13.0", "-D", "DEBUG", "-D", "WECONTEXT_SPARKLE",
     "-I", bin_dir / "Modules", "-I", src / "Sources/CSQLite", "-I", bin_dir / "CZstd.build",
     "-F", bin_dir, "-framework", "Sparkle", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
     "-lsqlite3", *files, src / "UpdateTests/UpdateChecks.swift", *objects, "-o", binary])
run(sandbox + [binary, "checks"], timeout=90)
run(sandbox + [binary, "restore"], timeout=30)
for mode in ("old", "incompatible", "beta", "offline", "badSignature", "new", "promote"):
    run(sandbox + [binary, mode], timeout=30)
