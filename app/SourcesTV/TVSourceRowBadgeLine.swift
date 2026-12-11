import SwiftUI

/// The badge line of an Apple TV source row, in the fixed order: pin, PLAYED, quality, add-on, TORRENT,
/// CACHED, then range and audio pills and the quiet facts. Compact labels rows keep today's pills only (no
/// quality pill, no range or audio pills, no facts); their parsed line below already lists those.
struct TVSourceRowBadgeLine: View {
    let addon: String
    let facts: SourceRowFacts
    let isTorrent: Bool
    let pinned: Bool
    let lastPlayed: Bool
    let compact: Bool

    var body: some View {
        if compact {
            HStack(spacing: 8) { pills(withFacts: false) }
        } else {
            // Pills and facts share one line when they fit; otherwise the facts take their own line under
            // the pills, so a row grows only when its line is out of room. Pills never shrink.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    pills(withFacts: true)
                    factsTail
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { pills(withFacts: true) }
                    factsTail
                }
            }
        }
    }

    @ViewBuilder private func pills(withFacts: Bool) -> some View {
        if pinned {
            Image(systemName: "pin.fill").font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.Palette.accent)
        }
        // #134: the exact source this title/episode last played, so returning to the page shows which
        // file the viewer chose instead of the list looking reset to source 0.
        if lastPlayed { SourceRowBadge(text: "✓ PLAYED", style: .status) }
        if withFacts, let quality = facts.quality { SourceRowBadge(text: quality, style: .quality) }
        SourceRowBadge(text: addon.uppercased())
        if isTorrent { SourceRowBadge(text: "TORRENT") }
        // Cache chip: instant from the user's debrid account (coordinator-confirmed raw torrent) OR the
        // add-on already advertises the source as cached. Never on the viewer's own media server.
        if facts.showsCached { SourceRowBadge(text: "⚡ CACHED", style: .status) }
        if withFacts {
            ForEach(facts.pills, id: \.self) { pill in
                SourceRowBadge(text: pill, spoken: StreamRanking.spokenPill(pill))
            }
        }
    }

    @ViewBuilder private var factsTail: some View {
        if !facts.facts.isEmpty {
            SourceRowFactsLine(facts: facts).layoutPriority(-1)
        }
    }
}
