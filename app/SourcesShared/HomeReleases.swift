import Foundation

/// A catalogue plan can be installed before any of its titles arrive. Keep only the
/// receipts for published browse pages, never search values or the raw board.
struct HomeReleaseBoard: Sendable {
    private struct Page: Sendable {
        let key: String
        let generation: String
    }
    let registry: UUID
    private var pages: [Int: Page] = [:]

    init(_ board: VortxJSON?, registry: UUID) {
        self.registry = registry
        guard board?["selected"]?["extra"] == .array([]), let rows = board?["catalogs"]?.array else { return }
        for (index, row) in rows.enumerated() {
            guard let entries = row.array, let first = entries.first,
                  first["content"]?["type"] == .string("Ready"),
                  let request = first["request"], let base = request["base"]?.stringValue, !base.isEmpty,
                  let path = request["path"], path["extra"] == .array([]),
                  let type = path["type"]?.stringValue, type == "movie" || type == "series",
                  let id = path["id"]?.stringValue, !id.isEmpty, !id.contains("|"),
                  let generation = entries.last?["pageGeneration"]?.stringValue, !generation.isEmpty,
                  entries.allSatisfy({ entry in
                      guard let current = entry["request"], current["base"] == request["base"],
                            let page = current["path"], page["resource"] == .string("catalog"),
                            page["type"] == path["type"], page["id"] == path["id"],
                            let extra = page["extra"]?.array else { return false }
                      if extra.isEmpty { return true }
                      guard extra.count == 1, let skip = extra[0].array, skip.count == 2,
                            skip[0] == .string("skip"), let offset = skip[1].stringValue else { return false }
                      return Int(offset).map { $0 > 0 && String($0) == offset } == true
                  }) else { continue }
            pages[index] = Page(key: CatalogLayoutKey.make(base: base, type: type, id: id), generation: generation)
        }
    }

    func admits(_ row: CoreBoardRow) -> Bool {
        guard let page = pages[row.engineIndex], !row.items.isEmpty else { return false }
        return page.generation == row.pageGeneration && page.key.utf8.elementsEqual(row.id.utf8)
    }
}

extension HomeCataloguePresentation {
    /// Keep the same group order and current window as the actual Home rows. A missing
    /// ordinary row may only be supplied by its independently admitted filtered page.
    func releaseIDs(layout: HomeCatalogueLayout, expanded: String?) -> [String] {
        guard !layout.releaseSources.isEmpty else { return [] }
        return groups.flatMap { group -> [String] in
            guard layout.visible(group.id) else { return [] }
            let ids = group.id == expanded ? group.children : [group.id]
            return ids.filter { layout.releaseSources.contains($0) && layout.visible($0) }
        }
    }
}

struct HomeReleases: Sendable {
    static let limit = 24
    struct Source: Sendable {
        let row: String
        let type: String
        let items: [CoreMeta]
    }
    struct Card: Identifiable, HomeWatchCard, Sendable {
        let id: String
        let type: String
        let name: String
        let identity: String
        let row: String
        let date: Date
        let today: Bool
        var focusID: String { "\u{1F}release:" + type + ":" + id }
    }

    private(set) var cards: [Card] = []
    private(set) var refresh: Date

    init(sources: [Source], history: HomeWatchHistory, now: Date, zone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.startOfDay(for: today.addingTimeInterval(-1))
        refresh = calendar.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(60)
        let format = Date.ISO8601FormatStyle(timeZone: zone).year().month().day()
        let localDates = [today.formatted(format): today, yesterday.formatted(format): yesterday]
        for source in sources where source.type == "movie" || source.type == "series" {
            for item in history.visible(source.items) {
                guard !Task.isCancelled else { cards = []; return }
                guard item.type == source.type,
                      let raw = item.released?.value ?? item.releaseDate?.value ?? item.releaseInfo,
                      let date = raw.utf8.count == 10 ? localDates[raw] : Self.timestamp(raw),
                      date >= yesterday, let identity = Self.identity(item),
                      PortableWatchHistory.validTitle(item.name),
                      item.name.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
                if date > now { refresh = min(refresh, date); continue }
                // Keep only a bounded, sorted set. An equal date keeps the earlier
                // catalogue and its original order. Never merge by human-readable title.
                if cards.count == Self.limit, let last = cards.last, date <= last.date { continue }
                if let match = cards.firstIndex(where: { $0.identity == identity }) {
                    guard cards[match].date < date else { continue }
                    cards.remove(at: match)
                }
                let slot = cards.firstIndex { $0.date < date } ?? cards.count
                cards.insert(Card(id: item.id, type: item.type, name: item.name, identity: identity,
                                  row: source.row, date: date, today: date >= today), at: slot)
                if cards.count > Self.limit { cards.removeLast() }
            }
        }
    }

    /// Compare known title aliases without changing the selected provider's detail route.
    /// Movie and TV numbers can overlap. Opaque catalogue IDs remain case-sensitive.
    private static func identity(_ item: CoreMeta) -> String? {
        guard PortableWatchHistory.validID(item.id) else { return nil }
        let id = item.id.lowercased()
        if id.hasPrefix("imdb:") {
            return HomeProjection.identity(type: item.type, id: String(id.dropFirst(5)))
        }
        if id.hasPrefix("tt") {
            let digits = id.dropFirst(2).prefix { $0 != ":" }
            if !digits.isEmpty, digits.allSatisfy(\.isNumber) {
                return HomeProjection.identity(type: item.type, id: id)
            }
        }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        if let provider = parts.first, ["tmdb", "tvdb", "kitsu", "anilist", "mal", "anidb"].contains(provider) {
            guard let last = parts.last, last.count <= 10, let number = Int(last), number > 0,
                  String(number) == last else { return nil }
            if parts.count != 2 {
                guard (provider == "tmdb" || provider == "tvdb"), parts.count == 3,
                      parts[1] == item.type || (item.type == "series" && ["tv", "show"].contains(parts[1])) else { return nil }
            }
            return "\(item.type):\(provider):\(last)"
        }
        return item.type + ":" + item.id
    }

    /// A full timestamp must identify an instant. Validate the local part before
    /// applying its explicit offset so Foundation cannot normalise impossible dates.
    private static func timestamp(_ text: String) -> Date? {
        guard (20...35).contains(text.utf8.count),
              text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))\z"#,
                         options: .regularExpression) != nil else { return nil }
        let local = String(text.prefix(19)) + "Z"
        guard let plain = try? Date(local, strategy: .iso8601), plain.ISO8601Format() == local else { return nil }
        let suffix = text.hasSuffix("Z") ? 1 : 6
        let fraction = text.dropFirst(19).dropLast(suffix)
        var instant = plain.addingTimeInterval(Double("0" + fraction) ?? 0)
        if suffix == 6 {
            let zone = text.suffix(6)
            guard let hours = Int(zone.dropFirst().prefix(2)), let minutes = Int(zone.suffix(2)) else { return nil }
            instant.addTimeInterval(Double(hours * 3600 + minutes * 60) * (zone.first == "-" ? 1 : -1))
        }
        return instant
    }
}
