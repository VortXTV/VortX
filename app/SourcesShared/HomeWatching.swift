import Foundation

protocol HomeWatchCard {
    var type: String { get }
    var id: String { get }
}

struct HomeWatchKey: Hashable, Sendable {
    let type: String
    let id: String

    init(_ item: some HomeWatchCard, spelling: String? = nil) {
        type = item.type
        id = spelling ?? item.id
    }

    init?(row: VortxJSON) {
        guard let type = row["type"]?.stringValue, type == "movie" || type == "series",
              let id = row["metaId"]?.stringValue, PortableWatchHistory.validID(id) else { return nil }
        self.type = type
        self.id = id
    }
}

/// Only the already admitted resume queue is partitioned. Retain the exact card, including
/// episode, progress and producer-specific fields, and never strand an unfamiliar media type.
struct HomeContinueSection<Card: HomeWatchCard>: Identifiable {
    enum Kind: Hashable { case combined, movies, series, other, unknownTime, unknownActivity, unknownAir }
    let id: Kind
    let items: [Card]
    var title: String {
        switch id {
        case .combined: String(localized: "Continue Watching")
        case .movies: String(localized: "Continue Watching · Movies")
        case .series: String(localized: "Continue Watching · Series")
        case .other: String(localized: "Continue Watching · Other")
        case .unknownTime: String(localized: "Continue Watching · Time unknown")
        case .unknownActivity: String(localized: "Continue Watching · Activity unknown")
        case .unknownAir: String(localized: "Continue Watching · Air date unknown")
        }
    }

    static func sections(items: [Card], split: Bool) -> [Self] {
        guard !items.isEmpty else { return [] }
        guard split else { return [.init(id: .combined, items: items)] }
        var seen = Set<HomeWatchKey>()
        var groups: [Kind: [Card]] = [:]
        for card in items where card.id.isEmpty || seen.insert(HomeWatchKey(card)).inserted {
            let kind: Kind = switch card.type {
            case "movie": .movies
            case "series": .series
            default: .other
            }
            groups[kind, default: []].append(card)
        }
        return [Kind.movies, .series, .other].compactMap { kind in
            groups[kind].map { Self(id: kind, items: $0) }
        }
    }
}

struct HomeWatchHistory: Sendable {
    struct Recent: HomeWatchCard, Sendable {
        let type: String
        let id: String
        let name: String
        let time: UInt64
        // Reserve a separate Mac focus identity so history never enters the generic hero lookup.
        var homeFocusID: String { "\u{1F}recent:" + type + ":" + id }
    }

    private var visibility: HomeWatchOptions.Visibility = .show
    private var completed: Set<HomeWatchKey> = []
    private var protected: Set<HomeWatchKey> = []
    private var recentCandidates: [Recent] = []

    var recent: [Recent] {
        // The private producer can change separately from local history. Apply its current
        // exclusions before the window so a rewatch never consumes one of the twenty places.
        Array(recentCandidates.lazy.filter { !protected.contains(HomeWatchKey($0)) }.prefix(20))
    }

    /// The general badge index is keyed by untyped ID. A movie completion or a specific
    /// whole-series mark is stronger evidence. One finished episode can appear in history
    /// without implying that the entire series has finished.
    static func read(_ source: VortxJSON, options: HomeWatchOptions, now: UInt64) -> Self {
        guard options.requiresHistory, let history = source["history"]?.array,
              let queue = source["continueWatching"]?.array else { return Self() }
        var result = Self()
        result.visibility = options.visibility
        var active = Set<HomeWatchKey>()
        var uncertain = Set<String>()
        for row in queue {
            guard !Task.isCancelled else { return Self() }
            if let key = HomeWatchKey(row: row) { active.insert(key) }
            else if let id = row["metaId"]?.stringValue { uncertain.insert(id) }
        }
        let points = source["resumeById"]
        var latest: [HomeWatchKey: Recent] = [:]
        for row in history {
            guard !Task.isCancelled else { return Self() }
            guard row["watched"] == .bool(true), let key = HomeWatchKey(row: row),
                  !active.contains(key), !uncertain.contains(key.id),
                  let time = row["updatedAt"]?.projectedUInt64, time > 0, time <= now,
                  let name = row["name"]?.stringValue, PortableWatchHistory.validTitle(name) else { continue }
            let unit = row["videoId"] ?? .null
            let videoID = unit == .null && key.type == "movie" ? key.id : unit.stringValue
            guard let videoID, PortableWatchHistory.validUnit(type: key.type, metaID: key.id, videoID: videoID) else { continue }
            // The queue can be windowed. An active title-level position still wins over
            // a previous completion, including when a rewatch is outside that window.
            if let point = points?[key.id], (point["offsetMs"]?.projectedUInt64 ?? 0) > 0,
               (point["updatedAt"]?.projectedUInt64 ?? .max) >= time { continue }
            if options.visibility != .show, videoID == key.id {
                result.completed.insert(key)
            }
            guard options.recent, time > (latest[key]?.time ?? 0) else { continue }
            latest[key] = .init(type: key.type, id: key.id, name: name, time: time)
        }
        result.recentCandidates = latest.values.sorted {
            if $0.time != $1.time { return $0.time > $1.time }
            return ($0.type, $0.id) < ($1.type, $1.id)
        }
        return result
    }

    func protecting<Card: HomeWatchCard>(_ cards: [Card], spellings: (Card) -> [String] = { _ in [] }) -> Self {
        guard !completed.isEmpty || !recentCandidates.isEmpty, !cards.isEmpty else { return self }
        var result = self
        for card in cards {
            result.protected.insert(HomeWatchKey(card))
            for id in spellings(card) { result.protected.insert(HomeWatchKey(card, spelling: id)) }
        }
        return result
    }

    private func matches(_ card: some HomeWatchCard) -> Bool {
        let key = HomeWatchKey(card)
        return completed.contains(key) && !protected.contains(key)
    }

    func visible<Card: HomeWatchCard>(_ items: [Card]) -> [Card] {
        guard hidesCards else { return items }
        return items.filter { !matches($0) }
    }

    var hidesCards: Bool { visibility == .hide && !completed.isEmpty }
    var releaseExclusions: Set<HomeWatchKey> { hidesCards ? completed.subtracting(protected) : [] }
    var dimsArtwork: Bool { visibility == .dim && !completed.isEmpty }

    func dims(_ card: some HomeWatchCard) -> Bool {
        visibility == .dim && matches(card)
    }

    /// When a whole appended page disappears, the previous visible last card is still on
    /// screen and cannot emit a second onAppear. Offer a deliberate next page in that case.
    func needsPageControl<Card: HomeWatchCard>(_ items: [Card]) -> Bool {
        guard visibility == .hide, let last = items.last else { return false }
        return matches(last)
    }
}
