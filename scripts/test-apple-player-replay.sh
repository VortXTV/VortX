#!/usr/bin/env bash
# Real replay state machine and caption preference policy against a RAM-only player.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-app/build/player-replay}
mkdir -p "$out"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -j 1 -num-threads 1 -parse-as-library -target "$(uname -m)-apple-macos14.0" \
    app/Sources/Player/{AudioLanguagePolicy,MPVTrack,TrackSelector,SeriesSubtitleContinuity,PlayerReplayTools}.swift \
    app/Tests/PlayerReplayToolsTests.swift -o "$out/replay"
"$out/replay"
for engine in standard optional; do
    flags=(-parse-as-library)
    if [[ "$engine" == optional ]]; then flags+=(-D VORTX_AETHER_ENGINE); fi
    nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
        -j 1 -num-threads 1 "${flags[@]}" \
        app/Sources/Player/PlayerReplayDriver.swift app/Tests/PlayerReplayDriverTests.swift -o "$out/driver"
    "$out/driver"
done
# Both shells must feed real decoder samples through the same tested controls. The TV shell
# deliberately has no local mute button and cannot observe the television's own speakers.
python3 - <<'PY'
from pathlib import Path
for tv, path in [(False, 'app/Sources/PlayerScreen.swift'), (True, 'app/SourcesTV/TVPlayerView.swift')]:
    source = Path(path).read_text()
    for needle in ['openPanel(.replay)', 'replayTools.items(', 'replayTools.perform(',
                   'replayTools.tick(replayInput, settled: event.transportSettled)',
                   'PlayerReplayTools.isManualSeek(reason) ? replayInput : nil',
                   'if reason != "replay" { replayTools.seek(to: target, manual: handled ? nil : manualRewind) }',
                   'allowsRewind: privatePlayback == nil', 'rewindRow: item',
                   'if id < 0 { replayTools.rememberPrimary(replayInput) }',
                   'if action != .onMute && action != .onRewind { sceneCare.userChangedAudio() }',
                   'replayTools.revalidateRewindViewer()', 'replayTools.durationChanged(d)',
                   'if replayTools.ownsTemporarySubtitle(on: coordinator.player) { return .off }',
                   'replayTools.subtitleChoiceChanged()', 'trailer: isTrailer', 'partyLobby.connected',
                   'replayTools.cancel()']:
        assert needle in source, f'{path} missing {needle}'
    assert source.count('if replayTools.isActive, replayInput == nil { replayTools.cancel() }') >= 3
    if tv:
        assert 'replayTools.seek(to: partyTarget, manual: replayInput)' in source
        assert 'seekTo: { position in issueSeek(to: position, reason: "system-seek") }' in source
        assert 'guard !showOptions || panelKind == .replay' in source
        assert 'mute: nil' in source and 'accessibilityID: "player.replay"' in source
        assert 'invokingPanelRow = rows[optionRow].accessibilityID' in source
        assert 'openPanel(previous.page, preferredAccessibilityID: previous.row)' in source
    else:
        assert 'Row(id: "replay.\\(action.rawValue)"' in source
        assert 'replayTools.seek(to: target, manual: replayInput)' in source
        assert 'replayTools.seek(to: position, manual: replayInput)' in source
        assert 'action == .playPause, panel == .replay' in source
        assert 'replayTools.muteChanged(replayInput)' in source and 'mute: player.replayMute' in source
for path in ['AVPlayerEngine.swift', 'MPVMetalViewController.swift', 'AetherEngine/AetherEngineController.swift']:
    source = Path('app/Sources/Player', path).read_text().split('var replayMediaEligible: Bool {')[1]
    gate = source.split('var replayTransportReady: Bool')[0]
    assert 'nativeMediaAdmission?() != false' in gate, f'{path} must recheck the media grant'
    if path == 'AVPlayerEngine.swift':
        assert 'replayInterstitials.currentEvent == nil' in gate
        assert 'AVReplayPolicy.covers(item.seekableTimeRanges' in gate
        available = source.split('func replaySubtitleAvailable(')[1].split('func applyReplaySubtitle(')[0]
        assert 'AVReplayPolicy.localLegible(asset.url, restrictions: asset.referenceRestrictions)' in available
        assert 'subtitleRenderer.hasCues && externalSubtitlePermit?() != false' in available
for name in ['DevicePlaybackMemory', 'RecommendationFeedback', 'SettingsBackup']:
    assert '"vortx.local.rewindCaptions.v1."' in Path('app/SourcesShared', name + '.swift').read_text(), name
print('PASS Apple player and remote integration')
PY
