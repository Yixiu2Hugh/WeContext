#!/bin/zsh
# Run from any directory. Optional argument is an existing matching SwiftPM debug bin path.
set -eu
umask 077
root="${0:A:h:h}"
work=$(mktemp -d "${TMPDIR:-/tmp}/wc-library-test.XXXXXXXX")
trap '[[ "${work:t}" == wc-library-test.* && ! -L "$work" ]] && rm -rf "$work"' EXIT
work="${work:A}"
mkdir -p "$work"/{home,cache}
export HOME="$work/home" CFFIXED_USER_HOME="$work/home"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}" SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$work/cache}"
unset CODEX_HOME
cd "$work"
if (( $# )); then
  bin="$1"
else
  swift build --package-path "$root" --scratch-path "$work/build" --target SyncCore -j 1
  bin="$work/build/debug"
fi
swiftc -whole-module-optimization -Onone -j 1 -DDEBUG -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$bin/Modules" \
  -Xcc "-fmodule-map-file=$bin/CZstd.build/module.modulemap" \
  -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$bin"/{SyncCore,ImporterKit,CZstd}.build/**/*.o -lsqlite3 \
  "$root"/Sources/App/{AppModel,Appearance,Client,MemoryAccess,RecallInstall,RecallPayload,WorkBuddyFlow}.swift \
  "$root"/LibraryIsolationTests/*.swift -o "$work/check"
"$work/check"
