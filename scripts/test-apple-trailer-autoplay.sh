#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/trailer-autoplay.XXXXXX)
trap 'rm -rf "$dir"' EXIT

# Exercise the production TMDB decoder and trailer ID validator without network or a player.
python3 - "$dir/Inputs.swift" <<'SWIFT_INPUTS'
from pathlib import Path
import sys
tmdb = Path('app/SourcesShared/TMDBClient.swift').read_text()
trailer = Path('app/SourcesShared/TrailerRequest.swift').read_text()
def member(source, marker):
    start = source.index(marker)
    return source[start:source.index('\n    }', start) + 6]
text = 'import Foundation\nenum TMDBClient {\n'
text += member(tmdb, 'struct TitleVideo:') + '\n'
text += tmdb[tmdb.index('private static let videoKindRank:'):tmdb.index('    ]\n', tmdb.index('private static let videoKindRank:')) + 6]
text += member(tmdb, 'static func rankTitleVideos(') + '\n'
pick = 'struct TrailerPick { let key: String?; let matchedPreferred: Bool }'
assert pick in tmdb
text += pick + '\n' + member(tmdb, 'static func pickTrailerKey(') + '\n}\nenum TrailerRequest {\n'
text += member(trailer, 'static func videoID(') + '\n}\n'
Path(sys.argv[1]).write_text(text)
SWIFT_INPUTS
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Inputs.swift" \
    app/SourcesShared/TrailerAutoplay.swift app/Tests/TrailerAutoplayTests.swift -o "$dir/fixture"
"$dir/fixture"

python3 - <<'WIRING'
import re
from pathlib import Path
root = Path('app')
def source(path):
    return (root / path).read_text()
layer = source('SourcesShared/TrailerAutoplayView.swift')
settings = source('SourcesiOS/iOSSettingsView.swift') + source('SourcesTV/SettingsView.swift')
carrier = source('SourcesShared/VortxNativeHostPreferences.swift')
for field in ['trailerAutoplaySound', 'trailerAutoplayOrder', 'trailerAutoplayTeasersOnly']:
    key = 'stremiox.' + field
    assert key in layer and key in carrier and settings.count(key) >= 2, field
for path in ['SourcesiOS/FeaturedHeroView.swift', 'SourcesiOS/iOSDetailView.swift',
             'SourcesTV/HomeView.swift', 'SourcesTV/DetailView.swift']:
    assert 'TrailerAutoplayView(' in source(path), path
for part in ['.active', 'ambientShowing', 'onDisappear', 'onGeometryChange', 'Task.isCancelled',
             'TMDBClient.titleVideos(', 'limit: .max', 'resolved?.audioURL', 'stremiox.playerVolume']:
    assert part in layer, part
# A live change to player mute changes the keyed request, retires the audible
# instance and prevents a late metadata result from restoring its sidecar.
assert '@AppStorage("stremiox.playerMuted")' in layer
assert 'muted: playerMuted' in layer and '.id(request)' in layer
assert 'request.volume == nil ? nil : resolved?.audioURL' in layer
# A mounted but covered shell keeps receiving engine events. Retire only its preview.
assert r'@Environment(\.isEnabled)' in layer and r'@Environment(\.trailerAutoplayCovered)' in layer
assert 'guard appeared, onScreen, isEnabled, !covered' in layer
assert r'transformEnvironment(\.trailerAutoplayCovered)' in layer and '$0 = $0 || covered' in layer
mobile = source('SourcesiOS/iOSRootView.swift')
shell = mobile[mobile.index('private var shellPresentation:'):mobile.index('.overlay { CinemaQuickViewOverlay')]
for part in ['.trailerAutoplayCovered(', '!launchReady', '!shellVisible', 'controllerMenuOpen',
             'quickViewPresenter.presentation != nil', 'updates.prompt != nil', 'showSeedingNag', 'macSearchPresented']:
    assert part in shell, part
assert mobile.count('.trailerAutoplayCovered(!isActive || !path.isEmpty') == 3
tv = source('SourcesTV/RootTabView.swift')
shell = tv[tv.index('RootTabView(launchReady: shellVisible)'):tv.index('.fullScreenCover(item: shellCoverBinding')]
assert '.trailerAutoplayCovered(!shellVisible || presentedShellCover != nil || shellCoverDismissing)' in shell
assert re.search(r'\.trailerAutoplayCovered\(updates\.prompt != nil \|\| showSeedingNag( \|\| \w+)*\)', tv)
assert '.trailerAutoplayCovered(interestsPresentation != nil)' in source('SourcesTV/HomeView.swift')
for path in ['SourcesiOS/InHeroTrailerView.swift', 'SourcesTV/TVInHeroTrailerView.swift']:
    view = source(path)
    assert 'audioSidecar:' in view and 'previewAudio:' in view
    assert 'setMuted(true)' in view and 'setMuted(false)' in view
controller = source('Sources/Player/MPVMetalViewController.swift')
assert 'setCategory(.ambient' in controller and 'previewAudio' in controller
for path in ['SourcesiOS/InHeroTrailerView.swift', 'SourcesTV/TVInHeroTrailerView.swift']:
    assert '.overlay(scrim.trailerChrome())' in source(path), path
for path in ['SourcesiOS/FeaturedHeroView.swift', 'SourcesiOS/iOSDetailView.swift',
             'SourcesTV/HomeView.swift', 'SourcesTV/DetailView.swift']:
    assert '.trailerIdleScope(' in source(path), path
# Only Home and Discover fade. Title, episode, Library and category pages stay readable throughout.
fading = {path for folder in ['SourcesTV', 'SourcesiOS', 'SourcesShared'] for path in
          (str(p.relative_to('app')) for p in Path('app', folder).rglob('*.swift'))
          if 'fadesPage: true' in source(path) or 'fadesPage: fadesWhenIdle' in source(path)}
assert fading == {'SourcesTV/HomeView.swift', 'SourcesiOS/FeaturedHeroView.swift'}, fading
for path in ['SourcesiOS/iOSDetailView.swift', 'SourcesTV/DetailView.swift']:
    assert '.trailerChrome()' not in source(path), path
assert mobile.count('fadesWhenIdle: true') == 2
assert 'extraHeight: Self.homeHeroExtension,\n                         fadesWhenIdle: true)' in mobile
assert 'fadesWhenIdle: true)\n                        .trailerAutoplayCovered(!isActive || !path.isEmpty || showFilters' in mobile
assert 'fadesWhenIdle' not in source('SourcesiOS/iOSBrowseGridView.swift')
assert '.trailerChrome()' in source('SourcesTV/SharedUI.swift')
hero = source('SourcesiOS/FeaturedHeroView.swift')
assert '.trailerIdleScope(fadesPage: fadesWhenIdle, onPlaying: model.setAudiblePreview)' in hero
assert 'var fadesWhenIdle = false' in hero
assert 'content(hero)\n                    .trailerChrome()' not in hero
assert 'pagingArrows.trailerChrome()' not in hero
assert 'heroChrome.trailerChrome()' not in source('SourcesiOS/iOSDetailView.swift')
assert '.trailerChrome()\n            actionRow(hero)' in hero, 'resting keyboard focus stays readable'
assert '.trailerChrome()' not in layer, 'never fade the entire trailer layer'
chrome = source('SourcesShared/TrailerChrome.swift')
for part in ['TrailerBackdropPlayingKey.self', 'AmbientActivityProbe', 'UIFocusSystem.didUpdateNotification',
             'event.window === window', 'NSEvent.removeMonitor', 'return event', 'vortx.browseControllerActivity',
             'clock.wake()', 'Task.isCancelled', '.opacity(receded ? 0.55 : 1)',
             'TrailerBackdropMovingKey.self', 'let preview = moving', '!update.focusHeading.isEmpty',
             '.opacity(receded ? 0.02 : 1)']:
    assert part in chrome, part
assert 'allowSound: idle' in layer and r'@Environment(\.trailerIdle)' in layer
assert 'idle' not in layer[layer.index('private struct Request'):layer.index('private struct Preview')]
assert layer.count('allowSound: idle') == 2, 'all platforms wait for idle before unmuting'
assert 'active || audible || expanded || bufferingHold' in chrome, 'reserve the hero through the idle delay'
assert 'TrailerBackdropMovingKey.self, value: showClip && volume != nil' in source('SourcesiOS/InHeroTrailerView.swift')
assert '@AppStorage("stremiox.trailerAutoplaySound") private var sound = true' in layer
for path in ['SourcesTV/SettingsView.swift', 'SourcesiOS/iOSSettingsView.swift']:
    assert '@AppStorage("stremiox.trailerAutoplaySound") private var trailerAutoplaySound = true' in source(path)
    assert '@AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true' in source(path)
print('Apple autoplay settings, all four preview surfaces, visibility and audio routing verified')
WIRING

swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/ValueChangeObservation.swift app/SourcesShared/TrailerPlaybackPolicy.swift \
    app/SourcesShared/TrailerChrome.swift app/Tests/TrailerIdleTests.swift -o "$dir/idle"
"$dir/idle"
