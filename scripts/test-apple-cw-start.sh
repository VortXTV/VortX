#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${CW_START_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/cw-start.XXXXXX")"
trap 'rm -rf "$out"' EXIT
{
    echo 'import Foundation'
    echo 'enum EpisodePlaybackIdentity {'
    sed -n '/^    struct EpisodeNumbers:/,/^    }$/p; /^    enum DeliveryQuery /,/^    }$/p; /^    static func provenEpisodeNumbers(/,/^    }$/p; /^    static func isEpisodicContext(/,/^    }$/p' app/SourcesShared/CoreModels.swift
    echo '}'
    sed -n '/^struct DebridFile:/,/^    var isSample:/p; /^    var isSample:/,/^    }$/ { /^    var isSample:/!p; }' app/SourcesShared/DebridResolver.swift
    sed -n '/^    var isVideo:/,/^    }$/p' app/SourcesShared/DebridResolver.swift
    echo '}'
    sed -n '/^struct DebridEpisode:/,/^}$/p' app/SourcesShared/DebridResolver.swift
    echo 'enum DebridResolve {'
    sed -n '/^    private static func fileComponents(/,/^    }$/p; /^    static func episodeMatches(/,/^    }$/p' app/SourcesShared/DebridResolver.swift
    echo '}'
    echo 'enum WatchedRelease {'
    sed -n '/^    static func isSuccessor(/,/^    }$/p' app/SourcesShared/EpisodePreparationSelection.swift
    echo '}'
} > "$out/Identity.swift"
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -j 1 -module-cache-path "$root/cache" \
    "$out/Identity.swift" app/SourcesShared/{AppleCWSeasonRolloverPolicy,AppleCWStart}.swift \
    app/Tests/AppleCWStartTests.swift -o "$out/check"
"$out/check"
python3 - <<'ROUTING'
from pathlib import Path
tv = Path("app/SourcesTV/HomeView.swift").read_text()
other = Path("app/SourcesiOS/iOSRootView.swift").read_text()
page = Path("app/SourcesShared/ContinueWatchingSourcePage.swift").read_text()
resolver = Path("app/SourcesShared/AppleCWSourceResolver.swift").read_text()
progress = Path("app/SourcesShared/AppleCWProgress.swift").read_text()
prepared = tv.split("private func startPreparedUpNext(", 1)[1].split("private func currentProfileLock", 1)[0]
assert "resolveResume(item)" in prepared and "openDetails(item)" not in prepared
assert tv.count("afterAutomaticLookup: true") == 1 and other.count("afterAutomaticLookup: true") == 2
assert page.index("accept(core.metaDetails)") < page.index("request.afterAutomaticLookup") < page.index("core.loadMeta(")
assert "attempt == 0" in page and ".onReceive(core.metaDetailsPublisher)" in page
general = resolver.split("static func resolve(_ card:", 1)[1]
assert general.index("resolveInstalled(") < general.index("list.bind(")
assert general.index("async let earlyReply = refresh(early)") < general.index("await core.awaitCWPublication(")
assert "target.seconds != nil" in general and "early.provider == lookup.provider" in general
assert "selectionUpdates.observe(timeout: ContinuousClock.now.duration(to: deadline))" in general
# The list decides before the press ends. The remembered file and the proof of the watched add-on come first, then one shared choice.
assert "SourceListModel(settlementMaximumWait: AppleCWCard.listWait(left: ContinuousClock.now.duration(to: deadline)))" in general
assert general.index("saved?.resumeMatch(") < general.index("} else if let proof {") < general.index("await AppleCWSourceChoice.reading(chooser, offer)")
assert "list.best" not in general.split("await AppleCWSourceChoice.reading(", 1)[1], "only the shared choice decides about the list's winner"
# A proof that finds nothing is no end: it waits for its own add-on and then takes the same order as without it.
assert general.index("if waits, isExpected(proof) { continue }") < general.index("await AppleCWSourceChoice.reading(")
assert "let waits = partial && ContinuousClock.now < lastCall" in general and "isComplete: !partial, waits: waits" in general
# The list is read away from the screen, and whoever is watching is asked again afterwards.
choice = Path("app/SourcesShared/AppleCWSourceChoice.swift").read_text()
assert "nonisolated static func reading(" in choice and choice.count("@MainActor") == 1 \
    and "@MainActor\n    static func copy(of ended:" in choice, "only the copy of a dead link starts on the main actor"
assert general.split("await AppleCWSourceChoice.reading(", 1)[1].lstrip().split("\n", 3)[2].strip() \
    == "guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }"
# A file that does not open is left out, a few times at most, and never after the viewer's own stop.
skip = general.split("func goesOn(without row: CoreStream) -> Bool {", 1)[1].split("\n            }\n", 1)[0]
assert "stillCurrent(), owns(), admitted(), exactFrame(), refused.count < 4" in skip and "refused.insert(" in skip
assert general.count("if goesOn(without:") >= 2 and "if let selected, goesOn(without: selected) { continue }" in general
assert general.index("if selected == nil, partial { continue }") < general.index("guard let proposed = selected")
# The choice that was heard travels with the file, so an automatic start never changes the remembered language.
assert "remembered" in resolver.split("    struct Launch {", 1)[1].split("\n    }\n", 1)[0]
for launch in ["app/SourcesTV/HomeView.swift", "app/SourcesiOS/iOSRootView.swift"]:
    assert "preparedChoice: launch.successorChoice ?? launch.remembered" in Path(launch).read_text()
# No reply after the last one still ends the wait for a better language.
assert "let lastCall = deadline - .milliseconds(1_500)" in general and "defer { wake.cancel() }" in general
assert general.index("list.selectionUpdates.published()") < general.index("for await _ in list.selectionUpdates.observe(")
assert "continueWatchingRequestID == nil" in tv.split("HomeHeroTrailerLayer(model: heroTrailer,", 1)[1].split(".trailerAutoplayCovered", 1)[0]
assert "continueWatchingRequestID != nil || player != nil" in other
assert "continueWatchingRequestID != nil || downloadPlayer != nil" in other
assert general.index("saved?.immediateResume(") < general.index("cache.refreshForContinueWatching(")
assert "list.admittedEarlyWatchOrigin(" in resolver and "list.playbackReceiptIsCurrent(" in resolver
assert 'Button("Choose Sources")' in progress and "fallback.isCurrent" in progress and "choose(fallback)" in progress
accepts = resolver.split("func acceptsRemembered(", 1)[1].split("\n    }\n", 1)[0]
assert "noFiltersActive" not in accepts and "titleMatchThreshold" not in accepts and "activeIsKids()" in accepts
assert "isAddonDisabledForActive(base: mount.base)" in accepts and "keepsPin(pin" in accepts
assert resolver.index("return await resolveInstalled(lookup, supplied: supplied") < resolver.index("if let token, CWInstalledSource.isInstalled(")
installed = resolver.split("private static func resolveInstalled(", 1)[1].split("return Launch(", 1)[0]
assert installed.index("refreshForContinueWatching(") < installed.index("guard selected == nil, !unproven, continuing != nil else { break }") \
    < installed.index("guard let stream = selected"), "the watched release's cached files come before another one"
assert installed.count("choose(unproven ? continuing : nil)") == 2, "the add-on's own answer gets the same cache check"
assert "guard !checks.isEmpty else { return nil }" not in installed, "nothing to check is no reason to give up"
for launch in ["app/SourcesTV/HomeView.swift", "app/SourcesiOS/iOSRootView.swift"]:
    assert "preparedUnproven: launch.successorUnproven" in Path(launch).read_text()
assert "needs watched release evidence" not in resolver and "watchedInstallation" in general
# A stored choice without a group is no proof here. Counted as one it left a half watched episode without any source.
assert general.count("owner.watchedRelease(choice)") == 2
assert general.count("owner.watchedRelease(choice).flatMap { $0.release.isEmpty ? nil : $0 }") == 2
for player in ["app/SourcesTV/TVPlayerView.swift", "app/Sources/PlayerScreen.swift"]:
    whole = Path(player).read_text()
    # A dead or refused link asks for a fresh one and never ends playback by itself (test-dead-link-ladder.sh).
    renewal = whole.split("private func refreshMountedSource(", 1)[1].split("\n    }\n", 1)[0]
    assert renewal.count("presentTerminalLoadFailure()") == 1 and "leaveDeadLink(" in renewal, "only a player that refuses the fresh link ends here"
    # Up Next from Home is judged by the last episode only when its record is complete. Otherwise it plays.
    mounted = whole.split("if startedPreparedUpNext {", 1)[1].split("currentPlaybackIsResume = startedFromResume", 1)[0]
    assert "let proven = !initialPreparedUnproven" in mounted, "a file chosen without proof is not judged by it"
    assert ".watchedRelease(initialPreparedChoice) != nil" in mounted and "currentEpisodeIsInPlayerAdvance = proven" in mounted
    assert "if !proven, initialPreparedChoice?.audioLanguage == nil { incomingEpisodeChoice = nil }" in mounted
    admission = whole.split("private func admitIncomingEpisodeAudio(", 1)[1]
    assert admission.index("!decodedQualityGateApplies {") < admission.index("return true") < admission.index("presentTerminalLoadFailure()")
    assert "fresh == nil, !Task.isCancelled { directSourceRefresh.missed(load) }" in whole
    assert whole.index("trailerStarted()\n") < whole.index("directSourceRefresh.started()")
    # An older episode is renewed with its own saved proof, not that of the episode played last.
    lookup = whole.split("private func mountedSourceRequest(", 1)[1].split("return (installation, request)", 1)[0]
    assert "LastStreamStore.entry(for: meta.libraryId, videoID: meta.videoId," in lookup
    # A silent saved link keeps loading while its add-on is asked. Only a found replacement stops it.
    quiet = whole.split("private func replaceQuietSavedLink(", 1)[1].split("\n    }\n", 1)[0]
    assert quiet.index("await lookup.request.resolve(") < quiet.index("guard let fresh") < quiet.index("return refreshMountedSource(")
    assert "loadTimeout?.cancel()" not in quiet and "resumeRetryGeneration &+= 1" not in quiet and "presentTerminal" not in quiet
    timer = whole.split("AppleDirectSourceRefresh.savedLinkQuietLimit", 1)[1].split("handleStartTimeout()", 1)[0]
    assert "await replaceQuietSavedLink(since: edge) { return }" in timer and "capturedLoadToken == nil ||" in timer
    assert "seconds - (playbackDeadlineNow - armed)" in timer, "the ordinary limit still counts from the start"
    assert "startLoadTimeout(seconds: 30, savedLink: currentPlaybackIsResume" in whole
for host in [tv, other]:
    assert "1_500 : 300)" in host
for host, count in [(tv, 1), (other, 2)]:
    assert host.count("unavailableSource = fallback") == count
    assert host.count("unavailable: $unavailableSource, choose: { fallback in") == count
    for failure in host.split("afterAutomaticLookup: true")[1:]:
        branch = failure.split("unavailableSource = fallback", 1)[0]
        assert "path.append(fallback)" not in branch and "manualSource = fallback" not in branch
print("PASS stale prepared pick, immediate match, one automatic lookup with manual retry on both Apple hosts")
ROUTING
