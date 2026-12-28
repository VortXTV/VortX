import Foundation

/// Sort and search the season in the page only. A full address can reference another loaded
/// season without changing the selected season, starting a lookup or replacing the play queue.
struct EpisodeDetailPage {
    let episodes: [CoreVideo]
    let sections: [EpisodeNavigator.Section]
    let canRank: Bool

    init(navigation: EpisodeNavigator, selected: [CoreVideo], available: [CoreVideo], season: Int,
         spoilerSafe: Bool, watched: Set<String>, revealed: Set<String> = [],
         ratings: [Int: EpisodeScores], ratingSeason: Int?, ratingTitle: String?, title: String) {
        func visible(_ video: CoreVideo) -> Bool {
            !spoilerSafe || watched.contains(video.id) || revealed.contains(video.id)
        }
        let current = ratingSeason == season && ratingTitle == title
        func score(_ video: CoreVideo) -> Double? {
            guard current, (video.season ?? season) == season, let number = video.episode else { return nil }
            return EpisodeNavigator.rating(ratings[number]?.headline)
        }
        sections = selected.count > 100 ? EpisodeNavigator.sections(selected.compactMap(\.episode)) : []
        canRank = current && !ratings.isEmpty && selected.contains { visible($0) && score($0) != nil }
        episodes = navigation.present(navigation.addressedSeason == nil ? selected : available,
                                      season: season, coordinate: { ($0.season, $0.episode) }) { video in
            guard visible(video) else { return nil }
            return .init(title: video.title, overview: video.overview, rating: score(video))
        }
    }
}
