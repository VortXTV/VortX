import SwiftUI

/// Facts every episode card on a detail page shares, resolved ONCE per episode-list render and handed to each
/// card. Each card used to resolve them itself: the Up next chip re-ran the series' play-target policy (a full
/// sort plus watched-set rebuilds) and each card's navigation link re-sorted the whole series, so a Mac grid of
/// N visible cards did N full-series passes on every invalidation (a profiled main-thread hot path).
struct EpisodeCardRenderFacts<Video> {
    /// The episode the page's Play target points at (the card's Up next chip), or nil.
    let upNextEpisodeID: String?
    /// The whole series in playback order, handed to each card's source page.
    let seriesOrder: [Video]

    init(upNextEpisodeID resolveUpNext: () -> String?, seriesOrder resolveOrder: () -> [Video]) {
        upNextEpisodeID = resolveUpNext()
        seriesOrder = resolveOrder()
    }

    func isUpNext(_ episodeID: String) -> Bool { upNextEpisodeID == episodeID }
}

/// Holds a detail-page section still while a fullscreen player or trailer covers the page. The page stays
/// mounted behind the cover (macOS root overlay at opacity 0, iOS cover), so every engine bump re-ran the whole
/// episode section (header counts, season strip, focus target and every visible card) behind the video. Unlike
/// the source list, which collapses to a placeholder, this keeps the last rendered section in place, so the page
/// keeps its layout and scroll position; when the cover closes the section renders once with current data.
struct PlaybackCoveredFreeze<Content: View>: View {
    let isSuspended: Bool
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

extension PlaybackCoveredFreeze: @MainActor Equatable {
    /// Two suspended values compare equal, so `.equatable()` skips the section's body; anything else re-renders.
    static func == (lhs: PlaybackCoveredFreeze, rhs: PlaybackCoveredFreeze) -> Bool {
        lhs.isSuspended && rhs.isSuspended
    }
}
