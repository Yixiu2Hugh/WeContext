#!/bin/zsh
# Builds the file-artifact checks as one module with the archive sources (so the internal
# manifest types are reachable, same approach as CloudSyncTests) against a scratch copy so a
# concurrent edit in the shared tree cannot leak into this run.
# Usage: run.zsh <source-root> <out-dir> [evidence-log]
set -eu
root="$1"; out="$2"; log="${3:-}"
mkdir -p "$out"
b="$root/ImporterKit/.build/arm64-apple-macosx/debug"
if [[ ! -f "$b/Modules/ImporterKit.swiftmodule" ]]; then
  (cd "$root/ImporterKit" && swift build --scratch-path "$out/ikbuild" -j 3 >/dev/null 2>&1)
  b="$out/ikbuild/arm64-apple-macosx/debug"
fi
src="$out/src"
rm -rf "$src"; mkdir -p "$src"
cp "$root"/Sources/SyncCore/Domain/*.swift "$src/"
cp "$root"/Sources/SyncCore/Archive/*.swift "$src/"
cp "$root"/Sources/SyncCore/Search/*.swift "$src/"   # LibraryCache needs SearchIndex
cp "$root"/Sources/SyncCore/Import/ImportCoordinator.swift "$src/"
# The one module-qualified name in ImporterAdapter; this test compiles as a single module.
sed 's/SyncCore\.ToolCall\.ToolStatus/ToolCall.ToolStatus/' "$root"/Sources/SyncCore/Importer/ImporterAdapter.swift > "$src/ImporterAdapter.swift"
cp "$root"/FileArtifactTests/main.swift "$src/"
rm -f "$out/filecheck"
if ! swiftc -O -I "$b/Modules" -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
  -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$src"/*.swift "$b"/ImporterKit.build/*.o "$b"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$out/filecheck" > "$out/build.log" 2>&1; then
  grep -E 'error' "$out/build.log" | head -30; echo "BUILD FAILED"; exit 2
fi
if [[ -n "$log" ]]; then "$out/filecheck" > "$log" 2>&1; rc=$?; tail -3 "$log"; exit $rc
else "$out/filecheck"; fi
