import Foundation

/// The existing ranker already knows the chosen release, add-on and installation. Keep its
/// relative order. Raising a floor must never turn an available instant copy into raw P2P.
enum DownloadSourcePolicy {
    static func floor(preference: Int, label: Int?, decoded: Int?) -> Int {
        max(preference, label == 4_000 ? 2_160 : label ?? 0, decoded == 4_000 ? 2_160 : decoded ?? 0)
    }

    static func ranked(_ groups: [CoreStreamSourceGroup], continuity: String?, pin: ResolvedPin?,
                       sticky: (addon: String?, bingeGroup: String?)?, language: String?,
                       minimum: Int, instant: Bool, cached: Set<String>) -> [CoreStream] {
        // Rank before applying the floor so a low-resolution instant source cannot disappear
        // early and make a higher-resolution raw torrent look like the only available class.
        let ranked = StreamRanking.rankedCandidates(groups, continuity: continuity, pin: pin, sticky: sticky,
            stickyAuthoritative: false, preserveChosenRelease: sticky != nil, desiredAudioLanguage: language,
            keepInstantSource: instant, strictEpisode: sticky != nil, debridCachedHashes: cached)
        return filter(ranked, minimum: minimum, instant: instant, cached: cached)
    }

    private static func meets(_ field: String?, minimum: Int) -> Bool {
        guard minimum > 0, let field else { return true }
        return (StreamRanking.minimumEpisodeHeight(field.lowercased()) ?? minimum) >= minimum
    }

    static func permits(_ url: URL?, minimum: Int) -> Bool {
        guard let url else { return true }
        guard meets(url.lastPathComponent, minimum: minimum),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        for pair in parts.queryItems ?? [] where ["filename", "file", "path", "name"].contains(pair.name.lowercased()) {
            guard meets(pair.value, minimum: minimum) else { return false }
        }
        return true
    }

    /// A direct path may contradict a high-quality hint or the selected member of a pack.
    /// Recheck the provider's resolved path before queueing, never its unrelated query tokens.
    static func permits(_ stream: CoreStream, episode: DebridEpisode?, minimum: Int, resolved: URL? = nil) -> Bool {
        let url = resolved ?? stream.url.flatMap(URL.init(string:))
        guard permits(url, minimum: minimum), !stream.isYouTubeTrailer, stream.archive == nil else { return false }
        guard let episode else { return true }
        let season = episode.season, number = episode.episode
        let name = stream.behaviorHints?.filename
        guard AppleCWCard.permitsMediaLocation(url, season: season, episode: number, filename: name) else { return false }
        // An unresolved torrent or Usenet row may describe a whole pack. The provider selects
        // its member. Direct rows already name the file and can be rejected before any lookup.
        guard stream.url != nil else { return true }
        return AppleCWCard.permitsMedia(name, season: season, episode: number)
            && AppleCWCard.permitsMedia(stream.name, season: season, episode: number, filename: name)
            && WatchedRelease.matchesEpisode(stream, season: season, episode: number)
    }

    static func filter(_ ranked: [CoreStream], minimum: Int, instant: Bool, cached: Set<String>) -> [CoreStream] {
        let choices = ranked.filter { $0.mediaServerPlaybackURL == nil }
        let requiresInstant = instant || choices.contains { !StreamRanking.isPeerToPeer($0, debridCachedHashes: cached) }
        return choices.filter { stream in
            if requiresInstant && StreamRanking.isPeerToPeer(stream, debridCachedHashes: cached) { return false }
            guard minimum > 0 else { return true }
            guard StreamRanking.resolutionRank(stream) >= minimum else { return false }
            return meets(stream.name, minimum: minimum) && meets(stream.description, minimum: minimum)
                && meets(stream.behaviorHints?.filename, minimum: minimum)
                && permits(stream.url.flatMap(URL.init(string:)), minimum: minimum)
        }
    }
}
