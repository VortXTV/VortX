#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/title-actions.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$PWD/$dir"
# Feed the real JSON decoders into the title actions with the offline resource test host.
python3 - "$dir/Models.swift" <<'PY'
import sys
from pathlib import Path
source = Path('app/SourcesShared/CoreModels.swift').read_text()
with Path(sys.argv[1]).open('w') as out:
    print('import Foundation', file=out)
    for marker in ['enum LiveTypes {', 'struct CoreMetaItem:', 'struct CoreMetaBehaviorHints:', 'struct CoreLink:',
                   'struct PlayerLoadToken:', 'struct PlayerLoadProvenanceState:', 'struct CoreVideo:', 'extension Array where Element == CoreVideo {',
                   'extension ISO8601DateFormatter {', 'enum EpisodePlaybackIdentity {', 'struct CoreStream:',
                   'struct CoreStreamBehaviorHints:', 'struct CoreProxyHeaders:', 'extension CoreStream {']:
        assert source.count(marker) == 1, marker
        start = source.index(marker)
        print(source[start:source.index('\n}', start)+2], file=out)
    source = Path('app/SourcesShared/AppleCWSeasonRolloverPolicy.swift').read_text()
    for marker in ['struct AppleCWSeriesEpisode:', 'struct AppleCWSeriesInventory:', 'enum AppleCWSeriesRefreshResult:',
                   'enum AppleCWSeriesTerminalDecision:', 'enum AppleCWSeriesTerminalPolicy {']:
        assert source.count(marker) == 1, marker
        start = source.index(marker)
        print(source[start:source.index('\n}', start)+2], file=out)
PY
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Models.swift" \
    app/SourcesShared/{TrailerRequest,UsenetStreamValidation,VortXLink}.swift \
    app/Tests/{ProviderResourceHostStubs,AppleTitleActionTests}.swift -o "$dir/fixture"
"$dir/fixture"
python3 - <<'PY'
import re
from pathlib import Path
phone = Path('app/SourcesiOS/iOSDetailView.swift').read_text()
tv = Path('app/SourcesTV/DetailView.swift').read_text()
host = Path('app/SourcesTV/RootTabView.swift').read_text()
def block(source, marker):
    start = source.index(marker)
    return source[start:source.index('\n    }', start)]
for detail in [phone, tv]:
    share = block(detail, 'private var titleShareURL:')
    assert 'VortXLink.titleShareURL(type: m.type, id: m.id)' in share
    assert all(x not in share for x in ['Pasteboard', 'm.name', 'UserDefaults', 'library', 'URL(string:'])
for marker in ['private var heroChrome:', 'private var shareChip:']:
    part = block(phone, marker)
    assert 'if let url = titleShareURL' in part and part.count('ShareLink(item: url)') == 1
    assert 'Pasteboard' not in part and 'ShareLink(item: m.name)' not in part
assert tv.count('TVTitleShareChip(url: titleShareURL)') == 2
assert 'link: url.absoluteString' in tv and 'onClose: { sharing = false }' in tv
manualPlayer = Path('app/SourcesShared/PosterTrailerMenu.swift').read_text()
assert phone.count("launch.player { presentation = nil }") == 2
assert 'recordMeta: nil, isTrailer: true, audioSidecarURL: audio' in manualPlayer.split('private struct ManualTrailerPlayer:')[1].split('#endif')[0]
assert 'onTrailerFailure: canSwitch ?' in manualPlayer and 'onPreview: canSwitch ?' in manualPlayer
assert 'sameVideo: playback.lookup != nil' in manualPlayer
assert 'videoID: yt, sameVideo: true' in block(phone, '@MainActor static func resolveManualTrailer(')
failure = block(Path('app/Sources/PlayerScreen.swift').read_text(), 'private func presentTerminalLoadFailure()')
assert failure.index('let trailerPosition = isTrailer ? retryResumeTarget() : 0') < failure.index('TerminalLoadFailurePolicy.presentTerminal(')
fallback = failure.split('publish: {', 1)[1].split('withAnimation { loadFailed', 1)[0]
assert 'hasStartedPlaying' not in fallback and 'currentTime <' not in fallback
assert 'FullscreenPlaybackGate.shared.ownsOnlyPlayer(playbackGateToken)' in fallback
assert 'playbackMutationTarget.stillOwnsCurrentContext(core: core)' in fallback
assert 'onTrailerFailure(trailerPosition) { return }' in fallback
assert 'var meta: PlaybackMeta? = nil' in host and 'isTrailer: req.isTrailer' in host
assert 'TrailerRequest.from(meta: m, explicit: true)' in block(phone, 'private func playTrailer(')
assert 'startTrailerAction(m, external: false)' in block(tv, 'private func trailerChip(')
assert 'startTrailerAction(m, external: true)' in block(tv, 'private func trailerChip(')
assert 'TVDetailLayer { admittedDetail }' in tv
assert re.search(r'\.onDisappear\s*\{[^{}]*\n\s*retireTrailerAction\(\)', block(tv, 'private var admittedDetail: some View {'))
assert 'LiveStationPrivacy.permitsTrailer(m)' in block(tv, 'private func heroTrailerTarget(')
assert 'LiveStationPrivacy.permitsTrailer(m)' in block(tv, 'private func hasFullTrailer(')
assert 'LiveStationPrivacy.permitsTrailer(m)' in block(phone, 'private var hasTrailer:')
retire = block(tv, 'private func retireTrailerAction()')
assert 'trailerActionID = UUID()' in retire and 'trailerActionTask?.cancel()' in retire and 'trailerActionTask = nil' in retire
assert 'guard !opened, ownsTrailerAction(action)' in block(tv, 'private func openTrailerInYouTubeApp(')
for text in [block(tv, 'private func playFullTrailerInApp('), block(phone, 'private func playTrailer(')]:
    assert 'await AddonURLGuard.validate(direct, access: .publicNetwork)' in text
assert phone.count('.contextMenu { alternateTrailerAction }') == 2
assert 'PlaybackRequest(url: direct, title: title, isTrailer: true' in block(tv, 'private func playFullTrailerInApp(')
assert 'TrailerRequest.from(meta: m)' in block(tv, 'private func heroTrailerTarget(')
assert 'TrailerRequest.from(meta: m)' in block(phone, 'private var detailNativeTrailerURL:')
manual = block(phone, 'static func resolveManualTrailer(')
assert manual.index('DirectTrailerSource.shared.clip(') < manual.index('YouTubeDirectResolver.resolve(') < manual.index('TrailerLaunch.checked(')
assert 'source: .player(clip.picture, audio: clip.sound)' in manual
assert 'guard current(), let result' in manual
assert 'page: alternate ? nil :' in block(phone, 'private func playTrailer(')
extra = block(phone, 'private func playExtra(')
assert 'resolveManualTrailer(title: label, videoID: video.key, current: isCurrent)' in extra
sections = phone.split('struct iOSEpisodeStreams: View {')
assert len(sections) == 2
for section, cancel in zip(sections, ('cancelPendingQuickWatch', 'cancelPendingAutoPick')):
    row = block(section, 'private func playTrailerStream(')
    assert 'resolveTrailerLaunch(for: stream, title: name, current: isCurrent)' in row
    assert 'manualTrailerTask = task' in row and 'if manualTrailerTask == task { manualTrailerTask = nil }' in row
    assert 'manualTrailerTask?.cancel()' in block(section, 'private func ' + cancel + '(')
    assert 'await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }' in row
    assert 'ProgressView("Loading trailer…")' in section
    assert 'generation == quickWatchRouteGeneration' in row and 'owner.stillOwnsCurrentContext' in row
    assert 'stationRevision == LiveStationPrivacy.shared.revision' in row and 'isCurrent() else { return }' in row
assert 'episodeTargetIsCurrent(' in row
hero = Path('app/SourcesiOS/FeaturedHeroView.swift').read_text()
for screen in [phone, hero]:
    assert 'argument: String(localized: "Trailer unavailable")' in block(screen, 'private func showTrailerNotice(')
button = block(hero, 'private func playHeroTrailer(')
assert 'iOSDetailView.resolveManualTrailer(' in button and 'model.hero?.id == hero.id' in button
assert '.onDisappear { cancelTrailerLookup() }' in hero and '.onValueChange(of: model.hero?.id)' in hero
assert 'trailerTask?.cancel()' in block(hero, 'private func cancelTrailerLookup(')
assert '.onValueChange(of: trailerCovered)' in hero and '!trailerCovered' in button
assert 'model.beginTrailerLookup(' in button and 'model.endTrailerLookup(' in button
assert 'hasSamePresentation' not in extra and 'hasSamePresentation' not in block(phone, 'private func playTrailer(')
assert 'expectedID == metaRequestID' in extra and 'showTrailerNotice()' in extra
print('Apple title controls use only public links and separate manual trailer playback')
# Exercise the real asynchronous chooser and its end check with the same offline
# provider doubles as the poster action. Leave the SwiftUI presentation out.
menu = manualPlayer
launch = menu[menu.index("struct ManualTrailerLaunch:"):menu.index("    @MainActor static var canPresent:")]
launch += menu[menu.index("    @MainActor static func checked("):menu.index("    @MainActor @ViewBuilder func player(")]
chooser = block(phone, "    @MainActor static func resolveManualTrailer(")
import os
(Path(os.environ["TMPDIR"]) / "Manual.swift").write_text(
    "import Foundation\n" + launch + "}\n"
    + "enum DetailTrailer { typealias TrailerLaunch = ManualTrailerLaunch\n"
    + chooser + "\n    }\n}\n")
PY
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Models.swift" \
    app/SourcesShared/{TrailerRequest,UsenetStreamValidation,PosterTrailer,TrailerAutoplay}.swift \
    "$dir/Manual.swift" app/Tests/{ProviderResourceHostStubs,PosterTrailerTests}.swift -o "$dir/poster"
"$dir/poster"

python3 - <<'PY'
import re
from pathlib import Path
app = Path("app")
menu = (app / "SourcesShared/PosterTrailerMenu.swift").read_text()
assert ".trailerAutoplayCovered(session.pending != nil)" in menu, "a manual lookup must hold back the preview"
for needle in ['Label("Play Trailer"', 'Button("Play Trailer", action: play)',
               'isTrailer: true', 'recordMeta: nil', 'presenter.requestGeneration',
               'presenter.request == nil', 'FullscreenPlaybackGate.shared', 'stillOwnsCurrentContext',
               '.activeIsKids()', 'needsPicker', 'pinChallenge', '.onDisappear', 'scenePhase',
               'isFeatureOn("trailers"', 'Trailer unavailable', 'activeDisabledAddons()']:
    assert needle in menu, needle
for file in ["SourcesTV/RootTabView.swift", "SourcesiOS/iOSRootView.swift"]:
    assert 'PosterTrailerHost(' in (app / file).read_text()
for file in ["SourcesTV/SharedUI.swift", "SourcesiOS/iOSRootView.swift"]:
    src = (app / file).read_text()
    assert 'posterTitleMenu(' in src
    for marker in ['case .continueWatching:', 'case .catalog:', 'case .library:', 'Remove from Continue Watching']:
        assert marker in src
for denied in ['loadMeta(', 'loadStreams(', 'DetailView(', 'SourceFocus.', 'directResume(', 'LastStreamStore']:
    assert denied not in menu
for file in ["HomeGenreView", "HomeBingeCatView", "HomeReleaseRail", "XperienceCollectionsBrowserView",
             "CurationCollectionsIntegration", "ReleaseCalendarModel"]:
    src = (app / "SourcesShared" / (file + ".swift")).read_text()
    assert ".posterTitleMenu(" in src and ".posterTrailerWhile" in src, file
phone = (app / "SourcesiOS/iOSRootView.swift").read_text()
tv = (app / "SourcesTV/HomeView.swift").read_text()
assert "restricted: accessibilityProvenance != nil || serverRow || fixtureCardPresentation != nil" in phone
assert "restricted: privateArtwork || serverTitleOnly" in (app / "SourcesTV/SharedUI.swift").read_text()
assert ".disablePosterTrailers(key != nil)" in tv
assert ".posterTrailerWhile" in (app / "SourcesTV/TVWatchlistView.swift").read_text()
assert ".posterTrailerWhile" in phone and ".posterTrailerWhile" in tv
assert "posterTrailerDisabled" in menu and ".onValueChange(of: active)" in menu
assert re.search(r"\.disablePosterTrailers\(updates\.prompt != nil \|\| showSeedingNag( \|\| \w+)*\)", (app / "SourcesTV/RootTabView.swift").read_text())
assert "macSearchFocused" in phone.split("private var posterTrailerShellVisible: Bool {")[1].split("\n    }")[0]
for guard in ["showSignIn", "showAccountRecovery", "showOpenLink", "showFilters"]:
    assert any(guard in line for line in phone.splitlines() if ".disablePosterTrailers(" in line), guard
assert ".disablePosterTrailers(interestsPresentation != nil || continueWatchingRequestID != nil)" in tv
print("Poster trailer actions and explicit full-player routing are wired on Apple")
PY
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/{ProfileAddonPreferences,FullscreenPlaybackGate,ValueChangeObservation,PosterTrailerMenu}.swift \
    app/SourcesiOS/TrailerPlayer.swift app/Tests/PosterTrailerSessionTests.swift -o "$dir/poster-session"
"$dir/poster-session"
