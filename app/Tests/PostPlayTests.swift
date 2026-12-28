import Foundation

@main
enum PostPlayTests {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            checks += 1
        }
        typealias Policy = PostPlayPolicy
        let whole = #"{"watchedTitles":{"tt10002":1,"tmdb:movie:4":1},"watchedVideoIdsByTitle":{"tt20001":["a","b"]},"resumeById":{"tt10009":{"offsetMs":70}},"history":[{"metaId":"tt50000","videoId":"tt50000"}],"continueWatching":[{"metaId":"tt10007","videoId":"tt10007:1:1"}]}"#
        func read(_ text: String) -> Policy.History? {
            Policy.History(try? JSONDecoder().decode(VortxJSON.self, from: Data(text.utf8)))
        }
        let history = read(whole)!
        check(read("{}") == nil, "unknown or unavailable history must not mean unwatched")
        for field in ["watchedTitles", "watchedVideoIdsByTitle", "resumeById", "history", "continueWatching"] {
            check(read(whole.replacingOccurrences(of: field, with: "absent")) == nil, "incomplete projection \(field)")
        }
        for (from, to) in [("tt10002\":1", "tt10002\":-1"), ("[\"a\",\"b\"]", "[false]"),
                           ("tt10007\"", "\""), ("offsetMs\":70", "offsetMs\":false")] {
            check(read(whole.replacingOccurrences(of: from, with: to)) == nil, "malformed history \(from)")
        }
        let show = #"{"id":53,"status":"Ended","in_production":false,"next_episode_to_air":null,"number_of_seasons":2,"number_of_episodes":3,"last_episode_to_air":{"show_id":53,"season_number":2,"episode_number":1,"air_date":"2025-04-01"},"seasons":[{"season_number":0,"episode_count":4},{"season_number":1,"episode_count":2},{"season_number":2,"episode_count":1}]}"#
        func end(_ source: String) -> Policy.Finale? {
            Policy.Finale(data: Data(source.utf8), requestedID: 53, today: "2025-04-02")
        }
        let finale = end(show)!
        for (from, to) in [("Ended", "Returning Series"), ("Ended", "Canceled"), ("false", "true"),
                           ("null", "{}"), ("next_episode_to_air", "absent"), ("2025-04-01", "2025-04-03"),
                           ("2025-04-01", "2025-02-30"), ("show_id\":53", "show_id\":54"),
                           ("id\":53", "id\":55"), ("episode_number\":1", "episode_number\":2"),
                           ("episode_count\":2", "episode_count\":3"), ("season_number\":1", "season_number\":2")] {
            check(end(show.replacingOccurrences(of: from, with: to)) == nil, "ambiguous finale \(from)")
        }
        let rows = [AppleCWSeriesEpisode(id: "special", season: 0, episode: 1),
                    .init(id: "a", season: 1, episode: 1), .init(id: "b", season: 1, episode: 2),
                    .init(id: "c", season: 2, episode: 1)]
        func complete(_ episodes: [AppleCWSeriesEpisode], _ current: String = "c", _ series: String = "tt20001",
                      _ authority: AppleCWSeriesInventory.Authority = .authoritativeFullSeries) -> Bool {
            finale.completed(inventory: AppleCWSeriesInventory(raw: episodes, authority: authority),
                             current: current, watched: history.episodes[series] ?? [])
        }
        check(complete(rows.reversed()), "proof joins the settled inventory, prior history and the current EOF")
        check(!complete(rows, "b"), "season boundary")
        check(!complete(rows, "c", "other"), "another title's history cannot prove completion")
        check(!complete(rows, "c", "tt20001", .launch), "launch list alone")
        check(!complete(Array(rows.suffix(2))), "partial inventory")
        check(!complete(rows + [.init(id: "later", season: 3, episode: 1)]), "newer season wins")
        check(!complete([rows[1], .init(id: "b", season: 1, episode: 1), rows[3]]), "ambiguous coordinates")
        let guide = try FilmWatchOrders(Data(#"[{"name":"Example","films":[{"imdb":"tt10001","tmdb":1,"title":"First","year":2000,"story":1},{"imdb":"tt10002","tmdb":2,"title":"Second","year":2001,"story":2},{"imdb":"tt10003","tmdb":3,"title":"Third","year":2002,"story":3}]}]"#.utf8))
        func card(_ id: String, _ kind: String = "movie", _ label: String = "Title") -> MetaPreview {
            .init(id: id, type: kind, name: label, poster: nil, posterShape: nil, popularity: nil)
        }
        func choices(_ order: [String], _ similar: [MetaPreview] = [], veto: Set<String> = []) -> [String] {
            Policy.picks(type: "movie", playing: ["tt10001"], order: order.map { card($0) }, related: similar,
                         history: history, guides: guide, allowed: { _, id in !veto.contains(id) }).map(\.title.id)
        }
        check(choices([], [card("tmdb:3")], veto: ["imdb:tt10003"]).isEmpty, "honour hidden film aliases")
        let other = read(whole.replacingOccurrences(of: "tt10009", with: "TMDB:SERIES:43:1:2")
            .replacingOccurrences(of: "tt50000", with: "imdb:tt40001"))!
        let shows = Policy.picks(type: "series", playing: [], order: [],
            related: [card("tmdb:tv:43", "series"), card("tt40001", "series"), card("tmdb:44", "series"),
                      card("tmdb:45", "series")], history: other, guides: guide,
            allowed: { _, id in id != "tmdb:show:44" && id != "tmdb:movie:45" })
        check(shows.map(\.title.id) == ["tmdb:45"], "hide alternate resume, watched and excluded IDs within a media type")
        let order = ["tt10000", "tmdb:1", "tmdb:2", "tmdb:3", "tmdb:4", "tt10005"]
        let similar = [card("tt10002"), card("tmdb:1"), card("tt10003"), card("tmdb:4"), card("tt50000"),
                       card("tt10009"), card("tt20001", "series"), card("tt10007", "series"),
                       card("file:one"), card("tt99999", "channel"), card("tt30000", "movie", "  "),
                       card("tmdb:6"), card("tmdb:movie:6"), card("tt10008"), card("tt10010"), card("tt10011")]
        check(choices(order, similar) == ["tmdb:3", "tmdb:6", "tt10008", "tt10010"],
              "first fresh sequel before fresh related cards, excluding played, partial, malformed and duplicates")
        check(choices(order, veto: ["tt10003"]) == ["tt10005"], "negative feedback includes equivalent IDs")
        check(choices(["tt10005", "tt10001"]).isEmpty, "never wrap to a prequel")
        check(choices(["tt10006", "tt10007"]).isEmpty, "cannot establish the current entry")
        check(choices(["tt10001", "tmdb:1", "tt10006"]).isEmpty, "ambiguous sequence")
        check(choices([], [card("tt10006", "series")]) == ["tt10006"], "related-only fallback keeps the media type")
        check(choices([]).isEmpty, "no empty panel")
        let partial = read(whole.replacingOccurrences(of: "tt10009", with: "tmdb:tv:59:2:4"))!
        let unfinished = Policy.picks(type: "series", playing: [], order: [], related: [card("tmdb:59", "series")],
                                      history: partial, guides: guide, allowed: { _, _ in true })
        check(unfinished.isEmpty, "an episode resume point alone rules out a fresh recommendation")
        let adult = try JSONDecoder().decode(MetaPreview.self, from: Data(
            #"{"id":"tt40000","name":"Film","type":"movie","adult":true}"#.utf8))
        check(choices([], [adult]).isEmpty, "exclude explicitly adult-marked catalogue items")
        let signed = MetaPreview(id: "tt40000", type: "movie", name: "Film", poster: "https://example.invalid/film?k=1",
                                 posterShape: nil, popularity: nil)
        let picks = Policy.picks(type: "movie", playing: [], order: [], related: [signed],
                                 history: history, guides: guide, allowed: { _, _ in true })
        check(picks.count == 1 && picks.first?.title.poster == nil, "no signed artwork in a destination")
        print("PASS PostPlayTests \(checks) checks")
    }
}
