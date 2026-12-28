import Foundation

/// Only an explicit Save writes these terms. The profile's ordinary filters retain
/// their existing encoding and never carry a typed query or a draw name.
struct DiscoverTerms: Codable, Equatable {
    enum Status: String, Codable, CaseIterable { case returning, running, ended, cancelled, planned, production, pilot }
    enum Stage: String, Codable, CaseIterable { case announced, theatrical, home }

    var all: [String] = []
    var any: [String] = []
    var exclude: [String] = []
    var minimumVotes: Int?
    var status: Status?
    var stage: Stage?
    var taste: DiscoverTaste?

    var activeCount: Int {
        [!all.isEmpty, !any.isEmpty, !exclude.isEmpty, minimumVotes != nil, status != nil, stage != nil]
            .filter { $0 }.count + (taste?.activeCount ?? 0)
    }

    fileprivate static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    fileprivate func matches(_ item: CoreMeta, now: Date) -> Bool {
        if let taste, !taste.matches(item, now: now) { return false }
        if let minimumVotes {
            guard let count = item.discoverVotes, count >= minimumVotes else { return false }
        }
        if let status, item.discoverStatus != status { return false }
        if let stage, item.discoverStage(now: now) != stage { return false }
        guard !all.isEmpty || !any.isEmpty || !exclude.isEmpty else { return true }
        // No joins across fields, URL searches, regular expressions or token expansion.
        let labels = item.discoverGenres ?? []
        let fields = ([item.name, item.description].compactMap { $0 } + labels + (item.discoverKeywords ?? [])).map(Self.fold)
        func present(_ phrase: String) -> Bool { fields.contains { $0.contains(phrase) } }
        return all.allSatisfy(present) && (any.isEmpty || any.contains(where: present))
            && !exclude.contains(where: present)
    }
}

struct DiscoverTermInput: Equatable {
    var all = ""
    var any = ""
    var exclude = ""
    var votes = ""
    var status: DiscoverTerms.Status?
    var stage: DiscoverTerms.Stage?
    var taste = DiscoverTaste()

    var validated: DiscoverTerms? {
        func phrases(_ raw: String) -> [String]? {
            guard raw.utf8.count <= 1_600 else { return nil }
            let values = Set(DiscoverTerms.fold(raw).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            guard values.count <= 8, values.allSatisfy({ $0.utf8.count <= 192 && $0.count <= 80 &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { return nil }
            return values.sorted()
        }
        let digits = votes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let required = phrases(all), let alternatives = phrases(any), let forbidden = phrases(exclude),
              digits.isEmpty || (digits.utf8.count <= 9 && digits.utf8.allSatisfy { (48...57).contains($0) }),
              status == nil || stage == nil, taste.valid,
              status == nil || taste.kind != .movie, stage == nil || taste.kind != .series else { return nil }
        return DiscoverTerms(all: required, any: alternatives, exclude: forbidden,
                             minimumVotes: Int(digits), status: status, stage: stage,
                             taste: taste.activeCount > 0 ? taste : nil)
    }
}

extension DiscoverTermInput {
    init(_ terms: DiscoverTerms) {
        self.init(all: terms.all.joined(separator: ", "), any: terms.any.joined(separator: ", "),
                  exclude: terms.exclude.joined(separator: ", "), votes: terms.minimumVotes.map(String.init) ?? "",
                  status: terms.status, stage: terms.stage, taste: terms.taste ?? .init())
    }
}

extension CoreMeta {
    /// Every supplied spelling has to agree. Preserve malformed values as unknown.
    fileprivate func discoverFacts(_ facts: [CatalogFact?], categories: Set<String>) -> [String] {
        var labels = facts.compactMap { $0 }.map { $0.value ?? "" }
        for link in links ?? [] where categories.contains(link.category.lowercased()) {
            labels.append(link.name.utf8.count <= 64 ? link.name : "")
        }
        return labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    var discoverVotes: Int? {
        let labels = discoverFacts([votes, voteCount, snakeVoteCount, imdbVotes, snakeIMDbVotes],
                                   categories: ["votes", "vote count", "vote_count", "imdb votes", "imdbvotes", "imdb_votes"])
        guard let first = labels.first, let count = Int(first),
              labels.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0) == count }) else { return nil }
        return count
    }

    fileprivate var discoverStatus: DiscoverTerms.Status? {
        guard type == "series" else { return nil }
        func statusValue(_ label: String) -> DiscoverTerms.Status? {
            switch label {
            case "returning series", "returning": .returning
            case "ended": .ended
            case "running": .running
            case "planned": .planned
            case "in production": .production
            case "pilot": .pilot
            case "canceled", "cancelled": .cancelled
            default: nil
            }
        }
        let labels = discoverFacts([status, seriesStatus, snakeSeriesStatus],
                                   categories: ["status", "series status", "series_status"])
        guard let first = labels.first.flatMap(statusValue), labels.allSatisfy({ statusValue($0) == first }) else { return nil }
        return first
    }

    /// Date-only release days use the local civil calendar. Timestamps need an
    /// explicit zone. Foundation's normalization of out-of-range days is rejected.
    static func discoverInstant(_ raw: String) -> Date? {
        if raw.utf8.count != 10 { return HomeReleases.timestamp(raw) }
        let format = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        guard let date = try? Date(raw, strategy: format), date.formatted(format) == raw else { return nil }
        return date
    }

    // Two spellings of one release must agree. Independent digital and physical
    // releases can differ. A bad hint poisons its own dimension, never the whole page.
    struct Moment: Equatable {
        let date: Date?
        let valid: Bool

        init(_ stamps: [ReleaseStamp?], extra: [String] = []) {
            let values = stamps.compactMap { $0 }.map { $0.value ?? "" } + extra
            let instants = values.compactMap(CoreMeta.discoverInstant)
            valid = values.count == instants.count && Set(instants).count <= 1
            date = instants.first
        }
    }

    var premiere: Moment {
        let exact = releaseInfo.flatMap { Self.discoverInstant($0) == nil ? nil : $0 }
        return Moment([released, releaseDate, previewReleaseDate], extra: exact.map { [$0] } ?? [])
    }

    var channels: (cinema: Moment, digital: Moment, physical: Moment) {
        func labels(_ categories: Set<String>) -> [String] {
            (links ?? []).compactMap { categories.contains($0.category.lowercased()) ? $0.name : nil }
        }
        return (Moment([theatricalReleaseDate, snakeTheatricalDate], extra: labels(["theatrical release", "theatrical_release_date"])),
                Moment([digitalReleaseDate, snakeDigitalDate, homeReleaseDate, snakeHomeDate],
                       extra: labels(["home release", "digital release", "digital_release_date", "home_release_date"])),
                Moment([physicalReleaseDate, snakePhysicalDate], extra: labels(["physical release", "physical_release_date"])))
    }

    func discoverStage(now: Date) -> DiscoverTerms.Stage? {
        guard type == "movie" else { return nil }
        var labels = discoverFacts([releaseStage, snakeReleaseStage], categories: ["release stage", "release_stage"])
        let states = discoverFacts([status], categories: ["status"])
        // A generic "Released" alone has no known distribution channel.
        labels += states.filter { $0 != "released" }
        func stageValue(_ value: String) -> DiscoverTerms.Stage? {
            switch value {
            case "announced": .announced
            case "theatrical", "theatrical release", "in theaters", "in theatres", "in cinemas": .theatrical
            case "digital", "physical", "home", "home release", "home video": .home
            default: nil
            }
        }
        let stated = labels.first.flatMap(stageValue)
        guard labels.isEmpty || (stated != nil && labels.allSatisfy { stageValue($0) == stated }) else { return nil }
        let dates = channels
        guard dates.cinema.valid, dates.digital.valid, dates.physical.valid else { return nil }
        let theater = dates.cinema.date
        let home = [dates.digital.date, dates.physical.date].compactMap { $0 }.min()
        if let theater, let home, home < theater { return nil }
        let hasHome = home.map { $0 <= now } == true
        let hasTheater = theater.map { $0 <= now } == true
        let start = premiere
        guard start.valid else { return nil }
        if let date = start.date, date > now,
           hasHome || hasTheater || stated == .theatrical || stated == .home { return nil }
        switch stated {
        case .announced:
            guard !hasHome, !hasTheater, !states.contains("released") else { return nil }
            guard start.date.map({ $0 > now }) ?? true else { return nil }
        case .theatrical:
            guard !hasHome, theater == nil || hasTheater else { return nil }
        case .home:
            guard home == nil || hasHome, theater == nil || hasTheater else { return nil }
        case nil:
            if hasHome { return .home }
            if hasTheater { return .theatrical }
            guard !states.contains("released"), start.date.map({ $0 > now }) ?? true else { return nil }
            return theater != nil || home != nil || start.date != nil ? .announced : nil
        }
        return stated
    }
}

struct DiscoverQuery: Codable, Equatable {
    var filters = DiscoverFilters.empty
    var terms = DiscoverTerms()
    var activeCount: Int { filters.activeCount + terms.activeCount }
    var isActive: Bool { filters.isActive || terms != DiscoverTerms() }
    var restored = false
    var permitsAutomaticPaging: Bool { !restored && terms == DiscoverTerms() }

    func matches(_ item: CoreMeta, now: Date) -> Bool {
        guard !item.excludesTitleSearch, item.links?.contains(where: \.restrictedForDiscovery) != true,
              terms.matches(item, now: now) else { return false }
        if filters.isActive {
            var filters = filters
            if !filters.ageRatings.isEmpty {
                let ratings = item.discoverFacts([], categories: ["certification", "mpaa", "mpaa rating", "rated",
                                                                   "content rating", "age rating"])
                guard let first = ratings.first, !first.isEmpty, ratings.allSatisfy({ $0 == first }) else { return false }
            }
            if filters.upcomingOnly {
                let release = item.premiere
                guard release.valid, let instant = release.date, instant > now else { return false }
            }
            if !permitsAutomaticPaging {
                if !filters.includedGenres.isEmpty || !filters.excludedGenres.isEmpty {
                    guard let genres = item.discoverGenres, !genres.isEmpty else { return false }
                    let set = Set(genres.map(DiscoverTaste.genreKey))
                    guard set.isDisjoint(with: filters.excludedGenres.map(DiscoverTaste.genreKey)),
                          filters.includedGenres.isEmpty || !set.isDisjoint(with: filters.includedGenres.map(DiscoverTaste.genreKey))
                    else { return false }
                    filters.includedGenres = []
                    filters.excludedGenres = []
                }
                if filters.minYear != nil || filters.maxYear != nil {
                    guard let year = item.discoverYear, year >= (filters.minYear ?? 0),
                          year <= (filters.maxYear ?? Int.max) else { return false }
                    filters.minYear = nil
                    filters.maxYear = nil
                }
                if filters.minMinutes != nil || filters.maxMinutes != nil, item.previewRuntimeMinutes == nil { return false }
                if filters.minSeasons != nil || filters.maxSeasons != nil, item.previewSeasonCount == nil { return false }
            }
            let year = Calendar(identifier: .gregorian).component(.year, from: now)
            guard filters.matches(item, currentYear: year) else { return false }
        }
        return true
    }
}

@MainActor struct DiscoverDraws {
    struct Saved: Identifiable, Codable, Equatable {
        let id: UUID
        let name: String
        let query: DiscoverQuery
        // Previously saved sets remain private to Discover until explicitly added.
        var home: Bool?
        var onHome: Bool { home == true }
        var restored: DiscoverQuery {
            var result = query
            result.restored = true
            return result
        }
    }
    let feedback: RecommendationFeedback
    let defaults: UserDefaults
    static let limit = 12
    static let changed = Notification.Name("vortx.discover.localDrawsChanged")
    static let local = DiscoverDraws(feedback: .shared, defaults: .standard)

    private static func safe(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 192 && text.rangeOfCharacter(from: .controlCharacters) == nil &&
        text.range(of: #"(?i)://|www\.|(?:auth(?:orization)?|token|api[_-]?key|password|secret)\s*[:=]|bearer\s+"#,
                   options: .regularExpression) == nil
    }

    private static func valid(_ draw: Saved) -> Bool {
        let terms = draw.query.terms, filters = draw.query.filters
        let labels = filters.includedGenres.union(filters.excludedGenres).union(filters.ageRatings)
        return draw.name.count <= 48 && safe(draw.name) && draw.query.isActive &&
            DiscoverTermInput(terms).validated == terms && (terms.all + terms.any + terms.exclude).allSatisfy(safe) &&
            labels.count <= 64 && labels.allSatisfy(safe)
    }

    func read(for owner: RecommendationFeedback.Viewer) -> [Saved] {
        guard !Task.isCancelled, feedback.viewer == owner, let data = defaults.data(forKey: owner.drawKey),
              data.count <= 128 * 1024, let draws = try? JSONDecoder().decode([Saved].self, from: data),
              draws.count <= Self.limit, Set(draws.map(\.id)).count == draws.count,
              draws.allSatisfy(Self.valid) else { return [] }
        return draws
    }

    func save(_ name: String, query: DiscoverQuery, home: Bool = false, for owner: RecommendationFeedback.Viewer,
              replacing previous: [Saved]) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let draw = Saved(id: UUID(), name: title, query: query, home: home ? true : nil)
        guard previous.count < Self.limit, Self.valid(draw),
              !previous.contains(where: { DiscoverTerms.fold($0.name) == DiscoverTerms.fold(title) }) else { return false }
        return write([draw] + previous, for: owner, replacing: previous)
    }

    func update(_ item: Saved, name: String, query: DiscoverQuery, for owner: RecommendationFeedback.Viewer,
                replacing previous: [Saved]) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = Saved(id: item.id, name: title, query: query, home: item.home)
        guard let index = previous.firstIndex(of: item), Self.valid(updated),
              !previous.contains(where: { $0.id != item.id && DiscoverTerms.fold($0.name) == DiscoverTerms.fold(title) })
        else { return false }
        var next = previous
        next[index] = updated
        return write(next, for: owner, replacing: previous)
    }

    func setHome(_ item: Saved, enabled: Bool, for owner: RecommendationFeedback.Viewer,
                 replacing previous: [Saved]) -> Bool {
        guard let index = previous.firstIndex(of: item), item.onHome != enabled else { return false }
        var next = previous
        next[index].home = enabled ? true : nil
        return write(next, for: owner, replacing: previous)
    }

    func moveHome(_ item: Saved, by step: Int, for owner: RecommendationFeedback.Viewer,
                  replacing previous: [Saved]) -> Bool {
        let slots = previous.indices.filter { previous[$0].onHome }
        guard step == -1 || step == 1, let source = slots.firstIndex(where: { previous[$0] == item }),
              slots.indices.contains(source + step) else { return false }
        var next = previous
        next.swapAt(slots[source], slots[source + step])
        return write(next, for: owner, replacing: previous)
    }

    func remove(_ item: Saved, for owner: RecommendationFeedback.Viewer, replacing previous: [Saved]) -> Bool {
        guard previous.contains(item) else { return false }
        return write(previous.filter { $0.id != item.id }, for: owner, replacing: previous)
    }

    private func write(_ draws: [Saved], for owner: RecommendationFeedback.Viewer, replacing previous: [Saved]) -> Bool {
        guard !Task.isCancelled, feedback.viewer == owner, read(for: owner) == previous,
              let data = try? JSONEncoder().encode(draws), data.count <= 128 * 1024 else { return false }
        VortXSyncManager.suppressHousekeeping { [defaults] in
            if draws.isEmpty { defaults.removeObject(forKey: owner.drawKey) }
            else { defaults.set(data, forKey: owner.drawKey) }
        }
        guard feedback.viewer == owner, defaults.data(forKey: owner.drawKey) == (draws.isEmpty ? nil : data) else { return false }
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return true
    }
}

enum DiscoverPicks {
    /// Evaluate each raw page before filtering or collapsing IDs. A hidden alias on
    /// another page is a veto even if it would fail the viewer's search terms.
    static func titles(in discover: CoreDiscover, query: DiscoverQuery, mask: RecommendationFeedback.Mask?,
                       region: String?, now: Date) -> [PickTogether.Title] {
        guard let mask else { return [] }
        var strict = query
        strict.restored = true
        let future = query.filters.upcomingOnly || query.terms.stage == .announced
        return PickTogether.titles(in: discover, filters: query.filters, region: region,
            inspectLoadedPages: true, includeFuture: future,
            matches: { strict.matches($0, now: now) },
            sameEvidence: { a, b in
                guard a.discoverVotes == b.discoverVotes, a.discoverStatus == b.discoverStatus,
                      a.premiere == b.premiere, a.discoverStage(now: now) == b.discoverStage(now: now)
                else { return false }
                return a.channels == b.channels
            }, allows: mask.allows)
    }

    static func records(_ titles: [PickTogether.Title]) -> [RandomPickPolicy.Record] {
        titles.map { title in
            let item = title.meta
            return .init(identity: .init(type: item.type, id: item.id), title: item.name,
                         subtitle: item.type.capitalized, metadata: [item.poster, item.background, item.logo, item.releaseInfo])
        }
    }
}

/// One settled page per mounted screen. Unrelated engine publications must not
/// repeatedly fold descriptions. A time-dependent result expires at the next fact.
final class DiscoverResultPage {
    private var last: (generation: String, query: DiscoverQuery, when: Date, zone: TimeZone, items: [CoreMeta])?
    private(set) var expires: Date?

    func matches(_ source: @autoclosure () -> [CoreMeta], generation: String?, query: DiscoverQuery, now: Date) -> [CoreMeta] {
        if let last, last.generation == generation, last.query == query, last.when <= now,
           last.zone == .current, expires.map({ now < $0 }) ?? true { return last.items }
        last = nil
        expires = nil
        let items = source()
        guard query.isActive else { return items }
        if query.terms.taste?.eras.contains(.recent) == true {
            expires = Calendar(identifier: .gregorian).dateInterval(of: .year, for: now)?.end
        }
        let matches = items.filter { item in
            if query.filters.upcomingOnly || query.terms.stage != nil {
                var dates = [item.premiere.date]
                if query.terms.stage != nil {
                    let channels = item.channels
                    dates += [channels.cinema.date, channels.digital.date, channels.physical.date]
                }
                for case let date? in dates where date > now {
                    expires = min(expires ?? date, date)
                }
            }
            return query.matches(item, now: now)
        }
        if let generation { last = (generation, query, now, .current, matches) }
        return matches
    }
}
