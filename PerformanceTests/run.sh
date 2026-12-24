#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build=${PERF_BUILD:-$(mktemp -d)}
swift build -c release --scratch-path "$build" --product SelfCheck
bin="$build/release"
swiftc -O -I "$bin/Modules" -I Sources/CSQLite -I "$bin/CZstd.build" PerformanceTests/main.swift "$bin"/{SyncCore,ImporterKit}.build/*.o "$bin"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$build/perf"
"$build/perf"
