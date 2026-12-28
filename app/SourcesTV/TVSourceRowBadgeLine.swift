import SwiftUI

/// The badge line of an Apple TV source row, in the fixed order: pin, PLAYED, quality, add-on, TORRENT,
/// CACHED, the remembered usenet release, then range and audio pills and the quiet facts. Compact labels rows
/// keep today's pills only (no quality pill, no range or audio pills, no facts); their parsed line below
/// already lists those, and leads with the remembered release.
struct TVSourceRowBadgeLine: View {
    let addon: String
    let facts: SourceRowFacts
    let isTorrent: Bool
    let pinned: Bool
    let lastPlayed: Bool
    /// The usenet release this device remembers ("Unavailable", "Played fine"), or nil. The row passes nil
    /// on a compact row and where PLAYED already says it played.
    let release: String?
    let compact: Bool

    @Environment(\.sourceBadgePalette) private var palette
    @Environment(\.sourceBadgeLayout) private var layout

    var body: some View {
        if let palette {
            badges(palette)
        } else if layout != nil {
            badges(nil)
        } else if compact {
            HStack(spacing: 8) { pills(withFacts: false) }
        } else {
            // Pills and facts share one line when they fit; otherwise the facts take their own line under
            // the pills, so a row grows only when its line is out of room.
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

    private func badges(_ palette: SourceBadgeColours?) -> some View {
        return SourceBadgeLines(row: SourceBadgeRow(quality: facts.quality, addon: addon, torrent: isTorrent,
            cached: facts.showsCached, pills: facts.pills, facts: facts.facts,
            device: compact ? "appleTvCompact" : "appleTv", release: release, languageCodes: facts.languageCodes, layout: layout),
            palette: palette, pinned: pinned, lastPlayed: lastPlayed)
    }

    /// The pills in their fixed order. On a row with facts (a normal row) every pill keeps its whole width, so
    /// the facts move when the line is out of room, except the add-on name: it is the one pill of unbounded
    /// length, so it alone truncates when the pills by themselves are wider than the row, and the line never
    /// runs past the row and its focus ring. Compact rows take room as today.
    @ViewBuilder private func pills(withFacts: Bool) -> some View {
        if pinned {
            Image(systemName: "pin.fill").font(.system(size: 18, weight: .bold))
                .accessibilityLabel("Pinned source")
                .foregroundStyle(Theme.Palette.accent)
        }
        // #134: the exact source this title/episode last played, so returning to the page shows which
        // file the viewer chose instead of the list looking reset to source 0.
        if lastPlayed { SourceRowBadge(text: "✓ PLAYED", style: .status).modifier(fit(.whole, withFacts)) }
        if withFacts, let quality = facts.quality { SourceRowBadge(text: quality, style: .quality).fixedSize() }
        let label = addon.addonDisplayText
        SourceRowBadge(text: label.uppercased(), spoken: label).modifier(fit(.truncates, withFacts))
        if isTorrent { SourceRowBadge(text: "TORRENT").modifier(fit(.whole, withFacts)) }
        // Cache chip: instant from the user's debrid account (coordinator-confirmed raw torrent) OR the
        // add-on already advertises the source as cached. Never on the viewer's own media server.
        if facts.showsCached { SourceRowBadge(text: "⚡ CACHED", style: .status).modifier(fit(.whole, withFacts)) }
        // A usenet release this device remembers: missing on every provider (listed last) or played.
        if let release { SourceRowBadge(text: release.uppercased(), spoken: release).modifier(fit(.whole, withFacts)) }
        if withFacts {
            ForEach(facts.pills, id: \.self) { pill in
                SourceRowBadge(text: pill, spoken: StreamRanking.spokenPill(pill)).fixedSize()
            }
        }
    }

    @ViewBuilder private var factsTail: some View {
        if !facts.facts.isEmpty {
            SourceRowFactsLine(facts: facts).layoutPriority(-1)
        }
    }

    /// The pill rule on a row with facts; a compact row keeps today's layout.
    private func fit(_ rule: PillFit.Rule, _ withFacts: Bool) -> PillFit {
        PillFit(rule: withFacts ? rule : .asToday)
    }
}

/// How one Apple TV pill takes room on its badge line.
private struct PillFit: ViewModifier {
    enum Rule { case whole, truncates, asToday }
    let rule: Rule

    @ViewBuilder func body(content: Content) -> some View {
        switch rule {
        case .whole: content.fixedSize()
        case .truncates: content.lineLimit(1)
        case .asToday: content
        }
    }
}
