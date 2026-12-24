#!/bin/zsh
# Alternating A/B, one process per sample, same round index, same synthetic sources and disk.
# Each side brings its own source root AND its own prebuilt ImporterKit, so the kit is the only
# thing that differs when only a kit file changed. Every sample keeps its full log, the load,
# wall, CPU, RSS, footprint, exit code and the content digest of what it wrote.
# Usage: ab2.zsh <out-root> <pairs> <count> <A-src> <A-ik> <B-src> <B-ik> [max-load]
# 放在 <项目根>/ScannerPerformanceTests/ab2.zsh 运行，或设 SCANNER_PERF_PROJECT=<项目根>。
set -u
outroot="$1"; pairs="$2"; count="$3"
Asrc="$4"; Aik="$5"; Bsrc="$6"; Bik="$7"; maxload="${8:-4.0}"
live="${SCANNER_PERF_PROJECT:-$(cd "$(dirname "$0")/../..") && pwd)}"  # 项目根: 环境变量或从本文件位置推断
mkdir -p "$outroot/build-A" "$outroot/build-B" "$outroot/results"
# Reuse probes that are already built (same source roots), so a restart goes straight to sampling.
skipbuild="${SKIP_BUILD:-0}"
for side in A B; do
  if [ "$side" = A ]; then root="$Asrc"; ik="$Aik"; else root="$Bsrc"; ik="$Bik"; fi
  if [ "$skipbuild" = 1 ] && [ -x "$outroot/build-$side/probe-$side" ] && [ -f "$outroot/build-$side/probe-$side.ok" ]; then continue; fi
  # Never fall back to a stale binary: a failed build must stop the run, not measure old code.
  if [ -x "$outroot/build-$side/probe-$side" ]; then
    mv "$outroot/build-$side/probe-$side" "$outroot/build-$side/probe-$side.stale.$(date +%H%M%S)"
  fi
  rm -f "$outroot/build-$side/probe-$side.ok" 2>/dev/null
  SCANNER_PERF_IK="$ik" SCANNER_PERF_COUNT="$count" SCANNER_PERF_ROUNDS=1 SCANNER_PERF_ONLY=2 \
    "$live/ScannerPerformanceTests/run.zsh" "$root" "$outroot/build-$side" "$side" > "$outroot/results/build-$side.log" 2>&1 \
    && [ -x "$outroot/build-$side/probe-$side" ] && touch "$outroot/build-$side/probe-$side.ok"
done
[[ -x "$outroot/build-A/probe-A" && -x "$outroot/build-B/probe-B" ]] || { echo "BUILD FAILED"; cat "$outroot"/results/build-*.log; exit 2; }
echo "A: $(head -1 "$outroot/results/build-A.log")  B: $(head -1 "$outroot/results/build-B.log")"
: > "$outroot/results/samples.tsv"
echo -e "side\tpair\tload\texit\tfirst_wall\tfirst_cpu\tfirst_rss\tfirst_peakFoot\tswitch_wall\tswitch_foot" >> "$outroot/results/samples.tsv"
for i in $(seq 1 "$pairs"); do
  for side in A B; do
    # Bounded wait for a comparable machine: at most 6 checks x 10s = 60 s, then the sample runs
    # and the load it ran under is recorded with it.
    for attempt in $(seq 1 6); do
      load=$(sysctl -n vm.loadavg | awk '{print $2}')
      awk -v l="$load" -v m="$maxload" 'BEGIN { exit !(l < m) }' && break
      sleep 10
    done
    load=$(sysctl -n vm.loadavg | awk '{print $2}')
    dir="$outroot/results/$side-$i"; mkdir -p "$dir/home"
    ( cd "$dir" && SCANNER_PERF_ONLY=2 SCANNER_PERF_COUNT="$count" SCANNER_PERF_ROUNDS=1 SCANNER_PERF_OUT="$dir/r" \
        HOME="$dir/home" CFFIXED_USER_HOME="$dir/home" "$outroot/build-$side/probe-$side" > "$dir/log.txt" 2>&1 )
    rc=$?
    if ! grep -qE '^first\.run\.r1' "$dir/log.txt"; then
      echo "SCRIPT FAILURE: $side pair=$i produced no measured round (exit=$rc). Log kept at $dir/log.txt"
      cp "$dir/log.txt" "$outroot/results/FAILED-$side-$i.log"
      exit 3
    fi
    first=$(grep -E '^first\.run\.r' "$dir/log.txt" | sed -E 's/.*wall=([0-9.]+)s cpu=([0-9.]+)s.*rss=([0-9]+)MB peakFootprint=([0-9]+)MB.*/\1\t\2\t\3\t\4/')
    sw=$(grep -E '^switchLibrary\.r' "$dir/log.txt" | sed -E 's/.*wall=([0-9.]+)s.*peakFootprint=([0-9]+)MB.*/\1\t\2/')
    printf '%s\t%d\t%s\t%d\t%s\t%s\n' "$side" "$i" "$load" "$rc" "$first" "$sw" >> "$outroot/results/samples.tsv"
    grep -E '^RESULT' "$dir/log.txt" > "$outroot/results/$side-$i.result.txt"
    printf '%s pair=%d load=%s exit=%d first=%s switch=%s\n' "$side" "$i" "$load" "$rc" "$(echo "$first" | tr '\t' ' ')" "$(echo "$sw" | tr '\t' ' ')"
    mv "$dir/log.txt" "$outroot/results/$side-$i.log" && rm -rf "$dir"
  done
done
echo "--- content equality between sides"
for i in $(seq 1 "$pairs"); do
  if cmp -s "$outroot/results/A-$i.result.txt" "$outroot/results/B-$i.result.txt"; then echo "pair $i: IDENTICAL"; else echo "pair $i: DIFFERENT"; diff "$outroot/results/A-$i.result.txt" "$outroot/results/B-$i.result.txt"; fi
done
