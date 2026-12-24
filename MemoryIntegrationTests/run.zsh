#!/bin/zsh
set -euo pipefail
umask 077
unset CODEX_HOME
cd "$(dirname "$0")/.."
scratch=$(mktemp -d /Users/Shared/wecontext-it.XXXXXXXX)
trap 'python3 -I -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$scratch"' EXIT
export HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp"
mkdir "$HOME" "$TMPDIR" "$scratch/ImporterKit"
cp -R Sources Package.swift MemoryIntegrationTests "$scratch/"
cp -R ImporterKit/{Sources,Tests,Package.swift} "$scratch/ImporterKit/"
cd "$scratch"
swift build --target SyncCore --scratch-path "$scratch/build" -j 3
bin="$PWD/build/debug"
swiftc -target "$(uname -m)-apple-macosx13.0" -I "$bin/Modules" -I Sources/CSQLite -I "$bin/CZstd.build" \
    MemoryIntegrationTests/main.swift Sources/App/{MemoryAccess,RecallInstall,RecallPayload}.swift \
    "$bin"/{SyncCore,ImporterKit}.build/*.o "$bin"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o integration
python3 -I MemoryIntegrationTests/check.py
