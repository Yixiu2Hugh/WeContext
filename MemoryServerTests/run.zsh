#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
output=$(mktemp -d /private/tmp/mcp-server.XXXXXXXX)
trap 'rm -rf "$output"' EXIT
mkdir "$output"/{home,temp,ImporterKit}
export HOME="$output/home" CFFIXED_USER_HOME="$output/home" TMPDIR="$output/temp"
cp -R Sources Package.swift MemoryServerTests "$output/"
cp -R ImporterKit/{Package.swift,Sources,Tests} "$output/ImporterKit/"
cd "$output"
swift build --target SyncCore --scratch-path "$output/build" -j 3
bin=$(swift build --scratch-path "$output/build" --show-bin-path)
swiftc -target "$(uname -m)-apple-macosx13.0" -I "$bin/Modules" \
    -Xcc "-fmodule-map-file=$bin/CZstd.build/module.modulemap" \
    -Xcc "-fmodule-map-file=$output/Sources/CSQLite/module.modulemap" \
    "$bin"/{SyncCore,ImporterKit,CZstd}.build/**/*.o MemoryServerTests/main.swift -o server
python3 -I MemoryServerTests/check.py "$output/server"
