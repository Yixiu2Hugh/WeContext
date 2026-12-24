#!/bin/zsh
# Builds the handoff polish check against a scratch copy of the App sources, so a
# concurrent edit in the shared tree cannot leak into this run. The check itself is
# the entry point; the app's own @main, the render fixtures and the separate reader
# check are left out, so the reader check can change without breaking this one.
# Usage: run.zsh <source-root> <out-dir> [label]
set -eu
root="$1"; out="$2"; label="${3:-run}"
mkdir -p "$out/home/.scratch/preview-home"
# A fresh app directory per run, so a file an earlier run copied never lingers.
app="$out/app-$$"
mkdir -p "$app"
b=${HANDOFF_BIN:-}
if [[ -z "$b" ]]; then
  swift build --scratch-path "$out/build" --target SyncCore -j 3
  b=$(swift build --scratch-path "$out/build" --show-bin-path)
fi
for f in "$root"/Sources/App/*.swift; do
  case "${f:t}" in AIConversationSyncApp.swift|RenderFixtures.swift|ReaderCheck.swift) continue ;; esac
  cp "$f" "$app/"
done
cp "$root"/HandoffPolishTests/Check.swift "$app/HandoffPolishCheck.swift"
swiftc -DDEBUG -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$b"/{SyncCore,ImporterKit,CZstd}.build/**/*.o "$app"/*.swift -o "$out/handoffcheck"
cd "$root"
HOME="$out/home/.scratch/preview-home" CFFIXED_USER_HOME="$out/home/.scratch/preview-home" "$out/handoffcheck" "$label"
