// The browse shell stays quiet while a fullscreen player covers it.
//
//   scripts/test-mac-shell-quiet.sh
//
// macOS keeps the whole browse shell mounted at opacity 0 under the root player overlay (iOS keeps it under the
// cover), so any shell invalidation during playback lays out the hidden window on the main thread. This runner
// proves, against the REAL DetailEpisodeRenderPolicy.swift, that the episode cards' shared facts are resolved
// once per render and that the covered episode section compares equal (so SwiftUI skips it), then checks the
// production sources for the wiring: the episode list resolves those facts once and freezes under a cover, the
// hero's Ken Burns pan rests and its trailer gate logs once per decision change, Home's playback-time refresh
// handlers hold with one catch-up on close, and macOS player/chrome glass is non-interactive.
//
// `runner <root>` runs the behavior cases plus the source contracts on <root>. `runner --contracts <root>`
// runs only the source contracts, which the script uses to prove the base commit RED.

import Foundation
import SwiftUI

private struct ContractFailure: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ContractFailure(description: "FAIL: \(message)") }
    print("ok: \(message)")
}

/// Text from the first `start` marker up to (not including) the next `end` marker after it.
private func region(_ source: String, from start: String, to end: String) throws -> String {
    guard let lower = source.range(of: start) else {
        throw ContractFailure(description: "FAIL: missing region start: \(start)")
    }
    guard let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else {
        throw ContractFailure(description: "FAIL: missing region end after \(start): \(end)")
    }
    return String(source[lower.lowerBound..<upper.lowerBound])
}

private func occurrences(of needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

// MARK: - Behavior: the real policy types

@MainActor
private func behaviorCases() throws {
    // Facts are resolved once, however many cards read them.
    var upNextResolutions = 0
    var orderResolutions = 0
    let ids = (1...40).map { "tt0000001:1:\($0)" }
    let facts = EpisodeCardRenderFacts<String>(
        upNextEpisodeID: { upNextResolutions += 1; return "tt0000001:1:7" },
        seriesOrder: { orderResolutions += 1; return ids })
    let marked = ids.filter { facts.isUpNext($0) }
    _ = ids.map { _ in facts.seriesOrder.count }
    try require(upNextResolutions == 1 && orderResolutions == 1,
                "40 cards read the up-next and series order resolved once per render")
    try require(marked == ["tt0000001:1:7"], "exactly the play-target card carries the Up next chip")

    let none = EpisodeCardRenderFacts<String>(upNextEpisodeID: { nil }, seriesOrder: { [] })
    try require(!ids.contains(where: none.isUpNext), "no play target marks no card")

    // The covered section compares equal only while both values are suspended.
    let covered = PlaybackCoveredFreeze(isSuspended: true) { Text("episodes") }
    let coveredAgain = PlaybackCoveredFreeze(isSuspended: true) { Text("episodes, newer data") }
    let open = PlaybackCoveredFreeze(isSuspended: false) { Text("episodes") }
    let openAgain = PlaybackCoveredFreeze(isSuspended: false) { Text("episodes") }
    try require(covered == coveredAgain, "a covered episode section skips re-rendering on new data")
    try require(covered != open && open != covered, "covering and uncovering each render the section once")
    try require(open != openAgain, "an uncovered section re-renders exactly as before")
    // The detail page applies it through `.equatable()`; this must type-check with the isolated conformance.
    let frozen: EquatableView<PlaybackCoveredFreeze<Text>> = covered.equatable()
    try require(frozen.content == coveredAgain, "the wrapper is usable as an EquatableView")
}

// MARK: - Source contracts

private func detailContracts(_ detail: String) throws {
    try require(occurrences(of: "PlaybackCoveredFreeze(isSuspended: episodeSectionSuspended) {", in: detail) == 2,
                "both detail layouts wrap the episode section in the playback freeze")
    for layout in ["private func macDetailBody(", "if LiveTypes.contains(type) {"] {
        let body = try region(detail, from: layout, to: "whereToWatchSection")
        try require(body.contains("PlaybackCoveredFreeze(isSuspended: episodeSectionSuspended) {")
                    && body.contains("episodeList(viewportWidth: geo.size.width, pageProxy: proxy)")
                    && body.contains(".equatable()"),
                    "the \(layout) episode section is frozen through .equatable()")
    }
    let suspended = try region(detail, from: "private var episodeSectionSuspended: Bool {", to: "}")
    try require(suspended.contains("playbackGate.playerActive") && suspended.contains("presentation != nil"),
                "any fullscreen player or this page's cover suspends the episode section")

    let list = try region(detail, from: "@ViewBuilder private func episodeList(", to: "/// The per-card actions disc")
    try require(occurrences(of: "EpisodeCardRenderFacts(", in: list) == 1
                && list.contains("upNextEpisodeID: { upNextEpisodeID }")
                && list.contains("seriesOrder: { sortedEpisodes(videos) }"),
                "the episode list resolves the shared card facts once per render")
    try require(list.contains("facts: cardFacts)"), "grid and rail cards receive the per-render facts")

    // Apart from its declaration, the property is read only by the once-per-render facts.
    let otherReads = detail
        .replacingOccurrences(of: "private var upNextEpisodeID: String? {", with: "")
        .replacingOccurrences(of: "EpisodeCardRenderFacts(upNextEpisodeID: { upNextEpisodeID },", with: "")
    try require(!otherReads.contains("upNextEpisodeID"), "no card reads upNextEpisodeID itself")

    let label = try region(detail, from: "private func episodeRowLabel(", to: "/// The episode the page's Play target")
    try require(label.contains("isUpNext: facts.isUpNext(v.id)") && !label.contains("upNextEpisodeID"),
                "the card label marks Up next from the shared facts")
    let navigation = try region(detail, from: "@ViewBuilder private func episodeRowNavigation(",
                                to: "@ViewBuilder private func episodeActions(")
    try require(navigation.contains("seasonEpisodes: facts.seriesOrder") && !navigation.contains("sortedEpisodes("),
                "each card's source page reuses the series order instead of re-sorting the series")
}

private func heroViewContracts(_ view: String) throws {
    try require(view.contains(".task(id: heroTrailerGateKey) { logHeroTrailerGate() }")
                && !view.contains(".task(id: model.hero?.id) { logHeroTrailerGate() }"),
                "the hero trailer gate line is keyed on the gate decision")
    let key = try region(view, from: "private var heroTrailerGateKey: String {", to: "}\n")
    try require(key.contains("model.hero?.id") && key.contains("heroTrailerBlockReason"),
                "playback_active logs once per state change, not once per featured title")
    try require(view.contains("reduceMotion: reduceMotion || playbackGate.playerActive,"),
                "the Ken Burns pan rests under a fullscreen player and resumes on close")
}

private func homeContracts(_ root: String) throws {
    let home = try region(root, from: "struct iOSHomeView: View {", to: "struct HomeRailEditorView: View {")
    try require(home.contains("@ObservedObject private var playbackGate = FullscreenPlaybackGate.shared"),
                "Home observes the fullscreen playback gate")
    let guardLine = "\n            guard !playbackGate.playerActive else { return }"
    for handler in [
        ".onReceive(core.$boardRows.dropFirst()) { _ in",
        ".onReceive(core.metaDetailsPublisher.dropFirst()) { _ in",
        ".onReceive(core.$continueWatching.dropFirst()) { items in",
        ".onValueChange(of: homeHistoryKey) { _ in",
        ".onValueChange(of: core.lastAcceptedHistoryReceipt?.revision) { _ in",
        ".onReceive(profiles.$watch) { watch in",
        ".onReceive(NotificationCenter.default.publisher(for: SIMKLContinueWatchingShadow.changedNote)\n            .receive(on: DispatchQueue.main)) { _ in",
        ".onReceive(NotificationCenter.default.publisher(for: TraktHomeNextEpisodeProducer.changedNote)) { _ in",
        ".onReceive(NotificationCenter.default.publisher(for: TraktPlaybackShadow.changedNote)) { _ in",
        ".onValueChange(of: core.library?.catalog.count ?? 0) { _ in",
        ".onReceive(core.$library.dropFirst()) { _ in",
    ] {
        try require(home.contains(handler + guardLine), "Home holds \(handler) while a player covers it")
    }
    try require(home.contains(".onValueChange(of: playbackGate.playerActive) { active in\n            if !active { catchUpAfterPlayback() }"),
                "Home catches up once when the player closes")
    let catchUp = try region(home, from: "private func catchUpAfterPlayback() {", to: "\n    }\n")
    for step in ["refreshOverlayHistoryProjection()", "refreshContinueWatchingPresentation()",
                 "if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }",
                 "refreshTopPicks()", "refreshReleaseCalendar()"] {
        try require(catchUp.contains(step), "the close catch-up runs \(step)")
    }
}

private func glassContracts(player: String, glass: String, theme: String) throws {
    let surface = try region(player, from: "private struct PlayerControlSurfaceModifier<", to: "\n}\n")
    try require(surface.contains("VortXGlass.liquidGlass(Color.clear, in: shape, interactive: isEnabled, tint: tint)")
                    && surface.contains("else if onGlass ||")
                    && surface.contains("shape.fill(tint)") && surface.contains("VortXGlass.playerControlTint")
                    && surface.contains(".shadow(color: .black.opacity(isEnabled ? 0.22 : 0.08), radius: 4, y: 2)")
                    && !surface.contains(".glassEffect(") && !surface.contains(".interactive()"),
                "macOS player controls route through the shared glass, with a light shadow and no local tracking")
    let system = try region(glass, from: "static func liquidGlass<", to: "\n    }\n")
    let macSystem = try region(system, from: "#else", to: "#endif")
    try require(system.contains("#if os(iOS)")
                    && macSystem.contains("let material: Glass = .clear")
                    && !macSystem.contains(".interactive()")
                    && system.contains(".glassEffect(material, in: shape)")
                    && system.contains(".overlay { shape.fill(tint ?? fill()) }")
                    && glass.contains("Theme.Palette.accent.opacity(min(normalTint, max(0, alpha)))"),
                "the shared macOS glass uses a clear non-interactive material under the profile tint")
    try require(!glass.contains("static func blurLayer"), "the tier gate is the only route to the system glass")
    let chrome = try region(theme, from: "struct GlassChromeModifier<", to: "\n}\n")
    try require(chrome.contains("VortXGlass.liquidGlass(content.vortxGlassInk(), in: shape, interactive: interactive)")
                    && chrome.contains(".shadow(color: .black.opacity(0.22), radius: 4, y: 2)")
                    && !chrome.contains(".glassEffect(") && !chrome.contains(".interactive()"),
                "macOS chrome shares the non-interactive tinted glass and light shadow")
}

private func sourceContracts(root: URL) throws {
    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    try detailContracts(read("app/SourcesiOS/iOSDetailView.swift"))
    try heroViewContracts(read("app/SourcesiOS/FeaturedHeroView.swift"))
    try homeContracts(read("app/SourcesiOS/iOSRootView.swift"))
    try glassContracts(player: read("app/Sources/PlayerScreen.swift"),
                       glass: read("app/SourcesShared/GlassStyle.swift"),
                       theme: read("app/SourcesShared/Theme.swift"))
}

@main
@MainActor
private enum MacShellQuietContractTests {
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let contractsOnly = arguments.first == "--contracts"
        if contractsOnly { arguments.removeFirst() }
        guard let rootPath = arguments.first else {
            print("usage: runner [--contracts] <checkout-root>")
            exit(2)
        }
        do {
            if !contractsOnly { try behaviorCases() }
            try sourceContracts(root: URL(fileURLWithPath: rootPath))
            print("ok: the browse shell stays quiet under a fullscreen player")
        } catch {
            print(error)
            exit(1)
        }
    }
}
