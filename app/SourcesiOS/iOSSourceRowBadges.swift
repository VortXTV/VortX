import SwiftUI

/// The badge area of an iPhone, iPad or Mac source row: pin, quality, add-on, TORRENT, CACHED, the remembered
/// usenet release, then range and audio pills, all wrapping. The Mac adds the quiet facts line under the
/// pills on every row. iPhone and iPad show the same facts line only with Compact labels on.
struct iOSSourceRowBadges: View {
    let addon: String
    let stream: CoreStream
    let facts: SourceRowFacts
    let pinned: Bool
    /// The row dims itself when the source cannot play here (`iOSStreamLabel`), so the badges need no own state.
    let enabled: Bool
    /// The usenet release this device remembers ("Unavailable", "Played fine"), or nil.
    let release: String?
    let compactLabels: Bool

    @Environment(\.sourceBadgePalette) private var palette
    @Environment(\.sourceBadgeLayout) private var layout

    var body: some View {
        if let palette {
            badges(palette)
        } else if layout != nil {
            badges(nil)
        } else {
            classic
        }
    }

    private func badges(_ palette: SourceBadgeColours?) -> some View {
        #if os(macOS)
        let device = "mac"
        #else
        let device = compactLabels ? "iPhoneCompactLabels" : "iPhone"
        #endif
        return SourceBadgeLines(row: SourceBadgeRow(quality: facts.quality, addon: addon, torrent: stream.isTorrent,
            cached: facts.showsCached, pills: facts.pills, facts: facts.facts,
            device: device, release: release, languageCodes: facts.languageCodes, layout: layout), palette: palette, pinned: pinned)
    }

    private var classic: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Whole badges wrap on phones, so the add-on/cache facts are visible without a nested
            // horizontal gesture. Wide windows naturally retain one row; raw authored text stays below.
            FlowLayout(spacing: 8, constrainOversizedItems: true) {
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.Palette.accent)
                        .accessibilityLabel("Pinned source")
                }
                // No quality pill when the quality is unknown: absent quality stays absent.
                if let quality = facts.quality { SourceRowBadge(text: quality, style: .quality) }
                // Skip the add-on badge when it only repeats the resolution: some add-on configs are
                // literally named "1080p" / "4K", which rendered as a second quality pill next to the
                // one above (the reported double tag). Real add-on names still show.
                let label = addon.addonDisplayText
                if facts.quality?.uppercased() != label.uppercased() {
                    SourceRowBadge(text: label.uppercased(), spoken: label)
                }
                if stream.isTorrent { SourceRowBadge(text: "TORRENT") }
                // Cache chip: instant from the user's debrid account (coordinator-confirmed raw torrent)
                // OR the add-on already advertises the source as cached. Never on the viewer's own server.
                if facts.showsCached { SourceRowBadge(text: "⚡ CACHED", style: .status) }
                // A usenet release this device remembers: missing on every provider (listed last) or played.
                if let release { SourceRowBadge(text: release.uppercased(), spoken: release) }
                ForEach(facts.pills, id: \.self) { pill in
                    SourceRowBadge(text: pill, spoken: StreamRanking.spokenPill(pill))
                }
            }
            #if os(macOS)
            if !facts.facts.isEmpty { SourceRowFactsLine(facts: facts) }
            #else
            if compactLabels { compactLine }
            #endif
        }
    }

    /// Compact rows (#117): the facts line the Mac shows on every row (source class, codec, Direct, size,
    /// seeders on torrents, the advertised languages). The quality, range, audio and CACHED pills above already
    /// say the rest, so the line never repeats them. It reads the row's one parse and speaks in full words.
    @ViewBuilder private var compactLine: some View {
        if !facts.facts.isEmpty { SourceRowFactsLine(facts: facts) }
    }
}
