import Foundation

@main enum EpisodeDetailPageTests {
    static func main() {
        let rows = (1...1_203).map {
            CoreVideo(id: "s1/\($0)", title: $0 == 105 ? "Où aller" : nil, released: nil,
                      overview: $0 == 1023 ? "The final twist" : nil, thumbnail: nil, season: 1, episode: $0)
        }
        let other = CoreVideo(id: "nonstandard:release", title: "Other season", released: "2999-01-01",
                              overview: nil, thumbnail: nil, season: 2, episode: 14)
        let all = rows + [other]
        let scores = [105: EpisodeScores(imdb: 8), 107: EpisodeScores(imdb: 9),
                      1023: EpisodeScores(imdb: 10)]
        var navigation = EpisodeNavigator()
        func page(_ value: EpisodeNavigator, watched: Set<String> = [], revealed: Set<String> = [],
                  owner: String = "show", season: Int = 1) -> EpisodeDetailPage {
            .init(navigation: value, selected: rows, available: all, season: 1, spoilerSafe: true,
                  watched: watched, revealed: revealed, ratings: scores, ratingSeason: season,
                  ratingTitle: owner, title: "show")
        }
        let base = page(navigation)
        precondition(base.episodes == rows && !base.canRank && base.sections.count == 13)
        navigation.search("ou aller")
        precondition(page(navigation).episodes.isEmpty)
        precondition(page(navigation, watched: ["s1/105"]).episodes.map(\.id) == ["s1/105"])
        precondition(page(navigation, revealed: ["s1/105"]).episodes.map(\.id) == ["s1/105"])
        navigation.search("twist")
        precondition(page(navigation, watched: ["s1/105"]).episodes.isEmpty)
        navigation.search("S02E014")
        precondition(page(navigation).episodes == [other])
        navigation.search("#14")
        precondition(page(navigation).episodes == [rows[13]])
        navigation.search("")
        navigation.order = .rating
        let known: Set<String> = ["s1/105", "s1/107"]
        let sorted = page(navigation, watched: known)
        precondition(sorted.canRank && sorted.episodes.prefix(3).map(\.episode) == [107, 105, 1])
        precondition(page(navigation, watched: known, owner: "different").episodes == rows)
        precondition(!page(navigation, watched: known, season: 2).canRank)
        precondition(page(navigation).episodes == rows, "no ratings from a prior viewer")
        navigation.order = .descending
        precondition(page(navigation).episodes.first == rows.last && rows.first?.episode == 1)
        navigation.jump(to: base.sections[7])
        precondition(page(navigation).episodes.compactMap(\.episode) == Array((701...800).reversed()))
        precondition(all.first?.id == "s1/1" && all.last == other)
        print("PASS actual Detail projections, long seasons, explicit reveals, rating and title isolation")
    }
}
