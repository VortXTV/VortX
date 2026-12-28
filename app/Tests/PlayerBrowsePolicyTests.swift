import Foundation

@main enum PlayerBrowsePolicyTests {
    static func main() {
        typealias Policy = PlayerBrowsePolicy
        let now = Date(timeIntervalSince1970: 1000)
        func episode(_ s: Int, _ n: Int, _ date: Date? = nil) -> Policy.Episode {
            .init(id: "\(s):\(n)", season: s, number: n, thumbnail: "still", overview: "A B C D E F", released: date)
        }
        let items = [episode(1, 1), episode(1, 2), episode(2, 1), episode(2, 2), episode(3, 1)]
        var menu = Policy(ordered: items, current: "1:2", watched: ["1:1"], protect: true, now: now)
        precondition(menu.seasons == [1, 2, 3] && menu.anchor == 2 && menu.focus == nil)
        precondition(!menu.concealed(0) && !menu.concealed(1) && menu.concealed(2))
        let counts: [(Policy.Row, Int)] = [(.episodes, 5), (.seasons, 3), (.collection, 0), (.related, 2)]
        precondition(menu.move(horizontal: 0, vertical: 0, counts: counts))
        precondition(!menu.concealed(2) && menu.concealed(3))
        precondition(menu.move(horizontal: 1, vertical: 0, counts: counts))
        precondition(menu.concealed(2) && !menu.concealed(3))
        precondition(menu.move(horizontal: 0, vertical: 1, counts: counts))
        precondition(menu.concealed(3) && menu.focus == .init(row: .seasons, index: 1))
        precondition(menu.move(horizontal: 0, vertical: 1, counts: counts))
        precondition(menu.focus == .init(row: .related, index: 0))
        menu.jump(to: 3, focusEpisode: false)
        precondition(menu.episodeStart == 4 && menu.focus == nil && menu.concealed(4))
        menu.jump(to: 3, focusEpisode: false)
        precondition(menu.seasonJump == 2 && menu.activeSeason == 3 && menu.concealed(4))
        menu.jump(to: 1, focusEpisode: true)
        precondition(menu.focus == .init(row: .episodes, index: 0))
        menu.jump(to: 2, focusEpisode: true)
        precondition(menu.focus == .init(row: .episodes, index: 2))
        precondition(menu.move(horizontal: -1, vertical: 0, counts: counts))
        precondition(menu.focus == .init(row: .episodes, index: 1))
        precondition(!menu.move(horizontal: 0, vertical: -1, counts: counts))
        menu.focus(nil)
        precondition(menu.concealed(2))
        var touch = menu
        touch.focus(.init(row: .episodes, index: 2))
        precondition(!touch.concealed(2))
        precondition(touch.clearsPreview(onDragIn: .episodes, focusedInput: false))
        precondition(!touch.clearsPreview(onDragIn: .seasons, focusedInput: false))
        precondition(!touch.clearsPreview(onDragIn: nil, focusedInput: true))
        precondition(!touch.clearsPreview(onDragIn: .episodes, focusedInput: true))
        if touch.clearsPreview(onDragIn: nil, focusedInput: false) { touch.focus(nil) }
        precondition(touch.concealed(2) && touch.episodeStart == 2)
        touch.focus(.init(row: .seasons, index: 1))
        precondition(!touch.clearsPreview(onDragIn: nil, focusedInput: false))
        let unmasked = Policy(ordered: items, current: "3:1", watched: [], protect: false, now: now)
        precondition(!unmasked.concealed(2) && unmasked.anchor == 4)
        let future = Policy(ordered: [items[0], episode(1, 2, now.addingTimeInterval(60))],
                            current: "1:1", watched: [], protect: true, now: now)
        precondition(future.anchor == 0 && future.seasons.count == 1)
        var movie = Policy(ordered: [], current: "film", watched: [], protect: true, now: now)
        precondition(movie.move(horizontal: 0, vertical: 0, counts: [(.collection, 0), (.related, 3)]))
        precondition(movie.focus == .init(row: .related, index: 0))
        precondition(!movie.move(horizontal: 0, vertical: -1, counts: [(.related, 3)]))
        // Each More like this card has a remote action directly below it. Vertical movement
        // must keep the target column, and the action must never be a playback cell.
        let withFeedback: [(Policy.Row, Int)] = [(.related, 3), (.feedback, 3)]
        precondition(movie.move(horizontal: 1, vertical: 0, counts: withFeedback))
        precondition(movie.move(horizontal: 0, vertical: 1, counts: withFeedback))
        precondition(movie.focus == .init(row: .feedback, index: 1))
        precondition(movie.move(horizontal: 1, vertical: 0, counts: withFeedback))
        precondition(movie.move(horizontal: 0, vertical: -1, counts: withFeedback))
        precondition(movie.focus == .init(row: .related, index: 2))
        let partial = Policy(ordered: Array(items.prefix(2)), current: "1:2", watched: [], protect: true, now: now)
        let updated = Policy(ordered: Policy.enriched(items, refreshed: items, launch: partial.episodes),
                             current: "1:2", watched: [], protect: true, now: now)
        precondition(partial.anchor == 1 && updated.anchor == 2 && updated.seasons.count == 3)
        precondition(partial.id != updated.id && updated.concealed(2))
        var remote = partial
        precondition(remote.move(horizontal: 0, vertical: 0, counts: [(.episodes, 2)]))
        var expanded = updated
        precondition(expanded.move(horizontal: 0, vertical: 0, counts: counts))
        precondition(expanded.restoreRemoteSelection(from: remote) && expanded.focus?.index == 2)
        precondition(remote.move(horizontal: -1, vertical: 0, counts: [(.episodes, 2)]))
        let inserted = [episode(0, 1)] + items
        var refreshed = Policy(ordered: inserted, current: "1:2", watched: [], protect: true, now: now)
        precondition(refreshed.restoreRemoteSelection(from: remote))
        precondition(refreshed.episodes[refreshed.focus!.index].id == "1:1")
        precondition(remote.move(horizontal: 0, vertical: 1, counts: [(.episodes, 2), (.seasons, 1)]))
        precondition(refreshed.restoreRemoteSelection(from: remote))
        precondition(refreshed.focus == .init(row: .seasons, index: 1))
        var removed = Policy(ordered: [episode(2, 1)], current: "2:1", watched: [], protect: true, now: now)
        precondition(!removed.restoreRemoteSelection(from: remote))
        let dated = Policy.enriched(items, refreshed: items, launch: [episode(2, 1, now.addingTimeInterval(60))])
        precondition(Policy(ordered: dated, current: "1:2", watched: [], protect: true, now: now).anchor == 1)
        precondition(Policy.publicID("tmdb:movie:123", type: "movie") && Policy.publicID("tmdb:tv:123", type: "series"))
        precondition(!Policy.publicID("tmdb:movie:123", type: "series") && !Policy.publicID("tmdb:tv:123", type: "movie"))
        precondition(!Policy.publicID("tt123456\n", type: "movie") && !Policy.publicID("opaque:500", type: "series"))
        func film(_ i: Int) -> MetaPreview {
            MetaPreview(id: "tmdb:\(i)", type: "movie", name: "Title \(i)", poster: nil, posterShape: nil, popularity: nil)
        }
        let pool = (1...50).map(film)
        let head = [pool[0], pool[1], pool[2], pool[2], pool[3]]
        let excluded = Set(["tmdb:1", "tmdb:2"])
        precondition(Policy.related(head, excluding: excluded, type: "movie") == [pool[2], pool[3]])
        precondition(Policy.related(head + pool, excluding: excluded, type: "movie") == Array(pool[2..<26]))
        func entry(_ id: String, _ type: String) -> MetaPreview {
            .init(id: id, type: type, name: "Example", poster: nil, posterShape: nil, popularity: nil)
        }
        let typedFilm = entry("tmdb:movie:1", "movie")
        let shortFilm = pool[0]
        let typedShow = entry("tmdb:tv:1", "series")
        let shortShow = entry("tmdb:1", "series")
        let mixed = [typedFilm, shortShow, shortFilm, typedShow, pool[1]]
        precondition(Policy.related(mixed, excluding: [], type: "movie") == [typedFilm, shortShow, pool[1]])
        precondition(Policy.related(mixed, excluding: ["tmdb:1"], type: "movie") == [shortShow, pool[1]])
        precondition(Policy.related(mixed, excluding: ["tmdb:1"], type: "series") == [typedFilm, pool[1]])
        precondition(Policy.related([shortFilm, typedShow, pool[1]], excluding: [typedFilm.id], type: "movie")
            == [typedShow, pool[1]])
        func art(_ item: MetaPreview, _ filename: String) -> MetaPreview {
            .init(id: item.id, type: item.type, name: "Different title", poster: "https://images.invalid/" + filename,
                  posterShape: nil, popularity: nil)
        }
        let saved = [pool[2], typedFilm, pool[1]]
        let relative = MetaPreview(id: shortFilm.id, type: "movie", name: "Broken", poster: "/missing.jpg",
                                   posterShape: nil, popularity: nil)
        let nonWeb = MetaPreview(id: pool[1].id, type: "movie", name: "Local", poster: "file:///poster.jpg",
                                 posterShape: nil, popularity: nil)
        let posters = Policy.addingMoviePosters(to: saved, from: [
            relative, nonWeb, art(shortShow, "not-a-film"), art(shortFilm, "first"), art(typedFilm, "another"),
            art(entry("tmdb:tv:2", "series"), "wrong-kind"), art(pool[3], "not-on-list")
        ])
        precondition(posters.map(\.id) == saved.map(\.id) && posters.map(\.name) == saved.map(\.name))
        precondition(posters.map(\.poster) == [nil, "https://images.invalid/first", nil])
        let enriched = Policy.addingMoviePosters(to: posters, from: [art(typedFilm, "later"), art(pool[1], "second")])
        precondition(enriched.map(\.poster) == [nil, "https://images.invalid/first", "https://images.invalid/second"])
        precondition(Policy.addingMoviePosters(to: [shortShow], from: [art(shortFilm, "film")]) == [shortShow])
        let duplicates = Policy(ordered: items + [items[0]], current: "1:2", watched: [], protect: true, now: now)
        precondition(duplicates.episodes.count == 4 && duplicates.episodes.first?.id == "1:2")
        precondition(Policy.teaser("One two  three\nfour five six") == "One two three four five…")
        precondition(Policy.teaser("One two three four five  ") == "One two three four five")
        precondition(Policy.teaser(nil).isEmpty && Policy.teaser("  \n").isEmpty)
        precondition(Policy.teaser(String(repeating: "猫", count: 100)).count == 57)
        print("PASS player focus, re-concealment, release dates, season jumps, single films and five-word previews")
    }
}
