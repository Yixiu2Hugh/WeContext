#!/bin/zsh
# Builds the navigation check against a scratch copy of the sources, never the shared tree's .build.
# Usage: navcheck.zsh <source-root> <out-dir> [label]
set -eu
root="$1"; out="$2"; label="${3:-run}"
mkdir -p "$out/home"
cd "$root"
b=${NAV_BIN:-}
if [[ -z "$b" ]]; then
  swift build --scratch-path "$out/build" --target SyncCore -j 2
  b=$(swift build --scratch-path "$out/build" --show-bin-path)
fi
sed '/onPreferenceChange(ReadingPosition.self) { values in/a\
                    NavCheck.frames = values.mapValues { $0.frame }
' "${BASELINE:-Sources/App/Timeline.swift}" > "$out/Timeline.swift"
# Record local button actions without presenting a system popover.
sed -e 's/showing.toggle()/NavCheck.directoryHits += 1/' -e '/if hovering != index/i\
                NavCheck.hovered = index
' Sources/App/QuestionOutline.swift > "$out/QuestionOutline.swift"
extras=(Sources/App/Outline*.swift(N))
if [[ -n "${BASELINE:-}" ]]; then extras=(); fi
if [[ -z "${BASELINE:-}" && -z "${NAV_BRAND:-}" ]]; then
  # Current Transcript depends on the file router and application environment.
  # Keep the historical partial build available for explicit baseline runs.
  extras=(-DNAV_APP)
  for file in Sources/App/*.swift; do
    case "$file" in
      */Timeline.swift|*/QuestionOutline.swift|*/ReadingText.swift|*/ReadingTable.swift|*/Brand.swift) ;;
      */AIConversationSyncApp.swift)
        sed '/^@main$/d' "$file" > "$out/AppEntry.swift"
        extras+=("$out/AppEntry.swift") ;;
      *) extras+=("$file") ;;
    esac
  done
fi
swiftc -j 2 -DDEBUG -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
  -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$b"/{SyncCore,ImporterKit,CZstd}.build/**/*.o \
  "${NAV_BRAND:-Sources/App/Brand.swift}" Sources/App/{ReadingText,ReadingTable}.swift "$out"/{Timeline,QuestionOutline}.swift \
  "${extras[@]}" \
  "$root"/OutlineTests/NavCheck.swift -o "$out/navcheck" || exit 1
HOME="$out/home" CFFIXED_USER_HOME="$out/home" "$out/navcheck" "$out" "$label"
