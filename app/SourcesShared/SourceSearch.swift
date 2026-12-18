import Foundation

/// Source list search. A typed query keeps the rows whose add-on name, release text or parsed facts hold
/// EVERY term; case, accents and full width forms never matter, "4k" finds 2160p and "dolby vision" finds
/// DV. Display only: it never re-ranks, fetches, or changes what Watch or Quality would play.
///
/// The shared vectors in test/fixtures/source-search-v1.json pin this behaviour, and Android
/// `SourceSearch.kt` and web `sourceSearch.ts` read the same file, so a search reads the same everywhere.
/// Keep the three in step: normalise, phrases, terms, aliases and the searched words.
enum SourceSearch {
    /// A typed search. `text` is what the field shows; `terms` is what matching reads.
    struct Query: Equatable, Sendable {
        let text: String
        let terms: [String]
        static let empty = Query("")

        init(_ text: String) {
            self.text = text
            self.terms = SourceSearch.terms(String(text.prefix(SourceSearch.queryLimit)))
        }

        /// A query with no terms ("", spaces, punctuation) is no search at all.
        var isActive: Bool { !terms.isEmpty }

        /// Show the rule matching actually uses. Clip the hint, never the search itself.
        var explanation: String {
            let parts = terms.prefix(3).map { term in
                if let options = SourceSearch.aliases[term] { return "(" + options.joined(separator: " or ") + ")" }
                return String(term.prefix(24)) + "…"
            }
            return parts.joined(separator: " and ") + (terms.count > 3 ? " +\(terms.count - 3)" : "")
        }
    }

    /// The searchable words of one row, built once per ranked list, never per keystroke.
    struct Document: Equatable, Sendable {
        /// Space delimited on both ends, so a term match is one substring check.
        fileprivate let words: String

        init(_ texts: [String]) {
            words = SourceSearch.words(texts)
        }
    }

    /// The row's add-on name, release text and parsed facts (an "Other" quality label adds nothing).
    static func document(addon: String, stream: CoreStream, qualityLabel: String, tags: [String]) -> Document {
        var texts = [addon, stream.name ?? "", stream.description ?? "", stream.behaviorHints?.filename ?? ""]
        if qualityLabel != "Other" { texts.append(qualityLabel) }
        return Document(texts + tags)
    }

    /// Every term must match. An alias term needs a whole word from its set; any other term needs a word
    /// that starts with it, so "kes" already finds KESTREL while typing.
    static func matches(_ query: Query, _ document: Document) -> Bool {
        query.terms.allSatisfy { term in
            if let alternatives = aliases[term] {
                return alternatives.contains { document.words.contains(" " + $0 + " ") }
            }
            return document.words.contains(" " + term)
        }
    }

    /// NFKD, lower case without a locale, nonspacing marks dropped, final sigma read as sigma.
    static func normalize(_ text: String) -> String {
        let folded = text.decomposedStringWithCompatibilityMapping.lowercased()
        var scalars = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars where scalar.properties.generalCategory != .nonspacingMark {
            scalars.append(scalar == "\u{03C2}" ? "\u{03C3}" : scalar)
        }
        return String(scalars)
    }

    static let queryLimit = 256
    static let textLimit = 16_384

    private static let separator = "[ \\t\\n\\r._-]"
    private static let aliasSets: [[String]] = [
        ["4k", "2160", "2160p"], ["8k", "4320", "4320p"], ["dv", "dovi", "dolbyvision"],
        ["hevc", "h265", "x265"], ["h264", "x264", "avc"], ["ddplus", "ddp", "eac3"],
    ]
    private static let aliases: [String: [String]] = {
        var map: [String: [String]] = [:]
        for set in aliasSets { for term in set { map[term] = set } }
        // One way only: HDR finds HDR10, HDR10+ and HLG, while HDR10 does not find a plain HDR release.
        // HDRip is a rip, never HDR, which is why these are whole words.
        map["hdr"] = ["hdr", "hdr10", "hdr10plus", "hlg"]
        map["hdr10"] = ["hdr10", "hdr10plus"]
        return map
    }()

    private struct Phrase: Sendable {
        let pattern: NSRegularExpression
        let word: String
    }

    /// Order matters for a query: each phrase is replaced in turn.
    private static let phrases: [Phrase] = [
        ("dolby\(separator){0,3}vision", "dolbyvision"),
        ("dolby\(separator){0,3}atmos", "atmos"),
        ("dolby\(separator){0,3}digital\(separator){0,3}plus", "ddplus"),
        ("hdr\(separator){0,3}10\(separator){0,3}(?:\\+|plus(?![\\p{L}\\p{Nd}]))", "hdr10plus"),
        ("(?<![\\p{L}\\p{Nd}])dd\(separator){0,3}\\+", "ddplus"),
        ("(?<![\\p{L}\\p{Nd}])e\(separator)?ac\(separator)?3(?!\\p{Nd})", "eac3"),
        ("blu\(separator){0,3}ray", "bluray"),
        ("web\(separator){0,3}dl(?!\\p{L})", "webdl"),
        ("(?<![\\p{L}\\p{Nd}])h\(separator)?264(?!\\p{Nd})", "h264"),
        ("(?<![\\p{L}\\p{Nd}])h\(separator)?265(?!\\p{Nd})", "h265"),
    ].compactMap { pattern, word in
        (try? NSRegularExpression(pattern: pattern)).map { Phrase(pattern: $0, word: word) }
    }

    /// One digit, a dot, one digit (7.1, 5.1, 2.0), never part of a longer number or a size ("9.8 GB").
    private static let channel = "(?<!\\p{Nd})(?<!\\p{Nd}\\.)\\p{Nd}\\.\\p{Nd}(?!\\p{Nd})(?![ \\t\\n\\r]*[kmgt]i?b(?![\\p{L}\\p{Nd}]))"
    private static let word = "[\\p{L}\\p{M}\\p{Nd}]+"
    private static let channelPattern = try? NSRegularExpression(pattern: channel)
    private static let wordPattern = try? NSRegularExpression(pattern: word)
    private static let termPattern = try? NSRegularExpression(pattern: channel + "|" + word)
    private static let partPattern = try? NSRegularExpression(pattern: "\\p{Nd}+|[\\p{L}\\p{M}]+")

    private static func terms(_ text: String) -> [String] {
        var rewritten = normalize(text)
        for phrase in phrases {
            rewritten = phrase.pattern.stringByReplacingMatches(
                in: rewritten, range: NSRange(location: 0, length: (rewritten as NSString).length),
                withTemplate: " " + phrase.word + " ")
        }
        return unique(matches(termPattern, in: rewritten))
    }

    private static func words(_ texts: [String]) -> String {
        let text = normalize(String(texts.joined(separator: " ").prefix(textLimit)))
        let length = (text as NSString).length
        var tokens = phrases.filter { $0.pattern.firstMatch(in: text, range: NSRange(location: 0, length: length)) != nil }
            .map(\.word)
        tokens += matches(channelPattern, in: text)
        for token in matches(wordPattern, in: text) {
            tokens.append(token)
            // "ddp5" is also ddp and 5, "x265" is also x and 265, so a short term still finds them.
            let parts = matches(partPattern, in: token)
            if parts.count > 1 { tokens += parts }
        }
        return " " + unique(tokens).joined(separator: " ") + " "
    }

    private static func matches(_ pattern: NSRegularExpression?, in text: String) -> [String] {
        guard let pattern else { return [] }
        let string = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: string.length))
            .map { string.substring(with: $0.range) }
    }

    private static func unique(_ tokens: [String]) -> [String] {
        var seen = Set<String>()
        return tokens.filter { seen.insert($0).inserted }
    }
}
