import Foundation

extension CWPlayedRelease {
    func episodeWitness(_ stream: CoreStream, title: String, addon: String, language: String,
                        release: String) -> EpisodeWitness? {
        guard ["torrentio", "torrentio rd"].contains(addon.lowercased()), release.hasPrefix("torrentio|"),
              let url = EpisodePreparationSelection(stream)?.url,
              case .identified(let service) = StreamRanking.perFileService(stream, addon: addon),
              StreamRanking.perFileSeries(stream, title: title, required: true),
              StreamRanking.permitsPerFileAudio(stream, language: language, advertised: true),
              let team = StreamRanking.perFileTeam(WatchedRelease.memberName(stream).lowercased()),
              StreamRanking.perFileTeam(url.lastPathComponent.lowercased()).map({ $0 == team }) != false
        else { return nil }
        return EpisodeWitness(scope: installation, fields: [title, addon, release, language, service, team],
                              url: url, hash: stream.behaviorHints?.videoHash)
    }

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
                   episode: AppleCWSeriesEpisode?, cached: Set<String>,
                   catalogue: AppleCWSeriesEpisode? = nil) -> (stream: CoreStream, origin: SourceOrigin)? {
        guard let origin = origin(in: groups, profile: profile) else { return nil }
        let token = installation.base64EncodedString()
        guard let row = uniqueMatch(in: origin.streams, identity: { row in
            guard let candidate = CWPlayedRelease(stream: row, installation: token), confirms(candidate),
                  AppleCWCard.acceptsMedia(row, episode: episode, catalogue: catalogue),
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
            played.sourceRow = .init(source)
            let origin = installation ?? WatchedRelease.mountedOrigin(
                stream: source, url: URL(string: played.url), resolvedHash: played.infoHash,
                groups: groups(), profile: profileID.uuidString, season: entry.season, episode: entry.episode)?.installation
            played.playedRelease = CWPlayedRelease(stream: source, installation: origin)
            if entry.type == "series", source.behaviorHints?.bingeGroup?.hasPrefix("torrentio|") == true,
               let origin, let identity = played.playedRelease,
               WatchedRelease.matchesEpisode(source, season: entry.season, episode: entry.episode) {
                let choice = SeriesSourceSticky.currentSnapshot(for: libraryId)
                if choice.profile == profileID.uuidString, choice.installation == origin, let addon = choice.addon,
                   let language = choice.audioLanguage, let release = choice.bingeGroup,
                   release == source.behaviorHints?.bingeGroup {
                    played.playedRelease?.nextEpisode = identity.episodeWitness(source, title: entry.name,
                        addon: addon, language: language, release: release)
                }
            }
        }
        if played.releaseInstallation == nil {
            played.hiddenAddons = hiddenAddonsMark(ProfileStore.activeDisabledAddons())
        }
        // Even a short pause can cross a sign-out, key replacement or add-on removal.
        // Keep identifiers only, never capture the source row, route or credential snapshot.
        // Renewing the same sign-in, or changing a key this link never used, does not retire it.
        let owner = CredentialScopeRegistry.shared.ownerMark()
        let revision = DebridKeys.shared.revision
        let usesKey = played.debridService != nil || played.debridOrigin != nil
        let serviceID = source?.installedServiceID
        record(libraryId: libraryId, entry: played, profileID: profileID,
               resumingInstallation: resuming ? installation : nil) {
            guard CredentialScopeRegistry.shared.isSameOwner(owner),
                  !usesKey || DebridKeys.shared.revision == revision else { return false }
            if let serviceID { return InstalledDebridAccess.shared.selection(serviceID) != nil }
            return true
        }
    }
}

extension LastStreamStore.Entry {
    /// The address still leads to the episode that was watched, by the catalogue's numbers or by those in the name of
    /// the file that played, such as "S01E58" for the first episode of season 2.
    func fits(_ address: URL?) -> Bool {
        if AppleCWCard.permitsMediaLocation(address, season: season, episode: episode) { return true }
        guard let own = CWInstalledSource.label(sourceRow?.filename), own.season != season || own.number != episode else { return false }
        return AppleCWCard.permitsMediaLocation(address, season: own.season, episode: own.number)
    }
}

extension LastStreamStore.Entry.SourceRow {
    init(_ stream: CoreStream) {
        let hints = stream.behaviorHints
        self.init(name: stream.name, description: stream.description, filename: hints?.filename,
                  bingeGroup: hints?.bingeGroup, videoHash: hints?.videoHash, videoSize: hints?.videoSize)
    }

    func stream(_ address: [String: Any]) -> CoreStream? {
        var hints: [String: Any] = [:]
        hints["filename"] = filename
        hints["bingeGroup"] = bingeGroup
        hints["videoHash"] = videoHash
        hints["videoSize"] = videoSize
        var json = address
        json["name"] = name
        json["description"] = description
        json["behaviorHints"] = hints
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(CoreStream.self, from: data)
    }
}

extension LastStreamStore.Entry {
    /// The file as its add-on listed it, for a press that is ahead of the list. A direct address, or without one
    /// the exact file of a torrent. A record from an earlier version knows only its quality and release group.
    /// Its title is no description of a file: every link of one episode would share a saved subtitle timing.
    /// A link the app opened through a debrid key is `resolved`: it keeps the file it came from,
    /// because its add-on lists that file and never the address.
    @MainActor
    func replayRow(url: URL?, resolved: Bool = false) -> CoreStream? {
        if resolved, let listed = replayRow(url: nil) { return listed }
        let row = sourceRow ?? .init(description: qualityText, bingeGroup: bingeGroup)
        if let url { return row.stream(["url": url.absoluteString]) }
        guard let infoHash, let fileIdx, fileIdx >= 0 else { return nil }
        return row.stream(["infoHash": infoHash, "fileIdx": fileIdx])
    }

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

    /// A still-authorised direct resume may lack its panel. Only reconstruct the row that
    /// played, with its verified group tag; never put the remembered row in the sources list.
    func directEpisodeOrigin(url: URL, profileID: UUID?, groups: [CoreStreamSourceGroup],
                             installed: [(base: String, name: String)]) -> (stream: CoreStream, addon: String)? {
        guard type == "series", self.url == url.absoluteString, let group = bingeGroup,
              let profile = profileID?.uuidString, let token = releaseInstallation,
              playedRelease?.confirmsDirectEpisode(url: self.url, group: group) == true,
              debridService == nil, torrent != true, infoHash == nil, (headers ?? [:]).isEmpty,
              WatchedRelease.leavesMountOpen(groups, installation: token, profile: profile, release: group,
                                             season: season, episode: episode, listing: { $0.url == self.url })
        else { return nil }
        let mounts = installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == token }
        guard mounts.count == 1, let mount = mounts.first, !mount.name.isEmpty else { return nil }
        let played = sourceRow.flatMap { $0.bingeGroup == group ? $0 : nil }
        // What the add-on wrote must not stand in the way of a link that opens without it.
        for candidate in [played, .init(bingeGroup: group)] {
            if let row = candidate?.stream(["url": self.url]), EpisodePreparationSelection(row)?.url == url,
               WatchedRelease.matchesEpisode(row, season: season, episode: episode) { return (row, mount.name) }
        }
        return nil
    }

    /// Only attach metadata from the installation and member that actually played.
    /// While the list is loading we can still play the live request without guessing an origin.
    @MainActor
    func resumeGroups(_ groups: [CoreStreamSourceGroup], profileID: UUID?) -> [CoreStreamSourceGroup] {
        guard let playedRelease else {
            // A legacy direct link can open before or after the add-on replies.
            // Check the saved row first, before either player takes the first
            // listing at this address as the source that was actually played.
            guard type == "series", torrent != true, infoHash == nil, debridService == nil,
                  !groups.isEmpty, let address = URL(string: url),
                  groups.contains(where: { $0.streams.contains { $0.url == url } }) else { return groups }
            guard let profileID, let saved = replayRow(url: address),
                  WatchedRelease.mountedOrigin(stream: saved, url: address, resolvedHash: nil, groups: groups,
                                               profile: profileID.uuidString, season: season, episode: episode) != nil
            else { return [] }
            return groups
        }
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

    /// The pinned add-on's own pinned release satisfies the pin. Any other pin needs a fresh choice.
    static func keepsPin(_ pin: ResolvedPin, base: String?, release: String?) -> Bool {
        guard let base, let expected = pin.pin.installation,
              PlaybackInstallation.pinToken(for: base, profile: pin.profile) == expected else { return false }
        switch pin.scope {
        case .global: return true
        case .entry: return pin.pin.bingeGroup?.isEmpty == false && pin.pin.bingeGroup == release
        }
    }

    /// Whether a press may reopen this link without asking any add-on. It is the file the viewer chose and
    /// watched, so filters and the title threshold, which sort a fresh list, never send the press to a search.
    @MainActor
    func acceptsRemembered(_ entry: LastStreamStore.Entry) -> Bool {
        guard matches(type: entry.type, videoID: entry.videoId, season: entry.season, episode: entry.episode),
              !ProfileStore.activeIsKids(),
              entry.torrent != true || (!PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly)
        else { return false }
        // The file that played may count the episode in its own way. Its address then repeats the file's numbers.
        guard Self.permitsMedia(entry.title, season: entry.season, episode: entry.episode),
              entry.fits(URL(string: entry.url)),
              type != "movie" || Self.isMovieLabel(entry.qualityText) else { return false }
        var base: String?
        if let token = entry.releaseInstallation {
            let owner = EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true })
            guard owner.isCurrent, let profile = ProfileStore.shared.activeID?.uuidString else { return false }
            let mounted = owner.installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == token }
            guard mounted.count == 1, let mount = mounted.first,
                  !ProfileStore.shared.isAddonDisabledForActive(base: mount.base),
                  !ProfileStore.activeDisabledAddons().contains(where: {
                      PlaybackInstallation.token(for: $0, profile: profile) == token
                  }) else { return false }
            base = mount.base
        } else if !ProfileStore.activeDisabledAddons().isEmpty,
                  entry.hiddenAddons != LastStreamStore.hiddenAddonsMark(ProfileStore.activeDisabledAddons()) {
            // It may have come from an add-on that has been hidden since.
            return false
        }
        let context = SourcePinContext(metaId: id, isSeries: type == "series")
        if let pin = SourcePinStore.shared.effectivePin(context),
           !Self.keepsPin(pin, base: base, release: entry.bingeGroup) { return false }
        if let raw = entry.debridService {
            guard let service = DebridService(rawValue: raw),
                  InstalledDebridAccess.shared.permits(entry.installedServiceID, service) else { return false }
        }
        return true
    }

    /// How long the list may wait for silent add-ons. Three seconds stay for ranking a long list and opening the link.
    static func listWait(left: Duration) -> TimeInterval {
        let seconds = TimeInterval(left.components.seconds) + TimeInterval(left.components.attoseconds) / 1e18
        return max(0, min(SourceSettlementPolicy.maximumWait, seconds - 3))
    }

    /// While add-ons are still silent, a file that names only other languages can wait for one in the viewer's language.
    /// A language in the name of the series or the episode, as in "Russian Doll", is no audio label.
    static func namesOnlyOtherLanguages(_ stream: CoreStream, heard: String? = nil,
                                        named titles: CWInstalledSource.Continuity? = nil) -> Bool {
        let wanted = heard.map { [$0] } ?? TrackPreferences.current.audioLanguages
        func mismatch(_ row: CoreStream) -> Bool {
            !wanted.isEmpty && wanted.allSatisfy { StreamRanking.continuityLanguageMismatch(row, desired: $0) }
        }
        return mismatch(stream) && titles?.withoutTitles(stream).map(mismatch) != false
    }

    static func meetsHistoryFloor(_ stream: CoreStream, floor: Int, remembered: Bool) -> Bool {
        guard floor > 0 else { return true }
        let label = StreamRanking.knownResolution(StreamRanking.signature(stream))
        let height = StreamRanking.episodeFile(stream).height
        // Missing labels on a previously played file are inconclusive. An explicit downgrade is not.
        if let height, height < floor { return false }
        guard let label else {
            // "1080p60" is a height with its frame rate, which the shared labels do not read.
            let text = StreamRanking.signature(stream)
            let paced = #"(?<![a-z0-9])(?:2160|1440|1080|720|576|540|480|360|240)(?=[pi][0-9]{2,3}(?:fps)?(?![a-z0-9]))"#
            return text.range(of: paced, options: .regularExpression).flatMap { Int(text[$0]) }.map { $0 >= floor } ?? remembered
        }
        return (label == 4000 ? 2160 : label) >= floor
    }

    static func acceptsMedia(_ stream: CoreStream, episode: AppleCWSeriesEpisode?, catalogue: AppleCWSeriesEpisode? = nil) -> Bool {
        guard !stream.isYouTubeTrailer, stream.archive == nil else { return false }
        let filename = stream.behaviorHints?.filename
        let url = stream.url.flatMap(URL.init(string:))
        guard permitsMedia(filename, season: episode?.season, episode: episode?.episode),
              permitsMediaLocation(url, season: episode?.season, episode: episode?.episode, filename: filename),
              permitsMedia(stream.name, season: episode?.season, episode: episode?.episode, filename: filename)
        else { return false }
        if let url, stream.mediaServerPlaybackURL == nil, !permitsPlaybackURL(url) { return false }
        if let episode {
            return WatchedRelease.matchesEpisode(stream, season: episode.season, episode: episode.episode,
                                                 catalogue: catalogue.map { ($0.season, $0.episode) })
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
        guard type == "movie", let meta = details.appleCWMovieMeta(for: id) else { return nil }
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

/// Resolve the installed transport and its declared resources independently of the
/// order in which other providers answer. Keep the original base for engine binding.
struct CWInstalledSource: Sendable {
    /// What is known of the series when no file of the next episode is proven, because part of the record is
    /// missing or the add-on names its files differently. The next episode stays with this add-on, at the
    /// watched resolution or better.
    struct Continuity: Sendable {
        let release: String?
        var language: String?
        /// Team and source of the watched file, for an add-on whose release name also says the language.
        var team: String? = nil
        var grade: String? = nil
        /// The names of the series and the episode. A language in them, as in "Russian Doll", is no audio label.
        var titles: [String] = []

        /// Never a peer transfer the viewer did not choose, or a link that only asks the service to download
        /// the file. Another known language only when the caller has nothing better left.
        func admits(_ row: CoreStream, cached: Set<String>, inAnyLanguage: Bool = false) -> Bool {
            if namesAnotherLanguage(row) {
                guard inAnyLanguage, !SourcePreferences.reading.preferredAudioOnly else { return false }
            }
            if row.isTorrent { return row.infoHash.map { cached.contains($0.lowercased()) } == true }
            return row.isUsenet || !StreamRanking.deniesInstant(row, StreamRanking.signature(row))
        }

        /// A file of the watched team and source. A name that shows no team counts when everything after the
        /// episode and its title is the same as in the watched file.
        func isWatchedTeam(_ row: CoreStream, after watched: String?) -> Bool {
            let file = StreamRanking.episodeFile(row)
            func picture(_ name: String?) -> String? { name.flatMap { StreamRanking.junkClass(StreamRanking.perFileTags($0.lowercased())) } }
            guard picture(row.behaviorHints?.filename) == picture(watched) else { return false }
            guard (release != nil && row.behaviorHints?.bingeGroup == release)
                    || (grade != nil && file.grade?.rawValue == grade) else { return false }
            func isSameTeam() -> Bool {
                guard let team = watched.flatMap(CWInstalledSource.endingTeam) else { return false }
                return row.behaviorHints?.filename.flatMap(CWInstalledSource.endingTeam) == team
            }
            if let team { return file.teamKey == team || file.teamKey == nil && isSameTeam() }
            func ending(_ name: String) -> String {
                // Without "S01E02" nothing marks where the title ends, so the first technical word does.
                CWInstalledSource.namesEpisode(name) ? StreamRanking.perFileTags(name.lowercased(), audioOnly: true)
                    : CWInstalledSource.technicalEnding(name) ?? name.lowercased()
            }
            guard let watched, let name = row.behaviorHints?.filename else { return false }
            return isSameTeam() || ending(name) == ending(watched)
        }

        /// The watched release in the heard language or without a label. Everything else is a later choice.
        func isWatched(_ row: CoreStream, cached: Set<String>, after watched: String?) -> Bool {
            admits(row, cached: cached) && (isWatchedTeam(row, after: watched) || isWatchedRelease(row))
        }

        /// Every label counts on its own, as it does for Next Episode. A heading in the heard language does not
        /// make up for a file name in another one. A file without a label or with several languages is fine.
        func namesAnotherLanguage(_ row: CoreStream) -> Bool {
            guard let language else { return false }
            if releaseNamesAnotherLanguage(row, than: language) { return true }
            func mismatch(_ row: CoreStream) -> Bool {
                // Cheapest question first. In a long list most rows are settled by it.
                if StreamRanking.continuityLanguageMismatch(row, desired: language)
                    || StreamRanking.episodeAudioPriority(row, desired: language) < 0 { return true }
                let named = StreamRanking.advertisesAudio(row, language: language)
                    || StreamRanking.declaredEpisodeAudio(row, language: language) != nil
                return !StreamRanking.permitsPerFileAudio(row, language: language, advertised: named,
                                                          confirmingSelection: true, watchedMember: true)
            }
            return mismatch(row) && withoutTitles(row).map(mismatch) != false
        }

        /// An add-on can tell the language only in its release name: "id|2160p|WEB-DL|French". Several languages,
        /// "Multi" and words that are no language say nothing against the file.
        private func releaseNamesAnotherLanguage(_ row: CoreStream, than language: String) -> Bool {
            guard let name = row.behaviorHints?.bingeGroup, name.utf8.count <= 512 else { return false }
            let fields = name.lowercased().split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard (4...15).contains(fields.count), StreamRanking.minimumEpisodeHeight(fields[1]) != nil,
                  StreamRanking.sourceGrade(fields[2]) != nil else { return false }
            // One field can hold a whole list, as in "French, English".
            let named = fields.dropFirst(3).flatMap { $0.split(whereSeparator: { ",/+&".contains($0) }) }.map { field -> [String]? in
                let word = field.trimmingCharacters(in: .whitespaces)
                return StreamRanking.declaredAudioTracks(in: "audio:\(word)"[...]) ?? Self.languageNames[word].map { [$0] }
            }
            return !named.isEmpty && !named.contains(nil)
                && !named.contains { $0?.contains(AudioLanguagePolicy.canonical(language)) == true }
        }

        /// The English name of every language, for the ones the ranking has no words for.
        private static let languageNames: [String: String] = {
            let english = Locale(identifier: "en")
            return Dictionary(NSLocale.isoLanguageCodes.compactMap { code in
                english.localizedString(forLanguageCode: code).map { ($0.lowercased(), AudioLanguagePolicy.canonical(code)) }
            }, uniquingKeysWith: { first, _ in first })
        }()

        /// The row without the names of the series and the episode, or nil when it shows neither. A name of one word
        /// counts only at the start of a line or right after the episode number. Every other word still counts.
        fileprivate func withoutTitles(_ row: CoreStream) -> CoreStream? {
            guard !titles.isEmpty else { return nil }
            var text = LastStreamStore.Entry.SourceRow(row)
            // The language is read in the link's file name too, so the names have to go there as well.
            let link = row.url.flatMap(URL.init(string:))
            var linked = link?.lastPathComponent
            let whole = text, wholeLink = linked
            for title in titles {
                let words = title.split { !$0.isLetter && !$0.isNumber }.map { NSRegularExpression.escapedPattern(for: String($0)) }
                guard !words.isEmpty else { continue }
                let place = words.count > 1 ? #"((?<![\p{L}\p{N}]))"#
                    : #"((?:(?m:^)|(?<![a-z0-9])s[0-9]{1,4}[ ._-]?e[0-9]{1,4}(?![0-9]))[^\p{L}\p{N}\n]*)"#
                let phrase = words.joined(separator: #"[^\p{L}\p{N}\n]+"#) + #"(?![\p{L}\p{N}])"#
                func removing(_ field: String?) -> String? {
                    field?.replacingOccurrences(of: "(?i)" + place + phrase, with: "$1", options: .regularExpression)
                }
                text.name = removing(text.name)
                text.description = removing(text.description)
                text.filename = removing(text.filename)
                linked = removing(linked)
            }
            guard text != whole || linked != wholeLink else { return nil }
            let address = linked == wholeLink ? row.url
                : link?.deletingLastPathComponent().appendingPathComponent(linked ?? "").absoluteString
            return text.stream(address.map { ["url": $0] } ?? ["infoHash": row.infoHash ?? ""])
        }

        /// The same with only the names that change which language a row seems to have, alone or by one word: "Russian
        /// Doll" adds one, "Multi" or "Dual" hides one. Any other name can stay in the rows, and a long list is read
        /// twice as fast.
        func keepingTellingTitles() -> Self {
            let wanted = language.map { [$0] } ?? TrackPreferences.current.audioLanguages
            func isForeign(_ text: String, to wanted: String) -> Bool? {
                let file = "E.S01E02." + text + ".1080p.WEB-DL." + text + ".mkv"
                let row = LastStreamStore.Entry.SourceRow(name: "1080p\n" + text, description: text + "\n1080p " + text + "\n" + file,
                                                          filename: file, bingeGroup: nil, videoHash: nil, videoSize: nil)
                    .stream(["url": "https://name.invalid/" + file])
                return row.map {
                    Self(release: nil, language: wanted).namesAnotherLanguage($0) || AppleCWCard.namesOnlyOtherLanguages($0, heard: wanted)
                }
            }
            func tells(_ text: String) -> Bool {
                wanted.contains { wanted in
                    isForeign(text, to: wanted) != false
                        || ["iTALiAN", "FRENCH"].contains { isForeign($0, to: wanted) == true && isForeign(text + "." + $0, to: wanted) != true }
                }
            }
            var kept = self
            kept.titles = titles.filter { title in
                tells(title) || title.split { !$0.isLetter && !$0.isNumber }.contains { tells(String($0)) }
            }
            return kept
        }

        /// The release that was watched, also when its name now says another language. One release name can
        /// stand for several teams, so two known teams decide.
        func isWatchedRelease(_ row: CoreStream) -> Bool {
            let sameName = release != nil && row.behaviorHints?.bingeGroup == release
            let file = StreamRanking.episodeFile(row)
            guard let team, let other = file.teamKey else { return sameName }
            return team == other && (sameName || (grade != nil && file.grade?.rawValue == grade))
        }
    }

    let installation: String
    let profile: String
    let transport: String
    let type: String
    let titleID: String
    let provider: EpisodeSourceProvider

    init?(installation: String, profile: String, type: String, titleID: String, videoID: String,
          installed: [(base: String, name: String)], providers: [EpisodeSourceProvider], disabled: Set<String>) {
        let mounts = installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == installation }
        let matches = providers.filter { PlaybackInstallation.token(for: $0.source.base, profile: profile) == installation }
        guard mounts.count == 1, let mount = mounts.first, matches.count == 1, let source = matches.first,
              source.videoID == videoID, !videoID.isEmpty, !titleID.isEmpty,
              source.streamID == nil || source.streamID == videoID,
              source.metadataID == nil || (type == "series" && source.metadataID == titleID),
              source.streamID != nil || source.metadataID != nil,
              (type == "series" && videoID != titleID) || (type == "movie" && videoID == titleID),
              !disabled.contains(ProfileAddonPreferencesPolicy.identity(mount.base)),
              !disabled.contains(ProfileAddonPreferencesPolicy.identity(source.source.base)) else { return nil }
        self.installation = installation
        self.profile = profile
        self.transport = mount.base
        self.type = type
        self.titleID = titleID
        self.provider = source
    }

    /// Whether the add-on is still there for this viewer, also when it cannot answer for this title.
    static func isInstalled(_ token: String, profile: String, installed: [(base: String, name: String)],
                            disabled: Set<String>) -> Bool {
        installed.contains { mount in
            let address = ProfileAddonPreferencesPolicy.identity(mount.base)
            let source = address.hasSuffix("/manifest.json") ? String(address.dropLast("/manifest.json".count)) : address
            return PlaybackInstallation.token(for: mount.base, profile: profile) == token
                && disabled.isDisjoint(with: [address, source])
        }
    }

    @MainActor
    func fetch(_ read: (EpisodeSourceProvider, String) async -> CoreStreamSourceGroup?) async -> CoreStreamSourceGroup? {
        guard !Task.isCancelled, let reply = await read(provider, type), !Task.isCancelled,
              reply.id == provider.source.base, reply.addon == provider.source.name else { return nil }
        return CoreStreamSourceGroup(id: transport, addon: reply.addon, streams: reply.streams)
    }

    /// Words that name a bonus clip, unless the episode itself is called that.
    static let clipWords = #"(?i)(?<![a-z0-9])(?:behind[ ._-]+the[ ._-]+scenes|deleted[ ._-]+scenes?|featurettes?|recap|teaser|promo|preview|trailers?|sneak[ ._-]+peek|making[ ._-]+of|bloopers?)(?![a-z0-9])"#

    private static let namedSeason = #"(?i)(?<![\p{L}\p{N}])(?:s[0-9]{1,2}|season[ ._]{0,3}[0-9]{1,2}|[0-9]{1,2}(?:st|nd|rd|th)[ ._]{1,3}season)[)\]]?"#

    /// The season and the episode number right after it, as in "Example S2 - 02", "Example.S02.02" or "Example S02 [02]".
    /// Sound ("5.1"), a range ("01-12"), half an episode ("03.5"), a year and a picture size are no episode number.
    static func seasonNumber(_ filename: String?) -> (season: Int, number: Int)? {
        guard let filename else { return nil }
        let both = numbersOfSeason.value(for: filename) { readSeasonNumber(filename).map { [$0.season, $0.number] } ?? [] }
        return both.count == 2 ? (both[0], both[1]) : nil
    }
    private static func readSeasonNumber(_ filename: String?) -> (season: Int, number: Int)? {
        let mark = #"[^\p{L}\p{N}\n&+,~/\[(]"#
        let join = #"(?!\.[0-9](?![0-9.]))(?:(?!\p{Pd}[0-9])"# + mark + #"{1,6}|\p{Pd}(?=.*\.[a-z0-9]{2,4}$)|"#
            + mark + #"{0,6}[\[(](?=[0-9]{1,3}(?:v[0-9])?[\])]))"#
        let number = #"(?!(?:480|576|720)(?![0-9]))(?:[0-9]{2,3}|[0-9](?!\.[0-9](?![0-9])))"#
            + #"(?:(?=v[0-9]|of[0-9])|(?![\p{L}\p{N}]|\p{Pd}[0-9]{1,3}(?![0-9pi])|\.[0-9](?![0-9.])))"#
        guard let filename, let field = filename.range(of: namedSeason + join + number, options: .regularExpression) else { return nil }
        let numbers = filename[field].split { !$0.isNumber }.compactMap { Int($0) }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }

    // The choice asks the same few questions about every file name many times. In a list of hundreds of rows that held up
    // the screen, so each reading is remembered.
    private static let episodeNames = RankingMemo<String, Bool>(capacity: 8_192)
    private static let numbersOfSeason = RankingMemo<String, [Int]>(capacity: 8_192)
    private static let runningNumbers = RankingMemo<String, Int?>(capacity: 8_192)
    private static let labels = RankingMemo<String, [Int]>(capacity: 8_192)
    private static let plainNumbers = RankingMemo<[String?], Int?>(capacity: 8_192)
    private static let endingTeams = RankingMemo<String, String?>(capacity: 8_192)

    /// "S02E03", "Season 2 Episode 3" and "2x03" say it all. Other numbers in that name mean nothing.
    private static func namesEpisode(_ filename: String) -> Bool { episodeNames.value(for: filename) { readsEpisode(filename) } }
    private static func readsEpisode(_ filename: String) -> Bool {
        filename.range(of: #"(?i)(?<![a-z0-9])(?:(?:s|season[ ._]{0,3})[0-9]{1,4}[ ._-]{0,3}(?:episode|ep?)[ ._-]{0,2}[0-9]{1,4}|[0-9]{1,2}x[0-9]{2,3})(?![a-z0-9])"#,
                       options: .regularExpression) != nil
    }

    /// The number in "[Group] Example - 02 (1080p).mkv", for a file that has no season and episode label. A number right
    /// after the season comes first, and the episode name can follow the number, as in "Example - 02 - Title".
    static func runningNumber(_ filename: String?) -> Int? {
        filename.flatMap { name in runningNumbers.value(for: name) { readRunningNumber(name) } }
    }
    private static func readRunningNumber(_ filename: String?) -> Int? {
        guard let filename, !namesEpisode(filename) else { return nil }
        if let field = seasonNumber(filename) { return field.number }
        for form in [#"[ _]\p{Pd}[ _]+[0-9]{1,4}(?=v[0-9]|$|\.(?![0-9])|[ _]*[\[(]|[ _]+(?:[0-9]{3,4}[pi]|4k))"#,
                     // "Example - 04 SUB ITA.mkv"
                     #"(?i)[ _]\p{Pd}[ _]+[0-9]{1,4}(?=[ _]+(?:(?:multi|dual|dub(?:bed)?|sub(?:bed|s)?|audio|ita|eng?|jap|jpn?|ger|deu|fre?|fra|vff|vostfr|spa|esp?|lat|por|pt|rus?|kor|hin|ara|pol|tur|italian|english|japanese|german|french|spanish|portuguese|russian|korean|hindi|arabic|polish|turkish)[ _+&.-]*)+(?:$|[\[(]|(?:mkv|mp4|avi|m4v|webm|ts)$|[0-9]{3,4}[pi]|4k))"#,
                     #"[ _]\p{Pd}[ _]+[0-9]{1,3}(?=[ _]+\p{Pd}[ _])"#] {
            if let field = filename.range(of: form, options: .regularExpression) { return Int(filename[field].filter(\.isNumber)) }
        }
        return nil
    }

    /// The one season and episode in "Example.S07E143.mkv" or "Example 7x143.mkv". A range says nothing here.
    static func label(_ filename: String?) -> (season: Int, number: Int)? {
        guard let filename else { return nil }
        let both = labels.value(for: filename) { readLabel(filename).map { [$0.season, $0.number] } ?? [] }
        return both.count == 2 ? (both[0], both[1]) : nil
    }
    private static func readLabel(_ filename: String?) -> (season: Int, number: Int)? {
        guard let filename else { return nil }
        let form = #"(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]{0,3}e[0-9]{1,4}|[0-9]{1,2}x(?!26[45])[0-9]{2,4})(?:v[0-9])?(?![a-z0-9])(?![ ._]*[\p{Pd}&+~][ ._]*e?[0-9]{1,4}(?![a-z0-9]))"#
        guard let field = filename.range(of: form, options: .regularExpression) else { return nil }
        let numbers = filename[field].split { !$0.isNumber }.compactMap { Int($0) }
        return numbers.count >= 2 ? (numbers[0], numbers[1]) : nil
    }

    /// The number of a file that counts without a season and without a dash: "Example.143.1080p.mkv", "Example E143",
    /// "Example Episode 143", "143 - Example.mkv" or "143.mkv". A year, a picture size and two numbers in a row are none.
    static func plainNumber(_ filename: String?, of show: String?) -> Int? {
        plainNumbers.value(for: [filename, show]) { readPlainNumber(filename, of: show) }
    }
    private static func readPlainNumber(_ filename: String?, of show: String?) -> Int? {
        guard let filename, filename.utf8.count <= 1024, !namesEpisode(filename), runningNumber(filename) == nil,
              looseNumber(filename) == nil else { return nil }
        let marked = #"(?i)(?<![a-z0-9])(?:e|ep|episode|episodio|épisode|folge)[ ._#]{0,3}[0-9]{1,4}(?:v[0-9])?(?![a-z0-9]|\.[0-9](?![0-9])|[ ._]*[\p{Pd}&+~][ ._]*e?[0-9])"#
        if let field = filename.range(of: marked, options: .regularExpression) {
            return Int(filename[field].drop { !$0.isNumber }.prefix { $0.isNumber })
        }
        let words = nameWords(filename), title = show.map(nameWords) ?? []
        func number(at place: Int) -> Int? {
            // "Example 2019 03" names its year first.
            let year = words.indices.contains(place) && Int(words[place]).map { (1900...2099).contains($0) } == true
            let index = place + (year ? 1 : 0)
            guard words.indices.contains(index), let found = count(words[index]) else { return nil }
            // "Example 720" is a picture size unless the name states another one.
            let sizes = [480, 576, 720, 1080, 2160]
            if let next = words.dropFirst(index + 1).first.flatMap(count), !sizes.contains(next) { return nil }
            return !sizes.contains(found) || words.contains(where: isHeight) ? found : nil
        }
        if !title.isEmpty, words.starts(with: title) { return number(at: title.count) }
        return words.count == 1 || !title.isEmpty && words.dropFirst().starts(with: title) ? number(at: 0) : nil
    }

    /// The two numbers at the one place where the names of two files part, as in "Exmple.143.Title" and "Exmple.144.Other".
    /// It works for a spelling of the show that the catalogue does not have.
    static func changedNumber(from watched: String?, to filename: String?) -> (from: Int, to: Int)? {
        guard let watched, let filename, !namesEpisode(watched), !namesEpisode(filename) else { return nil }
        func title(_ name: String) -> [String] { Array(nameWords(name).prefix { !isTechnical($0) }) }
        let old = title(watched), new = title(filename)
        guard let place = zip(old, new).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset, place > 0,
              let from = count(old[place]), let to = count(new[place]),
              // A date such as "2024 12 05" counts days, not episodes.
              ![old, new].contains(where: { words in
                  [place - 1, place + 1].contains { words.indices.contains($0) && words[$0].allSatisfy(\.isNumber) }
              }) else { return nil }
        return (from, to)
    }

    /// The name holds the whole title of the show and right after it a number, as in "Example.143.1080p.mkv". That proves
    /// the show as well as "Example.S07E01" does.
    static func isNumbered(_ filename: String?, after show: String) -> Bool {
        guard let filename, !namesEpisode(filename) else { return false }
        let words = nameWords(filename), title = nameWords(show)
        guard !title.isEmpty, words.starts(with: title), let next = words.dropFirst(title.count).first else { return false }
        return count(next) != nil || next.range(of: "^(?:e|ep|episode)[0-9]{0,4}$", options: .regularExpression) != nil
    }

    /// The watched copy followed the catalogue. A file marked only "E07" or "- 07" cannot
    /// stand in for episode six just because the title, encode and team all fit.
    static func agreesWithCatalogue(_ name: String?, following previous: String?, show: String,
                                    season: Int, episode: Int, opensSeason: Bool = false) -> Bool {
        guard let name, !namesEpisode(name) else { return true } // The chooser checks explicit labels.
        func read(_ file: String?) -> Int? { runningNumber(file) ?? looseNumber(file)?.number ?? plainNumber(file, of: show) }
        guard let number = read(name) else { return true } // Dates and named parts have their own checks.
        // A catalogue can list a second season as a show of its own. Then the running file carries the same "S2".
        if let mark = seasonMark(name), mark != season, seasonMark(previous) != mark { return false }
        let words = nameWords(name), title = nameWords(show), old = previous.map(nameWords) ?? []
        let place = zip(old, words).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset
        let lead = wordsBeforeNumber(name)
        // After "Example - 01" the two in "Example 2 - 02" belongs to the sequel.
        if let place, let lead, place < lead, count(words[place]) != nil, seasonMark(name) == nil, looseNumber(name) == nil {
            return false
        }
        // A count can run on past the end of a season: "Example - 12", then "Example - 13" for S02E01.
        if opensSeason, episode == 1, let last = read(previous), last > 1, number == last + 1 { return true }
        guard number == episode || (number == season * 100 + episode && plainNumber(name, of: show) != nil) else { return false }
        // Spelled like the running file up to the episode: "Example 2 - 06" goes on after "Example 2 - 05".
        if let place, count(old[place]) != nil, count(words[place]) == number { return true }
        guard !title.isEmpty, words.starts(with: title), let next = words.dropFirst(title.count).first else { return true }
        // "Example 2 - 06" and "Example OVA - 06" belong to different runs of Example.
        if ["ova", "ona", "oad", "special", "specials", "movie"].contains(next), season != 0 { return false }
        if let leading = count(next) {
            return leading == number && words.dropFirst(title.count + 1).first.flatMap(count) == nil && (lead ?? 0) <= title.count
        }
        return true
    }

    /// How many words stand in front of the episode in "Example 2 - 06", "Example 2 E06" and "Example 2 Episode 06".
    private static func wordsBeforeNumber(_ name: String) -> Int? {
        for form in [#"[ _]\p{Pd}[ _]+[0-9]{1,4}(?![0-9])"#,
                     #"(?i)(?<![a-z0-9])(?:e|ep|episode|episodio|épisode|folge)[ ._#]{0,3}[0-9]{1,4}(?![0-9])"#] {
            if let field = name.range(of: form, options: .regularExpression) { return nameWords(String(name[..<field.lowerBound])).count }
        }
        return nil
    }

    /// A plain number is useful only after proving the title, or the same spelling as the mounted file.
    /// Leave the exact episode, folder and numbering checks to EpisodeCount.
    static func numberedMember(_ name: String?, following previous: String?, show: String) -> Bool {
        guard let name, let previous, !namesEpisode(name) else { return false }
        let words = nameWords(name), title = nameWords(show)
        guard !words.isEmpty, !title.isEmpty else { return false }
        if let first = words.first, count(first) != nil {
            if words.count == 1 {
                let old = nameWords(previous)
                return old.count == 1 && old.first.flatMap(count) != nil
            }
            if words.dropFirst().starts(with: title) { return true }
        }
        if words.starts(with: title), let next = words.dropFirst(title.count).first {
            if let given = Int(next), (1900...2099).contains(given), let year = seriesYear(previous), year != given { return false }
            if isNumbered(name, after: show) || runningNumber(name) != nil || plainNumber(name, of: show) != nil { return true }
        }
        return changedNumber(from: previous, to: name) != nil
    }

    /// The words in front of the number in "[Group] Example - 02 (1080p).mkv".
    static func numberedLead(_ filename: String?) -> Set<String>? {
        guard let filename, runningNumber(filename) != nil, seasonMark(filename) == nil,
              let dash = filename.range(of: #"[ _]\p{Pd}[ _]+[0-9]{1,4}(?![0-9])"#, options: .regularExpression) else { return nil }
        return Set(nameWords(String(filename[..<dash.lowerBound]))).subtracting(["the", "a", "an", "and", "of"])
    }

    /// The words of a file name without its ending and without a team in front of it.
    private static func nameWords(_ name: String) -> [String] {
        let bare = name.replacingOccurrences(of: #"(?i)\.(?:mkv|mp4|m4v|avi|mov|webm|ts|m2ts|wmv)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^\s*(?:[\[【(][^\])】\n]{1,40}[\])】][ ._-]*)+(?=.)"#, with: "", options: .regularExpression)
        return SourceTitleMatch.normalized(bare).split(separator: " ").map(String.init)
    }

    private static func count(_ word: String) -> Int? {
        guard word.range(of: "^[0-9]{1,4}(?:v[0-9])?$", options: .regularExpression) != nil,
              let number = Int(word.prefix { $0.isNumber }), !(1900...2099).contains(number) else { return nil }
        return number
    }

    /// The team behind depth and sound, as in "AV1.10bit.Opus.2.0-Team". It only ever proves the watched team. That another
    /// name has none, or a different one, refuses nothing.
    static func endingTeam(_ name: String) -> String? { endingTeams.value(for: name) { readEndingTeam(name) } }
    private static func readEndingTeam(_ name: String) -> String? {
        let sound = #"(?:aac|e?ac-?3|ddp?a?|dts(?:-?(?:hd|x))?|truehd|flac|opus|atmos|ma)(?:[ ._]?[1-9][ ._][0-2])?"#
        let form = #"(?i)(?<![a-z0-9])(?:[xh][ ._]?26[45]|hevc|avc|av1)(?:[ ._](?:(?:8|10|12)[ ._-]?bit|\#(sound)|[1-9][ ._][0-2])){0,5}-[a-z][a-z0-9]{2,23}(?=\.(?:mkv|mp4|m4v|webm|mov)$)"#
        return name.range(of: form, options: .regularExpression).flatMap { name[$0].split(separator: "-").last?.lowercased() }
    }

    /// What stands in a file name from its first technical word on, or nil when it has none.
    static func technicalEnding(_ name: String) -> String? {
        let words = nameWords(name).drop { !isTechnical($0) }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func isTechnical(_ word: String) -> Bool {
        isHeight(word) || word.range(of: "^(?:web|webdl|webrip|bluray|bdrip|brrip|hdtv|dvdrip|[xh]26[45]|hevc|av1|aac|opus|flac|e?ac3|ddp?[0-9]*)$",
                                     options: .regularExpression) != nil
    }

    private static func isHeight(_ word: String) -> Bool {
        word.range(of: "^(?:[0-9]{3,4}[pi]|4k|uhd)$", options: .regularExpression) != nil
    }

    /// The season in "Example S2 - 02" or "Example 2nd Season 02".
    static func seasonMark(_ filename: String?) -> Int? {
        guard runningNumber(filename) != nil, let filename else { return nil }
        if let field = seasonNumber(filename) { return field.season }
        return filename.range(of: namedSeason + #"(?=[ ._]+\p{Pd})"#, options: .regularExpression)
            .flatMap { Int(filename[$0].filter(\.isNumber)) }
    }

    /// The text before the number and the number in "Example Season 2 Part 2 - 02" or "Example S2 Chapter 02".
    static func looseNumber(_ filename: String?) -> (lead: Substring, number: Int)? {
        guard let filename, !namesEpisode(filename), seasonNumber(filename) == nil, let field = filename.range(
            of: namedSeason + #"[^\n]{1,40}?(?:[ _]\p{Pd}[ _]+|chapter[ ._]+)[0-9]{1,3}(?![\p{L}\p{N}]|\.[0-9](?![0-9.]))"#,
            options: .regularExpression) else { return nil }
        let digits = filename[field].reversed().prefix { $0.isNumber }.count
        let start = filename.index(field.upperBound, offsetBy: -digits)
        return Int(filename[start..<field.upperBound]).map { (filename[..<start], $0) }
    }

    private static let headedSeason = #"(?<![\p{L}\p{N}])(?:s[0-9]{1,2}|seasons?[ ._-]?[0-9]{1,2}|[0-9]{1,2}(?:st|nd|rd|th)[ ._-]season)(?![\p{L}\p{N}])"#

    /// The one season that the text above a file names when its own name has none, as in the folder "Example Season 2".
    /// Zero stands for an OVA. A list or a range of seasons says nothing about the file.
    static func headingSeason(name: String?, description: String?, filename: String?) -> Int? {
        guard let filename, runningNumber(filename) != nil, seasonMark(filename) == nil else { return nil }
        let text = [name, description].compactMap { $0 }.joined(separator: "\n").replacingOccurrences(of: filename, with: "")
        guard text.utf8.count <= 4096 else { return nil }
        var seasons = Set<Int>(), rest = text[...]
        while let field = rest.range(of: "(?i)" + headedSeason, options: .regularExpression) {
            let after = rest[field.upperBound...]
            // A year or the count of episodes behind the season is no second season.
            if after.range(of: #"(?i)^[ ]?[\p{Pd}+&,~/][ ]?(?!(?:19|20)[0-9]{2}(?![0-9])|[0-9]{1,4}[ ._-]*ep(?:isode)?s?(?![a-z]))[0-9]"#,
                           options: .regularExpression) != nil { return nil }
            if let season = Int(rest[field].filter(\.isNumber)) { seasons.insert(season) }
            rest = after
        }
        guard seasons.isEmpty else { return seasons.count == 1 ? seasons.first : nil }
        return text.range(of: #"(?i)(?<![\p{L}\p{N}])(?:ova|oad)s?(?![\p{L}\p{N}])"#, options: .regularExpression) == nil ? nil : 0
    }

    /// A season whose line names something that can start at 01 again: "Season 2 Part 2", "Season 2 (13-24)" or "Season 2 OVA".
    /// "Part 1, Part 2" holds the start of the season as well, and an extra that is only added, as in "Season 2 + 2 OVAs", does no harm.
    /// `folder` finds the same words as a folder of their own inside a pack, `file` finds them right behind the number of a file.
    private static let restarts: (season: String, folder: String, file: String) = {
        func word(after: String = "", _ forms: String...) -> String {
            #"(?<![\p{L}\p{N}])"# + after + "(?:" + forms.joined(separator: "|") + #")(?![\p{L}\p{N}])"#
        }
        let count = "(?:(?:[0-9]{1,2}|all|bd|the)[ ._])?"
        let notAdded = #"(?<![+&＋][ ._]{0,2}"# + count + #")(?<!(?<!\p{L})(?:and|with|plus|w/|incl\.?|inc\.?|including|et|con|und)[ ._]{0,2}"# + count + ")"
        let ends = #"(?:0?[2-9]|1[0-9]|i{2,3}|ii|iv|v|Ⅱ|Ⅲ|two|three|four|five)"#
        let part = "(?:part(?:e|ie)?|teil|част[ьи]|pt|cour)s?[ ._-]*", volume = "vol(?:ume)?s?[ ._-]*", first = "(?:0?1|i|one)"
        let half = "(?:[2-9](?:nd|rd|th)|second|third|final|latter)[ ._-]+(?:part|cour|half)", short = #"(?<!dci[ -])p[ ._-]?0?[2-4]"#
        let episode = #"(?:e(?:p(?:isode)?s?)?[ ._]{0,2})?"#
        let range = #"(?<![0-9]\p{Pd})第?"# + episode + #"[ ._#]{0,3}0*(?:[2-9]|[1-9][0-9]{1,2})[ ]?(?:[\p{Pd}~～]|to)[ ]?#?"# + episode
            + #"[0-9]{2,3}(?!\p{Pd}[0-9])(?![ ]?(?:bits?|fps|min|[mg]b|[mg]bps|k?hz))(?:end|fin|\p{Han}+)?"#
        let extras = "(?:ova|oad|oav|ова|special|спешл|sp|ncop|nced|extra|bonus|movie|recap|short|omake|mini[ ._-]anime|picture[ ._-]drama|特典|特別編)(?:s|ы)?[0-9]*"
        let line = "^(?>.*?" + headedSeason + ")"
        return ("(?im)" + line + "(?:(?!.*" + word(part + first) + ").*?" + word(after: notAdded, part + ends, short, half, range, #"第?[2-9]クール"#)
                    + "|(?!.*" + word(volume + first) + ").*?" + word(after: notAdded, volume + ends)
                    + "|.*?" + word(after: notAdded + "(?<!,[ ._]?)", extras) + "|.*?" + #"[\[(【]0?[2-9]\p{Pd}0?[2-9][\])】]"# + ")|"
                    + word("ovas?", "oads?", "specials", part + ends, half, range) + #"[ ._()\[\]\p{Pd}]{1,4}"# + headedSeason,
                #"(?im)(?:^|(?<!w)[/➤>|])[^\p{L}\p{N}\n/]{0,4}(?:"# + part + ends + "|" + short + "|" + half + "|" + range + "|" + extras + #")[^\p{L}\p{N}\n/]{0,4}(?:/|$)"#,
                #"(?i)[ _]\p{Pd}[ _]+[0-9]{1,3}[ _]*[\[(](?:"# + part + ends + "|" + half + "|" + extras + #")[\])]"#)
    }()

    /// Whether the text above a file names this season from its start and no other. "Seasons 2 and 3" does not say whose file 01 is.
    static func isFiled(_ row: CoreStream, underSeason season: Int) -> Bool {
        let filename = row.behaviorHints?.filename
        guard headingSeason(name: row.name, description: row.description, filename: filename) == season else { return false }
        let text = [row.name, row.description].compactMap { $0 }.joined(separator: "\n").replacingOccurrences(of: filename ?? "", with: "")
        if season != 0 {
            // The name of the file can say the same: "Season 2 Part 2 - 01" or "Example - 01 [OVA]".
            let own = [looseNumber(filename).map { String($0.lead) }, filename].compactMap { $0 }
            guard !StreamRanking.matches(text, restarts.season), !StreamRanking.matches(text, restarts.folder),
                  !own.contains(where: { StreamRanking.matches($0, $0 == filename ? restarts.file : restarts.season) }) else { return false }
        }
        return (1...40).allSatisfy { $0 == season || !DebridFile.permitsSeason($0, in: text) }
    }

    /// "Example - 02" counts within a season or over all of them, so it has to follow the number of the watched file.
    /// A season in the name, as in "Example S2 - 02", counts too, also when files and catalogue number them differently.
    /// "Example.S01E143" for the first episode of season 7 is such a file: S01E144 is the one after it.
    struct EpisodeCount: Sendable {
        private let episode: AppleCWSeriesEpisode?
        private let show: String?
        private let watchedName: String?
        /// The number of the watched file when it counts over all seasons or without naming one.
        private let count: Int?
        private let watchedLoose: (lead: Substring, number: Int)?
        private let step: Int
        /// The watched file wrote season 1, episode 12 as "112".
        private let watchedShort: Bool
        private let sameSeason: Bool
        private let changesSeason: Bool
        /// The season of the folder in which the watched file stood.
        private let watchedFolder: Int?
        /// What the watched file's own label makes of the wanted episode when it is not the catalogue's label.
        private let ownLabel: AppleCWSeriesEpisode?

        init(episode: AppleCWSeriesEpisode?, saved: LastStreamStore.Entry?, watchedName: String?, resumes: Bool, show: String? = nil) {
            self.episode = episode
            self.show = show
            self.watchedName = watchedName
            let label = CWInstalledSource.label(watchedName), from = (saved?.season, saved?.episode)
            let differs = label.map { $0.season != from.0 || $0.number != from.1 } ?? false && from.0 != nil && from.1 != nil
            // "S07E143" and "S01E143" hold the count over all seasons. "S08E20" only divides the seasons differently.
            let counts = differs ? label.flatMap { label in
                (label.season == 1 || label.season == from.0) && label.number >= (from.1 ?? 0) + 10 ? label.number : nil
            } : nil
            // "Example.112" for season 1, episode 12 is that label in short. It counts nothing over all seasons.
            let short = from.0.flatMap { season in from.1.map { season * 100 + $0 } }
            let read = CWInstalledSource.plainNumber(watchedName, of: show)
            watchedShort = read != nil && read == short
            let plain = watchedShort ? nil : read
            count = CWInstalledSource.runningNumber(watchedName) ?? plain ?? counts
            watchedLoose = CWInstalledSource.looseNumber(watchedName)
            sameSeason = saved?.season == episode?.season
            changesSeason = saved?.season.map { $0 != episode?.season } ?? false
            let step = resumes ? 0 : sameSeason ? saved?.episode.flatMap { last in episode.map { $0.episode - last } } ?? 1 : 1
            self.step = step
            watchedFolder = CWInstalledSource.headingSeason(name: saved?.sourceRow?.name,
                                                            description: saved?.sourceRow?.description, filename: watchedName)
            ownLabel = differs ? label.flatMap { label in
                episode.map { .init(id: $0.id, season: label.season, episode: label.number + step) }
            } : nil
        }

        /// By which season and number this row may be read. None means that its name says another episode.
        func labels(of row: CoreStream) -> [AppleCWSeriesEpisode] {
            guard let episode else { return [] }
            let name = row.behaviorHints?.filename
            guard let label = CWInstalledSource.label(name) else {
                // "Ep 144" only fits the number it names.
                guard let number = number(in: name), number != episode.episode, number == count.map({ $0 + step }) else { return [episode] }
                return [episode, .init(id: episode.id, season: episode.season, episode: number)]
            }
            let own = AppleCWSeriesEpisode(id: episode.id, season: label.season, episode: label.number)
            if own == episode { return [episode] }
            return own == ownLabel || isCounted(own) ? [own] : []
        }

        /// The season and number under which the whole row, its address and its text fit. Every check after the choice
        /// has to use these, because the catalogue's own number would refuse the right file once more.
        func reading(of row: CoreStream) -> AppleCWSeriesEpisode? {
            labels(of: row).first { AppleCWCard.acceptsMedia(row, episode: $0, catalogue: episode) }
        }

        /// The row fits the film or the episode that is wanted.
        func accepts(_ row: CoreStream) -> Bool {
            episode == nil ? AppleCWCard.acceptsMedia(row, episode: nil) : reading(of: row) != nil
        }

        /// A release counting through multiple seasons must actually name its next number.
        func followsCount(_ row: CoreStream) -> Bool {
            if isOwnLabel(row) { return true }
            guard let count else { return false }
            return number(in: row.behaviorHints?.filename) == count + step
        }

        /// The row carries the watched file's way of numbering and not the catalogue's.
        func isOwnLabel(_ row: CoreStream) -> Bool {
            labels(of: row).first.map { $0 != episode } ?? false
        }

        /// The watched file numbers this show in its own way, and this row has the catalogue's number.
        func breaksOwnLabel(_ row: CoreStream) -> Bool {
            ownLabel != nil && ownLabel != episode && CWInstalledSource.label(row.behaviorHints?.filename) != nil && !isOwnLabel(row)
        }

        /// "S01E144" or "S07E144" after the watched 143.
        private func isCounted(_ label: AppleCWSeriesEpisode) -> Bool {
            guard let count, let episode, label.episode == count + step, label.episode >= episode.episode + 10 else { return false }
            return label.season == 1 || label.season == episode.season
        }

        /// The number of a file without a season label.
        private func number(in name: String?) -> Int? {
            CWInstalledSource.runningNumber(name) ?? CWInstalledSource.plainNumber(name, of: show)
        }

        func continues(_ row: CoreStream, offersOwnNumber: () -> Bool, startsSeason: (CoreStream, Int) -> Bool) -> Bool {
            let name = row.behaviorHints?.filename
            guard let episode else { return true }
            if let watchedLoose, let loose = CWInstalledSource.looseNumber(name), loose.lead == watchedLoose.lead {
                return loose.number == watchedLoose.number + step
            }
            guard let number = CWInstalledSource.runningNumber(name) else {
                if let number = CWInstalledSource.plainNumber(name, of: show) {
                    // "Example.102" is also how some files write season 1, episode 2.
                    if number == episode.episode || number == episode.season * 100 + episode.episode { return true }
                    return count.map { number == $0 + step } ?? (episode.season != 1 && !(watchedShort && number >= 100))
                }
                guard count == nil, let changed = CWInstalledSource.changedNumber(from: watchedName, to: name) else { return true }
                return changed.to == changed.from + step || changed.to == episode.episode
                    || changed.to == episode.season * 100 + episode.episode
            }
            let mark = CWInstalledSource.seasonMark(name)
            if let mark, mark != episode.season, !sameSeason || mark != CWInstalledSource.seasonMark(watchedName) { return false }
            if mark == episode.season, number == episode.episode { return true }
            if changesSeason, mark == nil, number == episode.episode, startsSeason(row, episode.season) { return true }
            guard let count else {
                guard episode.season != 1, mark == episode.season else { return episode.season != 1 || number == episode.episode }
                // In the right season another number can only count over all seasons, and the episode's own number wins.
                return number >= episode.episode + 10 && !offersOwnNumber()
            }
            return number == count + step
        }

        /// A folder of another season above a file that names none, unless the watched file stood in the same one.
        func isInOtherSeason(_ row: CoreStream) -> Bool {
            guard let season = CWInstalledSource.headingSeason(name: row.name, description: row.description,
                                                               filename: row.behaviorHints?.filename) else { return false }
            return season != episode?.season && season != watchedFolder
        }

        /// "Season 2 Part 2 - 03" and "Example - 03" can be another episode. Without the watched file's number to count on
        /// from, they come after every file that is sure. A number ten or more ahead counts over all seasons.
        func isUnclear(_ row: CoreStream) -> Bool {
            let name = row.behaviorHints?.filename, loose = CWInstalledSource.looseNumber(name)
            guard let episode = episode?.episode, let number = loose?.number ?? CWInstalledSource.runningNumber(name),
                  number != episode else { return false }
            if let loose { return loose.lead != watchedLoose?.lead }
            return count == nil && number < episode + 10
        }

        /// "Example - 02" for a later season, without a season in its name.
        private func hasNoSeason(_ row: CoreStream) -> Bool {
            let name = row.behaviorHints?.filename
            guard let season = episode?.season, season > 1, CWInstalledSource.runningNumber(name) != nil else { return false }
            return CWInstalledSource.seasonMark(name) == nil
        }

        /// The watched file named its season, as in "Example S2 - 01", and this one does not.
        func dropsSeason(_ row: CoreStream) -> Bool {
            hasNoSeason(row) && CWInstalledSource.seasonMark(watchedName) != nil
        }

        /// "Example.13.mkv" after "Example.S02E01.mkv": nothing says which episode that number means.
        func isLoosePlain(_ row: CoreStream) -> Bool {
            guard count == nil, let episode, episode.season != 1,
                  let number = CWInstalledSource.plainNumber(row.behaviorHints?.filename, of: show) else { return false }
            return number != episode.season * 100 + episode.episode
        }

        /// Nothing says to which season the number belongs.
        func leavesSeasonOpen(_ row: CoreStream) -> Bool { count == nil && hasNoSeason(row) }

        /// Another number than the episode's own, and no watched file to count on from, or one that leads to another number.
        func isGuess(_ row: CoreStream) -> Bool {
            guard let episode = episode?.episode, let number = number(in: row.behaviorHints?.filename) else { return false }
            guard let count else { return number != episode }
            return number != count + step && CWInstalledSource.runningNumber(row.behaviorHints?.filename) == nil
        }
    }

    /// Rows without a file name are one episode from several servers, in several pictures or languages. The row that
    /// reads most like the watched one, line by line and then word by word, goes first, then any at its height, then the
    /// next height above it. Rows that are equally close keep the add-on's order.
    static func likeWatched(_ rows: [CoreStream], name: String?, description: String?, height: Int?) -> [CoreStream] {
        func lines(_ texts: [String?]) -> Set<String> {
            Set(texts.compactMap { $0 }.flatMap { $0.split(whereSeparator: \.isNewline) }.map {
                $0.lowercased().replacingOccurrences(of: changesPerEpisode, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty })
        }
        let level = rows.filter { StreamRanking.watchedPictureHeight($0) == height }
        guard !level.isEmpty else {
            let nearest = rows.compactMap { StreamRanking.watchedPictureHeight($0) }.min()
            return nearest.map { nearest in rows.filter { StreamRanking.watchedPictureHeight($0) == nearest } } ?? rows
        }
        func words(_ lines: Set<String>) -> Set<Substring> {
            Set(lines.flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) })
        }
        func closeness<Part>(_ own: Set<Part>, to watched: Set<Part>) -> [Int] {
            let same = own.intersection(watched).count
            return same == 0 ? [0, 0] : [same, same - own.count]
        }
        let watched = lines([name, description])
        let close = level.map { row in
            let own = lines([row.name, row.description])
            return closeness(own, to: watched) + closeness(words(own), to: words(watched))
        }
        guard let best = close.max(by: { $0.lexicographicallyPrecedes($1) }) else { return level }
        return zip(level, close).filter { $0.1 == best }.map(\.0)
    }

    /// The link that was watched, for an add-on that gives no file names.
    struct WatchedLink { let name: String?, description: String?, url: URL?, episode: Int?, title: String?, show: String? }

    /// Some add-ons answer with the whole season, the last list or extras. A row that says "Episode 5" or "Teaser", an
    /// address that counts along with the episodes and stands at another one, or the address of the watched file is not
    /// the wanted episode. A count of the add-on's own goes on from the watched row.
    static func namesAnotherEpisode(_ row: CoreStream, than target: (season: Int, episode: Int), after watched: WatchedLink) -> Bool {
        func label(_ texts: [String?]) -> Int? {
            texts.compactMap { $0 }.lazy.compactMap { text in
                text.range(of: plainEpisode, options: .regularExpression).flatMap { Int(text[$0].filter(\.isNumber)) }
            }.first
        }
        func counts(_ own: Int?, from before: Int?) -> Bool {
            guard let own, own != target.episode else { return true }
            guard let before, let from = watched.episode, before != from else { return false }
            return own - before == target.episode - from
        }
        guard counts(label([row.name, row.description]), from: label([watched.name, watched.description])) else { return true }
        func namesClip(_ texts: [String?]) -> Bool {
            texts.contains { $0?.range(of: clipWords + #"|(?i)(?<![a-z0-9])(?:sample|clip)(?![a-z0-9])"#, options: .regularExpression) != nil }
        }
        if namesClip([row.name, row.description]), !namesClip([watched.name, watched.description, watched.title]) { return true }
        guard let last = watched.url, let next = row.url.flatMap(URL.init(string:)) else { return false }
        if last.host == next.host, last.path == next.path, !next.pathExtension.isEmpty { return true }
        func spelled(_ url: URL) -> Int? {
            url.path.range(of: addressEpisode, options: .regularExpression).flatMap { Int(url.path[$0].reversed().prefix(while: \.isNumber).reversed().map(String.init).joined()) }
        }
        guard counts(spelled(next), from: spelled(last)) else { return true }
        if let file = fileField(next) {
            let before = fileField(last)
            guard counts(Self.label(file)?.number, from: Self.label(before)?.number) else { return true }
            if let show = watched.show.map(SourceTitleMatch.normalized), !show.isEmpty,
               let own = StreamRanking.numberedTitle(file), own != before.flatMap(StreamRanking.numberedTitle) {
                let names = [own, show].map { $0.hasPrefix("the ") ? String($0.dropFirst(4)) : $0 }
                // "Show US" and "Show 2019" go on from the plain name.
                if !names[0].hasPrefix(names[1]), !names[1].hasPrefix(names[0]) { return true }
            }
        }
        let changed = zip(last.pathComponents, next.pathComponents).filter { $0 != $1 }.map { [$0, $1].map { Int($0.split(separator: ".").first ?? "") } }
        guard let from = watched.episode, last.pathComponents.count == next.pathComponents.count,
              changed.allSatisfy({ !$0.contains(nil) }) else { return false }
        return changed.contains { $0[0] == from && $0[1] != target.episode && $0[1] != target.season }
    }

    /// "get?file=Show.S01E03.mkv" spells out the file that a row without a name hands over.
    private static func fileField(_ url: URL) -> String? {
        (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).lazy
            .compactMap { $0.value?.split(separator: "/").last.map(String.init) }
            .first { label($0) != nil && DebridFile(id: 0, name: $0, shortName: "", size: 0, mimetype: nil).isVideo }
    }

    /// A group that is not the watched one may say what its row leaves out: a lower picture or another language.
    static func groupNamesOther(_ row: CoreStream, than watched: String?, heard: String?, floor: Int) -> Bool {
        guard let own = row.behaviorHints?.bingeGroup, own != watched else { return false }
        if let height = StreamRanking.watchedPictureHeight(own), height < floor { return true }
        guard let language = StreamRanking.singleEpisodeAudio(in: [own]),
              let wanted = heard.flatMap({ TrackLanguage($0)?.base }) ?? StreamRanking.singleEpisodeAudio(in: [watched]) else { return false }
        return language != wanted
    }

    private static let plainEpisode = #"(?i)(?<![\p{L}\p{N}])(?:[eé]p[ií]s[oó]d(?:e|io)|folge|odcinek|b[oö]l[uü]m|cap[ií]tulo|aflevering|avsnitt|afsnit|эпизод|серия|ep|e)[ ._#-]{0,3}[0-9]{1,4}(?![\p{L}\p{N}])"#

    /// "season/1/episode/7" or "s01/e07". A bare "e7" may be part of a key.
    private static let addressEpisode = #"(?i)/(?:(?:season|s)[/_-]?[0-9]{1,2}[/_-](?:episode|ep|e)|episode|ep)[/_-]?[0-9]{1,4}(?![\p{L}\p{N}])"#

    /// The episode number and the size differ from one episode to the next, although the line is the same.
    private static let changesPerEpisode = #"(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]*e[0-9]{1,4}|[0-9]{1,3}x[0-9]{1,4}|(?:ep?|episode)[ ._-]*[0-9]{1,4}|[0-9]+(?:[.,][0-9]+)?[ ]?[kmgt]i?b)(?![a-z0-9])"#

    /// The year that belongs to the name of the show, in front of the episode number.
    static func seriesYear(_ filename: String?) -> Int? {
        filename.flatMap { SourceTitleMatch.year(from: StreamRanking.numberedTitle($0)) }
    }

    /// A catalogue often names a series differently from its files, for example in another language.
    static func spellsSeries(_ row: CoreStream, as saved: LastStreamStore.Entry?, installation: String) -> Bool {
        if let played = saved?.playedRelease?.series {
            return CWPlayedRelease(stream: row, installation: installation)?.series == played
        }
        // An older record only kept the text of the last source, its file name behind the other fields.
        // The name must start there too: "Woods" is not "The Dark Woods".
        guard let text = saved?.qualityText, let name = row.behaviorHints?.filename,
              let words = CWPlayedRelease.seriesWords(in: name) else { return false }
        let dotted = !name.contains(where: \.isWhitespace)
        let title = words.map(NSRegularExpression.escapedPattern).joined(separator: #"[^\p{L}\p{N}\n]+"#)
        return text.range(of: (dotted ? #"(?<!\S)"# : "(?m)^") + #"[^\p{L}\p{N}\s]*"# + title
            + #"[^\p{L}\p{N}\n]+s[0-9]{1,4}[ ._-]{0,3}e[0-9]{1,4}(?![0-9])"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    @MainActor
    func select(in group: CoreStreamSourceGroup, card: AppleCWCard, target: AppleCWCard.Target,
                saved: LastStreamStore.Entry?, watched: WatchedRelease?, prepared: PreparedEpisodePick?,
                pin: ResolvedPin?, cached: Set<String>, title: SourceTitleMatch.Target, threshold: Int,
                floor: Int, continuing: Continuity? = nil, edition: Continuity? = nil,
                report: ((String) -> Void)? = nil) -> CoreStream? {
        guard card.id == titleID, card.type == type, target.id == provider.videoID, group.id == transport,
              group.addon == provider.source.name,
              PlaybackInstallation.token(for: group.id, profile: profile) == installation else { return nil }
        let watchedName = target.seconds == nil ? saved?.sourceRow?.filename : nil
        let count = EpisodeCount(episode: target.episode, saved: saved, watchedName: saved?.sourceRow?.filename,
                                 resumes: target.seconds != nil, show: title.title)
        let watchedYear = Self.seriesYear(watchedName)
        // Worked out once. A search of the whole answer for every row stops the screen when the list is long.
        lazy var offersOwnNumber = group.streams.contains {
            let name = $0.behaviorHints?.filename
            return Self.seasonMark(name) == target.episode?.season && Self.runningNumber(name) == target.episode?.episode
        }
        // "Example - 01" in the folder "Example Season 2" starts the new season after "Example - 12". "Season 2 Part 2 - 01" does not.
        // Worked out once for each row too, because the choice asks for the same rows many times.
        var firstOfSeason: [[String?]: Bool] = [:]
        func startsSeason(_ row: CoreStream, _ season: Int) -> Bool {
            let name = row.behaviorHints?.filename, text = [row.name, row.description, name]
            if let known = firstOfSeason[text] { return known }
            let answer = Self.isFiled(row, underSeason: season)
            firstOfSeason[text] = answer
            return answer
        }
        func continuesCount(_ row: CoreStream) -> Bool {
            count.continues(row, offersOwnNumber: { offersOwnNumber }, startsSeason: startsSeason)
        }
        func keepsYear(_ row: CoreStream) -> Bool {
            guard let watchedYear, let own = Self.seriesYear(row.behaviorHints?.filename) else { return true }
            return own == watchedYear
        }
        func eligible(_ row: CoreStream, remembered: Bool, named: Bool = true) -> Bool {
            guard let release = CWPlayedRelease(stream: row, installation: installation), count.accepts(row),
                  AppleCWCard.meetsHistoryFloor(row, floor: floor, remembered: remembered),
                  pin.map({ SourcePinStore.matches(row, addon: group.addon, groupID: group.id, pin: $0) }) != false,
                  SourceTitleMatch.passes(texts: [row.behaviorHints?.filename, row.description, row.name],
                                          target: title, threshold: threshold) else { return false }
            if target.seconds == nil {
                if let saved, let watched = saved.sourceRow, watched.filename == nil, row.behaviorHints?.filename == nil,
                   let wanted = target.episode {
                    let step = continuing ?? edition
                    if Self.groupNamesOther(row, than: saved.bingeGroup, heard: step?.language, floor: floor)
                        || Self.namesAnotherEpisode(row, than: (wanted.season, wanted.episode), after: .init(
                            name: watched.name, description: watched.description, url: URL(string: saved.url),
                            episode: saved.episode, title: step?.titles.dropFirst().first, show: title.title)) { return false }
                }
                guard saved?.playedRelease?.repeatsFile(release) != true, continuesCount(row), keepsYear(row),
                      !named || Self.isNumbered(row.behaviorHints?.filename, after: title.title)
                          || StreamRanking.perFileSeries(row, title: title.title, required: false, watchedYear: watchedYear) else { return false }
            }
            return true
        }
        if let exact = saved?.resumeMatch(for: card, target: target, in: [group], profile: profile, pin: pin, cached: cached) {
            return eligible(exact.stream, remembered: true) ? exact.stream : nil
        }
        // A bonus clip or a sample is not the episode. Sizes say so only next to the watched one, and only against files
        // of the same picture and source. A long pilot or a pack size must not turn the next episode into a clip.
        let size = saved?.sourceRow?.videoSize ?? 0
        func kind(_ row: CoreStream) -> String {
            let file = StreamRanking.episodeFile(row)
            return "\(file.height ?? 0)|\(file.grade?.rawValue ?? "")"
        }
        let largest = size > 0 ? Dictionary(group.streams.map { (kind($0), $0.behaviorHints?.videoSize ?? 0) }, uniquingKeysWith: max) : [:]
        // An episode can be called "The Trailer" or "Behind the Scenes". Its own name in the catalogue says so, and for the
        // shorter words a size near the watched one does too. Without that size the word alone counts.
        let titles = (continuing ?? edition)?.titles ?? [], episodeTitle = titles.dropFirst().first
        let namedLikeClip = titles.contains { $0.range(of: Self.clipWords, options: .regularExpression) != nil }
        func isClip(_ row: CoreStream) -> Bool {
            !namedLikeClip && StreamRanking.isEpisodeSupplement(row, watched: size > 0 ? size : .max)
        }
        let watchedFile = saved.flatMap { $0.replayRow(url: URL(string: "https://watched.invalid/")) }
        func isNamedLikeWatched(_ row: CoreStream) -> Bool {
            watchedFile.map { StreamRanking.isNamedLike($0, row, episodeTitles: Array(titles.dropFirst())) } ?? false
        }
        func isExtra(_ row: CoreStream) -> Bool {
            let own = row.behaviorHints?.videoSize ?? 0
            return own > 0 && own <= size / 4 && own < (largest[kind(row)] ?? 0) / 4 && !isNamedLikeWatched(row) || isClip(row)
        }
        func withoutExtras(_ rows: [CoreStream]) -> [CoreStream] {
            let full = rows.filter { !isExtra($0) }
            guard full.isEmpty, !rows.isEmpty else { return full }
            // Only extras are left. A full file elsewhere in the answer decides, and a clip with a known episode name never plays.
            let clips = rows.allSatisfy(isClip)
            if clips && titles.count > 1 || group.streams.contains(where: {
                !isExtra($0) && (clips ? count.accepts($0) : eligible($0, remembered: false))
            }) { return [] }
            return rows
        }
        // Copies of one file can report a rounded size, or that of the whole pack. The one nearest to the watched file
        // goes first. A pin and the add-on's own order are the viewer's choice and stay as they are.
        func nearestCopy(of chosen: CoreStream?, in rows: [CoreStream], heard: String?) -> CoreStream? {
            guard let chosen, size > 0, pin == nil, !SourcePreferences.reading.useAddonOrder,
                  !chosen.isTorrent, !chosen.isUsenet,
                  let name = chosen.behaviorHints?.filename?.lowercased(), !name.isEmpty else { return chosen }
            func distance(_ row: CoreStream) -> Int64 {
                guard let own = row.behaviorHints?.videoSize, own > 0 else { return .max }
                return abs(own - size)
            }
            let copies = rows.filter { row in
                row.behaviorHints?.filename?.lowercased() == name && row.name == chosen.name
                    && !row.isTorrent && !row.isUsenet && row.isPlaybackCandidate
                    && row.behaviorHints?.bingeGroup == chosen.behaviorHints?.bingeGroup
                    && StreamRanking.episodeAudioPriority(row, desired: heard)
                        == StreamRanking.episodeAudioPriority(chosen, desired: heard)
                    && StreamRanking.passesUserFilters(row, debridCachedHashes: cached, episodeTitle: episodeTitle)
            }
            return ([chosen] + copies).min { distance($0) < distance($1) }
        }
        // A watched row without a file name says only what its own lines say.
        let bare = target.seconds == nil && saved?.sourceRow != nil && watchedName == nil
        func likeWatchedRow(_ rows: [CoreStream]) -> [CoreStream] {
            guard bare, pin == nil, !SourcePreferences.reading.useAddonOrder,
                  rows.allSatisfy({ $0.behaviorHints?.filename == nil }) else { return rows }
            return Self.likeWatched(rows, name: saved?.sourceRow?.name, description: saved?.sourceRow?.description,
                                    height: watchedFile.flatMap { StreamRanking.watchedPictureHeight($0) })
        }
        // A line above the file name can say that it belongs to another show, country or year. An older record does
        // not hold the text of the watched file, so there a translated heading only comes after a plain one.
        func bestHeaded(_ rows: [CoreStream], _ best: ([CoreStream]) -> CoreStream?) -> CoreStream? {
            let permitted = rows.filter {
                StreamRanking.permitsEpisodeHeadings($0, title: title.title, watchedFilename: saved?.sourceRow?.filename,
                                                     watching: watchedFile)
            }
            let plain = StreamRanking.preferringPlainHeadings(permitted, watching: watchedFile, title: title.title)
            return best(plain) ?? best(permitted)
                ?? (saved?.sourceRow == nil && permitted.count < rows.count ? best(rows) : nil)
        }
        // A copy that names the heard language comes before one of the same release that names none.
        func bestHeard(_ rows: [CoreStream], _ language: String?, _ best: ([CoreStream]) -> CoreStream?) -> CoreStream? {
            guard pin == nil, language != nil, !SourcePreferences.reading.useAddonOrder else { return best(rows) }
            return best(rows.filter { StreamRanking.episodeAudioPriority($0, desired: language) > 0 }) ?? best(rows)
        }
        func nextEpisode(in answer: [CoreStream], after continuing: Continuity) -> CoreStream? {
            // The add-on answered for exactly this episode. A missing label never refuses a file of the watched
            // release, and neither does a series name that the last file spelled the same way.
            let offered = withoutExtras(answer.filter { continuing.admits($0, cached: cached) })
            let same = offered.filter { continuing.release != nil && $0.behaviorHints?.bingeGroup == continuing.release }
            let unlabelled = bare && saved?.qualityText.flatMap(StreamRanking.knownResolution) == nil
            func ranked(_ offered: [CoreStream]) -> CoreStream? {
                let rows = likeWatchedRow(offered)
                return nearestCopy(of: StreamRanking.best([.init(id: group.id, addon: group.addon, streams: rows)],
                                                   continuity: saved?.qualityText, binge: continuing.release,
                                                   pin: pin, episodeTitle: episodeTitle, debridCachedHashes: cached),
                            in: rows, heard: continuing.language)
            }
            func spelled(_ row: CoreStream) -> Bool {
                eligible(row, remembered: true, named: false)
                    && Self.spellsSeries(row, as: saved, installation: installation)
            }
            func heard(_ rows: [CoreStream]) -> CoreStream? {
                bestHeaded(rows) { bestHeard($0, continuing.language, ranked) }
            }
            func bestOfWatched(_ rows: [CoreStream]) -> CoreStream? {
                heard(rows.filter { eligible($0, remembered: true) }) ?? heard(rows.filter(spelled))
            }
            // One release name can stand for every team, so the watched team goes first: under that name, then under
            // another one in the same picture.
            let team = offered.filter { continuing.isWatchedTeam($0, after: saved?.sourceRow?.filename) }
            // A row that shows the name of the series is safer than one that only repeats the last file's spelling.
            let checked = team.filter { eligible($0, remembered: true) }
            let known = checked.isEmpty ? team.filter(spelled) : checked
            let own = watchedFile.map { StreamRanking.sameSeriesSpelling(known, watching: $0) } ?? known
            let named = own.filter { $0.behaviorHints?.bingeGroup == continuing.release }
            // Another team's file of the same source and picture follows, in the heard language first. The last choice is
            // the watched release in another language. That is better than no next episode.
            func ofAnyTeam(_ rows: [CoreStream]) -> CoreStream? {
                let alike = rows.filter {
                    let file = StreamRanking.episodeFile($0)
                    return continuing.grade != nil && file.grade?.rawValue == continuing.grade && file.height == floor
                }
                return bestHeard(alike, continuing.language, ranked) ?? ranked(rows)
            }
            return heard(named) ?? heard(own.filter { StreamRanking.episodeFile($0).height == floor })
                ?? bestOfWatched(same) ?? bestHeaded(offered.filter {
                    eligible($0, remembered: unlabelled && $0.behaviorHints?.filename == nil)
                }, ofAnyTeam)
                ?? bestHeaded(offered.filter(spelled), ofAnyTeam)
                ?? bestOfWatched(withoutExtras(answer.filter {
                    !continuing.admits($0, cached: cached)
                        && continuing.admits($0, cached: cached, inAnyLanguage: true)
                        && (continuing.isWatchedRelease($0) || continuing.isWatchedTeam($0, after: saved?.sourceRow?.filename))
                }))
        }
        if target.seconds == nil, target.episode != nil, let continuing {
            // The add-on was asked for this episode, so its catalogue number is no other episode. After a file with numbers
            // of its own it only comes last, as every row does that is not sure.
            let settled = group.streams.filter {
                !count.isInOtherSeason($0) && !count.isUnclear($0) && !count.breaksOwnLabel($0) && !count.isLoosePlain($0)
            }
            return nextEpisode(in: settled, after: continuing)
                ?? (settled.count < group.streams.count ? nextEpisode(in: group.streams, after: continuing) : nil)
        }
        // A missing or ambiguous fingerprint cannot authorise a different cut of the same episode.
        guard target.episode != nil, let watched, watched.installation == installation,
              target.seconds == nil || saved?.playedRelease == nil else { return nil }
        var groups = watched.groups([group], cachedHashes: cached, advancing: target.seconds == nil,
                                    audioCheck: target.seconds == nil ? title : nil, report: report,
                                    matchesTarget: { !count.breaksOwnLabel($0) && eligible($0, remembered: false) })
        if groups.isEmpty, target.seconds == nil, let episode = target.episode, saved?.videoId == card.videoID,
           let identity = saved?.playedRelease, let previous = identity.nextEpisode,
           saved?.releaseInstallation == installation {
            let fresh = watched.directNextGroups([group], title: title.title, season: episode.season,
                                                 episode: episode.episode) { row in
                previous.admits(identity.episodeWitness(row, title: title.title, addon: watched.addon,
                                                       language: watched.language, release: watched.release))
            }
            groups = fresh.map { group in
                .init(id: group.id, addon: group.addon, streams: group.streams.filter { !count.breaksOwnLabel($0) && eligible($0, remembered: false) })
            }
        }
        if target.seconds == nil, let prepared, prepared.seriesID == card.id, prepared.originVideoID == card.videoID,
           prepared.videoID == target.id, prepared.season == target.episode?.season,
           prepared.episode == target.episode?.episode, prepared.installation == installation,
           prepared.preparedForKids == ProfileStore.activeIsKids(),
           let exact = groups.first?.streams.first(where: { prepared.matchesAddress($0.url ?? "") }),
           StreamRanking.passesUserFilters(exact, debridCachedHashes: cached), exact.isPlaybackCandidate {
            return exact
        }
        func best(_ groups: [CoreStreamSourceGroup]) -> CoreStream? {
            func ranked(_ groups: [CoreStreamSourceGroup]) -> CoreStream? {
                StreamRanking.best(groups, continuity: saved?.qualityText, binge: watched.release,
                                   pin: pin, episodeTitle: episodeTitle, debridCachedHashes: cached)
            }
            guard target.seconds == nil else { return ranked(groups) }
            // Every group here is the installed add-on's one answer.
            return bestHeaded(groups.flatMap(\.streams)) { rows in
                bestHeard(rows, watched.language) { offered in
                    let rows = likeWatchedRow(offered)
                    return nearestCopy(of: ranked([.init(id: group.id, addon: group.addon, streams: rows)]),
                                in: rows, heard: watched.language)
                }
            }
        }
        guard target.seconds == nil, let edition else { return best(groups) }
        // The proof can cover several teams under one release name. The watched one still goes first.
        groups = groups.map { .init(id: $0.id, addon: $0.addon, streams: withoutExtras($0.streams)) }
        return best(groups.map { group in
            .init(id: group.id, addon: group.addon, streams: group.streams.filter {
                edition.isWatchedTeam($0, after: saved?.sourceRow?.filename)
            })
        }) ?? best(groups)
    }

    /// The file of a saved spot is gone from its add-on, or it no longer opens. What plays there instead follows the
    /// order of every other press: the same name, the watched team, then another team in the heard language. A link that
    /// only asks a service to fetch the file is left to the viewer, because no other add-on was asked yet.
    @MainActor
    func replacement(in group: CoreStreamSourceGroup, card: AppleCWCard, target: AppleCWCard.Target,
                     saved: LastStreamStore.Entry?, watched: Continuity, pin: ResolvedPin?, cached: Set<String>,
                     cachedUsenet: Set<String> = [], title: SourceTitleMatch.Target, threshold: Int, floor: Int,
                     refused: Set<String> = [], permitsPeers: Bool = false) async -> CoreStream? {
        guard target.seconds != nil, card.id == titleID, card.type == type, target.id == provider.videoID, group.id == transport,
              group.addon == provider.source.name,
              PlaybackInstallation.token(for: group.id, profile: profile) == installation else { return nil }
        let count = EpisodeCount(episode: target.episode, saved: saved, watchedName: saved?.sourceRow?.filename, resumes: true,
                                 show: title.title)
        let offered = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter {
            count.accepts($0)
                && SourceTitleMatch.passes(texts: [$0.behaviorHints?.filename, $0.description, $0.name], target: title,
                                           threshold: threshold)
        })
        let winner = StreamRanking.best([offered], continuity: saved?.qualityText, binge: watched.release, pin: pin,
                                        debridCachedHashes: cached)
        let opens = winner.map { row in
            if row.isTorrent { return permitsPeers || row.infoHash.map { cached.contains($0.lowercased()) } == true }
            if row.isUsenet { return row.usenetURLs.contains(where: cachedUsenet.contains) }
            return StreamRanking.isCachedSource(row)
        } ?? false
        var choice = AppleCWSourceChoice(episode: target.episode, resumes: true, saved: saved, watched: watched,
                                         remembers: true, floor: floor, pin: pin)
        choice.provesFilm = true
        // One add-on is never the complete list, so nothing is fetched for the press.
        return await AppleCWSourceChoice.reading(choice, .init(groups: [offered], winner: winner, winnerOpens: opens,
                                                               waits: false, cached: cached, refused: refused)).pick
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
        var isolated = false
        var successorChoice: SeriesSourceSticky.Snapshot?
        /// The next episode is what the watched add-on offers for it, not a proven file of the watched release.
        /// The player starts it as it is and does not judge it by that release.
        var successorUnproven = false
        /// What is remembered of the series. A file that only played because nothing better was there, in another
        /// language or from another team, does not change which language the next episode is looked for in.
        var remembered: SeriesSourceSticky.Snapshot?

        @MainActor
        func bind(_ core: CoreBridge) -> String? {
            if !meta.usesSeriesLifecycle {
                if isolated {
                    core.loadEnginePlayer(for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
                                          base: origin.engineBase, resolvedURL: ref?.url, mediaType: "movie")
                } else {
                    core.loadEnginePlayer(for: stream, sourceGroupID: origin.id)
                }
                return nil
            }
            let base = origin.engineBase ?? (core.usesNativeProfileState ? "vortx://player" : nil)
            let success = core.loadEnginePlayer(for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
                                                base: base, resolvedURL: ref?.url)
            return EpisodePlaybackIdentity.boundVideoID(requestedVideoID: meta.videoId, bindingSucceeded: success)
        }
    }

    private static func refresh(_ lookup: CWInstalledSource?) async -> CoreStreamSourceGroup? {
        guard let lookup, !Task.isCancelled else { return nil }
        return await lookup.fetch { provider, type in
            if type == "movie" {
                return await EpisodeSourceCollection.fetchStreams(provider.source, episodeID: provider.videoID,
                    timeout: AppleDirectSourceRefresh.answerLimit, refind: true, mediaType: type).group
            }
            // Include both declared resources. A conflicting embedded member must
            // never lose to the stream endpoint merely because it arrived later.
            let groups = await EpisodeSourceCollection.rawGroups(providers: [provider], episodeID: provider.videoID,
                wantedAddon: provider.source.name, deadline: ProcessInfo.processInfo.systemUptime + AppleDirectSourceRefresh.answerLimit,
                attemptSequence: 2, fetchBudget: 8, wantedAddonReserve: 0)
            return groups.first
        }
    }

    /// What was watched, for a press whose file is no longer offered. The saved file fills in what the series does not remember.
    private static func watchedFile(_ choice: SeriesSourceSticky.Snapshot, saved: LastStreamStore.Entry?,
                                    titles: [String?]) -> CWInstalledSource.Continuity {
        let played = saved.flatMap { $0.replayRow(url: URL(string: "https://watched.invalid/")) }.map(StreamRanking.episodeFile)
        return .init(release: choice.bingeGroup ?? saved?.bingeGroup, language: choice.audioLanguage,
                     team: choice.releaseTeamKey ?? played?.teamKey, grade: choice.sourceGrade ?? played?.grade?.rawValue,
                     titles: titles.compactMap { $0 })
    }

    /// One installation, with its own fresh reply and no dependency on the general
    /// source list, add-on deadline, search index or unrelated cache checks.
    private static func resolveInstalled(_ lookup: CWInstalledSource, supplied: CoreStreamSourceGroup?,
                                         card: AppleCWCard, target: AppleCWCard.Target,
                                         core: CoreBridge, saved: LastStreamStore.Entry?,
                                         choice: SeriesSourceSticky.Snapshot, proof: WatchedRelease?, pin: ResolvedPin?,
                                         owns: @escaping @MainActor () -> Bool, stillCurrent: @MainActor () -> Bool) async -> Launch? {
        guard stillCurrent(), owns(), let details = core.metaDetails,
              let (title, videos) = card.playbackContext(in: details, core: core),
              !title.indicatesLive, LiveStationPrivacy.permitsDetail(type: card.type, id: card.id, page: nil,
                  metadata: title, from: details.selectedEpisodeProvider) else { return nil }
        let roles = SourceIndexIdentity.Roles(catalogID: card.id, defaultVideoID: title.behaviorHints?.defaultVideoId,
                                              currentVideoID: target.episode?.id, kind: target.episode == nil ? .movie : .series)
        guard SourceIndexIdentity.resolve(roles) != .mismatch else { return nil }
        let metadata = PlaybackMeta(libraryId: card.id, videoId: target.id, type: card.type,
                                    name: title.name, poster: title.poster,
                                    season: target.episode?.season, episode: target.episode?.episode)
        let match = SourceTitleMatch.Target(title: title.name, year: SourceTitleMatch.year(from: title.releaseInfo),
                                             season: metadata.season, episode: metadata.episode)
        let prepared = target.seconds == nil
            ? PreparedEpisodePickStore.pick(for: card.id, profileID: ProfileStore.shared.activeID) : nil
        let floor = AppleCWCard.minimumHeight(savedRank: saved?.qualityText.flatMap(StreamRanking.knownResolution),
                                              chosenRank: choice.resolution, measuredHeight: choice.measuredResolution)
        let privacy = LiveStationPrivacy.shared.revision
        let serviceRevision = DebridKeys.shared.revision
        func current() -> Bool {
            guard owns(), privacy == LiveStationPrivacy.shared.revision, serviceRevision == DebridKeys.shared.revision,
                  !ProfileStore.shared.isAddonDisabledForActive(base: lookup.transport),
                  let frame = core.metaDetails, frame.selected?.streamPath == nil,
                  CoreMetaDetails.isSameCWTitle(frame.advisoryMetadata, as: title),
                  card.target(in: frame, core: core) == target else { return false }
            return true
        }
        guard current(), stillCurrent() else { return nil }
        VXProbe.log("cw-resume", target.seconds == nil ? "refreshing successor provider" : "refreshing played provider")
        let reply: CoreStreamSourceGroup?
        if let supplied { reply = supplied } else { reply = await refresh(lookup) }
        guard current(), stillCurrent(), let reply,
              let raw = [reply].excludingUnboundLive(LiveStationPrivacy.membership, id: target.id, titleID: card.id).first
        else { return nil }
        var rows = raw.streams
        if rows.contains(where: { $0.isTorrent || $0.isUsenet }) {
            let permission = core.installedDebridChoice(for: lookup.transport)?.id ?? InstalledDebridAccess.unresolved
            for i in rows.indices where rows[i].isTorrent || rows[i].isUsenet { rows[i].installedServiceID = permission }
        }
        let group = CoreStreamSourceGroup(id: raw.id, addon: raw.addon, streams: rows)
        let cache = DebridCacheAwareness()
        let continuing = target.seconds == nil && target.episode != nil
            ? CWInstalledSource.Continuity(release: choice.bingeGroup, language: choice.audioLanguage,
                                           team: choice.releaseTeamKey, grade: choice.sourceGrade,
                                           titles: [title.name, videos.first { $0.id == target.id }?.title].compactMap { $0 }) : nil
        let edition = continuing
        let count = CWInstalledSource.EpisodeCount(episode: target.episode, saved: saved, watchedName: saved?.sourceRow?.filename,
                                                   resumes: target.seconds != nil, show: title.name)
        func choose(_ continuing: CWInstalledSource.Continuity?) -> CoreStream? {
            lookup.select(in: group, card: card, target: target, saved: saved, watched: proof, prepared: prepared,
                          pin: pin, cached: cache.cachedHashes, title: match,
                          threshold: SourcePreferences.shared.titleMatchThreshold, floor: floor, continuing: continuing,
                          edition: edition, report: { VXProbe.log("cw-resume", "watched release " + $0) })
        }
        // A press plays the episode. Knowing the last file well must never refuse more than knowing nothing of it, so
        // without a proven file the add-on's own answer decides.
        var unproven = continuing != nil && proof == nil
        var selected: CoreStream?
        while true {
            selected = choose(unproven ? continuing : nil)
            // Another team or language is only a late choice. A cached file of the watched release still goes first.
            let late = unproven && selected.map { row in
                continuing?.isWatched(row, cached: cache.cachedHashes, after: saved?.sourceRow?.filename) == false
            } == true
            if selected == nil || selected?.isTorrent == true || selected?.isUsenet == true || late {
                let checks = rows.filter { row in
                    guard row.isTorrent || row.isUsenet, count.accepts(row) else { return false }
                    if unproven { return true }
                    if target.seconds == nil { return row.behaviorHints?.bingeGroup == proof?.release }
                    guard let key = CWPlayedRelease(stream: row, installation: lookup.installation) else { return false }
                    return saved?.playedRelease?.confirms(key) == true
                }
                if !checks.isEmpty {
                    await cache.refreshForContinueWatching(from: [.init(id: group.id, addon: group.addon, streams: checks)])
                    guard current(), stillCurrent() else { return nil }
                    selected = choose(unproven ? continuing : nil)
                }
            }
            if unproven, proof != nil {
                VXProbe.log("cw-resume", "next episode carried on by its add-on rows=\(rows.count) found=\(selected != nil) "
                    + "release=\(selected.map { $0.behaviorHints?.bingeGroup == continuing?.release ? "same" : "other" } ?? "none")")
            }
            guard selected == nil, !unproven, continuing != nil else { break }
            unproven = true
        }
        let permitsPeers = target.seconds != nil && !choice.keepsInstantSource && saved?.torrent == true
            && saved?.debridService == nil && !PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly
        func launch(_ stream: CoreStream, replaces: Bool = false) async -> Launch? {
            guard !stream.isTorrent || (!PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly),
                  let origin = SourceOrigin.current(for: stream, clicked: nil, groups: [group]) else { return nil }
            let providers = cache.providerSnapshot
            let evidence = providers.evidence(for: stream)
            func authorised() -> Bool {
                current() && (stream.installedServiceID.map { InstalledDebridAccess.shared.selection($0) != nil } ?? true)
            }
            guard authorised(), stillCurrent() else { return nil }
            // The numbers of the file itself, which a show such as Naruto often counts differently from the catalogue.
            let numbers = count.reading(of: stream) ?? target.episode
            let ref: DebridPlaybackRef?
            if stream.isTorrent || stream.isUsenet {
                let episode = numbers.map { DebridEpisode(season: $0.season, episode: $0.episode) }
                ref = await DebridCoordinator.shared.resolvedPlaybackRef(for: stream, episode: episode,
                    confirmedCachedHashes: providers.hashes, confirmedUsenetURLs: cache.cachedUsenetURLs,
                    providerEvidence: evidence, permitsProviderCreate: false)
            } else { ref = nil }
            guard authorised(), stillCurrent(), ref != nil || !stream.isTorrent || (permitsPeers && evidence == nil),
                  let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(isUsenet: stream.isUsenet, resolvedURL: ref?.url,
                      fallbackURL: stream.playableURL(isEpisode: target.episode != nil)),
                  AppleCWCard.permitsPlaybackURL(url),
                  AppleCWCard.permitsMediaLocation(url, season: numbers?.season, episode: numbers?.episode,
                                                   filename: stream.behaviorHints?.filename) else {
                ref?.nativeUsenetLease?.close()
                return nil
            }
            let name = target.episode.map { "\(title.name)  ·  S\($0.season)E\($0.episode)" } ?? title.name
            VXProbe.log("cw-resume", "verified single-provider reply")
            return Launch(meta: metadata, title: name, seconds: target.seconds, videos: videos, stream: stream,
                          origin: origin, url: url, ref: ref, providers: providers, installation: lookup.installation,
                          isCurrent: { authorised() && AppleCWCard.permitsPlaybackURL(url) },
                          isolated: true, successorChoice: target.seconds == nil ? choice : nil, successorUnproven: unproven,
                          remembered: replaces && target.episode != nil && choice.audioLanguage != nil ? choice : nil)
        }
        var refused: Set<String> = []
        if let selected {
            if let launch = await launch(selected) { return launch }
            refused.insert(AppleCWSourceChoice.request(selected))
        }
        // In the middle of an episode or a film the viewer wants to go on, not to read a list, when only the file is gone.
        guard target.seconds != nil, current(), stillCurrent() else { return nil }
        let services = rows.filter { ($0.isTorrent || $0.isUsenet) && count.accepts($0) }
        if !services.isEmpty {
            await cache.refreshForContinueWatching(from: [.init(id: group.id, addon: group.addon, streams: services)])
        }
        let watched = watchedFile(choice, saved: saved, titles: [title.name, videos.first { $0.id == target.id }?.title])
        // A slow service must not keep the viewer waiting four times over before the list opens.
        let lastTry = ContinuousClock.now + .seconds(15)
        while refused.count < 4, ContinuousClock.now < lastTry, current(), stillCurrent() {
            let row = await lookup.replacement(in: group, card: card, target: target, saved: saved, watched: watched, pin: pin,
                cached: cache.cachedHashes, cachedUsenet: cache.cachedUsenetURLs, title: match,
                threshold: SourcePreferences.shared.titleMatchThreshold, floor: floor, refused: refused, permitsPeers: permitsPeers)
            VXProbe.log("cw-resume", "played file gone rows=\(rows.count) found=\(row != nil) "
                + "release=\(row.map { $0.behaviorHints?.bingeGroup == watched.release ? "same" : "other" } ?? "none")")
            guard let row, current(), stillCurrent() else { return nil }
            if let launch = await launch(row, replaces: true) { return launch }
            refused.insert(AppleCWSourceChoice.request(row))
        }
        return nil
    }

    static func resolve(_ card: AppleCWCard, core: CoreBridge, stillCurrent: @MainActor () -> Bool) async -> Launch? {
        let profiles = ProfileStore.shared
        let owner = EpisodeSourceOwner(core: core, legacySources: [], legacyIsCurrent: { true })
        guard let profile = profiles.active, profiles.activeID == profile.id,
              let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { return nil }
        let choice = SeriesSourceSticky.currentSnapshot(for: card.id)
        let saved = LastStreamStore.entry(for: card.id, videoID: card.videoID, profileID: profile.id)
        let watchedInstallation = [choice.installation, saved?.releaseInstallation]
            .compactMap { $0 }.first { !$0.isEmpty }
        let preference = SourcePreferences.shared.rankingSignature
        let disabled = ProfileStore.activeDisabledAddons()
        let directOnly = PlaybackSettings.directLinksOnly
        let torrentsDisabled = PlaybackSettings.torrentsDisabled
        let pinContext = SourcePinContext(metaId: card.id, isSeries: card.type == "series")
        let pin = SourcePinStore.shared.effectivePin(pinContext)
        func admitted() -> Bool {
            !Task.isCancelled && owner.isCurrent && access.isCurrent(profiles: profiles, core: core)
                && !VortXSyncManager.shared.accountReconnectRequired && !FullscreenPlaybackGate.shared.playerActive
                && !ConnectivityMonitor.shared.hasConfirmedOfflinePath
                && preference == SourcePreferences.shared.rankingSignature
                && disabled == ProfileStore.activeDisabledAddons()
                && directOnly == PlaybackSettings.directLinksOnly && torrentsDisabled == PlaybackSettings.torrentsDisabled
                && pin == SourcePinStore.shared.effectivePin(pinContext) && SeriesSourceSticky.admits(choice)
                && LastStreamStore.entry(for: card.id, videoID: card.videoID, profileID: profile.id) == saved
                && card.isLocalHistoryCurrent(core: core, profiles: profiles)
        }
        guard admitted(), stillCurrent(), card.type == "movie" || card.type == "series" else { return nil }
        let deadline = ContinuousClock.now + .seconds(10)
        let target: AppleCWCard.Target
        if card.type == "series" || saved?.releaseInstallation != nil {
            // Do not guess E+1 from an identifier or request sources for the completed episode.
            guard let preview = core.beginCWSourceLookup(type: card.type, id: card.id, videoID: nil),
                  preview(), stillCurrent(), admitted() else { return nil }
            func installed(_ token: String, videoID: String) -> CWInstalledSource? {
                let providers = owner.providers(seriesID: card.type == "series" ? card.id : nil, videoID: videoID,
                                                mediaType: card.type)
                return CWInstalledSource(installation: token, profile: profile.id.uuidString, type: card.type,
                    titleID: card.id, videoID: videoID, installed: owner.installed, providers: providers, disabled: disabled)
            }
            // An already watched exact file can refresh in parallel with navigation.
            // A zero offset may advance, so wait for the inventory in that case.
            let early: CWInstalledSource?
            if let saved, let token = saved.releaseInstallation, (card.seconds ?? 0) > 0,
               !ProfileStore.activeIsKids(), !LiveStationPrivacy.restrictsListings,
               card.matches(type: saved.type, videoID: saved.videoId, season: saved.season, episode: saved.episode) {
                early = installed(token, videoID: saved.videoId)
            } else { early = nil }
            let privacy = LiveStationPrivacy.shared.revision
            async let earlyReply = refresh(early)
            guard await core.awaitCWPublication(deadline: deadline, isCurrent: { preview() && stillCurrent() && admitted() },
                      ready: {
                          guard let frame = core.metaDetails, frame.selected?.streamPath == nil else { return false }
                          return card.playbackContext(in: frame, core: core) != nil ||
                              frame.appleCWLookupSettled(type: card.type, id: card.id, videoID: nil)
                      }),
                  preview(), stillCurrent(), admitted() else { return nil }
            guard let details = core.metaDetails, details.selected?.streamPath == nil,
                  let exact = card.target(in: details, core: core) else {
                VXProbe.log("cw-resume", "metadata did not confirm target")
                return nil
            }
            target = exact
            // A release without a group is only followed next to the file that plays. Here it proves nothing.
            let proof = target.episode == nil ? nil : owner.watchedRelease(choice).flatMap { $0.release.isEmpty ? nil : $0 }
            // The add-on that played the last episode answers for the next one, also when some of the
            // release proof is missing. A different add-on is only for a series whose add-on is unknown.
            let token = target.seconds == nil
                ? proof?.installation ?? watchedInstallation : saved?.releaseInstallation ?? proof?.installation
            if target.seconds == nil, proof == nil {
                VXProbe.log("cw-resume", "next episode without release proof, watched add-on "
                    + (token == nil ? "unknown" : "known"))
            }
            // Only an add-on that was removed or turned off since lets another one answer in its place.
            if let token, let lookup = installed(token, videoID: target.id) {
                let supplied: CoreStreamSourceGroup?
                if let early {
                    guard target.seconds != nil, early.installation == lookup.installation, early.provider == lookup.provider,
                          early.transport == lookup.transport, let reply = await earlyReply,
                          privacy == LiveStationPrivacy.shared.revision else { return nil }
                    supplied = reply
                } else { supplied = nil }
                return await resolveInstalled(lookup, supplied: supplied, card: card, target: target, core: core, saved: saved,
                    choice: choice, proof: proof, pin: pin, owns: { preview() && admitted() }, stillCurrent: stillCurrent)
            }
            if let token, CWInstalledSource.isInstalled(token, profile: profile.id.uuidString,
                                                        installed: owner.installed, disabled: disabled) {
                VXProbe.log("cw-resume", "watched add-on is installed but cannot answer for this title")
                return nil
            }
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
        guard await core.awaitCWPublication(deadline: deadline,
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
        // A press ends with `deadline`. The list decides before that with the add-ons that answered.
        // With its usual wait one slow add-on hid every source that was already there.
        let list = SourceListModel(settlementMaximumWait: AppleCWCard.listWait(left: ContinuousClock.now.duration(to: deadline)))
        let remembers = saved != nil || choice.installation != nil || choice.bingeGroup != nil
        let watched = watchedFile(choice, saved: saved, titles: [title.name, videos.first { $0.id == target.id }?.title])
        let floor = AppleCWCard.minimumHeight(savedRank: saved?.qualityText.flatMap(StreamRanking.knownResolution),
                                               chosenRank: choice.resolution, measuredHeight: choice.measuredResolution)
        var chooser = AppleCWSourceChoice(episode: target.episode, resumes: target.seconds != nil, saved: saved, watched: watched,
                                          remembers: remembers, floor: floor, pin: pin)
        // Files that did not open. The press goes on with the next one as long as there is time.
        var refused: Set<String> = [], refusedTorrents = 0
        let search = TorBoxSearchSource(), index = SourceIndexServeSource()
        let servers = MediaServerSource(), cache = DebridCacheAwareness()
        list.setContext(metaId: card.id, streamId: target.episode?.id, continuity: saved?.qualityText, pin: pin,
                        auxiliaryTarget: auxiliary, mediaServerTarget: serverTarget, titleMatch: match)
        AuxiliarySourcePipeline.refresh(target: auxiliary, torBox: search, sourceIndex: index,
                                        isSignedIn: VortXSyncManager.shared.isSignedIn)
        servers.refresh(imdb: SourceIndexIdentity.resolve(roles).titleID, season: metadata.season, episode: metadata.episode,
                        title: title.name, year: match.year, publicationTarget: serverTarget)
        list.bind(core: core, torbox: search, singularity: index, mediaServers: servers, debridCache: cache)
        // What the services were asked about. An add-on that answers late can bring torrents of its own.
        var checkedFiles: Set<String> = []
        // Synced history may have no local release yet. Use the same admitted Watch
        // offer as the manual button, with a single shared budget for the entire press.
        guard ContinuousClock.now < deadline else { return nil }
        // Waiting for a better language ends before the press does, also when no other add-on answers.
        let lastCall = deadline - .milliseconds(1_500)
        let wake = Task { @MainActor in
            try? await Task.sleep(until: lastCall, clock: .continuous)
            if !Task.isCancelled { list.selectionUpdates.published() }
        }
        defer { wake.cancel() }
        for await _ in list.selectionUpdates.observe(timeout: ContinuousClock.now.duration(to: deadline)) {
            guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
            let receipt = list.playbackReceipt(pin: pin)
            let offer = receipt == nil ? list.earlyWatchOffer : nil
            var admittedOffer: (CoreStream, SourceOrigin)?
            if let offer, let origin = list.admittedEarlyWatchOrigin(offer.stream, offer: offer, pin: pin) {
                admittedOffer = (offer.stream, origin)
            }
            guard receipt != nil || admittedOffer != nil else { continue }
            // Some add-ons are still silent. What does not fit yet is no answer, the next reply may bring it.
            let partial = receipt != nil && list.settlement == .settledDeadline
            let immediate = saved?.immediateResume(for: card, target: target, in: list.groups, profile: choice.profile,
                                                   pin: pin, cached: cache.providerSnapshot.hashes,
                                                   requiring: admittedOffer)
            let firstOffer = saved?.playedRelease == nil && choice.installation == nil && choice.bingeGroup == nil
                && admittedOffer?.0.isTorrent == false && admittedOffer?.0.isUsenet == false
                && admittedOffer?.0.mediaServerSelectionID == nil ? admittedOffer : nil
            guard receipt != nil || immediate != nil || firstOffer != nil else { continue }
            if let receipt, immediate == nil, list.best?.isTorrent == true || list.best?.isUsenet == true {
                let offered = core.streamGroups(forStreamId: target.id) + list.groups
                let files = Set(offered.flatMap(\.streams).flatMap { row -> [String] in
                    row.isUsenet ? row.usenetURLs : row.isTorrent ? [row.infoHash?.lowercased()].compactMap { $0 } : []
                })
                // One question can take eight seconds. Near the end the files that are known already have to do.
                if !files.isSubset(of: checkedFiles),
                   checkedFiles.isEmpty || ContinuousClock.now < deadline - .milliseconds(3_500) {
                    checkedFiles.formUnion(files)
                    await cache.refreshForContinueWatching(from: offered)
                    guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
                    guard list.playbackReceiptIsCurrent(receipt, pin: pin) else { continue }
                }
            }
            let providers = cache.providerSnapshot
            let groups = list.groups
            let waits = partial && ContinuousClock.now < lastCall
            func isSilent(_ installation: String) -> Bool {
                CWInstalledSource.isInstalled(installation, profile: choice.profile, installed: owner.installed, disabled: disabled)
                    && !groups.contains { PlaybackInstallation.token(for: $0.id, profile: choice.profile) == installation }
            }
            /// The add-on that should answer first is installed and has said nothing yet.
            func isExpected(_ proof: WatchedRelease?) -> Bool {
                if let pin {
                    func isPinned(_ base: String) -> Bool {
                        pin.pin.installation != nil && PlaybackInstallation.pinToken(for: base, profile: pin.profile) == pin.pin.installation
                    }
                    return owner.installed.contains { isPinned($0.base) && !disabled.contains(ProfileAddonPreferencesPolicy.identity($0.base)) }
                        && !groups.contains { isPinned($0.id) }
                }
                if let proof { return isSilent(proof.installation) }
                if let release = watched.release, release.hasPrefix(AppleCWSourceChoice.serverGroup) {
                    return !groups.contains { $0.streams.contains { $0.behaviorHints?.bingeGroup == release } }
                }
                // A file picked by hand is remembered with the name of its add-on only.
                guard choice.installation?.isEmpty != false, let name = choice.addon else { return false }
                return owner.installed.contains { $0.name == name && !disabled.contains(ProfileAddonPreferencesPolicy.identity($0.base)) }
                    && !groups.contains { $0.addon == name }
            }
            func isOpen(_ row: CoreStream) -> Bool { !refused.contains(AppleCWSourceChoice.request(row)) }
            var selected: CoreStream?
            var selectedOrigin: SourceOrigin?
            let proof = target.episode == nil ? nil : owner.watchedRelease(choice).flatMap { $0.release.isEmpty ? nil : $0 }
            if let match = immediate ?? saved?.resumeMatch(for: card, target: target, in: groups, profile: choice.profile,
                                                           pin: pin, cached: providers.hashes), isOpen(match.stream) {
                VXProbe.log("cw-resume", "matched the last played release")
                selected = match.stream
                selectedOrigin = match.origin
            } else if let firstOffer, isOpen(firstOffer.0) {
                selected = firstOffer.0
                selectedOrigin = firstOffer.1
            } else if let proof {
                let eligible = proof.groups(groups, cachedHashes: providers.hashes, advancing: target.seconds == nil,
                                            matchesTarget: { chooser.accepts($0) && isOpen($0) })
                selected = StreamRanking.best(eligible, continuity: saved?.qualityText, binge: choice.bingeGroup,
                                              pin: pin, debridCachedHashes: providers.hashes)
            }
            let permitsPeers = !choice.keepsInstantSource && saved?.torrent == true && saved?.debridService == nil
                && !PlaybackSettings.torrentsDisabled && !PlaybackSettings.directLinksOnly
            if selected == nil {
                guard let receipt else { continue }
                // The proof reads one add-on and wants the language named. While that one can still answer it goes first.
                if waits, isExpected(proof) { continue }
                let winner = list.best
                let opens = winner.map { row in
                    if row.mediaServerSelectionID != nil { return true }
                    if row.isTorrent { return providers.evidence(for: row) != nil || (permitsPeers && !waits) }
                    if row.isUsenet { return !waits || row.usenetURLs.contains(where: cache.cachedUsenetURLs.contains) }
                    return StreamRanking.isCachedSource(row)
                        || (!partial && !StreamRanking.deniesInstant(row, StreamRanking.signature(row)))
                } ?? false
                let offer = AppleCWSourceChoice.Offer(
                    groups: groups, winner: winner, winnerOpens: opens, isComplete: !partial, waits: waits, cached: providers.hashes,
                    failing: Set(groups.map { $0.addon.lowercased() }.filter { ProviderHealth.penaltyActive(addonName: $0) }),
                    refused: refused, opensTorrents: refusedTorrents < 2)
                let answer = await AppleCWSourceChoice.reading(chooser, offer)
                chooser = answer.choice
                guard stillCurrent(), owns(), admitted(), exactFrame() else { return nil }
                // A complete list that moved meanwhile is published again. An incomplete one only grew.
                guard partial || list.playbackReceiptIsCurrent(receipt, pin: pin) else { continue }
                selected = answer.pick
            }
            /// Whether the press goes on without this file. Only a file that does not open is left out, never the viewer's own stop.
            func goesOn(without row: CoreStream) -> Bool {
                guard stillCurrent(), owns(), admitted(), exactFrame(), refused.count < 4, isOpen(row) else { return false }
                refused.insert(AppleCWSourceChoice.request(row))
                if row.isTorrent { refusedTorrents += 1 }
                VXProbe.log("cw-resume", "the file did not open, trying the next one")
                list.selectionUpdates.published()
                return true
            }
            if selected == nil, partial { continue }
            if partial { VXProbe.log("cw-resume", "starting before every add-on answered, remembered=\(remembers)") }
            guard let proposed = selected,
                  let automatic = ServerEditionPlayback.shared.automatic(proposed, candidates: groups.flatMap(\.streams),
                      meta: metadata, explicit: false, needsChoice: servers.needsVersionChoice(proposed)),
                  selectedOrigin == nil || automatic.stream == proposed,
                  let origin = SourceOrigin.current(for: automatic.stream, clicked: selectedOrigin, groups: groups),
                  servers.admits(automatic.stream, for: serverTarget) else {
                if let selected, goesOn(without: selected) { continue }
                return nil
            }
            let stream = automatic.stream
            // The chooser has read the episode and the height of its own file, also when a server picked another edition.
            guard chooser.accepts(stream),
                  AppleCWCard.meetsHistoryFloor(stream, floor: floor, remembered: firstOffer == nil
                      && (selectedOrigin != nil || chooser.isSameFile(stream)
                          || watched.release != nil && stream.behaviorHints?.bingeGroup == watched.release))
            else {
                if goesOn(without: proposed) { continue }
                return nil
            }
            func publicationIsCurrent() -> Bool {
                // An add-on that answers while the link is made only adds to an incomplete list. The file below is still offered.
                if let receipt { return partial ? list.isSettled : list.playbackReceiptIsCurrent(receipt, pin: pin) }
                guard let offer, let admittedOffer, admittedOffer.0 == stream, admittedOffer.1 == origin else { return false }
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
                      stillCurrent(), current(), target.seconds == nil || target.seconds == offset else {
                    if goesOn(without: proposed) { continue }
                    return nil
                }
                seconds = offset
            }
            let numbers = chooser.reading(of: stream) ?? target.episode
            let episode = numbers.map { DebridEpisode(season: $0.season, episode: $0.episode) }
            let evidence = providers.evidence(for: stream)
            let ref: DebridPlaybackRef?
            if stream.isTorrent || stream.isUsenet {
                ref = await DebridCoordinator.shared.resolvedPlaybackRef(for: stream, episode: episode,
                    confirmedCachedHashes: providers.hashes, confirmedUsenetURLs: cache.cachedUsenetURLs,
                    providerEvidence: evidence, permitsProviderCreate: false)
            } else { ref = nil }
            guard stillCurrent(), current(), ref != nil || !stream.isTorrent || (permitsPeers && evidence == nil),
                  let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(isUsenet: stream.isUsenet,
                      resolvedURL: ref?.url, fallbackURL: stream.playableURL(isEpisode: target.episode != nil)),
                  AppleCWCard.permitsPlaybackURL(url),
                  AppleCWCard.permitsMediaLocation(url, season: numbers?.season, episode: numbers?.episode,
                                           filename: stream.behaviorHints?.filename),
                  servers.admits(stream, for: serverTarget, url: url) else {
                ref?.nativeUsenetLease?.close()
                // The service made the link and only the list moved meanwhile. The newer list chooses again.
                if ref != nil, !publicationIsCurrent(), stillCurrent(), owns(), admitted(), exactFrame() {
                    list.selectionUpdates.published()
                    continue
                }
                if goesOn(without: proposed) { continue }
                return nil
            }
            let name = target.episode.map { "\(title.name)  ·  S\($0.season)E\($0.episode)" } ?? title.name
            return Launch(meta: metadata, title: name, seconds: seconds, videos: videos,
                          stream: stream, origin: origin, url: url, ref: ref, providers: providers,
                          installation: PlaybackInstallation.token(for: origin.id, profile: choice.profile), isCurrent: current,
                          remembered: target.episode != nil && choice.audioLanguage != nil ? choice : nil)
        }
        guard !Task.isCancelled, stillCurrent() else { return nil }
        VXProbe.log("cw-resume", "time ran out with \(list.groups.reduce(0) { $0 + $1.streams.count }) sources, remembered=\(remembers)")
        return nil
    }
}
