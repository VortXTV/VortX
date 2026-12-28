#!/usr/bin/env bash
# Focused Apple policy lane. Use the same model extraction as the episode picker.
set -euo pipefail
cd "$(dirname "$0")/.."
out_root="${MIX_CHECK_DIR:-$PWD/app/build}"
mkdir -p "$out_root"
out="$(mktemp -d "$out_root/series-mixes.XXXXXX")"
trap 'rm -rf "$out"' EXIT
node scripts/extract-random-pick-models.cjs "$PWD" > "$out/models.swift"
# Preserve the actual player metadata fields without pulling in the unrelated account runtime.
sed -n '/^struct PlaybackMeta: Hashable {$/,/^    var usesSeriesLifecycle:/p' app/SourcesShared/StremioAccount.swift | sed '$d' >> "$out/models.swift"
echo '}' >> "$out/models.swift"
nice -n 15 xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -target "$(uname -m)-apple-macosx14.0" -parse-as-library -j 1 -module-cache-path "$out_root/module-cache" \
  "$out/models.swift" app/SourcesShared/{RandomPickPolicy,ReleaseAgenda,PlaybackTitleQueuePolicy,SourceIndexContract,SourceIndexIdentity,AppleCWSeasonRolloverPolicy,SeriesMix}.swift \
  app/Tests/SeriesMixTests.swift -o "$out/checks"
"$out/checks"
python3 - <<'PY'
from pathlib import Path
def source(name):
    return Path("app/Sources" + name + ".swift").read_text()
assert "SeriesMixLibraryView()" in source("iOS/iOSRootView")
assert "SeriesMixLibraryView()" in source("TV/LibraryView")
ui = source("Shared/SeriesMixLibraryView")
for call in ["iOSEpisodeStreams(", "CoreEpisodeStreams(", "RandomPickPlayIntent(", "intent.bind(",
             "beginSeriesMixPreview(", "awaitCWLaunchEpisodes(", "appleCWLaunchEpisodes(",
             "editableBadgeVisit", "isNavigationCurrent(", "stillOwnsCurrentContext(",
             "accountReconnectRequired", "engineObservationActive", "gate.playerActive",
             "effectiveWatchedVideoIDs(", "watchedVideoIds(", "TraktEpisodeShadow.watchedVideoIDs(",
             "SeriesMixEditor(", "resetProgress()", ".move(", ".remove(", "cancelPreview("]:
    assert call in ui, call
assert "capturePlaylistImportTarget()" in ui and "appendCandidates(" in ui and "queue.showEditor()" in ui
assert "initialVideoID != nil && playbackQueueToken != nil" in source("iOS/iOSDetailView")
assert ui.count("session.suspend()") >= 2 and "route?.intent.revoke()" in ui
assert "PlaybackTitleQueue.shared.editorID == nil" in ui
assert ".advance(" not in ui.split("func play(_ pick: Preview)")[1].split("private func acceptedStart")[0]
assert "route?.start.revoke()" in ui and "route?.episode.id == pick.id" in ui
play = ui.split("func play(_ pick: Preview)", 1)[1].split("private func acceptedStart", 1)[0]
assert play.index("beginSeriesMixPlay(") < play.index("await core.awaitCWLaunchEpisodes(") < play.index("intent.bind(")
assert "owns()" in play.split("let intent = RandomPickPlayIntent(", 1)[1]
assert "owns()" in play and "request == pick.id" in play and "seriesMixPlayReady(" in play
assert "streamType: \"series\", streamId: videoID" in source("Shared/CoreBridge")
owner = source("Shared/CoreBridge").split("private func seriesMixOwner(", 1)[1].split("private func loadDirectMetadata(", 1)[0]
assert owner.index("let intent = ownedMetadataIntent") < owner.index("return { [weak self]") < owner.index("nativeMetadataIntentIsCurrent(intent)")
assert "self.ownedMetadataSelection == selection" in owner and "metadataSelectionIsCurrent(selection)" in owner
assert "gate.playerActive) { if $0 { session.suspend() } }" in ui
assert ui.count(".onDisappear { route.start.cancelUnlessPresented() }") == 2
ios = source("iOS/iOSDetailView").split("struct iOSEpisodeStreams: View")[1]
tv = source("TV/DetailView").split("struct CoreStreamList: View")[1]
episode = source("TV/DetailView").split("struct CoreEpisodeStreams: View", 1)[1].split("struct CoreStreamList: View", 1)[0]
for page, intent in [(ios, "randomPickPlayIntent"), (episode, "randomPlayIntent")]:
    assert page.index("seriesMixStart?.isPrepared(ticketID: " + intent + "?.ticketID") < page.index("core.loadMeta(")
assert ios.count("seriesMixStart?.handoff(ticketID: randomPickPlayIntent?.ticketID, meta: pm)") == 2
assert tv.count("seriesMixStart?.handoff(ticketID: randomPlayIntent?.ticketID, meta: meta)") == 4
for caller, ownership, launch in [(ios, "presentation?.id == item.id", "launch"), (source("TV/RootTabView"), "presenter.request?.id == req.id", "req")]:
    receipt = caller.split("onSeriesMixStarted: {", 1)[1].split("},", 1)[0]
    assert "guard " + ownership in receipt and launch + ".seriesMixLaunch?.accept(" in receipt
for player in [source("/PlayerScreen"), source("TV/TVPlayerView")]:
    start = player.split("private func publishAssetSanityStartEffectsIfNeeded(", 1)[1].split("rememberAcceptedSeriesChoice()", 1)[0]
    assert start.index("automaticHistoryDuration(") < start.index("PlaybackTitleQueue.shared.acceptStarted(") < start.index("onSeriesMixStarted?(")
    assert start.count("onSeriesMixStarted?(") == 1 and player.count("onSeriesMixStarted?(") == 1
    assert "playbackQueueToken == nil" in start and "pendingAdvance == nil" in start and "coordinator.player?.activeLoadToken == loadToken" in start
assert "hasScheduledVideos != true" in ui
assert "guessStream: false" in source("Shared/CoreBridge")
assert "vortx.local.seriesMixes.v1." in source("Shared/SettingsBackup")
assert "SeriesMixBook.purge(viewer: badgeKey)" in source("Shared/Profiles")
assert "SeriesMixBook.purge(viewer: prefix + id)" in source("Shared/Profiles")
for forbidden in ["URLSession", "markWatched(", "saveProgress(", "finishedWatching(", "streamId:", ".requestNext("]:
    assert forbidden not in ui, forbidden
print("PASS Apple Library links, owner gates, local-only purge, exact touch/TV episode routes")
PY
