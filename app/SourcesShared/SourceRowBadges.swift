import SwiftUI

/// How a source row pill reads. One definition for the Apple TV, iPhone, iPad and Mac rows.
enum SourceRowBadgeStyle: Sendable {
    /// Add-on name, TORRENT, range and audio. Player cards and TV use the brighter ink.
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
    @Environment(\.isPlayerSourceCard) private var playerCard
    #endif

    var body: some View {
        styled.accessibilityLabel(Text(verbatim: spoken ?? text))
    }

    @ViewBuilder private var styled: some View {
        switch style {
        case .neutral:
            #if os(tvOS)
            let ink = Theme.Palette.textPrimary
            #else
            let ink = playerCard ? Theme.Palette.textPrimary : Theme.Palette.textSecondary
            #endif
            label.foregroundStyle(ink)
                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
        case .status:
            label.foregroundStyle(Theme.Palette.textPrimary)
                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
        case .quality:
            label.foregroundStyle(Theme.Palette.textPrimary)
                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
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
            .foregroundStyle(Theme.Palette.textPrimary)
            #else
            .font(Theme.Typography.label.weight(.semibold).monospacedDigit())
            .foregroundStyle(Theme.Palette.textSecondary)
            #endif
            .lineLimit(1)
            .accessibilityLabel(Text(verbatim: StreamRanking.spokenFacts(facts)))
    }
}

private struct SourceBadgePaletteKey: EnvironmentKey {
    static let defaultValue: SourceBadgeColours? = nil
}

private struct SourceBadgeLayoutKey: EnvironmentKey {
    static let defaultValue: SourceBadgeLayout? = nil
}

private struct PlayerSourceCardKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SourceBadgeHighlightedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var sourceBadgeLayout: SourceBadgeLayout? {
        get { self[SourceBadgeLayoutKey.self] }
        set { self[SourceBadgeLayoutKey.self] = newValue }
    }
    var isPlayerSourceCard: Bool {
        get { self[PlayerSourceCardKey.self] }
        set { self[PlayerSourceCardKey.self] = newValue }
    }
    var sourceBadgeHighlighted: Bool {
        get { self[SourceBadgeHighlightedKey.self] }
        set { self[SourceBadgeHighlightedKey.self] = newValue }
    }
    var sourceBadgePalette: SourceBadgeColours? {
        get { self[SourceBadgePaletteKey.self] }
        set { self[SourceBadgePaletteKey.self] = newValue }
    }
}

extension SourceBadgeColours {
    static func colour(_ hex: String) -> Color {
        let c = rgb(hex)
        return Color(.sRGB, red: c[0], green: c[1], blue: c[2])
    }
}

/// A locked Classic row keeps its single opacity layer. In the other
/// styles dim only the lock and description so the plates keep their contrast.
struct SourceBadgeOpacity: ViewModifier {
    let enabled: Bool
    var detail = false
    @Environment(\.sourceBadgePalette) private var palette

    func body(content: Content) -> some View {
        #if os(tvOS)
        content.opacity(!enabled && detail == (palette != nil) ? 0.88 : 1)
        #else
        content.opacity(!enabled && detail == (palette != nil) ? 0.55 : 1)
        #endif
    }
}

private struct SourceBadgeShape: Shape {
    let drawing: SourceBadgeBook.Drawing
    let path: SourceBadgePath

    func path(in rect: CGRect) -> Path {
        var result = Path()
        for segment in path.segments {
            let v = segment.values
            func point(_ index: Int) -> CGPoint { CGPoint(x: v[index], y: v[index + 1]) }
            switch segment.command {
            case "M": result.move(to: point(0))
            case "L": result.addLine(to: point(0))
            case "H": result.addLine(to: CGPoint(x: v[0], y: result.currentPoint?.y ?? 0))
            case "V": result.addLine(to: CGPoint(x: result.currentPoint?.x ?? 0, y: v[0]))
            case "Q": result.addQuadCurve(to: point(2), control: point(0))
            case "C": result.addCurve(to: point(4), control1: point(0), control2: point(2))
            case "Z": result.closeSubpath()
            default: break
            }
        }
        if path.paint == "stroke" {
            result = result.strokedPath(StrokeStyle(lineWidth: path.strokeWidth ?? 1,
                lineCap: path.lineCap == "round" ? .round : .butt, lineJoin: path.lineJoin == "round" ? .round : .miter))
        }
        return result.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / drawing.viewBox[0], y: rect.height / drawing.viewBox[1]))
    }
}

private struct SourceWarningStripes: Shape {
    let font: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let unit = font * sqrt(2)
        for y in stride(from: CGFloat(0), to: rect.height + rect.width, by: unit * 0.44) {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y - rect.width))
            path.addLine(to: CGPoint(x: rect.width, y: y - rect.width + unit * 0.2))
            path.addLine(to: CGPoint(x: 0, y: y + unit * 0.2))
            path.closeSubpath()
        }
        return path
    }
}

struct SourceBadgePlate: View {
    let badge: SourceBadge
    let palette: SourceBadgeColours
    @Environment(\.displayScale) private var scale
    @Environment(\.isFocused) private var focused
    @Environment(\.sourceBadgeHighlighted) private var highlighted
    @Environment(\.isPlayerSourceCard) private var playerCard
    #if os(tvOS)
    private let bh: CGFloat = 30, bf: CGFloat = 15
    #else
    private let bh: CGFloat = 21, bf: CGFloat = 11
    #endif

    private var look: SourceBadgeColours.Look { palette.look(badge.spec.category, highlighted: focused || highlighted) }
    private var ink: Color { SourceBadgeColours.colour(look.ink) }
    private var edge: Color { SourceBadgeColours.colour(look.edge) }
    private var cached: Bool { badge.spec.category == "cached" }
    private var warning: Bool { badge.spec.category == "warning" }

    var body: some View {
        Group {
            #if os(iOS)
            if let short = badge.spec.shortGlyph {
                ViewThatFits(in: .horizontal) {
                    plate(badge.spec.glyph).fixedSize()
                    plate(short)
                }
            } else {
                plate(badge.spec.glyph)
            }
            #else
            plate(badge.spec.glyph)
            #endif
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: badge.spoken))
    }

    private func plate(_ glyph: SourceBadgeBook.Glyph) -> some View {
        let shape = RoundedRectangle(cornerRadius: bh * 0.2)
        return HStack(spacing: bf * 0.36) {
            ForEach(glyph.parts.indices, id: \.self) { index in
                part(glyph.parts[index])
            }
            if let channels = badge.channel {
                HStack(spacing: 0) {
                    Rectangle().frame(width: 1 / scale, height: bf * 0.966)
                    run("channels", channels).padding(.leading, bf * 0.386)
                }
            }
        }
        .foregroundStyle(ink)
        .lineLimit(1)
        .padding(.leading, bf * (warning ? 1.05 : 0.62))
        .padding(.trailing, bf * 0.62)
        .frame(height: bh)
        #if os(tvOS)
        // Paint the plate against which this ink was validated, including the cached accent mix.
        .background(SourceBadgeColours.colour(look.plate))
        #else
        // The player card has a different tint from the detail surface used to compute cached ink.
        .background(cached && !playerCard ? edge.opacity(look.opacity) : SourceBadgeColours.colour(look.plate))
        #endif
        .overlay(alignment: .leading) {
            if warning { SourceWarningStripes(font: bf).fill(edge).frame(width: bf * 0.48).clipped() }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(edge, lineWidth: cached ? SourceRowBadge.qualityEdgeWidth : 1))
    }

    @ViewBuilder private func part(_ part: SourceBadgeBook.Part) -> some View {
        if let name = part.shape, let drawing = SourceBadgeBook.shared.shapes[name] {
            ZStack {
                ForEach(drawing.paths.indices, id: \.self) { index in
                    SourceBadgeShape(drawing: drawing, path: drawing.paths[index]).fill(ink)
                }
            }
            .frame(width: bf * (name == "doubleD" ? 1.52 : 1.18), height: bf * (name == "doubleD" ? 1.02 : 1.18))
        } else if let group = part.group {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                ForEach(group.indices, id: \.self) { index in
                    if let name = group[index].run, let text = group[index].text { run(name, text) }
                }
            }
        } else if let name = part.run, let text = part.text {
            run(name, badge.fill(text))
        }
    }

    @ViewBuilder private func run(_ name: String, _ value: String) -> some View {
        if let style = SourceBadgeBook.shared.runStyles[name] {
            let weights: [Int: Font.Weight] = [400: .regular, 500: .medium, 600: .semibold, 700: .bold, 800: .heavy, 900: .black]
            let font = Font.system(size: bf * style.size, weight: weights[style.weight] ?? .medium).monospacedDigit()
            let text = Text(verbatim: value).font(style.italic ? font.italic() : font)
                .tracking(bf * style.tracking).baselineOffset(bf * style.rise)
            Group {
                if name == "numberBox" {
                    text.foregroundStyle(SourceBadgeColours.colour(look.plate))
                        .padding(.top, bf * 0.154).padding(.bottom, bf * 0.134).padding(.horizontal, bf * 0.25)
                        .background(ink, in: RoundedRectangle(cornerRadius: bf * 0.192))
                } else {
                    text
                }
            }
            .padding(.leading, bf * style.leading)
            .padding(.trailing, bf * style.trailing)
        }
    }
}

/// A custom row already presents the admitted facts. Do not print them a second
/// time below it in a different order, or suppress a remembered release with them.
struct SourceBadgeStandardDetail: ViewModifier {
    var duplicate = true
    var release: String?
    @Environment(\.sourceBadgeLayout) private var layout

    @ViewBuilder func body(content: Content) -> some View {
        if layout == nil || !duplicate { content }
        else if let release { SourceRowBadge(text: release.uppercased(), spoken: release) }
    }
}

struct SourceBadgeItem: View {
    let badge: SourceBadge
    let palette: SourceBadgeColours?

    var body: some View {
        if let palette {
            SourceBadgePlate(badge: badge, palette: palette)
        } else if badge.spec.category == "cached" {
            SourceRowBadge(text: "⚡ CACHED", style: .status, spoken: badge.spoken)
        } else {
            SourceRowBadge(text: badge.label, style: badge.spec.category == "quality" ? .quality : .neutral, spoken: badge.spoken)
        }
    }
}

struct SourceBadgeLines: View {
    let row: SourceBadgeRow
    let palette: SourceBadgeColours?
    let pinned: Bool
    var lastPlayed = false

    var body: some View {
        #if os(tvOS)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { head; pieces(row.tail, facts: true) }.fixedSize()
            wrapped
        }
        #else
        wrapped
        #endif
    }

    private var wrapped: some View {
        FlowLayout(spacing: 8, constrainOversizedItems: true) {
            head
            pieces(row.tail, facts: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var head: some View {
        if pinned {
            Image(systemName: "pin.fill")
                #if os(tvOS)
                .font(.system(size: 18, weight: .bold))
                #else
                .font(.system(size: 13, weight: .bold))
                #endif
                .foregroundStyle(Theme.Palette.accent)
                .accessibilityLabel("Pinned source")
        }
        if lastPlayed { SourceRowBadge(text: "✓ PLAYED", style: .status) }
        pieces(row.head, facts: false)
    }

    private func pieces(_ pieces: [SourceBadgeRow.Piece], facts: Bool) -> some View {
        ForEach(pieces.indices, id: \.self) { index in
            switch pieces[index] {
            case .badge(let badge): SourceBadgeItem(badge: badge, palette: palette)
            case .addon(let name):
                let label = name.addonDisplayText
                SourceRowBadge(text: label.uppercased(), spoken: label).lineLimit(1)
            case .release(let release): SourceRowBadge(text: release.uppercased(), spoken: release)
            case .torrent: SourceRowBadge(text: "TORRENT")
            case .keep(let text):
                if facts { Text(verbatim: text).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary) }
                else { SourceRowBadge(text: text, spoken: StreamRanking.spokenPill(text)) }
            }
        }
    }
}
