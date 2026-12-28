#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build="${CAPTION_READING_BUILD_DIR:-app/build}"
mkdir -p "$build"
out=$(mktemp -d "$build/caption-reading.XXXXXX")
trap 'rm -rf "$out"' EXIT
{
  echo 'import Foundation'
  cat app/Sources/Player/PlainCaptionText.swift
  sed -n '/^enum SubtitleFileBudget {/,/^\/\/\/ Downloads external subtitle bytes/p' app/Sources/Player/SubtitleCueRenderer.swift
  echo 'enum DevicePlaybackMemory {'
  grep -E "^    static let (ownerKey|signedOutOwner) =" app/SourcesShared/DevicePlaybackMemory.swift
  echo '}'
} > "$out/Parser.swift"
for file in app/SourcesShared/{SettingsBackup,DevicePlaybackMemory}.swift; do
  grep -qF '"vortx.local.readingGlossary.v1."' "$file" || { echo "FAIL glossary privacy boundary in $file"; exit 1; }
done
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -parse-as-library \
  "$out/Parser.swift" app/SourcesShared/CaptionReading.swift app/Tests/CaptionReadingTests.swift -o "$out/tests"
"$out/tests"
sed '/^@main /,$d;s/^private final class Values/final class Values/' app/Tests/RecommendationFeedbackTests.swift > "$out/Owners.swift"
sed '/^enum DevicePlaybackMemory/,$d' "$out/Parser.swift" > "$out/Cues.swift"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -parse-as-library \
  "$out/Cues.swift" "$out/Owners.swift" app/SourcesShared/{RecommendationFeedback,CaptionReading}.swift \
  app/Tests/CaptionReadingOwnerTests.swift -o "$out/owners"
"$out/owners"
for file in app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift; do
  for anchor in 'CaptionReadingOverlay(' 'CaptionReadingPanel(' 'readingSession?.sample(' 'String(localized: "Chinese reading")'; do
    grep -qF "$anchor" "$file" || { echo "FAIL missing $anchor in $file"; exit 1; }
  done
done
{
  echo 'import Foundation'
  sed -n '/^struct PlayerLocalSubtitleSource: Sendable {/,/^    \/\/\/ Only the real installed-add-on/p' app/SourcesShared/PooledSubtitleSelectionPolicy.swift |
    sed '/private let guardedAddon:/d; /self.guardedAddon = nil/d; /Only the real installed-add-on/d'
  echo '}'
  sed '/^    private struct External: /,$d' app/SourcesShared/SubtitleReferenceNativeQuery.swift
  echo '}'
  for surface in MPVMetalViewController AVPlayerEngine SubtitleCueRenderer; do
    case "$surface" in
      AVPlayerEngine) type=AVPlayerEngineController ;;
      SubtitleCueRenderer) type=SubtitleOverlayView ;;
      *) type="$surface" ;;
    esac
    echo "extension $type {"
    sed -n '/^    var readingCaptionText: String? {/,/^    }/p' "app/Sources/Player/$surface.swift"
    echo '}'
  done
} > "$out/Port.swift"
ui=("$out/Parser.swift" "$out/Port.swift" app/SourcesShared/{SubtitleTimingContract,SubtitleTimingMath,ViewerSubtitleFile,ValueChangeObservation}.swift
    app/SourcesShared/CaptionReading{,Session,Views}.swift app/Tests/CaptionReadingPlayerTests.swift)
opts=(-swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -parse-as-library -D VORTX_AETHER_ENGINE)
nice -n 15 xcrun swiftc "${opts[@]}" -target "$(uname -m)-apple-macosx14.0" "${ui[@]}" -o "$out/player"
"$out/player" "$out"
for target in iphoneos:ios16.0 appletvos:tvos18.0; do
  sdk=$(xcrun --sdk "${target%%:*}" --show-sdk-path)
  nice -n 15 xcrun swiftc "${opts[@]}" -typecheck -sdk "$sdk" -target "arm64-apple-${target#*:}" "${ui[@]}"
  echo "PASS ${target%%:*} reading controls"
done
