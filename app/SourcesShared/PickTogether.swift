import Foundation

/// Only the guests in this sheet vote. Profile preferences and viewing history are never inputs.
struct PickTogether {
    typealias Ceiling = CatalogueAdmission.Ceiling
    enum Length: CaseIterable { case either, short, long }

    enum Mood: CaseIterable {
        case any, upbeat, adventurous, suspenseful, heartfelt

        var genres: [String] {
            switch self {
            case .any: []
            case .upbeat: ["Comedy", "Family"]
            case .adventurous: ["Action", "Adventure"]
            case .suspenseful: ["Mystery", "Thriller"]
            case .heartfelt: ["Drama", "Romance"]
            }
        }
    }

    struct Person {
        var likes = Set<String>()
        var avoids = Set<String>()
        var minutes: Int?
        var ceiling = Ceiling.unrestricted
        var length = Length.either
        var mood = Mood.any

        mutating func cycle(_ genre: String) {
            if likes.remove(genre) != nil { avoids.insert(genre) }
            else if avoids.remove(genre) == nil { likes.insert(genre) }
        }
    }

    private(set) var people = [Person(), Person()]
    private(set) var confirmed = Set<Int>()

    mutating func resize(_ count: Int) {
        guard (2...6).contains(count), count != people.count else { return }
        people = Array(people.prefix(count)) + Array(repeating: Person(), count: max(0, count - people.count))
        confirmed.removeAll()
    }

    mutating func edit(_ index: Int, change: (inout Person) -> Void) {
        guard people.indices.contains(index) else { return }
        confirmed.remove(index)
        change(&people[index])
    }

    mutating func confirm(_ index: Int) {
        if people.indices.contains(index) { confirmed.insert(index) }
    }

    func ranked(_ titles: [Title], broaden: Bool = false) -> [Match] {
        guard confirmed.count == people.count else { return [] }
        return Self.rank(titles, for: people, broaden: broaden)
    }

    typealias Title = CatalogueAdmission.Title

    struct Match {
        let title: Title
        let supporters: Int
        let genres: [String]
        let lengthVotes: Int
        let moods: [Mood]
    }

    struct Deck {
        private let matches: [Match]
        private(set) var position = 0
        init(_ matches: [Match]) { self.matches = matches }
        var current: Match? { matches.isEmpty ? nil : matches[position] }
        var count: Int { matches.count }
        mutating func next() { if count > 1 { position = (position + 1) % count } }
    }

    /// One vote per guest per category, regardless of how many genres they tapped.
    /// Prefer reaching more people before granting anyone a second preference.
    static func rank(_ titles: [Title], for people: [Person], broaden: Bool = false) -> [Match] {
        guard (2...6).contains(people.count) else { return [] }
        let avoids = people.reduce(into: Set<String>()) { $0.formUnion(genreLabels($1.avoids)) }
        let votes = people.map { (likes: genreLabels($0.likes), length: $0.length, mood: $0.mood) }
        let wantsGenre = votes.contains { !$0.likes.isEmpty }
        let latest = people.compactMap(\.minutes).min()
        let ceiling = people.map(\.ceiling.rawValue).min() ?? Ceiling.unrestricted.rawValue
        var scored: [(match: Match, score: Int)] = []
        for title in titles.prefix(limit) {
            if let latest, title.minutes.map({ $0 <= latest }) != true { continue }
            if ceiling < Ceiling.unrestricted.rawValue {
                guard let rating = title.rating, let level = CatalogueAdmission.ratings[rating], level.rawValue <= ceiling else { continue }
            }
            guard avoids.isEmpty || (!title.genres.isEmpty && title.genres.isDisjoint(with: avoids)) else { continue }
            var supporters = 0, genreVotes = 0, lengthVotes = 0
            var liked = Set<String>()
            var moods: [Mood] = []
            for person in votes {
                if !title.genres.isDisjoint(with: person.mood.genres) { moods.append(person.mood) }
                let overlap = title.genres.intersection(person.likes)
                let length = title.minutes.map { ($0 <= 90 ? Length.short : .long) == person.length } ?? false
                if !overlap.isEmpty { genreVotes += 1; liked.formUnion(overlap) }
                if length { lengthVotes += 1 }
                if length || !overlap.isEmpty { supporters += 1 }
            }
            guard broaden || !wantsGenre || genreVotes > 0 else { continue }
            scored.append((Match(title: title, supporters: supporters, genres: liked.sorted(), lengthVotes: lengthVotes, moods: moods),
                           genreVotes + lengthVotes))
        }
        // Stable ties preserve the visible catalog's order.
        return scored.sorted {
            if $0.match.supporters != $1.match.supporters { return $0.match.supporters > $1.match.supporters }
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.match.moods.count > $1.match.moods.count
        }.map(\.match)
    }

    static let limit = 180

    /// Apply the bound before flattening pages, checking feedback or decoding any catalog text.
    /// A second record with contradictory evidence disqualifies the whole typed identity.
    static func titles(in discover: CoreDiscover, filters: DiscoverFilters, region: String? = nil,
                       inspectLoadedPages: Bool = false, includeFuture: Bool = false,
                       matches: (CoreMeta) -> Bool = { _ in true },
                       sameEvidence: (CoreMeta, CoreMeta) -> Bool = { _, _ in true },
                       allows: (_ type: String, _ id: String) -> Bool) -> [Title] {
        guard let first = discover.catalog.first, first.pageGeneration?.isEmpty == false,
              publicOrigin(first.request.base), first.request.path.resource == "catalog", ["movie", "series"].contains(first.request.path.type)
        else { return [] }
        let year = Calendar.current.component(.year, from: Date())
        var ordered = [Data](), accepted = [Data: Title](), rejected = Set<Data>()
        var previews = [CoreMeta]()
        // A UI pick must account for disagreements on later pages, including an alias
        // absent from the filtered grid. Decline an oversized or unsettled snapshot.
        var budget = inspectLoadedPages ? 4_096 : limit
        if inspectLoadedPages && discover.catalog.count > 64 { return [] }
        for page in discover.catalog.prefix(inspectLoadedPages ? 64 : 12) {
            guard budget > 0, page.pageGeneration?.isEmpty == false, let items = page.content?.ready,
                  page.request.base == first.request.base, page.request.path.resource == "catalog",
                  page.request.path.id == first.request.path.id, page.request.path.type == first.request.path.type
            else {
                if inspectLoadedPages { return [] }
                break
            }
            if inspectLoadedPages, items.count > budget { return [] }
            let pageItems = items.prefix(budget)
            budget -= pageItems.count
            previews.append(contentsOf: pageItems)
        }
        let index = CatalogueAdmission.MovieAliases(previews)
        for meta in previews {
            guard meta.type == first.request.path.type, meta.id.utf8.count <= 512,
                  let aliases = index.aliases(for: meta) else { continue }
            let key = CatalogueAdmission.key(id: meta.id, aliases: aliases)
            guard !rejected.contains(key), allows(meta.type, meta.id),
                  aliases.allSatisfy({ $0 == meta.id || allows(meta.type, $0) }),
                  let title = CatalogueAdmission.preview(meta, region: region, includeFuture: includeFuture),
                  matches(meta), !filters.isActive || visible(title, filters: filters, year: year),
                  accepted[key]?.sameFacts(as: title) != false,
                  accepted[key].map({ sameEvidence($0.meta, meta) }) != false else {
                rejected.insert(key)
                continue
            }
            if accepted[key] == nil { accepted[key] = title; ordered.append(key) }
        }
        return ordered.compactMap { rejected.contains($0) ? nil : accepted[$0] }
    }

    /// Configured manifests can represent personal collections despite an ordinary catalog name.
    /// Keep public subpaths while withholding credentials, query controls and opaque configurations.
    static func publicOrigin(_ raw: String) -> Bool {
        guard raw.utf8.count <= 8192, !raw.contains("\\"),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), host.utf8.count <= 253,
              host.range(of: #"\A[a-z0-9.-]+\.[a-z]{2,}\z"#, options: .regularExpression) != nil,
              ![".local", ".internal", ".localdomain", ".localhost", ".lan", ".home", ".arpa", ".onion"].contains(where: host.hasSuffix),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.url != nil else { return false }
        let parts = url.percentEncodedPath.split(separator: "/")
        guard parts.count <= 12, parts.last?.lowercased() == "manifest.json" else { return false }
        return parts.dropLast().allSatisfy { path in
            let name = String(path)
            return safeCatalog(name)
                && name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$"#, options: .regularExpression) != nil
                && name.range(of: #"(?i)token|secret|password|auth|api[-_]?key|session|credential|bearer|[a-z0-9]{24,}|[a-f0-9]{8}-[a-f0-9]{4}-"#,
                              options: .regularExpression) == nil
        }
    }

    /// Discover normally leaves missing fields visible. A group limit requires affirmative evidence.
    private static func visible(_ title: Title, filters: DiscoverFilters, year: Int) -> Bool {
        if !filters.ageRatings.isEmpty {
            guard let rating = title.rating, filters.ageRatings.contains(rating) else { return false }
        }
        if filters.minMinutes != nil || filters.maxMinutes != nil {
            guard let time = title.minutes, time >= (filters.minMinutes ?? 0),
                  time <= (filters.maxMinutes ?? .max) else { return false }
        }
        if !filters.includedGenres.isEmpty || !filters.excludedGenres.isEmpty {
            guard !title.genres.isEmpty, title.genres.isDisjoint(with: genreLabels(filters.excludedGenres)),
                  filters.includedGenres.isEmpty || !title.genres.isDisjoint(with: genreLabels(filters.includedGenres))
            else { return false }
        }
        return filters.matches(title.meta, currentYear: year)
    }

    static func safeCatalog(_ label: String) -> Bool { CatalogueAdmission.safeCatalog(label) }

    private static func genreLabels(_ labels: Set<String>) -> Set<String> { CatalogueAdmission.genreLabels(labels) }
}

/// Discover picks and shared cast must agree on card restrictions and verified title aliases.
enum CatalogueAdmission {
    enum Ceiling: Int, CaseIterable { case general, pg, teen, unrestricted }

    struct Evidence: Equatable, Sendable {
        var certificate: String?
        var year: String?
        var day: String?

        mutating func merge(_ other: Self) -> Bool {
            guard certificate == nil || other.certificate == nil || certificate == other.certificate,
                  year == nil || other.year == nil || year == other.year,
                  day == nil || other.day == nil || day == other.day else { return false }
            certificate = certificate ?? other.certificate
            year = year ?? other.year
            day = day ?? other.day
            return true
        }

        mutating func release(_ raw: String, info: Bool = false, includeFuture: Bool = false) -> Bool {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = text.utf8.prefix(4)
            guard start.count == 4, start.allSatisfy({ (48...57).contains($0) }) else { return info }
            let year = String(text.prefix(4))
            guard let number = Int(year), includeFuture || number <= Calendar.current.component(.year, from: Date()) else { return false }
            let date = text.prefix(10)
            if date.count == 10, date.dropFirst(4).first == "-", date.dropFirst(7).first == "-" {
                let instant = String(date) + "T00:00:00Z"
                guard let parsed = try? Date(instant, strategy: .iso8601), parsed.ISO8601Format() == instant,
                      includeFuture || parsed <= Date() else { return false }
                return merge(.init(year: year, day: String(date)))
            }
            return info && merge(.init(year: year))
        }
    }

    struct Title: Sendable {
        let meta: CoreMeta
        let genres: Set<String>
        let minutes: Int?
        let rating: String?
        let evidence: Evidence

        func sameFacts(as other: Title) -> Bool {
            meta.type == other.meta.type && meta.name == other.meta.name && genres == other.genres
                && minutes == other.minutes && evidence == other.evidence
        }

        func agrees(with other: Title) -> Bool {
            meta.id.utf8.elementsEqual(other.meta.id.utf8) && sameFacts(as: other)
        }
    }

    /// A later movie preview may connect two earlier IDs. Resolve those links before
    /// admitting either card. A video ID on a series describes an episode, not its title.
    struct MovieAliases {
        private var linked = [String: Set<String>]()
        private var invalid = Set<String>()

        init(_ previews: [CoreMeta], known: [[String]] = []) {
            for ids in known { connect(Set(ids.flatMap { CatalogueAdmission.aliases(type: "movie", id: $0) })) }
            for card in previews where card.type == "movie" {
                guard let video = card.behaviorHints?.defaultVideoId,
                      HomeProjection.identity(type: "movie", id: video) != nil else { continue }
                let ids = CatalogueAdmission.aliases(type: card.type, id: card.id)
                guard !ids.isEmpty else { continue }
                connect(ids.union(CatalogueAdmission.aliases(type: card.type, id: video)))
            }
        }

        private mutating func connect(_ ids: Set<String>) {
            var group = ids
            for id in ids {
                if let existing = linked[id] { group.formUnion(existing) }
            }
            // Bound provider fan-out and reject contradictory identity claims.
            guard group.count <= 32, invalid.isDisjoint(with: group),
                  group.filter({ $0.hasPrefix("tt") && HomeProjection.identity(type: "movie", id: $0) != nil }).count <= 1,
                  Set(group.filter { $0.hasPrefix("tmdb:") }.compactMap { $0.split(separator: ":").last }).count <= 1
            else { invalid.formUnion(group); return }
            for id in group { linked[id] = group }
        }

        func aliases(for card: CoreMeta) -> Set<String>? {
            let ids = CatalogueAdmission.aliases(type: card.type, id: card.id)
            guard card.type == "movie" else { return ids }
            guard invalid.isDisjoint(with: ids) else { return nil }
            return ids.lazy.compactMap { linked[$0] }.first?.union(ids) ?? ids
        }
    }

    /// Only recognised aliases can change a key. Treat all other IDs as opaque UTF-8.
    static func key(id: String, aliases: Set<String>) -> Data {
        guard aliases.count > 1 else { return Data(id.utf8) }
        if let imdb = aliases.first(where: { HomeProjection.identity(type: "movie", id: $0) != nil }) {
            return Data(imdb.utf8)
        }
        return Data((aliases.map { $0.lowercased() }.min() ?? id).utf8)
    }

    /// Only documented, typed spellings are interchangeable. Preserve the exact
    /// identifier of the admitted card when navigating, including opaque IDs.
    static func aliases(type: String, id: String) -> Set<String> {
        guard type == "movie" || type == "series", PortableWatchHistory.validID(id) else { return [] }
        let lower = id.lowercased()
        let imdb = lower.hasPrefix("imdb:") ? String(lower.dropFirst(5)) : lower
        if lower.hasPrefix("imdb:"), !imdb.hasPrefix("tt") { return [] }
        if type == "movie", let film = FilmWatchOrders.bundled?.match(type: type, ids: [imdb])?.current {
            return Set(film.aliases + [id, "imdb:" + film.imdb])
        }
        if lower.hasPrefix("imdb:") || imdb.hasPrefix("tt") {
            guard HomeProjection.identity(type: type, id: imdb) != nil else { return [] }
            return [id, imdb, "imdb:" + imdb]
        }
        let parts = lower.components(separatedBy: ":")
        guard let provider = parts.first, ["tmdb", "tvdb", "kitsu", "anilist", "mal", "anidb"].contains(provider) else {
            return [id]
        }
        guard let digits = parts.last, digits.count <= 10, let number = Int(digits),
              number > 0, String(number) == digits else { return [] }
        var variants: Set<String> = [provider + ":" + digits]
        if provider == "tmdb" || provider == "tvdb" {
            for kind in type == "series" ? ["series", "tv", "show"] : ["movie"] {
                variants.insert(provider + ":" + kind + ":" + digits)
            }
        }
        return variants.contains(lower) ? variants.union([id]) : []
    }

    /// Combined TV genres and common movie synonyms must not bypass the same guest’s veto.
    fileprivate static func genreLabels(_ labels: Set<String>) -> Set<String> {
        var result = Set<String>()
        for label in labels {
            for piece in label.split(whereSeparator: { "&/,|;".contains($0) }) {
                let name = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let key = name.lowercased().filter(\.isLetter)
                result.insert(key == "scifi" || key == "sciencefiction" ? "Sci-Fi" : name.capitalized)
            }
        }
        return result
    }

    private static func safeKeyword(_ value: String) -> Bool {
        value.passesDisplayCheck { text in
            guard safe(text) else { return false }
            let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !["spoiler", "spoilers"].contains(label.lowercased())
        }
    }

    private static func safeRating(_ value: String) -> Bool {
        value.passesDisplayCheck { text in
            CoreLink.eligibleCertificate(text) && safe(text)
        }
    }

    fileprivate static let ratings: [String: Ceiling] = [
        "G": .general, "TV-Y": .general, "TV-G": .general, "TV-Y7": .pg, "PG": .pg,
        "TV-PG": .pg, "PG-13": .teen, "TV-14": .teen, "R": .unrestricted, "TV-MA": .unrestricted
    ]

    static func safeCatalog(_ label: String) -> Bool {
        label.passesDisplayCheck(safeCatalogText)
    }

    private static func safeCatalogText(_ label: String) -> Bool {
        guard safe(label) else { return false }
        let text = label.lowercased().filter(\.isLetter)
        return !["foryou", "history", "watchlist", "continuewatching", "becauseyou", "recentlywatched",
                 "recommend", "library", "mylist", "private", "favorites", "favourites", "personalized",
                 "personalised", "debrid", "downloads", "search", "recentlyplayed", "mymovies",
                 "myshows", "mypicks", "saved", "upnext", "watchagain"].contains(where: text.contains)
    }

    private static func safe(_ text: String) -> Bool {
        guard text.utf8.count <= 512, text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let unsafeText else { return false }
        return unsafeText.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
    }

    private static let unsafeText = try? NSRegularExpression(
        pattern: #"(?i)://|www\.|@|(?:auth(?:orization)?|token|api[_-]?key|password|secret)\s*[:=]|bearer\s+|(?:^|[^a-z0-9])(?:xxx|nsfw|adult|porn\w*|hentai|erotica|explicit|ecchi|sensitive|nc-17)(?:$|[^a-z0-9])|18\+"#)

    private static func matchesRegion(_ codes: [String], region: String?, allowed: Bool) -> Bool {
        guard let region, region.utf8.count == 2, codes.count <= 256,
              codes.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) } })
        else { return false }
        return codes.contains(where: { $0.uppercased() == region.uppercased() }) == allowed
    }

    private static func visible(_ meta: CoreMeta, region: String?, includeFuture: Bool) -> Bool {
        let denied = [meta.previewAdult, meta.previewIsAdult, meta.previewNSFW, meta.previewIsNSFW,
                      meta.previewSensitive, meta.previewIsSensitive, meta.previewHidden, meta.previewIsHidden,
                      meta.previewDismissed, meta.previewNotInterested, meta.previewIsLive, meta.previewRegionBlocked,
                      meta.previewPrivate, meta.previewIsPrivate, meta.previewLive, meta.snakeLiveFlag,
                      meta.previewRestricted, meta.previewIsRestricted, meta.previewBlocked, meta.previewScheduled,
                      meta.previewIsScheduled, meta.previewSnakeIsScheduled, meta.previewGeoBlocked,
                      meta.previewHiddenRecommendations, meta.previewSnakeSchedule, meta.previewExplicit,
                      meta.previewIsExplicit, meta.previewSnakeExplicit, meta.previewSpoiler,
                      meta.previewIsSpoiler, meta.previewSnakeSpoiler]
        let required = [meta.previewAvailableInRegion, meta.previewRegionAvailable, meta.previewVisible,
                        meta.previewAvailable]
        if let alias = meta.previewAliasID, alias.value?.utf8.elementsEqual(meta.id.utf8) != true { return false }
        for flag in [meta.previewUpcoming, meta.previewUnreleased].compactMap({ $0 }) {
            guard let value = flag.value, !value || includeFuture else { return false }
        }
        if let released = meta.previewIsReleased, released.value != true && !(includeFuture && released.value == false) {
            return false
        }
        let hints = meta.behaviorHints
        guard denied.compactMap({ $0 }).allSatisfy({ $0.value == false }),
              required.compactMap({ $0 }).allSatisfy({ $0.value == true }),
              meta.hasScheduledVideos == nil || meta.hasScheduledVideos?.value == false,
              hints?.excludesGroupPicks != true, includeFuture || hints?.futureOnly != true else { return false }
        for (field, allowed) in [(meta.previewAllowedRegions, true), (meta.previewAvailableRegions, true),
                                 (meta.previewBlockedRegions, false), (hints?.allowedRegions, true),
                                 (hints?.availableRegions, true), (hints?.blockedRegions, false)] {
            guard let field else { continue }
            guard let codes = field.value, matchesRegion(codes, region: region, allowed: allowed) else { return false }
        }
        return true
    }

    static func preview(_ meta: CoreMeta, region: String?, includeFuture: Bool = false) -> Title? {
        guard meta.id.first?.isWhitespace == false, meta.id.last?.isWhitespace == false, safe(meta.id),
              meta.name.passesDisplayCheck(safe),
              (meta.links?.count ?? 0) <= 64, (meta.releaseInfo?.utf8.count ?? 0) <= 128 else { return nil }
        guard !meta.excludesTitleSearch, visible(meta, region: region, includeFuture: includeFuture) else { return nil }
        var evidence = Evidence()
        if let info = meta.releaseInfo, !evidence.release(info, info: true, includeFuture: includeFuture) { return nil }
        let years = [meta.previewYear, meta.previewReleaseYear].compactMap { $0 } + (meta.behaviorHints?.years ?? [])
        for year in years {
            guard let text = year.value, evidence.release(text, info: true, includeFuture: includeFuture) else { return nil }
        }
        let stamps = [meta.released, meta.releaseDate, meta.previewReleaseDate, meta.previewFirstAirDate]
            .compactMap { $0 } + (meta.behaviorHints?.releaseStamps ?? [])
        for stamp in stamps {
            guard let text = stamp.value, evidence.release(text, includeFuture: includeFuture) else { return nil }
        }
        var genres = Set<String>(), ratings = Set<String>(), times = Set<Int>()
        var unknownTime = false
        func addGenre(_ value: String) -> Bool {
            guard value.utf8.count <= 64, value.passesDisplayCheck(safe) else { return false }
            let labels = genreLabels([value])
            guard !labels.isEmpty else { return false }
            genres.formUnion(labels)
            return true
        }
        guard let keywords = meta.previewKeywordLabels, keywords.allSatisfy(safeKeyword),
              let labels = meta.previewGenreLabels, labels.allSatisfy(addGenre) else { return nil }
        for field in [meta.previewRuntime, meta.previewDuration].compactMap({ $0 }) {
            if let raw = field.value, let time = duration(raw) { times.insert(time) }
            else { unknownTime = true }
        }
        for field in [meta.previewRuntimeMinutesField, meta.previewDurationMinutes].compactMap({ $0 }) {
            if let value = field.value, (1...1440).contains(value) { times.insert(value) }
            else { unknownTime = true }
        }
        let certificates = [meta.previewCertification, meta.previewAgeRating, meta.previewContentRating,
                            meta.previewMPAA, meta.previewMPAARating, meta.previewRated, meta.previewMaturityRating,
                            meta.previewMaturity, meta.previewParentalRating]
        for field in certificates.compactMap({ $0 }) + (meta.behaviorHints?.certificates ?? []) {
            guard let value = field.value, safeRating(value) else { return nil }
            ratings.insert(value.trimmingCharacters(in: .whitespaces).uppercased())
        }
        for link in meta.links ?? [] {
            guard !link.restrictedForDiscovery, link.category.utf8.count <= 64 else { return nil }
            let category = link.category.lowercased().filter(\.isLetter)
            switch category {
            case "genre", "genres":
                guard addGenre(link.name) else { return nil }
            case "keyword", "keywords":
                guard safeKeyword(link.name) else { return nil }
            case "released", "releasedate", "releaseinfo", "firstairdate", "year", "releaseyear":
                let yearOnly = ["releaseinfo", "year", "releaseyear"].contains(category)
                guard link.name.utf8.count <= 128, evidence.release(link.name, info: yearOnly, includeFuture: includeFuture) else { return nil }
            case "certification", "mpaa", "mpaarating", "rated", "contentrating", "agerating",
                 "maturityrating", "maturity", "parentalrating":
                guard safeRating(link.name) else { return nil }
                ratings.insert(link.name.trimmingCharacters(in: .whitespaces).uppercased())
            case "runtime", "duration", "runtimeminutes", "durationminutes":
                // Reject a malformed link before the ordinary, permissive Discover scanner sees it.
                guard let value = duration(link.name) else { return nil }
                times.insert(value)
            case "explicit", "isexplicit", "spoiler", "isspoiler",
                 "adult", "isadult", "sensitive", "issensitive", "nsfw", "isnsfw", "hidden", "ishidden",
                 "dismissed", "notinterested", "regionblocked", "live", "islive", "hasscheduledvideos", "private", "isprivate",
                 "restricted", "isrestricted", "blocked", "scheduled", "isscheduled",
                 "geoblocked", "hiddenfromrecommendations":
                guard link.name.utf8.count <= 5, link.name.lowercased() == "false" else { return nil }
            case "upcoming", "unreleased", "isreleased":
                guard link.name.utf8.count <= 5, let flag = Bool(link.name.lowercased()),
                      includeFuture || flag == (category == "isreleased") else { return nil }
            case "availableinregion", "regionavailable", "available", "visible":
                guard link.name.utf8.count <= 4, link.name.lowercased() == "true" else { return nil }
            case "allowedregions", "availableregions", "blockedregions":
                guard link.name.utf8.count <= 1024 else { return nil }
                let regions = link.name.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard matchesRegion(regions, region: region, allowed: category != "blockedregions") else { return nil }
            default: break
            }
        }
        // A series preview does not identify a specific episode whose time we could guarantee.
        let minutes = meta.type == "movie" && !unknownTime && times.count == 1 ? times.first : nil
        guard ratings.count <= 1 else { return nil }
        evidence.certificate = ratings.first
        let rating = ratings.first.flatMap { Self.ratings[$0] == nil ? nil : $0 }
        return Title(meta: meta, genres: genres, minutes: minutes, rating: rating, evidence: evidence)
    }

    /// Validate the whole field. In particular, never interpret a sign, range or seconds as minutes.
    private static let clock = try? NSRegularExpression(
        pattern: #"^\s*(?:([0-9]{1,2})\s*h(?:ours?|rs?)?\s*)?(?:([0-9]{1,4})\s*(?:m(?:in(?:ute)?s?)?)?)?\s*$"#,
        options: .caseInsensitive)

    private static func duration(_ raw: String) -> Int? {
        guard raw.utf8.count <= 40,
              let match = clock?.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return nil }
        func number(_ index: Int) -> Int? {
            Range(match.range(at: index), in: raw).flatMap { Int(raw[$0]) }
        }
        let hours = number(1), minutes = number(2) ?? 0
        guard hours == nil || minutes < 60 else { return nil }
        let total = (hours ?? 0) * 60 + minutes
        return (1...1440).contains(total) ? total : nil
    }
}
