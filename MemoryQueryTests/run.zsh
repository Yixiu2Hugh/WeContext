#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d /Users/Shared/ws-memory-query.XXXXXXXX)
chmod 700 "$scratch"
export HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp"
mkdir -p "$HOME" "$TMPDIR" "$scratch/project/ImporterKit"
trap 'python3 -I -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$scratch"' EXIT
cp -R Sources Package.swift MemoryQueryTests "$scratch/project/"
cp -R ImporterKit/{Package.swift,Sources,Tests} "$scratch/project/ImporterKit/"
cd "$scratch/project"
swift build --target SyncCore --scratch-path "$scratch/build" -j 4
build="$scratch/build/debug"
swiftc -I "$build/Modules" -I Sources/CSQLite -I "$build/CZstd.build" MemoryQueryTests/main.swift \
    "$build"/{SyncCore,ImporterKit}.build/*.o "$build"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$scratch/check"
"$scratch/check" "$scratch"
