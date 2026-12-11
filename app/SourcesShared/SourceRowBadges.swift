import SwiftUI

/// How a source row pill reads. One definition for the Apple TV, iPhone, iPad and Mac rows.
enum SourceRowBadgeStyle: Sendable {
    /// Add-on name, TORRENT, range and audio: textSecondary on the badge glass, as raised chrome.
    case neutral
    /// PLAYED and CACHED: cream text on the accent tint, no edge. Cream clears 4.5:1 on that tint, where the
    /// accent text it replaces did not.
    case status
    /// The quality pill: the status pair plus a thin edge in the solid accent, so it reads first.
    case quality
}

/// One pill on a source row.
struct SourceRowBadge: View {
    let text: String
    var style: SourceRowBadgeStyle = .neutral
    /// What a screen reader says, when it differs from the text ("Dolby Vision" for "DV").
    var spoken: String? = nil

    #if os(tvOS)
    static let qualityEdgeWidth: CGFloat = 1.5
    #else
    static let qualityEdgeWidth: CGFloat = 1
    #endif

    var body: some View {
        styled.accessibilityLabel(Text(verbatim: spoken ?? text))
    }

    @ViewBuilder private var styled: some View {
        switch style {
        case .neutral:
            label.foregroundStyle(Theme.Palette.textSecondary)
                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat)
        case .status:
            label.foregroundStyle(Theme.Palette.textPrimary)
                .background(Theme.Palette.accent.opacity(0.22), in: Capsule())
        case .quality:
            label.foregroundStyle(Theme.Palette.textPrimary)
                .background(Theme.Palette.accent.opacity(0.22), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.Palette.accent, lineWidth: Self.qualityEdgeWidth))
        }
    }

    @ViewBuilder private var label: some View {
        #if os(tvOS)
        // The Apple TV badge line decides how each pill takes room (TVSourceRowBadgeLine): whole on a normal
        // row, the add-on name truncating, and today's layout on a compact row.
        Text(verbatim: text).font(Theme.Typography.eyebrow).tracking(1)
            .padding(.horizontal, 10).padding(.vertical, 4)
        #else
        // The flow places whole pills at natural width rather than compressing sibling labels into
        // vertical slivers. Only a single name wider than the entire row truncates on one line.
        Text(verbatim: text).font(Theme.Typography.eyebrow).tracking(1)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 4)
        #endif
    }
}

/// The quiet facts line of a source row: source class, codec, Direct, size, seeders and audio languages.
/// Apple TV draws it at the end of the badge line; the Mac draws it under the pills.
struct SourceRowFactsLine: View {
    let facts: SourceRowFacts

    var body: some View {
        Text(verbatim: facts.factsLine)
            #if os(tvOS)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            #else
            .font(Theme.Typography.label.weight(.semibold).monospacedDigit())
            .foregroundStyle(Theme.Palette.textSecondary)
            #endif
            .lineLimit(1)
            .accessibilityLabel(Text(verbatim: StreamRanking.spokenFacts(facts)))
    }
}
