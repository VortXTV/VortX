#!/usr/bin/env bash
# Synthetic transport streams and an injected reader. No external requests or app build.
set -euo pipefail
cd "$(dirname "$0")/.."
base="${LIVE_RECORDING_TEST_DIR:-app/build}"
mkdir -p "$base"
dir=$(mktemp -d "$base/live-recording.XXXXXX")
trap 'rm -rf "$dir"' EXIT
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  app/SourcesShared/JSProviders/{JSProviderURLPolicy,PinnedHTTPClient}.swift \
  app/SourcesShared/{ReceiverURLPolicy,AirPlayVideoPolicy,ThemeFileJSON,LiveGuide,LiveTVPreferences,LiveResponsePermissions,LiveRecordingMedia,LiveRecordingRules,LiveRecordingVault,LiveRecordingPlayback,LiveRecordingSession}.swift \
  app/Tests/LiveRecordingTests.swift -o "$dir/check"
"$dir/check" "$dir"

# The isolated authority fixture also needs its production viewer and lifecycle wiring.
for host in app/SourcesiOS/iOSLiveView.swift app/SourcesTV/LiveView.swift; do
  grep -Fq 'LiveRecordingsButton()' "$host" || { echo "Missing Recordings action in $host"; exit 1; }
done
check_recording_guard() {
  grep -Fq "$2" "app/SourcesShared/$1.swift" || { echo "Missing $1 guard for $2"; exit 1; }
}
check_recording_guard LiveRecordingView 'VortXSyncManager.shared.isSignedIn'
check_recording_guard LiveRecordingView 'RecommendationFeedback.shared.viewer == viewer'
check_recording_guard LiveRecordingView 'access.allowsAlternatives'
check_recording_guard LiveRecordingView 'access.catalogue?.id == catalogue.id'
check_recording_guard LiveRecordingView 'LiveViewerLease.refusedChannels(in: rows, recording: true'
check_recording_guard LiveRecordingView 'LiveViewerLease.allowances(in: rows, installed: CoreBridge.shared.addons, recording: true)'
check_recording_guard LiveRecordingView 'LiveMultiviewDirect.headerLimit(headers, supplied: limits[station]'
check_recording_guard LiveRecordingView 'session.start(source, permission: approved)'
check_recording_guard LiveRecordingView 'if phase == .background'
check_recording_guard LiveRecordingView '.onDisappear { retire() }'
check_recording_guard LiveRecordingView '.onExitCommand(perform: back)'
check_recording_guard LiveRecordingView '.onPlayPauseCommand'
check_recording_guard LiveRecordingSession 'player.allowsExternalPlayback = false'
check_recording_guard DevicePlaybackMemory 'LiveRecordingStorage.retire()'
check_recording_guard DevicePlaybackMemory 'LiveRecordingStorage.retire(profileID: profileID)'
check_recording_guard DevicePlaybackMemory 'LiveRecordingStorage.reconcile()'
check_recording_guard RecommendationFeedback 'LiveRecordingStorage.retire(profileID: id)'
check_recording_guard RecommendationFeedback 'LiveRecordingStorage.reconcile(retaining: profiles)'
echo 'PASS  Apple recording host wiring'
