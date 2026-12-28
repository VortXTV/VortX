import Foundation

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
        if let raw = entry.debridService {
            guard let service = DebridService(rawValue: raw),
                  InstalledDebridAccess.shared.permits(entry.installedServiceID, service) else { return false }
        }
        // A saved request has no full row with which to re-check newly active source filters.
        return SourcePreferences.shared.noFiltersActive && SourcePreferences.shared.titleMatchThreshold == 0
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
    func target(in details: CoreMetaDetails, core: CoreBridge) -> Target? {
        guard let meta = details.advisoryMetadata, meta.id == id, meta.type == type,
              details.appleCWTerminalFullMeta(for: id) != nil else { return nil }
        guard type == "series" else {
            let videos = meta.videos ?? []
            guard videos.count <= 1, videos.allSatisfy({
                Self.isMovieVideo($0.id, season: $0.season, episode: $0.episode) && $0.labelScope.allows(id)
            }) else { return nil }
            return target(in: [])
        }
        let videos = details.appleCWLaunchEpisodes(for: id)
        guard let inventory = EpisodePlaybackIdentity.appleCWSeriesInventory(from: videos, authority: .launch) else { return nil }
        let unavailable = Set(videos.lazy.filter {
            !$0.labelScope.allows(id) || !ReleaseAgenda.episodeHasAired($0.released)
        }.map(\.id))
        let profiles = ProfileStore.shared
        let local = core.usesNativeProfileState ? details.watchedIds :
            (profiles.activeUsesEngineHistory ? core.effectiveWatchedVideoIDs(for: details) : profiles.watchedVideoIds(forMeta: id))
        let watched = local.union(TraktEpisodeShadow.watchedVideoIDs(showIdentity: id, videos: videos))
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
                      ready: { core.metaDetails?.appleCWTerminalFullMeta(for: card.id) != nil }),
                  preview(), let details = core.metaDetails, details.selected?.streamPath == nil,
                  let exact = card.target(in: details, core: core) else { return nil }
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
                  ready: { core.metaDetails?.appleCWTerminalFullMeta(for: card.id) != nil }),
              owns(), exactFrame(), let details = core.metaDetails, let title = details.advisoryMetadata else { return nil }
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
            guard let receipt = list.playbackReceipt(pin: pin) else { continue }
            if !checkedCache {
                checkedCache = true
                let raw = core.streamGroups(forStreamId: target.id)
                await cache.refreshForContinueWatching(from: raw + list.groups)
                guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
                guard list.playbackReceiptIsCurrent(receipt, pin: pin) else { continue }
            }
            let providers = cache.providerSnapshot
            let groups = list.groups
            let selected: CoreStream?
            if target.episode != nil, let proof = owner.watchedRelease(choice) {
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
                  let origin = SourceOrigin.current(for: automatic.stream, clicked: nil, groups: groups),
                  servers.admits(automatic.stream, for: serverTarget) else { return nil }
            let stream = automatic.stream
            guard AppleCWCard.acceptsMedia(stream, episode: target.episode) else { return nil }
            let hint = saved?.qualityText.flatMap(StreamRanking.knownResolution) ?? 0
            let floor = max(hint == 4000 ? 2160 : hint, choice.measuredResolution ?? 0, choice.resolution ?? 0)
            if floor > 0 {
                guard let quality = StreamRanking.knownResolution(StreamRanking.signature(stream)),
                      (quality == 4000 ? 2160 : quality) >= floor,
                      (StreamRanking.episodeFile(stream).height ?? floor) >= floor else { return nil }
            }
            func current() -> Bool {
                // These contributors are weakly held by the source list. Retain them through admission.
                withExtendedLifetime((search, index, servers, cache)) {
                    owns() && admitted() && exactFrame() && automatic.isCurrent()
                        && list.playbackReceiptIsCurrent(receipt, pin: pin)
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
            return Launch(meta: metadata, title: name, seconds: seconds, videos: details.appleCWLaunchEpisodes(for: card.id),
                          stream: stream, origin: origin, url: url, ref: ref, providers: providers,
                          installation: PlaybackInstallation.token(for: origin.id, profile: choice.profile), isCurrent: current)
        }
        return nil
    }
}
