#!/usr/bin/env bash
# Run from the repository root on a Mac. Point MPV_SUPPORT_ARTIFACTS at the
# resolved MPVKit directory containing the per-package xcframework directories.
# Pass --uhd on a VideoToolbox HEVC Mac to exercise the real 8 MiB + 1 MiB window.
set -euo pipefail
case "$*" in
    "") size=640x360; prefix=$((768 * 1024)); codec=(-c:v mpeg4 -threads 3 -q:v 4) ;;
    --uhd)
        size=3840x2160; prefix=$((8 << 20))
        codec=(-c:v hevc_videotoolbox -profile:v main10 -pix_fmt p010le -b:v 26000k
               -maxrate 30000k -bufsize 25000k -realtime 1) ;;
    *) echo "Usage: $0 [--uhd]" >&2; exit 2 ;;
esac
: "${MPV_SUPPORT_ARTIFACTS:?Set MPV_SUPPORT_ARTIFACTS to the existing MPVKit support artifacts}"
command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null || { echo "FFmpeg tools required" >&2; exit 2; }
fixture=${NEXT_VIDEO_FIXTURE_DIR:-app/Tests}
vendor=app/Vendor/MPVKit-DVFEL/artifacts
test -f "$fixture/NextVideoPlaybackTests.swift" && test -d "$vendor" || exit 2
work=$(mktemp -d "${TMPDIR:?}/next-video-playback.XXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work/" CLANG_MODULE_CACHE_PATH="$work/clang" SWIFT_MODULECACHE_PATH="$work/modules"
shopt -s nullglob

# Link the vendored player and codec slices first. Never substitute a Swift
# package's similarly named libmpv or FFmpeg.
link=()
for name in Libmpv Libavcodec Libavdevice Libavfilter Libavformat Libavutil Libswresample Libswscale Libplacebo; do
    target="$name-GPL"
    if [[ "$name" == Libplacebo ]]; then target="$name"; fi
    slice="$vendor/$target.xcframework/macos-arm64_x86_64"
    test -f "$slice/$name.framework/$name"
    link+=(-F "$slice" -framework "$name")
    if [[ "$name" == Libmpv ]]; then headers="$slice/Libmpv.framework/Headers"; fi
done
support=("$MPV_SUPPORT_ARTIFACTS"/*/*.xcframework/macos-arm64*)
(( ${#support[@]} )) || { echo "No macOS support artifacts found" >&2; exit 2; }
for slice in "${support[@]}"; do
    for item in "$slice"/*.framework; do
        name=${item##*/}
        case "${name%.framework}" in Libmpv|Libav*|Libsw*|Libplacebo) continue ;; esac
        link+=(-F "$slice" -framework "${name%.framework}")
    done
    link+=("$slice"/*.a)
done
for name in AppKit AVFoundation CoreAudio AudioToolbox CoreVideo CoreFoundation CoreMedia Metal VideoToolbox \
    IOKit OpenGL UniformTypeIdentifiers QuartzCore Security IOSurface CoreText CoreGraphics; do
    link+=(-framework "$name")
done

xcrun clang -Wall -Wextra -Werror -I "$headers" -c "$fixture/NextVideoPlaybackFixture.c" -o "$work/player.o"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors -module-cache-path "$work/modules" \
    -import-objc-header "$fixture/NextVideoPlaybackFixture.h" "$fixture/NextVideoPlaybackTests.swift" \
    app/SourcesShared/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,NextVideoBuffer}.swift \
    app/Sources/Player/{StreamRequestHeaderPolicy,PlayerMediaRequestIdentity,AudioLanguagePolicy}.swift \
    app/SourcesShared/JSProviders/{JSProviderURLPolicy,PinnedHTTPClient,CommunityStreamGateway}.swift \
    "$work/player.o" "${link[@]}" -lbz2 -liconv -lexpat -lresolv -lxml2 -lz -lc++ -o "$work/check"

ffmpeg -nostdin -hide_banner -loglevel error -filter_threads 2 -f lavfi -i "testsrc2=size=$size:rate=24:duration=14" \
    -f lavfi -i anullsrc=r=48000:cl=stereo:d=14 -map 0:v:0 -map 1:a:0 -map 1:a:0 \
    -metadata:s:a:0 language=jpn -metadata:s:a:1 language=eng -disposition:a:0 default -disposition:a:1 0 \
    "${codec[@]}" -g 24 -c:a aac -shortest "$work/synthetic.mkv"
cd "$work"
# The read-through assertion must extend past the last cached opening frame.
ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,pos -of csv=p=0 synthetic.mkv |
    awk -F, -v prefix="$prefix" '$2 >= prefix && $1 < 4 { found=1 } END { if (!found) exit 1 }'
env -i HOME="$work" TMPDIR="$work/" PATH=/usr/bin:/bin NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 ./check "$@"
