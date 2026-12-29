import Foundation

// Source-level contract for the Apple source row badges: the pill order, which rows get the new pills and
// the facts line (Apple TV normal and compact rows, iPhone and iPad, Mac), how an Apple TV pill takes room,
// and the three pill styles. The production SwiftUI views stay the components under test; this pins the
// layout rules that a type check cannot see, without an app build or launch.
// Run from the repository root: swift app/Tests/SourceRowBadgeContractTests.swift [root]
// This source-only script also runs in Swift 5 mode; its assertion state stays local to one function.
private func runSourceRowBadgeContracts() throws {
    let root = CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath
    func source(_ path: String) throws -> String {
        try String(contentsOfFile: root + "/" + path, encoding: .utf8)
    }
    func section(_ text: String, from start: String, to end: String) -> String {
        let parts = text.components(separatedBy: start)
        precondition(parts.count == 2, "expected exactly one \(start)")
        return parts[1].components(separatedBy: end)[0]
    }
    /// True when every marker occurs, each after the one before it.
    func inOrder(_ text: String, _ markers: [String]) -> Bool {
        var rest = Substring(text)
        for marker in markers {
            guard let found = rest.range(of: marker) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
    /// The one source line that contains `marker`.
    func line(_ text: String, _ marker: String) -> String {
        let lines = text.components(separatedBy: "\n").filter { $0.contains(marker) }
        precondition(lines.count == 1, "expected exactly one line with \(marker)")
        return lines[0]
    }
    var checks = 0
    func expect(_ condition: Bool, _ label: String) {
        precondition(condition, label)
        checks += 1
    }

    // Apple TV row.
    let tv = try source("app/SourcesTV/TVSourceRowBadgeLine.swift")
    let tvBody = section(tv, from: "var body: some View {", to: "@ViewBuilder private func pills(")
    let tvCompact = section(tvBody, from: "if compact {", to: "} else {")
    let tvNormal = tvBody.components(separatedBy: "} else {").dropFirst().joined(separator: "} else {")
    let tvPills = section(tv, from: "@ViewBuilder private func pills(withFacts: Bool) -> some View {",
                          to: "@ViewBuilder private var factsTail")
    expect(inOrder(tvPills, ["pin.fill", "SourceRowBadge(text: \"✓ PLAYED\", style: .status)",
                             "SourceRowBadge(text: quality, style: .quality)", "SourceRowBadge(text: label.uppercased(), spoken: label)",
                             "SourceRowBadge(text: \"TORRENT\")", "SourceRowBadge(text: \"⚡ CACHED\", style: .status)",
                             "if let release { SourceRowBadge(text: release.uppercased(), spoken: release)",
                             "ForEach(facts.pills, id: \\.self)"]),
           "Apple TV pills keep the order pin, PLAYED, quality, add-on, TORRENT, CACHED, remembered release, then range and audio")
    expect(tvPills.contains("if withFacts, let quality = facts.quality {")
           && inOrder(tvPills, ["if withFacts {", "ForEach(facts.pills"])
           && tvPills.contains("if facts.showsCached {"),
           "the quality, range and audio pills are new on normal rows only; CACHED follows the parsed facts")
    expect(tvCompact.contains("HStack(spacing: 8) { pills(withFacts: false) }") && !tvCompact.contains("factsTail")
           && !tvCompact.contains("ViewThatFits"),
           "Apple TV Compact labels rows keep today's pills: no quality, range or audio pill and no facts")
    expect(inOrder(tvNormal, ["ViewThatFits(in: .horizontal) {", "HStack(spacing: 8) {", "pills(withFacts: true)",
                              "factsTail", "VStack(alignment: .leading, spacing: 6) {",
                              "HStack(spacing: 8) { pills(withFacts: true) }", "factsTail"]),
           "a normal row tries pills and facts on one line, then the facts on their own line")
    expect(tv.contains("SourceRowFactsLine(facts: facts).layoutPriority(-1)"),
           "the facts tail gives way first when the line is short")

    // How an Apple TV pill takes room: whole on a normal row, except the add-on name; as today on a compact row.
    expect(line(tvPills, "\"✓ PLAYED\"").contains(".modifier(fit(.whole, withFacts))")
           && line(tvPills, "\"TORRENT\"").contains(".modifier(fit(.whole, withFacts))")
           && line(tvPills, "\"⚡ CACHED\"").contains(".modifier(fit(.whole, withFacts))")
           && line(tvPills, "release.uppercased()").contains(".modifier(fit(.whole, withFacts))")
           && line(tvPills, "style: .quality)").contains(".fixedSize()")
           && line(tvPills, "spoken: StreamRanking.spokenPill(pill)").contains(".fixedSize()"),
           "status, quality, TORRENT, range and audio pills are never cut on a normal row")
    let addonPill = line(tvPills, "label.uppercased()")
    expect(addonPill.contains(".modifier(fit(.truncates, withFacts))") && !addonPill.contains("fixedSize"),
           "the add-on name alone truncates, so a long name never runs past the row and its focus ring")
    expect(tv.contains("PillFit(rule: withFacts ? rule : .asToday)")
           && tv.contains("case .whole: content.fixedSize()")
           && tv.contains("case .truncates: content.lineLimit(1)")
           && tv.contains("case .asToday: content"),
           "the fit rules apply on normal rows only; compact rows take room as today")
    let badges = try source("app/SourcesShared/SourceRowBadges.swift")
    let label = section(badges, from: "@ViewBuilder private var label: some View {", to: "/// The quiet facts line")
    let tvLabel = section(label, from: "#if os(tvOS)", to: "#else")
    expect(!tvLabel.contains("fixedSize") && !tvLabel.contains("lineLimit"),
           "on Apple TV the badge line, not the pill, decides how a pill takes room")

    // iPhone, iPad and Mac row.
    let phone = try source("app/SourcesiOS/iOSSourceRowBadges.swift")
    let flow = section(phone, from: "FlowLayout(spacing: 8, constrainOversizedItems: true) {", to: "#if os(macOS)")
    expect(inOrder(flow, ["pin.fill", "SourceRowBadge(text: quality, style: .quality)",
                          "SourceRowBadge(text: label.uppercased(), spoken: label)", "SourceRowBadge(text: \"TORRENT\")",
                          "SourceRowBadge(text: \"⚡ CACHED\", style: .status)",
                          "if let release { SourceRowBadge(text: release.uppercased(), spoken: release) }",
                          "ForEach(facts.pills, id: \\.self)"]),
           "iPhone, iPad and Mac pills keep the order pin, quality, add-on, TORRENT, CACHED, remembered release, then range and audio")
    expect(flow.contains("if let quality = facts.quality {") && flow.contains("if facts.showsCached {"),
           "no quality pill when the quality is unknown; CACHED follows the parsed facts")
    expect(phone.contains("""
            #if os(macOS)
            if !facts.facts.isEmpty { SourceRowFactsLine(facts: facts) }
            #else
            if compactLabels { compactLine }
            #endif
"""), "the Mac shows the facts line on every row (option A); iPhone and iPad keep the Compact labels line (option C)")
    let compact = section(phone, from: "@ViewBuilder private var compactLine: some View {", to: "\n}\n")
    expect(compact.contains("SourceRowFactsLine(facts: facts)") && !compact.contains("flavorTags"),
           "the iPhone and iPad Compact labels line is the facts line, so it never repeats the range and audio pills")

    // The three pill styles.
    let neutral = section(badges, from: "case .neutral:", to: "case .status:")
    let status = section(badges, from: "case .status:", to: "case .quality:")
    let quality = section(badges, from: "case .quality:", to: "@ViewBuilder private var label")
    let glass = try source("app/SourcesShared/GlassStyle.swift")
    let face = ".vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)"
    expect(glass.contains("static let normalTint = 0.10") && glass.contains("static let badgeFillAlpha = normalTint")
           && glass.contains("Theme.Palette.accent.opacity(min(normalTint, max(0, alpha)))")
           && [neutral, status, quality].allSatisfy { $0.contains(face) && !$0.contains(".background(") },
           "all three pills use a single flat profile glass badge at the standard ten percent tint")
    expect(neutral.contains("Theme.Palette.textPrimary") && !neutral.contains("strokeBorder"),
           "add-on, TORRENT, range and audio pills use light ink on the neutral glass pill")
    expect(badges.contains(".background(SourceBadgeColours.colour(look.plate))")
           && badges.contains("detail == (palette != nil) ? 0.88 : 1"),
           "custom badge ink keeps its validated plate and locked details stay readable")
    expect(status.contains("Theme.Palette.textPrimary")
           && !status.contains("strokeBorder"),
           "PLAYED and CACHED read cream on the accent tint, with no edge")
    expect(quality.contains("Theme.Palette.textPrimary")
           && quality.contains("strokeBorder(Theme.Palette.accent, lineWidth: Self.qualityEdgeWidth)"),
           "the quality pill adds a solid accent edge")
    expect(inOrder(badges, ["#if os(tvOS)", "static let qualityEdgeWidth: CGFloat = 1.5", "#else",
                            "static let qualityEdgeWidth: CGFloat = 1", "#endif"]),
           "the quality edge is 1.5 points on Apple TV and 1 point on iPhone, iPad and Mac")

    // The production rows place these views with the parsed facts.
    let detail = try source("app/SourcesTV/DetailView.swift")
    let tvRow = section(detail, from: "private func streamLabel(", to: "/// Torrents: ask the embedded server")
    expect(tvRow.contains("StreamRanking.rowFacts(stream, debridCached: debridCached, checkedSwarms: checkedSwarms)")
           && tvRow.contains("TVSourceRowBadgeLine(addon: addon, facts: facts, isTorrent: stream.isTorrent")
           && tvRow.contains("compact: compactLabels)"),
           "the Apple TV row draws its badge line from the parsed facts and the Compact labels setting")
    expect(tvRow.contains("let release = compactLabels || !showsRelease ? nil : StreamRanking.releaseLabel(stream)")
           && tvRow.contains("lastPlayed: lastPlayed, release: release, compact: compactLabels)")
           && tvRow.contains("StreamRanking.sourceRowDetail(stream, showsRelease: showsRelease)"),
           "the Apple TV row pills the remembered release on normal rows; a compact row's parsed line leads with it")
    let iosDetail = try source("app/SourcesiOS/iOSDetailView.swift")
    let iosRow = section(iosDetail, from: "struct iOSStreamLabel: View {", to: "private struct iOSLoadingRow")
    expect(iosRow.contains("StreamRanking.rowFacts(stream, debridCached: debridCached, checkedSwarms: checkedSwarms)")
           && iosRow.contains("iOSSourceRowBadges(addon: addon, stream: stream, facts: facts")
           && iosRow.contains("compactLabels: compactLabels)"),
           "the iPhone, iPad and Mac row draws its badges from the parsed facts and the Compact labels setting")
    expect(iosRow.contains("let release = StreamRanking.releaseLabel(stream)")
           && iosRow.contains("release: release, compactLabels: compactLabels)"),
           "the iPhone, iPad and Mac row pills the remembered release")
    let appleRows = [detail, iosDetail]
    let settings = [try source("app/SourcesTV/SettingsView.swift"), try source("app/SourcesiOS/iOSSettingsView.swift")]
    for view in appleRows + settings {
        let compact = view.components(separatedBy: .newlines).filter { $0.contains(#"@AppStorage("vortx.streams.compactLabels")"#) }
        expect(compact.count == 1 && compact[0].hasSuffix(" = false"),
               "the source list and Settings must agree on full add-on formatting unless the viewer opts into compact rows")
    }
    for row in [tvRow, iosRow] {
        expect(row.contains("stream.name?.addonDisplayParagraph")
               && row.contains("stream.description?.addonDisplayParagraph")
               && row.contains("Text(verbatim:"),
               "the normal badge strip keeps the original multi-line add-on text")
    }
    print("SourceRowBadgeContractTests: \(checks) checks passed")
}

try runSourceRowBadgeContracts()
