#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
recovery_test_dir=$(mktemp -d app/build/apple-recovery-tests.XXXXXX)
# These are generated dependency-free slices of production declarations, not alternate implementations.
sed -n '/^struct AVPlayerRemuxStartupSignal:/,/^}/p' \
  app/Sources/Player/AVPlayerEngine.swift > "$recovery_test_dir/remux-signal.swift"
shared_sources=(
  app/Sources/Player/ApplePlaybackRecoveryPolicy.swift
  app/Sources/Player/MPVTrack.swift
  app/Sources/Player/PlayerStallPolicy.swift app/Sources/Player/AudioLanguagePolicy.swift
)
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "${shared_sources[@]}" app/Tests/AppleEngineSurfaceTransferTests.swift \
  -o "$recovery_test_dir/surface-transfer"
"$recovery_test_dir/surface-transfer"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "${shared_sources[@]}" app/Tests/PlayerBufferingRecoveryTests.swift -o "$recovery_test_dir/buffering"
"$recovery_test_dir/buffering"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "${shared_sources[@]}" "$recovery_test_dir/remux-signal.swift" \
  app/Tests/TVAVStartWatchdogPolicyTests.swift -o "$recovery_test_dir/startup"
"$recovery_test_dir/startup"
bash scripts/test-native-dv-preflight.sh
bash scripts/test-avplayer-subtitle-clock.sh
# Exercise the actual gate with split AVPlayer inventories and a replacement mpv track ID.
{
  echo 'extension AirPlayTrackOrder { mutating func publish() {'
  sed -n '/^            let firstAutomaticTrackPass = /,/^            }$/p' app/Sources/PlayerScreen.swift
  echo '}'
  sed -n '/^    private func captureSelectedAudioChoice()/,/^    }/p' app/Sources/PlayerScreen.swift |
    sed 's/private func captureSelectedAudioChoice()/func captureTouchAudio()/'
  sed -n '/^    private func captureSelectedAudioChoice()/,/^    }/p' app/SourcesTV/TVPlayerView.swift |
    sed 's/private func captureSelectedAudioChoice()/func captureTVAudio()/'
  echo '}'
} > "$recovery_test_dir/track-publication.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "${shared_sources[@]}" \
  "$recovery_test_dir/track-publication.swift" \
  app/Tests/NodeListenerRebindAndTVAudioRecoveryTests.swift -o "$recovery_test_dir/tracks"
"$recovery_test_dir/tracks"
# Capture the real choices on both hosts before exercising the replacement inventory.
{
  echo 'import Foundation'
  echo 'extension ReloadFixture {'
  sed -n '/^    private func captureSubtitleChoice()/,/^    }/p' app/Sources/PlayerScreen.swift |
      sed 's/private func captureSubtitleChoice()/func captureTouch()/'
  sed -n '/^    private func captureSubtitleChoice()/,/^    }/p' app/SourcesTV/TVPlayerView.swift |
      sed 's/private func captureSubtitleChoice()/func captureTV()/'
  for host in Touch TV; do
    source=app/Sources/PlayerScreen.swift
    if [[ "$host" == TV ]]; then source=app/SourcesTV/TVPlayerView.swift; fi
    echo "    func restore$host(applyAutomaticSelections: Bool) {"
    echo '        let preferences = TrackPreferences.current'
    awk '/^        var useAutomaticSubtitles = / { copy = 1 }
         copy { print }
         /^        if useAutomaticSubtitles/ { automatic = 1 }
         automatic && /^        }$/ { exit }' "$source"
    echo '    }'
  done
  echo '}'
} > "$recovery_test_dir/subtitle-capture.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "${shared_sources[@]}" app/SourcesShared/SubtitleTimingContract.swift "$recovery_test_dir/subtitle-capture.swift" \
  app/Tests/SubtitleReloadChoiceTests.swift -o "$recovery_test_dir/subtitle-reload"
"$recovery_test_dir/subtitle-reload"
# Local article-stream buffering and repeated-starvation recovery use the same Apple source gate.
bash scripts/test-local-nntp-playback.sh
bash scripts/test-player-first-frame-artwork.sh
bash scripts/test-random-pick.sh
bash scripts/test-playback-title-queue.sh
bash scripts/test-player-session-audio-presets.sh
bash scripts/test-mpv-output-policy.sh
bash scripts/test-source-quick-filters.sh
bash scripts/test-ranking-cache-concurrency.sh
