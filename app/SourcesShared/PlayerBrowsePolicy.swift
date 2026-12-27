import Foundation

/// The scroll anchor is deliberately independent of focus. Opening a sheet on
/// touch or scrolling it into place must never reveal an unwatched episode.
struct PlayerBrowsePolicy {
    struct Episode: Identifiable, Equatable {
        let id: String
        let season: Int
        let number: Int
        let thumbnail: String?
        let overview: String?
        let released: Date?
    }

    enum Row: String, Hashable { case episodes, seasons, collection, related }

    struct Cell: Hashable {
        let row: Row
        let index: Int
        var key: String { "browse.\(row.rawValue).\(index)" }
    }

    let episodes: [Episode]
    let id = UUID()
    let seasons: [Int]
    let current: String
    let anchor: Int?
    private(set) var focus: Cell?
    private(set) var navigated = false
    private(set) var episodeStart: Int?
    private(set) var seasonJump = 0
    private(set) var activeSeason: Int?
    private let starts: [Int: Int]
    private let watched: Set<String>
    private let protect: Bool

    init(ordered: [Episode], current: String, watched: Set<String>, protect: Bool, now: Date) {
        self.current = current
        self.watched = watched
        self.protect = protect
        // A provider can repeat an ID at another coordinate. Never turn such
        // an ambiguous row into a new target, or infer an automatic successor.
        var ids = Set<String>()
        var repeated = Set<String>()
        for episode in ordered where !ids.insert(episode.id).inserted { repeated.insert(episode.id) }
        let rows = ordered.filter { !$0.id.isEmpty && !repeated.contains($0.id) && $0.season >= 0 && $0.number >= 0 }
        episodes = rows
        var first = [Int: Int]()
        var numbers = [Int]()
        for (index, episode) in rows.enumerated() where first[episode.season] == nil {
            first[episode.season] = index
            numbers.append(episode.season)
        }
        starts = first
        seasons = numbers
        let index = rows.firstIndex { $0.id == current }
        if let index, index + 1 < rows.count, (rows[index + 1].released ?? .distantPast) <= now {
            anchor = index + 1
        } else {
            anchor = index ?? rows.indices.first
        }
        episodeStart = anchor
        activeSeason = anchor.map { rows[$0].season }
    }

    static func publicID(_ raw: String, type: String) -> Bool {
        guard raw.utf8.count <= 32, type == "movie" || type == "series" else { return false }
        let kind = type == "movie" ? "movie" : "tv"
        return raw.range(of: #"\A(tt[0-9]{5,12}|(?:tmdb(?::\#(kind))?|kitsu|tvdb):[1-9][0-9]{0,11})\z"#,
                         options: .regularExpression) != nil
    }

    /// TMDB movie and TV numbers overlap. Qualify the short form only for comparison.
    static func comparisonID(_ id: String, type: String) -> String {
        guard id.hasPrefix("tmdb:") else { return id }
        let number = id.dropFirst(5)
        guard !number.contains(":") else { return id }
        let kind = type == "movie" ? "movie" : "tv"
        return "tmdb:\(kind):\(number)"
    }

    /// Saved orders keep only titles and IDs. Reuse already returned movie artwork
    /// without changing a card's identity or looking up each entry separately.
    static func addingMoviePosters(to movies: [MetaPreview], from candidates: [MetaPreview]) -> [MetaPreview] {
        guard !candidates.isEmpty else { return movies }
        var missing = Set<String>()
        for movie in movies where movie.type == "movie" && movie.poster == nil && publicID(movie.id, type: "movie") {
            missing.insert(comparisonID(movie.id, type: "movie"))
        }
        guard !missing.isEmpty else { return movies }
        var posters = [String: String]()
        for item in candidates where item.type == "movie" && item.id.utf8.count <= 32 {
            let key = comparisonID(item.id, type: "movie")
            guard missing.contains(key), let url = ArtworkFallbackPolicy.candidates([item.poster]).first else { continue }
            posters[key] = url
            missing.remove(key)
            if missing.isEmpty { break }
        }
        guard !posters.isEmpty else { return movies }
        return movies.map { item in
            guard item.type == "movie", item.poster == nil,
                  let poster = posters[comparisonID(item.id, type: "movie")] else { return item }
            return MetaPreview(id: item.id, type: item.type, name: item.name, poster: poster,
                               posterShape: item.posterShape, popularity: item.popularity)
        }
    }

    static func related(_ items: [MetaPreview], excluding excluded: Set<String>, type: String) -> [MetaPreview] {
        var seen = Set(excluded.map { comparisonID($0, type: type) })
        var results = [MetaPreview]()
        for item in items where !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            publicID(item.id, type: item.type) && seen.insert(comparisonID(item.id, type: item.type)).inserted {
            results.append(item)
            if results.count == 24 { break }
        }
        return results
    }

    /// Keep the player's navigation order. A fresh date takes precedence, but
    /// a missing date never clears a restriction on a launch episode.
    static func enriched(_ ordered: [Episode], refreshed: [Episode], launch: [Episode]) -> [Episode] {
        guard !refreshed.isEmpty else { return ordered }
        let fresh = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let originals = Dictionary(launch.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ordered.map { row in
            guard let newer = fresh[row.id], row.season == newer.season, row.number == newer.number else { return row }
            let old = originals[row.id]
            return Episode(id: row.id, season: row.season, number: row.number,
                           thumbnail: newer.thumbnail ?? old?.thumbnail, overview: newer.overview ?? old?.overview,
                           released: newer.released ?? old?.released)
        }
    }

    func concealed(_ index: Int) -> Bool {
        guard episodes.indices.contains(index) else { return true }
        let id = episodes[index].id
        return protect && id != current && !watched.contains(id) && focus != Cell(row: .episodes, index: index)
    }

    /// A nil rail identifies a vertical scroll of the whole drawer.
    func clearsPreview(onDragIn rail: Row?, focusedInput: Bool) -> Bool {
        !focusedInput && focus?.row == .episodes && (rail == nil || rail == .episodes)
    }

    static func teaser(_ raw: String?) -> String {
        guard let raw else { return "" }
        let words = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(maxSplits: 5, whereSeparator: \.isWhitespace)
        let prefix = words.prefix(5).joined(separator: " ")
        // Keep an unbroken script or a single very long token short, too.
        let clipped = String(prefix.prefix(56))
        return words.count > 5 || clipped.count < prefix.count ? clipped + "…" : clipped
    }

    mutating func focus(_ cell: Cell?, seed: Bool = false) {
        if !seed { navigated = true }
        if let cell, cell.row == .episodes, episodes.indices.contains(cell.index) {
            activeSeason = episodes[cell.index].season
            episodeStart = cell.index
        }
        focus = cell
    }

    mutating func jump(to season: Int, focusEpisode: Bool) {
        guard let first = starts[season] else { return }
        let target = anchor.flatMap { episodes[$0].season == season ? $0 : nil } ?? first
        seasonJump += 1
        activeSeason = season
        episodeStart = target
        focus(focusEpisode ? Cell(row: .episodes, index: target) : nil)
    }

    /// Never retarget the next remote Select when a delayed catalogue
    /// refresh inserts earlier episodes or another season.
    mutating func restoreRemoteSelection(from previous: Self) -> Bool {
        guard previous.navigated else { return true }
        guard let cell = previous.focus else { focus(nil); return true }
        switch cell.row {
        case .episodes:
            let old = previous.episodes[cell.index]
            guard let index = episodes.firstIndex(where: {
                $0.id == old.id && $0.season == old.season && $0.number == old.number
            }) else { return false }
            focus(Cell(row: .episodes, index: index))
        case .seasons:
            guard seasons.count > 1, let index = seasons.firstIndex(of: previous.seasons[cell.index]) else { return false }
            focus(Cell(row: .seasons, index: index))
        case .related, .collection:
            // The menu retains the exact ordered title lists for the refreshed drawer.
            focus(cell)
        }
        return true
    }

    /// Vertical movement visits only populated rows. An Up from the first
    /// returns to the transport controls. Horizontal movement never wraps.
    mutating func move(horizontal dx: Int, vertical dy: Int, counts: [(Row, Int)]) -> Bool {
        let rows = counts.filter { $0.1 > 0 }
        guard !rows.isEmpty else { return dy >= 0 }
        var position = rows.firstIndex { $0.0 == focus?.row } ?? 0
        if dy < 0 && position == 0 { return false }
        position = min(rows.count - 1, max(0, position + dy))
        let (row, count) = rows[position]
        let first: Int
        if let focus, focus.row == row { first = focus.index + dx }
        else if row == .episodes { first = episodeStart ?? 0 }
        else if row == .seasons { first = activeSeason.flatMap { seasons.firstIndex(of: $0) } ?? 0 }
        else { first = 0 }
        focus(Cell(row: row, index: min(count - 1, max(0, first))), seed: dx == 0 && dy == 0)
        return true
    }
}
