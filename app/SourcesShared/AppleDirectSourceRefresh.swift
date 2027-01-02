import Foundation

/// One request per mounted source, independent of engine handoffs and replacement load tokens.
struct AppleDirectSourceRefresh: Sendable {
    /// How long the one watched add-on may take. On a real Apple TV 6 of its 17 replies needed more than
    /// 8 seconds and most of those arrived within 11, so a shorter limit dropped links that were on their way.
    static let answerLimit: TimeInterval = 15
    /// A saved link that has delivered nothing after this long may be dead without saying so. Its add-on is
    /// then asked for a fresh one while the saved link keeps loading. Whichever is ready first is used.
    static let savedLinkQuietLimit: TimeInterval = 10
    static let playedLongEnough: TimeInterval = 60

    struct Budget {
        enum Action { case start, joined, spent }
        private var episodeGeneration: Int?
        private var pending: PlayerLoadToken?
        private var unanswered: PlayerLoadToken?
        private var renewedFor: TimeInterval?

        /// A link that played for a minute and dies later is a new reason to ask. Each first picture counts
        /// once, so a link that dies straight after opening cannot ask again and again.
        mutating func renew(afterPlayingSince firstFrame: TimeInterval?,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            guard pending == nil, let firstFrame, firstFrame != renewedFor,
                  now - firstFrame >= AppleDirectSourceRefresh.playedLongEnough else { return false }
            renewedFor = firstFrame
            episodeGeneration = nil
            unanswered = nil
            return true
        }

        /// Whether `begin` would ask the add-on, or wait for the answer already on its way.
        func isAvailable(episode: Int, load: PlayerLoadToken) -> Bool {
            pending == load || (episodeGeneration != episode && unanswered != load)
        }

        /// The add-on had nothing fresh while this link was still opening. A start that then fails does not
        /// ask the same question again.
        mutating func missed(_ load: PlayerLoadToken) { unanswered = load }

        /// The link plays after all. If it expires later, that is a new reason to ask.
        mutating func started() { unanswered = nil }

        mutating func begin(episode: Int, load: PlayerLoadToken) -> Action {
            if episodeGeneration == episode {
                return pending == load ? .joined : .spent
            }
            if unanswered == load { return .spent }
            episodeGeneration = episode
            pending = load
            return .start
        }

        mutating func finish(_ load: PlayerLoadToken) {
            if pending == load { pending = nil }
        }
    }

    /// What is being looked for in place of a dead link. A late error of that link changes nothing meanwhile.
    struct Search {
        let load: PlayerLoadToken
        /// Why the add-on is asked for a fresh link. Nil while a copy is looked for.
        var reason: String?
        var timedOut: String?
        /// The file could still run and was stopped for the search, so a late picture of it does not count.
        var isParked = false
        /// The source only started too slowly. When it was picked by the viewer, its other openings are still due.
        var isSlow = false
        /// Nothing is looked for. The same link opens again after a short pause, `reason` says why.
        var isRetry = false
        /// A withdrawn episode choice keeps the remaining waits. Ranking isn't a network wait.
        var copyPolls: Int?
        var pauseBeforePick: Bool?
    }

    let mediaType: String
    let libraryID: String
    let videoID: String
    let episode: AppleCWSeriesEpisode?
    /// The same episode under the running file's own label, as in "S07E143" for S07E01. It was proven when the file
    /// started, and only that very file is looked for here.
    private let fileEpisode: AppleCWSeriesEpisode?
    let profile: String
    let failedURL: URL
    let release: CWPlayedRelease
    private let directHash: String?

    static func denied(_ reason: String) -> Bool {
        reason.prefix(1024).range(
            of: #"(?i)(?<![0-9])(?:401|403|407|-1013)(?![0-9])|unauthori[sz]ed|forbidden|(?:access|permission) denied|authentication required"#,
            options: .regularExpression) != nil
    }

    static func transportFailure(_ reason: String) -> Bool {
        reason.prefix(1024).range(
            of: #"(?i)(?<![0-9])(?:404|408|410|5[0-9]{2}|-1001|-1005|-1008|-1100)(?![0-9])|timed? out|network connection|link expired|HTTP error"#,
            options: .regularExpression) != nil
    }

    private static func direct(_ row: CoreStream, url: URL) -> Bool {
        guard row.url == url.absoluteString, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.fragment == nil,
              let host = url.host?.lowercased(), host.contains("."), host.last?.isLetter == true,
              ![".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: host.hasSuffix),
              !row.blocksOfflineCopy, row.requestHeaders == nil, !row.isTorrent, row.ytId == nil,
              row.externalUrl == nil, !row.isUsenet, row.nzbUrl == nil, row.nzbUrls == nil,
              row.installedServiceID == nil else { return false }
        return true
    }

    init?(type: String, libraryID: String, videoID: String, season: Int?, episode: Int?,
          profile: String, installation: String, stream: CoreStream, failedURL: URL,
          remembered: LastStreamStore.Entry? = nil) {
        let card = AppleCWCard(id: libraryID, type: type, videoID: videoID, seconds: 0, upNext: false)
        guard card.matches(type: type, videoID: videoID, season: season, episode: episode),
              Self.direct(stream, url: failedURL),
              let mounted = CWPlayedRelease(stream: stream, installation: installation) else { return nil }
        // A direct CW launch may only have the URL until its original group has hydrated.
        if let remembered, let played = remembered.playedRelease,
           card.matches(type: remembered.type, videoID: remembered.videoId,
                        season: remembered.season, episode: remembered.episode),
           played.canMatchNewDirectAddress, played.confirms(mounted) {
            release = played
        } else {
            guard mounted.canMatchNewDirectAddress else { return nil }
            release = mounted
        }
        directHash = stream.infoHash?.lowercased()
        self.mediaType = type
        self.libraryID = libraryID
        self.videoID = videoID
        if let season, let episode {
            self.episode = AppleCWSeriesEpisode(id: videoID, season: season, episode: episode)
            let own = WatchedRelease.ownNumbers(stream, season: season, episode: episode)
            fileEpisode = AppleCWSeriesEpisode(id: videoID, season: own.season ?? season, episode: own.episode ?? episode)
        } else {
            self.episode = nil
            fileEpisode = nil
        }
        self.profile = profile
        self.failedURL = failedURL
    }

    /// Decoder reloads replace a load token without changing the episode or its file.
    /// This is attribution only. The first-frame callback must still own the new token.
    struct MountedSource {
        let episode: Int
        let source: Int
        let stream: CoreStream
        let url: URL

        func matches(episode: Int, source: Int, stream: CoreStream?, url: URL?) -> Bool {
            self.episode == episode && self.source == source && self.url == url && self.stream == stream
        }
    }

    /// A rotated URL is not in the original Details list. Only the selected, verified row
    /// from the same installed add-on may identify that mount. Do not offer it in the picker.
    func episodeEvidence(for stream: CoreStream, url: URL, base: String,
                         installed: [(base: String, name: String)]) -> WatchedRelease.Panel? {
        let token = release.installation.base64EncodedString()
        guard let fileEpisode, stream.url == url.absoluteString,
              let source = installed.first(where: { PlaybackInstallation.token(for: $0.base, profile: profile) == token }),
              !source.name.isEmpty,
              let group = candidates(in: .init(id: base, addon: source.name, streams: [stream]), excluding: []),
              WatchedRelease.matchesEpisode(stream, season: fileEpisode.season, episode: fileEpisode.episode,
                                            catalogue: episode.map { ($0.season, $0.episode) })
        else { return nil }
        return WatchedRelease.resumeEvidence(titleID: libraryID, videoID: videoID, scopedGroups: [group],
            stream: stream, url: url, resolvedHash: nil, profile: profile,
            installation: token, installed: installed)
    }

    // Do the unbounded candidate scan off the player actor. An unchanged address otherwise
    // outranks a genuine rotated link in normal Continue Watching selection.
    func candidates(in group: CoreStreamSourceGroup, excluding exhausted: Set<URL>) -> CoreStreamSourceGroup? {
        let token = release.installation.base64EncodedString()
        guard PlaybackInstallation.token(for: group.id, profile: profile) == token else { return nil }
        var matches: [CoreStream] = []
        for stream in group.streams {
            guard !Task.isCancelled else { return nil }
            guard let value = stream.url, let url = URL(string: value),
                  url != failedURL, !exhausted.contains(url), Self.direct(stream, url: url),
                  directHash == nil || stream.infoHash?.lowercased() == directHash,
                  AppleCWCard.permitsPlaybackURL(url),
                  let candidate = CWPlayedRelease(stream: stream, installation: token),
                  release.confirms(candidate) else { continue }
            matches.append(stream)
        }
        return matches.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: matches)
    }

    @MainActor
    func select(in group: CoreStreamSourceGroup, pin: ResolvedPin?) -> CoreStream? {
        release.preferred(in: [group], profile: profile, pin: pin, episode: fileEpisode, cached: [], catalogue: episode)?.stream
    }
}

extension AppleDirectSourceRefresh {
    struct Replacement {
        let stream: CoreStream
        let url: URL
        let base: String

        @MainActor
        func bindEpisode(_ core: CoreBridge, to meta: PlaybackMeta) -> String? {
            let success = core.loadEnginePlayer(for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
                                                base: base, resolvedURL: nil)
            return EpisodePlaybackIdentity.boundVideoID(requestedVideoID: meta.videoId, bindingSucceeded: success)
        }
    }

    /// Only the still-installed stream resource gets queried. Never replace the visible
    /// Details selection or launch the general ranking / provider-creation path here.
    @MainActor
    func resolve(owner: EpisodeSourceOwner, pin: ResolvedPin?, excluding exhausted: Set<URL>) async
        -> Replacement? {
        let token = release.installation.base64EncodedString()
        let sources = owner.providers(seriesID: nil, videoID: videoID, mediaType: mediaType).filter {
            $0.streamID == videoID && PlaybackInstallation.token(for: $0.source.base, profile: profile) == token
        }
        guard sources.count == 1, let source = sources.first?.source else { return nil }
        func permitted() -> Bool {
            owner.isCurrent && !ProfileStore.activeIsKids()
                && !ProfileStore.activeDisabledAddons().contains(source.base)
                && !VortXSyncManager.shared.accountReconnectRequired
                && !ConnectivityMonitor.shared.hasConfirmedOfflinePath
                && BadSourceAutoRetrySetting.isEnabled()
        }
        guard permitted() else { return nil }
        let query = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled,
                  let group = await EpisodeSourceCollection.fetchStreams(
                    source, episodeID: videoID, timeout: Self.answerLimit, refind: true, mediaType: mediaType
                  ).group else { return nil as CoreStreamSourceGroup? }
            return candidates(in: group, excluding: exhausted)
        }
        let result = await withTaskCancellationHandler { await query.value } onCancel: { query.cancel() }
        guard permitted(), let result, let stream = select(in: result, pin: pin),
              let raw = stream.url, let url = URL(string: raw),
              stream.playableURL(isEpisode: episode != nil) == url else { return nil }
        return Replacement(stream: stream, url: url, base: source.base)
    }
}
