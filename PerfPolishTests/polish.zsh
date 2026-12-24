#!/bin/zsh
# Builds one PerfPolish check against a copy of the sources, never the shared
# tree's .build. Each check has its own @main, so pass the entry name.
# Usage: polish.zsh <rail|flow|fold|longdetail|look|boundary|table|artifact|style|fileentry> <source-root> <out-dir> [label] [extra args]
# The source root may point at a pristine copy for a before/after comparison.
set -eu
entry="$1"; root="$2"; out="$3"; label="${4:-run}"
shift $(( $# > 4 ? 4 : $# ))
extra=("$@")
mkdir -p "$out/home"
b=${PERF_BIN:-}
if [[ -z "$b" ]]; then
  cd "$root"
  swift build --scratch-path "${PERF_BUILD:-$out/build}" --target SyncCore -j 3
  b=$(swift build --scratch-path "${PERF_BUILD:-$out/build}" --show-bin-path)
fi
mkdir -p "$out/src"
python3 "$root/PerfPolishTests/inject.py" "$root/Sources/App/Timeline.swift" "$out/src/Timeline.swift" "$root/Sources/App/OutlineNavigation.swift" "$out/src/OutlineNavigation.swift"
cd "$root"
case "$entry" in
  rail) main=RailStress ;;
  flow) main=FlowCheck ;;
  longdetail) main=LongDetailCheck ;;
  fold) main=FoldCheck ;;
  look) main=RailLook ;;
  boundary) main=BoundaryCheck ;;
  table) main=TableProbe ;;
  artifact) main=ArtifactCheck ;;
  style) main=StyleCheck ;;
  fileentry) main=FileEntryCheck ;;
  life) main=LifeCheck ;;
  *) echo "unknown entry $entry" >&2; exit 2 ;;
esac
swiftc -DDEBUG -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$b/Modules" \
  -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
  -Xcc "-fmodule-map-file=$root/Sources/CSQLite/module.modulemap" \
  "$b"/{SyncCore,ImporterKit,CZstd}.build/**/*.o \
  Sources/App/Brand.swift Sources/App/{ReadingText,ReadingTable,QuestionOutline}.swift "$out/src/OutlineNavigation.swift" \
  "$out/src/Timeline.swift" "$root"/PerfPolishTests/{Support,$main}.swift -o "$out/$entry" \
  -module-cache-path "$out/cache"
HOME="$out/home" CFFIXED_USER_HOME="$out/home" "$out/$entry" "$out" "$label" "${extra[@]}"
