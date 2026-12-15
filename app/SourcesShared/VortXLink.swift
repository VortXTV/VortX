import Foundation

/// A link that opens VortX at a title, an episode of it and a moment in it: the Apple twin of the Android
/// `VortXDeepLinks` parser and the web `vortxLink.ts`, held to one shared vectors file
/// (scripts/tests/fixtures/vortx-link-vectors.json).
///
/// Two forms name the same thing:
/// - the app form `vortx://open?type=<movie|series>&id=<id>` with optional `season`, `episode`, `t` (seconds) and
///   `play=1`, which every app registers (VortX Lite registers `vortx-lite`, so it passes its own scheme);
/// - the web form `https://vortx.tv/watch/<type>/<id>` with optional `s`, `e`, `t` and `play=1`, read the same way
///   so a link shared from one device opens the same page on another once the site serves its association files.
///
/// Anything can send the app a link, so what arrives is untrusted and checked against exactly what VortX writes.
/// A value that is present must be valid or the whole link is refused: a link never opens something other than
/// what it says. Unknown names are ignored, so a later field or a share tracker cannot break an older app.
///
/// A play link opens the title page with Play ready and never starts playback by itself (`Intent`); the profile
/// picker, the PIN and the Kids rules run before the page shows, wherever the link is routed.
struct VortXLink: Equatable, Hashable, Sendable {
    /// An episode named by its numbers, so one link works with every catalogue's own episode ids.
    struct Episode: Equatable, Hashable, Sendable {
        let season: Int
        let episode: Int
    }

    /// What the link asks for. Both open the title page; a play link is the same page with Play ready.
    enum Intent: String, CaseIterable, Sendable {
        case open, play

        /// The owner decision for links: a link never starts playback without the viewer pressing Play.
        var startsPlaybackWithoutATap: Bool { false }
    }

    /// One video of a title, as the title page knows it, for finding a linked episode by its numbers.
    struct EpisodeRow: Equatable, Sendable {
        let id: String
        let season: Int?
        let episode: Int?
    }

    let type: String
    let id: String
    let episode: Episode?
    /// Seconds into the title (or the episode) to start from; nil for no time. A time of 0 is no time.
    let startSeconds: Int?
    let intent: Intent

    init(type: String, id: String, episode: Episode? = nil, startSeconds: Int? = nil, intent: Intent = .open) {
        self.type = type
        self.id = id
        self.episode = episode
        self.startSeconds = startSeconds
        self.intent = intent
    }

    // MARK: Limits (shared with the vectors file)

    static let defaultScheme = "vortx"
    static let webHosts: Set<String> = ["vortx.tv", "www.vortx.tv"]
    static let maxIDScalars = 256
    static let maxDigits = 6
    static let maxSeason = 9999
    static let maxEpisode = 99999
    static let maxSeconds = 86400

    private static let types: Set<String> = ["movie", "series"]
    private static let watchPrefix = "/watch/"

    /// The field names each form uses.
    private struct Names {
        let season: String, episode: String, seconds: String, play: String
        static let app = Names(season: "season", episode: "episode", seconds: "t", play: "play")
        static let web = Names(season: "s", episode: "e", seconds: "t", play: "play")
    }

    private struct Refused: Error {}

    // MARK: Reading

    /// The link `url` names, or nil when it is not one of ours or does not validate.
    static func parse(_ url: URL, scheme: String = defaultScheme) -> VortXLink? {
        parse(url.absoluteString, scheme: scheme)
    }

    /// The link `raw` names, or nil when it is not one of ours or does not validate.
    static func parse(_ raw: String, scheme: String = defaultScheme) -> VortXLink? {
        try? read(raw, scheme: scheme)
    }

    private static func read(_ raw: String, scheme: String) throws -> VortXLink {
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else { throw Refused() }
        // A fragment is ignored and never decoded.
        let beforeFragment = raw.firstIndex(of: "#").map { raw[..<$0] } ?? raw[...]
        let questionMark = beforeFragment.firstIndex(of: "?")
        let head = questionMark.map { beforeFragment[..<$0] } ?? beforeFragment
        let query = questionMark.map { beforeFragment[beforeFragment.index(after: $0)...] }
        guard let separator = head.range(of: "://") else { throw Refused() }
        let givenScheme = head[..<separator.lowerBound].lowercased()
        let rest = head[separator.upperBound...]
        let slash = rest.firstIndex(of: "/")
        let authority = (slash.map { rest[..<$0] } ?? rest).lowercased()
        let path = slash.map { String(rest[$0...]) } ?? ""

        if givenScheme == scheme.lowercased() {
            guard authority == "open", path.isEmpty || path == "/", let query else { throw Refused() }
            let values = try fields(query)
            return try title(type: values["type"], rawID: values["id"], values: values, names: .app)
        }
        if givenScheme == "https", webHosts.contains(authority) {
            let values = try query.map(fields) ?? [:]
            return try watchPath(path, values: values)
        }
        throw Refused()
    }

    /// `/watch/<type>/<id>` with at most one slash after it.
    private static func watchPath(_ path: String, values: [String: String]) throws -> VortXLink {
        guard path.hasPrefix(watchPrefix) else { throw Refused() }
        var parts = path.dropFirst(watchPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 3, parts[2].isEmpty { parts.removeLast() }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { throw Refused() }
        return try title(type: try decode(parts[0]), rawID: try decode(parts[1]), values: values, names: .web)
    }

    /// Query fields split on `&` and then the first `=`; empty fields are skipped and the first value of a repeated
    /// name wins. Every name and value is decoded, so a bad escape anywhere refuses the link.
    private static func fields(_ query: Substring) throws -> [String: String] {
        var values: [String: String] = [:]
        for field in query.split(separator: "&", omittingEmptySubsequences: true) {
            let equals = field.firstIndex(of: "=")
            let name = try decode(equals.map { field[..<$0] } ?? field)
            let value = try decode(equals.map { field[field.index(after: $0)...] } ?? "")
            if values[name] == nil { values[name] = value }
        }
        return values
    }

    /// Percent decoding as strict UTF-8. `+` stays a plus sign.
    private static func decode(_ raw: Substring) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(raw.utf8.count)
        var iterator = raw.utf8.makeIterator()
        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }
            guard let high = iterator.next().flatMap(hexValue), let low = iterator.next().flatMap(hexValue) else {
                throw Refused()
            }
            bytes.append(high << 4 | low)
        }
        // Swift repairs bad UTF-8 (overlong forms, surrogates, cut sequences) to U+FFFD, so a decoding that does
        // not give back the same bytes was not valid UTF-8.
        let text = String(decoding: bytes, as: UTF8.self)
        guard Array(text.utf8) == bytes else { throw Refused() }
        return text
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private static func title(type: String?, rawID: String?, values: [String: String], names: Names) throws -> VortXLink {
        guard let type, types.contains(type), let rawID else { throw Refused() }
        let id = trimmed(rawID)
        guard !id.isEmpty, id.unicodeScalars.count <= maxIDScalars,
              !id.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { throw Refused() }
        let season = try number(values[names.season], in: 0...maxSeason)
        let episodeNumber = try number(values[names.episode], in: 1...maxEpisode)
        let seconds = try number(values[names.seconds], in: 0...maxSeconds)
        let episode: Episode?
        switch (season, episodeNumber) {
        case let (season?, episodeValue?):
            guard type == "series" else { throw Refused() }
            episode = Episode(season: season, episode: episodeValue)
        case (nil, nil):
            episode = nil
        default:
            throw Refused()
        }
        let startSeconds = seconds == 0 ? nil : seconds
        // A series needs an episode to carry a time.
        if startSeconds != nil, type == "series", episode == nil { throw Refused() }
        let intent: Intent
        switch values[names.play] {
        case nil, "0": intent = .open
        case "1": intent = .play
        default: throw Refused()
        }
        return VortXLink(type: type, id: id, episode: episode, startSeconds: startSeconds, intent: intent)
    }

    /// 1 to `maxDigits` ASCII digits, no sign, inside `range`; nil when absent.
    private static func number(_ raw: String?, in range: ClosedRange<Int>) throws -> Int? {
        guard let raw else { return nil }
        guard (1...maxDigits).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let value = Int(raw), range.contains(value) else { throw Refused() }
        return value
    }

    /// ASCII white space (tab, line feed, vertical tab, form feed, carriage return and space) off each end only.
    private static func trimmed(_ value: String) -> String {
        let scalars = value.unicodeScalars
        let isSpace: (Unicode.Scalar) -> Bool = { (scalar: Unicode.Scalar) -> Bool in
            scalar.value == 0x20 || (0x09...0x0D).contains(scalar.value)
        }
        guard let first = scalars.firstIndex(where: { !isSpace($0) }),
              let last = scalars.lastIndex(where: { !isSpace($0) }) else { return "" }
        return String(scalars[first...last])
    }

    // MARK: Writing

    /// Sharing is narrower than opening a link. Only public catalogue identifiers may
    /// leave the device. Never carry a route's query, episode, playback position or intent.
    static func titleShareURL(type: String, id: String) -> URL? {
        guard id.utf8.count <= 16,
              id.range(of: #"^(tt[0-9]{6,10}|(?:tmdb|kitsu):[1-9][0-9]{0,9})\z"#, options: .regularExpression) != nil
        else { return nil }
        let title = VortXLink(type: type, id: id)
        guard let raw = title.webURLString, let url = URL(string: raw), parse(url) == title else { return nil }
        return url
    }

    /// The app form, or nil when the parser would refuse this link. VortX Lite passes its own scheme.
    func appURLString(scheme: String = VortXLink.defaultScheme) -> String? {
        guard let fields = canonicalFields() else { return nil }
        var text = "\(scheme)://open?type=\(type)&id=\(Self.encode(id))"
        for field in fields { text += "&\(field.app)=\(field.value)" }
        return text
    }

    /// The web form on vortx.tv, or nil when the parser would refuse this link.
    var webURLString: String? {
        guard let fields = canonicalFields() else { return nil }
        var text = "https://vortx.tv/watch/\(type)/\(Self.encode(id))"
        if !fields.isEmpty {
            text += "?" + fields.map { "\($0.web)=\($0.value)" }.joined(separator: "&")
        }
        return text
    }

    /// The optional fields in written order, or nil when the link would not read back as itself.
    private func canonicalFields() -> [(app: String, web: String, value: String)]? {
        guard id == Self.trimmed(id) else { return nil }
        var fields: [(app: String, web: String, value: String)] = []
        if let episode {
            fields.append((Names.app.season, Names.web.season, String(episode.season)))
            fields.append((Names.app.episode, Names.web.episode, String(episode.episode)))
        }
        if let startSeconds, startSeconds != 0 {
            fields.append((Names.app.seconds, Names.web.seconds, String(startSeconds)))
        }
        if intent == .play { fields.append((Names.app.play, Names.web.play, "1")) }
        let values = Dictionary(fields.map { ($0.app, $0.value) }, uniquingKeysWith: { first, _ in first })
        guard (try? Self.title(type: type, rawID: id, values: values, names: .app)) != nil else { return nil }
        return fields
    }

    /// Every UTF-8 byte of `value` except letters, digits, `-`, `.`, `_`, `~` and `:` is percent encoded.
    private static func encode(_ value: String) -> String {
        var text = ""
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: ":"):
                text.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                let hex = Array("0123456789ABCDEF")
                text.append("%")
                text.append(hex[Int(byte >> 4)])
                text.append(hex[Int(byte & 0x0F)])
            }
        }
        return text
    }

    // MARK: Episodes

    /// The video of `episode` in a title's own videos: the first listed with the same season and episode number,
    /// or nil when the title has no such episode (the page then keeps its own choice).
    static func videoID(for episode: Episode, in videos: [EpisodeRow]) -> String? {
        videos.first { $0.season == episode.season && $0.episode == episode.episode }?.id
    }
}
