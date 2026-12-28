import Foundation

/// Actions use one canonical catalogue identity. A video ID can prove a coordinate, never a title.
struct TrackerRatingTarget: Equatable, Sendable, Hashable {
    let imdb: String?
    let tmdb: Int?
    let isSeries: Bool
    let season: Int?
    let episode: Int?
    var isEpisode: Bool { episode != nil }

    init?(catalogID: String, type: String, season: Int? = nil, episode: Int? = nil) {
        guard type == "series" || type == "movie", catalogID.utf8.count <= 32 else { return nil }
        isSeries = type == "series"
        if season != nil || episode != nil {
            guard isSeries, let season, let episode,
                  (0...9999).contains(season), (1...99999).contains(episode) else { return nil }
        }
        self.season = season
        self.episode = episode
        if catalogID.hasPrefix("tt") {
            let digits = catalogID.utf8.dropFirst(2)
            guard (7...10).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }),
                  digits.contains(where: { $0 != 48 }) else { return nil }
            imdb = catalogID
            tmdb = nil
        } else {
            let parts = catalogID.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.first == "tmdb",
                  parts.count == 2 || (parts.count == 3 && parts[1] == (isSeries ? "tv" : "movie")),
                  let tail = parts.last, let id = Int(tail), id > 0, id <= Int32.max,
                  String(id) == tail else { return nil }
            imdb = nil
            tmdb = id
        }
    }

    func matches(videoID: String, rows: [(String, Int?, Int?, Bool)]) -> Bool {
        guard let season, let episode, !videoID.isEmpty, videoID.utf8.count <= 256,
              !videoID.contains(where: { $0.isWhitespace || $0 == "/" }) else { return false }
        if videoID.hasPrefix("tt") || videoID.hasPrefix("tmdb") {
            let suffix = ":\(season):\(episode)"
            guard videoID.hasSuffix(suffix),
                  let parent = Self(catalogID: String(videoID.dropLast(suffix.count)), type: "series"),
                  parent.imdb == imdb, parent.tmdb == tmdb else { return false }
        }
        let matching = rows.filter { $0.0 == videoID || ($0.1 == season && $0.2 == episode) }
        guard matching.count == 1, let row = matching.first else { return false }
        return row.0 == videoID && row.1 == season && row.2 == episode && row.3
    }
}

struct TrackerChange: Sendable, Equatable {
    enum Service: Sendable { case trakt, simkl }
    enum Action: Sendable, Equatable { case rate(Int), remove, drop }
    let service: Service
    let target: TrackerRatingTarget
    let action: Action
    var score: Int? { if case let .rate(value) = action { return value }; return nil }

    init?(_ service: Service, _ target: TrackerRatingTarget, _ action: Action) {
        switch action {
        case .rate(let value):
            guard (1...10).contains(value), !target.isEpisode || service == .trakt else { return nil }
        case .remove:
            // A nested episode removal could remove the show's score. No episode-specific id is available.
            guard !target.isEpisode else { return nil }
        case .drop:
            guard service == .simkl, target.isSeries, !target.isEpisode else { return nil }
        }
        self.service = service
        self.target = target
        self.action = action
    }

    func traktItems(at date: Date) -> TraktRatingItems? {
        guard service == .trakt else { return nil }
        let ids = TraktIDs(imdb: target.imdb, tmdb: target.tmdb)
        let stamp = score == nil ? nil : TraktRatedAt.string(from: date)
        if let season = target.season, let episode = target.episode, let score {
            var show = TraktRatedShow(ids: ids)
            show.seasons = [.init(number: season, episodes: [.init(number: episode, rating: score)])]
            return TraktRatingItems(shows: [show])
        }
        return target.isSeries
            ? TraktRatingItems(shows: [.init(ids: ids, rating: score, ratedAt: stamp)])
            : TraktRatingItems(movies: [.init(ids: ids, rating: score, ratedAt: stamp)])
    }

    func simklItems(at date: Date) -> SIMKLRatingItems? {
        guard service == .simkl, action != .drop else { return nil }
        let ids = SIMKLIDs(imdb: target.imdb, tmdb: target.tmdb)
        let stamp = score == nil ? nil : SIMKLRatedAt.string(from: date)
        return target.isSeries
            ? SIMKLRatingItems(shows: [.init(ids: ids, rating: score, ratedAt: stamp)])
            : SIMKLRatingItems(movies: [.init(ids: ids, rating: score, ratedAt: stamp)])
    }

    var dropItems: SIMKLSyncItems? {
        guard action == .drop else { return nil }
        let ids = SIMKLIDs(imdb: target.imdb, tmdb: target.tmdb)
        return SIMKLSyncItems(shows: [.init(ids: ids, to: SIMKLListStatus.dropped.rawValue)])
    }

    /// HTTP success can include misses. Require one positive result for only the selected operation.
    func confirms(_ status: Int, _ bytes: Data) -> Bool {
        typealias Object = OwnerHistoryExactJSON.Object
        let bucket = target.isEpisode ? "episodes" : (target.isSeries ? "shows" : "movies")
        let result = action == .remove ? "deleted" : "added"
        let kinds: Set<String> = service == .trakt ? ["movies", "shows", "seasons", "episodes"] : ["movies", "shows"]
        let validStatus = service == .trakt && action == .remove ? status == 200 :
            (status == 201 || (service == .simkl && score != nil && status == 200))
        guard validStatus, let receipt = try? Object(bytes),
              Set(receipt.fields.keys) == [result, "not_found"],
              let misses = try? Object(receipt.required("not_found")), misses[bucket] != nil,
              misses.fields.allSatisfy({ kinds.contains($0.key) && (try? OwnerHistoryExactJSON.array($0.value))?.isEmpty == true }),
              let applied = try? Object(receipt.required(result)) else { return false }

        if service == .simkl {
            guard Set(misses.fields.keys) == kinds, kinds.isSubset(of: applied.fields.keys) else { return false }
        }

        func matched(_ row: Object) -> Bool {
            guard let ids = try? Object(row.required("ids")) else { return false }
            if row["type"] != nil, (try? row.text("type")) != (target.isSeries ? "show" : "movie") { return false }
            if let imdb = target.imdb { return (try? ids.text("imdb")) == imdb }
            guard let tmdb = target.tmdb else { return false }
            return ids["tmdb"] == Data(String(tmdb).utf8) || (try? ids.text("tmdb")) == String(tmdb)
        }
        func single(_ key: String) -> Object? {
            guard let values = try? OwnerHistoryExactJSON.array(applied.required(key)),
                  values.count == 1 else { return nil }
            return try? Object(values[0])
        }
        if action == .drop {
            guard applied.fields.allSatisfy({ $0.key == "shows" ||
                ($0.key == "movies" && (try? OwnerHistoryExactJSON.array($0.value))?.isEmpty == true) }),
                  let show = single("shows"), matched(show), (try? show.text("type")) == "show",
                  (try? show.text("to")) == SIMKLListStatus.dropped.rawValue else { return false }
            return true
        }
        guard applied[bucket] == Data("1".utf8) else { return false }
        for (key, value) in applied.fields where key != bucket {
            if service == .simkl, let score, key == "statuses" {
                guard let item = single(key), let request = try? Object(item.required("request")), matched(request),
                      request["rating"] == Data(String(score).utf8), let response = try? Object(item.required("response")),
                      let state = try? response.text("status"), SIMKLListStatus(rawValue: state) != nil else { return false }
            } else if !kinds.contains(key) || value != Data("0".utf8) {
                return false
            }
        }
        return service != .simkl || score == nil || applied["statuses"] != nil
    }
}
