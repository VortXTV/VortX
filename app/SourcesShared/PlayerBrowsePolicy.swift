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
        var title: String? = nil
    }

    enum Row: String, Hashable { case mini, episodes, navigator, seasons, home, collection, related }

    struct Appearance {
        let reduceMotion: Bool
        var opaque = false

        var tintOpacity: Double { opaque ? 1 : 0.25 }
        var enter: Double { reduceMotion ? 0 : 0.42 }
        var exit: Double { reduceMotion ? 0 : 0.26 }
        var focus: Double { reduceMotion ? 0 : 0.28 }
        var scroll: Double { reduceMotion ? 0 : 0.35 }
    }

    struct Layout {
        let row: Row
        let landscapeCards: Bool
        let remote: Bool
        let viewport: CGFloat
        var posterWidth: CGFloat?
        var customRadius: CGFloat?

        var landscape: Bool { row == .episodes || landscapeCards }
        private var spacious: Bool { viewport >= 960 }
        var width: CGFloat {
            if !landscape { return posterWidth ?? (remote ? 200 : (spacious ? 224 : 168)) }
            if remote { return 390 } // Match the Home rail.
            if spacious { return 264 }
            // Leave both outlines visible on a phone in portrait. Avoid huge cards
            // when rotated and tiny previews in the narrower docked player.
            return max(152, min(192, (viewport - 2 * (leading + gutter)) / 2))
        }
        var height: CGFloat { width * (landscape ? 9.0 / 16 : 1.5) }
        var cornerRadius: CGFloat { customRadius ?? (remote ? 26 : (spacious ? 19 : 16)) }
        var leading: CGFloat { remote ? 66 : 18 }
        var focusScale: CGFloat { remote ? 1.055 : 1.04 }
        var lift: CGFloat { remote ? 6 : 3 }
        var gutter: CGFloat { remote ? 21 : (spacious ? 14 : 10) }
        var headroom: CGFloat { row == .navigator ? 12 : (remote ? 28 : (spacious ? 19 : 15)) }

        // Each scroll target carries its own focus gutter on both sides.
        // Reserve the rest of the viewport only for a deliberate leading anchor.
        func trailingInset(alignFirst: Bool) -> CGFloat {
            max(leading - gutter, alignFirst ? viewport - leading - width - gutter : 0)
        }
    }

    /// The first successful image wins. A failed landscape request must still leave
    /// the original poster available, without sending a local identifier to lookup.
    struct Artwork: Equatable {
        let landscape: Bool
        let still: String?
        let id: String?
        let type: String
        let posters: [String?]

        @MainActor func load<Image>(backdrop: (String, String) async -> String?,
                                    image: (String) async -> Image?) async -> Image? {
            if landscape {
                if let frame = await ArtworkFallbackPolicy.firstAvailable(ArtworkFallbackPolicy.candidates([still]), load: image) {
                    return frame
                }
                if !Task.isCancelled, let id, PlayerBrowsePolicy.publicID(id, type: type),
                   let wide = await backdrop(id, type),
                   let result = await ArtworkFallbackPolicy.firstAvailable(ArtworkFallbackPolicy.candidates([wide]), load: image) {
                    return result
                }
            }
            return await ArtworkFallbackPolicy.firstAvailable(ArtworkFallbackPolicy.candidates(posters), load: image)
        }
    }

    /// One physical Select can open a title or present its menu, never both.
    /// The target includes the drawer ID, focus and recommendation revision.
    struct RecommendationPress {
        enum Action { case open, menu }
        private var target: String?
        mutating func begin(_ identity: String) { target = identity }
        mutating func cancel() { target = nil }
        mutating func finish(current: String?, held: Bool) -> Action? {
            defer { cancel() }
            guard let target, target == current else { return nil }
            return held ? .menu : .open
        }
    }

    struct Cell: Hashable {
        let row: Row
        let index: Int
        var key: String { "browse.\(row.rawValue).\(index)" }
    }

    private let ordered: [Episode]
    private let originalIndex: [String: Int]
    private(set) var episodes: [Episode]
    private let sectionsBySeason: [Int: [EpisodeNavigator.Section]]
    private(set) var navigation = EpisodeNavigator()
    private(set) var navigationRevision = 0
    private(set) var episodeSearchID: UUID?
    var sections: [EpisodeNavigator.Section] { activeSeason.flatMap { sectionsBySeason[$0] } ?? [] }
    var canNavigate: Bool { ordered.count > 1 }
    let id = UUID()
    let seasons: [Int]
    let current: String
    let anchor: Int?
    private(set) var focus: Cell?
    private(set) var navigated = false
    private(set) var episodeStart: Int?
    private(set) var seasonJump = 0
    private(set) var activeSeason: Int?
    private let seasonStills: [Int: String]
    private var titlePositions: [Row: Int] = [:]
    private let watched: Set<String>
    /// Imported completion marks can order rows, never grant access to a concealed preview.
    private let watchedForOrder: Set<String>
    private let protect: Bool
    private(set) var ratings = [Int: [Int: Double]]()
    private var rankedSeasons = Set<Int>()

    var canRank: Bool {
        if navigation.order == .rating { return !rankedSeasons.isEmpty }
        return activeSeason.map { rankedSeasons.contains($0) } ?? false
    }

    private func searchable(_ row: Episode) -> Bool {
        !protect || row.id == current || watched.contains(row.id)
    }

    mutating func installRatings(_ values: [Int: Double], season: Int) {
        ratings[season] = values
        if ordered.contains(where: { $0.season == season && searchable($0) && EpisodeNavigator.rating(values[$0.number]) != nil }) {
            rankedSeasons.insert(season)
        } else {
            rankedSeasons.remove(season)
        }
        // Moving across a season boundary can deliver scores while Select is resting on a row.
        // Reproject before allowing the next activation, keeping both focus and the touch anchor by ID.
        guard navigation.order == .rating, let activeSeason else { return }
        if rankedSeasons.isEmpty { navigation.order = .ascending }
        let updated = projection(navigation, season: activeSeason)
        guard updated != episodes else { return }
        let existing = episodeStart.map { episodes[$0].id }
        episodes = updated
        navigationRevision &+= 1
        episodeStart = existing.flatMap { id in updated.firstIndex { $0.id == id } }
        if focus?.row == .episodes { focus = episodeStart.map { Cell(row: .episodes, index: $0) } }
    }

    init(ordered: [Episode], current: String, watched: Set<String>, protect: Bool, now: Date,
         additionalWatched: Set<String> = []) {
        self.current = current
        self.watched = watched
        watchedForOrder = watched.union(additionalWatched)
        self.protect = protect
        // A provider can repeat an ID at another coordinate. Never turn such
        // an ambiguous row into a new target, or infer an automatic successor.
        var ids = Set<String>()
        var repeated = Set<String>()
        for episode in ordered where !ids.insert(episode.id).inserted { repeated.insert(episode.id) }
        let rows = ordered.filter { !$0.id.isEmpty && !repeated.contains($0.id) && $0.season >= 0 && $0.number >= 0 }
        self.ordered = rows
        originalIndex = Dictionary(uniqueKeysWithValues: rows.indices.map { (rows[$0].id, $0) })
        episodes = rows
        var first = [Int: Int]()
        var stills = [Int: String]()
        var numbers = [Int]()
        var episodesBySeason = [Int: [Int]]()
        for (index, episode) in rows.enumerated() {
            // A transient episode reveal must never leak into a season tile.
            if stills[episode.season] == nil, (episode.released ?? .distantPast) <= now,
               !protect || episode.id == current || watched.contains(episode.id) {
                stills[episode.season] = ArtworkFallbackPolicy.candidates([episode.thumbnail]).first
            }
            if rows.count > 100 { episodesBySeason[episode.season, default: []].append(episode.number) }
            if first[episode.season] == nil {
                first[episode.season] = index
                numbers.append(episode.season)
            }
        }
        sectionsBySeason = episodesBySeason.mapValues(EpisodeNavigator.sections)
        seasonStills = stills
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
                               posterShape: item.posterShape, popularity: item.popularity,
                               imdbRating: item.imdbRating)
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
                           released: newer.released ?? old?.released, title: newer.title ?? old?.title ?? row.title)
        }
    }

    func concealed(_ index: Int) -> Bool {
        guard episodes.indices.contains(index) else { return true }
        let id = episodes[index].id
        return protect && id != current && !watched.contains(id) && focus != Cell(row: .episodes, index: index)
    }

    func still(for cell: Cell) -> String? {
        switch cell.row {
        case .episodes where !concealed(cell.index): return episodes[cell.index].thumbnail
        case .seasons where seasons.indices.contains(cell.index): return seasonStills[seasons[cell.index]]
        default: return nil
        }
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
        if let cell, cell.row == .episodes, !episodes.indices.contains(cell.index) { return }
        if let cell, cell.row == .seasons, !seasons.indices.contains(cell.index) { return }
        if !seed { navigated = true }
        if let cell, cell.row == .collection || cell.row == .related || cell.row == .home { titlePositions[cell.row] = cell.index }
        if let cell, cell.row == .episodes {
            if !navigation.filtered { activeSeason = episodes[cell.index].season }
            episodeStart = cell.index
        }
        focus = cell
    }

    mutating func beginEpisodeSearch() -> UUID {
        let id = UUID()
        episodeSearchID = id
        focus(Cell(row: .navigator, index: 0))
        return id
    }

    mutating func updateEpisodeSearch(_ words: String, editor: UUID) {
        guard editor == episodeSearchID else { return }
        var next = navigation
        next.search(words)
        navigateEpisodes(next, focusEpisode: false)
    }

    mutating func endEpisodeSearch(_ editor: UUID) {
        if episodeSearchID == editor { episodeSearchID = nil }
    }

    /// A sort only changes the visible order within each season. The playback array and the
    /// natural Next anchor remain immutable. A transient focus reveal is never searchable.
    private func projection(_ next: EpisodeNavigator, season: Int) -> [Episode] {
        func present(_ rows: [Episode]) -> [Episode] {
            next.present(rows, season: season, coordinate: { ($0.season, $0.number) },
                         watched: { watchedForOrder.contains($0.id) }, released: { $0.released }) { row in
                guard searchable(row) else { return nil }
                return .init(title: row.title, overview: row.overview, rating: ratings[row.season]?[row.number])
            }
        }
        if next.filtered || next.order == .ascending { return present(ordered) }
        let groups = Dictionary(grouping: ordered, by: \.season)
        return seasons.flatMap { present(groups[$0] ?? []) }
    }

    mutating func navigateEpisodes(_ next: EpisodeNavigator, focusEpisode: Bool) {
        guard let season = activeSeason, next != navigation || (focusEpisode && next.section != nil) else { return }
        let sorting = next.order != navigation.order && next.text == navigation.text && next.section == navigation.section
        let keep = sorting ? episodeStart.map { episodes[$0].id } : nil
        episodes = projection(next, season: season)
        navigation = next
        navigationRevision &+= 1
        episodeStart = keep.flatMap { id in episodes.firstIndex { $0.id == id } }
            ?? (next.filtered ? episodes.indices.first : start(in: season))
        if episodeSearchID != nil {
            focus(Cell(row: .navigator, index: 0))
        } else if focusEpisode, let episodeStart {
            focus(Cell(row: .episodes, index: episodeStart))
        } else {
            focus(nil)
        }
    }

    /// A drawer may have fewer rows or a stricter launch date than the resident catalogue.
    /// Check the full, unfiltered inventory without moving the rail or revealing any preview.
    func canShuffle(id: String, season: Int?, number: Int?, now: Date) -> Bool {
        guard id != current, let index = originalIndex[id], let season, season > 0, let number, number > 0 else {
            return false
        }
        let row = ordered[index]
        return row.season == season && row.number == number && (row.released ?? .distantPast) <= now
    }

    /// A confirmed draw becomes an ordinary, exact episode tap. Never change the launch order.
    mutating func confirmShuffle(id: String, season: Int?, number: Int?, now: Date) -> Cell? {
        guard let season, canShuffle(id: id, season: season, number: number, now: now) else { return nil }
        jump(to: season, focusEpisode: false)
        guard let index = episodes.firstIndex(where: { $0.id == id }) else { return nil }
        let target = Cell(row: .episodes, index: index)
        focus(target)
        return target
    }

    /// Keep the remote on the order control so another Select cannot launch a newly sorted row.
    mutating func cycleEpisodeOrder() {
        let orders = EpisodeNavigator.Order.available(canRank: canRank)
        var next = navigation
        let index = orders.firstIndex(of: next.order) ?? -1
        next.order = orders[(index + 1) % orders.count]
        navigateEpisodes(next, focusEpisode: false)
        focus(Cell(row: .navigator, index: 1))
    }

    @discardableResult
    mutating func clearEpisodeNavigation(focusEpisode: Bool) -> Bool {
        guard navigation.filtered || episodeSearchID != nil else { return false }
        episodeSearchID = nil
        var next = navigation
        next.search("")
        navigateEpisodes(next, focusEpisode: focusEpisode)
        return true
    }

    private func start(in season: Int) -> Int? {
        if let anchor, ordered[anchor].season == season {
            let target = ordered[anchor].id
            if let position = episodes.firstIndex(where: { $0.id == target }) { return position }
        }
        return episodes.firstIndex { $0.season == season }
    }

    mutating func jump(to season: Int, focusEpisode: Bool) {
        guard seasons.contains(season) else { return }
        episodeSearchID = nil
        navigation.search("")
        if navigation.order == .rating && !rankedSeasons.contains(season) { navigation.order = .ascending }
        navigationRevision &+= 1
        episodes = projection(navigation, season: season)
        guard let target = start(in: season) else { return }
        seasonJump += 1
        activeSeason = season
        episodeStart = target
        focus(focusEpisode ? Cell(row: .episodes, index: target) : nil)
    }

    /// Never retarget the next remote Select when a delayed catalogue
    /// refresh inserts earlier episodes or another season.
    mutating func restoreRemoteSelection(from previous: Self) -> Bool {
        for (season, values) in previous.ratings { installRatings(values, season: season) }
        guard previous.navigated else { return true }
        titlePositions = previous.titlePositions
        if previous.navigation != EpisodeNavigator() || previous.episodeSearchID != nil || previous.focus?.row == .navigator {
            guard let season = previous.activeSeason, seasons.contains(season) else { return false }
            jump(to: season, focusEpisode: false)
            episodeSearchID = previous.episodeSearchID
            navigateEpisodes(previous.navigation, focusEpisode: false)
        }
        // A refresh can insert episodes before an unfocused touch anchor. Keep its
        // stable identity separate from focus so restoring it cannot reveal a preview.
        navigationRevision = previous.navigationRevision
        seasonJump = previous.seasonJump
        if let season = previous.activeSeason, seasons.contains(season) { activeSeason = season }
        if let start = previous.episodeStart {
            let old = previous.episodes[start]
            let position = episodes.firstIndex {
                $0.id == old.id && $0.season == old.season && $0.number == old.number
            }
            if let position { episodeStart = position }
            else if previous.focus?.row == .episodes { return false }
        }
        guard let cell = previous.focus else { focus(nil); return true }
        switch cell.row {
        case .episodes:
            guard let episodeStart else { return false }
            focus(Cell(row: .episodes, index: episodeStart))
        case .navigator:
            guard canNavigate, cell.index <= 1 || sections == previous.sections else { return false }
            focus(cell)
        case .seasons:
            guard seasons.count > 1, let index = seasons.firstIndex(of: previous.seasons[cell.index]) else { return false }
            focus(Cell(row: .seasons, index: index))
        case .mini, .home, .related, .collection:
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
        else if let previous = titlePositions[row] { first = previous }
        else if row == .episodes { first = episodeStart ?? 0 }
        else if row == .seasons { first = activeSeason.flatMap { seasons.firstIndex(of: $0) } ?? 0 }
        else { first = 0 }
        focus(Cell(row: row, index: min(count - 1, max(0, first))), seed: dx == 0 && dy == 0)
        return true
    }
}
