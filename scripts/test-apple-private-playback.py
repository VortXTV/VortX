#!/usr/bin/env python3
"""Run the real player persistence boundaries against synthetic spies, without an app build."""
import pathlib
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parents[1]
scratch = pathlib.Path(sys.argv[1]).resolve()
scratch.mkdir(parents=True, exist_ok=True)


def read(file):
    return (root / file).read_text()


def method(source, signature):
    start = source.index("    private " + signature)
    return source[start:source.index("\n    }", start) + 6]


def run(name, *sources):
    binary = scratch / name
    subprocess.run(["swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-parse-as-library", "-warnings-as-errors", *sources, "-o", binary], check=True)
    subprocess.run([binary], check=True)


touch = read("app/Sources/PlayerScreen.swift")
tv = read("app/SourcesTV/TVPlayerView.swift")
shared = ["func publishAssetSanityStartEffectsIfNeeded(", "func automaticHistoryDuration(", "var seriesStickyKey:", "func rememberSeriesAudio("]
fixture = read("app/Tests/PrivatePlaybackBoundaryTests.swift")
models = read("app/SourcesShared/CoreModels.swift")
index = models.index("    static func engineWritesAllowed(")
fixture = fixture.replace("// ENGINE WRITES", models[index:models.index("\n    }", index) + 6])
for source, key, methods in [
    (touch, "TOUCH", ["func recordLastStream(", "func restartFromBeginning(", "func reportProgress(", "func reportSeek(", "var engineWritesOpen:", "func saveAccountProgress("]),
    (tv, "TV", ["var engineOwnsDisplayedVideo:", "var continuityChoice:", "func saveProgress(", "func flushExitProgress("]),
]:
    fixture = fixture.replace("// " + key + " METHODS", "\n".join(method(source, m) for m in shared + methods))
bridge = read("app/SourcesShared/CoreBridge.swift")
start = bridge.index("    @MainActor private func applyPlayerActiveOnOwner(")
active = bridge[start:bridge.index("\n    }", start) + 6]
fixture = fixture.replace("// PLAYER DEPTH", active)
test = scratch / "Boundary.swift"
test.write_text(fixture)
run("Boundary", test, root / "app/SourcesShared/SourceSettlementPolicy.swift",
    root / "app/SourcesShared/EpisodeResolutionBudget.swift")
run("Session", root / "app/SourcesShared/ReceiverURLPolicy.swift", root / "app/SourcesShared/PrivatePlaybackSession.swift",
    root / "app/SourcesShared/PrivatePlaybackControls.swift", root / "app/SourcesShared/SourcePlayerChoicePolicy.swift",
    root / "app/Tests/PrivatePlaybackSessionTests.swift")

# Check the host seams not available to a standalone Swift test. Method bodies above are executed.
for player in [touch, tv]:
    for boundary in ["func hopToNextSource(", "func switchStream(", "var currentSourceGroups:",
                     "func rememberAcceptedSeriesChoice(", "func rememberWatchedSourceClass(",
                     "func contributeContainerLanguagesIfNeeded(", "func schedulePlaybackPrefsSave("]:
        assert "privatePlayback == nil" in method(player, boundary), boundary
    for line in player.splitlines():
        if "RecentPlayback.shared.record(" in line:
            assert "privatePlayback == nil" in line, line
    assert ".localPlaybackOnly(privatePlayback != nil)" in player
    assert ".privatePlaybackLifetime(privatePlayback" in player
    assert "privatePlayback == nil" in method(player, "func requestManualEpisodeNavigation(")
    assert "privatePlayback == nil" in method(player, "var mayBrowsePlayer:")
    identity = player.index("onPlaybackIdentityCommitted(")
    assert "privatePlayback == nil" in player[identity - 300:identity]
    assert "privatePlayback == nil" in method(player, "var watchPartyCommittedLoad:")
    assert "privatePlayback == nil" in method(player, "var seriesStickyKey:")
    assert "return seriesStickyKey" in method(player, "var seriesSubtitleMemoryKey:")
    assert "setPlayerActive(false, flushProgressOnExit: privatePlayback == nil)" in player
assert "privatePlayback == nil" in method(touch, "func updateNowPlaying(")
assert "privatePlayback == nil" in method(tv, "func refreshNowPlaying(")
assert "privatePlayback == nil" in method(tv, "var shareLink:")
assert "privatePlayback == nil" in method(tv, "func maybeRouteToDefaultExternalPlayer(")
assert "privatePlayback == nil" in method(touch, "var canControlAirPlay:")
assert "privatePlayback == nil" in method(touch, "var castOwnsPlayback:")
assert "privatePlayback == nil" in method(touch, "func beginGoogleCast(")
for line in touch.splitlines():
    if "googleCast.retire()" in line or "googleCast.attach()" in line or "googleCast.detach()" in line:
        assert "privatePlayback == nil" in line
    if "googleCast.seek(" in line or "googleCast.setPaused(" in line or "googleCast.togglePause()" in line:
        assert "castOwnsPlayback" in line
assert "privatePlayback == nil" in method(touch, "var externalChooserTargets:")
assert "privatePlayback == nil" in method(touch, "var engineWritesOpen:")
detail = read("app/SourcesiOS/iOSDetailView.swift")
assert detail.count("case .privatePlayback(let session):") >= 2
assert detail.count("playPrivately: {") == 2
assert "if returningFromPrivatePlayback" in detail
assert read("app/SourcesTV/DetailView.swift").count("!presenter.closedPrivatePlayback") == 2
assert "privatePlayback: session" in read("app/SourcesTV/DetailView.swift")
assert "privatePlayback: req.privatePlayback" in read("app/SourcesTV/RootTabView.swift")
native = read("app/Sources/Player/AVPlayerEngine.swift")
assert "guard !localPlaybackOnly" in method(native, "func permitsAirPlayVideo(")
assert "if !localPlaybackOnly, adoptedPrepared == nil" in native
print("PASS private player and host wiring")
