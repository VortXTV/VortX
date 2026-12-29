import Foundation

extension CWPlayedRelease {
    init?(stream: CoreStream, installation: String?) {
        guard let installation, !stream.indicatesLive, !stream.isYouTubeTrailer, stream.archive == nil,
              stream.vortxProvider == nil, stream.mediaServerPlaybackURL == nil,
              stream.mediaServerSelectionID == nil, stream.mediaServerLinkedFile != true,
              stream.communityPlaybackGrant == nil else { return nil }
        let hints = stream.behaviorHints
        let filename = [hints?.filename, stream.url.flatMap(URL.init(string:))?.lastPathComponent,
                        stream.description?.split(whereSeparator: \.isNewline).first.map(String.init)]
            .compactMap { $0 }.first(where: WatchPartySourceMatch.releaseName)
        let kind: Kind = stream.isTorrent ? .torrent : (stream.isUsenet ? .usenet : .direct)
        if kind == .torrent {
            guard let hash = stream.infoHash, hash.utf8.count == 40, hash.allSatisfy(\.isHexDigit),
                  let index = stream.fileIdx, index >= 0 else { return nil }
        }
        let hash = hints?.videoHash.flatMap { value in
            value.utf8.count == 16 && value.allSatisfy(\.isHexDigit) && value.contains(where: { $0 != "0" })
                && (hints?.videoSize ?? 0) > 0 ? value : nil
        }
        self.init(installation: installation, kind: kind, address: stream.url ?? stream.usenetURLs.first,
                  content: kind == .torrent ? stream.infoHash : hash, fileIndex: stream.fileIdx,
                  filename: filename, group: hints?.bingeGroup, size: hints?.videoSize,
                  selector: stream.fileMustInclude)
    }

    /// Restrict the search to the previously chosen installation, including distinct
    /// add-ons that return the very same stream.
    func origin(in groups: [CoreStreamSourceGroup], profile: String) -> CoreStreamSourceGroup? {
        let token = installation.base64EncodedString()
        let matches = groups.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == token }
        return matches.count == 1 ? matches.first : nil
    }

    /// Rank a verified match alone so explicit filters and playability still apply.
    @MainActor
    func preferred(in groups: [CoreStreamSourceGroup], profile: String, pin: ResolvedPin?,
                   episode: AppleCWSeriesEpisode?, cached: Set<String>) -> (stream: CoreStream, origin: SourceOrigin)? {
        guard let origin = origin(in: groups, profile: profile) else { return nil }
        let token = installation.base64EncodedString()
        guard let row = uniqueMatch(in: origin.streams, identity: { row in
            guard let candidate = CWPlayedRelease(stream: row, installation: token), confirms(candidate),
                  AppleCWCard.acceptsMedia(row, episode: episode),
                  pin.map({ SourcePinStore.matches(row, addon: origin.addon, groupID: origin.id, pin: $0) }) != false,
                  StreamRanking.passesUserFilters(row, debridCachedHashes: cached) else { return nil }
            return candidate
        }) else { return nil }
        let group = CoreStreamSourceGroup(id: origin.id, addon: origin.addon, streams: [row])
        guard let best = StreamRanking.best([group], continuity: nil, pin: pin, debridCachedHashes: cached),
              best == row else { return nil }
        return (row, SourceOrigin(id: origin.id, addon: origin.addon))
    }
}

extension LastStreamStore {
    /// The actual presented row supplies provenance. A public-looking server or plugin address
    /// is never replay authority. Keep its episode and release visible for a fresh selection.
    static func recordPresented(libraryId: String, entry: Entry, profileID: UUID?, source: CoreStream?,
                                installation: String?, resuming: Bool, groups: @autoclosure () -> [CoreStreamSourceGroup]) {
        var played = entry
        // A present but ineligible row must veto any earlier approval for the same URL.
        played.approvedPublicFile = source == nil ? nil : false
        if let source, source.vortxProvider != nil || source.mediaServerPlaybackURL != nil ||
            source.mediaServerSelectionID != nil || source.mediaServerLinkedFile == true ||
            source.communityPlaybackGrant != nil {
            played.url = ""
            played.headers = nil
            played.linkSavedAt = nil
            played.debridService = nil
            played.debridOrigin = nil
            played.debridFileId = nil
            played.debridTorrentId = nil
            played.infoHash = nil
        } else if let source, let file = WatchPartyCatalog.directMedia(source, episode: entry.episode != nil),
                  file.absoluteString == entry.url {
            played.approvedPublicFile = true
        }
        if let source, let profileID, !played.url.isEmpty {
            let origin = installation ?? WatchedRelease.mountedOrigin(
                stream: source, url: URL(string: played.url), resolvedHash: played.infoHash,
                groups: groups(), profile: profileID.uuidString)?.installation
            played.playedRelease = CWPlayedRelease(stream: source, installation: origin)
        }
        // Even a short pause can cross a sign-out, key replacement or add-on removal.
        // Keep identifiers only, never capture the source row, route or credential snapshot.
        let owner = CredentialScopeRegistry.shared.capture()
        let revision = DebridKeys.shared.revision
        let serviceID = source?.installedServiceID
        record(libraryId: libraryId, entry: played, profileID: profileID,
               resumingInstallation: resuming ? installation : nil) {
            guard CredentialScopeRegistry.shared.isCurrent(owner), DebridKeys.shared.revision == revision else {
                return false
            }
            if let serviceID { return InstalledDebridAccess.shared.selection(serviceID) != nil }
            return true
        }
    }
}

extension LastStreamStore.Entry {
    /// On a resume, the same file can return with a new signature and fewer optional tags.
    /// Automatic episode advancement and alternatives still need the series continuity checks.
    @MainActor
    func resumeMatch(for card: AppleCWCard, target: AppleCWCard.Target, in groups: [CoreStreamSourceGroup],
                     profile: String, pin: ResolvedPin?, cached: Set<String>) -> (stream: CoreStream, origin: SourceOrigin)? {
        guard let playedRelease, target.seconds != nil, videoId == target.id,
              season == target.episode?.season, episode == target.episode?.episode,
              card.matches(type: type, videoID: videoId, season: season, episode: episode) else { return nil }
        return playedRelease.preferred(in: groups, profile: profile, pin: pin, episode: target.episode, cached: cached)
    }

    /// A verified direct file cannot benefit from a torrent or NZB cache check.
    /// Before settlement it must also be the currently admitted Watch choice.
    @MainActor
    func immediateResume(for card: AppleCWCard, target: AppleCWCard.Target, in groups: [CoreStreamSourceGroup],
                         profile: String, pin: ResolvedPin?, cached: Set<String>,
                         requiring offer: (CoreStream, SourceOrigin)?) -> (stream: CoreStream, origin: SourceOrigin)? {
        guard playedRelease?.canMatchNewDirectAddress == true,
              let match = resumeMatch(for: card, target: target, in: groups, profile: profile, pin: pin, cached: cached),
              !match.stream.isTorrent, !match.stream.isUsenet, match.stream.installedServiceID == nil,
              let url = match.stream.url.flatMap(URL.init(string:)), AppleCWCard.permitsPlaybackURL(url) else { return nil }
        if let offer, offer.0 != match.stream || offer.1 != match.origin { return nil }
        return match
    }

    /// Only attach metadata from the installation and member that actually played.
    /// While the list is loading we can still play the live request without guessing an origin.
    func resumeGroups(_ groups: [CoreStreamSourceGroup], profileID: UUID?) -> [CoreStreamSourceGroup] {
        guard let playedRelease else { return groups }
        guard let profileID, let group = playedRelease.origin(in: groups, profile: profileID.uuidString),
              let match = playedRelease.uniqueMatch(in: group.streams, identity: {
                  CWPlayedRelease(stream: $0, installation: releaseInstallation)
              }) else { return [] }
        return [CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [match])]
    }
}

extension AppleCWCard {
    init(_ item: CoreCWItem) {
        self.init(id: item.id, type: item.type, videoID: item.state.videoId,
                  seconds: item.resumeSeconds, upNext: item.isUpNext)
    }

    @MainActor
    func isLocalHistoryCurrent(core: CoreBridge, profiles: ProfileStore) -> Bool {
        let items = core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? core.continueWatching : profiles.cwItems
        return items.contains { !$0.isFinished && AppleCWCard($0) == self }
    }

    @MainActor
    func acceptsRemembered(_ entry: LastStreamStore.Entry) -> Bool {
        guard matches(type: entry.type, videoID: entry.videoId, season: entry.season, episode: entry.episode),
              !ProfileStore.activeIsKids(), ProfileStore.activeDisabledAddons().isEmpty,
              entry.torrent != true || (!PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly)
        else { return false }
        guard Self.permitsMedia(entry.title, season: entry.season, episode: entry.episode),
              Self.permitsMediaLocation(URL(string: entry.url), season: entry.season, episode: entry.episode),
              type != "movie" || Self.isMovieLabel(entry.qualityText) else { return false }
        if let token = entry.releaseInstallation {
            let owner = EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true })
            guard owner.isCurrent, let profile = ProfileStore.shared.activeID?.uuidString,
                  owner.installed.filter({ PlaybackInstallation.token(for: $0.base, profile: profile) == token }).count == 1
            else { return false }
        }
        if let raw = entry.debridService {
            guard let service = DebridService(rawValue: raw),
                  InstalledDebridAccess.shared.permits(entry.installedServiceID, service) else { return false }
        }
        // A saved request has no full row with which to re-check newly active source filters.
        return SourcePreferences.shared.noFiltersActive && SourcePreferences.shared.titleMatchThreshold == 0
    }

    static func meetsHistoryFloor(_ stream: CoreStream, floor: Int, remembered: Bool) -> Bool {
        guard floor > 0 else { return true }
        let label = StreamRanking.knownResolution(StreamRanking.signature(stream))
        let height = StreamRanking.episodeFile(stream).height
        // Missing labels on a previously played file are inconclusive. An explicit downgrade is not.
        if let height, height < floor { return false }
        guard let label else { return remembered }
        return (label == 4000 ? 2160 : label) >= floor
    }

    static func acceptsMedia(_ stream: CoreStream, episode: AppleCWSeriesEpisode?) -> Bool {
        guard !stream.isYouTubeTrailer, stream.archive == nil else { return false }
        let filename = stream.behaviorHints?.filename
        let url = stream.url.flatMap(URL.init(string:))
        guard permitsMedia(filename, season: episode?.season, episode: episode?.episode),
              permitsMediaLocation(url, season: episode?.season, episode: episode?.episode, filename: filename),
              permitsMedia(stream.name, season: episode?.season, episode: episode?.episode, filename: filename)
        else { return false }
        if let url, stream.mediaServerPlaybackURL == nil, !permitsPlaybackURL(url) { return false }
        if let episode {
            return WatchedRelease.matchesEpisode(stream, season: episode.season, episode: episode.episode)
        }
        return permitsMedia(stream.description, season: nil, episode: nil)
    }

    @MainActor
    func acceptsPrepared(_ group: CoreStreamSourceGroup, target: Target) -> Bool {
        guard let stream = group.streams.first, !ProfileStore.activeDisabledAddons().contains(group.id),
              SourcePreferences.shared.titleMatchThreshold == 0 else { return false }
        return Self.acceptsMedia(stream, episode: target.episode) && StreamRanking.passesUserFilters(stream)
    }

    @MainActor
    private func watchedEpisodes(in details: CoreMetaDetails, core: CoreBridge, videos: [CoreVideo]) -> Set<String> {
        let profiles = ProfileStore.shared
        let local = core.usesNativeProfileState ? details.watchedIds :
            (profiles.activeUsesEngineHistory ? core.effectiveWatchedVideoIDs(for: details) : profiles.watchedVideoIds(forMeta: id))
        return local.union(TraktEpisodeShadow.watchedVideoIDs(showIdentity: id, videos: videos))
    }

    @MainActor
    func playbackContext(in details: CoreMetaDetails, core: CoreBridge = .shared) -> (meta: CoreMetaItem, videos: [CoreVideo])? {
        if type == "series" {
            guard let anchor = videoID, !anchor.isEmpty, let meta = details.advisoryMetadata,
                  meta.type == type, meta.id.utf8.elementsEqual(id.utf8), meta.permitsRelease else { return nil }
            let intent: CoreMetaDetails.CWPlayIntent
            if !upNext, let seconds, seconds.isFinite, seconds > 0 {
                intent = .resume
            } else {
                let watched = watchedEpisodes(in: details, core: core, videos: meta.videos ?? [])
                intent = upNext || (seconds == 0 && watched.contains(anchor)) ? .advance(watched: watched) : .current
            }
            let videos = details.appleCWPlayEpisodes(for: id, anchor: anchor, intent: intent)
            guard !videos.isEmpty else { return nil }
            return (meta, videos)
        }
        guard details.appleCWTerminalFullMeta(for: id) != nil,
              let meta = details.advisoryMetadata, meta.permitsRelease, meta.id == id, meta.type == type else { return nil }
        return (meta, [])
    }

    @MainActor
    func target(in details: CoreMetaDetails, core: CoreBridge) -> Target? {
        guard let (meta, videos) = playbackContext(in: details, core: core) else { return nil }
        guard type == "series" else {
            let videos = meta.videos ?? []
            guard videos.count <= 1, videos.allSatisfy({
                Self.isMovieVideo($0.id, season: $0.season, episode: $0.episode) && $0.permitsCWPlayback(in: id)
            }) else { return nil }
            return target(in: [])
        }
        guard let inventory = EpisodePlaybackIdentity.appleCWSeriesInventory(from: videos, authority: .launch) else { return nil }
        let unavailable = Set(videos.lazy.filter {
            !$0.permitsCWPlayback(in: id) || !ReleaseAgenda.episodeHasAired($0.released)
        }.map(\.id))
        let watched = watchedEpisodes(in: details, core: core, videos: videos)
        return target(in: inventory.ordered, unavailable: unavailable, watched: watched)
    }
}

/// Only an explicit, still-owned local Continue Watching press reaches this resolver.
/// Private history is never used for auxiliary lookups or source contributions here.
@MainActor
enum AppleCWSourceResolver {
    struct Launch {
        let meta: PlaybackMeta
        let title: String
        let seconds: Double?
        let videos: [CoreVideo]
        let stream: CoreStream
        let origin: SourceOrigin
        let url: URL
        let ref: DebridPlaybackRef?
        let providers: DebridProviderSnapshot
        let installation: String?
        let isCurrent: @MainActor () -> Bool

        @MainActor
        func bind(_ core: CoreBridge) -> String? {
            if !meta.usesSeriesLifecycle {
                core.loadEnginePlayer(for: stream, sourceGroupID: origin.id)
                return nil
            }
            let base = origin.engineBase ?? (core.usesNativeProfileState ? "vortx://player" : nil)
            let success = core.loadEnginePlayer(for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
                                                base: base, resolvedURL: ref?.url)
            return EpisodePlaybackIdentity.boundVideoID(requestedVideoID: meta.videoId, bindingSucceeded: success)
        }
    }

    static func resolve(_ card: AppleCWCard, core: CoreBridge, stillCurrent: @MainActor () -> Bool) async -> Launch? {
        let profiles = ProfileStore.shared
        let owner = EpisodeSourceOwner(core: core, legacySources: [], legacyIsCurrent: { true })
        guard let profile = profiles.active, profiles.activeID == profile.id,
              let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { return nil }
        let choice = SeriesSourceSticky.currentSnapshot(for: card.id)
        let saved = LastStreamStore.entry(for: card.id, profileID: profile.id)
        let preference = SourcePreferences.shared.rankingSignature
        let pinContext = SourcePinContext(metaId: card.id, isSeries: card.type == "series")
        let pin = SourcePinStore.shared.effectivePin(pinContext)
        func admitted() -> Bool {
            !Task.isCancelled && owner.isCurrent && access.isCurrent(profiles: profiles, core: core)
                && !VortXSyncManager.shared.accountReconnectRequired && !FullscreenPlaybackGate.shared.playerActive
                && !ConnectivityMonitor.shared.hasConfirmedOfflinePath
                && preference == SourcePreferences.shared.rankingSignature
                && pin == SourcePinStore.shared.effectivePin(pinContext) && SeriesSourceSticky.admits(choice)
                && LastStreamStore.entry(for: card.id, profileID: profile.id) == saved
                && card.isLocalHistoryCurrent(core: core, profiles: profiles)
        }
        guard admitted(), stillCurrent(), card.type == "movie" || card.type == "series" else { return nil }
        let deadline = ContinuousClock.now + .seconds(10)
        let target: AppleCWCard.Target
        if card.type == "series" {
            // Do not guess E+1 from an identifier or request sources for the completed episode.
            guard let preview = core.beginCWSourceLookup(type: card.type, id: card.id, videoID: nil),
                  await core.awaitCWPublication(deadline: deadline, isCurrent: { preview() && stillCurrent() && admitted() },
                      ready: {
                          guard let frame = core.metaDetails, frame.selected?.streamPath == nil else { return false }
                          return card.playbackContext(in: frame, core: core) != nil ||
                              frame.appleCWLookupSettled(type: card.type, id: card.id, videoID: nil)
                      }),
                  preview(), stillCurrent(), admitted() else { return nil }
            guard let details = core.metaDetails, details.selected?.streamPath == nil,
                  let exact = card.target(in: details, core: core) else {
                VXProbe.log("cw-resume", "series metadata did not confirm episode")
                return nil
            }
            target = exact
        } else {
            guard let movie = card.target(in: []) else { return nil }
            target = movie
        }
        guard admitted(), stillCurrent(),
              let owns = core.beginCWSourceLookup(type: card.type, id: card.id, videoID: target.id) else { return nil }
        func exactFrame() -> Bool {
            guard let details = core.metaDetails, let path = details.selected?.streamPath,
                  path.resource == "stream", path.type == card.type, path.id == target.id,
                  card.target(in: details, core: core) == target else { return false }
            // Movie ranking reads all the resident groups. The whole selection must agree.
            return target.episode != nil || details.allStreamGroups.allSatisfy { $0.request.path.id == target.id }
        }
        guard await core.awaitCWPublication(deadline: .now + .seconds(10),
                  isCurrent: { owns() && stillCurrent() && admitted() },
                  ready: {
                      guard let frame = core.metaDetails, frame.selected?.streamPath?.id == target.id else { return false }
                      return card.playbackContext(in: frame, core: core) != nil ||
                          frame.appleCWLookupSettled(type: card.type, id: card.id, videoID: target.id)
                  }),
              owns(), stillCurrent(), admitted() else { return nil }
        guard exactFrame(), let details = core.metaDetails,
              let (title, videos) = card.playbackContext(in: details, core: core) else {
            VXProbe.log("cw-resume", "source lookup lost exact metadata")
            return nil
        }
        let metadata = PlaybackMeta(libraryId: card.id, videoId: target.id, type: card.type,
                                    name: title.name, poster: title.poster,
                                    season: target.episode?.season, episode: target.episode?.episode)
        let roles = SourceIndexIdentity.Roles(catalogID: card.id, defaultVideoID: title.behaviorHints?.defaultVideoId,
                                              currentVideoID: target.episode?.id, kind: target.episode == nil ? .movie : .series)
        guard SourceIndexIdentity.resolve(roles) != .mismatch else { return nil }
        let auxiliary = SourceIndexIdentity.publicationTarget(roles, season: metadata.season, episode: metadata.episode)
        let serverTarget = target.episode == nil
            ? SourceIndexIdentity.mediaServerTarget(preferring: auxiliary, metaID: card.id, videoID: target.id)
            : SourceIndexIdentity.mediaServerTarget(preferring: auxiliary, metaID: card.id, videoID: target.id,
                                                    season: metadata.season, episode: metadata.episode)
        let match = SourceTitleMatch.Target(title: title.name, year: SourceTitleMatch.year(from: title.releaseInfo),
                                            season: metadata.season, episode: metadata.episode)
        let list = SourceListModel()
        let search = TorBoxSearchSource(), index = SourceIndexServeSource()
        let servers = MediaServerSource(), cache = DebridCacheAwareness()
        list.setContext(metaId: card.id, streamId: target.episode?.id, continuity: saved?.qualityText, pin: pin,
                        auxiliaryTarget: auxiliary, mediaServerTarget: serverTarget, titleMatch: match)
        AuxiliarySourcePipeline.refresh(target: auxiliary, torBox: search, sourceIndex: index,
                                        isSignedIn: VortXSyncManager.shared.isSignedIn)
        servers.refresh(imdb: SourceIndexIdentity.resolve(roles).titleID, season: metadata.season, episode: metadata.episode,
                        title: title.name, year: match.year, publicationTarget: serverTarget)
        list.bind(core: core, torbox: search, singularity: index, mediaServers: servers, debridCache: cache)
        var checkedCache = false
        for await _ in list.selectionUpdates.observe() {
            guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
            let receipt = list.playbackReceipt(pin: pin)
            let offer = receipt == nil ? list.earlyWatchOffer : nil
            var admittedOffer: (CoreStream, SourceOrigin)?
            if let offer, let origin = list.admittedEarlyWatchOrigin(offer.stream, offer: offer, pin: pin) {
                admittedOffer = (offer.stream, origin)
            }
            guard receipt != nil || admittedOffer != nil else { continue }
            let immediate = saved?.immediateResume(for: card, target: target, in: list.groups, profile: choice.profile,
                                                   pin: pin, cached: cache.providerSnapshot.hashes,
                                                   requiring: admittedOffer)
            guard receipt != nil || immediate != nil else { continue }
            if let receipt, immediate == nil, !checkedCache {
                checkedCache = true
                let raw = core.streamGroups(forStreamId: target.id)
                await cache.refreshForContinueWatching(from: raw + list.groups)
                guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
                guard list.playbackReceiptIsCurrent(receipt, pin: pin) else { continue }
            }
            let providers = cache.providerSnapshot
            let groups = list.groups
            let selected: CoreStream?
            var selectedOrigin: SourceOrigin?
            if let match = immediate ?? saved?.resumeMatch(for: card, target: target, in: groups, profile: choice.profile,
                                                           pin: pin, cached: providers.hashes) {
                VXProbe.log("cw-resume", "matched the last played release")
                selected = match.stream
                selectedOrigin = match.origin
            } else if target.episode != nil, let proof = owner.watchedRelease(choice) {
                let eligible = proof.groups(groups, cachedHashes: providers.hashes, advancing: target.seconds == nil,
                                            matchesTarget: { AppleCWCard.acceptsMedia($0, episode: target.episode) })
                selected = StreamRanking.best(eligible, continuity: saved?.qualityText, binge: choice.bingeGroup,
                                              pin: pin, debridCachedHashes: providers.hashes)
            } else if let best = list.best, !AppleCWCard.acceptsMedia(best, episode: target.episode) {
                // A dead or mislabeled winner cannot authorize a different installation,
                // release, server edition or peer transfer. Try its playable direct siblings.
                guard best.mediaServerSelectionID == nil,
                      let origin = SourceOrigin.current(for: best, clicked: nil, groups: groups),
                      let group = groups.first(where: { $0.id == origin.id }) else { return nil }
                let eligible = group.streams.filter {
                    $0.url != nil && !$0.isTorrent && !$0.isUsenet && $0.mediaServerSelectionID == nil
                        && $0.behaviorHints?.bingeGroup == best.behaviorHints?.bingeGroup
                        && AppleCWCard.acceptsMedia($0, episode: target.episode)
                }
                let siblings = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: eligible)
                selected = StreamRanking.best([siblings], continuity: saved?.qualityText, pin: pin,
                                              debridCachedHashes: providers.hashes)
            } else {
                selected = list.best
            }
            guard let proposed = selected,
                  let automatic = ServerEditionPlayback.shared.automatic(proposed, candidates: groups.flatMap(\.streams),
                      meta: metadata, explicit: false, needsChoice: servers.needsVersionChoice(proposed)),
                  selectedOrigin == nil || automatic.stream == proposed,
                  let origin = SourceOrigin.current(for: automatic.stream, clicked: selectedOrigin, groups: groups),
                  servers.admits(automatic.stream, for: serverTarget) else { return nil }
            let stream = automatic.stream
            guard AppleCWCard.acceptsMedia(stream, episode: target.episode) else { return nil }
            let floor = AppleCWCard.minimumHeight(savedRank: saved?.qualityText.flatMap(StreamRanking.knownResolution),
                                                   chosenRank: choice.resolution, measuredHeight: choice.measuredResolution)
            guard AppleCWCard.meetsHistoryFloor(stream, floor: floor, remembered: selectedOrigin != nil) else { return nil }
            func publicationIsCurrent() -> Bool {
                if let receipt { return list.playbackReceiptIsCurrent(receipt, pin: pin) }
                guard let offer, let immediate, immediate.stream == stream, immediate.origin == origin else { return false }
                return list.admittedEarlyWatchOrigin(stream, offer: offer, pin: pin) == origin
            }
            func current() -> Bool {
                // These contributors are weakly held by the source list. Retain them through admission.
                withExtendedLifetime((search, index, servers, cache)) {
                    owns() && admitted() && exactFrame() && automatic.isCurrent()
                        && publicationIsCurrent()
                        && SourceOrigin.current(for: stream, clicked: origin, groups: list.groups) == origin
                        && servers.admits(stream, for: serverTarget)
                        && (stream.installedServiceID.map { InstalledDebridAccess.shared.selection($0) != nil } ?? true)
                }
            }
            guard stillCurrent(), current() else { return nil }
            var seconds = target.seconds
            if stream.mediaServerPlaybackURL != nil {
                guard let offset = await ServerEditionPlayback.shared.offset(stream, meta: metadata),
                      stillCurrent(), current(), target.seconds == nil || target.seconds == offset else { return nil }
                seconds = offset
            }
            let episode = target.episode.map { DebridEpisode(season: $0.season, episode: $0.episode) }
            let evidence = providers.evidence(for: stream)
            let ref: DebridPlaybackRef?
            if stream.isTorrent || stream.isUsenet {
                ref = await DebridCoordinator.shared.resolvedPlaybackRef(for: stream, episode: episode,
                    confirmedCachedHashes: providers.hashes, confirmedUsenetURLs: cache.cachedUsenetURLs,
                    providerEvidence: evidence, permitsProviderCreate: false)
            } else { ref = nil }
            let permitPeer = !choice.keepsInstantSource && saved?.torrent == true && saved?.debridService == nil
                && !PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly && evidence == nil
            guard stillCurrent(), current(), ref != nil || !stream.isTorrent || permitPeer,
                  let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(isUsenet: stream.isUsenet,
                      resolvedURL: ref?.url, fallbackURL: stream.playableURL(isEpisode: target.episode != nil)),
                  AppleCWCard.permitsPlaybackURL(url),
                  AppleCWCard.permitsMediaLocation(url, season: metadata.season, episode: metadata.episode,
                                           filename: stream.behaviorHints?.filename),
                  servers.admits(stream, for: serverTarget, url: url) else {
                ref?.nativeUsenetLease?.close()
                return nil
            }
            let name = target.episode.map { "\(title.name)  ·  S\($0.season)E\($0.episode)" } ?? title.name
            return Launch(meta: metadata, title: name, seconds: seconds, videos: videos,
                          stream: stream, origin: origin, url: url, ref: ref, providers: providers,
                          installation: PlaybackInstallation.token(for: origin.id, profile: choice.profile), isCurrent: current)
        }
        return nil
    }
}
