#!/usr/bin/env bash
# Device link and send-to-TV codecs: the Apple twins of the shared command codec and the send-to-TV envelope,
# replayed against the shared vectors files, then type checked on the tvOS (normal and Lite), iOS and macOS SDKs.
# Whole production files; no app build, device, relay, saved data or network. Fixed TEST keys only.
# Usage: scripts/test-device-codecs.sh [device-link-vectors.json] [send-to-tv-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

link_vectors="${1:-scripts/tests/fixtures/device-link-vectors.json}"
tv_vectors="${2:-scripts/tests/fixtures/send-to-tv-vectors.json}"
[[ -f "$link_vectors" ]] || fail "vectors file not found: $link_vectors"
[[ -f "$tv_vectors" ]] || fail "vectors file not found: $tv_vectors"

mkdir -p app/build
dir=$(mktemp -d app/build/device-codecs.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

support=app/SourcesShared/DeviceCodecSupport.swift
link=app/SourcesShared/DeviceLinkWire.swift
tv=app/SourcesShared/SendToTVEnvelope.swift

run() {
  local name=$1 vectors=$2
  shift 2
  nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library \
    -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$dir/mc" "$@" -o "$dir/$name"
  "$dir/$name" "$vectors"
}
run device-link "$link_vectors" "$support" "$link" app/Tests/DeviceLinkWireTests.swift
run send-to-tv "$tv_vectors" "$support" "$tv" app/Tests/SendToTVEnvelopeTests.swift

# The app targets compile the codecs on every Apple platform; Lite builds them with the embedded server off.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "$support" "$link" "$tv"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0
echo "device codecs: vectors replayed; type-checked on tvOS, tvOS Lite, iOS and macOS"
