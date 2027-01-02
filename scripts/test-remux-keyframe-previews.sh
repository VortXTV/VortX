#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out="$(mktemp -d "$PWD/app/build/remux-preview.XXXXXX")"
trap 'rm -f "$out/main.mp4" "$out/check"; rmdir "$out"' EXIT
ffmpeg -v error -nostdin -cpucount 1 -filter_threads 1 \
    -f lavfi -i 'testsrc2=size=1280x720:rate=12' -frames:v 15 -vf 'noise=alls=13:allf=t' \
    -c:v libx265 -g 12 -bf 0 -pix_fmt yuv420p10le -tag:v hvc1 -crf 12 -preset ultrafast \
    -x265-params pools=1:frame-threads=1:wpp=0:log-level=error:repeat-headers=0:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc \
    -an -movflags +empty_moov+default_base_moof+frag_keyframe "$out/main.mp4"
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
    app/Sources/Player/{DVPlaybackPolicy,VortXRemuxBuffer,RemuxPreviewDecoder}.swift \
    app/Tests/RemuxKeyframePreviewTests.swift -o "$out/check"
"$out/check" "$out/main.mp4"
