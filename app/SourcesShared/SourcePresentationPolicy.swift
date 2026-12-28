import Foundation

/// Preserve add-on-authored line breaks, emoji and labels. Parsed labels are an explicit compact mode.
enum SourcePresentationPolicy {
    static func label(name: String?, description: String?) -> String {
        func firstLine(_ value: String?) -> String {
            (value ?? "").split(whereSeparator: \.isNewline).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        }
        let title = firstLine(name)
        if !title.isEmpty { return title }
        let detail = firstLine(description)
        return detail.isEmpty ? "Source" : detail
    }

    static func text(name: String?, description: String?, filename: String?) -> [String] {
        let authored = [name, description].compactMap { value -> String? in
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        if !authored.isEmpty { return authored }
        guard let filename, !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [filename]
    }

    // Keep the descriptive lines separate from the route. Drop whole lines
    // containing links, account details or unbounded machine identifiers.
    private static let privateLine = try! NSRegularExpression(pattern:
        #"(?i)[@?=\\]|(?:^|\s)/(?=\S)|[a-z0-9.)_-]/[\w%/]|(?:magnet|data|file|https?|ftp):|\b(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session)(?=\b|[_0-9])|token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credential|sessionid|[a-z0-9_-]{28,}|(?:[a-f0-9]{2}[:-]){4}|[\x00-\x08\x0B-\x1F\x7F\x{202a}-\x{202e}\x{2066}-\x{2069}]"#)

    private static let privateHeading = try! NSRegularExpression(pattern:
        #"(?i)(?:^|[^\p{L}])(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session|(?:auth|access|refresh|api)?[-_ ]?token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credentials?|session[-_ ]?id)\s*[:=]?\s*$"#)

    static func playerText(name: String?, description: String?, filename: String?) -> [String] {
        playerLines(text(name: name, description: description, filename: filename), display: { $0 })
    }

    /// Examine the raw and displayed forms together, including headings spanning fields.
    /// Dropping an encoded heading first would let its following value through the second check.
    static func playerLines(_ values: [String], display: (String) -> String) -> [String] {
        func privacy(_ line: String) -> (excluded: Bool, heading: Bool) {
            let range = NSRange(line.startIndex..., in: line)
            let excluded = privateLine.firstMatch(in: line, range: range) != nil
            let heading = (excluded && (line.hasSuffix(":") || line.hasSuffix("="))) ||
                privateHeading.firstMatch(in: line, range: range) != nil
            return (excluded || heading || line.utf8.count > 1024, heading)
        }
        var lines = [String]()
        var skipValue = false
        for value in values {
            guard value.utf8.count <= 16_384 else { continue }
            for part in value.split(whereSeparator: \.isNewline) {
                let raw = part.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty else { continue }
                let original = privacy(raw)
                let hidden = skipValue || original.excluded
                for piece in display(raw).split(whereSeparator: \.isNewline) {
                    let line = piece.trimmingCharacters(in: .whitespaces)
                    guard !line.isEmpty else { continue }
                    let rendered = line == raw ? original : privacy(line)
                    let withheld = skipValue
                    skipValue = rendered.heading
                    guard !hidden, !withheld, !rendered.excluded, !lines.contains(line) else { continue }
                    lines.append(line)
                    if lines.count == 16 { return lines }
                }
                skipValue = skipValue || original.heading
            }
        }
        return lines
    }

    /// A presentation checkmark, never a resolver. Check the complete result set
    /// before the in-player cap, and never infer a provider from a shared URL.
    static func playerSelection<Row: Equatable>(
        groups: [(id: String, rows: [Row])], stream: Row?, url: URL?,
        eligible: (String) -> Bool, direct: (Row) -> URL?
    ) -> (id: String, row: Row)? {
        guard stream != nil || url != nil else { return nil }
        var selected: (id: String, row: Row)?
        for group in groups where eligible(group.id) {
            for row in group.rows {
                guard stream.map({ $0 == row }) ?? (direct(row) == url) else { continue }
                guard selected == nil else { return nil }
                selected = (group.id, row)
            }
        }
        return selected
    }

    static func mobileHeroHeight(width: CGFloat, viewport: CGFloat) -> CGFloat {
        guard viewport.isFinite, width.isFinite, viewport > 0, width > 0 else { return 420 }
        // Phone portrait takes the cinematic band requested by the viewer; tablet/landscape keeps
        // room for the source controls. The entire page scrolls, so Dynamic Type never clips actions.
        let phonePortrait = width < 600 && viewport > width
        return max(360, viewport * (phonePortrait ? 0.78 : 0.60))
    }

    /// The primary action crosses the artwork/canvas seam on phones. This is layout padding, not
    /// an offset, so its full hit area and the controls below stay in the scrolling document.
    static func mobileHeroActionOverlap(width: CGFloat, viewport: CGFloat) -> CGFloat {
        guard width.isFinite, viewport.isFinite, width > 0, viewport > width, width < 600 else { return 0 }
        return 26
    }
}
