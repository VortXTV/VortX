import Foundation

@main enum PlayerBrowsePolicyTests {
    @MainActor static func main() async {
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
        // Remote focus moves between transport and catalogue without selecting a title or changing playback.
        var docked = movie
        let dockRows: [(Policy.Row, Int)] = [(.mini, 3), (.home, 5), (.related, 3)]
        docked.focus(.init(row: .mini, index: 0))
        precondition(docked.move(horizontal: 1, vertical: 0, counts: dockRows))
        precondition(docked.focus == .init(row: .mini, index: 1))
        precondition(docked.move(horizontal: 0, vertical: 1, counts: dockRows))
        precondition(docked.move(horizontal: 1, vertical: 0, counts: dockRows))
        precondition(docked.move(horizontal: 0, vertical: 1, counts: dockRows))
        precondition(docked.move(horizontal: 0, vertical: -1, counts: dockRows))
        precondition(docked.focus == .init(row: .home, index: 1))
        var refresh = movie
        precondition(refresh.restoreRemoteSelection(from: docked) && refresh.focus == docked.focus)
        precondition(refresh.move(horizontal: 0, vertical: -1, counts: dockRows))
        precondition(refresh.focus == .init(row: .mini, index: 0))
        precondition(!refresh.move(horizontal: 0, vertical: -1, counts: dockRows))
        // Feedback is a context action. There is no second stop under each recommendation.
        let movies: [(Policy.Row, Int)] = [(.collection, 12), (.related, 3)]
        precondition(movie.move(horizontal: 1, vertical: 0, counts: movies))
        precondition(movie.move(horizontal: 0, vertical: 1, counts: movies))
        precondition(movie.focus == .init(row: .related, index: 1))
        movie.focus(.init(row: .collection, index: 7))
        precondition(movie.move(horizontal: 0, vertical: 1, counts: movies))
        precondition(movie.focus == .init(row: .related, index: 1))
        precondition(movie.move(horizontal: 0, vertical: -1, counts: movies))
        precondition(movie.focus == .init(row: .collection, index: 7))
        var press = Policy.RecommendationPress()
        press.begin("first")
        precondition(press.finish(current: "first", held: true) == .menu)
        precondition(press.finish(current: "first", held: false) == nil)
        press.begin("first")
        precondition(press.finish(current: "changed", held: true) == nil)
        press.begin("second")
        press.cancel()
        precondition(press.finish(current: "second", held: false) == nil)
        press.begin("second")
        precondition(press.finish(current: "second", held: false) == .open)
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
        var browsing = menu
        browsing.jump(to: 3, focusEpisode: false)
        var touchRefresh = Policy(ordered: inserted, current: "1:2", watched: [], protect: true, now: now)
        precondition(touchRefresh.restoreRemoteSelection(from: browsing))
        precondition(touchRefresh.focus == nil && touchRefresh.episodeStart == 5 && touchRefresh.activeSeason == 3)
        precondition(touchRefresh.concealed(5))
        browsing.focus(.init(row: .episodes, index: 3))
        browsing.focus(nil)
        precondition(touchRefresh.restoreRemoteSelection(from: browsing))
        precondition(touchRefresh.focus == nil && touchRefresh.episodeStart == 4 && touchRefresh.concealed(4))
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
        let rated = MetaPreview(id: "tt1234567", type: "movie", name: "Rated", poster: nil,
                                posterShape: nil, popularity: nil, imdbRating: "8.4")
        precondition(rated.imdbScore == 8.4)
        let malformed = MetaPreview(id: "tt1234568", type: "movie", name: "Unrated", poster: nil,
                                    posterShape: nil, popularity: nil, imdbRating: "not-a-score")
        precondition(malformed.imdbScore == nil)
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
        let glass = Policy.Appearance(reduceMotion: false, opaque: false)
        precondition(glass.tintOpacity == 0.25 && glass.enter > glass.exit && glass.exit > 0)
        precondition(glass.focus >= 0.24 && glass.scroll > glass.focus && glass.enter > glass.scroll)
        let reduced = Policy.Appearance(reduceMotion: true, opaque: true)
        precondition(reduced.tintOpacity == 1 && reduced.enter == 0 && reduced.exit == 0)
        precondition(reduced.focus == 0 && reduced.scroll == 0)
        for row in [Policy.Row.episodes, .seasons, .home, .collection, .related] {
            for landscape in [true, false] {
                let layout = Policy.Layout(row: row, landscapeCards: landscape, remote: false, viewport: 390)
                precondition(layout.landscape == (row == .episodes || landscape))
                precondition(layout.height == layout.width * (layout.landscape ? 9.0 / 16 : 1.5))
                let desktop = Policy.Layout(row: row, landscapeCards: landscape, remote: false, viewport: 1200)
                let tv = Policy.Layout(row: row, landscapeCards: landscape, remote: true, viewport: 1920)
                precondition(tv.width == (layout.landscape ? 390 : 200))
                precondition(tv.width > layout.width && desktop.width > layout.width)
                if layout.landscape {
                    precondition(desktop.width > 224)
                    precondition(layout.leading * 2 + layout.width * 2 + layout.gutter * 2 == layout.viewport)
                }
                precondition(tv.cornerRadius >= 24 && desktop.cornerRadius >= 16 && layout.cornerRadius >= 14)
                for size in [layout, desktop, tv] {
                    // Both scroll views clip at their edges. The scroll target must include
                    // the lift, outline and enough breathing room for the focused shadow.
                    let growth = (size.focusScale - 1) / 2
                    precondition(growth > 0 && size.lift > 0)
                    precondition(size.gutter >= growth * size.width + 5)
                    precondition(size.headroom >= growth * size.height + size.lift + 6)
                    precondition(size.focusScale * size.width < size.width + 2 * size.gutter)
                    precondition(size.trailingInset(alignFirst: false) == size.leading - size.gutter)
                }
                // Even the final episode can lead the row without hiding the focus halo.
                let tail = tv.trailingInset(alignFirst: true)
                precondition(tv.leading + tv.width + tv.gutter + tail == tv.viewport)
            }
        }
        let custom = Policy.Layout(row: .related, landscapeCards: false, remote: true,
                                   viewport: 1920, posterWidth: 286, customRadius: 28)
        precondition(custom.width == 286 && custom.height == 429 && custom.cornerRadius == 28)
        let poster = "https://images.invalid/poster"
        let still = "https://images.invalid/still"
        let backdrop = "https://images.invalid/landscape"
        let show = [Policy.Episode(id: "one", season: 1, number: 1, thumbnail: still, overview: nil, released: nil),
                    Policy.Episode(id: "two", season: 2, number: 1, thumbnail: "https://images.invalid/secret", overview: nil, released: nil)]
        var series = Policy(ordered: show, current: "one", watched: [], protect: true, now: now)
        let season = Policy.Cell(row: .seasons, index: 1)
        let next = Policy.Cell(row: .episodes, index: 1)
        precondition(series.still(for: .init(row: .seasons, index: 0)) == still)
        precondition(series.still(for: season) == nil && series.still(for: next) == nil)
        series.focus(next)
        precondition(series.still(for: next) == show[1].thumbnail && series.still(for: season) == nil)
        series.focus(nil)
        precondition(series.still(for: next) == nil)
        let wide = Policy.Artwork(landscape: true, still: nil, id: "tmdb:25", type: "movie", posters: [poster])
        var requests = [String]()
        let art = await wide.load(backdrop: { id, type in
            precondition(id == "tmdb:25" && type == "movie")
            return backdrop
        }, image: { requests.append($0); return $0 })
        precondition(art == backdrop && requests == [backdrop])
        let missing = await wide.load(backdrop: { _, _ in backdrop }, image: { $0 == backdrop ? nil : $0 })
        precondition(missing == poster)
        let tall = Policy.Artwork(landscape: false, still: still, id: "tmdb:25", type: "movie", posters: [poster])
        let portrait = await tall.load(backdrop: { _, _ in preconditionFailure() }, image: { $0 })
        precondition(portrait == poster)
        let invalid = Policy.Artwork(landscape: true, still: nil, id: "private", type: "series", posters: ["file:///poster"])
        let denied: String? = await invalid.load(backdrop: { _, _ in preconditionFailure() }, image: { _ in preconditionFailure() })
        precondition(denied == nil)
        let seen = Policy.Artwork(landscape: true, still: still, id: "tt1234567", type: "series", posters: [poster])
        let frame = await seen.load(backdrop: { _, _ in preconditionFailure() }, image: { $0 })
        precondition(frame == still)
        print("PASS profile layouts, tint, reduced effects, artwork fallback, spoiler-safe stills and remote holds")
        print("PASS player focus, re-concealment, release dates, season jumps, single films and five-word previews")
    }
}
