import Foundation

/// Presentation only. Keep the original track or file as the action's identity, never its label.
enum CaptionMenu {
    static func languageKey(_ raw: String) -> String {
        guard raw.utf8.count <= 35 else { return "und" }
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tag.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || (48...57).contains($0) }),
              let base = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first,
              (2...3).contains(base.count), base.allSatisfy(\.isLetter) else { return "und" }
        let code = AudioLanguagePolicy.canonical(tag)
        return code == "zxx" ? "und" : code
    }

    static func label(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 512,
              !value.contains(where: \.isNewline), !value.contains("%"), !value.contains("/") else { return nil }
        return SourcePresentationPolicy.playerText(name: value, description: nil, filename: nil).first
    }

    static func detail(_ detail: String, language: String, title: String? = nil, hearing: Bool = false) -> String {
        var fields = [String]()
        if let tag = TrackLanguage.resolve(language, title: title), tag.isVariant { fields.append(tag.code.uppercased()) }
        if hearing && !TrackHearingPreference.isMarked(title ?? "") { fields.append("SDH") }
        if !detail.isEmpty { fields.append(detail) }
        return fields.joined(separator: " · ")
    }

    static func secondaryTracks(_ tracks: [MPVTrack]) -> [MPVTrack] {
        let groups = Dictionary(grouping: tracks, by: \.id)
        return tracks.filter { $0.id >= 0 && $0.isSelectable && groups[$0.id]?.count == 1 }
    }

    static func secondTrackNotice(supportsTwo: Bool, aligned: Bool, tracks: [MPVTrack]) -> String? {
        if !supportsTwo {
            #if os(tvOS)
            return String(localized: "This Apple TV player shows one subtitle at a time. Choose another track to replace it.")
            #else
            return String(localized: "This player shows one subtitle at a time. Choose another track to replace it.")
            #endif
        }
        if aligned {
            return String(localized: "To add a second subtitle, first switch from the timed file to an embedded track.")
        }
        if tracks.count >= 2 && secondaryTracks(tracks).count < 2 {
            return String(localized: "A second subtitle needs two playable tracks with distinct IDs.")
        }
        return nil
    }

    /// Display the disposition carried by the backend without changing the action's identity.
    static func presentation(_ track: MPVTrack) -> MPVTrack {
        let name = label(track.title) ?? ""
        var fields = name.isEmpty ? [] : [name]
        if track.type == "audio", track.original, !TrackLanguage.isOriginal(name) {
            fields.append(String(localized: "Original audio"))
        }
        if track.type == "sub", track.hearingImpaired, !TrackHearingPreference.isMarked(name) { fields.append("SDH") }
        return MPVTrack(id: track.id, type: track.type, title: fields.joined(separator: " · "),
                 lang: TrackLanguage.resolve(track.lang, title: track.title)?.code ?? "und",
                 selected: track.selected, forced: track.forced, unavailableReason: track.unavailableReason,
                 isAddedSubtitle: track.isAddedSubtitle, hearingImpaired: track.hearingImpaired, original: track.original,
                 subtitleCodec: track.subtitleCodec)
    }

    static func sections(_ tracks: [MPVTrack], language: String) -> [(added: Bool, tracks: [MPVTrack])] {
        let matching = tracks.filter { $0.type == "sub" && languageKey($0.lang) == language }
        return [true, false].compactMap { added in
            let rows = matching.filter { $0.isAddedSubtitle == added }
            return rows.isEmpty ? nil : (added, rows)
        }
    }

    /// Compare full release names locally. A matching quality, group or episode alone is insufficient.
    struct Release {
        private let names: [[String]]

        init(filename: String?, name: String?, description: String?) {
            let file = Self.tokens(CaptionMenu.label(filename))
            if !file.isEmpty {
                names = [file]
            } else {
                names = SourcePresentationPolicy.playerText(name: name, description: description, filename: nil)
                    .map { Self.tokens($0) }.filter { !$0.isEmpty }
            }
        }

        private static func tokens(_ raw: String?) -> [String] {
            guard let value = raw, value.utf8.count <= 512 else { return [] }
            var parts = value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            if let ext = parts.last,
               ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "webm", "srt", "vtt", "ass", "ssa", "sub"].contains(ext) {
                parts.removeLast()
            }
            return parts.count >= 2 ? parts : []
        }

        /// Stable partition before applying the panel limit. Missing metadata keeps the provider's order.
        func ordered<File>(_ files: [File], language: String, limit: Int = .max, releaseName: (File) -> String?)
            -> [(file: File, matched: Bool)] {
            guard limit > 0 else { return [] }
            guard !names.isEmpty else { return files.prefix(limit).map { ($0, false) } }
            var first: [(File, Bool)] = [], rest: [(File, Bool)] = []
            for file in files {
                let raw = releaseName(file)
                let parts = Self.tokens(raw)
                let match = names.contains { name in
                    guard parts.starts(with: name) else { return false }
                    return parts.dropFirst(name.count).allSatisfy {
                        ["sdh", "cc", "forced", "signs"].contains($0)
                            || (language != "und" && CaptionMenu.languageKey($0) == language)
                    }
                }
                // Filter only credible matches here. Every displayed label is checked separately.
                if match && CaptionMenu.label(raw) != nil {
                    first.append((file, true))
                    if first.count == limit { return first }
                } else if rest.count < limit {
                    rest.append((file, false))
                }
            }
            return first + rest.prefix(limit - first.count)
        }
    }
}
