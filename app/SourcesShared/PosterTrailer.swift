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
        /// For the log line of a YouTube clip, which waits until it is known how the clip opens.
        var lookup: (height: Int, seconds: Double, started: Date)?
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

    /// A focused preview and the explicit action share the same guarded provider lookup.
    /// Links marked for manual use stay manual. Browsing has a shorter total wait budget.
    @MainActor func request(sources: [URL], explicit: Bool, selection: TrailerAutoplay = .init(),
                            current: @escaping @MainActor @Sendable () -> Bool) async -> TrailerRequest? {
        await find(sources: sources, explicit: explicit, selection: selection, current: current)?.request
    }

    /// What a page plays behind a title: the whole trailer, or the clip a provider or the catalogue names.
    struct Preview {
        var request: TrailerRequest?
        var clip: DirectTrailerSource.Clip?
    }

    /// The title's own public pages hold the whole trailer. They are asked only after a provider has confirmed the
    /// title, and while the rest of that lookup still runs. A filter and an add-on's own file keep their clip.
    @MainActor func preview(sources: [URL], selection: TrailerAutoplay,
                            current: @escaping @MainActor @Sendable () -> Bool) async -> Preview? {
        let languages = TMDBClient.preferredTrailerLanguages
        func whole(hasLocalized: Bool) async -> DirectTrailerSource.Clip? {
            await DirectTrailerSource.shared.clip(id: id, type: type, languages: languages, hasLocalized: hasLocalized)
        }
        var early: Task<Void, Never>?
        defer { early?.cancel() }
        let found = await find(sources: sources, explicit: false, selection: selection, current: current) {
            if !selection.requiresSelection { early = Task { _ = await whole(hasLocalized: false) } }
        }
        guard !Task.isCancelled, current(), let found else { return nil }
        if selection.requiresSelection || found.request?.directURL != nil {
            return found.request.map { Preview(request: $0) }
        }
        let clip = await whole(hasLocalized: found.isLocalized)
        guard !Task.isCancelled, current(), clip != nil || found.request != nil else { return nil }
        return Preview(request: found.request, clip: clip)
    }

    /// `isLocalized` is a clip picked for the viewer's own language. A nil request is a confirmed title without one.
    @MainActor private func find(sources: [URL], explicit: Bool, selection: TrailerAutoplay = .init(),
                                 current: @escaping @MainActor @Sendable () -> Bool,
                                 confirmed: @MainActor () -> Void = {}) async -> (request: TrailerRequest?, isLocalized: Bool)? {
        let deadline = Date().addingTimeInterval(explicit ? 8 : 4)
        var matched = false, isLocalized = false, refusedDirect = false
        var videoID: String?
        for url in sources {
            guard !Task.isCancelled, current() else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            guard let meta = await metadata(url, timeout: min(explicit ? 4 : 2, remaining), current: current) else { continue }
            guard !Task.isCancelled, current(), !meta.indicatesLive,
                  meta.trailerStreams?.contains(where: { $0.indicatesLive || LiveTypes.contains($0.declaredType ?? "") }) != true,
                  LiveStationPrivacy.permitsPreview(meta, endpoint: url) else { return nil }
            if !matched { confirmed() }
            matched = true
            if !explicit && selection.requiresSelection { break }
            guard let request = TrailerRequest.from(meta: meta, explicit: explicit) else { continue }
            if let direct = request.directURL {
                let allowed = await AddonURLGuard.validate(direct, access: .publicNetwork) == nil
                guard !Task.isCancelled, current() else { return nil }
                if allowed { return (request, false) }
                refusedDirect = true
            }
            if let yt = request.youTubeID { videoID = yt; break }
        }
        // A missing, disabled, private or mismatched provider alone is not permission
        // to send a focused title to another catalogue. Require a real title match.
        guard !Task.isCancelled, current(), explicit || matched else { return nil }
        let languages = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
        if !id.hasPrefix("kitsu:"), videoID == nil || !languages.isEmpty {
            if explicit {
                let pick = await TMDBClient.preferredTrailerPick(metaID: id, type: type, preferredLanguages: languages)
                guard !Task.isCancelled, current() else { return nil }
                if videoID == nil || pick.matchedPreferred, let key = TrailerRequest.videoID(pick.key) {
                    videoID = key
                    isLocalized = pick.matchedPreferred
                }
            } else {
                let videos = await TMDBClient.titleVideos(metaID: id, type: type, limit: .max)
                guard !Task.isCancelled, current() else { return nil }
                if let key = selection.selectedID(from: videos), let selected = videos.first(where: { $0.key == key }),
                   videoID == nil || languages.contains(selected.language) {
                    videoID = key
                    isLocalized = languages.contains(selected.language)
                }
            }
        }
        // An explicit tap with a rejected direct-only hint may still find a public
        // clip for the matched title. Never pass the rejected address to playback.
        guard let videoID else { return explicit && !refusedDirect ? nil : (nil, false) }
        return (TrailerRequest(title: title, youTubeID: videoID, directURL: nil), isLocalized)
    }

    @MainActor func resolve(sources: [URL], current: @escaping @MainActor @Sendable () -> Bool) async -> Playback? {
        let started = Date()
        let found = await find(sources: sources, explicit: true, current: current)
        guard !Task.isCancelled, current() else { return nil }
        guard let found else { DirectTrailerSource.report("none", since: started); return nil }
        let label = "\(title) Trailer"
        let videoID = found.request?.youTubeID
        if let direct = found.request?.directURL {
            DirectTrailerSource.report("addon", since: started)
            return Playback(title: label, url: direct, audio: nil, youTubeID: videoID)
        }
        let clip = await DirectTrailerSource.shared.clip(id: id, type: type, languages: TMDBClient.preferredTrailerLanguages,
                                                         hasLocalized: found.isLocalized)
        guard !Task.isCancelled, current() else { return nil }
        if let clip {
            DirectTrailerSource.report(clip, since: started)
            return Playback(title: label, url: clip.picture, audio: clip.sound, youTubeID: videoID)
        }
        guard let videoID else { DirectTrailerSource.report("none", since: started); return nil }
        let resolved = await YouTubeDirectResolver.resolve(videoID: videoID, maxHeight: 1080)
        guard !Task.isCancelled, current() else { return nil }
        guard let url = resolved?.videoURL
                ?? TrailerRequest(title: title, youTubeID: videoID, directURL: nil)
                    .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode) else {
            DirectTrailerSource.report("none", since: started)
            return nil
        }
        if let resolved {
            return Playback(title: label, url: url, audio: resolved.audioURL, youTubeID: videoID,
                            lookup: (resolved.height, resolved.seconds, started))
        }
        DirectTrailerSource.report("server", since: started)
        return Playback(title: label, url: url, audio: nil, youTubeID: videoID)
    }
}

extension PosterTrailer.Playback {
    @MainActor func report(opening: String?) {
        guard let lookup else { return }
        DirectTrailerSource.report("youtube", height: lookup.height, seconds: lookup.seconds, opening: opening, since: lookup.started)
    }
}
