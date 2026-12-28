import Foundation

/// Catalogue targets are held only by their current detail page. No source URL, stream,
/// poster or playback request is retained by the plan.
enum DownloadTripList {
    struct Film {
        let id: String
        let title: String
        let aliases: [String]
        let watchIDs: [String]

        init(_ film: FilmWatchOrders.Film) {
            id = film.imdb
            title = film.title
            aliases = film.aliases
            watchIDs = film.watchIDs
        }

        init?(_ preview: MetaPreview, franchise: LibraryFranchise) {
            guard preview.type == "movie", preview.id.hasPrefix("tmdb:"),
                  let number = Int(preview.id.dropFirst(5)), preview.id == "tmdb:\(number)",
                  franchise.contains(movie: number) else { return nil }
            id = preview.id
            title = preview.name
            // Only the film that vouched for the collection can establish an IMDb alias.
            let verified = number == franchise.movie ? [franchise.imdb] : []
            watchIDs = ["tmdb:movie:\(number)"] + verified
            aliases = [id] + watchIDs
        }
    }

    case device
    case collection([Film])
    case series(CoreMetaItem, omit: Set<String>)

    var seriesKey: String? {
        guard case let .series(meta, _) = self else { return nil }
        return ReleaseAgenda.digest([meta.type, meta.id])
    }

    enum Destination {
        case movie(Film)
        case episode(CoreVideo)
    }
    struct Row: Identifiable {
        let id: DownloadTrip.Key
        let title: String
        let match: DownloadTrip.Match
        let destination: Destination?
    }

    func rows(in inventory: DownloadTrip.Inventory, records: [UUID: DownloadRecord], history: DownloadTrip.History,
              keep: Int, now: Date = Date()) -> [Row] {
        switch self {
        case .device:
            return inventory.items.compactMap { item in
                guard let row = records[item.id] else { return nil }
                return Row(id: item.key, title: row.displayTitle, match: inventory.match(item.key), destination: nil)
            }
        case .collection(let films):
            var seen = Set<String>()
            return films.compactMap { film in
                guard seen.insert(film.id).inserted, !film.watchIDs.contains(where: history.watchedMovie) else { return nil }
                let key = DownloadTrip.Key.movie(film.id)
                return Row(id: key, title: film.title, match: inventory.match(key, aliases: film.aliases),
                           destination: .movie(film))
            }
        case .series(let meta, let omit):
            guard meta.type == "series", !meta.indicatesLive, meta.behaviorHints?.hasScheduledVideos != true,
                  let videos = meta.videos else { return [] }
            let facts = videos.map { video in
                // The existing chart owns provider-specific ID parsing. Validate this record
                // in isolation here, then check collisions across every record in one pass.
                let target = EpisodeChart.Target(title: meta.id, videoID: video.id, season: video.season ?? -1,
                                                 episode: video.episode ?? -1)
                let allowed = video.labelScope.allows(meta.id) && !video.shuffleVeto
                    && target.isCurrent(title: meta.id, videos: [video], now: now)
                return DownloadTrip.Episode(id: video.id, season: video.season, episode: video.episode,
                    release: ReleaseAgenda.automaticEpisodeDate(video.released), allowed: allowed)
            }
            let episodes = DownloadTrip.episodes(facts, watched: history.watchedEpisodes(meta.id),
                                                  omit: omit, keep: keep, now: now)
            let byID = Dictionary(videos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return episodes.compactMap { entry in
                guard let video = byID[entry.id], let season = entry.season, let number = entry.episode else { return nil }
                let key = DownloadTrip.Key.episode(meta.id, season, number)
                // Do not reveal a hidden episode title, description or thumbnail.
                return Row(id: key, title: "\(meta.name) · S\(season)E\(number)",
                           match: inventory.match(key, video: entry.id), destination: .episode(video))
            }
        }
    }
}
