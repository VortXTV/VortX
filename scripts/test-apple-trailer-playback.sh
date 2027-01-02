#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/trailer-playback.XXXXXX)
trap 'rm -rf "$dir"' EXIT

python3 - <<'WIRING'
from pathlib import Path
root = Path("app")
resolver = (root / "SourcesShared/YouTubeDirectResolver.swift").read_text()
secondary = resolver.split("private static func resolveV2(", 1)[1].split("private static func finishV2(", 1)[0]
assert "delivery(from: streaming" in secondary, "both trailer routes must honor the same dub and HLS selection"
assert secondary.index("if picked.isManifest") < secondary.index("await probeLegs(")
controller = (root / "Sources/Player/MPVMetalViewController.swift").read_text()
load = controller[controller.index("if needsTrailerProxy {"):]
park = controller.split("func parkAfterTerminalFailure(owner:", 1)[1].split("func takeLateOpenGrace", 1)[0]
assert "retirePendingTrailerPreparation()" in park, "a parked load must retire its deferred retry"
assert park.index("activeLoadToken == owner") < park.index("retirePendingTrailerPreparation()")
assert "prepareIfReady(" in load, "an active trailer retry must report synchronous admission"
assert load.index("prepareIfReady(") < load.index("trailerPreparationTask = Task")
assert 'network-timeout", "30"' in controller
for path in ["SourcesTV/TVInHeroTrailerView.swift", "SourcesiOS/InHeroTrailerView.swift"]:
    preview = (root / path).read_text()
    assert "loop: window == nil && volume == nil" in preview
    ended = preview.split("case MPVProperty.endFileEof:", 1)[1].split("default:", 1)[0]
    assert "YouTubeDirectResolver.endedEarly(url, at: reached) { playbackFailed() }" in ended
    finish = "end(whole: true)" if path.startswith("SourcesTV/") else "hidePreview(finished: true)"
    assert ended.index("playbackFailed()") < ended.index(finish)
    if path.startswith("SourcesTV/"):
        last = preview.split("private func end(whole:", 1)[1].split("\n    }\n", 1)[0]
        assert last.index("isCurrent()") < last.index("hidePreview(finished: true)") < last.index("onEnd?(whole)")
    assert "TrailerBackdropPlayingKey.self" in preview
    assert "trailerVideoProgress.observe(" in preview
    moving = preview.split("case .moving:", 1)[1].split("case .recover:", 1)[0]
    assert "trailerSoundEnabled" in moving, "audio readiness can change after first output"
    if path.startswith("SourcesiOS/"):
        refill = preview.split("case MPVProperty.pausedForCache:", 1)[1].split("case MPVProperty.endFileError:", 1)[0]
        assert refill.index("bufferingGrace.cachePauseChanged(") < refill.index("if paused && soundRequested { mutePreview() }")
        assert "setMuted(false)" not in refill and "hidePreview(" not in refill
        assert moving.index("bufferingGrace.rendered(owner: owner)") < moving.index("mpv.setMuted(false)")
        assert preview.count("setMuted(false)") == 1, "refill or timer alone must not restore sound"
surface = (root / "Sources/Player/MPVMetalPlayerView.swift").read_text()
assert surface.count("coordinator.onPropertyChange = nil") >= 2, "preview teardown releases the old callback"
tv = (root / "SourcesTV/TVPlayerView.swift").read_text()
rapid = tv.split("func recordRapidBufferingStartIfEligible()", 1)[1].split("let action =", 1)[0]
assert "!isTrailer" in rapid, "a trailer must not bypass proxy admission on a rapid buffering burst"
retry = tv.split("func retryLoad(resetAutoRetries:", 1)[1].split("startLoadTimeout()", 1)[0]
assert retry.index("guard issuedToken != nil") < retry.index("resumeSeconds = resume")
assert "resumeIsMidPlayRecovery = true" in retry
refused = retry.split("guard issuedToken != nil else", 1)[1].split("if isTrailer, resume", 1)[0]
assert "if isTrailer" in refused and "finishUnplayableTrailer()" in refused

# Every way a TV trailer can end for good offers the YouTube app first, and only once.
ending = tv.split("private func finishUnplayableTrailer()", 1)[1].split("\n    }\n", 1)[0]
assert ending.index("YouTubeAppOpener.openTrailer(") < ending.index('loadErrorMsg = "Trailer unavailable."')
assert "!triedYouTubeAppRescue" in ending and "triedYouTubeAppRescue = true" in ending
assert tv.count('loadErrorMsg = "Trailer unavailable."') == ending.count('loadErrorMsg = "Trailer unavailable."')
for owner, following in [("func hopToNextSource(", "The playing source is being abandoned"),
                         ("func recoverTrailer(", "func handleTrailerVideoStall("),
                         ("func handleTrailerVideoStall(", "func deferTrailerRetry("),
                         ("func stopTrailerResume(", "func recoverFromUnsettledResume(")]:
    assert "finishUnplayableTrailer()" in tv.split(owner, 1)[1].split(following, 1)[0], owner

# The first minute of a clip nothing else can play ends like a finished one: no offer, no note, no other lookup.
early = ending.split("if trailerStopsEarly, hasStartedPlaying {", 1)[1].split("return", 1)[0]
assert "leavePlayback()" in early and ending.index("if trailerStopsEarly") < ending.index("YouTubeAppOpener.openTrailer(")
# A seek past that minute ends it as well, while it still counts as a clip that played.
seek = tv.split("private func handleExhaustedSeekEOFRecovery(", 1)[1].split("\n    }\n", 1)[0]
assert seek.index("terminalAction(for: loadToken, kind: .error)") \
    < seek.index("if trailerStopsEarly, hasStartedPlaying { finishUnplayableTrailer(); return true }") \
    < seek.index("hasStartedPlaying = false") < seek.index("presentTerminalLoadFailure()")
given = tv.split("func recoverTrailer(", 1)[1]
assert given.index("if trailerStopsEarly, hasStartedPlaying { finishUnplayableTrailer(); return }") < given.index("trailerReplacement.isAnswering")
assert tv.index("guard !trailerStopsEarly else { return }") < tv.index("trailerReplacement.prepare(for: playing) { await")
# A trailer the viewer starts: the add-on's own, then a whole one from the title's pages, then YouTube with a look
# at its end. A preview, an extra and a named clip never ask the pages.
detail = (root / "SourcesTV/DetailView.swift").read_text()
started = detail.split("private func playFullTrailerInApp(", 1)[1].split("private func openTrailerInYouTubeApp(", 1)[0]
order = ["request.directURL", "guard tap != nil || request.youTubeID != nil", "await preferredTrailer(m)",
         "guard ownsTrailerAction(action), tap != nil || preferred != nil", "DirectTrailerSource.shared.clip(",
         "presenter.request = PlaybackRequest(url: clip.picture", "guard let yt else", "YouTubeDirectResolver.resolve(", "TrailerOpening.choose(", "if opening != .abandoned {", 'DirectTrailerSource.report("youtube"',
         "opening: opening.rawValue", "guard opening.plays, ownsTrailerAction(action)"]
assert [started.index(step) for step in order] == sorted(started.index(step) for step in order), "trailer sources out of order"
# A clip the viewer picked by name is looked at the same way, and stays that clip.
for name, video, owns in [("playExtra(_ video", "video.key", "ownsTrailerAction(action)"), ("playTrailerStream(", "yt", "isCurrent()")]:
    picked = detail.split("private func " + name, 1)[1].split("\n    }\n", 1)[0]
    steps = [f"YouTubeDirectResolver.resolve(videoID: {video}, maxHeight: 1080)", f"guard {owns} else {{ return }}",
             f"TrailerOpening.choose(resolved.videoURL, youTubeID: {video}) {{ {owns} }}", f"guard opening.plays, {owns} else {{ return }}",
             "presenter.request = PlaybackRequest(url: resolved.videoURL", f"trailerYouTubeID: stopsEarly ? nil : {video}", "trailerStopsEarly: stopsEarly"]
    rest = picked
    for step in steps:
        assert step in rest, f"{name}: {step}"
        rest = rest.split(step, 1)[1]
    assert "DirectTrailerSource" not in picked and "preferredTrailer(" not in picked, name
assert "?? stream.playableURL, isCurrent() else { return }" in picked, "the way without a direct answer asks once more"
assert "LiveStationPrivacy.shared.revision && presenter.request == nil" in picked and "targetIsCurrent(videoID: targetVideoID" in picked
# Only the latest choice can open the player. Check each direction of page/row cancellation.
begin = detail.split("private func beginTrailerAction(", 1)[1].split("\n    }", 1)[0]
assert begin.index("retireTrailerAction()") < begin.index("detailVisits.send()") < begin.index("return TrailerAction")
assert "retirePageTrailer: retireTrailerAction," in detail
visit = detail.split(".onReceive(detailVisits)", 1)[1].split("\n        }", 1)[0]
assert "cancelForReview(" in visit
cancel = detail.split("private func cancelForReview(", 1)[1].split("\n    }", 1)[0]
assert "sourceRowTask?.cancel()" in cancel and "watchPreparation.cancel()" in cancel and "retirePageTrailer()" not in cancel
for action, publish in [("playBest(\n", "let task = Task"),
                        ("presentCinemaIntro(", "cinemaIntro.wrappedValue = session")]:
    handler = detail.split("private func " + action, 1)[1].split("\n    }", 1)[0]
    assert handler.index("retirePageTrailer()") < handler.index(publish), action
assert "if !stream.isUsenet { sourceRowTask = task }" in detail
assert "guard let current = sourceHandoff.activate({ presenter.request == nil })" in detail
wait = detail.split("let result = await DebridCoordinator.shared.resolveExplicitUsenetPlayback(", 1)[1]
assert wait.index("waitIsCurrent?() != false") < wait.index("resolved.nativeUsenetLease?.close()") < wait.index("switch result")
download = detail.split("private func playDownloadedCopy(", 1)[1].split("\n    }", 1)[0]
assert download.index("retireTrailerAction()") < download.index("detailVisits.send()") < download.index("presenter.presentDownloaded")
handoff = detail.split("private func retirePendingPlayback()", 1)[1].split("\n    }", 1)[0]
assert all(call in handoff for call in ["retirePageTrailer()", "trackerPlaybackTask?.cancel()", "sourceRowTask?.cancel()"])
prompt = detail.split("!stream.isYouTubeTrailer, let url = playableURL(for: stream) {\n            Button {", 1)[1]
assert prompt.index("retirePendingPlayback()") < prompt.index("sourceHandoff.activate") < prompt.index("privateOffer =")
# Its lookup takes seconds. Leaving the page, a second press and every other choice of the viewer end it.
assert "guard !Task.isCancelled else { return false }" in detail.split("private func targetIsCurrent(", 1)[1].split("if let randomAttempt", 1)[0]
assert "@State private var sourceRowTask: Task<Void, Never>?" in detail and detail.count("await playTrailerStream(stream)") == 1
party = detail.split("WatchPartySourceChoice(meta: meta,", 1)[1]
assert party.index("retirePendingPlayback()") < party.index("sourceHandoff.retire()") < party.index("await playResolving")
pressed = detail.split("private func play(\n", 1)[1].split("\n    }", 1)[0]
assert pressed.index("retirePendingPlayback()") < pressed.index("sourceHandoff.retire()") < pressed.index("if stream.isYouTubeTrailer {") \
    < pressed.index("sourceRowTask = Task { @MainActor in await playTrailerStream(stream) }")
ends = detail.split("trackerPlaybackTask?.cancel()\n")[1:]
assert len(ends) == 10 and all(end.lstrip().startswith("sourceRowTask?.cancel()\n") for end in ends), "a late trailer must not open over a newer choice"
left = detail.split("sourceHandoff.disappear()", 1)[1].split("leaveTorBoxWaits()", 1)[0]
assert "sourceRowTask?.cancel()" in left
opens = {str(path.relative_to(root)): path.read_text().count("TrailerOpening.choose(") for path in root.glob("Sources*/**/*.swift")}
assert {path: count for path, count in opens.items() if count} == {"SourcesTV/DetailView.swift": 3, "SourcesShared/PosterTrailerMenu.swift": 1}, \
    "a pasted link, a cinema intro and a preview play as before"
menu = (root / "SourcesShared/PosterTrailerMenu.swift").read_text().split("let playback = await title.resolve(", 1)[1]
assert menu.index("TrailerOpening.choose(") < menu.index("if opening != .abandoned { playback?.report(opening: opening.rawValue) }") \
    < menu.index("self.pending == card else { return }") < menu.index("defer {"), \
    "a press that was replaced while the end was read must not clear the newer one"
assert menu.index("guard opening.plays else { return }") < menu.index("presenter.request = PlaybackRequest(")
asks = sorted(str(path.relative_to(root)) for path in root.glob("Sources*/**/*.swift") if "DirectTrailerSource.shared.clip(" in path.read_text())
assert asks == ["SourcesShared/PosterTrailer.swift", "SourcesShared/TrailerAutoplayView.swift", "SourcesTV/DetailView.swift", "SourcesiOS/iOSDetailView.swift"], asks
assert detail.count("DirectTrailerSource.shared.clip(") == 1
assert "|| DirectTrailerSource.serves(playURL)" in controller, "a short clip takes the small read ahead"

phone = (root / "Sources/PlayerScreen.swift").read_text()
recovery = phone.split("func retryLoad(resetAutoRetries:", 1)[1].split("func presentTerminalLoadFailure", 1)[0]
assert "guard loadRetryIntoPlayer(" in recovery and "presentTerminalLoadFailure()" in recovery
assert 'midPlayFailureResume = resume' in phone.split("func handleMidPlayFailure(", 1)[1].split("midPlayRecoveryCount +=", 1)[0]
for path in ["SourcesTV/TVPlayerView.swift", "Sources/PlayerScreen.swift"]:
    player = (root / path).read_text()
    assert "candidateToken == player.activeLoadToken" in player
    for route in ["useAVPlayerEngine", "canUseAVPlayerEngine", "routedToAVPlayer"]:
        getter = player.split("private var " + route + ": Bool {", 1)[1].split("\n    }", 1)[0]
        assert "if isTrailer" in getter and "isV2Enabled" not in getter
        if "manualEngineAVPlayer" in getter:
            assert getter.index("if isTrailer") < getter.index("manualEngineAVPlayer")
    assert "trailerVideoProgress.observe(" in player
    stall = player.split("func handleTrailerVideoStall(", 1)[1].split("func deferTrailerRetry(", 1)[0]
    assert "handleMidPlayFailure(" in stall and "mpv.seek(" not in stall
    assert "trailerVideoProgress.resumePosition(" in player
    assert "if isTrailer, let loadToken, midPlayFailureOwner == loadToken { return }" in player
    assert "guard isTrailer" in player
    retry = player.split("func retryLoad(resetAutoRetries:", 1)[1].split("startLoadTimeout()", 1)[0]
    assert "trailerRetry?.position ?? " in retry and "trailerRetry?.url ?? liveMountURL()" in retry
    assert "headers: isTrailer ? nil : curHeaders" in retry
    assert "player.seekForTrailerResume(to: t)" in player
    if player == tv:
        assert "pendingLibmpvResumeSeek = resume" in retry
        assert "startLibmpvResumeWatchdog(target: resume)" in retry
    else:
        issued = player.split("func loadRetryIntoPlayer(", 1)[1].split("return issuedToken", 1)[0]
        assert "pendingLibmpvResumeSeek = resumeTarget" in issued
        assert "midPlayFailureResume = resumeTarget" in issued
    bounded = player.split("func recoverTrailer(at", 1)[1].split("func handleTrailerVideoStall", 1)[0]
    ends = "finishUnplayableTrailer()" if player == tv else "presentTerminalLoadFailure()"
    assert "trailerRecovery.take(" in bounded and ends in bounded
    assert "retryLoad(trailerRetry: retry)" in bounded and "hopToNextSource(" not in bounded
    # One swap per presentation. The provider's own alternative goes first, then a fresh pair, then the end.
    assert bounded.index("alternate: alternate") < bounded.index("guard !trailerRecovery.attempted") < bounded.index("trailerReplacement.answer(")
    fresh = bounded.split("trailerReplacement.answer(", 1)[1]
    assert "(curURL ?? url) == playing" in fresh and "activeLoadToken == load" in fresh and ends in fresh
    assert fresh.index("trailerReplacement.mount(next)") < fresh.index("retryLoad(trailerRetry: retry)")
    assert bounded.index("if trailerReplacement.isAnswering {") < bounded.index("trailerRecovery.take(") and "trailerReplacement.cancel()" in player
    assert "if !slow { trailerReplacement.lose() }" in bounded.split("trailerRecovery.take(", 1)[0], \
        "a hard failure must not be dropped while a slow clip is looked up"
    # Only a clip that went slow may take its place back. A pause during that wait is not the end of it.
    assert "slowAt: slow ? standstill : nil" in bounded and "trailerDrawableCount(for: $0)" in bounded and "YouTubeDirectResolver.lastResort(for: playing)" in fresh
    assert fresh.index("if slow, !trailerReplacement.isLost, isPaused, hasStartedPlaying") < fresh.index("trailerRecovery.take("), "a pause must not spend the one swap"
    assert "if event.transportSettled, trailerReplacement.movedOn(" in stall, "a seek must not count as movement"
    assert stall.index("trailerReplacement.movedOn(to: event.seconds, drawables: drawn)") < stall.index("trailerVideoProgress.observe(")
    # A slow or silent clip that plays on is opened from the same address again. Only a real failure gives it up at once.
    assert "if !slow { giveUp() }" in bounded and bounded.count("YouTubeDirectResolver.playbackFailed(") == 1
    assert bounded.index("if !slow { giveUp() }") < bounded.index("alternateRendition(for: playing)")
    assert "DirectTrailerSource.shared.forget(playing)" in bounded, "a clip that failed is not opened again"
    assert bounded.count("giveUp()") == 3, "a taken alternative and the end of the tries give the clip up too"
    assert "giveUp: giveUp)" in fresh and "stalled: true" in fresh
    paused = fresh.split("if slow, !trailerReplacement.isLost, isPaused, hasStartedPlaying", 1)[1].split("let next =", 1)[0]
    assert "return .kept" in paused and fresh.count("return .kept") == 1
    # A replacement that needs the local listener waits for it. The old load stays until it can be opened.
    assert "deferTrailerRetry(of: trailerRetry?.url ?? curURL ?? url," in retry and "trailerRetry: trailerRetry)" in retry
    assert retry.index("deferTrailerRetry(") < retry.index("IntoPlayer(")
    silent = player.split("func watchTrailerSound(", 1)[1].split("func deferTrailerRetry(", 1)[0]
    assert "trailerAudio(for: playing) != nil" in silent and "trailerSoundIsMissing(for:" in silent
    answered = silent.split("quietly: true", 1)[1]
    assert answered.index("guard !isPaused, mpv.trailerSoundIsMissing(for: event.loadToken)") < answered.index("trailerRecovery.take("), \
        "sound that came back while the lookup ran must not be interrupted"
    assert silent.count("YouTubeDirectResolver.playbackFailed(") == 1 and "stalled: true" in answered
    assert "giveUp: {" in answered.split("{ [weak mpv]", 1)[0] and answered.count("return .kept") == 1
    assert "quietly: true" in silent and "finishUnplayableTrailer" not in silent and "presentTerminalLoadFailure" not in silent
    assert player.count("audioSidecarURL : nil") == 0, "both legs of a trailer come from trailerAudio(for:)"
    started = player.split("func trailerStarted()", 1)[1].split("func recoverTrailer(", 1)[0]
    if player == tv:
        handoff = player.split("private func finishUnplayableTrailer()", 1)[1].split("@discardableResult", 1)[0]
        assert handoff.index("guard !openingYouTubeApp else { return }") < handoff.index("YouTubeAppOpener.openTrailer(")
        answer = handoff.split("YouTubeAppOpener.openTrailer(", 1)[1]
        assert answer.index("guard !leftPlayback, (coordinator.player?.activeLoadToken ?? load) == load else") < answer.index("leavePlayback()")
    assert "guard isTrailer else" in started and "trailerReplacement.prepare(" in started
    assert "keepTrailer()" not in started, "a running clock is not yet a picture"
    for event in ["func handleMidPlayFailure(", "func handleLoadFailure(", "func handleStartTimeout(", "func recoverFromStall("]:
        body = player.split(event, 1)[1].split("private func", 1)[0]
        assert "if isTrailer" in body and "recoverTrailer(at:" in body, event
    hard = player.split("func recoverFromStall(", 1)[1].split("recoverTrailer(at:", 1)[0]
    assert "watchPartyScenePhase == .active" in hard and "!isPaused" in hard and "!scrubbing" in hard
    assert "trailerVideoProgress.resumePosition" in hard
    assert "video == url ? audioSidecarURL : trailerReplacement.audio(for: video)" in player

WIRING

cat app/SourcesShared/YouTubeDirectResolver.swift app/Tests/TrailerRenditionTests.swift > "$dir/delivery.swift"
xcrun swiftc -swift-version 6 -parse-as-library "$dir/delivery.swift" -o "$dir/delivery"
"$dir/delivery"

xcrun swiftc -j 2 -swift-version 6 -warnings-as-errors -parse-as-library \
    app/SourcesShared/TrailerPlaybackPolicy.swift app/SourcesShared/VXTrailerProxy.swift \
    app/Tests/TrailerPlaybackPolicyTests.swift -o "$dir/fixture"
"$dir/fixture"

xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
    app/SourcesShared/DirectTrailerSource.swift app/Tests/DirectTrailerSourceTests.swift -o "$dir/pages"
"$dir/pages"

# Compile the production Objective-C range validator in the same translation unit.
cat app/Sources/Player/VXTrailerNetworkOwner.m > "$dir/check-window.m"
cat >> "$dir/check-window.m" <<'OBJC'

#include <assert.h>

int main(void) {
    @autoreleasepool {
        double attempts = (double)VXTrailerMaxWindowAttempts;
        assert(attempts * VXTrailerWindowTimeout +
               VXTrailerWindowRetryBaseDelay * attempts * (attempts - 1) / 2 < 30.0);
        // A query range can return 200 with no Content-Range. HTTP 206 must prove its offset.
        assert(VXTrailerWindowMatches(200, nil, @"video/mp4", 64, 64, 127, 200));
        assert(VXTrailerWindowMatches(200, nil, @"audio/mp4", 8, 192, 199, 200));
        assert(VXTrailerWindowMatches(206, @"bytes 64-127/200", nil, 64, 64, 127, 200));
        assert(VXTrailerWindowMatches(206, @"bytes 64-94/200", nil, 31, 64, 127, 200));
        assert(!VXTrailerWindowMatches(200, nil, @"text/html", 64, 64, 127, 200));
        assert(!VXTrailerWindowMatches(200, nil, nil, 200, 64, 127, 200));
        assert(!VXTrailerWindowMatches(200, nil, nil, 63, 64, 127, 200));
        assert(!VXTrailerWindowMatches(206, nil, nil, 64, 64, 127, 200));
        assert(!VXTrailerWindowMatches(206, @"bytes 0-63/200", nil, 64, 64, 127, 200));
        assert(!VXTrailerWindowMatches(206, @"bytes 64-127/300", nil, 64, 64, 127, 200));
        assert(!VXTrailerWindowMatches(206, @"bytes 64-127/200", nil, 63, 64, 127, 200));
        assert(!VXTrailerWindowMatches(403, nil, nil, 64, 64, 127, 200));
        assert(!VXTrailerWindowMatches(200, nil, nil, 0, 64, 127, 200));
    }
}
OBJC
xcrun clang -fobjc-arc -fblocks -Werror -Iapp/Sources/Player \
    "$dir/check-window.m" -framework Foundation -framework Network -o "$dir/check-window"
"$dir/check-window"
echo "Trailer window validation, retries and Apple playback wiring passed"

# Keep the embed page private in the app and execute its actual JavaScript offline.
cat app/SourcesiOS/YouTubeEmbedView.swift app/Tests/TrailerEmbedStartTests.swift > "$dir/embed.swift"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  app/SourcesShared/WebEmbeddingSafety.swift "$dir/embed.swift" -o "$dir/embed"
"$dir/embed"
