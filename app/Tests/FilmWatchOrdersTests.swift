import Foundation

@main
struct FilmWatchOrdersTests {
    static func main() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "webapp/src/lib/filmOrders.json"))
        let index = try FilmWatchOrders(data)
        let guides = try JSONDecoder().decode([FilmWatchOrders.Guide].self, from: data)
        var count = 0
        for guide in guides {
            let years = guide.films.map(\.year)
            precondition(years == years.sorted())
            for (release, film) in guide.films.enumerated() {
                count += 1
                for key in film.aliases {
                    let item = index.match(type: "movie", ids: [key])!
                    precondition(item.current == film && item.name == guide.name)
                    precondition(item.films(release: true)[release] == film)
                    precondition(item.films(release: false)[film.story - 1] == film)
                    precondition(index.match(type: "series", ids: [key]) == nil)
                }
            }
        }
        precondition(count > 100)
        let iron = index.match(type: "movie", ids: ["tt0371746", "tmdb:movie:1726"])!
        precondition(iron.films(release: false)[0].imdb == "tt0458339")
        precondition(iron.completed(["tmdb:1726", "tmdb:tv:1726"]).isEmpty)
        precondition(iron.completed(["tt0371746", "tmdb:1726", "tmdb:movie:1771", "tmdb:tv:1724"]) == ["tt0371746", "tt0458339"])
        precondition(index.match(type: "movie", ids: ["tt0371746", "tmdb:1771"]) == nil)
        precondition(index.match(type: "movie", ids: ["tt0000000", "tmdb:1726"]) == nil)
        precondition(index.match(type: "movie", ids: ["tmdb:tv:1726", "tmdb:01726", "tt0371746:1:2"]) == nil)
        let corrupt = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "tt0458339", with: "tt0371746")
        precondition((try? FilmWatchOrders(Data(corrupt.utf8))) == nil)
        print("Passed both orders and every alias across \(guides.count) film guides, \(count) films")
    }
}
