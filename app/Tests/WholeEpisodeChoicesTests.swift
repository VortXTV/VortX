import Foundation

@main
enum WholeEpisodeChoicesTests {
    typealias Episode = AppleManualEpisodeNavigationCandidate

    static func main() throws {
        var count = 0
        func check(_ value: Bool, _ message: String) {
            if !value { print("FAIL \(message)"); exit(1) }
            count += 1
        }
        func row(_ id: String, _ episode: Int?, _ season: Int? = 1) -> Episode {
            .init(id: id, season: season, episode: episode)
        }
        let a = row("start", 1), b = row("filler-example", 2), c = row("recap-example", 3), d = row("story", 4)
        let show = "show-one", rows = [a, b, c, d]
        func permits(_ title: String, _ first: String, _ second: String, mount: Episode? = nil) -> Bool {
            let from = row(first, 1)
            return WholeEpisodeIndex.ordinary(series: title, after: 0, current: mount ?? from,
                                               rows: [from, row(second, 2)]).target == second
        }
        let id = "tt1234567", start = id + ":1:1", next = id + ":1:2"
        check(permits(id, start, next) && permits("tmdb:123", "tmdb:123:1:1", "tmdb:123:1:2"), "known series")
        check(permits("show", "current", "next") && permits("kitsu:123", "kitsu:123:1", "kitsu:123:2"), "provider keys")
        check(!permits(id, start, "tt7654321:1:2") && !permits(id, "tt7654321:1:1", next), "wrong show")
        check(!permits(id, start, id + ":4:7") && !permits(id, id + ":4:7", next), "wrong episode")
        check(!permits(id, start, next, mount: row("old", 1)) && !permits(id, start, next, mount: row(start, 8)), "wrong mount")
        check(!permits("show", start, "tt7654321:1:2"), "ambiguous series parent")
        check(!permits("tmdb:123", "tmdb:123:1:1", "tmdb:555:1:2"), "foreign TMDB")
        var book = WholeEpisodeChoices()
        func page(_ episodes: [Episode] = rows, series: String = "show-one") -> WholeEpisodeIndex {
            WholeEpisodeIndex(series: series, rows: episodes, choices: book)
        }
        func route(_ episodes: [Episode] = rows, current: Episode? = nil, blocked: String? = nil) -> WholeEpisodeRoute {
            page(episodes).route(after: 0, current: current ?? a, rows: episodes) { $0 != blocked }
        }
        check(page().labels.isEmpty && page().hidden.isEmpty && route().next == 1, "default includes everything regardless of ID")
        check(book.mark(.filler, episode: b, in: page()), "label exact filler")
        check(book.mark(.recap, episode: c, in: page()), "label exact recap")
        check(page().labels == [b.id: .filler, c.id: .recap] && page().hidden.isEmpty && route().next == 1, "labels alone never hide or skip")
        book.filler.hide = true
        book.recap.omit = true
        check(page().hidden == [b.id] && page().omitted == [c.id] && route().next == 1, "independent preferences")
        check(book.hidesQueuedEpisode(series: show, videoID: b.id), "queue respects a hidden exact episode")
        check(!book.hidesQueuedEpisode(series: show, videoID: c.id), "omission alone leaves explicit queues available")
        check(!book.hidesQueuedEpisode(series: "different", videoID: b.id), "no cross-series queue restriction")
        check(!book.hidesQueuedEpisode(series: show, videoID: "other"), "no sibling video restriction")
        let veto = WholeEpisodeIndex(series: show, rows: rows, choices: book, excluded: [b.id, c.id])
        check(veto.labels.isEmpty && veto.hidden.isEmpty && veto.omitted.isEmpty, "provider veto retires old labels")
        check(veto.coordinate(b) == nil && veto.coordinate(c) == nil, "provider veto also prevents new labels")
        check(page().present(rows, reveal: false, id: \.id) == [a, c, d], "only the marked type disappears")
        check(page().present(rows, reveal: true, id: \.id) == rows, "reveal is reversible")
        book.filler.omit = true
        let chain = route()
        check(chain.next == 3 && WatchedRelease.isSuccessor(d.id, after: a.id, route: chain), "all intervening hops proven")
        check(!WatchedRelease.isSuccessor(b.id, after: a.id, route: chain), "skipped preparation rejected")
        check(!WatchedRelease.isSuccessor(d.id, after: b.id, route: chain), "stale origin rejected")
        check(!WatchedRelease.isSuccessor(d.id, after: a.id, route: chain, releaseDate: .distantFuture), "final release gate")
        check(route([a, b, c]).next == nil, "no successor after omitted tail")
        check(route(blocked: b.id).next == nil && route(blocked: d.id).next == nil, "never cross unaired episodes")
        check(route([a, b, d]).next == nil, "gap cannot manufacture a successor")
        check(route([a, b, c, row("new", 1, 2)]).next == 3, "contiguous season rollover")
        check(route([a, b, c, row("new", 2, 2)]).next == nil, "no unproven rollover")
        check(route(current: row("old", 1)).next == nil && route(current: row(a.id, 4)).next == nil, "no coordinate fallback")
        check(route([a, b, c, d, row("other", 4)]).next == nil, "ambiguous target")
        check(route([a, b, c, d, row(a.id, 8)]).next == nil, "ambiguous origin")
        check(page([a, b, row("another", 2), c]).labels[b.id] == nil, "ambiguous coordinate")
        check(page([a, b, row(b.id, 8), c]).labels[b.id] == nil, "duplicate video")
        check(page([a, row(b.id, 8), c]).labels[b.id] == nil, "same ID moved")
        check(page([a, row("replacement", 2), c]).labels["replacement"] == nil, "same coordinate changed ID")
        check(page(series: "show-two").labels.isEmpty, "no cross-series alias")
        for invalid in [row("special", 1, 0), row("zero", 0), row("partial", nil), row("", 1), row(" ", 2), row("unknown", 2, nil)] {
            check(!book.mark(.filler, episode: invalid, in: page([invalid])), "reject invalid or special")
        }
        check(!book.mark(.recap, episode: b, in: page([a, b, row("conflict", 2)])), "no ambiguous edit")
        for invalid in [row("tt2222222:1:1", 1), row("tt1111111:1:2", 1), row("tt1111111", 1)] {
            check(!book.mark(.filler, episode: invalid, in: page([invalid], series: "tt1111111")), "reject conflicting video identity")
        }
        check(page().route(after: 0, current: a, rows: [a, b, c, d, row("ambiguous", 4)]) { _ in true }.next == nil,
              "a replaced inventory cannot reuse the old eligibility proof")
        check(route(blocked: a.id).next == nil, "unavailable origin cannot authorize omission")
        let canonical = [row("tt1111111:1:1", 1), row("tt1111111:1:2", 2), row("tt1111111:1:3", 3)]
        var congruent = canonical
        let alias = "kitsu:32"
        check(book.mark(.recap, episode: canonical[1], in: page(canonical, series: alias)), "verified alias")
        for offset in [0, 2] {
            congruent = canonical
            congruent[offset] = row("tt2222222:1:\(offset + 1)", offset + 1)
            check(page(congruent, series: alias).route(after: 0, current: congruent[0], rows: congruent) { _ in true }.next == nil,
                  "known parents must agree across an opaque series")
        }
        let data = try JSONEncoder().encode(book)
        let text = String(decoding: data, as: UTF8.self)
        check(!text.contains(b.id) && !text.contains(show), "no raw video or series ID persisted")
        check(WholeEpisodeChoices.restore(data) == book && WholeEpisodeChoices.restore(Data([0])) == nil, "roundtrip / malformed storage")
        check(book.mark(nil, episode: b, in: page()) && page().labels == [c.id: .recap] && route().next == 1, "undo one label")
        book.reset(series: show)
        check(page().labels.isEmpty && book.recap.omit, "series reset preserves profile rules")

        let long = (1...30_000).map { (number: Int) in row("v\(number)", number) }
        let empty = page(long)
        for entry in long[1...1200] { precondition(book.mark(.recap, episode: entry, in: empty)) }
        let large = page(long)
        var checked = 0
        let jump = large.route(after: 0, current: long[0], rows: long) { _ in checked += 1; return true }
        check(jump.next == 1201 && checked == 1202, "long contiguous omission is linear")
        check(large.present(long, reveal: false, id: \.id) == long, "omit-only keeps manual inventory")
        check(AppleManualEpisodeNavigationPolicy.decision(
            intent: .init(direction: .next, sessionID: "test", episodeGeneration: 1, sourceGeneration: 2, loadOwner: "fixture"),
            sessionID: "test", episodeGeneration: 1, sourceGeneration: 2, loadOwner: "fixture", currentID: "v1",
            currentSeason: 1, currentEpisode: 1, inventory: long, inventoryRefreshPending: false) == .navigate("v2"),
              "manual next remains adjacent")
        print("PASS \(count) whole-episode policy checks")
    }
}
