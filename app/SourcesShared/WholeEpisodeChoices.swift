import Foundation

/// Device-local labels only. A series and a numbered slot both require an exact match.
struct WholeEpisodeChoices: Codable, Equatable {
    enum Kind: String, Codable { case filler, recap }
    struct Rule: Codable, Equatable {
        var hide = false
        var omit = false
    }
    fileprivate struct Mark: Codable, Equatable {
        let video: String
        let kind: Kind
    }
    var filler = Rule()
    var recap = Rule()
    fileprivate var marks: [String: [String: Mark]] = [:]

    func rule(_ kind: Kind) -> Rule { kind == .filler ? filler : recap }
    var hasMarks: Bool { !marks.isEmpty }
    var count: Int { marks.values.reduce(0) { $0 + $1.count } }

    /// A saved row has no trusted season inventory. An exact hidden video can veto
    /// that row, but its stored display label never grants permission to play.
    func hidesQueuedEpisode(series: String, videoID: String) -> Bool {
        guard filler.hide || recap.hide, let episodes = marks[ReleaseAgenda.digest([series])] else { return false }
        let video = ReleaseAgenda.digest([videoID])
        return episodes.values.contains { $0.video == video && rule($0.kind).hide }
    }

    static func restore(_ data: Data?) -> Self? {
        guard let data else { return Self() }
        guard data.count <= 900_000, let value = try? JSONDecoder().decode(Self.self, from: data),
              value.count <= 4096 else { return nil }
        return value
    }

    mutating func reset(series: String) { marks.removeValue(forKey: ReleaseAgenda.digest([series])) }

    @discardableResult
    mutating func mark(_ kind: Kind?, episode: AppleManualEpisodeNavigationCandidate,
                       in index: WholeEpisodeIndex) -> Bool {
        guard let coordinate = index.coordinate(episode) else { return false }
        if let kind {
            guard marks[index.series]?[coordinate] != nil || count < 4096 else { return false }
            marks[index.series, default: [:]][coordinate] = Mark(video: ReleaseAgenda.digest([episode.id]), kind: kind)
        } else {
            guard marks[index.series]?[coordinate]?.video == ReleaseAgenda.digest([episode.id]) else { return false }
            marks[index.series]?.removeValue(forKey: coordinate)
            if marks[index.series]?.isEmpty == true { marks.removeValue(forKey: index.series) }
        }
        return true
    }
}

/// Build once for the entire, unfiltered series. A search page or visible season alone cannot prove
/// identity. Resolve only annotated coordinates against their stored video digest, even on long shows.
struct WholeEpisodeIndex {
    typealias Episode = AppleManualEpisodeNavigationCandidate
    fileprivate let series: String
    private let titleID: String
    private let defaultVideoID: String?
    private let inventory: [Episode]
    private var unique: [String: String] = [:]
    private(set) var labels: [String: WholeEpisodeChoices.Kind] = [:]
    private(set) var hidden: Set<String> = []
    private(set) var omitted: Set<String> = []

    static func ordinary(series: String, after index: Int, current: Episode, rows: [Episode]) -> WholeEpisodeRoute {
        let normal = WholeEpisodeRoute(after: index, rows: rows)
        guard let next = normal.next else { return normal }
        let from = rows[index], to = rows[next]
        guard current.id == from.id, current.season == nil || from.season == current.season,
              current.episode == nil || from.episode == current.episode,
              SourceIndexIdentity.permitsHandoff(series: series,
                  from: (from.id, from.season, from.episode), to: (to.id, to.season, to.episode))
        else { return .stop }
        return normal
    }

    private static func valid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 1024 && id.trimmingCharacters(in: .whitespacesAndNewlines) == id
            && id.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func slot(_ entry: Episode) -> String? {
        guard let season = entry.season, let number = entry.episode, season > 0, number > 0 else { return nil }
        return "\(season)/\(number)"
    }

    init(series: String, rows: [Episode], choices: WholeEpisodeChoices, defaultVideoID: String? = nil,
         excluded: Set<String> = []) {
        inventory = rows
        titleID = series
        self.defaultVideoID = defaultVideoID
        self.series = ReleaseAgenda.digest([series])
        guard Self.valid(series) else { return }
        let marks = choices.marks[self.series]
        var ids = Set<String>(), duplicateIDs = Set<String>()
        var slots = Set<String>(), duplicateSlots = Set<String>()
        for row in rows {
            if !ids.insert(row.id).inserted { duplicateIDs.insert(row.id) }
            if let key = Self.slot(row), !slots.insert(key).inserted { duplicateSlots.insert(key) }
        }
        for row in rows {
            guard !excluded.contains(row.id), !duplicateIDs.contains(row.id), let key = Self.slot(row), !duplicateSlots.contains(key),
                  Self.valid(row.id) else { continue }
            unique[row.id] = key
            guard let mark = marks?[key], mark.video == ReleaseAgenda.digest([row.id]), coordinate(row) != nil else { continue }
            labels[row.id] = mark.kind
            let rule = choices.rule(mark.kind)
            if rule.hide { hidden.insert(row.id) }
            if rule.omit { omitted.insert(row.id) }
        }
    }

    private func identity(_ row: Episode) -> SourceIndexIdentity.MediaServerTarget.Lookup? {
        guard let key = Self.slot(row), unique[row.id] == key else { return nil }
        let roles = SourceIndexIdentity.Roles(catalogID: titleID, defaultVideoID: defaultVideoID,
                                               currentVideoID: row.id, kind: .series)
        let target = SourceIndexIdentity.publicationTarget(roles, season: row.season, episode: row.episode)
        let exact = SourceIndexIdentity.mediaServerTarget(preferring: target, metaID: titleID, videoID: row.id,
                                                          season: row.season, episode: row.episode)
        return exact?.lookup(imdb: target.target?.titleID, season: row.season, episode: row.episode)
    }

    func coordinate(_ row: Episode) -> String? {
        identity(row) == nil ? nil : unique[row.id]
    }

    func present<Row>(_ rows: [Row], reveal: Bool, id: KeyPath<Row, String>) -> [Row] {
        reveal || hidden.isEmpty ? rows : rows.filter { !hidden.contains($0[keyPath: id]) }
    }

    /// No guessing across a gap, unaired episode, special or stale origin. Every hop in a run of
    /// explicit omissions must pass the production adjacency gate. Uniqueness was proved across
    /// the full inventory above, so each edge takes constant work regardless of the series length.
    func route(after index: Int, current: Episode, rows: [Episode], aired: (String) -> Bool) -> WholeEpisodeRoute {
        guard rows == inventory else { return .stop }
        let normal = Self.ordinary(series: titleID, after: index, current: current, rows: rows)
        guard let next = normal.next, omitted.contains(rows[next].id) else { return normal }
        guard current == rows[index], let origin = identity(current), aired(current.id) else { return .stop }
        var parent = origin.providerID
        for position in next..<rows.count {
            let from = rows[position - 1], to = rows[position]
            guard let destination = identity(to), aired(to.id), WatchedRelease.isSuccessor(
                to.id, after: from.id, in: [(from.id, from.season, from.episode), (to.id, to.season, to.episode)]
            ) else { return .stop }
            if let known = destination.providerID {
                if let parent, known != parent { return .stop }
                parent = known
            }
            if !omitted.contains(to.id) {
                return .init(after: index, rows: rows, provenNext: position)
            }
        }
        return .stop
    }
}

/// This projection never replaces the player's launch inventory, manual list, or resume history.
struct WholeEpisodeRoute {
    fileprivate let rows: [AppleManualEpisodeNavigationCandidate]
    fileprivate let origin: Int
    let next: Int?
    static let stop = Self(after: 0, rows: [])

    init(after index: Int, rows: [AppleManualEpisodeNavigationCandidate]) {
        self.init(after: index, rows: rows, provenNext: nil)
    }

    fileprivate init(after index: Int, rows: [AppleManualEpisodeNavigationCandidate], provenNext: Int?) {
        self.rows = rows
        origin = index
        next = rows.indices.contains(index) && index + 1 < rows.count ? provenNext ?? index + 1 : nil
    }

    var target: String? { next.map { rows[$0].id } }
    var skipsEpisodes: Bool { next.map { $0 != origin + 1 } ?? false }
}

extension WatchedRelease {
    static func isSuccessor(_ id: String, after current: String?, route: WholeEpisodeRoute,
                            releaseDate: Date? = nil) -> Bool {
        guard let next = route.next, route.target == id, route.rows[route.origin].id == current,
              releaseDate.map({ $0 <= Date() }) ?? true else { return false }
        if next != route.origin + 1 { return true } // every edge already proved by WholeEpisodeIndex
        return isSuccessor(id, after: current, in: route.rows.map { ($0.id, $0.season, $0.episode) },
                           releaseDate: releaseDate)
    }
}
