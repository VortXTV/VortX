#!/usr/bin/env bash
set -euo pipefail
# Type checks the real TV guide model, grid, Live TV memory and controls, and screens per platform SDK (tvOS 18,
# iOS 16, macOS 14) against signature stubs. No app build, device or network.
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/live-guide-views.XXXXXX)
trap 'rm -rf "$dir"' EXIT
{
  printf '%s\n' 'import Foundation'
  sed -n '/^indirect enum VortxJSON/,/^}/p' app/SourcesShared/VortxResourceBridge.swift
  sed -n '/^enum VortxNativeError/,/^}/p' app/SourcesShared/VortxNativeRuntime.swift
  printf '%s\n' 'enum VortxNativeHostPreferences {'
  sed -n '/^    static let forYouPrefix = /,/^    }$/p' app/SourcesShared/VortxNativeHostPreferences.swift
  printf '%s\n' '}'
  # ForYouViewStubs.swift names these For You and curation types; the guide never uses them, so empty
  # shapes are enough here (scripts/test-for-you-views.sh compiles the real ones).
  printf '%s\n' 'struct ForYouInterests {}' 'struct SmartCollection {}' 'struct CurationNativeEdit {}' 'struct VortxNativeHostFieldEdit {}'
} > "$dir/support.swift"
shared=(
  "$dir/support.swift" app/Tests/ForYouViewStubs.swift app/Tests/NetworkShareViewStubs.swift app/Tests/LiveGuideViewStubs.swift
  app/Tests/LiveViewStubs.swift app/SourcesShared/ValueChangeObservation.swift
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveGuideGrid.swift
  app/SourcesShared/LiveTVPreferences.swift app/SourcesShared/LiveTVControls.swift
)
check() {
  local sdk=$1 target=$2
  shift 2
  xcrun --sdk "$sdk" swiftc -typecheck -swift-version 5 -target "$target" "$@"
  local lite=""
  [[ " $* " == *" VORTX_NO_EMBEDDED_SERVER "* ]] && lite=" (Lite, VORTX_NO_EMBEDDED_SERVER)"
  printf 'type-checked: %s%s\n' "$target" "$lite"
}
check appletvsimulator arm64-apple-tvos18.0-simulator "${shared[@]}" app/SourcesTV/TVLiveGuideView.swift app/SourcesTV/LiveView.swift
# VortXTVLite compiles the same screens without the embedded server.
check appletvsimulator arm64-apple-tvos18.0-simulator -D VORTX_NO_EMBEDDED_SERVER "${shared[@]}" \
  app/SourcesTV/TVLiveGuideView.swift app/SourcesTV/LiveView.swift
check iphonesimulator arm64-apple-ios16.0-simulator "${shared[@]}" app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift
check macosx arm64-apple-macos14.0 "${shared[@]}" app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift
echo "TV guide and Live TV views: type-checked on tvOS (and Lite), iOS and macOS"
