import Foundation

/// Stated preferences are a copy made by an explicit tap. Editing a local preset
/// never writes back to For You, the current catalogue or the synced filter keys.
struct DiscoverTaste: Equatable, Codable {
    enum Kind: String, Codable { case movie, series }
    enum Rule: String, Codable { case include, exclude }
    enum Mood: String, Codable, CaseIterable {
        case upbeat, tense, imaginative, heartfelt

        var genres: Set<ForYouGenre> {
            switch self {
            case .upbeat: [.comedy, .family]
            case .tense: [.thriller, .mystery]
            case .imaginative: [.fantasy, .scifi]
            case .heartfelt: [.romance, .drama]
            }
        }
    }

    var kind: Kind?
    var mood: Mood?
    var anime: Rule?
    var anthology: Rule?
    var acclaimed = false
    var likes = Set<ForYouGenre>()
    var dislikes = Set<ForYouGenre>()
    var eras = Set<ForYouEra>()

    var valid: Bool { likes.isDisjoint(with: dislikes) }
    var activeCount: Int {
        [kind != nil, mood != nil, anime != nil, anthology != nil, acclaimed,
         !likes.isEmpty, !dislikes.isEmpty, !eras.isEmpty].filter { $0 }.count
    }

    mutating func cycle(_ genre: ForYouGenre) {
        if likes.remove(genre) != nil { dislikes.insert(genre) }
        else if dislikes.remove(genre) == nil { likes.insert(genre) }
    }

    mutating func useInterests(genres: [ForYouGenre], eras: [ForYouEra], anime: Bool) {
        likes = Set(genres)
        dislikes.subtract(likes)
        self.eras = Set(eras)
        if anime { self.anime = .include }
    }

    static func genreKey(_ genre: String) -> String {
        let key = genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["sci-fi", "science fiction"].contains(key) ? "scifi" : key
    }

    func matches(_ item: CoreMeta, now: Date) -> Bool {
        guard valid, item.type == "movie" || item.type == "series" || item.type == "anime",
              kind == nil || item.type == kind?.rawValue else { return false }
        if acclaimed {
            guard let score = item.discoverScore, score >= 7.5, let votes = item.discoverVotes, votes >= 1_000 else { return false }
        }
        if !eras.isEmpty {
            guard let year = item.discoverYear else { return false }
            let current = Calendar(identifier: .gregorian).component(.year, from: now)
            guard eras.contains(where: {
                let span = $0.years(currentYear: current)
                return year >= (span.from ?? 0) && year <= (span.to ?? current)
            }) else { return false }
        }
        if mood != nil || !likes.isEmpty || !dislikes.isEmpty || anime != nil || anthology != nil {
            guard let genres = item.discoverGenres else { return false }
            let names = Set(genres.map(Self.genreKey))
            if mood != nil || !likes.isEmpty || !dislikes.isEmpty {
                guard !names.isEmpty, names.isDisjoint(with: dislikes.map(\.rawValue)),
                      likes.isEmpty || !names.isDisjoint(with: likes.map(\.rawValue)) else { return false }
                if let mood, names.isDisjoint(with: mood.genres.map(\.rawValue)) { return false }
            }
            if anime != nil || anthology != nil {
                guard let keywords = item.discoverKeywords else { return false }
                var tags = names.union(keywords.map(Self.genreKey))
                if item.type == "anime" { tags.insert("anime") }
                guard !tags.isEmpty else { return false }
                if let anime, tags.contains("anime") != (anime == .include) { return false }
                if let anthology, tags.contains("anthology") != (anthology == .include) { return false }
            }
        }
        return true
    }
}

extension DiscoverTermInput {
    enum Shortcut { case funny, suspense, finish, acclaimedFilm, anime }

    mutating func apply(_ shortcut: Shortcut) {
        switch shortcut {
        case .funny: taste.mood = .upbeat
        case .suspense: taste.mood = .tense
        case .finish: taste.kind = .series; status = .ended; stage = nil
        case .acclaimedFilm: taste.kind = .movie; taste.acclaimed = true; status = nil
        case .anime: taste.anime = .include
        }
    }
}

extension CoreMeta {
    private func discoverLabels(_ labels: [String]?, categories: Set<String>) -> [String]? {
        guard var values = labels else { return nil }
        for link in links ?? [] where categories.contains(link.category.lowercased()) { values.append(link.name) }
        guard values.count <= 128, values.allSatisfy({
            $0.utf8.count <= 192 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return nil }
        return values
    }

    var discoverGenres: [String]? { discoverLabels(previewGenreLabels, categories: ["genre", "genres"]) }
    var discoverKeywords: [String]? { discoverLabels(previewKeywordLabels, categories: ["keyword", "keywords"]) }

    var discoverScore: Double? {
        var scores = [previewIMDbScore, previewSnakeIMDbScore].compactMap { $0 }.map(\.value)
        for link in links ?? [] where ["imdb", "imdb rating", "imdbrating", "imdb_rating"].contains(link.category.lowercased()) {
            scores.append(PreviewScore.parse(link.name))
        }
        guard let score = scores.first ?? nil, scores.allSatisfy({ $0 == score }) else { return nil }
        return score
    }

    /// Prefer no year over a guessed one. Series ranges refer to the first year.
    var discoverYear: Int? {
        var years = ([previewYear, previewReleaseYear].compactMap { $0 } + (behaviorHints?.years ?? [])).map(\.value)
        let dates = [released, releaseDate, previewReleaseDate, previewFirstAirDate].compactMap { $0 }
            + (behaviorHints?.releaseStamps ?? [])
        for date in dates {
            guard let value = date.value, Self.discoverInstant(value) != nil else { return nil }
            years.append(String(value.prefix(4)))
        }
        var labels = [releaseInfo].compactMap { $0 }
        for link in links ?? [] where ["year", "release year", "releaseyear", "releaseinfo", "release date",
                                        "released", "releasedate", "firstairdate"].contains(link.category.lowercased()) {
            labels.append(link.name)
        }
        for label in labels {
            guard label.utf8.count <= 64 else { return nil }
            let raw = label.trimmingCharacters(in: .whitespaces)
            let year = String(raw.prefix(4))
            guard year.utf8.count == 4, year.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            if raw != year, Self.discoverInstant(raw) == nil {
                let suffix = raw.dropFirst(4).trimmingCharacters(in: .whitespaces)
                guard suffix.first == "-" || suffix.first == "–" else { return nil }
                let last = suffix.dropFirst().trimmingCharacters(in: .whitespaces)
                guard last.isEmpty || (last.utf8.count == 4 && last.utf8.allSatisfy({ (48...57).contains($0) })
                    && last >= year) else { return nil }
            }
            years.append(year)
        }
        guard let text = years.first ?? nil, let year = Int(text), (1801...2199).contains(year),
              years.allSatisfy({ $0 == text }) else { return nil }
        return year
    }
}

extension DiscoverQuery {
    /// A reason never repeats a private phrase or reveals a synopsis, cast member or episode.
    func reason(for item: CoreMeta, now: Date) -> String? {
        var evidence = self
        evidence.restored = true
        guard isActive, evidence.matches(item, now: now) else { return nil }
        if terms.taste?.acclaimed == true { return String(localized: "Rated 7.5 or higher with at least 1,000 votes") }
        if terms.status == .ended { return String(localized: "Series marked as ended") }
        if terms.taste?.anime == .include { return String(localized: "Tagged as anime") }
        if terms.taste?.anthology == .include { return String(localized: "Tagged as an anthology") }
        let genres = Set((item.discoverGenres ?? []).map(DiscoverTaste.genreKey))
        let chosen = (terms.taste?.likes ?? []).union(terms.taste?.mood?.genres ?? [])
        if let genre = ForYouGenre.allCases.first(where: { chosen.contains($0) && genres.contains($0.rawValue) }) {
            return String(localized: "Matches \(genre.label)")
        }
        if (filters.minYear != nil || filters.maxYear != nil || terms.taste?.eras.isEmpty == false),
           let year = item.discoverYear { return String(localized: "Release year \(String(year))") }
        if !filters.includedGenres.isEmpty, !genres.isDisjoint(with: filters.includedGenres.map(DiscoverTaste.genreKey)) {
            return String(localized: "Matches a selected genre")
        }
        if !terms.all.isEmpty || !terms.any.isEmpty { return String(localized: "Matches your keywords") }
        if terms.minimumVotes != nil { return String(localized: "Meets your minimum vote count") }
        if terms.status != nil { return String(localized: "Matches your series status") }
        if terms.stage != nil { return String(localized: "Matches your release stage") }
        if filters.upcomingOnly { return String(localized: "Upcoming release") }
        if filters.minMinutes != nil || filters.maxMinutes != nil { return String(localized: "Matches your runtime") }
        if filters.minSeasons != nil || filters.maxSeasons != nil { return String(localized: "Matches your season count") }
        if !filters.ageRatings.isEmpty { return String(localized: "Matches an age rating you selected") }
        if let kind = terms.taste?.kind { return kind == .movie ? String(localized: "Movie") : String(localized: "Series") }
        return String(localized: "Passes your exclusions")
    }
}

/// A shelf is a view of a settled Home board. It never becomes a catalogue, a
/// paging cursor, a hero seed or a cached list of titles in profile storage.
struct DiscoverHomePage: Sendable {
    struct Card: Sendable, Equatable {
        let id, type, name, reason: String
        var focusID: String { "\u{1F}discovery:" + type + ":" + Data(id.utf8).base64EncodedString() }
    }

    struct Targets: Equatable, Sendable {
        let rail: String
        let ids: [String]

        func restoring(_ id: String, from old: Self) -> String? {
            guard old.rail == rail, let column = old.ids.firstIndex(of: id), !ids.isEmpty else { return nil }
            return ids.contains(id) ? id : ids[min(column, ids.count - 1)]
        }
    }

    struct Row: Sendable, Equatable, Identifiable {
        let id: UUID
        let name: String
        let cards: [Card]
        var rail: String { "\u{1F}discovery:" + id.uuidString }
        var reviewID: String { rail + ":review" }
        var targets: Targets { .init(rail: rail, ids: [reviewID] + cards.map(\.focusID)) }
        var publicIDs: [String] { cards.compactMap { HomeProjection.identity(type: $0.type, id: $0.id) } }
        var shareText: String? { publicIDs.isEmpty ? nil : publicIDs.joined(separator: "\n") }
    }

    private(set) var rows: [Row] = []
    private(set) var refresh: Date

    private struct Identity: Hashable {
        let type: String
        let key: Data
    }

    init(saved: [DiscoverDraws.Saved], rows sources: [CoreBoardRow], region: String?, now: Date,
         allows: (String, String) -> Bool) {
        refresh = Calendar.current.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(60)
        let shelves = saved.filter(\.onHome)
        guard !shelves.isEmpty else { return }
        var previews: [CoreMeta] = []
        for row in sources where row.type == "movie" || row.type == "series" {
            guard !Task.isCancelled, row.pageGeneration?.isEmpty == false, !row.pageFailed, !row.pageIncomplete,
                  row.items.count <= 8192 - previews.count else { return }
            previews.append(contentsOf: row.items.filter { $0.type == row.type })
        }

        // A restricted alias or conflicting duplicate anywhere on the visible board
        // vetoes that title, even on a later page beyond the displayed card limit.
        let index = CatalogueAdmission.MovieAliases(previews)
        var ordered: [Identity] = [], vetoed = Set<Identity>()
        var groups: [Identity: [CatalogueAdmission.Title]] = [:]
        var future = Set<Identity>()
        let checksStage = shelves.contains { $0.query.terms.stage != nil }
        for item in previews {
            guard !Task.isCancelled else { return }
            guard let aliases = index.aliases(for: item), !aliases.isEmpty else { continue }
            let key = Identity(type: item.type, key: CatalogueAdmission.key(id: item.id, aliases: aliases))
            guard !vetoed.contains(key), aliases.allSatisfy({ allows(item.type, $0) }),
                  let title = CatalogueAdmission.preview(item, region: region, includeFuture: true),
                  groups[key]?.first?.sameFacts(as: title) != false else { vetoed.insert(key); continue }
            if CatalogueAdmission.preview(item, region: region) == nil { future.insert(key) }
            var moments = [item.premiere.date]
            if checksStage {
                let dates = item.channels
                moments += [dates.cinema.date, dates.digital.date, dates.physical.date]
            }
            for case let instant? in moments where instant > now { refresh = min(refresh, instant) }
            if groups[key] == nil { ordered.append(key) }
            groups[key, default: []].append(title)
        }
        for shelf in shelves {
            let query = shelf.restored
            let includeFuture = query.filters.upcomingOnly || query.terms.stage == .announced
            var cards: [Card] = []
            for key in ordered {
                guard !Task.isCancelled else { rows = []; return }
                guard !vetoed.contains(key), includeFuture || !future.contains(key),
                      let group = groups[key], let first = group.first?.meta,
                      group.dropFirst().allSatisfy({ query.matches($0.meta, now: now) }),
                      let reason = query.reason(for: first, now: now) else { continue }
                cards.append(.init(id: first.id, type: first.type, name: first.name, reason: reason))
                if cards.count == 24 { break }
            }
            if !cards.isEmpty { rows.append(.init(id: shelf.id, name: shelf.name, cards: cards)) }
        }
    }
}
