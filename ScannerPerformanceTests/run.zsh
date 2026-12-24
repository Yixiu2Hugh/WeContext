#!/bin/zsh
# Builds the scan-performance probe as one module together with a copy of the archive sources
# (the internal manifest, adapter and writer types must be reachable), never against the shared
# tree's .build, so a concurrent edit cannot leak into a run.
# Usage: run.zsh <source-root> <out-dir> [label]
#   <source-root> may be a pristine copy for a before/after comparison.
#   SCANNER_PERF_COUNT  sessions to generate (default 500)
#   SCANNER_PERF_ROUNDS measured rounds after two warm-ups (default 5)
#   SCANNER_PERF_IK     ImporterKit scratch path. A `release` sub-tree there is preferred over
#                       `debug`: the app ships optimised code, and a -Onone kit inflates parse.
#                       The kit must be built with -enable-testing so IKBridge can reach internals.
set -euo pipefail
root="$1"; out="$2"; label="${3:-run}"
count="${SCANNER_PERF_COUNT:-500}"
rounds="${SCANNER_PERF_ROUNDS:-5}"
mkdir -p "$out/home"
ik="${SCANNER_PERF_IK:-/tmp/scanner-perf/ikbuild}"
if [[ -f "$ik/arm64-apple-macosx/release/Modules/ImporterKit.swiftmodule" ]]; then
  b="$ik/arm64-apple-macosx/release"; config=release
else
  b="$ik/arm64-apple-macosx/debug"; config=debug
fi
if [[ ! -f "$b/Modules/ImporterKit.swiftmodule" ]]; then
  (cd "$root/ImporterKit" && swift build --scratch-path "$ik" -c "$config" -Xswiftc -enable-testing -j 3 >/dev/null 2>&1)
fi
[[ -f "$b/Modules/ImporterKit.swiftmodule" ]] || { echo "ImporterKit module missing under $b"; exit 2; }
src="$out/src-$label"
[[ -d "$src" ]] || mkdir -p "$src"
cp "$root"/Sources/SyncCore/Domain/*.swift "$src/"
cp "$root"/Sources/SyncCore/Archive/*.swift "$src/"
cp "$root"/Sources/SyncCore/Import/*.swift "$src/"
cp "$root"/Sources/SyncCore/Search/*.swift "$src/"
# The one module-qualified name in ImporterAdapter; this probe compiles as a single module.
sed 's/SyncCore\.ToolCall\.ToolStatus/ToolCall.ToolStatus/' "$root/Sources/SyncCore/Importer/ImporterAdapter.swift" > "$src/ImporterAdapter.swift"
# The probe itself always comes from the live tree, so before and after run the same code.
live="${SCANNER_PERF_LIVE:-$(cd "$(dirname "$0")/.." && pwd)}"
cp "$live"/ScannerPerformanceTests/{Equivalence,Fixture,Support,Micro,main}.swift "$src/"
cp "$live"/ScannerPerformanceTests/ScanStageMeterSupport.swift "$src/" 2>/dev/null || true
cp "$live"/ScannerPerformanceTests/MainProbe.swift "$src/"
# IKBridge is a separate module: `ImporterKit` is both a module and an enum inside it, and the
# archive layer has its own `Redactor`, so internal kit names are only reachable via @testable.
bridge="$out/bridge-$label"
[[ -d "$bridge" ]] || mkdir -p "$bridge"
cp "$live"/ScannerPerformanceTests/IKBridge.swift "$bridge/"
swiftc -O -parse-as-library -I "$b/Modules" -module-name IKBridge -emit-module -emit-object \
  -module-cache-path "$out/ModuleCache" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
  "$bridge/IKBridge.swift" -o "$bridge/IKBridge.o"
[[ -f "$bridge/IKBridge.o" && -f "$bridge/IKBridge.swiftmodule" ]] || { echo "IKBRIDGE BUILD FAILED"; exit 2; }
swiftc -O -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
  -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  -I "$bridge" -module-cache-path "$out/ModuleCache" \
  "$src"/*.swift "$bridge/IKBridge.o" "$b"/ImporterKit.build/*.o "$b"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$out/probe-$label"
if [[ "${SCANNER_PERF_MAINPROBE:-}" = 1 ]]; then
  # SwiftUI/AppKit need an app bundle for a window server connection; a bare binary cannot show one.
  [[ -d "$out/Probe-$label.app/Contents/MacOS" ]] || mkdir -p "$out/Probe-$label.app/Contents/MacOS"
  cp "$out/probe-$label" "$out/Probe-$label.app/Contents/MacOS/Probe-$label"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.scannerperf.%s</string><key>CFBundleName</key><string>Probe</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleExecutable</key><string>Probe-%s</string><key>LSUIElement</key><true/></dict></plist>\n' "$label" "$label" > "$out/Probe-$label.app/Contents/Info.plist"
fi
if [[ ! -x "$out/probe-$label" ]]; then echo "BUILD FAILED"; exit 2; fi
echo "ImporterKit: $config ($ik)"
if [[ "${SCANNER_BUILD_ONLY:-0}" = 1 ]]; then exit 0; fi
cd "$out"
mkdir -p "$out/results-$label"
# Hand the probe a physical path: /tmp is a symlink and the Doubao reader refuses one.
physical="$(cd "$out/results-$label" && pwd -P)"
# SCANNER_PERF_ONLY=<round> and SCANNER_PERF_MICRO=1 pass through from the caller's environment.
if [[ "${SCANNER_PERF_MAINPROBE:-}" = 1 ]]; then
  SCANNER_PERF_MAINPROBE=1 SCANNER_PERF_COUNT="$count" SCANNER_PERF_OUT="$physical" \
    HOME="$out/home" CFFIXED_USER_HOME="$out/home" "$out/Probe-$label.app/Contents/MacOS/Probe-$label"
  exit $?
fi
SCANNER_PERF_COUNT="$count" SCANNER_PERF_ROUNDS="$rounds" SCANNER_PERF_OUT="$physical" \
  HOME="$out/home" CFFIXED_USER_HOME="$out/home" "$out/probe-$label"
