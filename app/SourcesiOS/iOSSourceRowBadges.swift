import SwiftUI

/// The badge area of an iPhone, iPad or Mac source row: pin, quality, add-on, TORRENT, CACHED, the remembered
/// usenet release, then range and audio pills, all wrapping. The Mac adds the quiet facts line under the
/// pills on every row. iPhone and iPad keep today's parsed line, shown only with Compact labels on.
struct iOSSourceRowBadges: View {
    let addon: String
    let stream: CoreStream
    let facts: SourceRowFacts
    let pinned: Bool
    let enabled: Bool
    /// The usenet release this device remembers ("Unavailable", "Played fine"), or nil.
    let release: String?
    let compactLabels: Bool

    var body: some View {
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
                if facts.quality?.uppercased() != addon.uppercased() { SourceRowBadge(text: addon.uppercased()) }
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

    /// Compact rows (#117): parsed flavour tags + size, the clean line tvOS shows, minus the resolution (it
    /// is the quality pill above), so the row never reads as a doubled "4K · 4K · HDR". The plain "Cached"
    /// tag is dropped when the row already shows the CACHED pill. It reads the row's one parse.
    @ViewBuilder private var compactLine: some View {
        let flavors = facts.flavorTags.filter { !($0 == "Cached" && facts.showsCached) }
        let size = facts.size
        if !flavors.isEmpty || size != nil {
            HStack(spacing: 8) {
                if !flavors.isEmpty {
                    Text(flavors.joined(separator: " · "))
                        .font(Theme.Typography.label)
                        .foregroundStyle(enabled ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
                        .lineLimit(1)
                }
                if let size {
                    Text(size)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                }
            }
        }
    }
}
