#!/usr/bin/env bash
# libmpv prefetch handoff on literal loopback: two synthetic episodes, the second behind an open delay. Links the
# selected static vendor libmpv into a C probe that replays the controller's arm, cap and replace sequence.
#   vortx                   must log "Using prefetched/prefetching URL." and never drop the prefetch
#   vortx-resume            the same, with loadFile's per-file start= option on the replace
#   control-demuxer-change  must drop it (proves the probe sees a drop caused by a demuxer option write)
#   control-wrong-url       must drop it (proves the probe sees a wrong-URL drop)
#   disarm-at-eof           arms, then disarms at eof-reached in the controller's order: one END_FILE eof, no
#                           START_FILE of the appended entry, and no open of its URL after the disarm marker
#   unarmed-end             never arms: one END_FILE eof and no request for any other episode
#   truncated-end           a source that stops serving at half its bytes (issue 223): armed, keep-open holds the
#                           early end without END_FILE and time-pos stays short of the duration; the disarm ends it
#                           once with END_FILE eof
#   truncated-skip-end      the same source, armed, with a skip past the cut that lands outside the cache: mpv seeks
#                           to the end by itself and time-pos reads the duration (the sample the controller's
#                           MPVKeptOpenPositionPolicy drops); every position left for the premature-end guard stays
#                           short of the duration (the skip target, or an earlier cached frame mpv decodes on from)
#   truncated-skip-unarmed  the same skip unarmed: END_FILE eof at the skip target, and no seek of mpv's own
# Usage: scripts/test-mpv-prefetch-handoff.sh <support xcframework artifacts dir> <vendor GPL artifacts dir>
# The support dir holds the remaining MPVKit xcframeworks (Libass, Libssl, MoltenVK, ...), for example the
# package artifacts the Xcode project resolved. Everything built here is deleted on exit.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"
support_artifacts="${1:?support xcframework artifacts directory required}"
vendor_artifacts="${2:?selected vendor GPL xcframework artifacts directory required}"
command -v ffmpeg >/dev/null || { echo "ffmpeg is required to synthesize the episodes" >&2; exit 2; }

mkdir -p app/build
work="$(mktemp -d "$repo_root/app/build/mpv-prefetch-handoff.XXXXXX")"
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

framework_paths=()
frameworks=()
static_archives=()
add_slice() {
  local xcframework="$1" slice name
  slice="$(ls -d "$xcframework"/macos-arm64* 2>/dev/null | head -1)"
  [[ -n "$slice" ]] || return 0
  for framework in "$slice"/*.framework; do
    [[ -e "$framework" ]] || continue
    name="${framework##*/}"
    framework_paths+=(-F "$slice")
    frameworks+=(-framework "${name%.framework}")
  done
  for archive in "$slice"/*.a; do
    [[ -e "$archive" ]] && static_archives+=("$archive")
  done
  return 0
}
for target in Libmpv-GPL Libavcodec-GPL Libavdevice-GPL Libavfilter-GPL Libavformat-GPL Libavutil-GPL \
  Libswresample-GPL Libswscale-GPL Libplacebo; do
  test -d "$vendor_artifacts/$target.xcframework"
  add_slice "$vendor_artifacts/$target.xcframework"
done
vendor_names=" Libmpv Libavcodec Libavdevice Libavfilter Libavformat Libavutil Libswresample Libswscale Libplacebo "
while IFS= read -r xcframework; do
  name="${xcframework##*/}"
  name="${name%.xcframework}"
  [[ "$vendor_names" == *" $name "* ]] && continue
  add_slice "$xcframework"
done < <(find "$support_artifacts" -maxdepth 3 -name '*.xcframework' | sort)
shasum -a 256 "$vendor_artifacts/Libmpv-GPL.xcframework/macos-arm64_x86_64/Libmpv.framework/Libmpv" \
  app/Tests/MPVPrefetchHandoffFixture.c scripts/mpv-prefetch-handoff-fixture.py

xcrun clang -Wall -Wextra -Werror -c app/Tests/MPVPrefetchHandoffFixture.c \
  -I "$vendor_artifacts/Libmpv-GPL.xcframework/macos-arm64_x86_64/Libmpv.framework/Headers" -o "$work/main.o"
xcrun swiftc "$work/main.o" "${framework_paths[@]}" "${frameworks[@]}" "${static_archives[@]}" \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework AudioToolbox \
  -framework CoreVideo -framework CoreFoundation -framework CoreMedia -framework Metal \
  -framework VideoToolbox -framework IOKit -framework OpenGL -framework UniformTypeIdentifiers \
  -framework QuartzCore -framework Security -framework IOSurface -framework CoreText -framework CoreGraphics \
  -lbz2 -liconv -lexpat -lresolv -lxml2 -lz -lc++ -o "$work/probe"

for episode in ep1 ep2; do
  ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc=size=320x180:rate=24:duration=4" \
    -f lavfi -i "sine=frequency=440:duration=4" -c:v mpeg4 -q:v 5 -c:a aac -shortest "$work/$episode.mkv"
done
# The truncated source: 12 s with a keyframe every second; the server cuts it at half its bytes.
ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc=size=320x180:rate=24:duration=12" \
  -f lavfi -i "sine=frequency=440:duration=12" -c:v mpeg4 -q:v 5 -g 24 -c:a aac -shortest "$work/long.mkv"

mkfifo "$work/server-in"
python3 -I scripts/mpv-prefetch-handoff-fixture.py --root "$work" --open-delay 2.0 \
  < "$work/server-in" > "$work/server.log" &
server_pid=$!
exec 3>"$work/server-in"
port=""
for _ in $(seq 1 50); do
  port="$(sed -n 's/^PORT //p' "$work/server.log" | head -1)"
  [[ -n "$port" ]] && break
  python3 -c 'import time; time.sleep(0.1)'
done
[[ -n "$port" ]] || { echo "fixture server did not start" >&2; exit 1; }
base="http://127.0.0.1:$port"

failures=0
for mode in vortx vortx-resume control-demuxer-change control-wrong-url disarm-at-eof unarmed-end \
  truncated-end truncated-skip-end truncated-skip-unarmed; do
  : > "$work/server.log.$mode"
  before="$(wc -l < "$work/server.log")"
  first="$base/ep1.mkv"
  second="$base/ep2.mkv"
  # The modes that end without a handoff append the undelayed copy, so every request of its prefetch lands
  # well before the end of the playing file and any later open is mpv starting the entry.
  if [[ "$mode" == disarm-at-eof || "$mode" == unarmed-end || "$mode" == truncated-* ]]; then
    second="$base/ep3.mkv"
  fi
  if [[ "$mode" == truncated-* ]]; then first="$base/gone.mkv"; fi
  status=0
  "$work/probe" "$first" "$second" "$mode" > "$work/$mode.log" 2>&1 || status=$?
  tail -n "+$((before + 1))" "$work/server.log" > "$work/server.log.$mode"
  grep -E '^(RUNTIME|EVENT|RESULT|LOG|MARK|SEEK)' "$work/$mode.log" || true
  sed 's/^/SERVER /' "$work/server.log.$mode"
  if [[ "$status" == 0 && "$mode" == disarm-at-eof ]]; then
    grep -q 'path=/mark-disarm' "$work/server.log.$mode" || status=90
    prefetched="$(sed -n '1,/path=\/mark-disarm/p' "$work/server.log.$mode" | grep -c 'path=/ep3.mkv' || true)"
    reopened="$(sed -n '/path=\/mark-disarm/,$p' "$work/server.log.$mode" | grep -c 'path=/ep3.mkv' || true)"
    # The disarm is of a prefetch mpv had started, and nothing opens the appended URL after it.
    if [[ "$status" == 0 && "$prefetched" -lt 1 ]]; then status=91; fi
    if [[ "$status" == 0 && "$reopened" != 0 ]]; then status=92; fi
  fi
  if [[ "$status" == 0 && ( "$mode" == unarmed-end || "$mode" == truncated-skip-unarmed ) ]] \
    && grep -qE 'path=/ep[23]\.mkv' "$work/server.log.$mode"; then
    status=93
  fi
  if [[ "$status" == 0 && ( "$mode" == truncated-end || "$mode" == truncated-skip-end ) ]]; then
    grep -q 'path=/mark-disarm' "$work/server.log.$mode" || status=94
    # The early end is held open, then disarmed: nothing opens the appended URL after the disarm. After a skip
    # the demuxer reaches the cut in the same instant as eof-reached, so its prefetch request can land on either
    # side of the marker; there the probe's single START_FILE is the proof that mpv never started the entry.
    if [[ "$status" == 0 && "$mode" == truncated-end ]]; then
      reopened="$(sed -n '/path=\/mark-disarm/,$p' "$work/server.log.$mode" | grep -c 'path=/ep3.mkv' || true)"
      if [[ "$reopened" != 0 ]]; then status=95; fi
    fi
    grep -qE 'path=/gone\.mkv range=bytes=[1-9]' "$work/server.log.$mode" || status=96
  fi
  if [[ "$status" == 0 ]]; then
    echo "PASS  $mode"
  else
    echo "FAIL  $mode (exit $status)"
    failures=$((failures + 1))
  fi
done
exec 3>&-
[[ "$failures" == 0 ]] && echo "MPVPrefetchHandoff: all modes passed" || { echo "MPVPrefetchHandoff: $failures failed"; exit 1; }
