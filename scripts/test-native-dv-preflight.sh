#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
preflight_test_dir=$(mktemp -d app/build/native-preflight-tests.XXXXXX)
# Optional baseline uses the exact old engine methods against the same fixture/policy. No checkout or media.
if [[ $# -gt 0 ]]; then
  git show "$1:app/Sources/Player/AVPlayerEngine.swift" > "$preflight_test_dir/engine.swift"
else
  cp app/Sources/Player/AVPlayerEngine.swift "$preflight_test_dir/engine.swift"
fi
{
  printf '%s\n' 'import Foundation' 'import AVFoundation'
  if grep -Fq 'enum AVSubtitleRequestRetirementCause' "$preflight_test_dir/engine.swift" app/Sources/Player/*.swift 2>/dev/null; then
    printf '%s\n' 'enum AVSubtitleRequestRetirementCause { case successor, ownerRevoked, uncertainNativeCommit }'
  fi
  printf '%s\n' 'enum DVPlaybackPolicy {'
  sed -n '/    enum NativePreAttachOutcome:/,/    \/\/ MARK: - HLS start position/p' \
    app/Sources/Player/DVPlaybackPolicy.swift | sed '$d'
  printf '%s\n' '}' '@MainActor extension PreflightFixtureEngine {'
  # The same current read-only phase accessor/policy is used on both sides of the baseline comparison;
  # only actual old begin/attach/invalidate methods are swapped, isolating missing production transitions.
  sed -n '/    var nativeStartupPhase:/,/^    }/p' app/Sources/Player/AVPlayerEngine.swift \
    | sed 's/var nativeStartupPhase:/var phase:/'
  # Current invalidation calls this actual pure counter retirement before other teardown.
  # Historical engine inputs without that helper retain their original behavior.
  if grep -Fq '    private func retireSubtitleAlignment() {' "$preflight_test_dir/engine.swift"; then
    grep -Fq '    private var subtitleAlignmentGeneration: UInt64 = 0' "$preflight_test_dir/engine.swift" || {
      printf '%s\n' 'Missing current AV alignment retirement state' >&2
      exit 1
    }
    sed -n '/    private func retireSubtitleAlignment() {/,/^    }/p' "$preflight_test_dir/engine.swift" \
      | sed 's/private func /func /'
  elif grep -Fq '    private func retireSubtitleAlignment(revealRequestedFile: Bool = true,' "$preflight_test_dir/engine.swift"; then
    # The owned-alignment retirement (0a45fbd32) now resolves request and publication state this fixture does not
    # model; its own tests cover that. Here it keeps the counter retirement the preflight sequence depends on.
    printf '%s\n' \
      '    func retireSubtitleAlignment(revealRequestedFile: Bool = true, cause: AVSubtitleRequestRetirementCause? = nil) {' \
      '        subtitleAlignmentGeneration &+= 1' \
      '    }'
  fi
  # Subtitle contribution sharing (0a45fbd32) retires and publishes a contribution object the fixture does not
  # model; its own tests cover it. The item replacement itself is the actual production method.
  if grep -Fq '    private func retireSubtitleContributionLoad() {' "$preflight_test_dir/engine.swift"; then
    printf '%s\n' '    func retireSubtitleContributionLoad() {}' \
      '    func publishSubtitleContributionLoad(for token: PlayerLoadToken) {}'
    sed -n '/    private func replaceContributionPlayerItem(with replacement: AVPlayerItem?) {/,/^    }/p' \
      "$preflight_test_dir/engine.swift" | sed 's/private func /func /'
  fi
  sed -n '/    func invalidateLoadToken() {/,/^    }/p' "$preflight_test_dir/engine.swift" \
    | sed '/^[[:space:]]*#if os(tvOS)/,/^[[:space:]]*#endif/{ /^[[:space:]]*#/d; }'
  sed -n '/    private func pendingLoadIsCurrent(/,/    \/\/ MARK: - External engine mode/p' \
    "$preflight_test_dir/engine.swift" \
    | sed '$d; /^[[:space:]]*#if os(tvOS)/d; /^[[:space:]]*#endif/d; s/private func /func /'
  printf '%s\n' '}'
} > "$preflight_test_dir/production-methods.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/ApplePlaybackRecoveryPolicy.swift app/Sources/Player/TVDisplayPlaybackHold.swift \
  app/Sources/Player/MPVTrack.swift app/Sources/Player/PlayerStallPolicy.swift app/Sources/Player/AudioLanguagePolicy.swift \
  "$preflight_test_dir/production-methods.swift" app/Tests/NativeDVPreflightMethodTests.swift \
  -o "$preflight_test_dir/preflight"
"$preflight_test_dir/preflight"

emit_switch_clock() {
  sed -n '/^    private struct SwitchState: Sendable {/,/^    private static func settleSwitchEndIfCurrent(/p' \
    app/Sources/Player/HDRDisplayMode.swift | sed '/^[[:space:]]*#if os(tvOS)/d; /^[[:space:]]*#endif/d'
  sed -n '/^    private static func settleSwitchEndIfCurrent(/,/^    }/p' app/Sources/Player/HDRDisplayMode.swift | sed '1d'
}

# Run display requests, readbacks and release against a copying display manager.
{
  printf '%s\n' 'enum DVPlaybackPolicy {'
  sed -n '/^    struct DisplayRequest: Equatable {/,/^    struct DisplayRequestLedger {/p' app/Sources/Player/DVPlaybackPolicy.swift
  sed -n '/^    struct DisplayRequestLedger {/,/^    }/p' app/Sources/Player/DVPlaybackPolicy.swift | sed '1d'
  printf '%s\n' '}'
  sed -n '/^enum ContentDynamicRange: String {/,/^}/p' app/Sources/Player/HDRDisplayMode.swift
  sed '/^    \/\/ PRODUCTION/,$d' app/Tests/TVDisplayOwnershipTests.swift
  emit_switch_clock
  printf '%s\n' '    @MainActor'
  sed -n '/^    private static var displayRequestLedger = /,/^    static func request(/p' app/Sources/Player/HDRDisplayMode.swift
  sed -n '/^    static func request(/,/^    }/p' app/Sources/Player/HDRDisplayMode.swift | sed '1d'
  printf '%s\n' '    @MainActor'
  sed -n '/^    static func reset(in window: UIWindow?)/,/^    }/p' app/Sources/Player/HDRDisplayMode.swift
  sed -n '/^    \/\/ PRODUCTION/,$p' app/Tests/TVDisplayOwnershipTests.swift
} > "$preflight_test_dir/display.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$preflight_test_dir/display.swift" -o "$preflight_test_dir/display"
"$preflight_test_dir/display"

# Replay the actual renderer adapters and transport interception against
# mutable local doubles. No UIKit surface, HDMI display or media is required.
player=app/Sources/Player
{
  cat app/Tests/TVDisplayPlaybackHoldTests.swift
  # The app may receive AVKit's Start before VortX has ever set display criteria.
  printf '%s\n' 'private enum SwitchFixture {' '    @MainActor static var criteriaManager: DisplayManager?' \
    '    static func note(_ text: String) {}'
  emit_switch_clock
  printf '%s\n' '    @MainActor'
  sed -n '/^    static var nativeDisplaySwitchSettled: Bool {/,/^    }/p' "$player/HDRDisplayMode.swift"
  printf '%s\n' '}'
  for source in "$player/MPVMetalViewController.swift" "$player/AVPlayerEngine.swift" \
                "$player/AetherEngine/AetherEngineController.swift"; do
    sed -n '/^extension .*: TVDisplayPlaybackParticipant {/,/^}/p' "$source"
  done
  printf '%s\n' 'extension AVPlayerEngineController {'
  sed -n '/^    func play() {$/,/^    }/p; /^    func pause() {$/,/^    }/p; /^    func togglePause() {$/,/^    }/p' "$player/AVPlayerEngine.swift"
  printf '%s\n' '}' 'extension MPVMetalViewController {'
  sed -n '/^    private func getFlag(_ name: String) -> Bool {/,/^    }/p' "$player/MPVMetalViewController.swift"
  printf '%s\n' '    @discardableResult'
  sed -n '/^    private func setFlag(_ name: String, _ flag: Bool) -> Bool {/,/^    }/p' "$player/MPVMetalViewController.swift"
  printf '%s\n' '}' 'extension AetherEngineController {'
  sed -n '/^    func play() {$/,/^    func togglePause()/p' "$player/AetherEngine/AetherEngineController.swift"
  sed -n '/^    func togglePause()/,/^    }/p' "$player/AetherEngine/AetherEngineController.swift" | sed '1d'
  printf '%s\n' '}'
} | sed 's/#if os(tvOS)/#if DISPLAY_FIXTURE/g' > "$preflight_test_dir/display-playback.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -D DISPLAY_FIXTURE \
  "$player/TVDisplayPlaybackHold.swift" "$preflight_test_dir/display-playback.swift" -o "$preflight_test_dir/display-playback"
"$preflight_test_dir/display-playback"
