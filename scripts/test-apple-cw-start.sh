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
assert "continueWatchingRequestID == nil" in tv.split("HomeHeroTrailerLayer(model: heroTrailer,", 1)[1].split(".trailerAutoplayCovered", 1)[0]
assert "continueWatchingRequestID != nil || player != nil" in other
assert "continueWatchingRequestID != nil || downloadPlayer != nil" in other
assert general.index("saved?.immediateResume(") < general.index("cache.refreshForContinueWatching(")
assert "list.admittedEarlyWatchOrigin(" in resolver and "list.playbackReceiptIsCurrent(" in resolver
assert 'Button("Choose Sources")' in progress and "fallback.isCurrent" in progress and "choose(fallback)" in progress
accepts = resolver.split("func acceptsRemembered(", 1)[1].split("\n    }\n", 1)[0]
assert "noFiltersActive" not in accepts and "titleMatchThreshold" not in accepts and "activeIsKids()" in accepts
assert "isAddonDisabledForActive(base: mount.base)" in accepts and "keepsPin(pin" in accepts
assert "needs watched release evidence" not in resolver and "watchedInstallation" in general
for player in ["app/SourcesTV/TVPlayerView.swift", "app/Sources/PlayerScreen.swift"]:
    refused = Path(player).read_text().split("private func refreshMountedSource(", 1)[1].split("presentTerminalLoadFailure()", 1)[0]
    assert "denied(reason), !savedLink" in refused and "currentPlaybackIsResume" in refused
    whole = Path(player).read_text()
    # A silent saved link keeps loading while its add-on is asked. Only a found replacement stops it.
    quiet = whole.split("private func replaceQuietSavedLink(", 1)[1].split("/// Reopen the same release", 1)[0]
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
