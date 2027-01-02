import Foundation

/// Which kind of title a search page shows first when no name matches exactly.
enum SearchRowOrder {
    /// A show and the films made from it share the start of their names. Part of that name means
    /// the show, so its row must not wait below a row of films ("Demon Slayer"). A film that
    /// carries the show's whole name itself keeps the films first ("Spider-Man").
    static func showLeads(_ shows: [String], over films: [String], for query: String) -> Bool {
        let term = words(query), films = films.map(words)
        guard let film = films.first, !term.isEmpty, film != term, !shows.isEmpty else { return false }
        let typed = term.joined(separator: " ")
        if term.count > 1, let kind = term.last, ["anime", "series"].contains(kind) {
            // "Divergent series" and "Your Name anime" ask for films that carry those words, unless a show has that very name.
            func named(_ name: [String]) -> Bool { name.drop { $0 == "the" } == term.dropLast().drop { $0 == "the" } }
            return !films.contains { $0.joined(separator: " ").contains(typed) }
                && (!films.contains(where: named) || shows.map(words).contains(where: named))
        }
        return shows.prefix(3).map(words).contains { show in
            !show.isEmpty && show.count < film.count && film.starts(with: show)
                && show.joined(separator: " ").contains(typed) && !films.contains(show)
        }
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

/// Titles the current viewer can already see. Keep this local and bounded while
/// the provider search is debounced, then retain the provider's richer card.
struct LiveTitleMatches {
    private let query: String
    private var seen = Set<[String]>()
    private var exact: [CoreMeta] = [], prefixes: [CoreMeta] = [], others: [CoreMeta] = []
    var items: [CoreMeta] { exact + prefixes + others }

    init(query: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum Rank { case exact, prefix, contains, other }
    private static func rank(_ title: String, _ term: String) -> Rank {
        guard !term.isEmpty, let range = title.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) else {
            return .other
        }
        if range.lowerBound == title.startIndex { return range.upperBound == title.endIndex ? .exact : .prefix }
        return .contains
    }

    mutating func include(_ item: CoreMeta) {
        guard item.type == "movie" || item.type == "series",
              !item.id.isEmpty, !item.indicatesLive, !item.hiddenFromTitleResults else { return }
        insert(type: item.type, id: item.id, name: item.name) { item }
    }

    mutating func includeSaved(_ item: CoreCWItem) {
        guard item.type == "movie" || item.type == "series", !item.id.isEmpty,
              item.removed != true, item.temp != true, item.previouslyWatched != true, !item.indicatesLive else { return }
        insert(type: item.type, id: item.id, name: item.name) {
            CoreMeta(id: item.id, type: item.type, name: item.name, poster: item.poster,
                     posterShape: nil, logo: nil, background: nil, description: nil, releaseInfo: nil, links: nil)
        }
    }

    private mutating func insert(type: String, id: String, name: String, card: () -> CoreMeta) {
        let rank = Self.rank(name, query)
        guard rank != .other, rank != .contains || query.count > 1, seen.insert([type, id]).inserted else { return }
        switch rank {
        case .exact: if exact.count < 12 { exact.append(card()) }
        case .prefix: if prefixes.count < 60 { prefixes.append(card()) }
        case .contains: if others.count < 30 { others.append(card()) }
        case .other: break
        }
    }

    /// Preserve provider order inside each band and keep alternate-language or fuzzy hits.
    static func ranked(_ items: [CoreMeta], for query: String) -> [CoreMeta] {
        let bands = Dictionary(grouping: items) { rank($0.name, query) }
        return [Rank.exact, .prefix, .contains, .other].flatMap { bands[$0] ?? [] }
    }
}

/// Disposable, local projection. Each row belongs to its own source slot, including when
/// two providers use the same opaque ID for different cuts or episode numbering.
struct TitleSearchRefinement: Sendable {
    struct Provider: Sendable {
        let name: String
        let types: Set<String>
    }

    struct Hit: Identifiable, Sendable {
        let id: Int
        let route, type, name: String
        let source, edition, year: String?
        let seasons: [Int]
        let regions, names, people: [String]
        fileprivate let keys: [String]
    }

    struct Filter: Equatable {
        var kind, year, region, person: String?
        var season: Int?
        var title = ""
    }

    private struct Route: Hashable {
        let type: String
        let bytes: Data
        init(_ type: String, _ id: String) {
            self.type = type
            bytes = Data(id.utf8)
        }
    }
    private let ambiguous: Set<Route>
    let hits: [Hit]
    let years, regions: [String]
    let seasons: [Int]
    let suggestion: String?
    let truncated: Bool
    private static let resultLimit = 4_096
    private static let savedLimit = 4_096

    init(query: String, results: [CoreMeta], saved: [CoreCWItem], providers: [String: Provider],
         hidden: Set<String>, region: String?, allows: (String, String) -> Bool) {
        var rows: [Hit] = []
        var people: [String] = [], unique = Set<String>()
        let search = Self.fold(query)
        truncated = results.count > Self.resultLimit || saved.count > Self.savedLimit

        let grouped = Dictionary(grouping: results.indices, by: { Route(results[$0].type, results[$0].id) })
        ambiguous = Set(grouped.compactMap { key, positions in
            // A single record can disagree with its own behavior hints.
            guard !Task.isCancelled else { return nil }
            return Self.conflicts(positions.map { results[$0] }) ? key : nil
        })
        let directAliases = results.compactMap { card -> [String]? in
            guard card.type == "movie", let video = card.searchDefaultVideoId?.value,
                  HomeProjection.identity(type: "movie", id: video) != nil else { return nil }
            return [card.id, video]
        }
        let movieAliases = CatalogueAdmission.MovieAliases(results, known: directAliases)
        var maskedMovies = Set<String>()
        for card in results where card.type == "movie" {
            if Task.isCancelled { break }
            guard let identity = movieAliases.aliases(for: card) else { maskedMovies.insert(card.id); continue }
            if identity.contains(where: { !allows(card.type, $0) }) { maskedMovies.formUnion(identity) }
        }

        func admitted(_ type: String, _ id: String) -> Bool {
            guard type == "movie" || type == "series", !id.isEmpty, id.utf8.count <= 512,
                  id.rangeOfCharacter(from: .controlCharacters) == nil, !id.contains("://"),
                  !id.hasPrefix("/"), !id.contains("?"), !id.contains("#"), allows(type, id) else { return false }
            // An unrecognised provider namespace is opaque. Never normalize its route.
            let aliases = CatalogueAdmission.aliases(type: type, id: id)
            if type == "movie", maskedMovies.contains(id) || !maskedMovies.isDisjoint(with: aliases) { return false }
            return aliases.allSatisfy { allows(type, $0) }
        }

        for (slot, entry) in results.prefix(Self.resultLimit).enumerated() {
            if Task.isCancelled { break }
            guard let key = entry.listingProvider, let provider = providers[key], provider.types.contains(entry.type),
                  let catalog = entry.listingCatalog, !hidden.contains(catalog),
                  admitted(entry.type, entry.id), !entry.indicatesLive, !entry.hiddenFromTitleResults else { continue }
            // A malformed year is unknown. Keep the existing visibility, rating and region checks.
            var card = entry
            if card.previewYear?.value == nil { card.previewYear = nil }
            if card.previewReleaseYear?.value == nil { card.previewReleaseYear = nil }
            guard let title = CatalogueAdmission.preview(card, region: region, includeFuture: true) else { continue }
            let details = Self.facts(card)
            let names = Self.names(card.name, aliases: details.names)
            let credits = details.people
            for person in credits where people.count <= 128 && unique.insert(person).inserted { people.append(person) }
            rows.append(Hit(id: slot, route: card.id, type: card.type, name: card.name,
                            source: provider.name, edition: details.edition, year: card.links?.contains(where: { !$0.searchVisible }) == true ? nil : title.evidence.year,
                            seasons: details.seasons, regions: details.regions, names: names,
                            people: credits, keys: names.map(Self.fold)))
        }

        // Only the current Library projection participates. A watched-only entry, unsaved
        // resume point or unrelated saved name must never become a search suggestion.
        if search.count >= 2 {
            for (slot, item) in saved.prefix(Self.savedLimit).enumerated() {
                if Task.isCancelled { break }
                guard item.removed != true, item.temp != true, item.previouslyWatched != true, !item.indicatesLive,
                      admitted(item.type, item.id), Self.label(item.name) != nil else { continue }
                let names = Self.names(item.name, aliases: [])
                let keys = names.map(Self.fold)
                guard keys.contains(where: { $0.contains(search) }) else { continue }
                rows.append(Hit(id: Self.resultLimit + slot, route: item.id, type: item.type, name: item.name,
                                source: nil, edition: nil, year: nil, seasons: [], regions: [],
                                names: names, people: [], keys: keys))
            }
        }
        hits = rows
        years = Set(rows.compactMap(\.year)).sorted(by: >)
        regions = Set(rows.flatMap(\.regions)).sorted()
        seasons = Set(rows.flatMap(\.seasons)).sorted()
        suggestion = Self.nearby(query, in: people)
    }

    /// Generic details can address a type and raw ID only. Do not let narrowing by year
    /// or provider turn a conflicting link into an apparently exact edition choice.
    func allowsDetails(for hit: Hit) -> Bool { !ambiguous.contains(Route(hit.type, hit.route)) }

    /// Providers can call the same cut an edition or a version. Compare every
    /// named field and require the thinner record to agree with the richer one.
    /// A record can legitimately supply both an edition and a cut.
    private struct Evidence {
        private var fields = [String: Data]()
        private var rows = [Int: Set<Data>]()

        mutating func accepts(_ claims: [(String, String?)]) -> Bool {
            var supplied = Set<Data>()
            for (field, value) in claims {
                guard let value, !value.isEmpty else { continue }
                let bytes = Data(value.utf8)
                if let prior = fields[field], prior != bytes { return false }
                fields[field] = bytes
                supplied.insert(bytes)
            }
            guard !supplied.isEmpty else { return true }
            guard rows.values.allSatisfy({ supplied.isSubset(of: $0) || $0.isSubset(of: supplied) }) else { return false }
            rows[supplied.count] = supplied
            return true
        }
    }

    private static func editions(_ card: CoreMeta) -> [(String, CoreMeta.SearchEdition?)] {
        let hints = card.behaviorHints
        return [("edition", card.edition), ("edition", hints?.edition), ("edition", card.editionName), ("edition", hints?.editionName),
                ("cut", card.cut), ("cut", hints?.cut), ("cut", card.cutName), ("cut", hints?.cutName),
                ("version", card.version), ("version", hints?.version), ("variant", card.variant), ("variant", hints?.variant)]
    }

    private static func directSeasons(_ card: CoreMeta) -> Set<Int> {
        let numbers = [card.season, card.seasonNumber, card.snakeSeasonNumber].compactMap { $0?.searchNumber }
        return Set(numbers + (card.behaviorHints?.seasonNumbers ?? []))
    }

    private static func conflicts(_ cards: [CoreMeta]) -> Bool {
        var years = Set<Int>(), seasons = Set<Int>()
        var labels = Evidence(), identifiers = Evidence(), shortcuts = Evidence()
        let distinctNames = cards.dropFirst().contains { $0.name != cards.first?.name }
        var commonNames: Set<String>?
        var videoSeasons = [Data: Int](), videoEpisodes = [Data: Int](), episodes = [[Int]: Data]()
        for card in cards {
            if Task.isCancelled { return true }
            if distinctNames {
                let keys = Set(names(card.name, aliases: facts(card).names).map(fold).filter { !$0.isEmpty })
                commonNames = commonNames?.intersection(keys) ?? keys
                if commonNames?.isEmpty == true { return true }
            }
            let hints = card.behaviorHints
            var namesOnRow: [(String, String?)] = [], ids: [(String, String?)] = []
            var videos: [(String, String?)] = [
                ("default", card.searchDefaultVideoId?.value), ("default", hints?.defaultVideoId),
                ("featured", card.searchFeaturedVideoId?.value), ("featured", hints?.featuredVideoId)
            ]
            for (field, item) in editions(card) {
                if let value = item?.value { namesOnRow.append((field, fold(value))) }
                for id in item?.identities ?? [] { ids.append((field, id)) }
            }
            let editionKeys = [card.editionId, card.editionID, card.snakeEditionId].compactMap { $0?.value }
            let cutKeys = [card.cutId, card.cutID, card.snakeCutId].compactMap { $0?.value }
            let versionKeys = [card.versionId, card.versionID, card.snakeVersionId].compactMap { $0?.value }
            for id in editionKeys + (hints?.editionIDs ?? []) { ids.append(("edition", id)) }
            for id in cutKeys + (hints?.cutIDs ?? []) { ids.append(("cut", id)) }
            for id in versionKeys + (hints?.versionIDs ?? []) { ids.append(("version", id)) }
            var dates = [card.releaseInfo, card.previewYear?.value, card.previewReleaseYear?.value,
                         card.released?.value, card.releaseDate?.value, card.previewReleaseDate?.value, card.previewFirstAirDate?.value]
            dates += card.behaviorHints?.years.map(\.value) ?? []
            dates += card.behaviorHints?.releaseStamps.map(\.value) ?? []
            for link in card.links ?? [] where link.category.utf8.count <= 48 {
                switch link.category.lowercased().filter(\.isLetter) {
                case "year", "releaseyear", "releaseinfo", "released", "releasedate", "firstairdate": dates.append(link.name)
                case "edition", "editionname": namesOnRow.append(("edition", fold(link.name)))
                case "cut", "cutname": namesOnRow.append(("cut", fold(link.name)))
                case "version", "variant": namesOnRow.append((link.category.lowercased().filter(\.isLetter), fold(link.name)))
                case "editionid": ids.append(("edition", link.name))
                case "cutid": ids.append(("cut", link.name))
                case "versionid": ids.append(("version", link.name))
                case "defaultvideoid": videos.append(("default", link.name))
                case "featuredvideoid": videos.append(("featured", link.name))
                default: break
                }
            }
            for value in dates.compactMap({ $0 }) where value.utf8.count >= 4 {
                if let year = Int(value.prefix(4)) { years.insert(year) }
            }
            guard years.count <= 1, labels.accepts(namesOnRow), identifiers.accepts(ids),
                  shortcuts.accepts(videos) else { return true }
            if card.type == "series" {
                // Only a scalar season identifies a shortcut. A list of available
                // seasons can differ between providers without changing identity.
                seasons.formUnion(directSeasons(card))
                if seasons.count > 1 { return true }
                for video in card.stationVideos?.value ?? [] {
                    if video.conflictingNumbers { return true }
                    guard !video.id.isEmpty else { continue }
                    let id = Data(video.id.utf8)
                    if let season = video.season {
                        if let previous = videoSeasons[id], previous != season { return true }
                        videoSeasons[id] = season
                    }
                    if let number = video.episode {
                        if let previous = videoEpisodes[id], previous != number { return true }
                        videoEpisodes[id] = number
                    }
                    guard let season = videoSeasons[id], let number = videoEpisodes[id] else { continue }
                    let position = [season, number]
                    if let previous = episodes[position], previous != id { return true }
                    episodes[position] = id
                }
            }
        }
        return false
    }

    func matches(_ filter: Filter) -> [Hit] {
        if filter == Filter() { return hits }
        let term = Self.fold(filter.title)
        guard !term.isEmpty || filter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return hits.filter { row in
            if let kind = filter.kind, row.type != kind { return false }
            if let year = filter.year, row.year != year { return false }
            if let region = filter.region, !row.regions.contains(region) { return false }
            if let season = filter.season, !row.seasons.contains(season) { return false }
            if let person = filter.person, !row.people.contains(person) { return false }
            return term.isEmpty || row.keys.contains { $0.contains(term) }
        }
    }

    static func label(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 192, PortableWatchHistory.validTitle(raw),
              !raw.hasPrefix("/"), raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.range(of: #"(?i)www\.|[<>@\\]|(?:auth|token|key|password|secret)\s*[:=]|bearer\s+"#,
                        options: .regularExpression) == nil else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fold(_ value: String) -> String {
        guard value.utf8.count <= 512 else { return "" }
        let text = value.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                 locale: Locale(identifier: "en_US_POSIX"))
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func names(_ name: String, aliases: [String]) -> [String] {
        var names = [name], seen: Set<String> = [fold(name)]
        for alias in aliases.prefix(32) {
            if let value = label(alias), seen.insert(fold(value)).inserted { names.append(value) }
        }
        // Transliteration is display/search evidence only. Never rewrite IDs, cut or season.
        for value in names.prefix(4) where !value.utf8.allSatisfy({ $0 < 128 }) {
            if let latin = label(value.applyingTransform(.toLatin, reverse: false)),
               seen.insert(fold(latin)).inserted { names.append(latin) }
        }
        return names
    }

    private struct Facts {
        var names: [String] = []
        var people: [String] = []
        var regions: [String] = []
        var seasons: [Int] = []
        var edition: String?
    }

    private static func facts(_ card: CoreMeta) -> Facts {
        var result = Facts()
        let aliases = [card.originalTitle, card.originalName, card.snakeOriginalTitle, card.snakeOriginalName,
                       card.aliases, card.alternateTitles, card.alternativeTitles, card.alternateNames, card.aka, card.transliterations]
        result.names = aliases.compactMap { $0 }.flatMap(\.values)
        result.people = [card.castRows, card.actors, card.actor].compactMap { $0 }.flatMap(\.names)
        var origins = [card.country, card.countries, card.region, card.originCountry, card.snakeOriginCountry]
            .compactMap { $0 }.flatMap(\.values)
        var numbers = card.seasons?.numbers ?? []
        let direct = directSeasons(card)
        if direct.count == 1, let value = direct.first { numbers.append(String(value)) }
        if let videos = card.stationVideos?.value {
            numbers += videos.prefix(512).compactMap { $0.season.map(String.init) }
        }
        var cuts: [String] = []
        for (_, item) in editions(card) {
            if let value = label(item?.value), !cuts.contains(value) { cuts.append(value) }
        }
        for link in (card.links ?? []).prefix(64) where link.searchVisible && link.category.utf8.count <= 48 {
            switch link.category.lowercased().filter(\.isLetter) {
            case "aka", "alias", "aliases", "alternatetitle", "alternativetitle", "originaltitle",
                 "alternatename", "originalname", "transliteration": result.names.append(link.name)
            case "cast", "actor", "actors": result.people.append(link.name)
            case "country", "countries", "region", "origincountry": origins.append(link.name)
            case "season", "seasonnumber": numbers.append(link.name)
            case "cut", "edition", "cutname", "editionname", "version", "variant":
                if let value = label(link.name), !cuts.contains(value) { cuts.append(value) }
            default: break
            }
        }
        result.edition = cuts.isEmpty ? nil : cuts.prefix(4).joined(separator: " · ")
        result.people = result.people.prefix(32).compactMap(CoreMetaItem.Credit.text)
        if card.type == "series" {
            result.seasons = Set(numbers.compactMap { raw -> Int? in
                guard raw.utf8.count <= 4, raw.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(raw)
            }).sorted()
        }
        let regions = origins.filter { $0.utf8.count <= 192 }.flatMap { $0.components(separatedBy: ",").prefix(16) }
        result.regions = Set(regions.compactMap { raw -> String? in
            guard raw.utf8.count <= 64, let name = label(raw), name.contains(where: \.isLetter),
                  name.allSatisfy({ $0.isLetter || $0.isWhitespace || "-.'’".contains($0) }) else { return nil }
            return name.utf8.count == 2 ? name.uppercased() : name
        }).sorted()
        return result
    }

    static func nearbyPerson(_ query: String, in people: [(id: Int, name: String)]) -> Int? {
        guard people.count <= 128, let name = nearby(query, in: people.map(\.name)) else { return nil }
        let ids = Set(people.filter { $0.name == name }.map(\.id))
        guard ids.count == 1, let id = ids.first, id > 0 else { return nil }
        return id
    }

    /// Only a unique one-edit name can prompt. Exact matches veto a correction.
    /// The prefix/suffix check is linear and also handles one adjacent transposition.
    static func nearby(_ query: String, in names: [String]) -> String? {
        func letters(_ text: String) -> [Character]? {
            guard text.utf8.count <= 128 else { return nil }
            let key = fold(text)
            guard (5...64).contains(key.count), key.filter(\.isLetter).count >= 5,
                  key.allSatisfy({ $0.isLetter || " .'-’".contains($0) }) else { return nil }
            return Array(key)
        }
        guard let input = letters(query), names.count <= 128 else { return nil }
        var winner: String?
        for name in names {
            guard let candidate = letters(name), abs(candidate.count - input.count) <= 1 else { continue }
            let first = zip(input, candidate).prefix(while: ==).count
            if first == max(input.count, candidate.count) { return nil }
            let a = input.dropFirst(first), b = candidate.dropFirst(first)
            if a.count == b.count {
                let swap = a.count >= 2 && a.first == b.dropFirst().first && b.first == a.dropFirst().first
                    && a.dropFirst(2).elementsEqual(b.dropFirst(2))
                guard swap || a.dropFirst().elementsEqual(b.dropFirst()) else { continue }
            } else {
                guard a.count > b.count ? a.dropFirst().elementsEqual(b) : b.dropFirst().elementsEqual(a) else { continue }
            }
            guard winner == nil || winner == name else { return nil }
            winner = name
        }
        return winner
    }
}
