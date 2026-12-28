import Foundation

/// Editorial viewing sequences for films that can span several catalogue collections.
/// All film IDs come from a single bundled index. Never match by name or by a TV number.
struct FilmWatchOrders: Sendable {
    struct Film: Decodable, Equatable, Sendable {
        let imdb: String
        let tmdb: Int
        let title: String
        let year: Int
        let story: Int
        var aliases: [String] { [imdb, "tmdb:\(tmdb)", "tmdb:movie:\(tmdb)"] }
        // A bare TMDB number can identify both a film and a series. It is safe
        // on a movie route, but the watched-title index has no media types.
        var watchIDs: [String] { [imdb, "tmdb:movie:\(tmdb)"] }
        var poster: String { "https://images.metahub.space/poster/medium/\(imdb)/img" }
    }

    struct Guide: Decodable, Sendable {
        let name: String
        let films: [Film]
    }

    struct Match: Sendable {
        let guide: Guide
        let current: Film
        var name: String { guide.name }

        func films(release: Bool) -> [Film] {
            release ? guide.films : guide.films.sorted { $0.story < $1.story }
        }

        func completed(_ ids: Set<String>) -> Set<String> {
            Set(guide.films.lazy.filter { $0.watchIDs.contains(where: ids.contains) }.map(\.imdb))
        }
    }

    static let bundled: FilmWatchOrders? = {
        guard let url = Bundle.main.url(forResource: "filmOrders", withExtension: "json") else { return nil }
        return try? FilmWatchOrders(Data(contentsOf: url, options: .mappedIfSafe))
    }()

    private let index: [String: Match]
    private enum Invalid: Error { case guide }

    init(_ data: Data) throws {
        var index = [String: Match]()
        for guide in try JSONDecoder().decode([Guide].self, from: data) {
            guard !guide.name.isEmpty, guide.films.count > 1,
                  guide.films.map(\.story).sorted() == Array(1...guide.films.count) else { throw Invalid.guide }
            for film in guide.films {
                guard !film.title.isEmpty, film.tmdb > 0,
                      film.imdb.range(of: #"\Att[0-9]{5,12}\z"#, options: .regularExpression) != nil
                else { throw Invalid.guide }
                for key in film.aliases {
                    guard index[key] == nil else { throw Invalid.guide }
                    index[key] = Match(guide: guide, current: film)
                }
            }
        }
        self.index = index
    }

    func match(type: String, ids: [String]) -> Match? {
        guard type == "movie" else { return nil }
        var match: Match?
        for key in ids where key.hasPrefix("tt") || key.hasPrefix("tmdb:") {
            guard let next = index[key], match == nil || match?.current == next.current else { return nil }
            match = next
        }
        return match
    }
}
