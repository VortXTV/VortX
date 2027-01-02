import Foundation

/// One canonical language identity for both pre-remux source selection and post-load track selection.
///
/// Region suffixes and Matroska's common ISO 639-2/B spellings collapse to the same base code. Foundation
/// resolves standard three-letter identities; explicit overrides retain legacy media codes. An unknown
/// three-letter tag stays distinct instead of being guessed from a potentially unrelated two-letter prefix.
enum AudioLanguagePolicy {
    static func canonical(_ raw: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init) ?? ""
        if base.count == 3 {
            if let mapped = alpha3To2[base] { return mapped }
            if let mapped = Locale(identifier: base).language.languageCode?.identifier.lowercased(),
               mapped.count == 2 {
                return mapped
            }
            return base
        }
        return String(base.prefix(2))
    }

    /// mpv resets these options at the end of the file. Preselecting the language
    /// avoids a demuxer refresh just as an unwarmed episode begins to play.
    static func mpvFileOptions(start: Double?, episodeAudio: String?) -> String? {
        var options: [String] = []
        if let start { options.append(String(format: "start=%.3f", start)) }
        if let raw = episodeAudio, (2...3).contains(raw.utf8.count),
           raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
           !["und", "mul", "zxx", "mis"].contains(raw.lowercased()) {
            options.append("alang=\(canonical(raw))")
        }
        return options.isEmpty ? nil : options.joined(separator: ",")
    }

    /// Explicit stable mappings for common metadata plus legacy OpenSubtitles aliases. Locale handles the
    /// remaining standard ISO 639 identities, including `gla` -> `gd` and `srd` -> `sc`.
    private static let alpha3To2: [String: String] = [
        "eng": "en", "spa": "es", "fra": "fr", "fre": "fr", "deu": "de", "ger": "de",
        "ita": "it", "por": "pt", "rus": "ru", "jpn": "ja", "kor": "ko", "zho": "zh",
        "chi": "zh", "ara": "ar", "hin": "hi", "nld": "nl", "dut": "nl", "swe": "sv",
        "nor": "no", "dan": "da", "fin": "fi", "pol": "pl", "tur": "tr", "tha": "th",
        "vie": "vi", "ind": "id", "heb": "he", "ell": "el", "gre": "el", "ces": "cs",
        "cze": "cs", "ron": "ro", "rum": "ro", "bul": "bg", "slk": "sk", "slo": "sk",
        "fas": "fa", "per": "fa", "est": "et", "lav": "lv", "lit": "lt", "isl": "is",
        "ice": "is", "mkd": "mk", "mac": "mk", "sqi": "sq", "alb": "sq", "hye": "hy",
        "arm": "hy", "kat": "ka", "geo": "ka", "eus": "eu", "baq": "eu", "cym": "cy",
        "wel": "cy", "msa": "ms", "may": "ms", "ben": "bn", "mal": "ml", "mar": "mr",
        "kan": "kn", "mya": "my", "bur": "my", "khm": "km", "lao": "lo", "kaz": "kk",
        "bos": "bs", "mlt": "mt", "gle": "ga", "fil": "tl", "tgl": "tl", "pob": "pt",
        "scc": "sr", "scr": "hr",
    ]
}

/// A media language keeps its script and region. Do not infer a country from a bare language,
/// a device locale, a file name or text elsewhere in the release.
struct TrackLanguage: Equatable, Sendable {
    let base: String
    let script: String?
    let region: String?
    var code: String { [base, script, region].compactMap { $0 }.joined(separator: "-") }
    var isVariant: Bool { script != nil || region != nil }

    init?(_ raw: String) {
        guard raw.utf8.count <= 35 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pieces = value.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "_" })
        func letters(_ part: Substring) -> Bool { part.utf8.allSatisfy { (97...122).contains($0) } }
        guard let first = pieces.first, (2...3).contains(first.count), letters(first),
              !["und", "unk", "mul", "mis", "zxx"].contains(first) else { return nil }
        var tail = pieces.dropFirst()
        var script: String?, region: String?
        if let part = tail.first, part.count == 4, letters(part) {
            script = String(part); tail = tail.dropFirst()
        }
        if let part = tail.first {
            guard tail.count == 1, (part.count == 2 && letters(part)) ||
                (part.count == 3 && part.utf8.allSatisfy { (48...57).contains($0) }) else { return nil }
            region = String(part)
        }
        if first == "pob" {
            guard region == nil || region == "br" else { return nil }
            region = "br"
        }
        self.base = AudioLanguagePolicy.canonical(String(first))
        self.script = script
        self.region = region
    }

    /// Only complete, conventional language labels can refine missing metadata. Never
    /// let a conflicting title overwrite a container tag, including its explicit script.
    static func resolve(_ raw: String, title: String?) -> Self? {
        let parsed = Self(raw)
        guard let title, !title.isEmpty, title.utf8.count <= 128,
              parsed != nil || ["", "und", "unk", "unknown"].contains(raw.lowercased()) else { return parsed }
        var label = title.lowercased().trimmingCharacters(in: .whitespaces)
        if let split = label.range(of: " | ") { label = String(label[..<split.lowerBound]) }
        for suffix in [" [sdh]", " [cc]", " (sdh)", " (cc)", " sdh", " cc", " (forced)", " (original)"] {
            if label.hasSuffix(suffix) { label.removeLast(suffix.count); break }
        }
        let match = labels[label].flatMap(Self.init) ?? (label.contains("-") || label.contains("_") ? Self(label) : nil)
        guard let match else { return parsed }
        guard let parsed else { return match }
        guard parsed.base == match.base, !parsed.isVariant else { return parsed }
        return match
    }

    private static let labels: [String: String] = [
        "portuguese (brazil)": "pt-br", "brazilian portuguese": "pt-br", "português (brasil)": "pt-br",
        "portuguese (portugal)": "pt-pt", "european portuguese": "pt-pt", "português (portugal)": "pt-pt",
        "spanish (latin america)": "es-419", "latin american spanish": "es-419", "español latino": "es-419",
        "spanish (spain)": "es-es", "castilian spanish": "es-es", "spanish (mexico)": "es-mx",
        "french (canada)": "fr-ca", "canadian french": "fr-ca", "french (france)": "fr-fr",
        "english (us)": "en-us", "english (united states)": "en-us", "american english": "en-us",
        "english (uk)": "en-gb", "english (united kingdom)": "en-gb", "british english": "en-gb",
        "chinese (simplified)": "zh-hans", "simplified chinese": "zh-hans", "简体中文": "zh-hans",
        "chinese (traditional)": "zh-hant", "traditional chinese": "zh-hant", "繁體中文": "zh-hant",
        "serbian (latin)": "sr-latn", "serbian (cyrillic)": "sr-cyrl",
    ]

    /// Allow a region to provide evidence of Chinese script without changing the reported tag.
    private var readingScript: String? {
        if let script { return script }
        guard base == "zh", let region else { return nil }
        if ["cn", "sg"].contains(region) { return "hans" }
        return ["hk", "tw", "mo"].contains(region) ? "hant" : nil
    }

    /// A bare preference keeps the provider's existing order. A known incompatible writing
    /// system must never displace a readable fallback language.
    func rank(for wanted: Self) -> Int? {
        guard base == wanted.base else { return nil }
        if !wanted.isVariant || self == wanted { return 0 }
        if let expected = wanted.readingScript, let actual = readingScript, expected != actual { return nil }
        if let region, region == wanted.region { return 1 }
        if let script = readingScript, script == wanted.readingScript { return 2 }
        return isVariant ? 4 : 3
    }

    static func isOriginal(_ raw: String) -> Bool {
        guard raw.utf8.count <= 128 else { return false }
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let title = label.range(of: " | ").map { String(label[..<$0.lowerBound]) } ?? label
        return ["original", "original audio", "original version"].contains(title)
            || title.hasSuffix(" (original)") || title.hasSuffix(" [original]")
    }
}

enum TrackHearingPreference: String, Codable, Equatable, Sendable, CaseIterable {
    case auto, prefer, avoid

    static func isMarked(_ title: String) -> Bool {
        let tokens = title.lowercased().split { !$0.isLetter && !$0.isNumber }
        for index in tokens.indices {
            let end: Int
            if tokens[index] == "sdh" || tokens[index] == "cc" {
                end = index + 1
            } else if tokens[index] == "hearing", index + 1 < tokens.count, tokens[index + 1] == "impaired" {
                end = index + 2
            } else { continue }
            if index > 0, ["non", "not", "no", "without"].contains(tokens[index - 1]) { continue }
            if end < tokens.count, ["off", "free", "disabled"].contains(tokens[end]) { continue }
            return true
        }
        return false
    }

    func penalty(marked: Bool) -> Int {
        switch self {
        case .auto: return 0
        case .prefer: return marked ? 0 : 1
        case .avoid: return marked ? 1 : 0
        }
    }

    func rejects(title: String, terms: [String]) -> Bool {
        let label = title.lowercased()
        return terms.contains { term in
            guard !term.isEmpty, label.contains(term.lowercased()) else { return false }
            // The legacy SDH exclusion is a hard filter only in Auto. A negated marker
            // describes a regular track, and other viewer exclusions still apply.
            if term.lowercased() == "sdh" { return self == .auto && Self.isMarked(title) }
            return true
        }
    }
}
