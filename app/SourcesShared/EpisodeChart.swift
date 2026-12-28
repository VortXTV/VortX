import Foundation

/// A read-only projection of the series already on Detail. The chart never needs a title,
/// synopsis, thumbnail or playback offset for an episode.
enum EpisodeChart {
    struct Scope: Equatable, Sendable {
        let viewer: String
        let request: RatingRequestKey

        init(title: String, viewer: String) {
            self.viewer = viewer
            request = RatingRequestKey(id: title, type: "series")
        }
    }

    /// Keep only the headline scores returned by the ordinary, visible-season requests.
    /// This lives on the detail page, so it cannot seed a different title, account or endpoint.
    struct Scores {
        private var owner: Scope?
        private var seasons: [Int: [Int: Double]] = [:]

        mutating func record(_ result: [Int: EpisodeScores], season: Int, scope: Scope) {
            if owner != scope { owner = scope; seasons = [:] }
            let valid = result.compactMapValues { EpisodeNavigator.rating($0.headline) }
            seasons[season] = valid.isEmpty ? nil : valid
        }

        func values(in scope: Scope) -> [Int: [Int: Double]] {
            scope == owner ? seasons : [:]
        }
    }

    struct Input: Equatable, Sendable {
        let title: String
        let videos: [CoreVideo]
        let watched: Set<String>?
        let spoilerSafe: Bool
        let ratings: [Int: [Int: Double]]
    }

    struct Target: Equatable, Sendable {
        let title: String
        let videoID: String
        let season: Int
        let episode: Int

        /// Recheck both ways after closing the sheet. Neither a replacement ID at the
        /// coordinate nor the same ID at another coordinate is an acceptable substitute.
        func isCurrent(title: String, videos: [CoreVideo], now: Date = Date()) -> Bool {
            guard self.title == title,
                  Coordinate(season: season, episode: episode).accepts(videoID, title: title) else { return false }
            var found = false
            for video in videos where video.id == videoID || (video.season == season && video.episode == episode) {
                guard !found, video.id == videoID, video.season == season, video.episode == episode,
                      ReleaseAgenda.episodeHasAired(video.released, now: now) else { return false }
                found = true
            }
            return found
        }
    }

    enum Detail: Equatable, Sendable {
        case score(Double), unrated, hidden, upcoming, unavailable
    }

    struct Cell: Sendable {
        let number: Int
        let detail: Detail
        var watched: Bool?
        var undated = false
        var target: Target?
    }

    struct Season: Identifiable, Sendable {
        let id: Int
        let cells: [Cell]
        let watchedCount: Int?
        let listedCount: Int

        // Page by occupied cells. One stray high episode number cannot create empty pages.
        static let pageSize = 12
        var pageCount: Int { (cells.count + Self.pageSize - 1) / Self.pageSize }

        func page(_ index: Int) -> ArraySlice<Cell> {
            guard (0..<pageCount).contains(index) else { return [] }
            let start = index * Self.pageSize
            return cells[start..<min(start + Self.pageSize, cells.count)]
        }
    }

    private struct Coordinate: Hashable {
        let season: Int
        let episode: Int

        /// IDs are opaque unless they use a known catalogue format or append two
        /// numeric coordinates to the exact title ID. Different catalogues may name
        /// the same series, so compare the series number only within one namespace.
        func accepts(_ id: String, title: String) -> Bool {
            guard !title.isEmpty, !id.isEmpty, id != title, season >= 0, episode >= 0,
                  id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  id.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            func decimal(_ part: Substring) -> Bool {
                !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
            }
            func parts(_ raw: String) -> (kind: String, head: Substring, tail: ArraySlice<Substring>)? {
                var fields = raw.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)[...]
                if fields.first?.lowercased() == "imdb", fields.dropFirst().first?.lowercased().hasPrefix("tt") == true {
                    fields.removeFirst()
                }
                let first = fields.removeFirst()
                let kind = first.lowercased()
                if kind.hasPrefix("tt"), first.dropFirst(2).first?.isNumber == true {
                    return ("tt", first.dropFirst(2), fields)
                }
                guard ["tmdb", "kitsu", "tvdb", "anilist", "mal", "anidb"].contains(kind),
                      !fields.isEmpty else { return nil }
                if kind == "tmdb", let type = fields.first, ["tv", "series", "show"].contains(type.lowercased()) {
                    fields.removeFirst()
                }
                let head = fields.popFirst() ?? ""
                return (kind, head, fields)
            }
            guard let video = parts(id) else {
                guard id.hasPrefix(title + ":") else { return true }
                let pair = id.dropFirst(title.count + 1).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                guard pair.count == 2, pair.allSatisfy(decimal) else { return true }
                return Int(pair[0]) == season && Int(pair[1]) == episode
            }
            guard decimal(video.head), video.tail.allSatisfy(decimal), let last = video.tail.last,
                  Int(last) == episode else { return false }
            if let parent = parts(title), parent.kind == video.kind {
                guard parent.head == video.head, parent.tail.isEmpty else { return false }
            }
            if video.kind == "kitsu", video.tail.count == 1 { return true }
            return video.tail.count == 2 && video.tail.first.flatMap { Int($0) } == season
        }
    }

    static func rows(_ input: Input, now: Date) throws -> [Season] {
        try Task.checkCancellation()
        var ids = Set<String>(), repeated = Set<String>()
        var entries = [Coordinate: CoreVideo]()
        var conflicts = Set<Coordinate>()
        for video in input.videos {
            try Task.checkCancellation()
            // Even a partial record can make an otherwise valid scroll/focus ID ambiguous.
            if !ids.insert(video.id).inserted { repeated.insert(video.id) }
            guard let season = video.season, season >= 0, let episode = video.episode, episode >= 0 else { continue }
            let key = Coordinate(season: season, episode: episode)
            if entries.updateValue(video, forKey: key) != nil { conflicts.insert(key) }
        }

        var grouped = [Int: [Cell]]()
        for (key, video) in entries {
            try Task.checkCancellation()
            let number = key.episode
            guard !conflicts.contains(key), !repeated.contains(video.id),
                  key.accepts(video.id, title: input.title) else {
                grouped[key.season, default: []].append(Cell(number: number, detail: .unavailable))
                continue
            }
            let date = ReleaseAgenda.automaticEpisodeDate(video.released)
            if let date, date > now {
                grouped[key.season, default: []].append(Cell(number: number, detail: date == .distantFuture ? .unavailable : .upcoming))
                continue
            }
            let watched = input.watched?.contains(video.id)
            let detail: Detail
            if input.spoilerSafe && watched != true {
                // Hide both the value and the presence of any score, even while focused.
                detail = .hidden
            } else if let rating = EpisodeNavigator.rating(input.ratings[key.season]?[number]) {
                detail = .score(rating)
            } else {
                detail = .unrated
            }
            let target = Target(title: input.title, videoID: video.id, season: key.season, episode: number)
            grouped[key.season, default: []].append(Cell(number: number, detail: detail, watched: watched,
                                                       undated: date == nil, target: target))
        }
        return try grouped.keys.sorted().map { season in
            try Task.checkCancellation()
            let cells = grouped[season, default: []].sorted { $0.number < $1.number }
            return Season(id: season, cells: cells,
                          watchedCount: input.watched == nil ? nil : cells.lazy.filter { $0.watched == true }.count,
                          listedCount: cells.lazy.filter { $0.target != nil }.count)
        }
    }
}
