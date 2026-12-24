#!/bin/zsh
# Builds and runs the 1.5.6 retention checks as one module with the archive sources (so the
# internal manifest, pointer and record types are reachable, same approach as
# FileArtifactTests). Everything a run writes goes under <out-dir> or the scratch home it uses:
# no real source, library, state or iCloud location is touched.
# Usage: run.zsh <source-root> <out-dir> [evidence-log] [case] [optimization]
#   case          run that case only (default: the whole suite)
#   optimization  -O (default) or -Onone
# Env: IKDEBUG  an ImporterKit debug build to link against (default: one is made under
#               <out-dir>); WSHOME  the scratch home of the build and the run, a plain path
#               under /Users/Shared (default: a scratch home made there, removed on exit).
#
# Nothing is built in the source root. The home is never under /tmp, /var or /private: the
# archive compares folder paths as strings, and a path there has two spellings on this system.
# Exit status: 0 only when every check passed (and the case asked for exists).
set -eu
root="$1"; out="$2"; log="${3:-}"; only="${4:-}"; opt="${5:--O}"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
if [[ -n "${WSHOME:-}" ]]; then
  home="$WSHOME"
else
  home=$(mktemp -d /Users/Shared/ws-retention-check.XXXXXXXX)
  trap 'rm -rf "$home"' EXIT
fi
[[ -d "$home" && "$home" == /Users/Shared/* ]] || { echo "refusing to run: the scratch HOME '$home' is not a directory under /Users/Shared" >&2; exit 1; }
mkdir -p "$home/run" "$home/tmp"
if [[ -n "${IKDEBUG:-}" ]]; then
  b="$IKDEBUG"
else
  (cd /private/tmp && HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" swift build --scratch-path "$out/ikbuild" --package-path "$root/ImporterKit" -j 3 > "$out/ikbuild.log" 2>&1)
  b="$out/ikbuild/arm64-apple-macosx/debug"
fi
name="${opt#-}"
src="$out/src-$name"
rm -rf "$src"; mkdir -p "$src"
cp "$root"/Sources/SyncCore/Domain/*.swift "$src/"
cp "$root"/Sources/SyncCore/Archive/*.swift "$src/"
cp "$root"/Sources/SyncCore/Search/*.swift "$src/"   # LibraryCache needs SearchIndex
cp "$root"/Sources/SyncCore/Import/ImportCoordinator.swift "$src/"
# The one module-qualified name in ImporterAdapter; this check compiles as a single module.
sed 's/SyncCore\.ToolCall\.ToolStatus/ToolCall.ToolStatus/' "$root"/Sources/SyncCore/Importer/ImporterAdapter.swift > "$src/ImporterAdapter.swift"
cp "$root"/RetentionConvergenceTests/*.swift "$src/"
bin="$out/retentioncheck-$name"
rm -f "$bin"
cd "$home/run"
if ! HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" swiftc "$opt" -j 4 -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$src"/*.swift "$b"/ImporterKit.build/*.o "$b"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$bin" > "$out/build-$name.log" 2>&1; then
  grep -E 'error' "$out/build-$name.log" | head -40; echo "BUILD FAILED"; exit 2
fi
rc=0
if [[ -n "$log" ]]; then
  HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" "$bin" ${only:+"$only"} > "$log" 2>&1 || rc=$?
  grep -E '^(FAIL|--|note|RetentionConvergence)' "$log"
else
  HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" "$bin" ${only:+"$only"} || rc=$?
fi
exit $rc
