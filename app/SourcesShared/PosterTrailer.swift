import Foundation

/// A poster carries only a title identity. Resolve its trailer after selection without
/// replacing the current detail page's metadata or asking for content streams.
struct PosterTrailer: Equatable, Sendable {
    let type: String
    let id: String
    let title: String

    init?(type: String, id: String, title: String) {
        guard type == "movie" || type == "series", id.utf8.count <= 24,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let typed = type == "movie" ? "tmdb:movie:" : "tmdb:tv:"
        let prefix = ["tt", "tmdb:", "kitsu:", typed].last(where: id.hasPrefix)
        guard let prefix else { return nil }
        let digits = id.utf8.dropFirst(prefix.utf8.count)
        guard (1...10).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }),
              prefix == "tt" ? digits.count >= 6 && digits.contains(where: { $0 != 48 }) : digits.first != 48 else { return nil }
        self.type = type
        self.id = id
        self.title = title
    }

    struct Playback: Identifiable {
        let id = UUID()
        let title: String
        let url: URL
        let audio: URL?
        let youTubeID: String?
    }

    private struct Response: Decodable { let meta: CoreMetaItem? }

    private func metadata(_ url: URL, timeout: TimeInterval,
                          current: @escaping @MainActor @Sendable () -> Bool) async -> CoreMetaItem? {
        guard let response = try? await AddonURLGuard.fetch(url, context: .xperienceCatalog, timeout: timeout,
                                                          followRedirects: false, beforeSend: current),
              !Task.isCancelled, response.finalURL == url,
              let meta = (try? JSONDecoder().decode(Response.self, from: response.data))?.meta,
              meta.type == type, meta.id == id else { return nil }
        return meta
    }

    /// Match the explicit Trailer button. A direct file must pass both TrailerRequest's
    /// admission rules and the public-network check. A rejected file never reaches the player.
    @MainActor func resolve(sources: [URL], current: @escaping @MainActor @Sendable () -> Bool) async -> Playback? {
        let label = "\(title) Trailer"
        let deadline = Date().addingTimeInterval(8)
        var videoID: String?
        for url in sources {
            guard !Task.isCancelled, current() else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            guard let meta = await metadata(url, timeout: min(4, remaining), current: current) else { continue }
            guard !Task.isCancelled, current(), !meta.indicatesLive,
                  meta.trailerStreams?.contains(where: { $0.indicatesLive || LiveTypes.contains($0.declaredType ?? "") }) != true,
                  LiveStationPrivacy.permitsPreview(meta, endpoint: url) else { return nil }
            guard let request = TrailerRequest.from(meta: meta, explicit: true) else { continue }
            if let direct = request.directURL {
                let allowed = await AddonURLGuard.validate(direct, access: .publicNetwork) == nil
                guard !Task.isCancelled, current() else { return nil }
                if allowed { return Playback(title: label, url: direct, audio: nil, youTubeID: request.youTubeID) }
            }
            if let yt = request.youTubeID { videoID = yt; break }
        }
        guard !Task.isCancelled, current() else { return nil }
        let languages = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
        if !id.hasPrefix("kitsu:"), videoID == nil || !languages.isEmpty {
            let pick = await TMDBClient.preferredTrailerPick(metaID: id, type: type, preferredLanguages: languages)
            guard !Task.isCancelled, current() else { return nil }
            if videoID == nil || pick.matchedPreferred, let key = TrailerRequest.videoID(pick.key) { videoID = key }
        }
        guard let videoID else { return nil }
        let resolved = await YouTubeDirectResolver.resolve(videoID: videoID, maxHeight: 1080)
        guard !Task.isCancelled, current(), let url = resolved?.videoURL
                ?? TrailerRequest(title: title, youTubeID: videoID, directURL: nil)
                    .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode) else { return nil }
        return Playback(title: label, url: url, audio: resolved?.audioURL, youTubeID: videoID)
    }
}
