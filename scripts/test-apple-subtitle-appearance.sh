#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/caption-appearance.XXXXXX)
trap 'rm -rf "$out"' EXIT
compile=(nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization)
style=app/Sources/Player/SubtitleStyle.swift
# The transport DTO types are sufficient for the real presentation and overlay.
sed '/^    private struct External: /,$d' app/SourcesShared/SubtitleReferenceNativeQuery.swift > "$out/Query.swift"
printf '}\n' >> "$out/Query.swift"
# Exercise the live engine's exact text rule builder with a recording item, without opening media.
{
  cat <<'SWIFT'
import AVFoundation
import CoreMedia
@MainActor final class CaptionAVFixture {
    final class Item { var textStyleRules: [AVTextStyleRule]? }
    final class Player { let currentItem: Item? = Item() }
    let player = Player()
    func attributes() -> [String: Any] {
        applyEmbeddedSubtitleTextStyle()
        return player.currentItem?.textStyleRules?.first?.textMarkupAttributes ?? [:]
    }
SWIFT
  sed -n '/^    private func applyEmbeddedSubtitleTextStyle()/,/^    }/p; /^    private static func argbComponents(/,/^    }/p' \
    app/Sources/Player/AVPlayerEngine.swift
  echo '}'
} > "$out/NativeRule.swift"
sources=("$style" "$out/NativeRule.swift" app/Sources/Player/AVEmbeddedSubtitleBackground.swift app/SourcesShared/SubtitleAppearanceSettings.swift app/Tests/SubtitleAppearanceFixtures.swift
    app/SourcesShared/LegacyWatchOwnership.swift
    app/SourcesShared/SourceBadgeGlyphs.swift app/SourcesShared/SourceBadgeRules.swift
    app/Sources/Player/PlainCaptionText.swift
    app/Sources/Player/SubtitleCueRenderer.swift app/SourcesShared/SubtitleReferencePresentation.swift
    "$out/Query.swift")
"${compile[@]}" -target "$(uname -m)-apple-macosx14.0" "${sources[@]}" app/Tests/SubtitleAppearanceTests.swift -o "$out/look"
"$out/look"
for target in iphoneos:arm64-apple-ios17.0 appletvos:arm64-apple-tvos17.0; do
  sdk=$(xcrun --sdk "${target%%:*}" --show-sdk-path)
  nice -n 15 xcrun swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -j 1 -target "${target#*:}" -sdk "$sdk" "${sources[@]}"
  echo "PASS ${target%%:*} caption settings and overlay"
done
