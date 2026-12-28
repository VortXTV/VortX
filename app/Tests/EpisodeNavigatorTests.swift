import Foundation

@main enum EpisodeNavigatorTests {
    static func main() {
        typealias Policy = PlayerBrowsePolicy
        typealias Episode = Policy.Episode
        typealias Cell = Policy.Cell
        let now = Date(timeIntervalSince1970: 1_000)
        func episode(_ season: Int, _ number: Int, _ title: String? = nil, _ overview: String? = nil,
                     release: Date? = nil, id: String? = nil) -> Episode {
            .init(id: id ?? "provider/\(season)/\(number)", season: season, number: number,
                  thumbnail: nil, overview: overview, released: release, title: title)
        }
        let special = episode(0, 0, "Bonus")
        let first = episode(1, 1, "Prologue")
        let two = episode(1, 2, "Déjà vu", "Crème brûlée at dawn")
        let four = episode(1, 4, "Do not reveal", "Secret twist")
        let secondSeason = episode(2, 14, "One more", id: "different:id")
        let long = (5...1_204).map { episode(1, $0) }
        let ordered = [special, first, two, four] + long + [secondSeason]
        let ranges = EpisodeNavigator.sections(([first, two, four] + long).map(\.number))
        precondition(ranges.count == 13 && ranges.first?.label == "1–100" && ranges.last?.label == "1201–1204")
        precondition(EpisodeNavigator.sections(Array(1...100)).isEmpty)
        precondition(EpisodeNavigator.sections(Array(1...100) + [Int.max]).last?.upper == Int.max)
        precondition(EpisodeNavigator.sections(Array(1...100) + [501]).count == 2)

        var navigation = EpisodeNavigator()
        var metadataReads = 0
        func result(_ text: String, permitted: Set<String> = [two.id]) -> [Episode] {
            navigation.search(text)
            return navigation.present(ordered, season: 1, coordinate: { ($0.season, $0.number) }) { row in
                guard permitted.contains(row.id) else { return nil }
                metadataReads += 1
                return .init(title: row.title, overview: row.overview, rating: nil)
            }
        }
        precondition(result("  deJa VU  ") == [two] && result("BRULEE") == [two])
        precondition(result("Secret").isEmpty && result("reveal").isEmpty)
        precondition(result("Secret", permitted: [four.id]) == [four])
        precondition(result("#14").map(\.id) == ["provider/1/14"])
        precondition(result("S2E14") == [secondSeason] && result("  s02e014 ") == [secondSeason])
        precondition(result("2X14") == [secondSeason] && result("S0E00") == [special])
        precondition(result("S1E3").isEmpty && result("S99E2").isEmpty && result("#-1").isEmpty)
        precondition(result("14").prefix(3).map(\.number) == [14, 114, 140])
        precondition(!result("14").contains(secondSeason))
        navigation.order = .descending
        precondition(result("14").first?.number == 14 && result("14").last?.number == 114)
        navigation.order = .ascending
        metadataReads = 0
        precondition(result("  ") == ordered && metadataReads == 0)
        navigation.jump(to: ranges[9])
        let ninth = navigation.present(ordered, season: 1, coordinate: { ($0.season, $0.number) }) { _ in
            preconditionFailure("range jumps need no preview data")
        }
        precondition(ninth.map(\.number) == Array(901...1000))
        precondition(result("2x14") == [secondSeason] && navigation.section == nil)
        var scores = EpisodeNavigator()
        scores.order = .rating
        let unsorted = [first, two, four, long[0], long[1], long[2]]
        let ranked = scores.present(unsorted, season: 1, coordinate: { ($0.season, $0.number) }) { row in
            guard row != four else { return nil }
            let rating: [Int: Double] = [1: 8, 2: 9, 4: 10, 5: 9, 6: .infinity, 7: -1]
            return .init(title: nil, overview: nil, rating: rating[row.number])
        }
        precondition(ranked.map(\.number) == [2, 5, 1, 4, 6, 7])
        precondition(unsorted.map(\.number) == [1, 2, 4, 5, 6, 7])
        let missingNumber: [Int?] = [nil, 0, 1]
        navigation.search("#0")
        let zero = navigation.present(missingNumber, season: 1, coordinate: { (1, $0) }, details: { _ in nil })
        precondition(zero == [0], "an unknown coordinate must never become a special")
        print("PASS exact and fuzzy search, hidden previews, provider IDs, ranges and stable rating order")

        var menu = Policy(ordered: ordered, current: first.id, watched: [two.id], protect: true, now: now)
        let counts: [(Policy.Row, Int)] = [(.episodes, ordered.count), (.navigator, 14), (.seasons, 3)]
        precondition(menu.move(horizontal: 0, vertical: 0, counts: counts))
        precondition(menu.focus == Cell(row: .episodes, index: 2) && menu.episodes[menu.episodeStart!].id == two.id)
        precondition(menu.move(horizontal: 1, vertical: 0, counts: counts))
        precondition(!menu.concealed(3), "physical focus reveals just the selected episode")
        precondition(menu.move(horizontal: 0, vertical: 1, counts: counts))
        precondition(menu.focus == Cell(row: .navigator, index: 0) && menu.concealed(3))
        precondition(menu.sections == ranges)
        let editor = menu.beginEpisodeSearch()
        menu.updateEpisodeSearch("Secret", editor: editor)
        precondition(menu.episodes.isEmpty && menu.focus?.row == .navigator)
        menu.focus(Cell(row: .episodes, index: 1_200))
        precondition(menu.focus?.row == .navigator, "a stale assistive focus must not land outside the new results")
        menu.updateEpisodeSearch("deja", editor: editor)
        precondition(menu.episodes == [two] && menu.focus?.row == .navigator)
        menu.updateEpisodeSearch("S2E14", editor: editor)
        precondition(menu.episodes == [secondSeason] && menu.activeSeason == 1 && menu.concealed(0))
        menu.endEpisodeSearch(editor)
        menu.updateEpisodeSearch("stale", editor: editor)
        precondition(menu.episodes == [secondSeason], "a retired keyboard must not change the rail")
        precondition(menu.move(horizontal: 0, vertical: -1, counts: [(.episodes, 1), (.navigator, 15)]))
        precondition(menu.episodes[menu.focus!.index].id == secondSeason.id && !menu.concealed(0))
        precondition(menu.clearEpisodeNavigation(focusEpisode: true))
        precondition(menu.episodes == ordered && menu.episodeStart == 2 && menu.focus?.index == 2)
        precondition(!menu.clearEpisodeNavigation(focusEpisode: true), "a second Back exits the drawer")
        var picked = EpisodeNavigator()
        picked.jump(to: ranges[10])
        menu.navigateEpisodes(picked, focusEpisode: false)
        precondition(menu.focus == nil && menu.concealed(0) && menu.episodes.map(\.number) == Array(1001...1100))
        menu.focus(.init(row: .episodes, index: 2))
        if menu.clearsPreview(onDragIn: .episodes, focusedInput: false) { menu.focus(nil) }
        precondition(menu.concealed(2))
        menu.focus(.init(row: .navigator, index: 12))
        menu.navigateEpisodes(picked, focusEpisode: true)
        precondition(menu.focus == Cell(row: .episodes, index: 0), "selecting the same range again returns to its first episode")
        let retired = menu.beginEpisodeSearch()
        menu.jump(to: 2, focusEpisode: false)
        menu.updateEpisodeSearch("1", editor: retired)
        precondition(menu.activeSeason == 2 && menu.episodes == ordered && menu.episodeStart == ordered.count - 1)
        let otherViewer = Policy(ordered: ordered, current: first.id, watched: [], protect: true, now: now)
        var nextMenu = otherViewer
        nextMenu.updateEpisodeSearch("deja", editor: retired)
        precondition(nextMenu.episodes == ordered && nextMenu.episodeSearchID == nil)
        let newEditor = nextMenu.beginEpisodeSearch()
        nextMenu.updateEpisodeSearch("deja", editor: newEditor)
        precondition(nextMenu.episodes.isEmpty, "the previous viewer's history must not carry over")
        let future = episode(1, 3, "Future", release: now.addingTimeInterval(900))
        let repeated = episode(1, 2, "Ambiguous", id: two.id)
        var ambiguous = Policy(ordered: [first, two, repeated, future], current: first.id,
                               watched: [], protect: false, now: now)
        precondition(ambiguous.anchor == 0)
        let search = ambiguous.beginEpisodeSearch()
        ambiguous.updateEpisodeSearch("#2", editor: search)
        precondition(ambiguous.episodes.isEmpty)
        ambiguous.updateEpisodeSearch("#3", editor: search)
        precondition(ambiguous.episodes == [future] && ambiguous.episodes.first?.released == future.released)
        print("PASS remote navigation, typed and retired callbacks, Back, drag, viewer isolation and future rows")
    }
}
