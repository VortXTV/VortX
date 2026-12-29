import Foundation

// MARK: - Stremio addon protocol models (the subset the tvOS client needs)

/// A catalog item / meta preview (grid card).
struct MetaPreview: Identifiable, Decodable, Hashable, Sendable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let posterShape: String?
    let popularity: Double?
    /// IMDb's title score when the catalogue already supplied it. Player browsing uses this
    /// resident value for a non-blocking badge; it must never fetch a score per related card.
    var imdbRating: String? = nil
    var adult: AdultFlag?

    var imdbScore: Double? {
        guard let imdbRating, let score = Double(imdbRating.trimmingCharacters(in: .whitespacesAndNewlines)),
              score.isFinite, score > 0, score <= 10 else { return nil }
        return score
    }

    // Some catalogues use numbers or strings. An unexpected flag must not break the rest of the page.
    struct AdultFlag: Decodable, Hashable, Sendable {
        let isAdult: Bool

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let flag = try? value.decode(Bool.self) { isAdult = flag }
            else if let number = try? value.decode(Int.self) { isAdult = number != 0 }
            else { isAdult = !["false", "0", "no"].contains((try? value.decode(String.self))?.lowercased() ?? "") }
        }
    }
}

/// Full meta (detail page). `videos` is present for series (episodes).
struct MetaItem: Identifiable, Decodable, Hashable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let description: String?
    let releaseInfo: String?
    let runtime: String?
    let imdbRating: String?
    let genres: [String]?
    let videos: [Video]?
    var adult: MetaPreview.AdultFlag?
}

/// An episode (series), id is `imdbId:season:episode`.
struct Video: Identifiable, Decodable, Hashable {
    let id: String
    let name: String?        // episode title, Stremio's field is `name` (`title` is a legacy alias)
    let title: String?
    let season: Int?
    let episode: Int?
    let number: Int?         // some addons number episodes via `number` instead of `episode`
    let released: String?
    let thumbnail: String?
    let overview: String?

    var episodeNumber: Int { episode ?? number ?? 0 }
    var episodeTitle: String {
        let t = (name ?? title)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty == false) ? t! : "Episode \(episodeNumber)"
    }
}

/// A playable stream. Debrid/direct streams carry `url`; torrents carry `infoHash` (need a server).
struct Stream: Identifiable, Decodable, Hashable {
    let url: String?
    let infoHash: String?
    let fileIdx: Int?
    let sources: [String]?
    let name: String?
    let title: String?
    let description: String?
    var addonName: String?              // which installed addon supplied this stream (tagged post-decode)

    enum CodingKeys: String, CodingKey { case url, infoHash, fileIdx, sources, name, title, description }

    var id: String { (url ?? infoHash ?? "") + (name ?? "") + (title ?? description ?? "") }
    /// The full detail text the addon attached (resolution, codec, HDR/DV, size, seeders, …).
    /// stremio-web shows this verbatim; addons put it in `description` (newer) or `title` (older).
    var detail: String {
        let d = (description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty && !t.isEmpty && d != t { return d + "\n" + t }   // keep both if they differ
        return d.isEmpty ? t : d
    }
    /// Short tag the addon shows (addon name + quality), e.g. "Torrentio\n1080p".
    var heading: String { (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Direct/debrid URLs play in libmpv; torrents (infoHash) play via the embedded server.
    var isPlayable: Bool { url != nil || (!PlaybackSettings.torrentsDisabled && infoHash != nil) }
    var isTorrent: Bool { url == nil && infoHash != nil }
}

/// A stream-providing addon (base URL + display name), so streams can be tagged + filtered by source.
struct StreamSource: Hashable, Sendable { let base: String; let name: String }

private struct MetasResponse: Decodable { let metas: [MetaPreview] }
private struct MetaResponse: Decodable { let meta: MetaItem }
private struct StreamsResponse: Decodable { let streams: [Stream] }

/// Talks to Stremio addons over HTTP (no core/WebKit needed). Cinemeta supplies catalogs +
/// metadata; a configurable stream addon (e.g. AIOStreams) supplies playable streams.
struct AddonClient {
    /// Default metadata addon (public).
    static let cinemeta = "https://v3-cinemeta.strem.io"

    /// Stream-providing addons (base + name) from the signed-in account, e.g. AIOStreams, Torrentio.
    var streamSources: [StreamSource] = []

    typealias TitleSearchPermit = @Sendable (String, String) -> Bool
    private(set) var titleSearch: TitleSearchPermit?

    /// Capture once at the initiating gesture. Follow-up lookups must never inherit a
    /// different viewer's settings, even when the first title or media type failed.
    @MainActor static func forTitleSearch() -> Self {
        var client = Self()
        client.titleSearch = CoreBridge.shared.captureCinemetaSearch()
        return client
    }

    private static func get<T: Decodable>(_ urlString: String, as: T.Type,
                                           current: (@MainActor @Sendable () -> Bool)? = nil) async throws -> T {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        // Some addon CDNs reject non-browser User-Agents (Cinemeta 403s the default), so present
        // a Safari-like UA, same lesson as the libmpv stream fetches.
        req.setValue("Mozilla/5.0 (Apple TV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        if let current {
            guard !Task.isCancelled, await current() else { throw CancellationError() }
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func catalog(type: String, id: String) async throws -> [MetaPreview] {
        try await Self.get("\(Self.cinemeta)/catalog/\(type)/\(id).json", as: MetasResponse.self).metas
    }

    /// Catalog from a specific installed addon (the user's own catalogs, e.g. Debridio TMDB).
    func catalog(base: String, type: String, id: String) async throws -> [MetaPreview] {
        try await Self.get("\(base)/catalog/\(type)/\(id).json", as: MetasResponse.self).metas
    }

    /// Genre-filtered catalog. Stremio's "extra" params are encoded as a path segment before
    /// `.json` (e.g. `/catalog/movie/top/genre=Comedy.json`), NOT a `?genre=` query string.
    func catalog(base: String, type: String, id: String, genre: String) async throws -> [MetaPreview] {
        let g = genre.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? genre
        return try await Self.get("\(base)/catalog/\(type)/\(id)/genre=\(g).json", as: MetasResponse.self).metas
    }

    /// Fetches items similar to a given title. Runs genre-filtered top catalogs (up to 3 genres)
    /// and, when the title looks like a series member (subtitle after a colon, or trailing number),
    /// a keyword search for the series name, all in parallel. Results are merged, deduplicated,
    /// and sorted by an effective popularity that gives franchise keyword matches a 3× boost so
    /// related entries in the same series surface above equally-popular genre-only results.
    /// In the future, if we add a TMDB API key or similar, we could use the Recommendations API.
    static func similar(type: String, excludingId: String, genres: [String], title: String) async -> [MetaPreview] {
        let genresToQuery = Array(genres.prefix(3))
        guard !genresToQuery.isEmpty else { return [] }
        let keyword = franchiseKeyword(from: title)
        let client = await Self.forTitleSearch()
        return await withTaskGroup(of: (isKeyword: Bool, items: [MetaPreview]).self) { group in
            for genre in genresToQuery {
                group.addTask {
                    let g = genre.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? genre
                    let items = (try? await get("\(cinemeta)/catalog/\(type)/top/genre=\(g).json",
                                               as: MetasResponse.self))?.metas ?? []
                    return (false, items)
                }
            }
            if let kw = keyword {
                group.addTask {
                    let items = (try? await client.search(type: type, query: kw)) ?? []
                    return (true, items)
                }
            }
            var byId: [String: MetaPreview] = [:]
            var keywordIds = Set<String>()
            var genreHits: [String: Int] = [:]   // how many of the seed's genre lists each item appeared in = shared-genre count
            var keywordItems: [MetaPreview] = []
            for await (isKeyword, items) in group {
                if isKeyword { keywordItems = items; continue }
                for item in items where item.id != excludingId {
                    byId[item.id] = item
                    genreHits[item.id, default: 0] += 1
                }
            }
            if let keyword, client.titleSearch?(type, keyword) == true {
                for item in keywordItems where item.id != excludingId {
                    byId[item.id] = item
                    keywordIds.insert(item.id)
                }
            }
            // Rank by how "like this" each result really is, not by raw popularity. A franchise (keyword)
            // match is the strongest same-series signal; then GENRE OVERLAP - a title appearing in more of
            // the seed's genre lists shares more of its genres - so a blockbuster matching only ONE genre no
            // longer outranks a title that matches all of them; popularity only breaks ties within a tier.
            let results = byId.values.sorted { a, b in
                let aKw = keywordIds.contains(a.id), bKw = keywordIds.contains(b.id)
                if aKw != bKw { return aKw }
                let aOverlap = genreHits[a.id] ?? 0, bOverlap = genreHits[b.id] ?? 0
                if aOverlap != bOverlap { return aOverlap > bOverlap }
                return (a.popularity ?? 0) > (b.popularity ?? 0)
            }
            return results
        }
    }

    /// TMDB-recommended titles as previews, key-gated and fail-soft. Resolves each recommended IMDb id
    /// to a Cinemeta meta so the results play through the engine. Returns [] when no TMDB key is set.
    static func tmdbSimilar(type: String, imdbID: String,
                            current: @escaping @MainActor @Sendable () -> Bool = { true }) async -> [MetaPreview] {
        guard !Task.isCancelled, await current() else { return [] }
        let client = AddonClient()
        return await TMDBClient.recommendations(imdbID: imdbID, type: type, current: current) { id in
            guard !Task.isCancelled, await current(),
                  let m = try? await client.meta(base: Self.cinemeta, type: type, id: id, current: current),
                  m.id == id, m.type == type, m.adult?.isAdult != true, !m.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return MetaPreview(id: id, type: type, name: m.name, poster: m.poster,
                               posterShape: nil, popularity: nil, imdbRating: m.imdbRating)
        }
    }

    /// Extracts a series keyword from a title when the title signals it belongs to a series:
    /// anything before a colon (e.g. "Title: Subtitle" → "Title"), or the base name with a
    /// trailing Arabic number stripped (e.g. "Title 3" → "Title"). Returns nil for standalone
    /// titles where a keyword search would just return the same item.
    private static func franchiseKeyword(from title: String) -> String? {
        if let colonRange = title.range(of: ":") {
            let before = title[..<colonRange.lowerBound].trimmingCharacters(in: .whitespaces)
            if !before.isEmpty { return before }
        }
        let words = title.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if let last = words.last, Int(last) != nil, words.count > 1 {
            return words.dropLast().joined(separator: " ")
        }
        return nil
    }

    func search(type: String, query: String) async throws -> [MetaPreview] {
        guard let titleSearch, !Task.isCancelled, titleSearch(type, query),
              ["movie", "series"].contains(type), !query.isEmpty,
              let q = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "\(Self.cinemeta)/catalog/\(type)/top/search=\(q).json") else { throw CancellationError() }
        let response = try await AddonURLGuard.fetch(url, context: .xperienceCatalog,
            followRedirects: false, permitted: { titleSearch(type, query) })
        guard !Task.isCancelled, response.finalURL == url, titleSearch(type, query) else { throw CancellationError() }
        return try JSONDecoder().decode(MetasResponse.self, from: response.data).metas.filter { titleSearch($0.type, query) }
    }

    func meta(type: String, id: String) async throws -> MetaItem {
        try await meta(base: Self.cinemeta, type: type, id: id)
    }

    /// Metadata from a specific addon base, lets us resolve titles from whichever meta addon owns
    /// the id (Cinemeta `tt…`, TMDB `tmdb:…`, Kitsu `kitsu:…`), not just Cinemeta.
    func meta(base: String, type: String, id: String,
              current: (@MainActor @Sendable () -> Bool)? = nil) async throws -> MetaItem {
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await Self.get("\(base)/meta/\(type)/\(safeId).json", as: MetaResponse.self, current: current).meta
    }

    /// Streams for a movie (`videoId == imdbId`) or episode (`imdbId:season:episode`), aggregated
    /// across the account's stream addons. Each stream is tagged with the addon that supplied it so
    /// the UI can show the source and offer a per-addon filter. Fetched in parallel.
    func streams(type: String, videoId: String) async -> [Stream] {
        // Fetch every addon in parallel, but REASSEMBLE in the user's addon order (by source index),
        // not in completion order, so the sources they prioritised appear first.
        let sources = streamSources
        return await withTaskGroup(of: (Int, [Stream]).self) { group in
            for (i, source) in sources.enumerated() {
                group.addTask {
                    guard let r = try? await Self.get("\(source.base)/stream/\(type)/\(videoId).json",
                                                      as: StreamsResponse.self) else { return (i, []) }
                    return (i, r.streams.map { var s = $0; s.addonName = source.name; return s })
                }
            }
            var buckets = [[Stream]](repeating: [], count: sources.count)
            for await (i, chunk) in group { buckets[i] = chunk }
            return buckets.flatMap { $0 }
        }
    }

    var hasStreamAddon: Bool { !streamSources.isEmpty }
}
