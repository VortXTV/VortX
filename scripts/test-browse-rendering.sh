#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="${BROWSE_TEST_DIR:-app/build/browse-rendering}"
mkdir -p "$dir"
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/HeroArtworkQualityPolicy.swift app/SourcesShared/PosterImageLoader.swift \
    app/SourcesShared/BrowseRendering.swift app/Tests/BrowseRenderingTests.swift -o "$dir/rendering"
"$dir/rendering"
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/BrowseRendering.swift app/SourcesShared/TrailerPresentation.swift \
    app/Tests/TrailerPresentationTests.swift -o "$dir/presentation"
"$dir/presentation"
python3 - <<'PY'
from pathlib import Path
read = lambda name: Path("app",name+".swift").read_text()
backup = read("SourcesShared/SettingsBackup").split("static let deviceLocalKeys: Set<String> = [")[1].split("]")[0]
missing = []
def check(source, *tokens):
    text = read(source)
    for token in tokens:
        if token not in text:
            missing.append(source + " missing " + token)
for key in ["lightweight", "ambient", "trailerDelay", "trailerFraming", "trailerFocal"]:
    if "vortx.effects."+key not in backup: missing.append("device-only " + key)
for path in ["SourcesTV/VortXTVApp", "SourcesiOS/VortXiOSApp"]:
    check(path, ".modifier(BrowseAppearanceRoot())")
for path in ["SourcesTV/SettingsView", "SourcesiOS/iOSSettingsView"]:
    check(path, "Lightweight browsing", "Ambient effects", "Trailer delay", "Preview framing", "Focal point")
for path in ["SourcesTV/TVInHeroTrailerView", "SourcesiOS/InHeroTrailerView"]:
    check(path, ".trailerViewport(presentation)", "player.activeLoadToken == displayedLoad",
          "coordinator.playUrl == url", "presentation.soundAllowed", "TrailerExpandKey.self", "presentation.close()")
for path in ["SourcesTV/HomeView", "SourcesTV/DetailView", "SourcesiOS/FeaturedHeroView", "SourcesiOS/iOSDetailView"]:
    check(path, ".trailerExpandControl(", ".trailerIdleScope(")
for path in ["SourcesTV/SharedUI", "SourcesiOS/iOSRootView"]:
    check(path, "readyForArtwork()", "rendering.posterPixels", "rendering.landscapePixels")
check("SourcesShared/TrailerAutoplayView", "stillOwnsCurrentContext", "PosterTrailerSession.permitted",
      "beforeRequest(homeTV: false)", "guard appeared, onScreen, isEnabled, !covered")
check("SourcesTV/HomeView", "liveFocus", "beforeRequest(homeTV: true)", "liveFocus.onChange", "trailer.showsSeed", "trailer.dialogIsOpen",
      "UIFocusSystem.didUpdateNotification", "model.focusMoved()", "focus.withhold(", "model.noteReveal(")
check("SourcesTV/SharedUI", "homeTrailerFocus", "privateArtwork", "trailerFocus?.leave")
# Private, title-only and unreported cards hold the seat without a title and never reach a source lookup.
card = read("SourcesTV/SharedUI").split("private struct WithheldTrailerSeat: View {")[-1].split("\n}\n")[0]
if "seat.enter(nil)" not in card or "SourceFocus" in card or "onFocus" in card: missing.append("withheld card seat")
check("SourcesTV/SharedUI", "if trailerTitle == nil, let trailerFocus { WithheldTrailerSeat(seat: trailerFocus) }")
# These Home rows draw their own cards, so the row reports them.
home = read("SourcesTV/HomeView")
for row in ["TraktNextEpisodeHomeRow(offers: renderedNextEpisodes)", "LiveStationShelf(source: .home",
            "homeSection(section, watchHistory: watchHistory)"]:
    if ".withholdsHomeTrailer()" not in "\n".join(home.split(row)[1].split("\n")[:5]): missing.append("withheld row " + row)
if missing: raise SystemExit("\n".join(missing))
print("Apple presentation, account guards, local preferences and four hero surfaces connected")
PY
{
    echo 'import SwiftUI'
    sed -n '/^@MainActor final class ProfileStore:/,/^struct PosterTrailer:/{ /^struct PosterTrailer:/!p; }' app/Tests/PosterTrailerSessionTests.swift
    sed -n '/^@MainActor enum TMDBClient {/,/^}$/p' app/Tests/PosterTrailerTests.swift
    sed -n '/^struct PosterTrailer:/,/^    @MainActor func resolve(/{ /@MainActor func resolve(/!p; }' app/SourcesShared/PosterTrailer.swift
    echo '}'
    echo '@MainActor enum PosterTrailerSession {'
    sed -n '/^    static func permitted(/,/^    func cancel(card:/{ /func cancel(card:/!p; }' app/SourcesShared/PosterTrailerMenu.swift
    echo '}'
    sed -n '/^@MainActor final class HomeHeroTrailerModel:/,/^}$/p' app/SourcesTV/HomeView.swift
} > "$dir/PreviewClock.swift"
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/{BrowseRendering,ProfileAddonPreferences,TrailerAutoplay}.swift "$dir/PreviewClock.swift" \
    app/Tests/{BusyTaskPool,TVPreviewFocusTests}.swift -o "$dir/preview-clock"
"$dir/preview-clock"
