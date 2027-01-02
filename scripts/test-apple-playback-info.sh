#!/usr/bin/env bash
# Compile the maintained adapters against a local, changing media session. No app launch or stream.
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="${PLAYBACK_INFO_BUILD_DIR:-app/build/playback-info}"
mkdir -p "$build_dir"
player=app/Sources/Player
{
  echo 'import AVFoundation'
  sed -n '/^enum MPVHardwareDecodePolicy {/,/^}/p' "$player/MPVMetalViewController.swift"
  sed -n '/^enum ContentDynamicRange: String {/,/^}/p' "$player/HDRDisplayMode.swift"
  echo '@MainActor enum FrameRateFixture {'
  echo '    static let suite = UUID().uuidString'
  echo '    @MainActor enum UserDefaults { static let standard = Foundation.UserDefaults(suiteName: suite)! }'
  sed -n '/^    static let matchFrameRateKey =/,/^    static let defaultMatchFrameRate =/p' "$player/HDRDisplayMode.swift"
  sed -n '/^    private static var matchFrameRateEnabled:/,/^    }/p' "$player/HDRDisplayMode.swift"
  echo '    static var enabled: Bool { matchFrameRateEnabled }'
  echo '}'
  echo 'extension MPVFixture {'
  sed -n '/^    func playbackStats(/,/^    }/p' "$player/MPVMetalViewController.swift"
  echo '}'
  echo 'extension AppleFixture {'
  sed -n '/^    func playbackStats(/,/^    }/p' "$player/AVPlayerEngine.swift"
  echo '}'
} > "$build_dir/Adapters.swift"
swiftc -target "$(uname -m)-apple-macos14.0" -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -parse-as-library \
  "$player/PlaybackMetadataFacts.swift" "$player/PlaybackInfo.swift" "$player/AVPlaybackInfo.swift" \
  "$build_dir/Adapters.swift" app/Tests/PlaybackInfoTests.swift -o "$build_dir/check"
"$build_dir/check"
ui=(app/SourcesShared/AddonDisplayText.swift app/SourcesShared/AddonSourceDisplay.swift app/SourcesShared/SourcePresentationPolicy.swift "$player/PlaybackMetadataFacts.swift" "$player/PlaybackInfo.swift" "$player/PlaybackMeters.swift" "$player/PlaybackInfoReadout.swift"
    "$player/ApplePlaybackOutput.swift" app/Tests/PlaybackInfoPresentationTests.swift)
flags=(-swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -parse-as-library)
swiftc -target "$(uname -m)-apple-macos14.0" "${flags[@]}" -D VORTX_AETHER_ENGINE "${ui[@]}" -o "$build_dir/presentation"
"$build_dir/presentation"
meters=("$player/PlaybackMetadataFacts.swift" "$player/PlaybackInfo.swift" "$player/PlaybackMeters.swift"
        app/SourcesShared/DownloadRateLabel.swift app/Tests/PlaybackMeterTests.swift)
swiftc -target "$(uname -m)-apple-macos14.0" "${flags[@]}" "${meters[@]}" -o "$build_dir/meters"
"$build_dir/meters"
for pair in iphoneos:ios16.0 appletvos:tvos18.0; do
  sdk=${pair%:*}
  xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "arm64-apple-${pair#*:}" \
    -typecheck "${flags[@]}" -D VORTX_AETHER_ENGINE "${ui[@]}" "$player/AVPlaybackInfo.swift"
  xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "arm64-apple-${pair#*:}" \
    -typecheck "${flags[@]}" "$player/PlaybackMetadataFacts.swift" "$player/PlaybackInfo.swift" "$player/AVPlaybackInfo.swift" \
    "$build_dir/Adapters.swift" app/Tests/PlaybackInfoTests.swift
  xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "arm64-apple-${pair#*:}" \
    -typecheck "${flags[@]}" "${meters[@]}"
  echo "PASS $sdk readout, output route, adapters, meters and format descriptions"
done
