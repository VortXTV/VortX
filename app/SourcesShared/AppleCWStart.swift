import Foundation

/// Keep the press bound to the history row, independent of any locally remembered transport.
struct AppleCWCard: Hashable {
    let id: String
    let type: String
    let videoID: String?
    let seconds: Double?
    let upNext: Bool

    struct Target: Equatable {
        let id: String
        let seconds: Double?
        let episode: AppleCWSeriesEpisode?
    }

    /// Both remembered labels use the ranking scale. A measured height is already in lines.
    static func minimumHeight(savedRank: Int?, chosenRank: Int?, measuredHeight: Int?) -> Int {
        func lines(_ rank: Int?) -> Int { rank == 4000 ? 2160 : (rank ?? 0) }
        return max(lines(savedRank), lines(chosenRank), measuredHeight ?? 0)
    }

    /// Check a known expiry again at presentation. A provider may issue a short-lived
    /// link even while the local request is still in its retention window.
    static func permitsPlaybackURL(_ url: URL, now: Date = Date()) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return false }
        let fields = parts.queryItems ?? []
        let hasSeason = fields.contains {
            ["s", "season"].contains($0.name.lowercased()) && (0...9999).contains(Int($0.value ?? "") ?? -1)
        }
        for key in fields where ["expires", "expire", "expiry", "exp", "e"].contains(key.name.lowercased()) {
            guard let value = key.value, let raw = Int64(value), raw > 0 else { return false }
            // In a season/episode pair the short e is a coordinate. Check every other deadline.
            if hasSeason && key.name.lowercased() == "e" && raw <= 999_999 { continue }
            guard TimeInterval(raw > 10_000_000_000 ? raw / 1000 : raw) > now.timeIntervalSince1970 else { return false }
        }
        return true
    }

    static func isMovieVideo(_ video: String, season: Int?, episode: Int?) -> Bool {
        season == nil && episode == nil && !video.isEmpty
            && !EpisodePlaybackIdentity.isEpisodicContext(type: "movie", season: nil, episode: nil, videoID: video)
    }

    static func isMovieLabel(_ text: String?) -> Bool {
        text?.range(of: #"(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]*e[0-9]{1,4}|[0-9]{1,2}x[0-9]{2,3})(?![0-9])"#,
                    options: .regularExpression) == nil
    }

    /// A signed link can rotate without changing its filename. A declared episode pair must
    /// still identify this episode. Long e values are expiry timestamps, not episode numbers.
    private static func permitsCoordinates(_ fields: [URLQueryItem], season: Int?, episode: Int?) -> Bool {
        let seasons = fields.filter { ["s", "season"].contains($0.name.lowercased()) }
        guard !seasons.isEmpty else { return true }
        let episodes = fields.filter {
            let key = $0.name.lowercased()
            return key == "episode" || (key == "e" && (Int64($0.value ?? "") ?? -1) <= 999_999)
        }
        guard !episodes.isEmpty else { return true }
        guard seasons.count == 1, episodes.count == 1, let season, let episode,
              season >= 0, episode > 0 else { return false }
        return Int(seasons[0].value ?? "") == season && Int(episodes[0].value ?? "") == episode
    }

    /// Inspect only declared coordinates and member names. Never use provider tokens as file evidence.
    static func permitsMediaLocation(_ url: URL?, season: Int?, episode: Int?, filename: String? = nil) -> Bool {
        guard let url else { return true }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              permitsCoordinates(parts.queryItems ?? [], season: season, episode: episode),
              permitsMedia(url.path, season: season, episode: episode, filename: filename) else { return false }
        for field in parts.queryItems ?? [] where ["filename", "file", "path", "name"].contains(field.name.lowercased()) {
            let value = field.value?.replacingOccurrences(of: "+", with: " ")
            guard permitsMedia(value, season: season, episode: episode, filename: filename) else { return false }
        }
        return true
    }

    /// Direct rows can carry explicit contradictions in a parent folder or a file
    /// name. Reuse the provider member checks without requiring a labelled path.
    static func permitsMedia(_ value: String?, season: Int?, episode: Int?, filename: String? = nil) -> Bool {
        guard let value else { return true }
        let path = value.removingPercentEncoding ?? value
        let file = DebridFile(id: 0, name: path, shortName: "", size: 0, mimetype: nil)
        guard !file.isSample,
              path.range(of: #"(?i)\.(?:torrent|nzb|rar|zip|7z|tar|tgz)\s*$"#, options: .regularExpression) == nil,
              path.range(of: #"(?i)(?:^|[\\/._ -])trailers?(?:[ ._-]*(?:[0-9]+p?|official))?(?:\.[a-z0-9]{2,5})?(?=$|[\\/])"#,
                         options: .regularExpression) == nil else { return false }
        guard let season, let episode else { return isMovieLabel(path) }
        if let field = path.range(of: #"(?i)(?:^|[\\/._ -])ep(?:isode)?[ ._-]*[0-9]{1,4}(?![0-9])"#,
                                  options: .regularExpression),
           Int(path[field].filter(\.isNumber)) != episode { return false }
        let expected = DebridEpisode(season: season, episode: episode, sourceFilename: filename)
        return DebridResolve.episodeMatches(file, episode: expected, directRow: true)
    }

    private func agrees(_ video: String, season: Int?, episode: Int?) -> Bool {
        guard !id.isEmpty, !video.isEmpty, video != id,
              let season, season >= 0, let episode, episode > 0 else { return false }
        // Inventory can supply opaque episode keys. A structured key cannot contradict its owner.
        let parts = video.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 3, let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]),
           !(video.hasPrefix("kitsu:") && parts.count == 3) {
            let head = parts.dropLast(2).joined(separator: ":")
            guard s == season, e == episode else { return false }
            if head == id { return true }
            // Different catalogue namespaces can only be joined by the selected metadata.
            let sameProvider = parts.first == id.split(separator: ":").first
                || (video.hasPrefix("tt") && id.hasPrefix("tt"))
            if sameProvider || !id.contains(":") && !video.hasPrefix("tt") { return false }
        }
        if video.hasPrefix("tt") || video.hasPrefix("tmdb:") || video.hasPrefix("kitsu:") {
            let prefix = video.hasPrefix("tt") ? 1 : 2
            let head = parts.prefix(prefix).joined(separator: ":")
            if id.split(separator: ":").first == parts.first || (video.hasPrefix("tt") && id.hasPrefix("tt")) {
                guard head == id else { return false }
            }
            if video.hasPrefix("kitsu:"), parts.count == 3 { return Int(parts[2]) == episode }
            return parts.count == prefix + 2 && Int(parts[prefix]) == season && Int(parts[prefix + 1]) == episode
        }
        return true
    }

    func matches(type storedType: String, videoID storedID: String, season: Int?, episode: Int?) -> Bool {
        guard !upNext, !id.isEmpty, storedType == type, let seconds, seconds.isFinite, seconds >= 0 else { return false }
        if type == "series" {
            return videoID == storedID && agrees(storedID, season: season, episode: episode)
        }
        guard type == "movie", storedID == (videoID ?? id),
              Self.isMovieVideo(storedID, season: season, episode: episode) else { return false }
        return storedID == id || (!storedID.hasPrefix("tt") && !storedID.hasPrefix("tmdb:"))
    }

    /// For Up next, walk the ordered inventory one verified step at a time. A gap, an
    /// unreleased episode or a missing successor cannot authorize replaying the finished one.
    func target(in rows: [AppleCWSeriesEpisode], unavailable: Set<String> = [], watched: Set<String> = []) -> Target? {
        guard !id.isEmpty, let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if type == "movie" {
            guard !upNext, videoID == nil || videoID == id,
                  Self.isMovieVideo(id, season: nil, episode: nil) else { return nil }
            return Target(id: id, seconds: seconds, episode: nil)
        }
        guard type == "series", let videoID,
              let inventory = AppleCWSeriesInventory(raw: rows, authority: .launch),
              let index = inventory.index(of: videoID) else { return nil }
        let previous = inventory.ordered[index]
        guard agrees(previous.id, season: previous.season, episode: previous.episode),
              !unavailable.contains(previous.id) else { return nil }
        if !upNext && !(seconds == 0 && watched.contains(videoID)) {
            guard rows.filter({ $0.season == previous.season && $0.episode == previous.episode }).count == 1 else { return nil }
            return Target(id: previous.id, seconds: seconds, episode: previous)
        }
        let ordered = inventory.ordered.map { (id: $0.id, season: Optional($0.season), episode: Optional($0.episode)) }
        for i in inventory.ordered.indices.dropFirst(index + 1) {
            let next = inventory.ordered[i]
            guard agrees(next.id, season: next.season, episode: next.episode),
                  !unavailable.contains(next.id),
                  WatchedRelease.isSuccessor(next.id, after: ordered[i - 1].id, in: ordered) else { return nil }
            if !watched.contains(next.id) { return Target(id: next.id, seconds: nil, episode: next) }
        }
        return nil
    }
}
