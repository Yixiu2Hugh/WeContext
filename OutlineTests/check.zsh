#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d /private/tmp/outline-check.XXXXXXXX)
mkdir "$d/home"
swift build --scratch-path "$d/build" --target SyncCore
b=$(swift build --scratch-path "$d/build" --show-bin-path)
# Seed only the mouse-over state for an offscreen window.
sed 's/private var hovering: Int?$/private var hovering: Int? = 3/' Sources/App/QuestionOutline.swift > "$d/QuestionOutline.swift"
swiftc -DDEBUG -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" -Xcc "-fmodule-map-file=$PWD/Sources/CSQLite/module.modulemap" \
  "$b"/{SyncCore,ImporterKit,CZstd}.build/**/*.o Sources/App/{Brand,Timeline,OutlineNavigation,ReadingText,ReadingTable}.swift \
  "$d/QuestionOutline.swift" OutlineTests/Check.swift -o "$d/check"
echo "$d"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" "$d/check" "$d"
