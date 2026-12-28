import Foundation

/// The player invokes this only after accepting a terminal EOF. It never changes
/// completion, resumes, automatic episode ordering or the choice of a stream.
enum PostPlayPolicy {
    struct History {
        private(set) var seen = Set<String>()
        private(set) var episodes = [String: Set<String>]()

        /// An empty projection is meaningful only if all of its indexes were available.
        init?(_ snapshot: VortxJSON?) {
            guard let snapshot, case .object(let titles) = snapshot["watchedTitles"],
                  case .object(let videos) = snapshot["watchedVideoIdsByTitle"],
                  case .object(let progress) = snapshot["resumeById"],
                  let history = snapshot["history"]?.array,
                  let continuing = snapshot["continueWatching"]?.array else { return nil }
            for (id, count) in titles {
                guard !id.isEmpty, let value = count.projectedUInt64 else { return nil }
                if value > 0 { seen.insert(id.lowercased()) }
            }
            for (id, group) in videos {
                guard !id.isEmpty, let rows = group.array else { return nil }
                let ids = rows.compactMap(\.stringValue)
                guard rows.count == ids.count, !ids.contains("") else { return nil }
                if !ids.isEmpty {
                    episodes[id] = Set(ids)
                    seen.insert(id.lowercased())
                }
            }
            for (id, value) in progress where value != .null {
                guard !id.isEmpty, let offset = value["offsetMs"]?.projectedUInt64 else { return nil }
                guard offset > 0 else { continue }
                seen.insert(id.lowercased())
                // A resume row can outlive its Continue Watching card. Keep the catalogue
                // prefix intact for both tmdb:tv:n:s:e and title:s:e episode IDs.
                let parts = id.split(separator: ":", omittingEmptySubsequences: false)
                if parts.count >= 3, parts.suffix(2).allSatisfy({ Int($0).map { $0 >= 0 } == true }) {
                    let series = parts.dropLast(2).joined(separator: ":")
                    // History can use an equivalent public spelling that is not itself a player route.
                    if !series.isEmpty { seen.insert(series.lowercased()) }
                }
            }
            for row in history + continuing {
                guard let id = row["metaId"]?.stringValue, !id.isEmpty else { return nil }
                seen.insert(id.lowercased())
            }
        }
    }

    /// The season artwork response must explicitly say the show has ended.
    /// A missing next episode, an old release year or an exhausted list is insufficient.
    struct Finale: Sendable {
        private struct Series: Decodable {
            struct Last: Decodable { let showId, seasonNumber, episodeNumber: Int; let airDate: String }
            struct Season: Decodable { let seasonNumber, episodeCount: Int }
            let id, numberOfSeasons, numberOfEpisodes: Int
            let status: String
            let inProduction: Bool
            let lastEpisodeToAir: Last
            let nextEpisodeToAir: VortxJSON
            let seasons: [Season]
        }

        private let counts: [Int]

        init?(data: Data, requestedID: Int, today: String) {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let show = try? decoder.decode(Series.self, from: data), requestedID > 0,
                  show.id == requestedID, show.status == "Ended", !show.inProduction,
                  show.nextEpisodeToAir == .null, show.lastEpisodeToAir.showId == requestedID else { return nil }
            let regular = show.seasons.filter { $0.seasonNumber != 0 }.sorted { $0.seasonNumber < $1.seasonNumber }
            guard !regular.isEmpty, regular.count == show.numberOfSeasons,
                  regular.enumerated().allSatisfy({ $0.element.seasonNumber == $0.offset + 1 &&
                      (1...100_000).contains($0.element.episodeCount) }),
                  regular.map(\.episodeCount).reduce(0, +) == show.numberOfEpisodes,
                  show.lastEpisodeToAir.seasonNumber == regular.count,
                  show.lastEpisodeToAir.episodeNumber == regular.last?.episodeCount else { return nil }
            let date = show.lastEpisodeToAir.airDate
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            guard let aired = formatter.date(from: date), formatter.string(from: aired) == date, date <= today else { return nil }
            counts = regular.map(\.episodeCount)
        }

        func completed(inventory: AppleCWSeriesInventory?, current: String, watched: Set<String>) -> Bool {
            guard let inventory, inventory.authority == .authoritativeFullSeries,
                  inventory.ordered.last?.id == current else { return false }
            var episodes = inventory.ordered.lazy.filter { $0.season > 0 }.makeIterator()
            for (offset, count) in counts.enumerated() {
                for number in 1...count {
                    guard let row = episodes.next(), row.season == offset + 1, row.episode == number,
                          row.id == current || watched.contains(row.id) else { return false }
                }
            }
            return episodes.next() == nil
        }
    }

    /// Only carry plain artwork references across screens. Signed URLs stay with their original request.
    static func preview(_ title: MetaPreview) -> MetaPreview {
        guard let raw = title.poster else { return title }
        if raw.utf8.count <= 2048, let url = URL(string: raw), url.scheme == "https", url.host != nil,
           url.user == nil, url.password == nil, url.query == nil, url.fragment == nil { return title }
        return MetaPreview(id: title.id, type: title.type, name: title.name, poster: nil, posterShape: nil, popularity: nil)
    }

    struct Pick: Identifiable, Equatable {
        let title: MetaPreview
        let inOrder: Bool
        var id: String { PlayerBrowsePolicy.comparisonID(title.id, type: title.type) }
    }

    static func picks(type: String, playing: [String], order: [MetaPreview], related: [MetaPreview],
                      history: History, guides: FilmWatchOrders?, allowed: (String, String) -> Bool) -> [Pick] {
        func aliases(_ kind: String, _ id: String) -> Set<String> {
            if let film = guides?.match(type: kind, ids: [id])?.current {
                return Set(film.aliases + ["imdb:" + film.imdb])
            }
            let key = PlayerBrowsePolicy.comparisonID(id, type: kind)
            if key.hasPrefix("tt") { return [key, "imdb:" + key] }
            if key.hasPrefix("tmdb:"), let number = key.split(separator: ":").last {
                var forms: Set<String> = [key, "tmdb:" + number]
                if kind == "series" {
                    forms.insert("tmdb:series:" + number)
                    forms.insert("tmdb:show:" + number)
                }
                return forms
            }
            return [key]
        }
        let current = Set(playing.flatMap { aliases(type, $0) })
        var blocked = current.union(history.seen)
        var results = [Pick]()
        func append(_ card: MetaPreview, inOrder: Bool) -> Bool {
            guard card.adult?.isAdult != true, PlayerBrowsePolicy.publicID(card.id, type: card.type),
                  card.name.utf8.count <= 512,
                  !card.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  card.name.rangeOfCharacter(from: .controlCharacters) == nil, !card.name.contains("://") else { return false }
            let ids = aliases(card.type, card.id)
            guard blocked.isDisjoint(with: ids), ids.allSatisfy({ allowed(card.type, $0) }) else { return false }
            blocked.formUnion(ids)
            results.append(Pick(title: preview(card), inOrder: inOrder))
            return true
        }
        if type == "movie", order.allSatisfy({ $0.type == "movie" }) {
            let indices = order.indices.filter { current.contains(order[$0].id) }
            if indices.count == 1, let index = indices.first {
                for movie in order.dropFirst(index + 1) {
                    if append(movie, inOrder: true) { break }
                }
            }
            // Never reintroduce a prequel, a later sequel, or the same film under a different ID.
            for movie in order { blocked.formUnion(aliases(movie.type, movie.id)) }
        }
        for card in related {
            if append(card, inOrder: false), results.count == 4 { break }
        }
        return results
    }
}
