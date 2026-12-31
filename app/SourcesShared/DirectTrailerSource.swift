import Foundation

/// A whole trailer from the public pages of a title, for a trailer the viewer starts.
///
/// YouTube refuses everything after the first minute of a clip to the one client that still gets an answer, so it
/// can no longer come first. Two public pages carry whole trailers that open with plain requests: the title's Rotten
/// Tomatoes page and a film's Apple TV page. Wikidata names both pages by the exact id, so a title is never searched for.
actor DirectTrailerSource {
    struct Clip: Equatable, Sendable {
        let source: String
        let picture: URL
        /// Beside the picture. nil when the file carries its own.
        let sound: URL?
        let height: Int
        let seconds: Double
    }

    static let shared = DirectTrailerSource()

    /// Shorter than this is a teaser, and comes after every whole trailer.
    private static let wholeSeconds = 60.0
    /// The size and rate a trailer has at most. Heavier files exist, and are taken only when there is no lighter one.
    private static let maxHeight = 1080, steadyRate = 10_000_000
    /// A file above this rate may stop to load. A clip of the other page in at least this size goes before it.
    private static let heavyRate = 12_000_000, largeHeight = 720
    /// The sound of a clip may end this much before or after its picture.
    private static let soundSlack = 2.0
    private static let keep: TimeInterval = 3 * 60 * 60
    private static let maxOpening = 65_536

    private static let mediaHosts: Set<String> = [
        "vod-ap-amt.tv.apple.com", "vod-fa-amt.tv.apple.com", "vod-ak-amt.tv.apple.com",
        "vod-ap-aoc.tv.apple.com", "vod-fa-aoc.tv.apple.com", "vod-ak-aoc.tv.apple.com",
        "vod-ap-svod.tv.apple.com", "vod-fa-svod.tv.apple.com", "vod-ak-svod.tv.apple.com",
        "video.fandango.com", "vs-prodamdfandango.akamaized.net"
    ]
    private static let pageHosts: Set<String> = [
        "query.wikidata.org", "tv.apple.com", "play.itunes.apple.com", "play-edge.itunes.apple.com",
        "www.rottentomatoes.com", "link.theplatform.com"
    ]

    private struct Key: Hashable {
        let isFilm: Bool
        let property, value: String
        let languages: [String]
        let hasLocalized: Bool
        var isEnglishFirst: Bool { languages.first.map { $0 == "en" } ?? true }
        var takesAnyLanguage: Bool { isEnglishFirst || !hasLocalized }
    }
    /// What one page has.
    private struct Candidate: Sendable {
        let clip: Clip
        /// The language of the viewer that the clip is known to speak.
        var language: String?
        var isHeavy = false
        var isWhole: Bool { clip.seconds >= wholeSeconds }
    }
    private struct Answer: Sendable {
        let clip: Clip?
        /// A lookup that ran out of time, was left or met a busy server says nothing about the title.
        let isFinal: Bool
    }
    private final class Flight {
        var viewers = Set<UUID>()
        var work: Task<Clip?, Never>?
    }

    private let session: URLSession
    private let limit: Duration
    private var known: [Key: (clip: Clip?, until: Date)] = [:]
    private var flights: [Key: Flight] = [:]
    /// Pictures the player gave up on, and until when.
    private var refused: [URL: Date] = [:]

    init(session: URLSession = plainSession(), limit: Duration = .seconds(4)) {
        self.session = session
        self.limit = limit
    }

    /// No cookies, no stored credentials and no disk.
    private static func plainSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    /// The whole trailer of exactly this title, or nil to go on as if there were no such pages. `languages` are the
    /// viewer's, most wanted first. With `hasLocalized` a clip in the first of them exists elsewhere, and only a
    /// clip that speaks it too is better.
    func clip(id: String, type: String, languages: [String], hasLocalized: Bool) async -> Clip? {
        guard !Task.isCancelled,
              let key = Self.key(id: id, type: type, languages: languages, hasLocalized: hasLocalized) else { return nil }
        if let answer = known[key], answer.until > Date() { return answer.clip }
        let flight = flights[key] ?? start(key)
        let viewer = UUID()
        flight.viewers.insert(viewer)
        return await withTaskCancellationHandler {
            let clip = await flight.work?.value
            return Task.isCancelled ? nil : clip ?? nil
        } onCancel: {
            Task { await self.leave(key, viewer: viewer) }
        }
    }

    /// The player could not play it. The next press takes what else there is.
    func forget(_ picture: URL) {
        guard Self.serves(picture) else { return }
        known = known.filter { $0.value.clip?.picture != picture }
        refused = refused.filter { $0.value > Date() }
        refused[picture] = Date().addingTimeInterval(Self.keep)
    }

    /// Whether this address is one of these clips, for the player's read ahead.
    static func serves(_ url: URL) -> Bool { allows(url, on: mediaHosts) }

    static func report(_ clip: Clip, since start: Date) {
        report(clip.source, height: clip.height, seconds: clip.seconds, since: start)
    }

    /// One plain line for each trailer the viewer starts. It never says which. `opening` is where a clip that may
    /// be cut short went.
    static func report(_ source: String, height: Int = 0, seconds: Double = 0, opening: String? = nil, since start: Date) {
        let length = seconds.isFinite ? Int(min(max(seconds, 0), 86_400)) : 0
        DiagnosticsLog.log("trailer", "lookup source=\(source) height=\(height) seconds=\(length)"
            + (opening.map { " opening=\($0)" } ?? "") + " ms=\(Int(Date().timeIntervalSince(start) * 1000))")
    }

    private func isRefused(_ picture: URL) -> Bool { refused[picture].map { $0 > Date() } ?? false }

    // MARK: One lookup per title

    private func start(_ key: Key) -> Flight {
        let flight = Flight()
        flights[key] = flight
        flight.work = Task {
            let answer = await withTaskGroup(of: Answer?.self) { group in
                group.addTask { await self.search(key) }
                group.addTask { [limit] in try? await Task.sleep(for: limit); return nil }
                var answer: Answer?
                for await result in group {
                    group.cancelAll()
                    answer = answer ?? result
                }
                return answer
            }
            guard flights[key] === flight else { return nil }
            flights[key] = nil
            if let answer, answer.isFinal {
                if known.count >= 200 { known = known.filter { $0.value.until > Date() } }
                if known.count < 200 { known[key] = (answer.clip, Date().addingTimeInterval(Self.keep)) }
            }
            return answer?.clip
        }
        return flight
    }

    private func leave(_ key: Key, viewer: UUID) {
        guard let flight = flights[key], flight.viewers.remove(viewer) != nil, flight.viewers.isEmpty else { return }
        flights[key] = nil
        flight.work?.cancel()
    }

    /// Both pages are asked at the same time. The entries of the shelf say what they are. The clip of the store has
    /// no name and is now and then one scene of the film, so it comes second unless it alone speaks the viewer's language.
    private func search(_ key: Key) async -> Answer {
        guard key.isFilm || key.takesAnyLanguage else { return Answer(clip: nil, isFinal: true) }
        guard let pages = try? await pages(of: key) else { return Answer(clip: nil, isFinal: false) }
        async let store = found { try await self.storeClip(pages.store, for: key) }
        async let shelf = found { try await self.shelfClip(key.takesAnyLanguage ? pages.shelf : nil, isFilm: key.isFilm) }
        // The first choice need not wait for the other page.
        if key.isEnglishFirst, let named = await shelf.0, named.isWhole, !named.isHeavy {
            return Answer(clip: named.clip, isFinal: true)
        }
        let (plain, storeAnswered) = await store
        let own = key.isEnglishFirst || plain?.language != key.languages.first ? nil : plain
        if let own, own.isWhole { return Answer(clip: own.clip, isFinal: true) }
        let (named, shelfAnswered) = await shelf
        // A file that may stop to load gives way to a large clip the viewer understands.
        let isLarge = plain.map { $0.isWhole && $0.clip.height >= Self.largeHeight && ($0.language != nil || key.languages.isEmpty) }
        let order = [own, named?.isHeavy == true && isLarge == true ? plain : nil, named, plain].compactMap { $0 }
        return Answer(clip: (order.first(where: \.isWhole) ?? order.first)?.clip, isFinal: storeAnswered && shelfAnswered)
    }

    /// The candidate of a page, and whether the page gave an answer at all.
    private func found(_ look: () async throws -> Candidate?) async -> (Candidate?, Bool) {
        do { return (try await look(), true) } catch { return (nil, false) }
    }

    // MARK: The title's pages

    private static func key(id: String, type: String, languages: [String], hasLocalized: Bool) -> Key? {
        guard type == "movie" || type == "series" else { return nil }
        let isFilm = type == "movie"
        func key(_ property: String, _ value: String) -> Key {
            Key(isFilm: isFilm, property: property, value: value, languages: languages, hasLocalized: hasLocalized)
        }
        if let value = matches("^(tt[0-9]{6,10})\\z", in: id).first?.first { return key("P345", value) }
        if let value = matches("^tmdb:(?:\(isFilm ? "movie" : "tv"):)?([0-9]{1,9})\\z", in: id).first?.first {
            return key(isFilm ? "P4947" : "P4983", value)
        }
        return nil
    }

    private func pages(of key: Key) async throws -> (store: URL?, shelf: URL?) {
        struct Graph: Decodable {
            struct Results: Decodable { let bindings: [[String: Value]] }
            struct Value: Decodable { let value: String }
            let results: Results
        }
        var address = URLComponents(string: "https://query.wikidata.org/sparql")
        address?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: "SELECT ?store ?shelf WHERE { ?title wdt:\(key.property) \"\(key.value)\". "
                // The store shows the newest season of a series without a word about it, and that gives the story away.
                + (key.isFilm ? "OPTIONAL { ?title wdt:P9586 ?store } " : "") + "OPTIONAL { ?title wdt:P1258 ?shelf } } LIMIT 3")
        ]
        guard let url = address?.url, let text = try await read(url, limit: 65_536),
              let rows = (try? JSONDecoder().decode(Graph.self, from: Data(text.utf8)))?.results.bindings else { return (nil, nil) }
        func first(_ name: String, _ pattern: String) -> String? {
            rows.lazy.compactMap { $0[name]?.value }.first { !Self.matches("^(\(pattern))\\z", in: $0).isEmpty }
        }
        // The page of a country carries the clip in its own language.
        let language = key.languages.first ?? "en"
        let likely = Locale.Language(identifier: Locale.Language(identifier: language).maximalIdentifier).region?.identifier ?? ""
        let country = language == "en" || likely.count != 2 ? "us" : likely.lowercased()
        return (!key.isFilm ? nil : first("store", "umc\\.cmc\\.[a-z0-9]+").flatMap {
            URL(string: "https://tv.apple.com/\(country)/movie/\($0)")
        }, first("shelf", (key.isFilm ? "m" : "tv") + "/[A-Za-z0-9_-]+").flatMap {
            URL(string: "https://www.rottentomatoes.com/\($0)/videos")
        })
    }

    // MARK: The Apple TV page

    private func storeClip(_ page: URL?, for key: Key) async throws -> Candidate? {
        guard let page, let head = try await read(page, through: ["</head>"], limit: 262_144),
              let address = Self.tags("meta", in: head).first(where: { $0["property"] == "og:video" })?["content"],
              let master = URL(string: address), let list = try await read(master, limit: 1_048_576),
              let pair = Self.pair(in: list, for: key), !isRefused(pair.picture) else { return nil }
        async let voice = read(pair.sound, limit: 262_144)
        guard let playlist = try await read(pair.picture, limit: 262_144),
              let (seconds, opening, bytes) = Self.length(of: playlist, at: pair.picture),
              let sound = try await voice.flatMap({ Self.length(of: $0, at: pair.sound) }),
              abs(sound.seconds - seconds) <= Self.soundSlack,
              // A caption track inside the picture stops the player's demuxer after two seconds while the sound goes
              // on. The master does not mention such a track, so the file itself is asked.
              let start = try await read(opening, first: bytes, limit: Self.maxOpening), start.components(separatedBy: "trak").count == 2 else { return nil }
        return Candidate(clip: Clip(source: "apple", picture: pair.picture, sound: pair.sound, height: pair.height,
                                    seconds: seconds), language: pair.language)
    }

    /// The best plain picture whose own sound has the most wanted language there is. An HDR or Dolby Vision picture
    /// never reaches a trailer.
    private static func pair(in list: String, for key: Key) -> (picture: URL, sound: URL, height: Int, language: String?)? {
        let lines = list.split(whereSeparator: \.isNewline)
        let sounds = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.map(fields).filter {
            $0["TYPE"] == "AUDIO" && $0["CHARACTERISTICS"]?.contains("describes-video") != true && $0["URI"].flatMap(media) != nil
        }
        func speaks(_ sound: [String: String], _ language: String) -> Bool {
            sound["LANGUAGE"]?.split(separator: "-").first?.lowercased() == language
        }
        let pictures = zip(lines, lines.dropFirst()).compactMap { line, address -> Picture? in
            guard line.hasPrefix("#EXT-X-STREAM-INF:"), let url = media(String(address)) else { return nil }
            let fields = fields(line), codecs = fields["CODECS"] ?? "", group = fields["AUDIO"] ?? ""
            guard fields["VIDEO-RANGE"] ?? "SDR" == "SDR", codecs.contains("avc1"),
                  sounds.contains(where: { $0["GROUP-ID"] == group }) else { return nil }
            let size = (fields["RESOLUTION"] ?? "").split(separator: "x").compactMap { Int($0) }
            guard size.count == 2 else { return nil }
            return Picture(url: url, width: size[0], height: size[1], rate: Int(fields["BANDWIDTH"] ?? "") ?? 0,
                           sound: group, isPlainSound: codecs.contains("mp4a"))
        }
        for language in key.takesAnyLanguage ? key.languages : Array(key.languages.prefix(1)) {
            let spoken = sounds.filter { speaks($0, language) }
            guard let picture = best(pictures.filter { picture in spoken.contains { $0["GROUP-ID"] == picture.sound } }),
                  let sound = spoken.first(where: { $0["GROUP-ID"] == picture.sound })?["URI"].flatMap(media) else { continue }
            return (picture.url, sound, picture.height, language)
        }
        guard key.takesAnyLanguage, let picture = best(pictures) else { return nil }
        let own = sounds.filter { $0["GROUP-ID"] == picture.sound }
        return (own.first { $0["DEFAULT"] == "YES" } ?? own.first)?["URI"].flatMap(media).map { (picture.url, $0, picture.height, nil) }
    }

    /// The length of a finished, open clip, and where it starts: a small file, or the first bytes of a large one.
    private static func length(of playlist: String, at base: URL) -> (seconds: Double, opening: URL, bytes: Int?)? {
        let lines = playlist.split(whereSeparator: \.isNewline)
        // One address after each length. A part without one, or one that is declared missing, is a hole in the clip.
        let parts = lines.filter { $0.hasPrefix("#EXTINF:") || !$0.hasPrefix("#") }
        guard lines.contains("#EXT-X-ENDLIST"), !lines.contains(where: { $0.hasPrefix("#EXT-X-KEY") || $0.hasPrefix("#EXT-X-GAP") }),
              parts.count.isMultiple(of: 2), parts.enumerated().allSatisfy({ index, line in
                  index.isMultiple(of: 2) ? line.hasPrefix("#") : media(String(line), from: base) != nil
              }),
              let map = lines.first(where: { $0.hasPrefix("#EXT-X-MAP:") }).map(fields),
              let opening = map["URI"].flatMap({ media($0, from: base) }) else { return nil }
        let bytes = map["BYTERANGE"].map { matches("^([0-9]{1,6})@0\\z", in: $0).first.flatMap { Int($0[0]) } ?? 0 }
        guard bytes.map({ (1...maxOpening).contains($0) }) != false else { return nil }
        let seconds = lines.filter { $0.hasPrefix("#EXTINF:") }.reduce(0.0) {
            $0 + (Double($1.dropFirst(8).prefix { $0 != "," }) ?? 0)
        }
        return (1...3600).contains(seconds) ? (seconds, opening, bytes) : nil
    }

    // MARK: The Rotten Tomatoes page

    private func shelfClip(_ address: URL?, isFilm: Bool) async throws -> Candidate? {
        let start = "id=\"videos\"", end = "</script>"
        guard let address, let page = try await read(address, through: [start, end], limit: 1_048_576),
              let name = Self.matches("<title>([^<]*) - Trailers", in: page).first?.first.map(Self.words),
              let script = page.range(of: start).map({ page[$0.upperBound...] }), let open = script.firstIndex(of: ">"),
              let entries = try? JSONSerialization.jsonObject(with: Data(script[open...].dropFirst().dropLast(end.count).utf8)) as? [Any] else { return nil }
        let isUsed = entries.contains { (($0 as? [String: Any])?["title"] as? String).flatMap { Self.end(of: name, in: Self.parts($0)) } != nil }
        guard let trailer = entries.compactMap({ Self.trailer($0, of: name, isUsed: isUsed, isFilm: isFilm) }).min(by: { $0.rank < $1.rank }) else { return nil }
        if Self.serves(trailer.file) {
            return isRefused(trailer.file) ? nil
                : Candidate(clip: Clip(source: "rt", picture: trailer.file, sound: nil, height: 0, seconds: trailer.seconds))
        }
        // The address carries a query that asks for other kinds of files. Without it the answer lists plain ones.
        var plain = URLComponents(url: trailer.file, resolvingAgainstBaseURL: false)
        plain?.queryItems = [URLQueryItem(name: "format", value: "SMIL")]
        guard let menu = plain?.url, let text = try await read(menu, limit: 65_536) else { return nil }
        let picture = Self.best(Self.tags("video", in: text).compactMap { fields in
            guard let url = fields["src"].flatMap({ Self.media($0) }), url.pathExtension == "mp4", !isRefused(url),
                  let height = fields["height"].flatMap({ Int($0) }) else { return nil }
            return Picture(url: url, width: fields["width"].flatMap { Int($0) } ?? 0, height: height,
                           rate: fields["system-bitrate"].flatMap { Int($0) } ?? 0)
        })
        return picture.map {
            Candidate(clip: Clip(source: "rt", picture: $0.url, sound: nil, height: $0.height, seconds: trailer.seconds),
                      isHeavy: $0.rate > Self.heavyRate)
        }
    }

    /// An entry of the page's list that is a real trailer of this title. For a series that is the first season or the
    /// series as a whole, because a later season gives the story away. Whole ones come first, then those under the
    /// page's own name, then those that are called nothing but Trailer. A cinema return comes last.
    /// `isUsed` says that the page has entries under that name.
    private static func trailer(_ entry: Any, of name: [Word], isUsed: Bool, isFilm: Bool)
        -> (file: URL, seconds: Double, rank: (Int, Int, Int, Int))? {
        guard let entry = entry as? [String: Any], entry["videoType"] as? String == "TRAILER", entry["isRedBand"] as? Bool != true,
              let title = entry["title"] as? String,
              let seconds = (entry["durationInSeconds"] as? String).flatMap({ Double($0) }), (1...3600).contains(seconds),
              let file = (entry["file"] as? String).flatMap({ URL(string: $0) }),
              serves(file) || allows(file, on: ["link.theplatform.com"]) else { return nil }
        // A name may hold colons itself. For a film all that stands before the kind of the clip is name, a sequel's too.
        let parts = parts(title)
        guard let start = (1..<parts.count).first(where: { !matches("\\b(season|trailer)\\b", in: parts[$0]).isEmpty }) else { return nil }
        let own = end(of: name, in: parts).flatMap { isFilm && $0 < start ? nil : $0 }
        // An entry under another name is about something else, a film inside the show or how it was made.
        guard let beside = own != nil ? "" : extra(in: words(parts.prefix(start).joined(separator: ": ")), beside: name, isUsed: isUsed) else { return nil }
        let kind = parts.dropFirst(own ?? start).joined(separator: ": ")
        func says(_ pattern: String) -> Bool { !matches("(\(pattern))", in: beside + kind).isEmpty }
        guard says("\\btrailer\\b"),
              !says("\\b(teaser|sneak|peek|clip|featurette|opening|title sequence|credits|announcement|episode|finale|preview|spot|first look"
                    + "|making of|behind the scenes|special|weeks? ahead|this season on|on this season|coming up|still to come)\\b|^making\\b"),
              isFilm || says("\\bseason (1|one)\\b" + (own == nil ? "" : "|^(official )?trailer\\b|^[a-z]*[- ]?series\\b"))
                  && !says("\\bseasons?\\b(?! (1|one)\\b)|\\b(part|volume) ([2-9]|two|three)\\b") else { return nil }
        let isPlain = !matches("^(season (1|one) |[a-z]*[- ]?series )?trailer( #?[0-9]+)?$", in: kind).isEmpty
        let addition = isPlain ? 0 : says("\\banniversary\\b|\\bre-?release\\b") ? 2 : 1
        return (file, seconds, (seconds >= wholeSeconds ? 0 : 1, addition == 2 ? 2 : own == nil ? 1 : 0, addition,
                                says("\\btrailer( #?[0-9]+)?$") ? 0 : 1))
    }

    private static func parts(_ title: String) -> [String] { title.lowercased().components(separatedBy: ": ") }

    /// How many parts of an entry's title are the page's name, letter for letter.
    private static func end(of name: [Word], in parts: [String]) -> Int? {
        (1..<parts.count).last { words(parts.prefix($0).joined(separator: ": ")).map(\.text).joined() == name.map(\.text).joined() }
    }

    /// What an entry's name says beside the page's when both mean the same title, or nil. One of them begins or ends
    /// with the other, and a mark sets the rest off. So "Leon: The Professional" is "The Professional", but "The Dark
    /// Knight" is not "The Dark Knight Rises". A number or a part is a sequel, and 3D another version. One word in
    /// common, or a subtitle the page does not have, may be another title too. They count only where no entry has the
    /// page's own name. "The Movie" at the end of a page's name is no subtitle: "F1" is "F1 The Movie".
    private static func extra(in own: [Word], beside name: [Word], isUsed: Bool) -> String? {
        let isLonger = own.count > name.count, (short, long) = isLonger ? (name, own) : (own, name)
        let leads = long.starts(with: short) { $0.text == $1.text }
        let rest = leads ? long.dropFirst(short.count) : long.dropLast(short.count), edge = leads ? short.count : rest.count
        let isMovie = leads && !isLonger && rest.map(\.text) == ["the", "movie"]
        guard !short.isEmpty, !rest.isEmpty, leads || long.suffix(short.count).elementsEqual(short, by: { $0.text == $1.text }),
              long[edge].isSetOff || isMovie,
              !rest.contains(where: { !matches("^([0-9]+d?|part|chapter|vol|volume|episode|[ivx]{2,})$", in: $0.text).isEmpty }),
              !isUsed || isMovie || short.count > 1 && !(isLonger && leads) else { return nil }
        return isLonger ? rest.map { $0.text + " " }.joined() : ""
    }

    private struct Word {
        /// The letters and digits. The page and its entries do not agree on accents and signs, nor on "&" and "and".
        let text: String
        /// Behind a colon, a dash or a bracket, or behind whose film it is: "Marvel's The Avengers".
        let isSetOff: Bool
    }

    private static func words(_ name: String) -> [Word] {
        var isSetOff = false
        return name.replacingOccurrences(of: "&(amp;)?(?=\\s)", with: "and", options: .regularExpression)
            .replacingOccurrences(of: "&[a-z0-9#]+;", with: "", options: .regularExpression)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).split(whereSeparator: \.isWhitespace).compactMap { piece in
                let text = piece.filter { $0.isLetter || $0.isNumber }, wasSetOff = isSetOff
                isSetOff = [":", "-", "\u{2013}", "'s", "\u{2019}s"].contains { piece.hasSuffix($0) }
                return text.isEmpty ? nil : Word(text: text, isSetOff: wasSetOff || piece.hasPrefix("(") || text == "or")
            }
    }

    // MARK: Reading

    private struct Picture {
        let url: URL
        let width, height, rate: Int
        var sound = ""
        var isPlainSound = true
        /// A rate that keeps up beats one that does not, and among those that do not the lightest wins.
        var rank: (Int, Int, Int) { (width, isPlainSound ? 1 : 0, rate <= steadyRate ? rate : -rate) }
    }

    /// The largest picture up to 1080 lines. The first of equals.
    private static func best(_ pictures: [Picture]) -> Picture? {
        pictures.filter { (1...maxHeight).contains($0.height) }.max { $0.rank < $1.rank }
    }

    private static func allows(_ url: URL, on hosts: Set<String>) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port ?? 443 == 443
            && url.host.map { hosts.contains($0) } == true
    }

    private static func media(_ address: String) -> URL? { media(address, from: nil) }

    private static func media(_ address: String, from base: URL?) -> URL? {
        URL(string: address, relativeTo: base).map(\.absoluteURL).flatMap { serves($0) ? $0 : nil }
    }

    /// The groups of every place where the pattern fits.
    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    /// The fields of a playlist line. A quoted value may hold commas.
    private static func fields(_ line: Substring) -> [String: String] {
        Dictionary(matches("([A-Z0-9-]+)=(?:\"([^\"]*)\"|([^\",]*))", in: String(line)).map { ($0[0], $0[1] + $0[2]) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// The fields of every such element of a page.
    private static func tags(_ name: String, in page: String) -> [[String: String]] {
        matches("<\(name)\\s([^>]*)>", in: page).map { tag in
            Dictionary(matches("([A-Za-z:-]+)=\"([^\"]*)\"", in: tag[0]).map { ($0[0], $0[1].replacingOccurrences(of: "&amp;", with: "&")) },
                       uniquingKeysWith: { first, _ in first })
        }
    }

    /// The text up to the last of the marks, or the whole answer without marks. Nothing is read past the last mark or
    /// the `first` bytes. nil when the answer is too long, is another page than expected or comes from another host.
    private func read(_ url: URL, through marks: [String] = [], first: Int? = nil, limit: Int) async throws -> String? {
        try Task.checkCancellation()
        guard Self.allows(url, on: Self.pageHosts.union(Self.mediaHosts)) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if let first { request.setValue("bytes=0-\(first - 1)", forHTTPHeaderField: "Range") }
        let (bytes, response) = try await session.bytes(for: request, delegate: SameHosts())
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 || status >= 500 { throw URLError(.badServerResponse) }
        guard status == 200 || status == 206 && first != nil else { return nil }
        var marks = marks.map { Array($0.utf8) }[...]
        let isMarked = !marks.isEmpty
        var text = [UInt8](), count = 0
        for try await byte in bytes {
            count += 1
            guard count <= limit else { return nil }
            text.append(byte)
            if count == first { break }
            guard let mark = marks.first, byte == mark.last, text.suffix(mark.count).elementsEqual(mark) else { continue }
            marks.removeFirst()
            if marks.isEmpty { break }
        }
        return isMarked && !marks.isEmpty ? nil : String(decoding: text, as: UTF8.self)
    }

    /// A redirect stays on the fixed hosts. Elsewhere it ends as the answer it is.
    private final class SameHosts: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            request.url.map { allows($0, on: pageHosts.union(mediaHosts)) } == true ? request : nil
        }
    }
}
