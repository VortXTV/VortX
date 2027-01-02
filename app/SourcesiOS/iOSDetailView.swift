import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Torrents: ask the embedded server to start fetching peers before playback. No-op for direct/debrid
/// URLs (those carry a `url`, so no `/create` is needed). Port of the tvOS `prepareTorrent`, reusing
/// the shared `TorrentTrackers.sources` so the create carries the TCP/TLS trackers that reach a swarm
/// from a sandboxed app. Free function so the movie list, the per-episode list, and the batch-download
/// coordinator (#119) share one implementation. Returns the retry Task (or nil for a non-torrent /
/// disabled prime) so the caller can store and cancel it; the backoff loop outlives the view
/// otherwise, leaking on every pick. (The loop also self-terminates after ~15s of backoff, which is
/// what fire-and-forget callers rely on.)
@discardableResult
func prepareTorrentStream(_ stream: CoreStream) -> Task<Void, Never>? {
    guard !PlaybackSettings.torrentsDisabled else { return nil }
    guard stream.url == nil, let hash = stream.infoHash?.lowercased(),
          let url = URL(string: "\(StremioServer.base)/\(hash)/create") else { return nil }
    let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
    let body: [String: Any] = ["torrent": ["infoHash": hash],
                               "peerSearch": ["sources": sources, "min": 40, "max": 150]]
    guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    request.timeoutInterval = 5
    // Retry the prime a few times: the embedded server can still be cold-starting (notably the macOS
    // child `node` process), and a single fire-and-forget POST sent before it's listening is silently
    // dropped, leaving the torrent un-primed and the player hanging on a peerless swarm. A round-trip
    // that doesn't throw means the server received the create; connection-refused retries with backoff.
    // The Task is returned so the owning view can cancel it on disappear / new selection.
    return Task {
        for attempt in 0..<5 {
            if Task.isCancelled { return }
            if (try? await URLSession.shared.data(for: request)) != nil { return }
            try? await Task.sleep(for: .seconds(Double(attempt + 1)))   // 1s,2s,3s,4s backoff over cold-start
        }
    }
}

/// Structured, bounded account add-on fetch for iOS/macOS preparation. The user's sticky provider enters the
/// first five-wide window, ordinary providers keep a short cap, and results return to account order for rank.
func warmFetchEpisodeSourceGroups(
    sources: [StreamSource],
    request: NextEpisodePreparationRequest,
    wantedAddon: String?
) async -> [CoreStreamSourceGroup] {
    await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: request.episodeID,
        wantedAddon: wantedAddon, deadline: request.deadline, attemptSequence: request.attemptSequence)
}

func warmFetchEpisodeSourceGroups(
    providers: [EpisodeSourceProvider],
    request: NextEpisodePreparationRequest,
    wantedAddon: String?
) async -> [CoreStreamSourceGroup] {
    await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: request.episodeID,
        wantedAddon: wantedAddon, deadline: request.deadline, attemptSequence: request.attemptSequence)
}

/// Retire one raw-torrent preparation exactly once. A season-pack request can point at the hash already
/// feeding the current episode; that engine remains under the ordinary player lifecycle and must not be
/// removed by a canceled E+1 preload.
func retireWarmTorrentEngine(
    _ lease: PreparedTorrentEngineLease,
    reason: String
) {
    guard lease.abandon() else { return }
    let shouldRemove = !lease.protectsPlayingEngine
    if shouldRemove,
       lease.hash.count == 40,
       let url = URL(string: "\(StremioServer.base)/\(lease.hash)/remove") {
        URLSession.shared.dataTask(with: url).resume()
    }
    DiagnosticsLog.log(
        "binge",
        "next prepare torrent cleanup target=\(VXProbeRedaction.identityToken(lease.request.episodeID)) attempt=\(lease.request.attemptSequence) remove=\(shouldRemove ? "Y" : "N") reason=\(reason)"
    )
}

/// Start the exact tracker-bearing embedded torrent engine and retain its ownership receipt. A ranged media
/// GET is forbidden until this returns a lease whose create completed with a 2xx response.
func prepareWarmTorrentEngine(
    _ stream: CoreStream,
    request: NextEpisodePreparationRequest
) async -> PreparedTorrentEngineLease? {
    guard !PlaybackSettings.torrentsDisabled,
          stream.url == nil,
          let hash = stream.infoHash?.lowercased(),
          hash.count == 40,
          let url = URL(string: "\(StremioServer.base)/\(hash)/create") else { return nil }
    let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
    let body: [String: Any] = [
        "torrent": ["infoHash": hash],
        "peerSearch": ["sources": sources, "min": 40, "max": 150]
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
    let lease = PreparedTorrentEngineLease(request: request, hash: hash)
    var retained = false
    defer {
        if !retained { retireWarmTorrentEngine(lease, reason: "create failed or canceled") }
    }

    let configured: Bool? = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) {
        await StremioServer.applyServerConfig(maxAttempts: 3)
    }
    guard configured != nil, !Task.isCancelled else { return nil }
    let timeout = max(
        1,
        min(15, request.deadline - ProcessInfo.processInfo.systemUptime)
    )
    let status: Int? = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) {
        try? await TorrentCreateTransport.shared.create(
            url: url,
            jsonBody: data,
            timeout: timeout
        )
    } ?? nil
    guard !Task.isCancelled,
          let status,
          status / 100 == 2,
          lease.markCreateSucceeded(),
          lease.canWarm(for: request) else { return nil }
    retained = true
    DiagnosticsLog.log(
        "binge",
        "next prepare torrent ready target=\(VXProbeRedaction.identityToken(request.episodeID)) attempt=\(request.attemptSequence)"
    )
    return lease
}

/// Direct-links-only filter (drop torrent sources), the free twin of the per-view displayGroups,
/// shared by the Continue-Watching resume so it ranks the same set the detail page would.
func iOSDisplayGroups(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
    guard PlaybackSettings.directLinksOnly else { return groups }
    return groups.compactMap { group in
        let streams = group.streams.filter { !$0.isTorrent }
        guard !streams.isEmpty else { return nil }
        return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
    }
}

func iOSEngineAddonBase(for stream: CoreStream,
                        in groups: [CoreStreamSourceGroup], clicked: SourceOrigin? = nil,
                        native: Bool = false) -> String? {
    guard let origin = SourceOrigin.current(for: stream, clicked: clicked, groups: groups) else { return nil }
    return origin.engineBase ?? (native ? "vortx://player" : nil)
}

/// Resolve a series episode (by video id) to a ready-to-play stream: load its streams, filter
/// direct-links, rank (quality continuity), prime the torrent, and compute the resume offset. The
/// Continue-Watching resume hands this to PlayerScreen as its loadEpisode closure so a CW resume gets
/// the same in-player Next / Prev / episode-list switching the detail page has. @MainActor: touches CoreBridge.
@MainActor
func iOSResolveEpisodeStream(videoId: String, in videos: [CoreVideo], seriesId: String,
                             seriesName: String, defaultSeason: Int, fallbackPoster: String?,
                             continuity: String?, binge: String? = nil, providers: DebridProviderSnapshot? = nil,
                             preserveChosenRelease: Bool = false,
                             core: CoreBridge,
                             account: StremioAccount) async -> PlayerEpisodeStream? {
    guard !Task.isCancelled else { return nil }
    guard let v = videos.first(where: { $0.id == videoId }) else { return nil }
    let targetTitle = v.episodeSourceTitle(for: seriesId)
    let resolutionBudget = EpisodeResolutionBudget.current
        ?? EpisodeResolutionBudget(episodeID: videoId, origin: .manual, now: ProcessInfo.processInfo.systemUptime)
    guard resolutionBudget.episodeID == videoId else { return nil }
    // The source the viewer picked BY HAND for this show (`SeriesSourceSticky`, keyed on the show id `seriesId`).
    // The in-player resolver waits for the complete watched installation when known,
    // and for the full inventory when selecting without an installation.
    let choice = SeriesSourceSticky.snapshot(for: seriesId)
    let requiredChoice = SeriesSourceSticky.resolvingChoice
    let sticky = choice.source
    let wantedAddon = sticky.addon
    let sourceOwner = EpisodeSourceOwner(core: core, account: account)
    func admitted() -> Bool {
        sourceOwner.isCurrent && SeriesSourceSticky.admits(choice)
            && (requiredChoice == nil || SeriesSourceSticky.admits(requiredChoice))
    }
    let firstDeadline = resolutionBudget.firstDeadline(
        window: NextEpisodePreparationBudget.sourceWindow(wantedAddon: wantedAddon, ordinary: SourceSettlementPolicy.maximumWait),
        asksWatchedAlone: preserveChosenRelease && EpisodeSourceCollection.watchedAlone(
            in: sourceOwner.providers(seriesID: seriesId, videoID: v.id, preferring: choice), videoID: v.id) != nil)
    let allowEpisode: (CoreStream) -> Bool = {
        !SeriesSourceSticky.rejectedStreams.contains($0.id)
            && EpisodeRedirectVeto.permits($0.url, excluding: EpisodeRedirectVeto.resolving)
    }
    @MainActor func rankedSources(deadline: TimeInterval, refind: Bool) async
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        if !refind, let ticket = EpisodeSourceCollection.receipt, let held = ticket.preparedAlternate,
           let ready = await ticket.recoverPreparedNext(held, video: v, from: ticket.previousMeta,
               choice: choice, deadline: resolutionBudget.candidateDeadline, rank: rank) {
            return admitted() ? ready : nil
        }
        guard admitted() else { return nil }
        if refind { DiagnosticsLog.log("binge", "no eligible Next source, re-finding once") }
        guard let settledGroups = await EpisodeSourceCollection.collect(seriesID: seriesId, videoID: v.id,
            season: v.season, episode: v.episode, title: seriesName, indexSeasonFallback: defaultSeason,
            providers: sourceOwner.providers(seriesID: seriesId, videoID: v.id, preferring: choice), wantedAddon: wantedAddon,
            deadline: deadline,
            isSignedIn: VortXSyncManager.shared.isSignedIn,
            purpose: preserveChosenRelease ? .advance(EpisodeSourceCollection.receipt) : .all,
            refind: refind, isCurrent: admitted), admitted() else { return nil }
        let groups = preserveChosenRelease
            ? sourceOwner.automaticGroups(settledGroups, choice: choice, season: v.season, episode: v.episode, episodeTitle: targetTitle,
                                          cachedHashes: EpisodeCacheWitness.eligibleHashes(
                                              in: providers, service: EpisodeSourceCollection.receipt?.directNext?.currentCachedService),
                                          directOnly: false, cold: EpisodeSourceCollection.receipt,
                                          checkingAudioFor: seriesName, recordingPeerCache: true, allowing: allowEpisode)
            : settledGroups
        if !refind, preserveChosenRelease, groups.isEmpty, let ticket = EpisodeSourceCollection.receipt,
           let continued = await ticket.firstCountedNext(v, choice: choice, rank: rank) {
            return admitted() ? continued : nil
        }
        return (groups, rank(groups))
    }
    @MainActor func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
        let pin = SourcePinStore.shared.effectivePin(SourcePinContext(metaId: seriesId, isSeries: true))
        // The SAME sticky (read above) + provider-health terms the player and the preload rank with (diag-21). This
        // is the lane a viewer actually hits by tapping an episode (and the one a Continue-Watching resume uses), so
        // ranking it without them would hand that tap to whichever provider answers fastest while the player, one
        // episode later, ranked by the remembered pick - the exact "it switched my source again" report. `seriesId`
        // is the show id, the same key `pin` above uses, and this whole function is series-only by construction
        // (`loadMeta(type: "series", …)`). @MainActor, so reading the main-actor store here needs no snapshot.
        // The resume player's automatic successor follows the same source constraints as its warm pick.
        return StreamRanking.rankedCandidates(groups, continuity: continuity, binge: binge, pin: pin,
                                            sticky: sticky, stickyAuthoritative: false,
                                            preserveChosenRelease: preserveChosenRelease,
                                            desiredAudioLanguage: SeriesSourceSticky.resolvingChoice?.audioLanguage,
                                            qualityFloor: choice.resolution,
                                            keepInstantSource: preserveChosenRelease && choice.keepsInstantSource,
                                            strictEpisode: preserveChosenRelease, episodeTitle: targetTitle,
                                            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
                                            debridCachedHashes: providers?.hashes ?? [])
            .filter(allowEpisode)
    }
    guard let (groups, candidates) = await resolutionBudget.collectRanked(
        firstDeadline: firstDeadline,
        refindEnabled: { RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources) },
        isCurrent: admitted, verifiedMemberRetry: EpisodeSourceCollection.receipt?.directNext?.rejected.isEmpty == false,
        verifiedSelection: EpisodeSourceCollection.receipt?.directNext?.selectedByViewer == true,
        reusesAnswer: { EpisodeSourceCollection.receipt?.reusesAnswer == true },
        keptWithoutAsking: { EpisodeSourceCollection.receipt?.keptWithoutAsking == true },
        returnToPrepared: { EpisodeSourceCollection.receipt?.returnToPrepared() == true },
        isUnanswered: { EpisodeSourceCollection.receipt?.isUnanswered == true },
        ifExhausted: {
            guard preserveChosenRelease, let receipt = EpisodeSourceCollection.receipt else { return nil }
            return await receipt.recoverNext(v, from: receipt.previousMeta, choice: choice, rank: rank)
        }, collect: rankedSources
    ), admitted() else { return nil }
    DiagnosticsLog.log("binge", "episode resolve sources settled origin=\(resolutionBudget.origin.rawValue) candidates=\(candidates.count) elapsed=\(Int(resolutionBudget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s")
    let targetSeason = v.season ?? defaultSeason
    // PRESENCE, not truthiness: `episodeNumber` is the DISPLAY helper (`episode ?? 0`), so using it here
    // made an unresolved episode indistinguishable from an explicit E0 special, and the `> 0` test then
    // dropped both. Read the optional directly and accept episode ZERO.
    let targetEpisode = v.episode
    let episodeHint = targetSeason >= 0 && (targetEpisode ?? -1) >= 0
        ? DebridEpisode(season: targetSeason, episode: targetEpisode ?? 0) : nil
    guard let selected = await iOSResolveRankedEpisodeCandidate(
        candidates, episode: episodeHint, providers: providers,
        requireInstant: preserveChosenRelease && choice.keepsInstantSource,
        continuePeer: preserveChosenRelease && choice.watchedClass == .peerToPeer,
        watchedCacheService: preserveChosenRelease ? EpisodeSourceCollection.receipt?.directNext?.currentCachedService : nil,
        deadline: resolutionBudget.candidateDeadline,
        stillCurrent: admitted
    ) else { return nil }
    let (best, url, ref) = (selected.stream, selected.url, selected.ref)
    DiagnosticsLog.log("binge", "episode resolve candidate resolved index=\(selected.index) origin=\(resolutionBudget.origin.rawValue) elapsed=\(Int(resolutionBudget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s")
    let pm = PlaybackMeta(libraryId: seriesId, videoId: v.id, type: "series",
                          name: seriesName, poster: v.thumbnail ?? fallbackPoster,
                          season: v.season, episode: v.episode)
    let title = "\(seriesName)  ·  S\(v.season ?? defaultSeason)E\(v.episodeNumber)"
    let resume: Double
    if let engine = core.engineResumeSeconds(for: pm) { resume = engine }
    else {
        guard let resolvedResume = await BoundedPreloadWorkPool.valueBeforeDeadline(resolutionBudget.admissionDeadline, operation: {
            await account.resumeOffset(for: pm)
        }) else { return nil }
        resume = resolvedResume
        guard admitted() else { return nil }
    }
    guard !Task.isCancelled, resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime),
          admitted() else { return nil }
    if ref == nil { _ = prepareTorrentStream(best) }   // fire-and-forget prime; self-terminating backoff
    return PlayerEpisodeStream(
        stream: best, url: url, meta: pm, title: title, resume: resume,
        debridRef: ref, engineAddonBase: iOSEngineAddonBase(for: best, in: groups),
        supplyingAddon: BingePickDiagnostics.supplyingAddon(of: best, in: groups, chosenAddon: sticky.addon),
        preparedAlternatives: StreamRanking.episodeAlternatives(groups, ranked: candidates, selected: best)
    )
}

/// Resolve the frozen ordered list, retaining alternate releases if the preferred NZB cannot resolve.
/// This does not reuse the outgoing episode's URL or alter its saved manual source preference.
@MainActor func iOSResolveRankedEpisodeCandidate(
    _ candidates: [CoreStream], episode: DebridEpisode?, providers: DebridProviderSnapshot? = nil,
    requireInstant: Bool = false, continuePeer: Bool = false, watchedCacheService: DebridService? = nil,
    waitForLocalUsenetNode: Bool = false,
    allowsRawTorrentFallback: (URL) -> Bool = { _ in true },
    deadline: TimeInterval? = nil, stillCurrent: () -> Bool = { true }
) async -> (stream: CoreStream, url: URL, ref: DebridPlaybackRef?, index: Int)? {
    let permitsNewJob = !continuePeer && EpisodeResolutionBudget.current?.origin == .manual
    let overallDeadline = deadline ?? EpisodeResolutionBudget.current?.candidateDeadline
        ?? (ProcessInfo.processInfo.systemUptime + 25)
    for (index, stream) in candidates.enumerated() {
        guard !Task.isCancelled, stillCurrent() else { return nil }
        let remaining = overallDeadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        let evidence = providers?.evidence(for: stream)
        if let watchedCacheService, stream.isTorrent, evidence?.service != watchedCacheService { continue }
        if continuePeer, evidence == nil {
            // A direct upgrade and an enabled raw peer need no new provider transfer.
            let direct = stream.isTorrent ? nil : stream.playableURL(isEpisode: true)
            guard !requireInstant, let url = direct ?? WatchedRelease.peerMediaURL(stream),
                  !stream.isTorrent || allowsRawTorrentFallback(url) else { continue }
            return (stream, url, nil, index)
        }
        let ref: DebridPlaybackRef?
        if stream.url == nil, episode == nil { ref = nil }
        else {
            guard let legDeadline = EpisodeResolutionBudget.candidateLegDeadline(
                overallDeadline: overallDeadline, now: ProcessInfo.processInfo.systemUptime,
                isUsenet: stream.isUsenet, remainingCandidates: candidates.count - index) else { return nil }
            ref = await BoundedPreloadWorkPool.valueBeforeDeadline(legDeadline) {
                await DebridCoordinator.shared.resolvedPlaybackRef(
                    for: stream, episode: episode, confirmedCachedHashes: evidence.map { [$0.hash] },
                    waitForLocalUsenetNode: waitForLocalUsenetNode && stream.isUsenet,
                    usenetResolveTimeout: .seconds(max(0, legDeadline - ProcessInfo.processInfo.systemUptime)),
                    providerEvidence: evidence, permitsProviderCreate: permitsNewJob && index == 0 && watchedCacheService == nil)
            } ?? nil
        }
        guard !Task.isCancelled, stillCurrent(), ProcessInfo.processInfo.systemUptime < overallDeadline else {
            ref?.nativeUsenetLease?.close()
            return nil
        }
        // A hash is safe only when the debrid resolver actually supplied a link. A cache
        // marker, an account snapshot or a resolver timeout must never open the local engine.
        if requireInstant, stream.isTorrent, ref == nil { continue }
        if ref == nil, evidence != nil { continue }
        guard let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: ref?.url,
            fallbackURL: stream.playableURL(isEpisode: true)) else { continue }
        // An offline batch may continue past a miss to a resolved link, never a new local swarm.
        if index > 0, stream.isTorrent, ref == nil, !allowsRawTorrentFallback(url) { continue }
        return (stream, url, ref, index)
    }
    return nil
}

private struct EpisodeTopOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Where the episode grid ends in the page scroll, so the pinned season strip lets go once it has passed.
private struct EpisodeBottomOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// The season poster strip's height, which the pinned copy takes over at the top of the page.
private struct SeasonStripHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Touch / Mac detail page. Loads meta through the shared engine, then presents the same cinematic
/// composition the tvOS `DetailView` uses, a full-bleed backdrop from `meta.background` with a dark
/// gradient scrim, the hero (logo or title, year · runtime · genres · rating, synopsis) over it, a
/// Play / Watch action, and the source list styled as surface cards. Series show a season selector and
/// an episode list; tapping an episode pushes its own per-episode source-list screen (`iOSEpisodeStreams`)
/// with the full ranked sources + Quality picker, mirroring the tvOS `CoreEpisodeStreams` flow.
///
/// The PRESENTATION mirrors tvOS, and playback is now primed like tvOS too: before launching the
/// player, every play path wires the engine Player and (for torrents) creates the torrent on the
/// embedded server, and carries the stream's `requestHeaders` through to the player. tvOS-only
/// SwiftUI API is gated with `#if os(tvOS)`; this compiles on iOS 16 and
/// macOS.
struct iOSDetailView: View {
    @Environment(\.manualMovieSources) private var manualMovieSources
    @State private var jumpedToMovieSources = false
    @Environment(\.cinemaCompactBottomInset) private var compactBottomInset
    @Environment(\.liveChannelPage) private var liveChannelPage
    @ObservedObject private var liveProtection = LiveTVPreferences.shared
    let id: String
    let type: String
    let title: String
    /// Seed art carried from the hub card that pushed this detail, so the hero never blanks while
    /// (or if) Cinemeta meta is nil. A brand-new/unreleased title (`tt` at TMDB but not yet in Cinemeta)
    /// loads with meta=nil, which used to leave the hero empty; threading the card's already-resolved
    /// backdrop/logo (catalog background, else metahub-by-tt, else poster) keeps it populated. Defaults
    /// to nil so the existing non-hub call sites (search / live / similar) keep compiling unchanged.
    var seedBackdrop: String? = nil
    var seedLogo: String? = nil
    /// Shell quick views may request the normal detail Play action after authoritative metadata (and, for a
    /// movie, its settled ranked source set) is resident. Kept false by default so every existing route is
    /// unchanged; this never invents a URL or bypasses the detail/source-selection path.
    var autoPlayOnAppear: Bool = false
    var randomPickPlayIntent: RandomPickPlayIntent? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    /// Navigation-carried Trakt offset. It is consumed by the first content play only.
    var initialResumeSeconds: Double? = nil
    var initialResumeFromLink = false
    var initialVideoID: String? = nil
    var initialTraktSessionID: TraktSessionID? = nil
    var initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil
    var initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil
    /// The episode a VortX link names by its numbers. Once the title's own videos load it becomes this page's exact
    /// starting episode (never moved on to the next unwatched one), with the link's time as its start.
    var linkEpisode: VortXLink.Episode? = nil
    @State private var resumeHintOpenedAt = Date()

    // BEGIN RANDOM PICK EPISODE STATE
    @State private var randomEpisodeSession = RandomPickPolicy.Session()
    @State private var randomEpisodeShuffle: EpisodeShuffleAdmission?
    @State private var randomEpisodeUnavailable = false
    @State private var randomEpisodePreview: RandomPickPolicy.Ticket?
    @State private var randomEpisodeAccess: RandomPickUIAccess?
    @State private var randomEpisodeSource: RandomPickPolicy.EpisodeSource?
    @State private var randomEpisodeRoute: RandomPickEpisodeRoute?
    // END RANDOM PICK EPISODE STATE
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @Environment(\.watchPartyPage) private var watchPartyPage
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @EnvironmentObject private var profiles: ProfileStore   // per-profile watched set + episode progress
    @ObservedObject private var pinStore = SourcePinStore.shared   // pinned source floats to top + badges/menu (#15)
    @ObservedObject private var debridKeys = DebridKeys.shared
    @ObservedObject private var l10n = LocalizedMetadataStore.shared   // localized detail title/logo override
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared
    /// Observed so the episode ticks repaint when an async Trakt shadow pull lands while this page is open.
    /// The Trakt episode mirror is read synchronously from a non-observable cache, so without this the page
    /// would show the pre-pull state until some unrelated event happened to re-evaluate it. WatchedIndex
    /// republishes nothing when the set is unchanged and never rebuilds during playback, so this costs
    /// nothing in the steady state.
    @ObservedObject private var watchedIndex = WatchedIndex.shared
    // #44: the in-hero auto-play trailer is skipped when the user prefers reduced motion (the hero then
    // stays a still backdrop). Read here so the hero composition can gate the clip overlay.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.browseDecorations) private var decorations
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif
    // Circular in-hero back chevron dismisses this pushed detail (the cinematic-media chrome, in place of
    // the plain system nav-bar back on iOS). On Mac the existing .macBackAffordance() still supplies Esc / Cmd-[.
    @Environment(\.dismiss) private var dismiss

    private var detailTarget: LibraryWatchedMutationPolicy.DetailTarget {
        // A recovered route (for example tmdb -> tt) must mutate the exact resident title the
        // viewer sees. Before a meta is resident the route remains only a fail-closed fallback.
        LibraryWatchedMutationPolicy.renderedDetailTarget(
            routeID: metaRequestID, routeType: effectiveType,
            residentID: meta?.id, residentType: meta?.type)
    }

    /// A remote Continue Watching offer remains readable only while its exact Trakt credential session is
    /// current. Detail views can stay mounted across sign-out, so this check belongs at every use site.
    private var validInitialResumeSeconds: Double? {
        guard initialTraktNextEpisodeOffer?.isCurrent() != false else { return nil }
        guard initialContinueWatchingIntent?.isCurrent() != false else { return nil }
        guard newerPlaybackVideoID == nil else { return nil }
        guard initialTraktSessionID == nil || TraktAuth.storedSessionID == initialTraktSessionID else { return nil }
        return initialResumeSeconds
    }

    private var validInitialVideoID: String? {
        guard initialTraktNextEpisodeOffer?.isCurrent() != false else { return nil }
        guard initialContinueWatchingIntent?.isCurrent() != false else { return nil }
        guard newerPlaybackVideoID == nil else { return nil }
        guard initialTraktSessionID == nil || TraktAuth.storedSessionID == initialTraktSessionID else { return nil }
        return initialVideoID ?? linkEpisodeVideoID
    }

    /// The linked episode's video in this title, found by season and episode number once the videos have loaded.
    private var linkEpisodeVideoID: String? {
        guard let linkEpisode, let videos = meta?.videos else { return nil }
        let rows = videos.map { VortXLink.EpisodeRow(id: $0.id, season: $0.season, episode: $0.episode) }
        return VortXLink.videoID(for: linkEpisode, in: rows)
    }

    private var newerPlaybackVideoID: String? {
        let entry = LastStreamStore.entry(for: meta?.id ?? metaRequestID, profileID: profiles.activeID)
        return DetailEpisodeTargetPolicy.newerPlaybackID(
            videoID: entry?.videoId, savedAt: entry?.savedAt, openedAt: resumeHintOpenedAt)
    }

    /// The pin context for this title - a movie pin or a show pin, both keyed by the meta id. The
    /// resolved pin feeds `StreamRanking` (auto-pick + list order) and the per-row pin menu/badge.
    /// The AUTHORITATIVE type for the STREAM request + the series/movie render branch: the loaded meta's type
    /// once resident, else the incoming `type`. The Collections/Trending HUB passes a TMDB /movie-vs-/tv GUESS
    /// as `type` (TMDBClient), which for TV-movies / mini-series / anime disagrees with the type stream add-ons
    /// index the title under - so a type-scoped stream request matched no add-on ("No sources found" from the
    /// hub, while the same title worked from an add-on catalog whose card carries the engine's authoritative
    /// type). Keying off meta.type fixes both directions; the fallback to `type` keeps behavior unchanged until
    /// meta loads.
    private var effectiveType: String {
        if liveChannelPage?.provider != nil { return type }
        if let t = meta?.type, !t.isEmpty { return t }
        return type
    }

    private var pinContext: SourcePinContext { SourcePinContext(metaId: id, isSeries: effectiveType == "series") }

    // MARK: Metadata recovery

    private var metaRequestID: String { recoveredIMDbID ?? id }

    private var currentMetaResolution: DetailMetaRecoveryPolicy.Resolution? {
        core.detailMetaResolution(for: metaRequestID)
    }

    private var canonicalReadyMetaTarget: (id: String, type: String)? {
        guard !metaRequestID.hasPrefix("tt"),
              let target = core.canonicalReadyMetaTarget(for: metaRequestID) else { return nil }
        return target
    }

    private var metaIsTerminalOrStalled: Bool {
        currentMetaResolution == .unresolved || metaWatchdogExpired
    }

    private var metaWatchdogTaskID: String {
        "\(metaRequestID)#\(metaAttempt)"
    }

    private var metaRecoveryTaskID: String {
        "\(metaRequestID)#\(metaAttempt)#\(currentMetaResolution?.rawValue ?? "none")#\(metaWatchdogExpired)"
    }

    private func runMetaWatchdog(requestID: String, attempt: Int) async {
        guard !LiveTypes.contains(type) else { return }
        metaWatchdogExpired = false
        guard meta == nil else { return }
        try? await Task.sleep(for: .seconds(Self.metaWatchdogSeconds))
        guard !Task.isCancelled,
              requestID == metaRequestID,
              attempt == metaAttempt,
              meta == nil else { return }
        VXProbe.log(
            "detail",
            "meta watchdog expired id=\(VXProbeRedaction.identityToken(requestID))"
        )
        metaWatchdogExpired = true
    }

    private func recoverMetaIfNeeded() async {
        guard !LiveTypes.contains(type),
              meta == nil,
              !metaRequestID.hasPrefix("tt"),
              !metaRecoveryAttempted else { return }

        metaRecoveryAttempted = true
        if let target = canonicalReadyMetaTarget {
            adoptRecoveredIMDbID(target.id, requestType: target.type)
            return
        }

        guard metaIsTerminalOrStalled else {
            metaRecoveryAttempted = false
            return
        }

        metaRecoveryInFlight = true
        defer { metaRecoveryInFlight = false }
        let rawID = id
        let requestType = effectiveType
        // RE-ARM ON A PRE-NETWORK CANCEL (twin of the tvOS fix). `metaRecoveryAttempted` is the
        // one-attempt-per-page latch the terminal page reads, and it is claimed BEFORE the lookup. This task
        // is keyed on `metaRecoveryTaskID`, so an engine republish that moves the resolution cancels and
        // restarts it - and the restart used to find the latch consumed and bail with no lookup having ever
        // completed. Hand the latch back when the attempt is cancelled before it answered; a completed
        // attempt keeps it, so the one-attempt rule and Try Again behave exactly as before.
        var lookupCompleted = false
        defer { if !lookupCompleted && Task.isCancelled { metaRecoveryAttempted = false } }

        let resolved = await TMDBClient.imdbID(forCatalogID: rawID, type: requestType)
        guard !Task.isCancelled else { return }
        lookupCompleted = true

        guard let imdb = resolved, imdb != rawID else {
            VXProbe.log(
                "detail",
                "meta recovery unresolved id=\(VXProbeRedaction.identityToken(rawID))"
            )
            return
        }

        VXProbe.log(
            "detail",
            "meta recovery mapped catalog=\(VXProbeRedaction.identityToken(rawID)) request=\(VXProbeRedaction.identityToken(imdb))"
        )
        adoptRecoveredIMDbID(imdb, requestType: requestType)
    }

    private func adoptRecoveredIMDbID(_ imdb: String, requestType: String) {
        recoveredIMDbID = imdb
        metaWatchdogExpired = false
        // The page can still describe the original catalogue entry. Submit the mapped
        // type and ID together so a second load doesn't cancel the first one.
        if requestType == "movie", imdb.hasPrefix("tt"), liveChannelPage == nil {
            sourcesOwner = NativeDownloadOwner()
            core.loadMeta(type: requestType, id: imdb, streamType: requestType, streamId: imdb)
        } else {
            core.loadMeta(type: requestType, id: imdb)
            if requestType != "series" { loadMovieStreamsIfNeeded() }
        }
        loadCredits()
        loadCollection()
        loadRatings()
        loadWatchProviders()
        loadReleaseDates()
        loadSimilarFallback()
    }

    /// The terminal state for a catalog id nothing can resolve. This surface received the recovery machinery
    /// but never a terminal STATE, so when recovery ran out of options the page sat on its skeleton hero
    /// forever with no way out: no message, no retry, just a permanent load. tvOS has shown a
    /// "Details unavailable" page with a Try Again button since the recovery work landed; this is its twin.
    ///
    /// DELIBERATELY NARROWER THAN tvOS: it never fires for a `tt` id. tvOS routes an unresolvable IMDb id
    /// through a metahub placeholder page before this state, while this surface renders the hero and the
    /// source list straight from the raw id, so a brand-new title Cinemeta has no meta for still plays here.
    /// Claiming "unavailable" for those would take away a page that works today.
    private var metaUnavailable: Bool {
        !LiveTypes.contains(type)
            && meta == nil
            && !metaRequestID.hasPrefix("tt")
            && metaIsTerminalOrStalled
            && metaRecoveryAttempted
            && !metaRecoveryInFlight
    }

    /// Same wording as the tvOS page, laid out for touch: centered in the viewport with the standard screen
    /// margins and the shared primary button, so it reads as part of this surface rather than a ported panel.
    private var metaUnavailableScreen: some View {
        VStack(spacing: Theme.Space.lg) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(Theme.Palette.accent)
            Text("Details unavailable")
                .font(Theme.Typography.screenTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text("This catalog item could not be matched to metadata your installed add-ons can load.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: Theme.Space.contentColumn)
            Button("Try Again") { retryMeta() }
                .buttonStyle(PrimaryActionStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    /// Re-arm every recovery latch and ask the engine for the ORIGINAL route id again (not the recovered
    /// one), so Try Again is a genuine second attempt rather than a repeat of the failed lookup. Twin of the
    /// tvOS `retryMeta`; `metaAttempt` re-keys both the watchdog and the recovery task.
    private func retryMeta() {
        recoveredIMDbID = nil
        metaRecoveryAttempted = false
        metaRecoveryInFlight = false
        metaWatchdogExpired = false
        metaAttempt &+= 1
        guard liveChannelPage?.isCurrent != false else { return }
        if let provider = liveChannelPage?.provider {
            core.loadMeta(type: type, id: id, streamType: type, streamId: id, liveProvider: provider)
            return
        }
        core.loadMeta(type: type, id: id)
        if type != "series" { loadMovieStreamsIfNeeded() }
    }

    /// True for series AND for a COLLECTION/franchise meta: a non-series meta that carries MULTIPLE entries
    /// as videos[] (e.g. TVDB collections via AIOmetadata). >1 video distinguishes it from a normal movie
    /// (which has 0-1). Render those as an episodic list so the entries show, instead of trying to stream the
    /// collection id itself (which has no sources -> the "one entry, can't find sources" report, #102).
    /// Live/EPG schedules are excluded (they use videos[] as a now/next schedule, not a playable list).
    private var isEpisodic: Bool {
        if effectiveType == "series" { return true }
        if let vids = meta?.videos, vids.count > 1, meta?.behaviorHints?.hasScheduledVideos != true { return true }
        return false
    }
    private var sourcePin: ResolvedPin? { pinStore.effectivePin(pinContext) }
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    @AppStorage("vortx.spoilerBlur") private var spoilerBlur = true   // blur unwatched episode thumbnails to avoid spoilers
    // Spoiler-safe mode (SourcePreferences.spoilerSafeKey): veil an UNWATCHED episode's art + synopsis on the
    // episode list until the viewer reveals it. Observed via @AppStorage on the same flat key SourcePreferences
    // persists, so a later Settings toggle redraws this view. `revealedEpisodeIds` is a session-only reveal set
    // (read-only against the watch state, never a watch write), so revealing an episode never marks it watched.
    @AppStorage("vortx.detail.spoilerSafe") private var spoilerSafe = true
    @State private var revealedEpisodeIds: Set<String> = []

    // A SINGLE presentation slot drives every full-screen cover (player OR trailer). On macOS the
    // `platformFullScreenPlayerCover(item:)` calls become a `.sheet(item:)`, and two sheets attached to
    // the same view shadow each other, so tapping Watch could fail to present the player at all.
    // Driving both from one enum-typed item guarantees exactly one cover is ever attached, so Watch
    // always presents reliably. The player-cover variant sizes its content to fill the macOS window.
    @State private var presentation: Presentation?
    @State private var preparation = PlaybackPreparationState()
    private var preparing: Bool { preparation.isActive }
    @State private var autoPlayConsumed = false
    @State private var autoPlayEpisode: CoreVideo?
    @State private var supplementalChoice: SupplementalEpisodeChoices.Selection?
    /// Owns the explicit Cinema Quick Watch source-resolution task. It is cancelled when this route leaves
    /// the screen or its account/profile scope changes; an already accepted `presentation` is never cancelled
    /// merely because the detail view is covered by the player.
    @State private var quickWatchTask: Task<Void, Never>?
    @State private var randomPickSourceReceipt: SourceListModel.PlaybackReceipt?
    @State private var quickWatchRouteGeneration = 0
    @State private var trackerPlaybackTask: Task<Void, Never>?
    @State private var moviePlaybackMessage: String?
    @State private var cinemaIntro: CinemaIntroSession?
    @FocusState private var movieWatchFocused: Bool
    @State private var retryServerSelection: UUID?
    @StateObject private var movieFiles = MovieFileChooser()
    /// The TorBox waits this page began for tapped NZB rows; leaving the page stops them and keeps the jobs.
    @State private var torBoxWaits = TorBoxUsenetWaitPage()
    @State private var launchEnginePreference: PlayerEngineRouter.Override? = nil
    @State private var initialResumeGate = OneShotResumeAdmissionGate<TraktSessionID>()
    @State private var downloadPicker: DownloadPickerRequest?   // pre-download quality picker payload (#30 follow-up)
    /// Owns the source-list assembly + ranking OFF the SwiftUI render path (snapshot -> merge -> rank
    /// off-main -> publish once, coalesced at ~250 ms). The body reads only its published output, so a
    /// CoreBridge revision storm during source search no longer rebuilds a 1000+ stream list per body
    /// eval (the Mac force-quit / dead-keyboard root cause). Serves BOTH the movie and the live page
    /// (a screen is one or the other; rankedGroups ignores continuity, so the group order is shared).
    @StateObject private var sourceList = SourceListModel()
    /// The account owner of the device when this page requested its sources. The listed addresses and headers
    /// were resolved for it, so a download from the list belongs to it and starts nothing once another owner
    /// took the device.
    @State private var sourcesOwner = NativeDownloadOwner()
    @State private var season = 1
    @State private var didApplySeason = false   // once the initial-season hint lands (or the user taps a season), stop re-applying it
    @State private var episodeTopOffset: CGFloat = .greatestFiniteMagnitude
    @State private var episodeBottomOffset: CGFloat = .greatestFiniteMagnitude
    @State private var seasonStripHeight: CGFloat = 0
    @State private var sourceRefreshDebounce: Task<Void, Never>? = nil
    private static let sourceRefreshDebounceMs = 400     // trailing settle for the movie/live add-on load storm
    // Debrid cache AWARENESS for the movie/live source list: which raw torrents the user's debrid account
    // has cached, so they badge + rank up. Empty (zero badges, ranking unchanged) with no debrid key.
    @StateObject private var debridCache = DebridCacheAwareness()
    // TorBox search-as-a-source (gated on a TorBox key): extra usenet + torrent sources from the public
    // TorBox search index, merged into the list. Empty (list unchanged) with no TorBox key.
    @StateObject private var torboxSearch = TorBoxSearchSource()
    // Community source index ("Singularity"): the SERVE half. Merges corroborated pooled sources when the
    // per-profile Singularity toggle is ON and the user is signed in (empty otherwise). The HOARD half is a
    // fire-and-forget contribution keyed off the same assembled groups; both are gated + fail-soft inside
    // `SourceIndexClient`, so the source list is unchanged unless the user opted in.
    @StateObject private var sourceIndex = SourceIndexServeSource()
    // Media servers (Plex/Jellyfin/Emby): resolves this movie on the user's connected servers and merges the
    // direct-play hits as their own tier. Empty (list unchanged) with no server connected (dormant).
    @StateObject private var mediaServers = MediaServerSource()
    #if !os(tvOS)
    @ObservedObject private var downloads = DownloadStore.shared   // offline-download state for the hero "Download" affordance (#30)
    @State private var downloadLaunchID: UUID?
    // Batch episode downloads (#119): the coordinator publishes the walk's status/summary; the two
    // selection vars drive the episode multi-select mode (chosen over a from/to range sheet because it
    // reuses the existing chip + row idiom, covers arbitrary picks AND ranges, and "whole season" is one
    // tap via Download Season / Select Season). Selection survives a season-chip switch on purpose, so a
    // pick can span seasons.
    @ObservedObject private var batch = BatchDownloadCoordinator.shared
    @State private var selectingEpisodes = false
    @State private var selectedEpisodeIds: Set<String> = []
    #endif
    @State private var torrentPrime: Task<Void, Never>?  // outstanding torrent /create retry loop, cancelled on disappear / new pick
    @State private var similarItems: [MetaPreview] = []
    @State private var similarViewer: RecommendationFeedback.Viewer?
    @State private var similarTitle: String?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    private var detailOptions: DetailPresentation { feedback.detailOptions }
    @State private var detailSeason: DetailSeasonSelection?
    @State private var recommendationNotice: RecommendationNotice?
    /// The title's trailers, featurettes, clips and behind-the-scenes videos (Trailers & Extras).
    private struct VideoKey: Equatable {
        let id, type: String
    }
    private var videoKey: VideoKey? {
        guard !LiveTypes.contains(type), !LiveTypes.contains(effectiveType) else { return nil }
        return VideoKey(id: metaRequestID, type: effectiveType)
    }
    @State private var extras: (key: VideoKey, videos: [TMDBClient.TitleVideo])?
    /// Franchise/collection this movie belongs to (TMDB belongs_to_collection -> parts, in release order),
    /// rendered as the "Part of the … Collection" rail. Nil for a standalone film / series / any miss, which
    /// hides the row. `collectionKey` de-dupes the fetch per imdb id.
    @State private var collection: TMDBClient.CollectionResult?
    @State private var collectionKey: String?
    @State private var tripCollection: (viewer: DownloadTripViewer, films: [DownloadTripList.Film])?
    /// The current movie's RELEASE-order neighbors inside its TMDB collection (previous/next by
    /// release date — explicitly NOT narrative order), from the SAME keyed/fenced fetch as
    /// `collection`. Movies only; nil hides the rail. Each pushed detail page owns its own state,
    /// so a stale rail cannot cross titles.
    @State private var collectionNeighbors: (previous: MetaPreview?, next: MetaPreview?)?
    /// Cast & Crew disclosure: the full cast rail shows by default (#10, owner wants who-played-who with
    /// photos visible); the "Cast & Crew" button can still fold it away to declutter, animating
    /// transform/opacity only.
    @State private var castExpanded = true
    @State private var mdbRatings: MDBListRatings?
    @State private var ratingsKey: RatingRequestKey?
    @State private var ratingsTask: Task<Void, Never>?
    @State private var ratingsGeneration: UUID?
    /// Full cast with who-played-who + headshots (TMDB credits via the keyless edge), rendered as the
    /// horizontally scrollable cast rail. The meta's plain name list is the fallback so the rail never
    /// blanks without TMDB. `creditsKey` de-dupes the fetch per imdb id.
    @State private var castMembers: [TMDBClient.CastMember] = []
    @State private var castMatchRoute: CastMatchRoute?
    @State private var creditsKey: String?
    @State private var creditsViewer: RecommendationFeedback.Viewer?
    /// TMDB's overview for this title, used when the engine meta carries no description (a hub-seeded
    /// tt id not yet in Cinemeta loads meta=nil, which used to leave the synopsis empty).
    @State private var fallbackOverview: String?
    @State private var watchAvail: TMDBClient.WatchAvailability?
    @State private var financials: (id: String, values: TMDBClient.Financials)?
    @State private var releaseDates: TMDBClient.ReleaseDates?   // theatrical + digital, TMDB-fetched (movies only)
    @AppStorage("vortx.detail.showFinancials") private var showFinancials = true   // budget + box office on movie detail (movies only, needs a TMDB key)
    /// A detail page can survive a title or viewer change. Never display a late
    /// manual-button lookup under the next route, even for one render.
    private struct TrailerLookup: Equatable {
        let id: String
        let type: String
        let profile: UUID?
        let account: UInt64
    }
    @State private var fallbackTrailer: (lookup: TrailerLookup, id: String)?
    @State private var preferredTrailer: (lookup: TrailerLookup, id: String)?
    /// A6: transient "trailer is preparing" notice for the rare both-paths-out case (no full YouTube trailer
    /// AND no /clip): a small auto-dismissing capsule over the hero, never the full source-error screen.
    @State private var manualTrailerTask: Task<Void, Never>?
    @State private var trailerNotice = false
    @State private var trailerNoticeTask: Task<Void, Never>?
    /// Dynamic dominant-color backdrop: the page art's average color (PosterImageLoader.averageColor),
    /// washed into the page background BELOW the hero band so the whole detail page carries the title's
    /// palette instead of flat canvas. nil (no art / not computed) keeps today's canvas exactly.
    @State private var dominantTint: Color?
    @State private var recoveredIMDbID: String?
    @State private var metaRecoveryAttempted = false
    @State private var metaRecoveryInFlight = false
    @State private var metaWatchdogExpired = false
    @State private var metaAttempt = 0
    private static let metaWatchdogSeconds = 12
    /// "Also available in" language chips (P1, community-subtitle system): the union of the languages
    /// PARSED from this title's loaded stream names and the crowd-sourced language index, so a user can
    /// tell at a glance whether e.g. a K-drama is available in English before opening a source. Codes only;
    /// gated on `features.languageIndex` and rendered only when non-empty. `langChipsKey` de-dupes the
    /// compute per title/episode set.
    @State private var langChips: [(code: String, label: String)] = []
    @State private var langChipsKey: (String, PlaybackMutationTarget, MetaLoadTarget, [String], [String])?
    @State private var langChipsDebounce: Task<Void, Never>? = nil
    private static let langChipsDebounceMs = 400   // settle window before the off-main name/regex parse, mirrors coalesceMs intent

    /// The one thing presented full-screen at a time: a resolved player stream or the trailer. Both play
    /// in place, with a host player available for a trailer that cannot play to the end.
    private enum Presentation: Identifiable {
        case player(PlayerLaunch)
        case privatePlayback(PrivatePlaybackSession)
        case trailer(TrailerLaunch)
        var requiresVacancy: Bool { if case .trailer = self { true } else { false } }
        var id: String {
            switch self {
            case .privatePlayback(let session): "private-\(session.id)"
            case .player(let l): "player-\(l.id)"
            case .trailer(let launch): "trailer-\(launch.id)"
            }
        }
    }

    /// A resolved stream ready to hand to PlayerScreen (Identifiable so the cover can drive it).
    struct PlayerLaunch: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
        let headers: [String: String]?       // behaviorHints.proxyHeaders, carried through to the player
        let resume: Double
        let meta: PlaybackMeta
        var trackerResume: AcceptedTrackerResume? = nil
        /// Quality signature + torrent flag of the launching stream, recorded into LastStreamStore on
        /// playback start (CW direct-resume + quality-continuity parity with tvOS).
        var qualityText: String? = nil
        /// The launching stream's release group (behaviorHints.bingeGroup), recorded so a CW resume's
        /// prev/next keeps the same release across episodes (binge continuity).
        var bingeGroup: String? = nil
        var isTorrent: Bool = false
        /// When this launch resolved a NATIVE debrid link, the provenance to reresolve a fresh link on a
        /// later Continue-Watching resume (recorded into LastStreamStore on play). nil for torrent/direct.
        var debridRef: DebridPlaybackRef? = nil
        var sourceStream: CoreStream? = nil
        var sourceAddon: String? = nil
        var sourceInstallation: String? = nil
        /// Set only after the presenter synchronously dispatches an exact episode engine load.
        var enginePlayerVideoId: String? = nil
        /// One-launch engine choice from the detail/source surface. nil keeps the persisted automatic route;
        /// this value is never written back to Settings.
        var enginePreference: PlayerEngineRouter.Override? = nil
        /// True when the user explicitly chose this exact source (a tapped source-list row / quality pick),
        /// false for an auto-pick (Watch Now / Continue-Watching resume). The player honors an explicit
        /// pick on a start-timeout (retry in place) instead of silently hopping to a lower-quality source.
        var wasExplicitPick: Bool = false
        /// Frozen at the ordinary source-admission handoff, never re-read from a later Detail intent.
        var playbackQueueToken: PlaybackTitleQueue.Token? = nil
        var seriesMixLaunch: SeriesMixStart.Launch? = nil
        var downloadedPlayback: AppleDownloadedPlayback? = nil
        var liveNavigation: LiveChannelNavigation? = nil

        static func downloaded(_ playback: AppleDownloadedPlayback, resume: Double) -> Self {
            .init(url: playback.url, title: playback.record.displayTitle, headers: nil,
                  resume: resume, meta: playback.record.playbackMeta,
                  qualityText: playback.record.qualityText, isTorrent: false, wasExplicitPick: true,
                  downloadedPlayback: playback)
        }
    }

    typealias TrailerLaunch = ManualTrailerLaunch

    /// When the language catalogue is slow, keep the title's own trailer usable.
    @MainActor static func preferredManualID(id: String, type: String) async -> String? {
        let languages = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
        guard !languages.isEmpty else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                let pick = await TMDBClient.preferredTrailerPick(metaID: id, type: type, preferredLanguages: languages)
                return pick.matchedPreferred ? TrailerRequest.videoID(pick.key) : nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Only the general Trailer action may substitute another official cut.
    /// Extras and trailer rows keep the viewer's exact selection.
    @MainActor static func resolveManualTrailer(
        title: String, videoID: String?,
        page: (id: String, type: String, localized: Bool)? = nil,
        row: CoreStream? = nil, current: @MainActor () -> Bool
    ) async -> TrailerLaunch? {
        guard current() else { return nil }
        let started = Date()
        let yt = TrailerRequest.videoID(videoID)
        if let page {
            let clip = await DirectTrailerSource.shared.clip(id: page.id, type: page.type,
                                                            languages: TMDBClient.preferredTrailerLanguages,
                                                            hasLocalized: page.localized)
            guard current() else { return nil }
            if let clip {
                DirectTrailerSource.report(clip, since: started)
                return TrailerLaunch(title: title, source: .player(clip.picture, audio: clip.sound),
                                     fallback: yt.map(TrailerLaunch.Source.embed))
            }
        }
        if let yt, let pair = await YouTubeDirectResolver.resolve(videoID: yt, maxHeight: 1080) {
            guard current() else { return nil }
            let result = await TrailerLaunch.checked(title: title, url: pair.videoURL, audio: pair.audioURL,
                                                     videoID: yt, sameVideo: true, current: current)
            guard current(), let result else { return nil }
            if case .embed = result.source {
                DirectTrailerSource.report("youtube", height: pair.height, seconds: pair.seconds, opening: "embed", since: started)
            } else {
                DirectTrailerSource.report("youtube", height: pair.height, seconds: pair.seconds, opening: "whole", since: started)
            }
            return result
        }
        guard current() else { return nil }
        let lang = TMDBClient.trailerLanguageBaseCode
        if let row {
            let server = row.youTubeTrailerWorkerURL(languageCode: lang)
            guard let url = server ?? row.playableURL else {
                DirectTrailerSource.report("none", since: started)
                return nil
            }
            DirectTrailerSource.report(server == nil ? "addon" : "server", since: started)
            return TrailerLaunch(title: title, source: .player(url, audio: nil), fallback: yt.map(TrailerLaunch.Source.embed))
        }
        guard let yt else {
            DirectTrailerSource.report("none", since: started)
            return nil
        }
        let request = TrailerRequest(title: title, youTubeID: yt, directURL: nil)
        if let url = request.nativeFullTrailerURL(languageCode: lang) {
            DirectTrailerSource.report("server", since: started)
            return TrailerLaunch(title: title, source: .player(url, audio: nil), fallback: .embed(yt))
        }
        DirectTrailerSource.report("youtube", opening: "embed", since: started)
        return TrailerLaunch(title: title, source: .embed(yt))
    }

    @MainActor static func resolveTrailerLaunch(for stream: CoreStream, title: String,
                                                current: @MainActor () -> Bool) async -> TrailerLaunch? {
        await resolveManualTrailer(title: title, videoID: stream.youTubeTrailerID, row: stream, current: current)
    }

    private func presentTrailer(_ launch: TrailerLaunch) {
        presentation = .trailer(launch)
    }

    /// The LIVE page's fixed artwork band (the VOD hero scales with the viewport via `heroBandHeight`).
    private var backdropHeight: CGFloat {
        #if os(macOS)
        return 560
        #else
        return 320
        #endif
    }

    /// The cinematic VOD hero band: 78% on phone portrait, 60% on tablet/landscape and a bounded
    /// 72% of the Mac window, clamped so a short window still shows
    /// the action row without scrolling. Kept a fixed-per-layout (not aspect-ratio) band because the
    /// hero overlays a text block that an aspectRatio would fight on narrow windows.
    private func heroBandHeight(width: CGFloat, viewport: CGFloat) -> CGFloat {
        #if os(macOS)
        // Keep the first screen cinematic while leaving a useful preview of the next section. The banner
        // now scrolls with the page, so episodes and sources can use the entire viewport after it moves away.
        guard viewport > 0 else { return 620 }
        let reservedForContent: CGFloat = 320
        let band = min(1000, min(viewport * 0.72, viewport - reservedForContent))
        return max(280, band)
        #else
        return SourcePresentationPolicy.mobileHeroHeight(width: width, viewport: viewport)
        #endif
    }

    /// Hero primary-CTA width cap: iPhone stays edge-to-edge (minus margins), iPad caps at 760; the Mac
    /// caps near a comfortable button width so the primary Play doesn't span the whole window (#6).
    private var heroCtaMaxWidth: CGFloat {
        #if os(macOS)
        return 400
        #else
        return 760
        #endif
    }

    // #279: opaque helpers still expose their nested generic metadata at runtime. Erase selected
    // stable section roots to bound that expansion; state and lifecycle stay owned by this detail.
    private var detailScene: AnyView {
        // A GeometryReader gives us the EXACT viewport width to HARD-cap the content column with
        // `.frame(width:)`. `maxWidth: .infinity` only sets an upper bound; it does not stop a child
        // whose intrinsic width exceeds the screen (the hero's single-line metaRow / action button row on
        // a narrow iPhone) from stretching the ZStack wider than the viewport, which then renders with a
        // negative leading origin and clipped every hero element off the left edge. A concrete width can't
        // be exceeded, so the column (and hero) stay pinned to the screen. macOS was wide enough to never
        // overflow, which is why this only bit iOS.
        AnyView(GeometryReader { geo in
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                // Terminal metadata failure short-circuits the whole page (both scroll models): there is no
                // title, no art and no source path to render, so the skeleton would just spin forever.
                if metaUnavailable {
                    metaUnavailableScreen.frame(width: geo.size.width, height: geo.size.height)
                } else {
                    #if os(macOS)
                    // macOS pinned-hero scroll model: for a VOD / series page, the cinematic banner is a FIXED
                    // layer and only the content beneath (action row, synopsis, credits, and the episode / source
                    // list) scrolls, as its own independent region. This is a fixed hero LAYER + an inner
                    // ScrollView, NEVER a scroll section-header pin (that mechanism triggered the
                    // NSToolbar/section-header crash class banned in architecture.md). Live keeps the single
                    // scroll (its backdrop is a short fixed band, not a near-fullscreen hero).
                    if LiveTypes.contains(type) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: Theme.Space.lg) { livePage }
                                .padding(.bottom, Theme.Space.xl)
                                .frame(width: geo.size.width, alignment: .leading)
                        }
                    } else {
                        macDetailBody(geo: geo, proxy: proxy)
                    }
                    #else
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.lg) {
                            // Live (tv / channel / events) gets its own stripped-down page BEFORE the movie
                            // fallback: backdrop + name + LIVE badge + the channel's source list, with no VOD
                            // chrome (no trailer chip, no movie synopsis framing, no skip/chapter UI). It still
                            // builds the player launch with the meta `type` preserved so the player's live path
                            // engages (see PlayerScreen + MPVMetalViewController.configureLiveMode).
                            if LiveTypes.contains(type) {
                                AnyView(livePage)
                            } else {
                                // The Sources action in the hero row scrolls to this anchor.
                                hero(width: geo.size.width, height: geo.size.height) { withAnimation { proxy.scrollTo(Self.sourcesAnchor, anchor: .top) } }
                                // #9: on a wide iPad/Mac window keep the hero full-bleed but cap the
                                // source-heavy content to a readable column and center it (long lines hurt
                                // readability). iPhone (and any narrow width) stays full-width as before.
                                // The phone resolves both branches' metadata even when only one is visible.
                                // Bound each before they join, leaving episode construction inside the freeze.
                                if isEpisodic {
                                    PlaybackCoveredFreeze(isSuspended: episodeSectionSuspended) {
                                        AnyView(episodeList(viewportWidth: geo.size.width, pageProxy: proxy))
                                    }
                                    .equatable()
                                } else {
                                    AnyView(sourceSection.id(Self.sourcesAnchor)
                                        .frame(maxWidth: geo.size.width > Theme.Space.wideLayoutMinWidth ? Theme.Space.contentColumn : .infinity)
                                        .frame(maxWidth: .infinity))
                                }
                                AnyView(orderedDetailSections)
                            }
                        }
                        .padding(.bottom, Theme.Space.xl)
                        .frame(width: geo.size.width, alignment: .leading)
                    }
                    .coordinateSpace(name: Self.detailScrollSpace)
                    #endif
                }
                #if !os(tvOS)
                if hasLongEpisodeList && showEpisodeScrollToTop {
                    Button {
                        withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                            if wideDetailLayout, seasonStripHeight > 0 {
                                proxy.scrollTo(Self.seasonStripAnchor, anchor: .top)
                            } else {
                                proxy.scrollTo(Self.episodesTopAnchor, anchor: .top)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .frame(width: 48, height: 48)
                            .vortxGlassDisc()
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scroll to top")
                    .accessibilityHint("Moves to the first episode in the selected season")
                    .padding(.trailing, Theme.Space.md)
                    .padding(.bottom, Theme.Space.md)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.9)))
                }
                #endif
                }
                .overlay(alignment: .top) { pinnedSeasonStrip(proxy: proxy) }
                .task(id: manualMovieSources == id && meta?.id == id && !isEpisodic) {
                    guard manualMovieSources == id, meta?.id == id, effectiveType == "movie",
                          !isEpisodic, !jumpedToMovieSources, initialContinueWatchingIntent?.isCurrent() != false else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    jumpedToMovieSources = true
                    proxy.scrollTo(Self.sourcesAnchor, anchor: .top)
                }
                #if !os(tvOS)
                .supplementalEpisodeDestination($supplementalChoice, requestedID: metaRequestID, core: core, profiles: profiles)
                // Shell quick-view playback uses the ordinary episode destination. Register it on
                // the stable scroll container, not a conditionally present hidden NavigationLink.
                .navigationDestination(isPresented: Binding(
                    get: { self.autoPlayEpisode != nil },
                    set: { active in if !active { self.autoPlayEpisode = nil; randomPickPlayIntent?.revoke() } }
                )) {
                    if let autoPlayEpisode, let m = meta {
                        iOSEpisodeStreams(
                            meta: m,
                            video: autoPlayEpisode,
                            season: autoPlayEpisode.season ?? season,
                            detailSeason: detailSeason,
                            seasonEpisodes: sortedEpisodes(m.videos ?? []),
                            initialStartAtSeconds: autoPlayEpisode.id == validInitialVideoID
                                ? validInitialResumeSeconds
                                : nil,
                            initialResumeFromLink: initialResumeFromLink,
                            initialTraktSessionID: initialTraktSessionID,
                            initialContinueWatchingIntent: initialContinueWatchingIntent,
                            initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                            autoPlayOnAppear: true,
                            randomPickPlayIntent: randomPickPlayIntent,
                            playbackQueueToken: playbackQueueToken,
                            suppressPreferenceAutoPlay: randomPickPlayIntent != nil
                        )
                    }
                }
                #endif
                .onPreferenceChange(EpisodeTopOffsetPreferenceKey.self) { episodeTopOffset = $0 }
                .onPreferenceChange(EpisodeBottomOffsetPreferenceKey.self) { episodeBottomOffset = $0 }
                .onPreferenceChange(SeasonStripHeightPreferenceKey.self) { seasonStripHeight = $0 }
                .modifier(SourceReturnToTop())
                .padding(.bottom, max(0, compactBottomInset - geo.safeAreaInsets.bottom))
                .environment(\.cinemaSourceJump, { anchor in
                    withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                        proxy.scrollTo(anchor, anchor: SourceReturnToTop.alignment(for: anchor, height: geo.size.height))
                    }
                })
            }
        }
        // Dynamic dominant-color backdrop: canvas stays the base, with the art's average color washed in
        // BELOW the hero band. Extracted to helpers (dominantColorBackground / tintArtURL / recomputeTint)
        // so the addition costs this huge body's type-checker almost nothing (the b183 gate finding).
        .background(dominantColorBackground)
        .observeDetailTrailerCovers()
        // Compute the tint from the SAME art fallback chain the hero backdrop paints, so tint and art
        // always agree; recomputes when meta hydrates (background/poster can arrive after the seed art).
        .task(id: tintArtURL) { await recomputeTint() }
        .task(id: metaWatchdogTaskID) {
            await runMetaWatchdog(requestID: metaRequestID, attempt: metaAttempt)
        }
        .task(id: metaRecoveryTaskID) { await recoverMetaIfNeeded() }
        // A6: the rare "no trailer available right now" notice (no full YouTube trailer AND no /clip). A small
        // capsule, auto-dismissed by `showTrailerNotice`, so the Trailer button never opens the source-error screen.
        .overlay(alignment: .top) {
            if manualTrailerTask != nil {
                ProgressView("Loading trailer…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.top, Theme.Space.xl).allowsHitTesting(false)
            } else if trailerNotice {
                Text("Trailer unavailable")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    // The transient "trailer preparing" notice reads as a floating glass toast.
                    .vortxGlassToast(in: Capsule())
                    .padding(.top, Theme.Space.xl)
                    .transition(reduceMotion ? .identity : .opacity)
                    .allowsHitTesting(false)
            }
        }
        // navigationTitle on a PUSHED view bridges into the single shared window NSToolbar on macOS and
        // crashes in _insertNewItemWithItemIdentifier (the Beta 7 Mac crash). iOS-only; on macOS the title
        // already reads from the in-content hero.
        #if os(iOS)
        // Hide the system nav bar so the full-bleed hero runs edge-to-edge under the status bar; the
        // in-hero circular back chevron (heroChrome) is the back affordance. The swipe-from-edge
        // interactive pop still works with a hidden bar.
        .navigationTitle(displayedDetailTitle(meta?.name ?? title))
        .inlineNavigationTitle()
        .toolbar(.hidden, for: .navigationBar)
        // Hiding the bar also drops UIKit's edge-swipe back on this pushed page (the recognizer's
        // built-in delegate refuses to begin without a visible bar), so re-arm it explicitly. The
        // in-hero back disc is the visible affordance; the swipe is the muscle-memory one (#125).
        .background(RestoreSwipeBack().frame(width: 0, height: 0).allowsHitTesting(false))
        #endif
        // macOS has no toolbar back button (toolbar removed), so supply an in-content Back + Esc / Cmd-[.
        .macBackAffordance()
        // macOS cast/crew tap routing: the cast rail routes a PersonTarget VALUE (a destination-builder
        // NavigationLink does not fire from the lazy cast rail on Mac), so register the Person destination
        // here inside this tab's NavigationStack. iOS keeps the inline destination-builder link, so this is
        // macOS-only and leaves iOS / tvOS untouched.
        #if os(macOS)
        .navigationDestination(for: PersonTarget.self) { t in
            PersonView(personID: t.id, name: t.name, profileURL: t.profileURL)
                .macBackAffordance()
        }
        #endif
        )
    }

    private var detailLifecycle: some View {
        detailScene

        .castMatchDestination($castMatchRoute)
        .environment(\.detailInteraction, {
            guard presentation == nil else { return }
            cancelPendingQuickWatch()
            trackerPlaybackTask?.cancel()
            if !isEpisodic { WatchPartyLobby.shared.sources.manualPick(videoID: moviePlaybackMeta.videoId) }
        })
        .task(id: financialTitle) { await loadFinancials() }
        .onValueChange(of: detailOptions.hideCast) { hidden in if hidden { castMatchRoute = nil } }
        // BEGIN RANDOM PICK EPISODE LIFECYCLE
        .sheet(isPresented: randomEpisodePreviewPresented) {
            if let ticket = randomEpisodePreview {
                RandomPickPreviewCard(ticket: ticket,
                    onOpen: { openRandomEpisode(ticket, autoPlay: false) },
                    onPlay: { openRandomEpisode(ticket, autoPlay: true) },
                    onPickAgain: { pickRandomEpisodeAgain(ticket) },
                    shuffle: randomEpisodeShuffle?.choice)
                    .id(ticket.id)
            }
        }
        .episodeShuffleNotice($randomEpisodeUnavailable)
        .navigationDestination(isPresented: randomEpisodePresented) { randomEpisodeDestination }
        .onReceive(profiles.$activeID) { profileID in
            if let ticket = randomEpisodeSession.ticket, ticket.profileID != profileID { clearRandomEpisodePick() }
        }
        .onReceive(profiles.$profiles) { incoming in
            if let route = randomEpisodeRoute {
                if !(route.intent?.matchesPublishedProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch)
                    ?? route.access.matchesPublishedNavigationProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch)) { clearRandomEpisodePick() }
            } else if let access = randomEpisodeAccess,
               !access.matchesPublishedProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch) { clearRandomEpisodePick() }
        }
        .onReceive(profiles.$pickedThisLaunch) { picked in
            if !picked, profiles.profiles.count > 1 { clearRandomEpisodePick() }
        }
        .onReceive(core.$revision) { _ in
            if let route = randomEpisodeRoute {
                if !(route.intent?.routeIsCurrent(core: core, profiles: profiles)
                    ?? route.access.isNavigationCurrent(profiles: profiles, core: core)) { clearRandomEpisodePick() }
            } else if let access = randomEpisodeAccess, !access.isCurrent(profiles: profiles, core: core) { clearRandomEpisodePick() }
        }
        .onReceive(core.metaDetailsPublisher) { details in
            randomPickPlayIntent?.invalidateMetadata(details)
            randomEpisodeRoute?.intent?.invalidateMetadata(details)
            // The admitted episode page owns metadata/source changes after handoff.
            guard randomEpisodePreview != nil, randomEpisodeRoute == nil,
                  let source = randomEpisodeSource else { return }
            let current = ResidentMeta.fenced(details?.meta, pageID: metaRequestID) { $0.id }
            if current.map(RandomPickPolicy.EpisodeSource.init) != source { clearRandomEpisodePick() }
        }
        .onValueChange(of: metaRequestID) { _ in clearRandomEpisodePick() }
        .onValueChange(of: effectiveType) { _ in clearRandomEpisodePick() }
        // Page disappearance also happens when an accepted episode/player covers it.
        // Only dismiss an uncommitted preview here; route pop clears the full receipt.
        .onDisappear { if randomEpisodeRoute == nil { clearRandomEpisodePick() } }
        // END RANDOM PICK EPISODE LIFECYCLE
        // Guard the meta load: the shared CoreBridge already holds this title's meta on an A -> back -> A
        // revisit, so re-loading it churns the engine and momentarily blanks the hero for no reason.
        .onAppear {
            quickWatchRouteGeneration &+= 1
            // Wire the source-list model to this screen's sources (idempotent; nudges a refresh on
            // re-appear). The model owns assembly + ranking off-main from here on.
            sourceList.bind(core: core, torbox: torboxSearch, singularity: sourceIndex,
                            mediaServers: mediaServers, debridCache: debridCache)
            guard liveChannelPage?.isCurrent != false else { return }
            if let provider = liveChannelPage?.provider {
                core.loadMeta(type: type, id: id, streamType: type, streamId: id, liveProvider: provider)
            } else if effectiveType == "series" {
                downloads.refreshSeasonBoundaries(libraryID: meta?.id ?? id, type: effectiveType,
                                                    owner: PlaybackMutationTarget.capture(core: core))
                torboxSearch.clearResults(); sourceIndex.clearResults(); mediaServers.clearResults()
                // A series detail loads meta only; streams load per-episode from iOSEpisodeStreams.
                if meta == nil { core.loadMeta(type: effectiveType, id: metaRequestID) }
            } else if meta != nil || metaRequestID.hasPrefix("tt") {
                // The stream ID is known. One combined request starts both provider queues.
                loadMovieStreamsIfNeeded()
            } else {
                // Catalog IDs need the provider's defaultVideoId before requesting streams.
                core.loadMeta(type: effectiveType, id: metaRequestID)
            }
            if let m = meta { loadSimilar(m); loadRatings(); loadWatchProviders(); loadReleaseDates() }
            // These resolve from the tt id alone, so a hub-seeded title whose Cinemeta meta never
            // arrives still gets its cast, synopsis fallback, and a More-Like-This rail (#7/#29).
            loadCredits()
            loadCollection()
            loadSimilarFallback()
            refreshLanguageChips()
            requestAutoPlayIfReady()
        }
        // A movie/live title is a SINGLE video, but its stream request must carry the IMDB id, not the raw
        // catalog id: a TMDB/Kitsu catalog gives the meta a tmdb:/kitsu: id, and imdb-keyed stream add-ons
        // (idPrefixes ["tt"]) are silently dropped from the plan for a non-imdb id (so only AIOStreams-style
        // broad add-ons answer). The imdb id lives in the meta's behaviorHints.defaultVideoId, known only
        // AFTER the meta loads, so dispatch the streams here, once the meta arrives. (movieStreamId).
        // Re-dispatch streams under the AUTHORITATIVE meta.type once it arrives (Collections-hub fix): if the
        // hub's TMDB guess was wrong, meta.type now corrects it and the stream request re-fires under the type
        // the add-ons actually index the title under. The hasStreams guard keys on the effective streamId, so
        // this cannot loop.
        .onValueChange(of: meta?.type) { _ in
            loadRatings()
            if effectiveType != "series" { loadMovieStreamsIfNeeded() }
            else { torboxSearch.clearResults(); sourceIndex.clearResults(); mediaServers.clearResults() }
        }
        .onValueChange(of: currentRatingsRequest) { _ in loadRatings() }
        .onValueChange(of: meta?.id) { _ in
            if effectiveType != "series" { loadMovieStreamsIfNeeded() }
            langChips = []; langChipsKey = nil   // new title: reset the language chips before recomputing
            if let m = meta { loadSimilar(m); loadRatings(); loadWatchProviders(); loadReleaseDates() }
            loadCredits()   // meta may have surfaced the imdb defaultVideoId for a tmdb:/kitsu: catalog id
            loadCollection()   // ditto: the imdb id may only now be known for a tmdb:/kitsu: catalog id
            refreshLanguageChips()
            requestAutoPlayIfReady()
        }
        .onValueChange(of: CoreBridge.emptyInlineMovieID(in: core.metaDetails)) { readyID in
            if readyID == metaRequestID, core.canLoadEmptyInlineMovie(metaRequestID) {
                loadMovieStreamsIfNeeded()
            }
        }
        .onValueChange(of: meta?.videos?.count) { _ in requestAutoPlayIfReady() }
        .onValueChange(of: movieReady) { _ in requestAutoPlayIfReady() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if meta == nil, !LiveTypes.contains(type) {
                let copies = downloads.playableDownloads(libraryID: id, type: type)
                if !copies.isEmpty {
                    DownloadedTitleChoices(copies: copies, onPlay: playDownloadedCopy)
                        .padding(Theme.Space.md)
                        .background(Theme.Palette.canvas)
                }
            }
        }
        // Do NOT unloadMeta here. On iOS, pushing the per-episode page (iOSEpisodeStreams) fires THIS
        // detail page's onDisappear AFTER the episode page has already loaded its streams, so calling
        // unloadMeta would wipe `metaDetails` out from under the episode page (~0.3s later), leaving its
        // source list empty ("No stream add-ons responded"). That race is why SERIES found no streams on
        // iOS while MOVIES (no child push) and macOS (different onDisappear timing) worked. The next
        // detail's loadMeta replaces the resident meta anyway, so leaving it loaded is harmless.
        .onDisappear {
            downloadLaunchID = nil
            ratingsGeneration = nil
            ratingsTask?.cancel(); ratingsTask = nil
            // Forward the same pending grant to a series' accepted episode page.
            trackerPlaybackTask?.cancel()
            trackerPlaybackTask = nil
            cancelPendingQuickWatch(revokingRandomPlay: autoPlayEpisode == nil)
            torrentPrime?.cancel(); sourceRefreshDebounce?.cancel(); langChipsDebounce?.cancel()
            leaveTorBoxWaits()
        }
        .background(TorBoxUsenetWaitAnnouncer())
        .onValueChange(of: profiles.activeID) { _ in cancelPendingQuickWatch() }
        .onValueChange(of: account.credentialBoundaryGeneration) { _ in cancelPendingQuickWatch() }
        // Debrid cache awareness: as add-ons answer (the load count climbs), check which raw torrents the
        // user's debrid account has cached. `refresh` de-dups by the hash set, so this only hits a provider
        // when the torrents actually change; with no debrid key it returns an empty set and nothing renders.
        // Series load streams per-episode (iOSEpisodeStreams owns its own awareness); movie + live read here.
        .onValueChange(of: core.streamLoadProgress().loaded) { _ in
            if effectiveType != "series" { scheduleSourceRefresh() }
        }
        .onValueChange(of: core.streamsEpoch) { _ in refreshLanguageChips() }
        // The Singularity pool answers asynchronously, so re-run the debrid cache check when its streams
        // arrive: each pooled torrent infohash is checked against the user's own debrid, so it resolves
        // per-user instead of merely rendering.
        .onValueChange(of: sourceIndex.streams.count) { _ in
            if effectiveType != "series" { scheduleSourceRefresh() }
        }
        // TorBox search-as-a-source: fetch the extra usenet/torrent sources once the meta's imdb id is
        // known (gated on a TorBox key inside `refresh`; de-duped by imdb id). Series episodes fetch in
        // their own episode view.
        .onValueChange(of: meta?.id) { _ in
            if effectiveType != "series" {
                AuxiliarySourcePipeline.refresh(
                    target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                    isSignedIn: VortXSyncManager.shared.isSignedIn
                )
                mediaServers.refresh(imdb: titleIdentity.titleID, title: meta?.name,
                                     year: SourceTitleMatch.year(from: meta?.releaseInfo), publicationTarget: mediaServerTarget)
                refreshSourceIndex()
            }
        }
        .onAppear {
            if effectiveType != "series" {
                AuxiliarySourcePipeline.refresh(
                    target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                    isSignedIn: VortXSyncManager.shared.isSignedIn
                )
                mediaServers.refresh(imdb: titleIdentity.titleID, title: meta?.name,
                                     year: SourceTitleMatch.year(from: meta?.releaseInfo), publicationTarget: mediaServerTarget)
                refreshSourceIndex()
            }
        }
        // Warm the Trakt playback shadow so the "Resume from <time>" chip can decide off a cache rather
        // than blocking the open on a network call. Internally throttled, opt-in gated, and a no-op when
        // Trakt is unconfigured or disconnected, so this costs nothing for everyone else.
        .onAppear { TraktPlaybackShadow.shared.refreshIfStale(core: core) }
    }

    var body: some View {
        if LiveStationPrivacy.permitsDetail(type: type, id: id, page: liveChannelPage,
            metadata: meta, from: core.metaDetails?.selectedEpisodeProvider) {
            admittedDetail
        } else {
            Text("The channel list has changed. Open Live TV to choose a channel.")
        }
    }

    @ViewBuilder private var admittedDetail: some View {
        detailLifecycle
        .cinemaIntroCover($cinemaIntro, routeID: metaRequestID)
        .recommendationNotice($recommendationNotice)
        .movieFileDialog(movieFiles)
        .alert("Playback", isPresented: Binding(
            get: { moviePlaybackMessage != nil },
            set: { if !$0 { moviePlaybackMessage = nil; retryServerSelection = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(moviePlaybackMessage ?? "")
        }
        .episodePlayerCover(item: $presentation, requiresVacancy: \.requiresVacancy) { item in
            switch item {
            case .privatePlayback(let session):
                PlayerScreen(url: session.url, title: String(localized: "Private playback"), headers: session.headers,
                             recordQualityText: session.sourceHint, initialEnginePreference: launchEnginePreference,
                             privatePlayback: session, startedFromExplicitPick: true, onClose: {
                    guard presentation?.id == item.id else { return }
                    presentation = nil
                })
                .ignoresSafeArea()
                .id(session.id)
            case .player(let launch):
                PlayerScreen(
                    url: launch.url, title: launch.title, headers: launch.debridRef == nil ? launch.headers : nil, resumeSeconds: launch.resume,
                    trackerResume: launch.trackerResume, recordMeta: launch.meta, recordQualityText: launch.qualityText,
                    recordBingeGroup: launch.bingeGroup, recordIsTorrent: launch.isTorrent,
                    recordDebridRef: launch.debridRef,
                    initialSourceStream: launch.sourceStream,
                    initialSourceAddon: launch.sourceAddon,
                    initialSourceInstallation: launch.sourceInstallation,
                    sourceCache: debridCache,
                    initialEnginePlayerVideoId: launch.enginePlayerVideoId,
                    initialEnginePreference: launch.enginePreference,
                    playbackQueueToken: launch.playbackQueueToken,
                    startedFromExplicitPick: launch.wasExplicitPick,
                    // reportProgress feeds the engine Player (TimeChanged) so Continue Watching updates live and
                    // watched time is tracked. The ACCOUNT write (account.saveProgress) moved INTO PlayerScreen
                    // (saveAccountProgress, keyed on curMeta): closing over launch.meta here pinned every account
                    // save to the LAUNCH episode across in-player binge advances (wrong-episode CW attribution).
                    onProgress: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                    onSeek: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                    liveNavigation: launch.liveNavigation,
                    ownsLivePresentation: { presentation?.id == item.id },
                    downloadedPlayback: launch.downloadedPlayback,
                    ownsDownloadedPresentation: { presentation?.id == item.id },
                    onDownloadedAdvance: { candidate, onFailure in
                        guard presentation?.id == item.id else { return }
                        core.unloadEnginePlayer()
                        Task { @MainActor in
                            let prepared = await candidate.prepareForPlayback(core: core, refreshSeasonBoundary: false)
                            guard presentation?.id == item.id else { return }
                            guard let prepared else {
                                onFailure()
                                presentation = nil
                                return
                            }
                            presentation = .player(.downloaded(prepared.copy, resume: prepared.resume))
                        }
                    },
                    onClose: {
                        guard presentation?.id == item.id else { return }
                        core.unloadEnginePlayer()
                        presentation = nil
                    }
                )
                .ignoresSafeArea()
                .id(launch.id)
            case .trailer(let launch):
                launch.player { presentation = nil }.ignoresSafeArea()
            }
        }
    }

    /// Present the meta's FULL trailer IN-APP (A6 - the explicit Trailer button, NOT the ambient hero /clip).
    /// A manual tap checks the direct trailer first. The alternate action keeps the
    /// language-aware video resolver available without retrying a failed direct file.
    private func playTrailer(alternate: Bool = false) {
        guard let m = meta, hasTrailer, presentation == nil else { return }
        cancelPendingQuickWatch()
        let title = "\(m.name) Trailer"
        let request = TrailerRequest.from(meta: m, explicit: true)
        let expectedID = metaRequestID
        let stationRevision = LiveStationPrivacy.shared.revision
        let playerRevision = FullscreenPlaybackGate.shared.presentationRevision
        let generation = quickWatchRouteGeneration
        let owner = PlaybackMutationTarget.capture(core: core)
        func isCurrent() -> Bool {
            playerRevision == FullscreenPlaybackGate.shared.presentationRevision
                && stationRevision == LiveStationPrivacy.shared.revision && !Task.isCancelled
                && generation == quickWatchRouteGeneration && presentation == nil
                && owner.stillOwnsCurrentContext(core: core) && TrailerLaunch.canPresent
                && expectedID == metaRequestID && meta?.id == m.id && meta?.type == m.type
                && meta.map(LiveStationPrivacy.permitsTrailer) == true
        }
        manualTrailerTask = Task { @MainActor in
            defer { if !Task.isCancelled { manualTrailerTask = nil } }
            guard isCurrent() else { return }
            if let direct = request?.directURL, !alternate {
                let allowed = await AddonURLGuard.validate(direct, access: .publicNetwork) == nil
                guard isCurrent() else { return }
                if allowed {
                    presentTrailer(.init(title: title, source: .player(direct, audio: nil),
                                         fallback: request?.youTubeID.map(TrailerLaunch.Source.embed)))
                    return
                }
            }
            let preferred = await resolvedOrFreshPreferredTrailerID(m)
            guard isCurrent() else { return }
            let defaultYT = request?.youTubeID ?? TrailerRequest.videoID(resolvedTrailerID)
            let launch = await Self.resolveManualTrailer(
                title: title, videoID: preferred ?? defaultYT,
                page: alternate ? nil : (m.id, m.type, preferred != nil), current: isCurrent
            )
            guard isCurrent() else { return }
            if let launch { presentTrailer(launch) } else { showTrailerNotice() }
        }
    }

    /// The language-preferred trailer id (D11) for a manual Trailer tap: return the already-resolved id if
    /// `resolvePreferredTrailerIfNeeded` populated it, else resolve inline (a genuine preferred-language hit
    /// only, else nil so the default id plays). Fail-soft throughout: no TMDB key / no localized trailer -> nil.
    private func resolvedOrFreshPreferredTrailerID(_ m: CoreMetaItem) async -> String? {
        if let id = TrailerRequest.videoID(resolvedPreferredTrailerID) { return id }
        return await Self.preferredManualID(id: m.id, type: m.type)
    }

    /// Any trailer source resolves: the engine meta's own trailer OR the Cinemeta/TMDB fallback id
    /// (resolvedTrailerID), so a title whose engine meta carries no trailer still gets one.
    private var hasTrailer: Bool {
        guard let m = meta, !LiveTypes.contains(type), LiveStationPrivacy.permitsTrailer(m) else { return false }
        return TrailerRequest.from(meta: m, explicit: true) != nil || TrailerRequest.videoID(resolvedTrailerID) != nil
    }

    /// iPad and Mac lay the detail page out wide: Trailer beside Play as a full-height hero action, season
    /// posters, and the episodes as a grid. A phone keeps Play full width, Trailer in the chip row, season
    /// chips and the swipeable episode rail.
    private var wideDetailLayout: Bool {
        #if os(macOS)
        return true
        #elseif os(iOS)
        return horizontalSizeClass == .regular
        #else
        return false
        #endif
    }

    /// A direct file can fail after the player opens. Keep the other option within the same button.
    @ViewBuilder private var alternateTrailerAction: some View {
        if let m = meta, let request = TrailerRequest.from(meta: m, explicit: true),
           request.directURL != nil, request.youTubeID != nil || TrailerRequest.videoID(resolvedTrailerID) != nil {
            Button("Play alternate trailer") { playTrailer(alternate: true) }
        }
    }

    /// The chip-row Trailer (phone). Stands down where the hero Trailer sits beside Play, so it never
    /// shows twice.
    @ViewBuilder private var trailerButton: some View {
        if hasTrailer, !wideDetailLayout {
            Button { playTrailer() } label: {
                Label("Trailer", systemImage: "movieclapper")
            }
            .buttonStyle(ChipButtonStyle())
            .contextMenu { alternateTrailerAction }
        }
    }

    /// The primary hero row: the Play CTA, with the Trailer beside it on iPad / Mac. The HStack is always
    /// present so Play keeps its identity when the trailer id resolves a moment after the page opens. The
    /// vertical fixedSize + maxHeight pair makes Trailer exactly as tall as Play, including Play's two-line
    /// state (the selected source's spec line).
    private func heroPrimaryRow<CTA: View>(@ViewBuilder _ cta: () -> CTA) -> some View {
        HStack(spacing: Theme.Space.sm) {
            cta().frame(maxWidth: heroCtaMaxWidth, alignment: .leading)
            if hasTrailer, wideDetailLayout {
                Button { playTrailer() } label: {
                    Label("Trailer", systemImage: "movieclapper")
                        .font(Theme.Typography.cardTitle.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, Theme.Space.lg)
                        .padding(.vertical, Theme.Space.md)
                        .frame(maxHeight: .infinity)
                        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.hero, style: .continuous))
                }
                .vortxCardButton(radius: Theme.Radius.hero)
                .contextMenu { alternateTrailerAction }
                .accessibilityHint("Plays the trailer")
                .transition(.opacity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A6: surface the "no trailer right now" case (no full YouTube trailer AND no /clip) as a small
    /// self-dismissing notice over the hero band instead of the full source-error screen. Rare - it only
    /// fires when neither a YouTube id nor the /clip resolver produced a source.
    private func showTrailerNotice() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { trailerNotice = true }
        // The capsule is visual-only (allowsHitTesting false, no focus); speak it so a VoiceOver user who
        // tapped Trailer gets the same feedback instead of the tap appearing to do nothing.
        #if canImport(UIKit)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Trailer unavailable"))
        #endif
        trailerNoticeTask?.cancel()
        trailerNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { trailerNotice = false }
        }
    }

    #if !os(tvOS)
    private func downloadChipState(videoId: String) -> DownloadLibraryAccess.Detail {
        downloads.detailStatus(libraryID: meta?.id ?? id, videoID: videoId)
    }

    @ViewBuilder private func downloadChip(videoId: String, ready: Bool, action: @escaping () -> Void) -> some View {
        let state = downloadChipState(videoId: videoId)
        if state != .unavailable {
            Button {
                if state == .none, downloads.permitsLibrary { action() }
            } label: {
                switch state {
                case .done:
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                case .inProgress:
                    HStack(spacing: Theme.Space.sm) {
                        ProgressView().controlSize(.small)
                        Text("Downloading")
                    }
                case .none:
                    Label("Download", systemImage: "arrow.down.circle")
                case .unavailable:
                    EmptyView()
                }
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(state != .none || !ready)
        }
    }

    private func clearDownloadSelection() {
        downloadPicker = nil
        selectingEpisodes = false
        selectedEpisodeIds.removeAll()
    }
    #endif

    // MARK: Hero (full-bleed backdrop + scrim + meta), mirrors tvOS DetailView.hero

    /// Scroll-anchor id for the source section, so the hero's "Sources" action can jump to it.
    private static let sourcesAnchor = "iOSDetailSources"
    private static let episodesTopAnchor = "iOSDetailEpisodesTop"
    private static let seasonStripAnchor = "iOSDetailSeasonStrip"
    private static let detailScrollSpace = "iOSDetailScrollSpace"
    private static let episodeScrollThreshold = 12

    private var hasLongEpisodeList: Bool {
        guard isEpisodic, let videos = meta?.videos else { return false }
        return episodes(videos).count > Self.episodeScrollThreshold
    }

    private var showEpisodeScrollToTop: Bool { episodeTopOffset < -80 }

    /// Mac / iPad: once the season posters reach the top of the page they stay pinned there and the episode
    /// grid scrolls underneath, until the grid itself has gone past. It is one page scroll with the same strip
    /// drawn over it, never a nested scroll view (a pointer over the grid would then trap the page scroll).
    /// Picking a season from the pinned copy brings that season's first episodes back to the top.
    @ViewBuilder private func pinnedSeasonStrip(proxy: ScrollViewProxy) -> some View {
        #if !os(tvOS)
        if wideDetailLayout, isEpisodic, seasonStripHeight > 0, let videos = meta?.videos,
           episodeTopOffset <= seasonStripHeight, episodeBottomOffset > seasonStripHeight + Theme.Space.xl {
            let seasons = Array(Set(videos.compactMap { $0.season })).sorted()
            if seasons.count > 1 {
                seasonPosterStrip(seasons, watched: watchedSet)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        Theme.Palette.canvas.opacity(0.94)
                            .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1) }
                    }
                    .onValueChange(of: season) { _ in
                        withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                            proxy.scrollTo(Self.seasonStripAnchor, anchor: .top)
                        }
                    }
                    .transition(.opacity)
            }
        }
        #endif
    }

    /// Hero: full-bleed backdrop + scrim + title / meta / action row / synopsis. `scrollToSources`
    /// is wired into the movie action row's "Sources" button (the tvOS 3-action twin).
    private func hero(width: CGFloat, height: CGFloat, scrollToSources: @escaping () -> Void) -> AnyView {
        // Two stacked blocks, NOT one bottom-aligned ZStack over the backdrop. The backdrop is a
        // fixed-height banner with the title + meta + a clamped synopsis overlaid at its bottom; the action
        // buttons and the (long) full synopsis flow BELOW it on the canvas. Putting the whole column inside
        // a bottom-aligned ZStack made a tall column (long synopsis + wrapped buttons) push the fixed-height
        // backdrop down until it sat behind the buttons with the title stranded on black above, the
        // "backdrop is so far down / layout is messy" report. A fixed banner keeps the art pinned to the top.
        //
        // Split into `heroBanner` (the cinematic art + title/meta overlay + chrome) and `heroBelow` (actions,
        // full synopsis, credits, language chips) so the macOS pinned-hero scroll model (`macDetailBody`) can
        // pin the banner while the below-content + episode/source list scroll independently beneath it. On
        // iOS/iPadOS the two are composed back into the exact single scrolling column as before.
        let overlap = SourcePresentationPolicy.mobileHeroActionOverlap(width: width, viewport: height)
        return AnyView(VStack(alignment: .leading, spacing: overlap > 0 ? 0 : Theme.Space.md) {
            heroBanner(width: width, height: height)
            heroBelow(width: width, scrollToSources: scrollToSources)
                .padding(.top, -overlap)
        }
        .frame(width: width, alignment: .leading))
    }

    #if os(macOS)
    /// One scrolling page lets the large hero move away so complete episode cards remain visible even
    /// in short Mac windows. No pinned section or native toolbar is involved.
    @ViewBuilder private func macDetailBody(geo: GeometryProxy, proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    heroBanner(width: geo.size.width, height: geo.size.height)
                    heroBelow(width: geo.size.width) { withAnimation { proxy.scrollTo(Self.sourcesAnchor, anchor: .top) } }
                    // #9: cap the source-heavy content to a readable column and center it on a wide window.
                    if isEpisodic {
                        PlaybackCoveredFreeze(isSuspended: episodeSectionSuspended) {
                            episodeList(viewportWidth: geo.size.width, pageProxy: proxy)
                        }
                        .equatable()
                    } else {
                        sourceSection.id(Self.sourcesAnchor)
                            .frame(maxWidth: geo.size.width > Theme.Space.wideLayoutMinWidth ? Theme.Space.contentColumn : .infinity)
                            .frame(maxWidth: .infinity)
                    }
                    orderedDetailSections
                }
                .padding(.bottom, Theme.Space.xl)
                .frame(width: geo.size.width, alignment: .leading)
        }
        .coordinateSpace(name: Self.detailScrollSpace)
    }
    #endif

    /// A confined media card containing artwork, ambient trailer, title/facts and back/overflow chrome.
    /// Actions and longer copy remain outside it, in the page's existing scrolling column.
    private func heroBanner(width: CGFloat, height: CGFloat) -> AnyView {
        let band = heroBandHeight(width: width, viewport: height)
        let cardWidth = CinemaHeroCardGeometry.innerWidth(viewport: width)
        return AnyView(ZStack(alignment: .bottomLeading) {
            backdrop(height: band)
                // The still stays in place until the shared player has moving frames.
                // A missing add-on trailer can still resolve from the title identity.
                .overlay { heroTrailerClip(height: band) }
                .task(id: detailTrailerGateKey) { logDetailTrailerGate() }
                .task(id: trailerLookupTaskID) { await resolveTrailerIfNeeded() }
                .task(id: trailerLookupTaskID) { await resolvePreferredTrailerIfNeeded() }
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                titleOrLogo
                metaRow
                if let meta { MovieWatchDetail(type: meta.type, id: meta.id) }
                financialsRow
                releaseDatesRow
                // #9: a clamped synopsis reads WITH the ratings block on the hero art; the full
                // description still flows below the action row for anyone who wants all of it.
                if !detailOptions.hideSynopsis, let synopsis = heroOverview {
                    Text(verbatim: synopsis.addonDisplayParagraph)
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(3).truncationMode(.tail)
                        .frame(maxWidth: Theme.Space.readableColumn, alignment: .leading)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.bottom, Theme.Space.lg + heroActionOverlap(width: width, viewport: height))
            .frame(width: cardWidth, alignment: .leading)
        }
        // Chrome stays inside the same rounded bounds; the entire card respects the page's safe area.
        .overlay(alignment: .topLeading) { heroChrome }
        .trailerExpandControl(trailing: 72)
        .trailerIdleScope()
        .frame(width: cardWidth, alignment: .leading)
        .cinemaHeroCard()
        .padding(.horizontal, CinemaHeroCardGeometry.inset)
        .padding(.top, Theme.Space.xs))
    }

    private func heroActionOverlap(width: CGFloat, viewport: CGFloat) -> CGFloat {
        #if os(macOS)
        return 0
        #else
        return SourcePresentationPolicy.mobileHeroActionOverlap(width: width, viewport: viewport)
        #endif
    }

    /// The scrollable remainder of the hero: the action row (Watch Now / series actions), the full
    /// synopsis, cast/crew, and language chips. On macOS this scrolls (with the episode/source list) under
    /// the pinned banner; on iOS it is the lower half of the single hero column.
    private func heroBelow(width: CGFloat, scrollToSources: @escaping () -> Void) -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: Theme.Space.md) {
            // Branch on the SAME authoritative signal the body uses (episodeList vs sourceSection), not the
            // raw hub-guess `type`: a hub tile the hub mis-typed as "movie" that resolves to a series/
            // collection meta would otherwise show movie Play actions contradicting an episodic body (#102).
            if !isEpisodic {
                watchNow(scrollToSources: scrollToSources)
            } else {
                seriesHeroActions
            }
            if !isEpisodic, meta != nil, !LiveTypes.contains(type) {
                let isWatched = watchedIndex.ids.contains(detailTarget.id)
                Button {
                    core.markWatched(!isWatched, expected: detailTarget)
                } label: {
                    Label(isWatched ? "Mark Unwatched" : "Mark Watched",
                          systemImage: isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle")
                }
                .buttonStyle(ChipButtonStyle(selected: isWatched))
                .accessibilityHint("Changes this movie's watched status")
            }
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                DetailSynopsisButton(synopsis: heroOverview)
                DetailOptionsButton(offersOriginal: originalDetailLogo != nil)
            }
            if let meta, meta.behaviorHints?.hasScheduledVideos != true, presentation == nil {
                ContentAdvisoryButton(subject: .init(type: meta.type, id: meta.id)) {
                    cancelPendingQuickWatch()
                    trackerPlaybackTask?.cancel()
                }
            }
            if detailOptions.order.first == .cast && !detailOptions.hideCast { creditsRows }
            languageChips
        }
        .padding(.horizontal, Theme.Space.md)
        .frame(width: width, alignment: .leading)
        // Pre-download quality picker (#30 follow-up). Attached HERE, nested under the body's player cover,
        // NOT on the body itself: on macOS `platformFullScreenPlayerCover` becomes a `.sheet(item:)`, and a
        // second `.sheet(item:)` on the SAME view shadows it (see the `presentation` note). heroBelow is the
        // shared host for both the movie (`watchNow`) and series (`seriesHeroActions`) Download chips on iOS
        // AND macOS, so one attachment here covers both entry points on both platforms.
        .downloadQualityPicker($downloadPicker)
        .onValueChange(of: profiles.activeID) { _ in clearDownloadSelection() }
        .onValueChange(of: downloads.permitsLibrary) { allowed in
            if !allowed { clearDownloadSelection() }
        })
    }

    /// The synopsis to render: the engine meta's description, else TMDB's overview (a hub-seeded tt id
    /// not yet in Cinemeta loads meta=nil, which used to leave both synopsis blocks empty).
    private var heroOverview: String? {
        if let d = meta?.description, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return d }
        guard let imdb = ratingsImdbID, creditsViewer == feedback.viewer, creditsKey == effectiveType + ":" + imdb else { return nil }
        return fallbackOverview
    }

    /// Keep the existing early cast position until the viewer moves it. Sources, watch
    /// actions and episode selection have stable anchors outside the sortable sections.
    @ViewBuilder private var orderedDetailSections: some View {
        let options = detailOptions
        ForEach(options.order, id: \.self) { section in
            switch section {
            case .cast:
                if options.order.first != .cast && !options.hideCast {
                    creditsRows.padding(.horizontal, Theme.Space.md)
                }
            case .providers: whereToWatchSection
            case .collection:
                collectionSection
                collectionChronologySection
            case .relations: relationsSection
            case .extras: extrasSection
            case .related: moreLikeThisSection
            }
        }
    }

    /// Circular translucent chrome overlaid on the hero art: a back chevron (top-left) that pops this
    /// pushed detail, and an overflow control (top-right) with Share. Kept fail-soft: the overflow only
    /// carries actions that are always safe. Inset from the top so it clears the status bar / notch.
    @ViewBuilder private var heroChrome: some View {
        HStack {
            #if os(iOS)
            // macOS supplies its own in-content Back via .macBackAffordance() at the same topLeading anchor;
            // showing this disc too would stack two overlapping back affordances (T24), so gate it to iOS.
            CircleIconButton(systemName: "chevron.backward", diameter: Theme.Control.circleChrome) { dismiss() }
                .accessibilityLabel("Back")
            #endif
            Spacer()
            if let url = titleShareURL {
                Menu {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                } label: {
                    CircleIconDisc(systemName: "ellipsis", diameter: Theme.Control.circleChrome, tint: Theme.Palette.textPrimary)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("More")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.top, Theme.Space.md)
    }

    /// "Also available in" chips row (P1). Rendered only when the language merge produced something and the
    /// languageIndex feature is on. Full localized language NAMES (English · Français …, via the chip's
    /// Locale-resolved label, #8), in ONE horizontally scrollable row so a long list fits any width. No
    /// add-on wording: these are just the languages this title is available in.
    @ViewBuilder private var languageChips: some View {
        if !langChips.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("Also available in")
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.xs) {
                        ForEach(langChips, id: \.code) { chip in
                            Text(chip.label)
                                .font(Theme.Typography.label.weight(.semibold))
                                .foregroundStyle(Theme.Palette.textSecondary)
                                .lineLimit(1)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                // Glass the static "Also available in" language pill: a non-selected
                                // glass chip so it reads as raised VortX chrome, not a flat surface fill.
                                .vortxGlassChip(selected: false)
                                .accessibilityLabel(chip.label)
                        }
                    }
                }
            }
            .padding(.top, Theme.Space.xs)
            .frame(maxWidth: Theme.Space.readableColumn, alignment: .leading)
        }
    }

    /// Full-bleed artwork at the LIVE page's fixed band height (the VOD hero passes its own scaled band).
    // MARK: Dynamic dominant-color backdrop (helpers, kept OUT of the body chain for type-check budget)

    /// The art the tint derives from: the SAME fallback chain `backdrop(height:)` paints, so tint and art
    /// always agree. Also the `.task(id:)` key, so a late meta hydrate recomputes.
    private var tintArtURL: String? {
        guard decorations else { return nil }
        return meta?.background ?? meta?.poster ?? seedBackdrop ?? FeaturedHeroItem.metahubBackground(forId: id)
    }

    /// The title palette remains a restrained wash over the opaque canvas. The hero's last
    /// pixels dissolve into this same surface, and the lower rails settle back to OLED black.
    private var dominantColorBackground: some View {
        let alpha = HomeAtmospherePolicy.alpha(reduceTransparency: reduceTransparency,
                                               highContrast: accessibilityContrast == .increased)
        return ZStack {
            Theme.Palette.canvas.viewerBackground()
            if decorations, alpha > 0 {
                let tint = dominantTint ?? Theme.Palette.accent
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.30),
                    .init(color: tint.opacity(alpha), location: 0.60),
                    .init(color: .clear, location: 1.0),
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }

    /// Off-main average-color compute (PosterImageLoader.averageColor, cached + downsampled); cross-fades
    /// the wash in. nil (no art / failure) keeps the plain canvas, the graceful fallback.
    private func recomputeTint() async {
        let requested = tintArtURL
        dominantTint = nil
        let tint = await PosterImageLoader.averageColor(requested)
        guard !Task.isCancelled, requested == tintArtURL else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { dominantTint = tint }
    }

    private var backdrop: some View { backdrop(height: backdropHeight) }

    /// Full-bleed artwork with the same two scrims tvOS uses: a vertical canvas fade so the lower text
    /// block stays readable, and a leading canvas fade for the title column.
    private func backdrop(height: CGFloat) -> some View {
        // Fall back through: meta background -> meta poster -> the hub card's seed backdrop ->
        // metahub-by-tt (so a meta=nil unreleased title still paints art) -> the seed logo's poster.
        // Without this the hero blanked to surface1 whenever Cinemeta meta was nil (Cocktail 2,
        // Evil Dead Burn: tt exists at TMDB, not yet in Cinemeta).
        let bg = meta?.background ?? meta?.poster
            ?? seedBackdrop
            ?? FeaturedHeroItem.metahubBackground(forId: id)
        // Keep the image request in a child view: the detail body observes a large, frequently changing
        // state surface while sources settle, but backdrop loading should only restart when the artwork or
        // its decoded-size budget changes. The child also rejects a late completion from a previous title.
        // The band (a clear rectangle) is the ZStack's WIDTH ANCHOR: exactly the offered width, so the ZStack's
        // leading edge is the screen's. Before this, the oversized serif hero title made the ZStack wider than
        // the screen and `.bottomLeading` pushed the whole block to a negative x. The art is an overlay centred
        // across that band and top-aligned: a fill image sized by height is far wider than a phone, and drawing
        // it as the band itself left it pinned leading, showing only its left side.
        return Color.clear
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .top) {
                iOSCinematicBackdropImage(
                    url: bg,
                    contentMode: (effectiveType == "series" && (meta?.background?.isEmpty ?? true)) ? .fit : .fill
                )
            }
            .clipped()
        // A smoother multi-stop vertical fade: the art stays crisp up top and dissolves cleanly into the
        // dark canvas so the title/meta block reads without a hard seam (the cinematic reference look).
        .overlay(
            LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Theme.Palette.canvas.opacity(0.15), location: 0.45),
                .init(color: Theme.Palette.canvas.opacity(0.55), location: 0.72),
                .init(color: Theme.Palette.canvas.opacity(0.88), location: 0.90),
                .init(color: Theme.Palette.canvas, location: 1.0),
            ], startPoint: .top, endPoint: .bottom)
        )
        // A gentle top scrim so the translucent chrome buttons stay legible over bright artwork.
        .overlay(
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .center)
        )
        // A soft leading fade anchors the title column.
        .overlay(
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.5), .clear],
                           startPoint: .leading, endPoint: .center)
        )
        .mask(CinemaHeroDissolve())
    }

    /// Full-bleed detail artwork backed by the shared off-main ImageIO loader. The request key includes the
    /// URL and the viewport budget so a warm image is painted synchronously without ever showing a previous
    /// title's image. A canceled or superseded task cannot publish its result because both checks are required
    /// after the shared loader returns.
    private struct iOSCinematicBackdropImage: View {
        let url: String?
        let contentMode: ContentMode

        @Environment(\.displayScale) private var displayScale
        @Environment(\.browseRendering) private var rendering
        @State private var image: VXPosterImage?
        @State private var imageRequest: Request?

        private static let minimumBackdropPixel = 1_280
        private static let maximumBackdropPixel = 2_048

        private struct Request: Equatable {
            let url: String?
            let maxPixel: Int
        }

        private var candidateURL: String? {
            guard let url, !url.isEmpty, URL(string: url) != nil else { return nil }
            return url
        }

        var body: some View {
            GeometryReader { viewport in
                let request = Request(
                    url: candidateURL,
                    maxPixel: rendering.heroPixels(Self.maxPixel(for: viewport.size, displayScale: displayScale))
                )
                Group {
                    if let image, imageRequest == request {
                        renderedImage(image)
                    } else if let cached = cachedImage(for: request) {
                        renderedImage(cached)
                    } else {
                        Theme.Palette.surface1
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: request) { await load(request) }
            }
        }

        private static func maxPixel(for viewport: CGSize, displayScale: CGFloat) -> Int {
            let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
            let longEdge = max(viewport.width, viewport.height)
            guard longEdge.isFinite, longEdge > 0 else { return minimumBackdropPixel }
            let requested = longEdge * scale
            let bounded = min(
                CGFloat(maximumBackdropPixel),
                max(CGFloat(minimumBackdropPixel), requested)
            )
            return Int(bounded.rounded(.up))
        }

        private func cachedImage(for request: Request) -> VXPosterImage? {
            guard let raw = request.url, let parsed = URL(string: raw) else { return nil }
            return PosterImageLoader.cached(parsed, maxPixel: CGFloat(request.maxPixel))
        }

        private func load(_ request: Request) async {
            guard !Task.isCancelled else { return }
            // Clear before every new request: `@State` survives a URL change, so the previous image must not
            // remain eligible while this task is waiting on the network or decode gate.
            image = nil
            imageRequest = request

            if let cached = cachedImage(for: request) {
                guard !Task.isCancelled, imageRequest == request else { return }
                image = cached
                return
            }

            let loaded = await PosterImageLoader.load(request.url, maxPixel: CGFloat(request.maxPixel))
            guard !Task.isCancelled, imageRequest == request else { return }
            image = loaded
        }

        @ViewBuilder
        private func renderedImage(_ image: VXPosterImage) -> some View {
            #if canImport(UIKit)
            Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            #else
            Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
            #endif
        }
    }

    /// Record changes in eligibility without repeatedly parsing add-on stream URLs during source refreshes.
    private var detailTrailerGateKey: String {
        "\(metaRequestID)|\(effectiveType)|\(detailTrailerBlockReason ?? "allowed")"
    }
    /// A player (from this page or anywhere else) or this page's trailer cover hides the page: hold the episode
    /// section still behind it instead of re-rendering every card on each engine bump (`PlaybackCoveredFreeze`).
    private var episodeSectionSuspended: Bool {
        playbackGate.playerActive || presentation != nil
    }
    private var detailTrailerBlockReason: String? {
        if playbackGate.playerActive || presentation != nil { return "playback_active" }
        if !autoplayTrailers { return "autoplay_off" }
        if reduceMotion { return "reduce_motion" }
        if LiveTypes.contains(type) || liveChannelPage != nil { return "live" }
        if preparing || quickWatchTask != nil || manualTrailerTask != nil || moviePlaybackMessage != nil || movieFiles.question != nil
            || movieFiles.message != nil || downloadPicker != nil || autoPlayEpisode != nil
            || randomEpisodePreview != nil || randomEpisodeRoute != nil || randomEpisodeUnavailable
            || supplementalChoice != nil || castMatchRoute != nil || recommendationNotice != nil
            || episodeWatchReview != nil || selectingEpisodes {
            return "covered"
        }
        if let meta { return LiveStationPrivacy.permitsTrailer(meta) ? nil : "live" }
        // A terminal IMDb route can still render its seeded VOD card and sources without Cinemeta.
        guard metaIsTerminalOrStalled, core.metaDetails?.selected?.liveProvider == nil,
              effectiveType == "movie" || effectiveType == "series",
              SourceIndexIdentity.imdbTitleID(metaRequestID) == metaRequestID else { return "metadata_pending" }
        return nil
    }

    /// Log trailer eligibility without claiming that a decoder started. No title identity is logged.
    private func logDetailTrailerGate() {
        let reason = detailTrailerBlockReason
        DiagnosticsLog.log("trailer", "hero surface=detail result=" + (reason.map { "skip reason=\($0)" } ?? "eligible"))
    }

    @ViewBuilder private func heroTrailerClip(height: CGFloat) -> some View {
        if detailTrailerBlockReason == nil, let m = meta {
            TrailerAutoplayView(metaID: m.id, type: m.type, defaultURL: detailNativeTrailerURL,
                                defaultYouTubeID: detailAmbientYouTubeID, detailTitle: m.permitsRelease ? m.name : nil,
                                height: height)
        } else if detailTrailerBlockReason == nil {
            TrailerAutoplayView(metaID: metaRequestID, type: effectiveType, height: height)
        }
    }

    /// The ambient and manual paths share the language choice, but only the
    /// explicit action can open a link classified as manual by TrailerRequest.
    private var detailNativeTrailerURL: URL? {
        guard let m = meta else { return nil }
        let request = TrailerRequest.from(meta: m)
        if let direct = request?.directURL { return direct }
        guard let yt = resolvedPreferredTrailerID ?? request?.youTubeID ?? resolvedTrailerID else { return nil }
        return TrailerRequest(title: m.name, youTubeID: yt, directURL: nil)
            .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode)
    }

    private var detailAmbientYouTubeID: String? {
        guard let m = meta else { return nil }
        let request = TrailerRequest.from(meta: m)
        guard request?.directURL == nil else { return nil }
        return resolvedPreferredTrailerID ?? request?.youTubeID ?? resolvedTrailerID
    }

    private var trailerLookup: TrailerLookup? {
        guard let m = meta else { return nil }
        return TrailerLookup(id: m.id, type: m.type, profile: profiles.activeID,
                             account: account.credentialBoundaryGeneration)
    }

    private var resolvedTrailerID: String? {
        fallbackTrailer?.lookup == trailerLookup ? fallbackTrailer?.id : nil
    }

    private var resolvedPreferredTrailerID: String? {
        preferredTrailer?.lookup == trailerLookup ? preferredTrailer?.id : nil
    }

    /// These tasks discover the Trailer button independently of autoplay. The
    /// shared preview owns the media request and enforces Save Data and visibility.
    private var trailerLookupTaskID: TrailerLookup? {
        guard !playbackGate.playerActive, presentation == nil, liveChannelPage == nil,
              !LiveTypes.contains(type), let m = meta, LiveStationPrivacy.permitsTrailer(m) else { return nil }
        return trailerLookup
    }

    private func resolveTrailerIfNeeded() async {
        guard let lookup = trailerLookupTaskID, let m = meta,
              PosterTrailer(type: m.type, id: m.id, title: m.name) != nil,
              TrailerRequest.from(meta: m)?.youTubeID == nil, resolvedTrailerID == nil else { return }
        if lookup.id.hasPrefix("tt"),
           let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(lookup.type)/\(lookup.id).json") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            request.cachePolicy = .returnCacheDataElseLoad
            if let (data, response) = try? await URLSession.shared.data(for: request),
               !Task.isCancelled, lookup == trailerLookupTaskID,
               (response as? HTTPURLResponse)?.statusCode == 200,
               let result = try? JSONDecoder().decode(AddonMetaResponse.self, from: data).meta,
               result.id == lookup.id, result.type == lookup.type,
               let yt = TrailerRequest.videoID(result.trailerYouTubeID) {
                fallbackTrailer = (lookup, yt)
                return
            }
        }
        guard !Task.isCancelled, lookup == trailerLookupTaskID else { return }
        let fallback = await TMDBClient.trailerYouTubeID(metaID: lookup.id, type: lookup.type)
        guard !Task.isCancelled, lookup == trailerLookupTaskID, let yt = TrailerRequest.videoID(fallback) else { return }
        fallbackTrailer = (lookup, yt)
    }

    private func resolvePreferredTrailerIfNeeded() async {
        guard let lookup = trailerLookupTaskID, let m = meta,
              PosterTrailer(type: m.type, id: m.id, title: m.name) != nil,
              resolvedPreferredTrailerID == nil else { return }
        let languages = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
        guard !languages.isEmpty else { return }
        let pick = await TMDBClient.preferredTrailerPick(metaID: lookup.id, type: lookup.type, preferredLanguages: languages)
        guard !Task.isCancelled, lookup == trailerLookupTaskID, pick.matchedPreferred,
              let yt = TrailerRequest.videoID(pick.key) else { return }
        preferredTrailer = (lookup, yt)
    }

    private var originalDetailLogo: String? {
        guard let item = meta, item.showDetailCredits else { return nil }
        return item.originalDetailLogo ?? l10n.originalLogo(for: metaRequestID, type: effectiveType)
    }

    private func displayedDetailTitle(_ value: String) -> String {
        guard LiveTypes.contains(type) else { return value.addonDisplayText }
        return LiveAgendaCaption.displayText(value, event: liveChannelPage?.channel.isEventListing ?? !LiveGuideChannel.isLinearType(type))
    }

    /// The title block: the addon-provided logo when present (the editorial signature on the tvOS hero),
    /// otherwise the serif hero type.
    @ViewBuilder private var titleOrLogo: some View {
        // fanart.tv clearlogo first (when enabled), else the ERDB-aware add-on/metahub logo, else serif text.
        // When meta is nil (unreleased/new title not yet in Cinemeta) fall through to the detail id and the
        // hub card's seed logo (metahub-by-tt), so the hero shows the show LOGO instead of blanking.
        let original = detailOptions.preferOriginalArtwork ? originalDetailLogo : nil
        let logoID = meta?.behaviorHints?.defaultVideoId ?? meta?.id ?? id
        let fallback = meta?.logo ?? seedLogo ?? FeaturedHeroItem.metahubLogo(forId: id)
        ResolvedTitleLogo(id: original == nil ? logoID : nil, type: meta?.type ?? type,
                          fallbackLogo: original ?? l10n.logo(for: id) ?? fallback,
                          maxWidth: 320, maxHeight: 110, accessibilityName: displayedDetailTitle(l10n.title(for: id) ?? meta?.name ?? title)) {
            heroTitle
        }
    }

    private var heroTitle: some View {
        // No `.fixedSize` here: the serif `Theme.Typography.hero` type has a large intrinsic width,
        // and forcing the text to its intrinsic size made the ZStack (which sizes to its WIDEST child)
        // wider than the viewport, which `.bottomLeading` then pushed off the left edge. Clamping to
        // `maxWidth: .infinity, alignment: .leading` lets the title WRAP/scale within the available
        // width instead, so the title can never make the ZStack exceed the screen. Mirrors tvOS,
        // whose hero title wraps inside a width-bounded VStack with no horizontal fixedSize.
        Text(verbatim: displayedDetailTitle(l10n.title(for: id) ?? meta?.name ?? title))
            .accessibilityAddTraits(.isHeader)
            .font(Theme.Typography.hero).tracking(-1)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(3).minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
    }

    /// Rating · year · runtime · genres, same order and tokens as tvOS DetailView.metaRow.
    private var metaRow: some View {
        let m = meta
        var facts: [String] = []
        if let r = m?.releaseInfo { facts.append(r) }
        if let rt = m?.runtime { facts.append(rt) }
        let genres = m?.genres ?? []
        if !genres.isEmpty { facts.append(genres.prefix(3).joined(separator: " · ")) }
        // Facts collapse into ONE truncating line. A row of separate non-truncating Texts had a minimum
        // width near the iPhone's portrait width, so it forced the hero wider than the screen and the right
        // edge clipped even with the GeometryReader cap. A single tail-truncating Text keeps the row's
        // minimum width tiny, so it always fits and the genres just truncate. With every provider's score
        // the ratings can outgrow one line too, so they move to their own wrapping line above the facts
        // whenever ratings and facts do not fit side by side.
        let factsLine = facts.isEmpty ? nil : facts.map(\.addonDisplayText).joined(separator: "  ·  ")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                primaryRatings(wrapping: false)
                if let factsLine { Text(factsLine).lineLimit(1).truncationMode(.tail) }
            }
            VStack(alignment: .leading, spacing: 6) {
                primaryRatings(wrapping: true)
                if let factsLine { Text(factsLine).lineLimit(1).truncationMode(.tail) }
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The PRIMARY rating position. Since VortX hosts the ratings backend itself, this shows the FULL
    /// cross-provider set (IMDb star + RT / MC / TMDB, formatted once in `RatingsFormat`) as soon as the
    /// keyless VortX ratings service resolves. Until then it shows the engine metadata's IMDb rating
    /// INSTANTLY so the row never blanks; both branches lead with the same accent star, so when the full set
    /// arrives the star stays put and the extra scores simply appear beside it (no vertical reflow / jank).
    /// Per-score fail-soft: a title carrying only IMDb keeps showing only IMDb.
    @ViewBuilder private func primaryRatings(wrapping: Bool) -> some View {
        if let r = RatingPresentationPolicy.merged(ratingsKey == currentRatingsRequest ? mdbRatings : nil,
                                                   fallbackIMDb: meta?.imdbRating),
           case let tokens = RatingsFormat.tokens(r), !tokens.isEmpty {
            if wrapping {
                FlowLayout(spacing: 8) { ratingTokens(tokens) }
            } else {
                HStack(spacing: 8) { ratingTokens(tokens) }
            }
        }
    }

    private func ratingTokens(_ tokens: [RatingsFormat.Token]) -> some View {
        ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
            RatingScore(token: token, textSize: 13)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(token.label) \(token.value)")
        }
    }

    /// Cast & Crew under the synopsis: a horizontally scrollable rail of EVERY cast member with photo +
    /// who-played-who (TMDB credits, keyless edge; the meta's plain name list is the no-TMDB fallback),
    /// then Director / Writer lines (#10). Visible by default; the header button folds it away.
    @ViewBuilder private var creditsRows: some View {
        let m = meta
        let directors = m?.directors ?? []
        let writers = m?.writers ?? []
        if !railCastMembers.isEmpty || !directors.isEmpty || !writers.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { castExpanded.toggle() }
                } label: {
                    // S9: same header component as Episodes / Sources / More Like This; the disclosure
                    // chevron rides at the trailing edge of the standardized header row (mirrors the way
                    // Episodes keeps its download menu in the header HStack).
                    HStack(spacing: Theme.Space.xs) {
                        iOSRailHeader(title: "Cast & Crew")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .rotationEffect(.degrees(castExpanded ? 180 : 0))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cast and crew")
                .accessibilityHint(castExpanded ? "Collapse" : "Expand")
                if castExpanded {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        castRail
                        VStack(alignment: .leading, spacing: 2) {
                            creditLine("Director", directors.prefix(3))
                            creditLine("Writer", writers.prefix(3))
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, Theme.Space.xs)
        }
    }

    /// Only provider identities can navigate. Preserve the selected page's explicit roles
    /// separately when that page has no IDs that can be matched to the provider.
    private var railCastMembers: [TMDBClient.CastMember] {
        guard let item = meta, item.showDetailCredits else { return [] }
        let local = item.detailCastCredits
        let people = DetailPresentation.cast(from: local)
        guard let imdb = ratingsImdbID, creditsViewer == feedback.viewer, creditsKey == effectiveType + ":" + imdb, !castMembers.isEmpty else { return people }
        return local.contains(where: { $0.character != nil }) ? people + castMembers : castMembers
    }

    #if os(macOS)
    /// macOS-only value target for cast/crew navigation: a destination-builder NavigationLink inside the
    /// lazy cast rail does not fire on Mac, so the rail routes a `PersonTarget` value that `body` resolves
    /// via `.navigationDestination`. iOS keeps its inline destination-builder link, so this is macOS-only.
    struct PersonTarget: Hashable {
        let id: Int
        let name: String
        let profileURL: String?
    }
    #endif

    /// Horizontally scrollable full-cast rail: photo circle, actor name, character name beneath: ALL
    /// entries, not a 3-name line. LazyHStack so a 60-member ensemble builds on demand.
    @ViewBuilder private var castRail: some View {
        if !railCastMembers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.md) {
                    ForEach(railCastMembers) { member in
                        // A real TMDB person id (> 0) opens the Person page; the meta name-only fallback
                        // (railCastMembers' synthetic NEGATIVE id) has no TMDB person to look up, so it stays
                        // a plain non-tappable tile exactly as before.
                        if member.id > 0 {
                            #if os(macOS)
                            // macOS: a destination-builder NavigationLink inside this lazy horizontal stack
                            // does not reliably activate (the lazy container defers / loses the destination
                            // builder, the same #25 fragility documented at iOSRootView). Route by VALUE
                            // instead (registered via `.navigationDestination` in `body`), which fires
                            // reliably from a LazyHStack on Mac, and give the whole 92pt tile a hit shape so
                            // the gaps between headshots are clickable too, not just opaque photo pixels.
                            NavigationLink(value: PersonTarget(id: member.id, name: member.name, profileURL: member.profileURL)) {
                                castMemberTile(member).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            #else
                            NavigationLink {
                                PersonView(personID: member.id, name: member.name, profileURL: member.profileURL)
                            } label: { castMemberTile(member) }
                            .buttonStyle(.plain)
                            #endif
                        } else {
                            castMemberTile(member)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                DetailCreditsButton(rows: railCastMembers.map { .init(member: $0, targets: []) })
                CastMatchButton(id: id, requestID: metaRequestID, type: effectiveType, route: $castMatchRoute)
            }
        }
    }

    /// One cast rail tile: headshot, actor name, character beneath. Extracted so a tappable (real person id)
    /// and the non-tappable fallback share identical layout.
    private func castMemberTile(_ member: TMDBClient.CastMember) -> some View {
        VStack(spacing: Theme.Space.xs) {
            castPhoto(member)
            Text(verbatim: member.name.addonDisplayText)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let role = member.character, !role.isEmpty {
                Text(verbatim: role.addonDisplayText)
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(width: 92)
        .accessibilityElement(children: .combine)
    }

    /// One cast headshot: the TMDB profile photo in a circle, else an initials disc so the rail keeps
    /// its rhythm when a member has no photo (or TMDB never resolved).
    private func castPhoto(_ member: TMDBClient.CastMember) -> some View {
        AsyncImage(url: URL(string: member.profileURL ?? "")) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                ZStack {
                    Color.clear.vortxGlassListRow(in: Circle())
                    Text(member.name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined())
                        .font(Theme.Typography.label.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            }
        }
        .frame(width: 72, height: 72)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Theme.Palette.textPrimary.opacity(0.08), lineWidth: 1))
    }

    @ViewBuilder private func creditLine(_ label: String, _ names: ArraySlice<String>) -> some View {
        if !names.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Text(label)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: 64, alignment: .leading)
                Text(verbatim: names.map(\.addonDisplayText).joined(separator: ", "))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Series hero Resume/Play affordance (mirrors tvOS DetailView.seriesPrimaryEpisode)

    /// VortX's OWN watched episode-id set for the open series: the engine's computed set for
    /// engine-history profiles, the profile overlay's set otherwise, the exact same
    /// invariant tvOS uses for its ticks, dimming, and primary-episode pick.
    ///
    /// This is the AUTHORITATIVE set. Use it for any decision about the user's own place in the show
    /// (resume). `watchedSet` below adds the optional Trakt mirror on top for display.
    private var localWatchedSet: Set<String> {
        guard let m = meta else { return [] }
        if core.usesNativeProfileState {
            return Set(core.metaDetails?.watchedVideoIds ?? [])
        }
        return profiles.activeUsesEngineHistory
            ? core.metaDetails.map { core.effectiveWatchedVideoIDs(for: $0) } ?? []
            : profiles.watchedVideoIds(forMeta: m.id)
    }

    /// `localWatchedSet` plus the episodes Trakt says are watched (opt-in import only, empty otherwise).
    /// Additive: the union can only ADD a tick to an episode VortX has no record of, never remove one, so
    /// the VortX account stays the authority on what you watched. Drives ticks, dimming, the first-unwatched
    /// season, and the show rollup. NOT the resume decision (see `seriesPrimaryEpisode`).
    private var watchedSet: Set<String> {
        guard let m = meta else { return [] }
        let local = localWatchedSet
        guard let videos = m.videos, !videos.isEmpty else { return local }
        return local.union(TraktEpisodeShadow.watchedVideoIDs(showIdentity: m.id, videos: videos))
    }

    /// Show-level watched rollup (issue #143): a series reads as watched once every AIRED, regular-season
    /// episode is watched, so unaired episodes and Season 0 specials never hold a finished show back, and a
    /// series whose episodes were MARKED (not played) still flips the poster badge even though the engine's
    /// library `times_watched` stays 0. Read-only: fed into WatchedIndex, never a write. Called on appear and
    /// whenever the watched set or the episode list changes.
    private func publishSeriesWatchRollup() {
        guard let m = meta, let videos = m.videos, !videos.isEmpty else { return }
        WatchedIndex.shared.noteSeriesWatched(m.id,
            isFullyWatched: SeriesWatched.isFullyWatched(videos: videos, watched: watchedSet))
    }

    /// Series hero: a primary "Resume S#E#" / "Play S#E#" button (with a progress stripe when the
    /// resume episode is partially watched), then the trailer + library chips, the touch/Mac twin
    /// of the tvOS series hero. Tapping it pushes that episode's source list (the same screen an
    /// episode-row tap opens), so the user still picks the source.
    private var seriesHeroActions: AnyView {
        let primary = meta?.videos.flatMap { seriesPrimaryEpisode($0) }
        let primaryProgress = primary.map { episodeProgress($0.video) } ?? 0
        let primaryResumeSeconds: Double? = primary.flatMap {
            if $0.video.id == validInitialVideoID, let validInitialResumeSeconds {
                return validInitialResumeSeconds
            }
            return $0.isResume ? primaryEpisodeResumeSeconds($0.video) : nil
        }
        return AnyView(VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let meta {
                let copies = downloads.playableDownloads(libraryID: meta.id, type: meta.type)
                if !copies.isEmpty { DownloadedTitleChoices(copies: copies, onPlay: playDownloadedCopy) }
            }
            // Full-width primary episode CTA on its own line (matches the movie Play button), with the
            // resume stripe just beneath it.
            if let m = meta, let primary {
                // Same per-platform CTA cap as the movie Play button (#6): comfortable on Mac, wide on touch.
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    heroPrimaryRow {
                        NavigationLink {
                            iOSEpisodeStreams(meta: m, video: primary.video, season: primary.video.season ?? 1,
                                  detailSeason: detailSeason,
                                  seasonEpisodes: sortedEpisodes(m.videos ?? []),
                                  initialStartAtSeconds: primaryResumeSeconds,
                                  initialResumeFromLink: initialResumeFromLink && primary.video.id == validInitialVideoID && validInitialResumeSeconds != nil,
                                  initialTraktSessionID: initialTraktSessionID,
                                  initialContinueWatchingIntent: initialContinueWatchingIntent,
                                  initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                  playbackQueueToken: playbackQueueToken?.routingToken(
                                    contentID: m.id, videoID: primary.video.id, type: "series"))
                        } label: {
                            Label(primaryEpisodeLabel(primary.video, isResume: primary.isResume,
                                                      resumeSeconds: primaryResumeSeconds),
                                  systemImage: "play.fill")
                        }
                        .buttonStyle(HeroPlayButtonStyle())
                    }
                    // The resume stripe sits under Play only, so the Trailer beside it stays Play's height.
                    if primary.isResume, primaryProgress > 0.01 {
                        iOSProgressStripe(value: primaryProgress)
                            .frame(maxWidth: heroCtaMaxWidth)
                    }
                }
            }
            // Secondary actions wrap beneath. FlowLayout keeps each chip at its natural width and drops
            // overflow onto the next line under the hero's hard width cap (prevents "Tr / ail / er" slivers).
            FlowLayout(spacing: Theme.Space.sm) {
                #if !os(tvOS)
                if let m = meta, let video = primary?.video {
                    WatchPartyEntry(meta: .init(libraryId: m.id, videoId: video.id, type: "series", name: m.name,
                        poster: m.poster, season: video.season, episode: video.episode),
                        overview: detailOptions.hideSynopsis ? nil : heroOverview, artwork: m.poster,
                        onInteraction: { cancelPendingQuickWatch() })
                }
                // Offline (#30): open the pre-download quality picker for the primary episode, the series twin
                // of the movie Download chip. Gated on the primary episode resolving; the chip reflects state.
                if let primary {
                    downloadChip(videoId: primary.video.id, ready: true) {
                        Task { await presentSeriesDownloadPicker(primary.video) }
                    }
                }
                #endif
                trailerButton
                iOSLibraryChip(expectedID: metaRequestID, expectedType: effectiveType)
                iOSWatchlistChip()
                if let meta { SeriesReminderButton(meta: meta).id(meta.id) }
                ratingChip(videoID: primary?.video.id)
                if presentation == nil, liveChannelPage == nil {
                    TraktCommentsButton(expectedID: metaRequestID, expectedType: effectiveType) {
                        cancelPendingQuickWatch()
                        trackerPlaybackTask?.cancel()
                        WatchPartyLobby.shared.sources.manualPick(videoID: primary?.video.id)
                    }
                }
                // "I'm watching this" on Trakt, for a cinema or someone else's TV. A series checks into an
                // EPISODE, so it passes the same episode the Play button above would start; the chip hides
                // itself when none has resolved, since a whole show cannot be checked into.
                TraktCheckinChip(expectedID: metaRequestID, expectedType: effectiveType, season: primary?.video.season, episode: primary?.video.episode, videoID: primary?.video.id)
                if let meta, !meta.indicatesLive, meta.showDetailCredits, meta.permitsRelease,
                   let candidate = PlaybackTitleQueuePolicy.Candidate(
                    contentID: meta.id, type: effectiveType, title: meta.name
                ) { PlaybackTitleQueueButton(candidate: candidate, onInteraction: { randomPickPlayIntent?.revoke() }) }
                shareChip
            }
        }
        .padding(.top, Theme.Space.xs))
    }

    /// Resume position (the saved episode, if not yet watched) vs the first unwatched episode,
    /// vs the first episode, a straight port of the tvOS `seriesPrimaryEpisode`.
    /// The season of the episode the viewer was last on (from the resume videoId), decoupled from the
    /// watched-gate seriesPrimaryEpisode applies, so opening a series from Continue Watching lands on the season
    /// you were last in even after that episode is marked watched. nil when there is no resume position. Mirrors
    /// the tvOS DetailView helper; seriesPrimaryEpisode still drives the Resume/Play button unchanged.
    private func resumeSeasonHint(_ videos: [CoreVideo]) -> Int? {
        if let offer = initialTraktNextEpisodeOffer {
            guard let m = meta else { return nil }
            return offer.matchingVideo(metaID: m.id, type: m.type, videos: videos)?.season
        }
        if let preferredID = newerPlaybackVideoID ?? validInitialVideoID,
           let season = sortedEpisodes(videos).first(where: { $0.id == preferredID })?.season {
            return season
        }
        guard let m = meta else { return nil }
        guard let videoId = core.detailEpisodePosition(id: m.id, type: m.type)?.videoId else { return nil }
        return sortedEpisodes(videos).first { $0.id == videoId }?.season
    }

    private func seriesPrimaryEpisode(_ videos: [CoreVideo]) -> (video: CoreVideo, isResume: Bool)? {
        guard let m = meta else { return nil }
        let sorted = sortedEpisodes(videos)
        if let offer = initialTraktNextEpisodeOffer {
            guard let video = offer.matchingVideo(metaID: m.id, type: m.type, videos: videos),
                  !localWatchedSet.contains(video.id) else { return nil }
            return (video, false)
        }
        if let preferred = DetailEpisodeTargetPolicy.preferred(
            orderedIDs: sorted.map(\.id), initialVideoID: validInitialVideoID,
            initialResumeSeconds: validInitialResumeSeconds, newerPlaybackID: newerPlaybackVideoID,
            localWatched: localWatchedSet, watched: watchedSet,
            initialIsExact: initialVideoID == nil && linkEpisodeVideoID != nil
                || (initialVideoID != nil && playbackQueueToken != nil),
            mayAdvanceTo: { ReleaseAgenda.episodeHasAired(sorted[$0].released) }),
           let video = sorted.first(where: { $0.id == preferred.videoID }) {
            return (video, preferred.isResume)
        }
        // Wait for the requested identity instead of inventing S0E1 from a partial metadata response.
        if newerPlaybackVideoID != nil || validInitialVideoID != nil { return nil }
        let watched = watchedSet
        // RESUME is decided against VortX's OWN watched set, never the Trakt-unioned one. The resume
        // position and the local watched flag are two halves of one fact this device recorded: "you are
        // partway through this episode". A Trakt watched flag on that same episode is a staler claim from
        // an optional mirror (you finished it elsewhere, or on an account that scrobbles other devices),
        // and if it were allowed to answer here it would suppress the Resume button and jump the user to
        // the NEXT episode with their half-watched one silently abandoned. The VortX account is primary:
        // it alone decides where you are. Trakt only contributes below, to skip episodes VortX has no
        // record of at all.
        if let resume = core.detailEpisodePosition(id: m.id, type: m.type), resume.timeOffsetMs > 0,
           let video = sorted.first(where: { $0.id == resume.videoId }),
           !localWatchedSet.contains(video.id) {
            return (video, true)
        }
        if let next = EpisodeDefaultSelectionPolicy.firstUnwatched(in: sorted, season: { $0.season },
                                                                   isWatched: { watched.contains($0.id) },
                                                                   mayAdvancePast: { ReleaseAgenda.episodeHasAired($0.released) }) {
            return ReleaseAgenda.episodeHasAired(next.released) ? (next, false) : nil
        }
        return EpisodeDefaultSelectionPolicy.fallback(in: sorted, season: { $0.season })
            .flatMap { ReleaseAgenda.episodeHasAired($0.released) ? ($0, false) : nil }
    }

    private func primaryEpisodeLabel(_ video: CoreVideo, isResume: Bool, resumeSeconds: Double? = nil) -> String {
        let prefix = isResume ? String(localized: "Resume") : String(localized: "Play")
        let base: String = {
            guard let season = video.season else { return "\(prefix) \(String(localized: "Episode")) \(video.episodeNumber)" }
            return "\(prefix) S\(season) E\(video.episodeNumber)"
        }()
        // On a resume, append where playback picks up ("Resume S1 E3 · 1:03"); mirrors the movie button.
        if let timecode = resumeSeconds.flatMap(resumeTimecode) { return "\(base)  ·  \(timecode)" }
        return base
    }

    /// Only the selected episode can inherit the saved position.
    private func primaryEpisodeResumeSeconds(_ video: CoreVideo) -> Double? {
        guard let m = meta else { return nil }
        guard let saved = core.detailEpisodePosition(id: m.id, type: m.type) else { return nil }
        guard saved.timeOffsetMs > 0, saved.videoId == video.id else { return nil }
        return saved.timeOffsetMs / 1000
    }

    private func sortedEpisodes(_ videos: [CoreVideo]) -> [CoreVideo] {
        videos.sorted {
            let leftSeason = $0.season ?? 0
            let rightSeason = $1.season ?? 0
            if leftSeason != rightSeason { return leftSeason < rightSeason }
            let leftEpisode = $0.episode ?? 0
            let rightEpisode = $1.episode ?? 0
            if leftEpisode != rightEpisode { return leftEpisode < rightEpisode }
            return $0.id < $1.id
        }
    }

    /// The episode the list opens on: one in progress, else the first unwatched from the episode last played
    /// onwards (so finishing a season moves on to the next), else the first unwatched anywhere, specials last.
    /// Nil once everything is watched.

    // BEGIN RANDOM PICK EPISODE HELPERS
    private var randomEpisodeScope: String { "detail:\(metaRequestID):\(effectiveType)" }

    private func selectRandomEpisode(_ choice: RandomPickPolicy.Shuffle? = nil) {
        cancelPendingQuickWatch() // A new manual selection supersedes queued Library Play.
        guard let currentMeta = meta else { clearRandomEpisodePick(); return }
        guard let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { clearRandomEpisodePick(); return }
        guard playbackQueueToken == nil, initialTraktNextEpisodeOffer == nil,
              let option = choice ?? randomEpisodeShuffle?.choice,
              let shuffle = EpisodeShuffleAdmission(choice: option, meta: currentMeta, core: core, profiles: profiles)
        else { clearRandomEpisodePick(); randomEpisodeUnavailable = true; return }
        let candidates = shuffle.candidates(core: core, profiles: profiles)
        let currentID = core.detailEpisodePosition(id: currentMeta.id, type: currentMeta.type)?.videoId
        var generator = SystemRandomNumberGenerator()
        randomEpisodeShuffle = shuffle
        randomEpisodeAccess = access
        randomEpisodeSource = RandomPickPolicy.EpisodeSource(currentMeta)
        randomEpisodePreview = randomEpisodeSession.selectEpisode(
            candidates, type: currentMeta.type, options: option, currentID: currentID,
            profileID: profiles.activeID, scope: randomEpisodeScope, using: &generator)
        if randomEpisodePreview == nil { clearRandomEpisodePick(); randomEpisodeUnavailable = true }
    }

    private func currentRandomEpisode(_ origin: RandomPickPolicy.Ticket) -> (CoreMetaItem, CoreVideo)? {
        guard randomEpisodeSession.ticket == origin else { return nil }
        guard let currentMeta = meta,
              RandomPickPolicy.EpisodeSource(currentMeta) == randomEpisodeSource else {
            clearRandomEpisodePick(); return nil
        }
        let current = randomEpisodeShuffle?.candidates(core: core, profiles: profiles)
            .first { $0.id == origin.record.identity.id }
        guard randomEpisodeSession.accepts(origin, profileID: profiles.activeID, scope: randomEpisodeScope,
                ownerIsCurrent: randomEpisodeAccess?.isCurrent(profiles: profiles, core: core) == true,
                currentRecord: current.map { RandomPickPolicy.episodeRecord($0, type: currentMeta.type) }),
              let current else { clearRandomEpisodePick(); return nil }
        return (currentMeta, current)
    }

    /// The full pool was admitted on the explicit action. Immutable source equality conserves
    /// membership/ambiguity while queued playback only checks this selected record and date.
    private func pendingRandomEpisodeOriginIsCurrent(_ origin: RandomPickPolicy.Ticket, video: CoreVideo,
                                                     source: RandomPickPolicy.EpisodeSource) -> Bool {
        guard randomEpisodeSession.ticket == origin, let currentMeta = meta,
              RandomPickPolicy.EpisodeSource(currentMeta) == source,
              let shuffle = randomEpisodeShuffle, shuffle.permits(video, core: core, profiles: profiles),
              RandomPickPolicy.eligibleEpisodes([video], now: Date()).contains(video) else { return false }
        return randomEpisodeSession.accepts(origin, profileID: profiles.activeID, scope: randomEpisodeScope,
            ownerIsCurrent: randomEpisodeAccess?.isCurrent(profiles: profiles, core: core) == true,
            currentRecord: RandomPickPolicy.episodeRecord(video, type: currentMeta.type))
    }

    private func pickRandomEpisodeAgain(_ origin: RandomPickPolicy.Ticket) {
        guard currentRandomEpisode(origin) != nil else { return }
        selectRandomEpisode()
    }

    private func openRandomEpisode(_ origin: RandomPickPolicy.Ticket, autoPlay: Bool) {
        guard let (currentMeta, current) = currentRandomEpisode(origin), let access = randomEpisodeAccess else { return }
        randomEpisodeRoute?.intent?.revoke()
        let intent = autoPlay ? RandomPickPlayIntent(ticketID: origin.id, access: access) {
            randomEpisodeRoute?.ticket == origin && pendingRandomEpisodeOriginIsCurrent(origin, video: current, source: RandomPickPolicy.EpisodeSource(currentMeta))
        } : nil
        randomEpisodeRoute = RandomPickEpisodeRoute(ticket: origin, meta: currentMeta, video: current,
            orderedEpisodes: (currentMeta.videos ?? []).orderedBySeasonEpisode, access: access, autoPlay: autoPlay, intent: intent)
        if let intent, !intent.bind(meta: currentMeta, video: current, core: core, profiles: profiles) {
            clearRandomEpisodePick(); return
        }
        randomEpisodePreview = nil
    }

    private var randomEpisodePreviewPresented: Binding<Bool> {
        Binding(get: { randomEpisodePreview != nil }, set: { presented in
            guard !presented else { return }
            if randomEpisodeRoute == nil { clearRandomEpisodePick() }
            else { randomEpisodePreview = nil }
        })
    }

    private var randomEpisodePresented: Binding<Bool> {
        Binding(get: { randomEpisodeRoute != nil }, set: { if !$0 { clearRandomEpisodePick() } })
    }

    @ViewBuilder private var randomEpisodeDestination: some View {
        if let route = randomEpisodeRoute,
           randomEpisodeSession.ticket == route.ticket, profiles.activeID == route.ticket.profileID,
           (route.intent?.routeIsCurrent(core: core, profiles: profiles)
            ?? route.access.isNavigationCurrent(profiles: profiles, core: core)) {
            // This explicit action owns no parent Continue Watching/Trakt offer or offset.
            iOSEpisodeStreams(meta: route.meta, video: route.video, season: route.video.season ?? 0,
                              seasonEpisodes: route.orderedEpisodes, autoPlayOnAppear: route.autoPlay,
                              randomPickPlayIntent: route.intent, suppressPreferenceAutoPlay: true)
        }
    }

    private func clearRandomEpisodePick() {
        randomEpisodeRoute?.intent?.revoke()
        randomEpisodePreview = nil
        randomEpisodeRoute = nil
        randomEpisodeSource = nil
        randomEpisodeShuffle = nil
        randomEpisodeAccess = nil
        randomEpisodeSession.clear()
    }
    // END RANDOM PICK EPISODE HELPERS

    private func episodeListTarget(_ videos: [CoreVideo]) -> CoreVideo? {
        if initialTraktNextEpisodeOffer != nil { return seriesPrimaryEpisode(videos)?.video }
        let sorted = sortedEpisodes(videos)
        let watched = watchedSet
        if let primary = seriesPrimaryEpisode(videos), primary.isResume { return primary.video }
        if let last = lastPlayedVideoID, let index = sorted.firstIndex(where: { $0.id == last }),
           let next = sorted[index...].first(where: { !watched.contains($0.id) }) { return next }
        return sorted.first { !watched.contains($0.id) && ($0.season ?? 1) > 0 } ?? sorted.first { !watched.contains($0.id) }
    }

    /// The episode last played: the Continue Watching / newer playback identity, else the saved resume entry.
    private var lastPlayedVideoID: String? {
        if let id = newerPlaybackVideoID ?? validInitialVideoID { return id }
        guard let m = meta else { return nil }
        return core.detailEpisodePosition(id: m.id, type: m.type)?.videoId
    }

    /// First-unwatched season in air order, used for the initial season selection.
    private var firstUnwatchedSeason: Int? {
        guard let videos = meta?.videos else { return nil }
        let watched = watchedSet
        return EpisodeDefaultSelectionPolicy.firstUnwatched(in: sortedEpisodes(videos), season: { $0.season },
                                                             isWatched: { watched.contains($0.id) })?.season
    }

    /// Apply the preferred episode-list season: the Continue-Watching resume-season hint, else first-unwatched,
    /// else the first non-special, else 1. Re-applies (guarded by didApplySeason so a manual tap wins) until it
    /// lands on a season present in `seasons`, so a large series whose episodes stream in after the list first
    /// appears still opens on the season you were last watching. Mirrors the tvOS CoreSeasonedEpisodes resolver.
    private func applyEpisodeSeason(_ seasons: [Int]) {
        guard let videos = meta?.videos else { return }
        if initialTraktNextEpisodeOffer != nil {
            guard let exact = episodeListTarget(videos)?.season, seasons.contains(exact) else { return }
            season = exact; didApplySeason = true
            return
        }
        // Wait for the watch history: choosing before it lands would lock the page onto a finished season.
        if !didApplySeason, episodeRailHistoryReady {
            let preferred = episodeListTarget(videos)?.season ?? resumeSeasonHint(videos) ?? firstUnwatchedSeason
                ?? seasons.first { $0 > 0 } ?? seasons.first ?? 1
            // Chosen once, with the history in hand; a later mark never moves the page to another season.
            if seasons.contains(preferred) { season = preferred; didApplySeason = true }
        }
        if !seasons.contains(season) { season = seasons.first { $0 > 0 } ?? seasons.first ?? 1 }
    }

    /// 0…1 watch progress for one episode (overlay or engine source, matching the resume invariant).
    private func episodeProgress(_ v: CoreVideo) -> Double {
        guard let m = meta else { return 0 }
        guard let saved = core.detailEpisodePosition(id: m.id, type: m.type), saved.videoId == v.id else { return 0 }
        return saved.progress
    }

    /// Share only the title identified by the resident page, never the incoming route or provider text.
    private var titleShareURL: URL? {
        guard let m = meta, !LiveTypes.contains(type), m.behaviorHints?.hasScheduledVideos != true else { return nil }
        return VortXLink.titleShareURL(type: m.type, id: m.id)
    }

    @ViewBuilder private var shareChip: some View {
        if let url = titleShareURL {
            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                .buttonStyle(ChipButtonStyle())
        }
    }

    /// Copy every playable (direct / debrid / HLS) stream link for this title to the clipboard, newline
    /// separated, for pasting into a debrid panel or another player. Torrent sources with no direct URL are
    /// skipped (they only resolve through the embedded server at play time).
    private func copyAllLinks(_ groups: [CoreStreamSourceGroup]) {
        let urls = groups.flatMap { $0.streams }.compactMap {
            $0.mediaServerPlaybackURL == nil ? $0.playableURL?.absoluteString : nil
        }
        guard !urls.isEmpty else { return }
        let text = urls.joined(separator: "\n")
        #if os(macOS)
        let pb = NSPasteboard.general; pb.clearContents(); pb.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    private func playDownloadedCopy(_ candidate: AppleDownloadedPlayback) {
        guard presentation == nil else { return }
        cancelPendingQuickWatch()
        let launchID = UUID()
        downloadLaunchID = launchID
        Task { @MainActor in
            let prepared = await candidate.prepareForPlayback(core: core)
            guard presentation == nil, downloadLaunchID == launchID, let prepared else { return }
            presentation = .player(.downloaded(prepared.copy, resume: prepared.resume))
        }
    }

    // MARK: Movie Watch Now + sources

    /// The movie hero action row, the touch/Mac twin of the tvOS detail action set: a **Watch**
    /// button (best ranked source), **Quality** and session **Audio** pickers, a one-launch **Player**
    /// picker, a **Sources** button (scrolls to the grouped per-add-on list below), and **Add to Library**,
    /// plus the trailer chip when one exists. Wraps onto a second line on a narrow phone.
    private func watchNow(scrollToSources: @escaping () -> Void) -> AnyView {
        let (groups, rankedBest) = rankedMovie()
        let earlyWatch = sourceList.earlyWatchOffer.flatMap { canWatchMovieEarly ? $0 : nil }
        let displayedBest = earlyWatch?.stream ?? rankedBest
        let primaryReady = displayedBest != nil && (sourceList.isSettled || earlyWatch != nil)
        let sourceTotal = groups.reduce(0) { $0 + $1.streams.count }
        // FlowLayout so the action chips wrap to a new line on a narrow phone instead of compressing into
        // vertical slivers ("Sou / rce") under the hero's hard width cap.
        return AnyView(VStack(alignment: .leading, spacing: Theme.Space.md) {
            WatchPartySourceChoice(meta: moviePlaybackMeta, list: sourceList, pin: sourcePin, play: { stream, origin, grant in
                guard presentation == nil, playbackQueueToken == nil, let url = stream.playableURL(isEpisode: false) else { return }
                await playStream(stream, url: url, sourceOrigin: origin, partyLaunch: grant)
            }, chooseAnother: { cancelPendingQuickWatch(); scrollToSources() })
            if let copy = downloads.playableDownload(for: moviePlaybackMeta) {
                Button { playDownloadedCopy(copy) } label: {
                    Label("Play downloaded", systemImage: "play.fill")
                }
                .buttonStyle(ChipButtonStyle())
            }
            // The primary CTA is a big, high-contrast rounded Play button on its own line, the
            // cinematic-media-app hero action, no longer one small chip lost in a wrapping row.
            // Width-capped per platform (heroCtaMaxWidth) so it doesn't span the whole Mac window (#6).
            heroPrimaryRow {
                Button {
                    guard cinemaIntro == nil else { return }
                    if let displayedBest, presentCinemaIntro(displayedBest, early: earlyWatch) { return }
                    if let earlyWatch, let displayedBest {
                        watchEarlyMovie(displayedBest, offer: earlyWatch)
                    } else if sourceList.isSettled {
                        Task {
                            guard sourceList.isSettled, let displayedBest, movieBest == displayedBest else {
                                moviePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                                return
                            }
                            await playMovie(explicitSourceChoice: true)
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Space.sm) {
                        // Spin while resolving (preparing) AND while still waiting on add-ons, so the gated
                        // "Finding best… X/Y" state reads as busy, matching the source-list control bar.
                        if preparing || (!primaryReady && movieLoadingSources) { ProgressView().tint(Theme.Palette.onAccent) }
                        else { Image(systemName: "play.fill") }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(movieLabel(ready: primaryReady))
                            // #11: the selected source's spec line rides inside the CTA (resolution ·
                            // DV/HDR · flavor · size), so one glance says WHAT Play will play.
                            if !preparing, primaryReady, let s = displayedBest, let detail = primarySourceDetail(s) {
                                Text(detail)
                                    .font(Theme.Typography.label)
                                    .foregroundStyle(Theme.Palette.onAccent.opacity(0.82))
                                    .lineLimit(1).truncationMode(.tail)
                            }
                        }
                    }
                }
                .buttonStyle(HeroPlayButtonStyle())
                .focused($movieWatchFocused)
                .disabled(!primaryReady || preparing)
                .opacity(primaryReady || movieLoadingSources || preparing ? 1 : 0.55)
            }

            // D10: a secondary "Play from start" beside the primary "Resume · 1:03", shown only when a saved
            // resume position exists. Plays the SAME best stream from 0:00 without clearing the stored resume
            // point (the primary Resume still seeks to the saved position). Hidden for a fresh title (nothing
            // to restart) and while sources are still resolving.
            if preparation.canStopWaiting, let attempt = preparation.owner {
                Button { preparation.stopWaiting(for: attempt) } label: {
                    Label("Stop waiting", systemImage: "stop.circle")
                }
                .buttonStyle(ChipButtonStyle())
                .accessibilityHint("Stops waiting here. A download already started on TorBox can continue.")
            }

            if movieReady, movieResumeSeconds != nil {
                Button { Task { await playMovie(fromStart: true, explicitSourceChoice: true) } } label: {
                    Label("Play from start", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(ChipButtonStyle())
                .disabled(preparing)
            }

            // "Resume from 41:23": a position Trakt holds from another device that is ahead of this one's.
            // A SUGGESTION, never an override: the primary CTA above still plays from THIS device's own
            // saved position, and tapping this only changes where this one playback begins (the same seam
            // "Play from start" uses). Nothing here writes engine state, the account, or Trakt. Hidden
            // unless the user opted in, and hidden while sources resolve so it can never be a dead press.
            if movieReady, let suggestion = movieTraktSuggestion,
               let stamp = resumeTimecode(suggestion.seconds) {
                Button {
                    trackerPlaybackTask?.cancel()
                    trackerPlaybackTask = Task {
                        await playMovie(resumeSuggestion: suggestion, explicitSourceChoice: true)
                    }
                } label: {
                    Label("Resume from \(stamp)", systemImage: "arrow.triangle.branch")
                }
                .buttonStyle(ChipButtonStyle())
                .disabled(preparing)
            }

            // Secondary actions wrap beneath the CTA. FlowLayout keeps each chip at its natural width and
            // drops overflow onto the next line under the hero's hard width cap.
            FlowLayout(spacing: Theme.Space.sm) {
                WatchPartyEntry(meta: moviePlaybackMeta, overview: detailOptions.hideSynopsis ? nil : meta?.description, artwork: meta?.poster,
                                onInteraction: { cancelPendingQuickWatch() })
                qualityMenu(groups)
                movieAudioLanguageMenu
                launchPlayerMenu
                if let meta, !meta.indicatesLive, meta.showDetailCredits, meta.permitsRelease,
                   let candidate = PlaybackTitleQueuePolicy.Candidate(
                    contentID: moviePlaybackMeta.libraryId, type: moviePlaybackMeta.type,
                    title: moviePlaybackMeta.name
                ) { PlaybackTitleQueueButton(candidate: candidate, onInteraction: { cancelPendingQuickWatch() }) }

                #if !os(tvOS)
                // Offline (#30): open the pre-download quality picker, the offline twin of Watch Now. The chip
                // reflects state (idle / Downloading / Downloaded) so a tap gives visible feedback; `movieReady`
                // guarantees the sources are loaded when it fires (the source-list precondition).
                downloadChip(videoId: meta?.id ?? id, ready: movieReady) { presentMovieDownloadPicker() }
                #endif

                Button { scrollToSources() } label: {
                    Label(sourceTotal > 0 ? String(localized: "Sources · \(sourceTotal)") : String(localized: "Sources"),
                          systemImage: "list.bullet")
                }
                .buttonStyle(ChipButtonStyle(profileTinted: true))

                trailerButton
                iOSLibraryChip(expectedID: metaRequestID, expectedType: effectiveType)
                iOSWatchlistChip()
                ratingChip(videoID: moviePlaybackMeta.videoId)
                if presentation == nil, liveChannelPage == nil {
                    TraktCommentsButton(expectedID: metaRequestID, expectedType: effectiveType) {
                        cancelPendingQuickWatch()
                        trackerPlaybackTask?.cancel()
                        WatchPartyLobby.shared.sources.manualPick(videoID: moviePlaybackMeta.videoId)
                    }
                }
                // "I'm watching this" on Trakt, for a cinema or someone else's TV. A movie checks in whole,
                // so there is no episode to pass.
                TraktCheckinChip(expectedID: metaRequestID, expectedType: effectiveType)
                shareChip
            }
            // #16: why the recommended source was auto-picked - the rank decision the per-row tags don't show.
            if showSourceExplanations, !preparing, movieReady, let s = displayedBest, let reason = sourceList.sourceReasons?.recommendation(s) {
                Text(verbatim: reason)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .padding(.top, Theme.Space.xs))
    }

    /// Two-level Quality picker for the hero action row: resolution tier (4K / 1080p / 720p / Others),
    /// then the flavour variants inside it (Dolby Vision · Remux, HDR · Atmos, …). A native `Menu` with
    /// submenus is the touch/Mac idiom for the tvOS two-step quality `confirmationDialog`. Plays the
    /// chosen source straight through `playStream`. Hidden until at least one tier resolves.
    @ViewBuilder private func qualityMenu(_ groups: [CoreStreamSourceGroup]) -> some View {
        let tiers = sourceList.tiers
        if !tiers.isEmpty {
            Menu {
                ForEach(tiers, id: \.self) { tier in
                    Menu(tier) {
                        ForEach(StreamRanking.variantOptions(groups, tier: tier), id: \.stream.id) { option in
                            if let url = option.stream.playableURL {
                                Button(option.label) { Task { await playStream(option.stream, url: url, sourceOrigin: SourceOrigin(id: option.groupID, addon: option.addon)) } }
                            } else if option.stream.needsMovieFile || canResolveMovieWithoutURL(option.stream) {
                                Button(option.label) { Task { await playStream(option.stream, sourceOrigin: SourceOrigin(id: option.groupID, addon: option.addon)) } }
                            }
                        }
                    }
                }
                Divider()
                Button { copyAllLinks(groups) } label: { Label("Copy all links", systemImage: "doc.on.doc") }
            } label: {
                Label("Quality", systemImage: "chevron.up.chevron.down")
            }
            #if os(iOS)
            .menuStyle(.button)
            .buttonStyle(ChipButtonStyle(profileTinted: true, menu: true))
            #else
            .buttonStyle(ChipButtonStyle(profileTinted: true))
            #endif
        }
    }

    /// Movie-hero counterpart to `iOSSourceList.audioLanguageMenu`. The movie source list deliberately
    /// hides its primary control bar because the hero owns those actions, so the same session-only filter
    /// must be reachable here. This mutates only `SourceListModel.sessionAudioLanguages`: ranking refreshes
    /// for the current detail session, while the profile's preferred-audio setting remains untouched.
    @ViewBuilder private var movieAudioLanguageMenu: some View {
        let selected = sourceList.sessionAudioLanguages?.first
        let selectedLabel = selected.flatMap { code in
            TrackPreferences.commonLanguages.first(where: { $0.id == code })?.label
        }
        Menu {
            Button("Auto") { sourceList.sessionAudioLanguages = nil }
            ForEach(TrackPreferences.commonLanguages, id: \.id) { lang in
                Button(lang.label) { sourceList.sessionAudioLanguages = [lang.id] }
            }
        } label: {
            Label(selectedLabel ?? "Audio",
                  systemImage: "captions.bubble")
        }
        #if os(iOS)
        .menuStyle(.button)
        .buttonStyle(ChipButtonStyle(selected: selected != nil, profileTinted: true, menu: true))
        #else
        .buttonStyle(ChipButtonStyle(selected: selected != nil, profileTinted: true))
        #endif
        .accessibilityLabel("Audio")
        .accessibilityValue(selectedLabel ?? "Auto")
        .accessibilityHint("Changes source ranking for this title without changing your saved audio preference.")
    }

    private var launchPlayerLabel: String {
        switch launchEnginePreference {
        case .mpv: return "VortX Player"
        case .avfoundation: return "AVPlayer when compatible"
        #if VORTX_AETHER_ENGINE
        case .aether: return "AetherEngine"
        #endif
        case .auto, .none: return "Player"
        }
    }

    private var launchPlayerMenu: some View {
        Menu {
            Button("Auto") { launchEnginePreference = nil }
            Button("VortX Player") { launchEnginePreference = .mpv }
            Button("AVPlayer when compatible") { launchEnginePreference = .avfoundation }
            #if VORTX_AETHER_ENGINE
            if PlayerEngineRouter.aetherEngineAvailable {
                Button("AetherEngine") { launchEnginePreference = .aether }
            }
            #endif
        } label: {
            Label(launchPlayerLabel, systemImage: "play.rectangle")
        }
        #if os(iOS)
        .menuStyle(.button)
        .buttonStyle(ChipButtonStyle(selected: launchEnginePreference != nil, profileTinted: true, menu: true))
        #else
        .buttonStyle(ChipButtonStyle(selected: launchEnginePreference != nil, profileTinted: true))
        #endif
        .accessibilityLabel("Player for next launch")
        .accessibilityHint("AVPlayer is used only for compatible sources. Other sources use the safe VortX route.")
    }

    /// The full source list for a movie. The presentation now mirrors tvOS: a quality picker, an
    /// "All sources" toggle, per-add-on filter chips, and the streams grouped under collapsible
    /// per-add-on headers (so a title returning thousands of sources doesn't bury one add-on). The
    /// component owns the filter / collapse state; it plays a chosen source through `playStream`.
    private func detailHandoffIsCurrent(_ route: SourcePlayerChoicePolicy.HandoffRoute) -> Bool {
        route.generation == quickWatchRouteGeneration && presentation == nil &&
            initialContinueWatchingIntent?.isCurrent() != false
    }

    @ViewBuilder private var sourceSection: some View {
        // While the player/trailer cover is up, skip the expensive rankedGroups(displayGroups(...)) pass and
        // pass an empty list + isSuspended, so the mounted-but-hidden detail stops rebuilding the source list
        // behind the video. The list restores unchanged on player close (presentation flips back to nil).
        let suspended = presentation != nil
        if !suspended { MediaServerSourceNotices(source: mediaServers, target: mediaServerTarget) }
        let confirmedCache = debridCache.confirmedCacheSnapshot
        iOSSourceList(
            groups: suspended ? [] : rankedMovie().groups,
            sourceRows: suspended ? [] : sourceList.quickFilterGroups,
            sourceAddonIDs: suspended ? [] : sourceList.sourceAddonIDs,
            sourceReasons: suspended ? nil : sourceList.sourceReasons,
            progressStreamID: nil,
            libraryModel: sourceList,
            playbackMeta: moviePlaybackMeta,
            handoffRoute: .init(generation: quickWatchRouteGeneration),
            handoffRouteIsCurrent: detailHandoffIsCurrent,
            states: !suspended && sourceList.isSettled ? core.streamAddonStates() : [],
            sourcesSettled: sourceList.isSettled,
            continuity: rememberedQuality,
            pinContext: pinContext,
            cachedHashes: confirmedCache.hashes,
            checkedSwarms: torboxSearch.currentSwarmCounts(),
            cachedUsenetURLs: confirmedCache.usenetURLs,
            unresolvedTorrentResolutionAvailable: debridKeys.hasAnyKey,
            // Hero already shows Watch + Quality + the "Sources" scroll button, so suppress this list's
            // duplicate control bar; the grouped per-add-on list shows directly instead.
            showsPrimaryControls: false,
            retryServerSelection: retryServerSelection,
            play: { stream, url in Task { await playStream(stream, url: url) } },
            playUnresolvedSource: { stream, origin, preference in
                Task { await playStream(stream, sourceOrigin: origin, enginePreference: preference) }
            },
            playWithAddon: { stream, url, origin, preference in
                Task { await playStream(stream, url: url, sourceOrigin: origin, enginePreference: preference) }
            },
            playWithEngine: { stream, url, preference in
                Task { await playStream(stream, url: url, enginePreference: preference) }
            },
            playPrivately: { session in
                guard presentation == nil, playbackQueueToken == nil, !preparing, liveChannelPage == nil,
                      !LiveTypes.contains(effectiveType), initialTraktNextEpisodeOffer == nil,
                      !WatchPartyLobby.shared.isPartyPage(watchPartyPage) else { return false }
                cancelPendingQuickWatch()
                downloadLaunchID = nil
                presentation = .privatePlayback(session)
                return true
            },
            launchEnginePreference: launchEnginePreference,
            onLaunchEnginePreferenceChange: { launchEnginePreference = $0 },
            bestStream: sourceList.best,
            resolutionTiers: sourceList.tiers,
            sessionAudioLanguages: sourceList.sessionAudioLanguages,
            onSessionAudioLanguageChange: { sourceList.sessionAudioLanguages = $0 },
            download: movieDownloadHandler,
            allowsSourceDownload: { sourcesOwner.allows($0) },
            serverSource: mediaServers, serverTarget: mediaServerTarget,
            isSuspended: suspended,
            refind: refindEnabled ? { refindMovieSources() } : nil,
            quickFilters: sourceList.quickFilters,
            preparingQuickFilters: sourceList.preparingQuickFilters,
            onQuickFiltersChange: { sourceList.setQuickFilters($0) },
            onManualBest: { sourceList.setManualBest($0) },
            onShortlist: {
                cancelPendingQuickWatch()
                trackerPlaybackTask?.cancel()
                WatchPartyLobby.shared.sources.manualPick(videoID: moviePlaybackMeta.videoId)
            }
        )
        // Equatable gate: unrelated detail re-renders (progress ticks, hero state) skip re-diffing the
        // 1000+ row list; the groups compare is a buffer-identity fast path until the model republishes.
        .equatable()
        .padding(.horizontal, Theme.Space.md)
    }

    /// The per-row offline-download handler passed to the movie source list, present on iPhone/iPad/Mac,
    /// nil on tvOS (downloads are deferred there), so the list renders no Download affordance on tvOS.
    private var movieDownloadHandler: ((CoreStream, URL) -> Void)? {
        #if os(tvOS)
        return nil
        #else
        return { stream, url in
            let owner = sourcesOwner
            guard owner.ownsDevice else { return }
            Task { await downloadStream(stream, url: url, owner: owner) }
        }
        #endif
    }

    /// The id to dispatch a movie/live stream request with: the meta's imdb `defaultVideoId` (tt...) when
    /// the catalog id is non-imdb (tmdb:/kitsu:), else the catalog id. Falls back to the catalog id before
    /// the meta is loaded. This is what makes imdb-keyed stream add-ons match (the engine's own guess_stream
    /// uses the same default_video_id; we lost it by moving movies to an explicit streamPath).
    /// ID-FENCED (REQ-260721-30): it reads the meta only when that meta's own id is this page's id. It used
    /// to read the shared singleton directly, AROUND the residency guard, so title B could dispatch title A's
    /// still-resident default video id.
    ///
    /// It is deliberately NOT the pool identity. The pool key is a canonical title head; a stream request must
    /// carry the add-on's OWN video id verbatim, coordinates included, or imdb-keyed add-ons stop matching.
    /// Same title, different required shape: do not "unify" these two by canonicalizing this one.
    private var movieStreamId: String {
        if liveChannelPage?.provider != nil { return id }
        if let dv = meta?.behaviorHints?.defaultVideoId, !dv.isEmpty, dv != metaRequestID { return dv }
        return metaRequestID
    }

    /// Dispatch the movie/live stream request with the imdb-preferring stream id, unless those streams are
    /// already resident. No-op for series and until this title's meta has loaded (so movieStreamId can read
    /// the imdb defaultVideoId). The hasStreams guard keys on the EFFECTIVE id, so a re-dispatch loop can't
    /// form once the imdb-keyed streams arrive.
    private func loadMovieStreamsIfNeeded() {
        guard effectiveType != "series", liveChannelPage?.provider == nil,
              liveChannelPage?.isCurrent != false else { return }
        // Relaxed guard (build 137): the old `meta?.id == id` gate blocked streams whenever Cinemeta meta
        // was nil (a brand-new/unreleased title: tt at TMDB, not yet in Cinemeta -> "No sources found"
        // even though imdb-keyed add-ons would answer the tt). Fire streams either when this title's meta
        // is resident (the normal imdb-defaultVideoId path) OR, when meta is still absent, directly on the
        // catalog id IF it is itself an imdb tt id (the hub-card case). Non-imdb ids without meta still wait
        // (their stream id only resolves from the meta's defaultVideoId). The hasStreams guard keys on the
        // effective id, so this can't form a re-dispatch loop once the streams arrive.
        let metaResident = meta != nil
        guard metaResident || metaRequestID.hasPrefix("tt") else { return }
        let streamId = movieStreamId
        // Keep every ordinary response and usable inline source. Only a confirmed empty
        // inline-only movie can still need its first ordinary request.
        let details = core.metaDetails
        let hasStreams = details?.coversMovieLookup(for: metaRequestID, type: effectiveType,
                                                    streamID: streamId, isLive: liveChannelPage != nil) == true
        guard !hasStreams || (liveChannelPage == nil && streamId == metaRequestID
            && core.canLoadEmptyInlineMovie(streamId)) else { return }
        // Dispatch under the AUTHORITATIVE type (meta.type when resident), NOT the hub's TMDB movie/tv guess,
        // so a TV-movie / mini-series / anime the hub mis-typed still matches the add-on that indexes it. Log
        // a correction so a device/sim test can spot any residual (e.g. meta that never resolved under the guess).
        if effectiveType != type {
            VXProbe.log(
                "detail",
                "stream type corrected guess=\(type) meta=\(effectiveType) id=\(VXProbeRedaction.identityToken(metaRequestID))"
            )
        }
        sourcesOwner = NativeDownloadOwner()
        core.loadMeta(type: effectiveType, id: metaRequestID, streamType: effectiveType, streamId: streamId)
    }

    /// The RemoteConfig kill switch for the "Re-find sources" control (backend-first mandate). Baked ON, so a
    /// device that cannot reach RemoteConfig behaves exactly as today; an explicit remote OFF hides the control.
    private var refindEnabled: Bool {
        RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources)
    }

    /// Re-find sources for this movie/live title: bust the per-title auxiliary caches, force the engine to
    /// re-query the stream add-ons (Unload -> Load, not an eq_update no-op), and repaint the source list to
    /// its loading state. The engine re-load's onChange re-drives the auxiliary contributors. Uses the SAME
    /// stream args `loadMovieStreamsIfNeeded` dispatches, so imdb-keyed add-ons still match.
    private func refindMovieSources() {
        guard refindEnabled, liveChannelPage?.isCurrent != false else { return }
        torboxSearch.invalidateCachedResult(for: auxiliaryTarget)
        mediaServers.invalidateCache()
        sourceIndex.clearResults()
        sourceList.beginRefresh()
        sourcesOwner = NativeDownloadOwner()
        core.refindSources(type: effectiveType, id: metaRequestID,
                           streamType: effectiveType, streamId: movieStreamId, liveProvider: liveChannelPage?.provider)
    }

    /// The IMDb id to fetch MDBList ratings for: prefer the meta's imdb `defaultVideoId` (tt...) when the
    /// catalog id is non-imdb (tmdb:/kitsu:), else the catalog id when it is itself an imdb id.
    private var ratingsImdbID: String? {
        if let dv = meta?.behaviorHints?.defaultVideoId, dv.hasPrefix("tt") { return dv }
        return metaRequestID.hasPrefix("tt") ? metaRequestID : nil
    }

    /// The page's TWO resolved identities for the source paths, from the ONE shared resolver. Deliberately
    /// separate from `ratingsImdbID`: ratings, credits, and the subtitle fingerprint key on that value and are
    /// not part of this defect, while the pool and the IMDb-keyed TorBox index need a canonicalized title id
    /// (and the pool can additionally use a tmdb one). tvOS twin: DetailView.swift `CoreStreamList`.
    private var identityRoles: SourceIndexIdentity.Roles {
        SourceIndexIdentity.Roles(
            catalogID: id,
            defaultVideoID: meta?.behaviorHints?.defaultVideoId,
            currentVideoID: nil,
            kind: SourceIndexIdentity.ContentKind.from(type: effectiveType, liveTypes: LiveTypes.all)
        )
    }

    /// The page's resolved IMDb identity. ONE value: pool and TorBox take the same IMDb-only key.
    private var titleIdentity: SourceIndexIdentity.Resolved {
        SourceIndexIdentity.resolve(identityRoles)
    }

    @ViewBuilder private func ratingChip(videoID: String?) -> some View {
        if presentation == nil, liveChannelPage == nil {
            TrackerActionsButton(expectedID: metaRequestID, expectedType: effectiveType) {
                cancelPendingQuickWatch()
                trackerPlaybackTask?.cancel()
                WatchPartyLobby.shared.sources.manualPick(videoID: videoID)
            }
        }
    }

    /// The pool `content_key` for this title (P1). Movies key on the imdb id; a series detail keys on the
    /// show id (no season/episode here, since the detail page lists all sources across episodes). nil when
    /// no imdb id is known; the whole language-chip feature then no-ops.
    private var languageContentKey: String? {
        SubtitleReleaseFingerprint.contentKey(imdbId: ratingsImdbID)
    }

    /// P1: compute the "Also available in" chips from (a) the languages PARSED from the loaded stream names
    /// and (b) the crowd-sourced language index, then fire-and-forget a name-provenance contribution. Gated
    /// on `features.languageIndex` inside the clients; de-duped by owner, selection and language codes so it re-runs
    /// as sources arrive. Fail-soft: any miss leaves the row hidden.
    private func refreshLanguageChips() {
        // Gate the whole compute (incl. the TMDB spoken_languages verify fetch) on the master feature flag, so
        // it is a hard no-op when off rather than relying only on the per-client internal no-ops.
        guard LanguageIndexClient.isEnabled, let contentKey = languageContentKey,
              let target = core.currentMetaLoadTarget, target.metaID == metaRequestID else {
            langChipsDebounce?.cancel()
            return
        }
        let owner = PlaybackMutationTarget.capture(core: core)
        let epoch = core.streamsEpoch
        let imdb = ratingsImdbID
        let mediaType = type
        langChipsDebounce?.cancel()                            // supersede any in-flight settle
        langChipsDebounce = Task { @MainActor in
            @MainActor func current() -> Bool {
                guard !Task.isCancelled, LanguageIndexClient.isEnabled, languageContentKey == contentKey,
                      core.streamsEpoch == epoch, core.currentMetaLoadTarget == target,
                      let selected = core.metaDetails?.selected, selected.metaPath.id == target.metaID,
                      selected.streamPath?.id == target.streamID,
                      liveChannelPage?.isCurrent != false, selected.liveProvider == liveChannelPage?.provider else { return false }
                return owner.stillOwnsCurrentContext(core: core)
            }
            try? await Task.sleep(for: .milliseconds(Self.langChipsDebounceMs))
            guard current() else { return }
            // Group assembly walks every provider and stream. Only the settled request needs it.
            let snapshot = displayGroups(core.streamGroups())
            // AGGREGATE across EVERY loaded source for this title (all add-ons), scanning BOTH the stream `name`
            // AND its `description`, then split into AUDIO vs SUBTITLE claims. The heavy flatten + regex parse
            // runs OFF the main thread; audioSubCodes is pure/static so it is safe to call from the detached task.
            let observed = await Task.detached(priority: .utility) { () -> (audio: [String], sub: [String]) in
                let names = snapshot.flatMap { $0.streams }
                    .flatMap { [$0.name, $0.description] }
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                return LanguageIndexClient.audioSubCodes(fromNames: names)
            }.value
            guard current() else { return }
            // A returning page can have different display groups at the same epoch. Only
            // deduplicate verification after reading the current audio and subtitle evidence.
            let key = (contentKey, owner, target, observed.audio, observed.sub)
            if let langChipsKey, langChipsKey == key { return }
            // Fetch the community index AND TMDB's real spoken_languages in PARALLEL: the two verification
            // sources for a name-parsed audio claim. Both fail soft to nil (no signal), never falsely contradict.
            async let availabilityTask = LanguageIndexClient.fetch(contentKey: contentKey)
            async let spokenTask = TMDBClient.spokenLanguages(imdbID: imdb, type: mediaType)
            let availability = await availabilityTask
            let tmdbSpoken = await spokenTask
            guard current() else { return }
            langChipsKey = key
            // VERIFY: drop a name-only AUDIO language that BOTH TMDB (not in spoken_languages) and the community
            // (no/low count) contradict -- the false-claim fix. Subtitle + community + TMDB codes are kept.
            // The chip row is horizontally scrollable now (#8), so a wider cap fits without clutter.
            langChips = LanguageIndexClient.verifiedAvailabilityChips(observedAudio: observed.audio,
                                                                      observedSub: observed.sub,
                                                                      availability: availability,
                                                                      tmdbSpoken: tmdbSpoken,
                                                                      limit: 24)
            // Fire-and-forget: contribute the name-parsed codes so the index learns from real users.
            Task.detached {
                await LanguageIndexClient.contribute(contentKey: contentKey,
                                                     audioLangs: observed.audio,
                                                     subLangs: observed.sub,
                                                     provenance: "name")
            }
        }
    }

    /// Community source index (movie/live): the SERVE + HOARD driver. SERVE refreshes the pooled community
    /// sources for the title (gated on the Singularity toggle + sign-in inside the client), and HOARD
    /// fire-and-forgets the assembled source descriptors so the pool learns from this resolve. Both are
    /// fully gated + fail-soft in `SourceIndexClient` (consent / fleet flag / toggle / login), so this is a
    /// hard no-op when the feature is off. De-duped per title; safe to call as sources stream in.
    ///
    /// SIGN-IN IDENTITY: the SERVE read is gated on the VORTX-SYNC account, not the Stremio account. The moat
    /// token that un-gates `sources.vortx.tv` is minted from the VortX session bearer (`VortXSyncManager`), so
    /// a Stremio-only sign-in mints no token and the worker returns an empty `login_required` list. Gate on the
    /// same identity that mints the token so a signed-in VortX user actually sees pooled sources.
    private var auxiliaryTarget: SourceIndexIdentity.TargetResolution {
        SourceIndexIdentity.publicationTarget(identityRoles)
    }

    /// Media-server lookup also supports IMDb-less title matching. Its merge fence therefore uses an exact
    /// page token even when the indexed contributors have no canonical query id.
    private var mediaServerTarget: SourceIndexIdentity.MediaServerTarget? {
        guard !LiveTypes.contains(type), !LiveTypes.contains(effectiveType) else { return nil }
        return SourceIndexIdentity.mediaServerTarget(
            preferring: auxiliaryTarget, metaID: id
        )
    }

    private func refreshSourceIndex(torboxMerged: [CoreStreamSourceGroup]? = nil,
                                    providerByHash: [String: String] = [:]) {
        AuxiliarySourcePipeline.refresh(
            target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
            isSignedIn: VortXSyncManager.shared.isSignedIn
        )
        // HOARD: report the anonymized descriptors from the UNFILTERED assembled groups (the pool should see
        // torrents even when the user hides them locally). Includes the TorBox search sources. No user data.
        // Pool-EXCLUDED: the caller's torbox-base when it already merged one, else self-merge. NEVER the
        // Singularity-pool-inclusive set: hoarding the pool's own results back into itself would be wrong.
        // `providerByHash` tags each cached torrent with the provider the user's OWN cache-check confirmed.
        let groups = torboxMerged ?? AuxiliarySourcePipeline.torBoxMerged(
            into: core.streamGroups(), target: auxiliaryTarget, torBox: torboxSearch
        )
        guard !groups.isEmpty else { return }
        let target = auxiliaryTarget
        Task.detached {
            await AuxiliarySourcePipeline.hoard(
                target: target, groups: groups, providerByHash: providerByHash
            )
        }
    }

    /// Trailing-debounced driver for the movie/live add-on load storm: the raw `.onChange` fired per add-on
    /// completion, each doing full O(N) merge walks on main. Coalesce to one pass ~400 ms after the burst
    /// settles, computing the torbox-base ONCE so the debrid (pool-inclusive) and hoard (pool-excluded) sets
    /// share it. Cache awareness reads the pool-INCLUDED set (raw torrents / usenet nzbs the Direct-links-only
    /// filter would drop are exactly what the native cache-check needs; orthogonal to the playback filter).
    private func scheduleSourceRefresh() {
        sourceRefreshDebounce?.cancel()
        sourceRefreshDebounce = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.sourceRefreshDebounceMs))
            guard !Task.isCancelled else { return }
            let torboxBase = AuxiliarySourcePipeline.torBoxMerged(
                into: core.streamGroups(), target: auxiliaryTarget, torBox: torboxSearch
            )   // pool-EXCLUDED (hoard set)
            debridCache.refresh(from: AuxiliarySourcePipeline.sourceIndexMerged(
                into: torboxBase, target: auxiliaryTarget, sourceIndex: sourceIndex
            ))   // pool-INCLUDED (debrid set)
            refreshSourceIndex(torboxMerged: torboxBase,
                               providerByHash: debridCache.cachedProviderByHash) // reuse the base; tag cached facts
        }
    }

    /// Fetch cross-provider ratings for this title. Prefers the VortX ratings service (no user key
    /// needed: IMDb keyless, RT/Metacritic via VortX's server-side key), then fills any gap from the
    /// user's own MDBList key if they set one. Fail-soft: leaves the row hidden on any miss. Skipped for
    /// live channels, which carry no ratings.
    private func loadRatings() {
        guard let requested = currentRatingsRequest else {
            ratingsGeneration = nil
            ratingsTask?.cancel(); ratingsTask = nil
            ratingsKey = nil; mdbRatings = nil
            return
        }
        if ratingsKey == requested && (ratingsTask != nil || mdbRatings != nil) { return }
        ratingsTask?.cancel()
        if ratingsKey != requested { mdbRatings = nil }
        ratingsKey = requested
        let generation = UUID()
        ratingsGeneration = generation
        ratingsTask = Task { @MainActor in
            let vx = await VortXRatingsClient.ratings(imdbID: requested.id, type: requested.type)
            // Only reach for the user's MDBList key to fill what VortX did not return (e.g. RT / Metacritic
            // before the server key is set), so most users need no key at all.
            let needsMore = vx == nil || vx?.rottenTomatoes == nil || vx?.metacritic == nil
            guard !Task.isCancelled else { return }
            let mdb = needsMore ? await MDBListClient.ratings(imdbID: requested.id, type: requested.type) : nil
            guard !Task.isCancelled, ratingsGeneration == generation,
                  currentRatingsRequest == requested else { return }
            mdbRatings = RatingPresentationPolicy.merged(vx, secondary: mdb)
            ratingsTask = nil
        }
    }

    private var currentRatingsRequest: RatingRequestKey? {
        guard !LiveTypes.contains(effectiveType), let imdb = ratingsImdbID else { return nil }
        return RatingRequestKey(id: imdb, type: effectiveType)
    }

    private var financialTitle: String? {
        guard showFinancials, effectiveType == "movie", let item = meta, item.type == "movie",
              !item.indicatesLive else { return nil }
        if let known = item.boxOffice, known.currency != "USD" || (known.budget != nil && known.revenue != nil) { return nil }
        return ratingsImdbID
    }

    private func loadFinancials() async {
        guard let id = financialTitle, financials?.id != id,
              let values = await TMDBClient.details(imdbID: id, type: "movie"),
              !Task.isCancelled, id == financialTitle else { return }
        financials = (id, values)
    }

    /// Fetch the full cast (who-played-who + headshots) and TMDB's overview fallback from the keyless
    /// credits edge path (#10). Keyed per imdb id so meta arriving after the tt-only first load doesn't
    /// refetch; works with meta=nil (hub-seeded tt not yet in Cinemeta). Fail-soft: a miss leaves the
    /// meta-cast fallback rail + empty overview.
    private func loadCredits() {
        guard !LiveTypes.contains(effectiveType), let imdb = ratingsImdbID,
              HomeProjection.identity(type: effectiveType, id: imdb) != nil else { return }
        let requestedType = effectiveType
        let key = requestedType + ":" + imdb
        guard creditsKey != key || creditsViewer != feedback.viewer else { return }
        creditsKey = key
        creditsViewer = feedback.viewer
        castMembers = []
        fallbackOverview = nil
        let viewer = RecommendationFeedback.shared.viewer
        Task {
            guard let result = await TMDBClient.credits(imdbID: imdb, type: requestedType) else { return }
            await MainActor.run {
                guard !Task.isCancelled, creditsKey == key, effectiveType == requestedType,
                      ratingsImdbID == imdb, viewer == feedback.viewer else { return }
                if !result.cast.isEmpty { castMembers = result.cast }
                CastMatchCredits.remember(result, type: requestedType, imdb: imdb, for: viewer)
                if fallbackOverview == nil { fallbackOverview = result.overview }
            }
        }
    }

    /// Fetch this movie's franchise/collection (TMDB belongs_to_collection -> parts, release order) from the
    /// keyless edge. Movies only; keyed per imdb id so meta arriving after the tt-only first load doesn't
    /// refetch (works with meta=nil for a hub-seeded tt). Fail-soft: a standalone film / miss leaves the row hidden.
    private func loadCollection() {
        guard effectiveType != "series", let imdb = ratingsImdbID, collectionKey != imdb else { return }
        collectionKey = imdb
        tripCollection = nil
        let tripViewer = DownloadTripViewer.current
        let requestedType = effectiveType
        let request = LibraryFranchises.shared.begin(id: id, type: requestedType, imdb: imdb)
        let postPlay = PostPlayCatalog.capture(id: metaRequestID, type: requestedType)
        Task {
            let result = await TMDBClient.movieCollectionChronology(imdbID: imdb, type: requestedType)
            await MainActor.run {
                if let request {
                    if !Task.isCancelled, collectionKey == imdb, request.id == id,
                       effectiveType == requestedType, ratingsImdbID == imdb {
                        LibraryFranchises.shared.finish(request, fact: result?.libraryFranchise)
                        if let result, result.libraryFranchise?.identifies(request.id) == true {
                            postPlay?.setOrder(result.releasedParts, imdb: imdb, tmdb: result.currentTMDBID)
                            if let tripViewer, tripViewer.isCurrent, let fact = result.libraryFranchise {
                                let films = result.releasedParts.compactMap { DownloadTripList.Film($0, franchise: fact) }
                                tripCollection = (tripViewer, films)
                            }
                        }
                    } else {
                        LibraryFranchises.shared.discard(request)
                    }
                }
                guard collectionKey == imdb else { return }   // title switched mid-fetch
                collection = result?.collection
                collectionNeighbors = result.map {
                    MediaRelations.releaseNeighbors($0.datedParts, currentID: "tmdb:\($0.currentTMDBID)", id: \.id)
                }
            }
        }
    }

    /// Fetch theatrical + digital release dates (no-op for series / no key / no imdb id). Fail-soft; the row hides on a miss.
    private func loadReleaseDates() {
        guard type != "series", let imdb = ratingsImdbID, releaseDates == nil else { return }
        Task {
            let d = await TMDBClient.releaseDates(imdbID: imdb, type: type)
            await MainActor.run { releaseDates = d }
        }
    }

    @ViewBuilder private var financialsRow: some View {
        if showFinancials, effectiveType == "movie", let item = meta, !item.indicatesLive,
           let amounts = DetailPresentation.amounts(item.boxOffice,
               tmdb: financials?.id == financialTitle ? financials?.values : nil) {
            DetailMoneyRow(amounts: amounts)
        }
    }

    /// "In theaters Mar 1, 2024  ·  Digital May 21, 2024" - both dates, each shown only when TMDB has it. Movies only.
    @ViewBuilder private var releaseDatesRow: some View {
        if type != "series", let d = releaseDates {
            let text = Self.releaseDatesText(d)
            if !text.isEmpty {
                Text(text)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private static func releaseDatesText(_ d: TMDBClient.ReleaseDates) -> String {
        var parts: [String] = []
        if let t = d.theatrical { parts.append("In theaters \(t)") }
        if let g = d.digital { parts.append("Digital \(g)") }
        return parts.joined(separator: "  ·  ")
    }

    /// Apply the Direct-links-only filter (drop every torrent source) so a user with the setting on
    /// never sees or auto-plays a torrent, the exact `displayGroups` the tvOS `CoreStreamList` uses.
    private func displayGroups(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        // Merge the TorBox search sources FIRST (no-op with no TorBox key / no results), then the community
        // source-index sources (no-op unless the Singularity toggle is on + signed in), then apply the
        // Direct-links-only filter so a search/community torrent source is filtered on the same rule as an
        // add-on's (keeps the filter contract intact).
        let withSearch = AuxiliarySourcePipeline.merged(
            into: groups, target: auxiliaryTarget,
            torBox: torboxSearch, sourceIndex: sourceIndex
        )
        guard PlaybackSettings.directLinksOnly else { return withSearch }
        return withSearch.compactMap { group in
            let streams = group.streams.filter { !$0.isTorrent }
            guard !streams.isEmpty else { return nil }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
        }
    }

    /// The quality signature this title last played in (per profile), so reopening it auto-picks the
    /// remembered quality with same-release-group biasing, the tvOS `LastStreamStore` continuity hint.
    private var rememberedQuality: String? {
        guard let m = meta else { return nil }
        return LastStreamStore.entry(for: m.id, profileID: ProfileStore.shared.activeID)?.qualityText
    }

    /// The ranked groups + best for the MOVIE source set, read from `SourceListModel`'s published
    /// output. The old per-body-eval assembly (streamGroups rebuild + merges + an O(N) signature
    /// string over every stream) is gone: setContext is a handful of cheap reads behind an equality
    /// guard, and the heavy assemble + rank happens off-main inside the model, once per real change.
    private func rankedMovie() -> (groups: [CoreStreamSourceGroup], best: CoreStream?) {
        sourceList.setContext(
            metaId: id, streamId: nil, continuity: rememberedQuality, pin: sourcePin,
            auxiliaryTarget: auxiliaryTarget,
            mediaServerTarget: mediaServerTarget,
            titleMatch: movieTitleMatch
        )
        return (sourceList.groups, sourceList.best)
    }

    /// The opened movie for the optional title-match filter; a series or live page has no single release.
    private var movieTitleMatch: SourceTitleMatch.Target? {
        guard effectiveType == "movie", let meta else { return nil }
        return SourceTitleMatch.Target(title: meta.name, year: SourceTitleMatch.year(from: meta.releaseInfo))
    }

    /// The ranked groups for the LIVE source set. rankedGroups ignores continuity, so the group order
    /// is identical to the movie set's; live consumes only `groups` (never `best`), and a screen is
    /// either the live page or the movie page, so the one model serves both without a cache clash.
    private func rankedLive() -> [CoreStreamSourceGroup] {
        sourceList.setContext(
            metaId: id, streamId: nil, continuity: nil, pin: sourcePin,
            auxiliaryTarget: auxiliaryTarget,
            mediaServerTarget: mediaServerTarget
        )
        guard let page = liveChannelPage, page.provider != nil else { return sourceList.groups }
        return sourceList.groups.filter { $0.id == page.channel.addonBase }
    }

    private func canResolveMovieWithoutURL(_ stream: CoreStream) -> Bool {
        EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(
            isEpisode: false, isRawTorrent: stream.isTorrent,
            hasPlayableURL: stream.hasMoviePeerRoute || EpisodePlaybackIdentity.usableTorrentFallbackURL(stream.playableURL) != nil,
            hasOwnResolver: debridKeys.hasAnyKey, hasSemanticEpisode: false)
    }

    /// The best source for the movie, honoring Direct-links-only and the remembered-quality continuity.
    private var movieBest: CoreStream? {
        rankedMovie().best
    }

    /// Whether stream add-ons are still answering for this movie. Mirrors the tvOS Watch-Now gate:
    /// total == 0 means no add-on has reported yet; loaded < total means some are still in flight. The
    /// settle timeout opens the gate even if one add-on hangs.
    private var movieLoadingSources: Bool {
        !sourceList.isSettled
    }

    private var canWatchMovieEarly: Bool {
        effectiveType == "movie" && !autoPlayOnAppear && randomPickPlayIntent == nil && playbackQueueToken == nil &&
            initialResumeSeconds == nil && initialTraktNextEpisodeOffer == nil && initialContinueWatchingIntent == nil &&
            !WatchPartyLobby.shared.isPartyPage(watchPartyPage) && movieResumeSeconds == nil &&
            sourceList.watchCanSkipRenewal(for: moviePlaybackMeta.libraryId)
    }

    /// Only the ordinary movie Watch button can insert an intro. Keep the two Watch
    /// admissions distinct so the early direct link can never turn into a different pick.
    private func presentCinemaIntro(_ stream: CoreStream, early: SourceListModel.EarlyWatch?) -> Bool {
        guard !preparing, presentation == nil, CinemaIntroSession.optedIn else { return false }
        let entry = CinemaIntro.Entry(titleID: metaRequestID,
            offset: core.engineResumeSeconds(for: moviePlaybackMeta) ?? profiles.resumeOffset(for: moviePlaybackMeta),
            resume: initialResumeSeconds != nil || initialContinueWatchingIntent != nil ||
                initialTraktSessionID != nil || initialTraktNextEpisodeOffer != nil,
            episode: isEpisodic || effectiveType != "movie" || liveChannelPage != nil,
            automatic: autoPlayOnAppear || randomPickPlayIntent != nil,
            linked: initialResumeFromLink || linkEpisode != nil,
            party: watchPartyPage != nil, queued: playbackQueueToken != nil,
            playerOverride: launchEnginePreference != nil, otherPlayback: quickWatchTask != nil || downloadLaunchID != nil)
        let scope = captureQuickWatchScope(titleType: "movie")
        guard let session = CinemaIntroSession(entry: entry, source: stream, early: early, list: sourceList,
            pin: sourcePin, rating: ratingsKey == currentRatingsRequest ? mdbRatings?.imdb : nil,
            routeIsCurrent: {
                quickWatchScopeIsCurrent(scope) && !preparing && launchEnginePreference == nil &&
                    (core.engineResumeSeconds(for: moviePlaybackMeta) ?? profiles.resumeOffset(for: moviePlaybackMeta)) == 0
            }, restoreFocus: { movieWatchFocused = true }, launch: { session in
                Task { @MainActor in
                    guard !Task.isCancelled, session.current, cinemaIntro == nil else { return }
                    guard session.sourceIsCurrent(pin: sourcePin) else {
                        moviePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                        return
                    }
                    if let early = session.early { watchEarlyMovie(session.source, offer: early) }
                    else { await playMovie(explicitSourceChoice: true) }
                }
            }) else { return false }
        cinemaIntro = session
        return true
    }

    private func watchEarlyMovie(_ displayedBest: CoreStream, offer: SourceListModel.EarlyWatch) {
        guard !preparing, presentation == nil else { return }
        cancelPendingQuickWatch()
        let scope = captureQuickWatchScope(titleType: "movie")
        quickWatchTask = Task {
            await sourceList.awaitEarlyWatchRank(offer, pin: sourcePin)
            guard quickWatchScopeIsCurrent(scope), !preparing else { return }
            quickWatchTask = nil
            guard canWatchMovieEarly,
                  let origin = sourceList.admittedEarlyWatchOrigin(displayedBest, offer: offer, pin: sourcePin) else {
                moviePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                return
            }
            await playMovie(explicitSourceChoice: true, earlyOrigin: origin, earlyStream: displayedBest)
        }
    }

    /// Automatic and secondary actions wait for a settled best stream. A4b: this is NO LONGER gated
    /// on `meta != nil`, a hub-opened title whose Cinemeta meta is nil/mismatched (a tt at TMDB not yet in
    /// Cinemeta) still assembles its `streamGroups` (the sources LIST renders from them unconditionally), so
    /// Play must arm off the SAME groups the list shows, not a meta-gated path, or the button would sit
    /// disabled forever while the sources below are fully playable. Playback identity falls back to the seed
    /// id/title (`moviePlaybackMeta`) when meta is nil.
    private var movieReady: Bool { movieBest != nil && !movieLoadingSources }

    /// Consume the shell's optional quick-view Play request only after this detail owns authoritative metadata.
    /// Movie quick play always waits for the settled ranked source gate; series use the
    /// same episode-source destination as a manual hero/episode tap. No URL is synthesized and no resolver or
    /// player policy is bypassed.
    private func autoPlayMetaMatchesRoute(_ m: CoreMetaItem) -> Bool {
        guard m.id == metaRequestID,
              !LiveTypes.contains(type),
              !LiveTypes.contains(m.type) else { return false }
        // CoreBridge is a shared single-slot store. The id fence rejects a stale title. Do not compare the
        // incoming catalog type with the resident type here: TMDB collections can carry a guessed route type
        // that the authoritative add-on metadata corrects. The scope captured below records that resident
        // type and rejects a *later* type replacement while the async Watch request is in flight.
        return true
    }

    private func captureQuickWatchScope(titleType: String, episodeID: String? = nil) -> CinemaQuickWatchScope {
        CinemaQuickWatchScope(
            titleID: metaRequestID,
            titleType: titleType,
            episodeID: episodeID,
            profileID: profiles.activeID?.uuidString,
            accountBoundaryGeneration: account.credentialBoundaryGeneration,
            traktSessionID: TraktAuth.storedSessionID?.rawValue,
            routeGeneration: quickWatchRouteGeneration
        )
    }

    private func quickWatchScopeIsCurrent(_ scope: CinemaQuickWatchScope) -> Bool {
        guard randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false else { return false }
        if randomPickPlayIntent != nil, let receipt = randomPickSourceReceipt,
           !sourceList.playbackReceiptIsCurrent(receipt, pin: sourcePin) { return false }
        guard CinemaQuickWatchScopePolicy.accepts(
            scope,
            titleID: metaRequestID,
            titleType: meta?.type ?? type,
            episodeID: nil,
            profileID: profiles.activeID?.uuidString,
            accountBoundaryGeneration: account.credentialBoundaryGeneration,
            traktSessionID: TraktAuth.storedSessionID?.rawValue,
            routeGeneration: quickWatchRouteGeneration,
            taskCancelled: Task.isCancelled
        ) else { return false }
        return presentation == nil
    }

    /// No suspension is allowed between this one-shot admission and the following player assignment.
    /// A rejected resolver result releases its native lease instead of escaping into playback.
    private func admitRandomPickPlayback(quickWatchScope: CinemaQuickWatchScope?, ref: DebridPlaybackRef?, meta: PlaybackMeta) -> Bool {
        guard let quickWatchScope else {
            randomPickPlayIntent?.revoke()
            return admitQueuedSource(meta, ref: ref)
        }
        if randomPickPlayIntent != nil,
           randomPickSourceReceipt.map({ sourceList.playbackReceiptIsCurrent($0, pin: sourcePin) }) != true {
            randomPickPlayIntent?.revoke()
            ref?.nativeUsenetLease?.close()
            return false
        }
        guard quickWatchScopeIsCurrent(quickWatchScope),
              randomPickPlayIntent?.consume(core: core, profiles: profiles) != false else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        return admitQueuedSource(meta, ref: ref)
    }

    private func admitQueuedSource(_ meta: PlaybackMeta, ref: DebridPlaybackRef?) -> Bool {
        guard let playbackQueueToken else { return true }
        guard playbackQueueToken.admitResolvedSource(contentID: meta.libraryId,
                videoID: meta.videoId, type: meta.type) else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        return true
    }

    /// Back, the player covering the page, or any other way off it: stop this page's TorBox waits. TorBox keeps
    /// each job, and tapping the source again picks it up.
    private func leaveTorBoxWaits() {
        torBoxWaits.leave()
    }

    /// Cancel only unresolved Quick Watch work. A player/trailer already accepted into the presentation slot
    /// belongs to the player lifecycle and must survive the detail view's ordinary disappearance callback.
    private func cancelPendingQuickWatch(revokingRandomPlay: Bool = true) {
        guard presentation == nil else { return }
        if revokingRandomPlay { randomPickPlayIntent?.revoke() }
        manualTrailerTask?.cancel()
        manualTrailerTask = nil
        downloadLaunchID = nil
        randomPickSourceReceipt = nil
        quickWatchRouteGeneration &+= 1
        let hadTask = quickWatchTask != nil || preparation.canStopWaiting
        quickWatchTask?.cancel()
        quickWatchTask = nil
        if hadTask { preparation.cancel() }
        // An explicit request is one-shot. A profile/account boundary must not silently replay it under a
        // different owner when metadata or source settlement publishes another change later.
        if autoPlayOnAppear { autoPlayConsumed = true }
    }

    private func requestAutoPlayIfReady() {
        guard initialTraktNextEpisodeOffer == nil else { return }
        guard autoPlayOnAppear, !autoPlayConsumed, !LiveTypes.contains(type) else { return }
        guard randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false else { return }
        if isEpisodic {
            guard !metaUnavailable, let m = meta, autoPlayMetaMatchesRoute(m) else { return }
            guard let primary = m.videos.flatMap({ seriesPrimaryEpisode($0) }) else { return }
            if let intent = randomPickPlayIntent,
               !intent.bind(meta: m, video: primary.video, core: core, profiles: profiles) {
                autoPlayConsumed = true
                return
            }
            autoPlayConsumed = true
            autoPlayEpisode = primary.video
        } else {
            // A queue must validate current metadata before asking Quick Watch to resolve any sources.
            // Ordinary movie playback can still use its existing sparse hero seed.
            guard playbackQueueToken == nil || meta != nil else { return }
            if let m = meta {
                guard !metaUnavailable, autoPlayMetaMatchesRoute(m) else { return }
                if let intent = randomPickPlayIntent,
                   !intent.bind(meta: m, video: nil, core: core, profiles: profiles) {
                    autoPlayConsumed = true
                    return
                }
            }
            guard movieReady else { return }
            let scope = captureQuickWatchScope(titleType: meta?.type ?? type)
            let routeGeneration = quickWatchRouteGeneration
            autoPlayConsumed = true
            quickWatchTask?.cancel()
            quickWatchTask = Task { [scope, routeGeneration] in
                await playMovie(quickWatchScope: scope)
                if quickWatchRouteGeneration == routeGeneration { quickWatchTask = nil }
            }
        }
    }

    /// The movie's playback identity, resolved from the loaded meta when present, else the seed id/title/type
    /// carried from the hub card (A4b: a hub-opened title with nil/mismatched Cinemeta meta still plays and
    /// records CW off its seed identity, mirroring `downloadStream`'s meta-or-seed fallback).
    private var moviePlaybackMeta: PlaybackMeta {
        let m = meta
        return PlaybackMeta(libraryId: m?.id ?? id, videoId: m?.id ?? id, type: "movie",
                            name: m?.name ?? title, poster: m?.poster ?? seedBackdrop, season: nil, episode: nil)
    }

    /// The live source list can offer Infuse without changing its existing native play route. Carry the
    /// same live identity `playLiveStream` will use so Infuse receives an intelligible filename too.
    private var livePlaybackMeta: PlaybackMeta {
        let m = meta
        return PlaybackMeta(libraryId: m?.id ?? id, videoId: m?.id ?? id, type: type,
                            name: m?.name ?? title, poster: m?.poster ?? seedBackdrop, season: nil, episode: nil)
    }

    /// The movie's saved resume position in seconds, or nil when there is none. Reads the SAME
    /// per-profile source `playMovie`'s `resume(_:)` uses (the engine library item for engine-history
    /// profiles via `engineResumeSeconds`, the overlay's own entry otherwise via `ProfileStore.resumeOffset`),
    /// so the button label and the seek it triggers always agree. Read-only; writes nothing. A4b: keys off the
    /// meta-or-seed identity so a hub-opened title with nil meta still surfaces its resume point.
    private var movieResumeSeconds: Double? {
        let pm = moviePlaybackMeta
        let secs = core.engineResumeSeconds(for: pm) ?? profiles.resumeOffset(for: pm)
        return secs >= 1 ? secs : nil
    }

    /// The runtime used to turn Trakt's playback PERCENT into a timecode. Prefers the engine's real
    /// duration (mpv-measured, present once this title has played here) and falls back to the meta's
    /// PROVISIONAL `runtime` string. nil when neither is known, which suppresses the chip entirely: we
    /// never render a timecode we cannot actually compute. (`state.duration` is milliseconds, like
    /// `state.timeOffset`; see LibraryPortability's `durationMs: Int(state.duration)`.)
    private var movieDurationSeconds: Double? {
        if let row = core.metaDetails?.libraryItem, row.id == moviePlaybackMeta.libraryId,
           row.state.duration.isFinite, row.state.duration > 0 { return row.state.duration / 1000.0 }
        return meta?.runtimeSeconds
    }

    /// A position Trakt holds from ANOTHER device that is worth offering, or nil. Read-only and advisory:
    /// this is NOT consulted by `movieResumeSeconds` or by `playMovie`'s own `resume(_:)`, so the primary
    /// Resume button is byte-identical with or without Trakt. All of the policy (toggle, staleness band,
    /// clamps) lives in `TraktPlaybackShadow` so iOS and tvOS cannot drift apart on it.
    private var movieTraktSuggestion: AcceptedTrackerResume? {
        AcceptedTrackerResume.offer(for: moviePlaybackMeta, localSeconds: movieResumeSeconds,
                                    durationSeconds: movieDurationSeconds)
    }

    /// #11: the selected source's spec line for the primary CTA ("4K · DV · Remux · Atmos · 24.5 GB"),
    /// from the SAME parse the source rows use, so the button never promises what a row wouldn't show.
    private func primarySourceDetail(_ s: CoreStream) -> String? {
        let d = StreamRanking.sourceDetail(s)
        let edition = s.mediaServerSelectionID == nil ? nil : s.name
        let joined = [edition, d.tags, d.size].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return joined.isEmpty ? nil : joined
    }

    private func movieLabel(ready: Bool) -> String {
        if preparing { return preparation.step.label }
        if ready {
            // A saved resume position turns the primary into "Resume · 1:03" (playback already seeks there);
            // a fresh title keeps "Watch". The source spec now rides on the CTA's detail line (#11).
            return movieResumeSeconds.flatMap(resumeTimecode).map { "\(String(localized: "Resume"))  ·  \($0)" } ?? String(localized: "Watch")
        }
        if movieLoadingSources {
            let p = core.streamLoadProgress()
            return p.total > 0 ? String(localized: "Finding best…  \(p.loaded)/\(p.total)") : String(localized: "Loading sources…")
        }
        return String(localized: "No sources found")
    }

    /// D10: `fromStart` replays the SAME source the title was last played through, from 0:00, ignoring the
    /// saved resume position WITHOUT clearing it (the stored resume point is untouched; playback just starts
    /// at 0). Default false keeps the primary Play/Resume behaviour (same exact source, seek to the saved
    /// position). Play-from-start must NOT re-pick the source: it only changes WHERE playback begins, never
    /// WHICH source plays (owner: "it auto changed the source when I tried to play from start").
    ///
    /// `resumeSuggestion` is the same idea generalized: begin at an explicit second instead of 0 or the saved
    /// position, still WITHOUT re-picking the source and still WITHOUT touching the stored resume point.
    /// It exists for the Trakt "Resume from <time>" chip, and it is deliberately the ONLY way that feature
    /// can influence playback: it chooses a start position for this one play, exactly as a manual scrub
    /// would, and the engine then records its own position through its normal path. Nothing reads Trakt
    /// inside this function. `resumeSuggestion` wins over `fromStart` because a caller passes one or the other.
    ///
    /// The second to hand the player for this one play: an account-bound suggestion wins, then
    /// `fromStart` (0), otherwise the saved resume point. The saved position is only awaited when neither
    /// caller-supplied value applies.
    private func proposedResume(
        _ pm: PlaybackMeta,
        fromStart: Bool,
        resumeSuggestion: AcceptedTrackerResume?,
        source: CoreStream? = nil
    ) async -> AccountBoundResumeProposal<TraktSessionID>? {
        if let resumeSuggestion {
            return resumeSuggestion.proposal
        }
        if fromStart {
            return AccountBoundResumeProposal(
                seconds: 0,
                expectedSessionID: nil,
                consumesInitial: true
            )
        }
        if !initialResumeGate.isConsumed,
           ServerEditionPlayback.permitsInitialOffset(for: source, explicitLink: initialResumeFromLink),
           let validInitialResumeSeconds,
           validInitialResumeSeconds.isFinite,
           validInitialResumeSeconds > 0 {
            return AccountBoundResumeProposal(
                seconds: validInitialResumeSeconds,
                expectedSessionID: initialTraktSessionID,
                consumesInitial: true,
                requiresUnconsumedInitial: true
            )
        }
        let seconds: Double
        if let source, source.mediaServerPlaybackURL != nil {
            guard let checked = await ServerEditionPlayback.shared.offset(source, meta: pm) else { return nil }
            seconds = checked
        } else { seconds = await resume(pm) }
        return AccountBoundResumeProposal(
            seconds: seconds,
            expectedSessionID: nil,
            consumesInitial: false
        )
    }

    private func playMovie(
        fromStart: Bool = false,
        resumeSuggestion: AcceptedTrackerResume? = nil,
        explicitSourceChoice: Bool = false,
        quickWatchScope: CinemaQuickWatchScope? = nil,
        earlyOrigin: SourceOrigin? = nil,
        earlyStream: CoreStream? = nil
    ) async {
        guard initialTraktNextEpisodeOffer == nil, !preparation.canStopWaiting else { return }
        if resumeSuggestion == nil { trackerPlaybackTask?.cancel() }
        guard resumeSuggestion == nil || (!Task.isCancelled && presentation == nil &&
            resumeSuggestion?.isCurrent(for: moviePlaybackMeta) == true) else { return }
        if quickWatchScope == nil { WatchPartyLobby.shared.sources.manualPick(videoID: moviePlaybackMeta.videoId) }
        if quickWatchScope == nil { cancelPendingQuickWatch() }
        let stationRevision = LiveStationPrivacy.shared.revision
        let route = quickWatchRouteGeneration
        @MainActor func trackerChoiceIsCurrent() -> Bool {
            guard stationRevision == LiveStationPrivacy.shared.revision else { return false }
            guard let resumeSuggestion else { return true }
            return !Task.isCancelled && presentation == nil && route == quickWatchRouteGeneration
                && resumeSuggestion.isCurrent(for: moviePlaybackMeta)
        }
        // A4b: no longer gated on `meta != nil`, a hub-opened title with nil/mismatched Cinemeta meta still
        // has a resolved best stream (off the same groups the list renders) and plays off its seed identity.
        // The separate direct offer was admitted with its exact add-on and headers.
        // Automatic playback and Resume still use the original ranked release.
        guard !preparing, let proposedStream = earlyStream ?? movieBest else { return }
        if let quickWatchScope {
            guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
        }
        if quickWatchScope != nil, randomPickPlayIntent != nil {
            guard let receipt = sourceList.playbackReceipt(pin: sourcePin) else { return }
            randomPickSourceReceipt = receipt
        }
        let preparingAttempt = preparation.begin()
        defer { preparation.finish(preparingAttempt) }
        guard mediaServers.admits(proposedStream, for: mediaServerTarget) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard let automatic = ServerEditionPlayback.shared.automatic(proposedStream, candidates: sourceList.groups.flatMap(\.streams),
            meta: moviePlaybackMeta, explicit: false, needsChoice: mediaServers.needsVersionChoice(proposedStream)),
            mediaServers.admits(automatic.stream, for: mediaServerTarget) else {
            moviePlaybackMessage = String(localized: "Choose a server version from Sources.")
            return
        }
        let stream = automatic.stream
        let movieOrigin = SourceOrigin.current(for: stream, clicked: earlyOrigin, groups: sourceList.groups)
        guard earlyOrigin == nil || (movieOrigin != nil && stream == earlyStream) else {
            moviePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
            return
        }
        let movieAttempt = movieFiles.begin(stream, movie: moviePlaybackMeta.type == "movie", providerBase: movieOrigin?.engineBase)
        // Resume renews the saved source without starting a replacement transfer.
        let playbackOwner = UsenetLocalResolver.captureNativeOwner()
        if stream.mediaServerPlaybackURL == nil, let entry = LastStreamStore.entry(for: moviePlaybackMeta.libraryId, profileID: ProfileStore.shared.activeID),
           URL(string: entry.url)?.isFileURL != true,
           let service = entry.debridService.flatMap(DebridService.init(rawValue:)),
           let hash = entry.infoHash, !hash.isEmpty,
           !(PlaybackSettings.torrentsDisabled && entry.torrent == true) {
            guard earlyOrigin == nil else { return }
            let (url, refreshed, verifiedTorrentId, verifiedFileId) = await CWResume.resolvedURL(for: entry)
            guard !Task.isCancelled, await playbackOwner.isCurrent(), trackerChoiceIsCurrent() else { return }
            if let quickWatchScope {
                guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
            }
            if refreshed, !url.isFileURL {
                core.loadEnginePlayer(for: stream)
                let pm = moviePlaybackMeta
                guard let resumeProposal = await proposedResume(
                    pm,
                    fromStart: fromStart,
                    resumeSuggestion: resumeSuggestion
                ) else { return }
                if let quickWatchScope {
                    guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
                }
                guard !Task.isCancelled, await playbackOwner.isCurrent(),
                      initialContinueWatchingIntent?.isCurrent() != false,
                      trackerChoiceIsCurrent(),
                      let admittedResume = initialResumeGate.admit(
                    resumeProposal,
                    currentSessionID: TraktAuth.storedSessionID
                ) else { return }
                guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: nil, meta: pm) else { return }
                presentation = .player(PlayerLaunch(url: url, title: pm.name, headers: entry.headers,
                                                    resume: admittedResume.seconds ?? 0, meta: pm, trackerResume: resumeSuggestion,
                                                    qualityText: entry.qualityText, bingeGroup: entry.bingeGroup,
                                                    isTorrent: false,
                                                    debridRef: DebridPlaybackRef(url: url, service: service,
                                                        infoHash: hash, torrentId: verifiedTorrentId,
                                                        fileId: verifiedFileId, fileIdx: entry.fileIdx, installedServiceID: entry.installedServiceID),
                                                    enginePreference: launchEnginePreference,
                                                    wasExplicitPick: true,
                                                    playbackQueueToken: playbackQueueToken))
                return
            }
            moviePlaybackMessage = "The saved link could not be refreshed. Choose a source to play."
            return
        }
        // Resolve only the source shown on the button, from the same published groups.
        // A failed attempt must not start a second one.
        let candidates = rankedMovie().groups.flatMap(\.streams)
        let explicitUsenet = stream.isUsenet && explicitSourceChoice
        @MainActor func watchIsCurrent() -> Bool {
            !Task.isCancelled && presentation == nil && route == quickWatchRouteGeneration
                && preparation.owner == preparingAttempt && initialContinueWatchingIntent?.isCurrent() != false
                && trackerChoiceIsCurrent()
        }
        if stream.isUsenet { preparation.report(.usenet, for: preparingAttempt) }
        let selection: DebridCoordinator.WatchResolution
        @MainActor func resolveSelection() async -> DebridCoordinator.WatchResolution {
            return await DebridCoordinator.shared.resolveFirstPlayable(
                candidates: candidates, cachedHashes: debridCache.cachedHashes,
                cachedUsenetURLs: debridCache.cachedUsenetURLs, labeledBest: stream,
                confirmedService: debridCache.confirmedService(for: stream), permitsProviderCreate: explicitSourceChoice,
                tapOwner: explicitUsenet ? playbackOwner : nil)
        }
        if stream.mediaServerPlaybackURL != nil {
            selection = .unattempted
        } else if explicitUsenet, stream.usenetURLs.contains(where: debridCache.cachedUsenetURLs.contains) {
            // A previously cached NZB can need a fresh local check, too.
            let request = Task { @MainActor () -> DebridCoordinator.WatchResolution in
                guard await playbackOwner.isCurrent(), watchIsCurrent() else { return .stopped }
                return await resolveSelection()
            }
            preparation.allowStop(for: preparingAttempt) { request.cancel() }
            selection = await withTaskCancellationHandler {
                await request.value
            } onCancel: { request.cancel() }
            guard !request.isCancelled, await playbackOwner.isCurrent(), watchIsCurrent() else {
                selection.winner?.ref.nativeUsenetLease?.close()
                return
            }
            preparation.report(.opening, for: preparingAttempt)
        } else {
            selection = await resolveSelection()
        }
        if let win = selection.winner {
            var didTransferPlayback = false
            defer { if !didTransferPlayback { win.ref.nativeUsenetLease?.close() } }
            if let quickWatchScope {
                guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
            }
            guard !explicitUsenet || watchIsCurrent() else { return }
            guard trackerChoiceIsCurrent() else { return }
            core.loadEnginePlayer(for: win.stream)
            let pm = moviePlaybackMeta
            guard let resumeProposal = await proposedResume(
                pm,
                fromStart: fromStart,
                resumeSuggestion: resumeSuggestion
            ) else { return }
            if let quickWatchScope {
                guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
            }
            guard !Task.isCancelled, await playbackOwner.isCurrent(),
                  !explicitUsenet || watchIsCurrent(),
                  initialContinueWatchingIntent?.isCurrent() != false,
                  trackerChoiceIsCurrent(),
                  let admittedResume = initialResumeGate.admit(
                resumeProposal,
                currentSessionID: TraktAuth.storedSessionID
            ) else { return }
            guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: win.ref, meta: pm) else { return }
            didTransferPlayback = true
            presentation = .player(PlayerLaunch(url: win.ref.url, title: pm.name, headers: win.stream.requestHeaders,
                                                resume: admittedResume.seconds ?? 0, meta: pm, trackerResume: resumeSuggestion,
                                                qualityText: StreamRanking.signature(win.stream),
                                                bingeGroup: win.stream.behaviorHints?.bingeGroup,
                                                isTorrent: false, debridRef: win.ref,
                                                sourceStream: win.stream,
                                                enginePreference: launchEnginePreference,
                                                playbackQueueToken: playbackQueueToken))
            return
        }
        guard !Task.isCancelled, await playbackOwner.isCurrent(), trackerChoiceIsCurrent(),
              !explicitUsenet || watchIsCurrent() else { return }
        guard selection.permitsFallback else {
            if let quickWatchScope, !quickWatchScopeIsCurrent(quickWatchScope) { return }
            moviePlaybackMessage = "This source could not be resolved. Try another source or check your debrid account."
            return
        }
        let permitsUncachedResolution = explicitSourceChoice && canResolveMovieWithoutURL(stream)
        let ref: DebridPlaybackRef?
        if stream.isUsenet && explicitSourceChoice {
            guard watchIsCurrent() else { return }
            let started = ProcessInfo.processInfo.systemUptime
            DiagnosticsLog.log("usenet", "explicit play begin surface=movie \(UsenetPlaybackDiagnostics.routes(stream))")
            // Stop waiting cancels just this request. A job already acknowledged by
            // the provider remains available to a later explicit retry.
            let cached = debridCache.cachedUsenetURLs
            let request = Task { @MainActor () -> DebridCoordinator.ExplicitUsenetResolution? in
                guard await playbackOwner.isCurrent(), watchIsCurrent() else { return nil }
                return await DebridCoordinator.shared.resolveExplicitUsenetPlayback(
                    for: stream, titleID: id, torBoxCachedUsenetURLs: cached,
                    tapOwner: playbackOwner, onProgress: { step in
                        Task { @MainActor in
                            if preparation.canStopWaiting, preparation.step != .opening {
                                preparation.report(step, for: preparingAttempt)
                            }
                        }
                    })
            }
            preparation.allowStop(for: preparingAttempt) { request.cancel() }
            let result = await withTaskCancellationHandler {
                await request.value
            } onCancel: { request.cancel() }
            guard let result else { return }
            guard !request.isCancelled, await playbackOwner.isCurrent(), watchIsCurrent() else {
                if case .ready(let rejected) = result { rejected.nativeUsenetLease?.close() }
                DiagnosticsLog.log("usenet", "explicit play surface=movie dropped reason=wait_ended")
                return
            }
            preparation.report(.opening, for: preparingAttempt)
            DiagnosticsLog.log("usenet", "explicit play surface=movie \(UsenetPlaybackDiagnostics.outcome(result, stream: stream, startedAt: started))")
            if let quickWatchScope {
                guard quickWatchScopeIsCurrent(quickWatchScope) else {
                    if case .ready(let rejected) = result { rejected.nativeUsenetLease?.close() }
                    DiagnosticsLog.log("usenet", "explicit play surface=movie dropped reason=page_changed"); return
                }
            }
            switch result {
            case .ready(let resolved): ref = resolved
            case .unsupported(let message), .failed(let message):
                moviePlaybackMessage = message
                return
            }
        } else if stream.mediaServerPlaybackURL != nil {
            ref = nil
        } else {
            let evidence = debridCache.providerEvidence(for: stream)
            ref = await DebridCoordinator.shared.resolvedPlaybackRef(
                for: stream, confirmedCachedHashes: permitsUncachedResolution ? nil : debridCache.cachedHashes,
                confirmedUsenetURLs: debridCache.cachedUsenetURLs, providerEvidence: evidence,
                permitsProviderCreate: explicitSourceChoice)
            guard ref != nil || evidence == nil else {
                moviePlaybackMessage = "This provider could not play the selected source. Choose another source."
                return
            }
            if let quickWatchScope {
                guard quickWatchScopeIsCurrent(quickWatchScope) else { ref?.nativeUsenetLease?.close(); return }
            }
        }
        var didTransferPlayback = false
        var attemptPrime: Task<Void, Never>?
        defer {
            if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() }
        }
        @MainActor func movieCurrent() -> Bool {
            guard let movieOrigin, route == quickWatchRouteGeneration, presentation == nil,
                  initialContinueWatchingIntent?.isCurrent() != false, trackerChoiceIsCurrent(),
                  SourceOrigin.current(for: stream, clicked: movieOrigin, groups: sourceList.groups) != nil else { return false }
            return quickWatchScope.map { quickWatchScopeIsCurrent($0) } ?? true
        }
        var playbackStream = stream
        if ref == nil, let movieAttempt {
            guard movieOrigin != nil else {
                if movieFiles.admits(movieAttempt) { movieFiles.message = String(localized: "Choose the movie from Sources to confirm its provider.") }
                return
            }
            guard let chosen = await movieFiles.resolve(movieAttempt, current: movieCurrent) else { return }
            playbackStream = chosen
        }
        guard let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: ref?.url,
            fallbackURL: permitsUncachedResolution
                ? EpisodePlaybackIdentity.usableTorrentFallbackURL(playbackStream.playableURL) : playbackStream.playableURL
        ) else {
            if permitsUncachedResolution {
                moviePlaybackMessage = "This source could not be resolved. Try another source or check your debrid account."
            }
            return
        }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        let prime = ref == nil
        if earlyOrigin != nil {
            guard await playbackOwner.isCurrent(), !Task.isCancelled, movieCurrent() else { return }
        }
        if explicitUsenet {
            guard await playbackOwner.isCurrent(), watchIsCurrent() else { return }
        }
        guard trackerChoiceIsCurrent() else { return }
        if stream.mediaServerPlaybackURL == nil {
            if prime && movieAttempt == nil { primePlayback(stream, origin: earlyOrigin); attemptPrime = torrentPrime } else { core.loadEnginePlayer(for: stream) }
        }
        let pm = moviePlaybackMeta
        // fromStart: hand the player resume 0 so it starts at the beginning. The stored resume point is NOT
        // cleared here - it stays until normal playback progress overwrites it (D10: play-from-start, not reset).
        let editionIsCurrent = automatic.isCurrent
        let resumeProposal = await proposedResume(
            pm,
            fromStart: fromStart,
            resumeSuggestion: resumeSuggestion, source: stream
        )
        if let quickWatchScope {
            guard quickWatchScopeIsCurrent(quickWatchScope) else { return }
        }
        if explicitUsenet {
            guard await playbackOwner.isCurrent(), watchIsCurrent() else { return }
        }
        if earlyOrigin != nil {
            guard await playbackOwner.isCurrent(), !Task.isCancelled, movieCurrent() else { return }
        }
        guard !Task.isCancelled else { return }
        guard editionIsCurrent(), mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard let resumeProposal else {
            retryServerSelection = stream.mediaServerSelectionID
            moviePlaybackMessage = ServerEditionPlayback.retryMessage
            return
        }
        guard initialContinueWatchingIntent?.isCurrent() != false,
              trackerChoiceIsCurrent(),
              let admittedResume = initialResumeGate.admit(
            resumeProposal,
            currentSessionID: TraktAuth.storedSessionID
        ) else { return }
        if prime, let movieAttempt { guard movieFiles.admits(movieAttempt), movieCurrent() else { return } }
        guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: ref, meta: pm) else { return }
        if stream.mediaServerPlaybackURL != nil { primePlayback(stream) }
        didTransferPlayback = true
        presentation = .player(PlayerLaunch(url: url, title: pm.name, headers: stream.requestHeaders,
                                            resume: admittedResume.seconds ?? 0, meta: pm, trackerResume: resumeSuggestion,
                                            qualityText: StreamRanking.signature(playbackStream),
                                            bingeGroup: stream.behaviorHints?.bingeGroup,
                                            isTorrent: prime && stream.isTorrent, debridRef: ref,
                                            sourceStream: ServerEditionPlayback.shared.launch(playbackStream, meta: pm),
                                            sourceAddon: earlyOrigin?.addon,
                                            sourceInstallation: earlyOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                            enginePreference: launchEnginePreference,
                                            playbackQueueToken: playbackQueueToken))
    }

    private func playTrailerStream(_ stream: CoreStream) async {
        guard initialTraktNextEpisodeOffer == nil, presentation == nil else { return }
        cancelPendingQuickWatch()
        let name = "\(moviePlaybackMeta.name) Trailer"
        let stationRevision = LiveStationPrivacy.shared.revision
        let playerRevision = FullscreenPlaybackGate.shared.presentationRevision
        let generation = quickWatchRouteGeneration
        let owner = PlaybackMutationTarget.capture(core: core)
        @MainActor func isCurrent() -> Bool {
            playerRevision == FullscreenPlaybackGate.shared.presentationRevision
                && !Task.isCancelled && stationRevision == LiveStationPrivacy.shared.revision
                && generation == quickWatchRouteGeneration && presentation == nil
                && owner.stillOwnsCurrentContext(core: core) && TrailerLaunch.canPresent
        }
        let task = Task { @MainActor in
            guard isCurrent() else { return }
            let launch = await iOSDetailView.resolveTrailerLaunch(for: stream, title: name, current: isCurrent)
            guard isCurrent() else { return }
            if let launch { presentTrailer(launch) } else { showTrailerNotice() }
        }
        manualTrailerTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if manualTrailerTask == task { manualTrailerTask = nil }
    }

    /// Play an arbitrary chosen movie source (a tapped source-list row). `url` is the source's
    /// `playableURL`; a cached-debrid raw torrent overrides it with the direct link (fail-soft, no-key
    /// byte-identical; see `DebridCoordinator.resolvedPlaybackURL`).
    private func playStream(
        _ stream: CoreStream,
        url: URL? = nil,
        sourceOrigin: SourceOrigin? = nil,
        enginePreference: PlayerEngineRouter.Override? = nil,
        partyLaunch: WatchPartySourceLaunch? = nil
    ) async {
        // A repeat tap must not retire the launch already waiting on this row.
        guard !torBoxWaits.isWaiting(for: stream) else { return }
        if partyLaunch == nil {
            WatchPartyLobby.shared.sources.manualPick(videoID: moviePlaybackMeta.videoId)
        }
        guard partyLaunch?.isCurrent != false else { return }
        guard initialTraktNextEpisodeOffer == nil,
              sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        cancelPendingQuickWatch()
        // #95: a tapped TRAILER row (a Streailer/YouTube `ytId` source) is NOT a content stream. Route it to
        // the trailer player (isTrailer:true, no meta) so a dead trailer shows "Trailer unavailable" and STOPS
        // instead of failing over to content and playing the actual movie. Content streams fall through below.
        if stream.isYouTubeTrailer {
            await playTrailerStream(stream)
            return
        }
        // A4b: no longer gated on `meta != nil`, a hub-opened title with nil meta still plays a tapped source
        // row off its seed identity (the source list itself renders without meta, so its rows must be playable).
        guard !preparing, !torBoxWaits.isWaiting(for: stream) else { return }
        // A tapped NZB row waits for TorBox with progress and Stop waiting on its own row instead of the page's
        // preparing state, so the rest of the page stays usable while TorBox prepares it.
        let torBoxWait = stream.isUsenet ? torBoxWaits.begin(for: stream) : nil
        // Held until the play has started or given up, so a Ready offer is said only when it outlives the play.
        defer { torBoxWaits.finished(torBoxWait) }
        let preparingAttempt: UUID? = torBoxWait == nil ? preparation.begin() : nil
        defer { if let preparingAttempt { preparation.finish(preparingAttempt) } }
        if let preparingAttempt, stream.isUsenet { preparation.report(.usenet, for: preparingAttempt) }
        let movieOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)
        let movieAttempt = movieFiles.begin(stream, movie: moviePlaybackMeta.type == "movie", providerBase: movieOrigin?.engineBase)
        let stationRevision = LiveStationPrivacy.shared.revision
        let movieRoute = quickWatchRouteGeneration
        let permitsUncachedResolution = canResolveMovieWithoutURL(stream)
        let ref: DebridPlaybackRef?
        if partyLaunch?.automatic == true {
            guard WatchPartyCatalog.directMedia(stream, episode: false) != nil else { return }
            ref = nil
        } else if stream.isUsenet {
            // The viewer's own pick takes the explicit resolve, like Watch, never the cache gate: an NZB TorBox has
            // not finished is waited for instead of stopping without a word.
            let started = ProcessInfo.processInfo.systemUptime
            DiagnosticsLog.log("usenet", "explicit play begin surface=movie_row \(UsenetPlaybackDiagnostics.routes(stream))")
            let result = await DebridCoordinator.shared.resolveExplicitUsenetPlayback(
                for: stream, titleID: id, torBoxCachedUsenetURLs: debridCache.cachedUsenetURLs, wait: torBoxWait?.wait)
            DiagnosticsLog.log("usenet", "explicit play surface=movie_row \(UsenetPlaybackDiagnostics.outcome(result, stream: stream, startedAt: started))")
            // Other releases keep polling independently. Only the latest tap may open a player or show an error.
            guard torBoxWait == nil || (movieRoute == quickWatchRouteGeneration && presentation == nil) else {
                if case .ready(let rejected) = result { rejected.nativeUsenetLease?.close() }
                return
            }
            switch result {
            case .ready(let resolved):
                guard torBoxWaits.permitsPlayback(torBoxWait) else { resolved.nativeUsenetLease?.close(); return }
                ref = resolved
            case .unsupported(let message), .failed(let message):
                guard torBoxWaits.permitsPlayback(torBoxWait) else { return }
                // Stopped or still preparing already shows on the row and is announced, so no alert on top.
                if !TorBoxUsenetWaitPresentation.rowCarries(message, waited: torBoxWait != nil) {
                    moviePlaybackMessage = message
                }
                return
            }
        } else if stream.mediaServerPlaybackURL != nil {
            ref = nil
        } else {
            // INSTANT FIRST-PLAY: cache-gate the manual resolve on the account-confirmed sets, so only a genuinely
            // cached tap runs the blocking resolve; a not-confirmed tap returns a nil ref with zero network and
            // primes+plays the embedded torrent instantly, exactly the pre-511c973 tap-to-play snap.
            let evidence = debridCache.providerEvidence(for: stream)
            ref = await DebridCoordinator.shared.resolvedPlaybackRef(
                for: stream, confirmedCachedHashes: permitsUncachedResolution ? nil : debridCache.cachedHashes,
                confirmedUsenetURLs: debridCache.cachedUsenetURLs, providerEvidence: evidence,
                permitsProviderCreate: true)
            guard ref != nil || evidence == nil else {
                moviePlaybackMessage = "This provider could not play the selected source. Choose another source."
                return
            }
        }
        var didTransferPlayback = false
        var attemptPrime: Task<Void, Never>?
        defer { if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() } }
        guard stationRevision == LiveStationPrivacy.shared.revision, partyLaunch?.isCurrent != false,
              sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        let prime = ref == nil
        let pm = moviePlaybackMeta
        // A tapped source-list row / quality pick is an EXPLICIT choice: the player honors it on a
        // start-timeout (retries in place) rather than hopping to a different, lower-quality source.
        @MainActor func movieCurrent() -> Bool {
            guard stationRevision == LiveStationPrivacy.shared.revision, let movieOrigin,
                  movieRoute == quickWatchRouteGeneration, presentation == nil,
                  initialContinueWatchingIntent?.isCurrent() != false, partyLaunch?.isCurrent != false else { return false }
            return SourceOrigin.current(for: stream, clicked: movieOrigin, groups: sourceList.groups) != nil
        }
        var playbackStream = stream
        if prime, let movieAttempt {
            guard movieOrigin != nil else {
                if movieFiles.admits(movieAttempt) { movieFiles.message = String(localized: "Choose the movie from Sources to confirm its provider.") }
                return
            }
            guard let chosen = await movieFiles.resolve(movieAttempt, current: movieCurrent) else { return }
            playbackStream = chosen
        }
        guard let playURL = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: ref?.url,
            fallbackURL: movieAttempt != nil ? playbackStream.playableURL : permitsUncachedResolution
                ? EpisodePlaybackIdentity.usableTorrentFallbackURL(stream.playableURL) : (url ?? stream.playableURL)
        ) else {
            if permitsUncachedResolution {
                moviePlaybackMessage = "This source could not be resolved. Try another source or check your debrid account."
            }
            return
        }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: playURL) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        let currentOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)
        if prime, movieAttempt == nil, stream.mediaServerPlaybackURL == nil {
            torrentPrime?.cancel(); torrentPrime = prepareTorrentStream(stream); attemptPrime = torrentPrime
        }
        // A wait can finish over another player. Bind it only once it owns the launch and its progress.
        if partyLaunch == nil, stream.mediaServerPlaybackURL == nil {
            if torBoxWait == nil, let currentOrigin { core.loadEnginePlayer(for: stream, sourceGroupID: currentOrigin.id) }
        }
        let editionIsCurrent = ServerEditionPlayback.shared.launchAdmission(stream, meta: pm)
        let resumeProposal = await proposedResume(
            pm,
            fromStart: false,
            resumeSuggestion: nil, source: stream
        )
        guard torBoxWaits.permitsPlayback(torBoxWait) else { return }
        // A wait that finished while something else is playing keeps its Play now offer on the row.
        guard torBoxWait == nil || presentation == nil else { return }
        guard torBoxWait == nil || movieRoute == quickWatchRouteGeneration else { return }
        if let partyLaunch {
            guard partyLaunch.isCurrent, presentation == nil, playbackQueueToken == nil,
                  let chosen = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) else { return }
            if stream.mediaServerPlaybackURL == nil { core.loadEnginePlayer(for: stream, sourceGroupID: chosen.id) }
            guard partyLaunch.isCurrent else { return }
        }
        guard !Task.isCancelled else { return }
        guard editionIsCurrent(), mediaServers.admits(stream, for: mediaServerTarget, url: playURL) else {
            moviePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard let resumeProposal else {
            retryServerSelection = stream.mediaServerSelectionID
            moviePlaybackMessage = ServerEditionPlayback.retryMessage
            return
        }
        guard stationRevision == LiveStationPrivacy.shared.revision, initialContinueWatchingIntent?.isCurrent() != false,
              let admittedResume = initialResumeGate.admit(
            resumeProposal,
            currentSessionID: TraktAuth.storedSessionID
        ) else { return }
        let launchOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)
        if prime, let movieAttempt { guard movieFiles.admits(movieAttempt), movieCurrent() else { return } }
        guard sourceOrigin == nil || launchOrigin != nil,
              admitQueuedSource(pm, ref: ref) else { return }
        if stream.mediaServerPlaybackURL != nil { primePlayback(stream, origin: launchOrigin) }
        if torBoxWait != nil, let launchOrigin { core.loadEnginePlayer(for: stream, sourceGroupID: launchOrigin.id) }
        torBoxWait?.played()
        didTransferPlayback = true
        presentation = .player(PlayerLaunch(url: playURL, title: pm.name, headers: stream.requestHeaders,
                                            resume: admittedResume.seconds ?? 0, meta: pm,
                                            qualityText: StreamRanking.signature(playbackStream),
                                            bingeGroup: stream.behaviorHints?.bingeGroup,
                                            isTorrent: prime && stream.isTorrent, debridRef: ref,
                                            sourceStream: ServerEditionPlayback.shared.launch(playbackStream, meta: pm),
                                            sourceAddon: launchOrigin?.addon,
                                            sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                            enginePreference: enginePreference ?? launchEnginePreference,
                                            wasExplicitPick: true,
                                            playbackQueueToken: playbackQueueToken))
    }

    #if !os(tvOS)
    // MARK: Offline download (#30)

    /// Queue an offline download of a chosen MOVIE source. Resolves the URL EXACTLY as `playStream` does
    /// (cached-debrid direct link preferred, else the source's `playableURL`), builds the same
    /// `PlaybackMeta`, and hands both to `DownloadManager`. Device-local only; writes nothing to the
    /// account / libraryItem docs.
    private func downloadStream(_ stream: CoreStream, url: URL, owner: NativeDownloadOwner) async {
        guard owner.isCurrent, owner.allows(stream) else { return }
        let evidence = debridCache.providerEvidence(for: stream)
        let ref = await DebridCoordinator.shared.resolvedPlaybackRef(for: stream, providerEvidence: evidence, permitsProviderCreate: true)
        guard ref != nil || evidence == nil else { return }
        guard owner.isCurrent, owner.allows(stream) else { ref?.nativeUsenetLease?.close(); return }
        let resolved = ref?.url
        // Only the admitted download may prepare a local listener. LAN servers keep their own prime.
        if resolved == nil, stream.isTorrent, StremioServer.isCustom,
           !NativeDownloadOwner.isLocalPeer(url.absoluteString, isTorrent: true) {
            torrentPrime?.cancel()
            torrentPrime = prepareTorrentStream(stream)
        }
        // meta can be nil for a hub-seeded tt not yet in Cinemeta (its sources still list); the seed
        // id/title keep the download record usable instead of silently dropping the tap.
        let m = meta
        let pm = PlaybackMeta(libraryId: m?.id ?? id, videoId: m?.id ?? id, type: "movie",
                              name: m?.name ?? title, poster: m?.poster ?? seedBackdrop, season: nil, episode: nil)
        guard let mediaURL = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: resolved, fallbackURL: url
        ) else { return }
        let record = await DownloadManager.shared.download(stream: stream, meta: pm, resolvedURL: mediaURL,
                                        sourceName: stream.name, qualityText: StreamRanking.signature(stream),
                                        nativeUsenetLease: ref?.nativeUsenetLease, nativeOwner: owner)
        if let notice = record.admissionNotice, owner.ownsDevice, owner.isCurrent, (meta?.id ?? id) == pm.libraryId {
            moviePlaybackMessage = notice
        }
    }

    /// Present the pre-download quality picker for the MOVIE (#30 follow-up): hands the picker the SAME
    /// display-filtered, ranked groups + remembered-quality continuity + source pin + confirmed cached-debrid
    /// hashes the source list and `StreamRanking.best` already use, so it lists exactly the sources "Download
    /// best" would have chosen from and the user picks the exact quality to save. Sync: the movie's sources are
    /// already loaded when the `movieReady`-gated chip fires. Only the chosen row can start a transfer.
    private func presentMovieDownloadPicker() {
        downloadPicker = DownloadPickerRequest(
            meta: moviePlaybackMeta, episode: nil, groups: rankedMovie().groups,
            continuity: rememberedQuality, pin: sourcePin, providers: debridCache.providerSnapshot,
            owner: sourcesOwner)
    }

    /// Present the pre-download quality picker for a SERIES' primary episode (#30 follow-up), the series twin
    /// of the movie Download chip. A series detail loads meta only, so this first loads + settles THAT
    /// episode's streams (mirroring the episode page's resolve gate), then hands the picker the SAME
    /// display-filtered groups + remembered-quality continuity + source pin + confirmed cached-debrid hashes
    /// the play path uses, tagged with the episode's `DebridEpisode(season:episode:)` so a season-pack link
    /// resolves to the right episode. No-op if meta is missing or nothing settles. The picker's coordinator
    /// starts only the chosen source.
    private func presentSeriesDownloadPicker(_ video: CoreVideo) async {
        guard downloads.permitsLibrary, let m = meta else { return }
        // The episode sources requested below are resolved for the owner of the device now.
        let owner = NativeDownloadOwner()
        let settlementStartedAt = Date()
        core.loadMeta(type: "series", id: m.id, streamType: "series", streamId: video.id)
        var groups: [CoreStreamSourceGroup] = []
        while true {
            guard owner.isCurrent, owner.ownsDevice, downloads.permitsLibrary else { return }
            groups = iOSDisplayGroups(core.streamGroups(forStreamId: video.id))
            let progress = core.streamLoadProgress(forStreamId: video.id)
            let elapsed = Date().timeIntervalSince(settlementStartedAt)
            if StreamRanking.resolveSettled(groups, loaded: progress.loaded, total: progress.total,
                                            secondsSinceRequestStart: elapsed, rememberedQuality: rememberedQuality) { break }
            if elapsed >= StreamRanking.completeSetDeadline { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard downloads.permitsLibrary, owner.isCurrent, owner.ownsDevice, !groups.isEmpty else { return }
        let ep = video.season.flatMap { season in
            video.episode.flatMap { episode in
                season >= 0 && episode > 0 ? DebridEpisode(season: season, episode: episode) : nil
            }
        }
        let pm = PlaybackMeta(libraryId: m.id, videoId: video.id, type: "series",
                              name: m.name, poster: video.thumbnail ?? m.poster,
                              season: video.season, episode: video.episode)
        downloadPicker = DownloadPickerRequest(
            meta: pm, episode: ep, groups: groups,
            continuity: rememberedQuality, pin: sourcePin, providers: debridCache.providerSnapshot,
            subtitle: video.season.flatMap { s in video.episode.map { "S\(s)E\($0)" } },
            owner: owner, episodeReleaseDate: ReleaseAgenda.automaticEpisodeDate(video.released))
    }
    #endif

    // MARK: Live backdrop + LIVE badge + source list (no VOD chrome)

    /// The Live channel page: the same cinematic backdrop + title block as a movie, but stripped of
    /// VOD chrome: no trailer chip, no movie-style synopsis paragraph, no skip/chapter UI. A "LIVE"
    /// badge sits beside the title, then a now/next EPG strip (when the channel carries a schedule),
    /// and the full channel source list lets the user pick a stream.
    @ViewBuilder private var livePage: some View {
        ZStack(alignment: .bottomLeading) {
            backdrop
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                HStack(alignment: .center, spacing: Theme.Space.sm) {
                    if let station = liveChannelPage?.channel, station.localName != nil || station.localNumber != nil {
                        Text(verbatim: station.displayedTileName).font(Theme.Typography.sectionTitle).lineLimit(2)
                    } else { titleOrLogo }
                    liveBadge
                }
                metaRow
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.bottom, Theme.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Cap the live hero ZStack's own width to the viewport (same fix as iOSDetailView.hero).
        .frame(maxWidth: .infinity, alignment: .leading)
        // The same circular back / overflow chrome the VOD hero wears (#125): the nav bar is hidden on
        // this pushed page too (see body), so without the back disc a live channel / sport event had NO
        // back affordance at all, and the Live tab's only escape was relaunching the app.
        .overlay(alignment: .topLeading) { heroChrome }
        epgStrip
        liveSourceSection
    }

    /// Now/Next EPG strip for a live channel. The schedule already rides in the meta JSON
    /// (`behaviorHints.hasScheduledVideos` + dated `videos[]`); no XMLTV/networking on the client.
    /// When `EPGSchedule` resolves, show a NOW row (program title + "until <next start>") and a NEXT
    /// row (title + start time). Otherwise, if the meta has a description, show it (lower-fidelity
    /// add-ons that only put Now/Next text in `description`). Times format with the device LOCALE
    /// (short time), turning the UTC `released` into a local clock reading. Display-only; reuses the
    /// existing eyebrow / label / body tokens.
    @ViewBuilder private var epgStrip: some View {
        if let m = meta {
            if let schedule = EPGSchedule(meta: m) {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if let now = schedule.now {
                        epgRow(eyebrow: "NOW",
                               title: now.episodeTitle,
                               detail: schedule.next?.releasedDate.map { "until \(Self.epgTime.string(from: $0))" })
                    }
                    if let next = schedule.next {
                        epgRow(eyebrow: "NEXT",
                               title: next.episodeTitle,
                               detail: next.releasedDate.map { Self.epgTime.string(from: $0) })
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.md)
            } else if let d = m.description, !d.isEmpty {
                Text(verbatim: d.addonDisplayParagraph)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.md)
            }
        }
    }

    /// One EPG row: an eyebrow tag (NOW / NEXT), the program title, and an optional time detail.
    private func epgRow(eyebrow: String, title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Text(eyebrow)
                .font(Theme.Typography.eyebrow).tracking(1.5)
                .foregroundStyle(Theme.Palette.accent)
            Text(verbatim: title.addonDisplayText)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    /// Device-locale short-time formatter (UTC `released` → local clock reading). `static let` to
    /// avoid per-row allocation; locale/time-zone default to the device's current settings.
    private static let epgTime: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    /// The red "LIVE" pill that marks a live channel (the live counterpart to the VOD trailer/Watch
    /// affordances this page drops).
    private var liveBadge: some View {
        Text("LIVE")
            .font(Theme.Typography.eyebrow).tracking(1.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Theme.Palette.danger, in: Capsule())
            .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
    }

    /// The channel's source list, played through the live launch path (which preserves the live
    /// `type` so the player tunes for live). Same component as the movie list, minus the
    /// remembered-quality continuity hint (live streams don't carry meaningful quality memory).
    @ViewBuilder private var liveSourceSection: some View {
        // Suspend the list rebuild while the player cover is up (see sourceSection): skip rankedGroups and
        // pass an empty list, so the hidden live detail stops re-rendering behind the video.
        let suspended = presentation != nil
        let requiredBase = liveChannelPage.flatMap { $0.provider == nil ? nil : $0.channel.addonBase }
        let confirmedCache = debridCache.confirmedCacheSnapshot
        iOSSourceList(
            groups: suspended ? [] : rankedLive(),
            sourceRows: suspended ? [] : sourceList.quickFilterGroups.filter { requiredBase == nil || $0.group.id == requiredBase },
            sourceAddonIDs: suspended ? [] : sourceList.sourceAddonIDs,
            sourceReasons: suspended ? nil : sourceList.sourceReasons,
            progressStreamID: nil,
            playbackMeta: livePlaybackMeta,
            handoffRoute: .init(generation: quickWatchRouteGeneration),
            handoffRouteIsCurrent: detailHandoffIsCurrent,
            liveHandoffIsCurrent: { stream, origin in
                guard presentation == nil,
                      LiveStationPrivacy.permitsDetail(type: type, id: livePlaybackMeta.libraryId, page: liveChannelPage),
                      SourceOrigin.current(for: stream, clicked: origin, groups: sourceList.groups) != nil else { return false }
                return liveChannelPage?.admitsPlayback(type: type, id: livePlaybackMeta.libraryId, origin: origin.engineBase,
                    selected: core.metaDetails?.selected?.liveProvider) != false
            },
            states: !suspended && sourceList.isSettled ? core.streamAddonStates() : [],
            sourcesSettled: sourceList.isSettled,
            pinContext: pinContext,
            cachedHashes: confirmedCache.hashes,
            checkedSwarms: torboxSearch.currentSwarmCounts(),
            cachedUsenetURLs: confirmedCache.usenetURLs,
            play: { stream, url in Task { await playLiveStream(stream, url: url) } },
            playWithAddon: { stream, url, origin, preference in
                Task { await playLiveStream(stream, url: url, sourceOrigin: origin, enginePreference: preference) }
            },
            playWithEngine: { stream, url, preference in
                Task { await playLiveStream(stream, url: url, enginePreference: preference) }
            },
            launchEnginePreference: launchEnginePreference,
            onLaunchEnginePreferenceChange: { launchEnginePreference = $0 },
            bestStream: sourceList.best,
            resolutionTiers: sourceList.tiers,
            sessionAudioLanguages: sourceList.sessionAudioLanguages,
            onSessionAudioLanguageChange: { sourceList.sessionAudioLanguages = $0 },
            isSuspended: suspended,
            refind: refindEnabled ? { refindMovieSources() } : nil,
            quickFilters: sourceList.quickFilters,
            preparingQuickFilters: sourceList.preparingQuickFilters,
            onQuickFiltersChange: { sourceList.setQuickFilters($0) },
            onManualBest: { sourceList.setManualBest($0) }
        )
        .equatable()   // see sourceSection: skip re-diffing the list on unrelated re-renders
        .padding(.horizontal, Theme.Space.md)
    }

    /// Play a chosen live channel source. Mirrors `playStream`, but the `PlaybackMeta.type` is the
    /// channel's own live type (tv / channel / events), which the player reads via `LiveTypes` to
    /// engage live tuning and to NO-OP resume/progress. No resume offset is requested or recorded;
    /// a live stream has no meaningful position to restore.
    private func playLiveStream(
        _ stream: CoreStream,
        url: URL,
        sourceOrigin: SourceOrigin? = nil,
        enginePreference: PlayerEngineRouter.Override? = nil
    ) async {
        guard !preparing, let m = meta else { return }
        let clicked = liveChannelPage == nil ? nil : sourceOrigin
        let origin = SourceOrigin.current(for: stream, clicked: clicked, groups: sourceList.groups)
        guard clicked == nil || origin != nil,
              LiveStationPrivacy.permitsDetail(type: type, id: m.id, page: liveChannelPage),
              liveChannelPage?.admitsPlayback(type: type, id: m.id, origin: origin?.engineBase,
                  selected: core.metaDetails?.selected?.liveProvider) != false else { return }
        let boundOrigin = liveChannelPage == nil ? nil : origin
        let preparingAttempt = preparation.begin()
        defer { preparation.finish(preparingAttempt) }
        primePlayback(stream, origin: boundOrigin)
        let pm = PlaybackMeta(libraryId: m.id, videoId: m.id, type: type,
                              name: m.name, poster: m.poster, season: nil, episode: nil)
        presentation = .player(PlayerLaunch(url: url, title: m.name, headers: stream.requestHeaders,
                                            resume: 0, meta: pm,
                                            qualityText: StreamRanking.signature(stream),
                                            bingeGroup: stream.behaviorHints?.bingeGroup,
                                            isTorrent: stream.isTorrent, sourceStream: stream,
                                            sourceAddon: boundOrigin?.addon,
                                            sourceInstallation: boundOrigin.flatMap {
                                                PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "")
                                            },
                                            enginePreference: enginePreference ?? launchEnginePreference,
                                            wasExplicitPick: clicked != nil,
                                            liveNavigation: stream.isTorrent ? nil : liveChannelPage?.navigation(
                                                type: type, id: m.id, stationOrigin: boundOrigin,
                                                schedule: LiveProgrammeSchedule.capture(
                                                    type: type, id: m.id, origin: origin))))
    }

    // MARK: Series season selector + episode cards

    /// Cinema episode cards keep a generous, readable width on every touch/Mac surface. Compact iPhones
    /// get a card just under the viewport so the next episode peeks into the rail; regular iPad layouts
    /// get a wider card without making the horizontal focus path needlessly long.
    @State private var episodeRailFirstVisible = 0
    /// TMDB season poster art for the season selector, keyed by season number.
    @State private var seasonPosters: [Int: String] = [:]
    /// TMDB ratings for the season on screen (episode number to rating), and its Top rated episodes.
    struct EpisodeRatings: Equatable { var title: String? = nil; var season: Int? = nil; var byEpisode: [Int: EpisodeScores] = [:]; var top: Set<Int> = [] }
    @State private var episodeRatings = EpisodeRatings()
    @State private var chartScores = EpisodeChart.Scores()
    @State private var chartJump: EpisodeChartJump?
    @State private var episodeNumberLabels: EpisodeNumberLabels?
    @FocusState private var chartFocus: String?
    @AccessibilityFocusState private var chartAccessibilityFocus: String?
    @ObservedObject private var wholeEpisodeStore = WholeEpisodeStore.shared
    @State private var wholeEpisodeCache = WholeEpisodeDetailCache()
    @State private var revealAllEpisodes = false
    @State private var episodeLabelFailed = false

    private var wholeEpisodePage: WholeEpisodeDetail? {
        guard playbackQueueToken == nil, initialTraktNextEpisodeOffer == nil,
              !WatchPartyLobby.shared.isPartyPage(watchPartyPage), !selectingEpisodes, !episodeSectionSuspended,
              effectiveType == "series", let videos = meta?.videos else { return nil }
        return wholeEpisodeCache.page(series: metaRequestID, videos: videos, core: core, store: wholeEpisodeStore)
    }

    @State private var episodeNavigation = EpisodeNavigator()
    @State private var episodeOrderAnchor: String?
    @State private var episodeNavigationLifetime = UUID()
    @State private var episodeRailInitialPosition = EpisodeRailInitialPositionPolicy()
    @StateObject private var manualWatchedAction = ProfileMutationPresentation()
    @State private var episodeWatchReview: EpisodeWatchReview?

    private var episodeRailScope: String {
        "\(String(describing: profiles.activeID)):\(account.credentialBoundaryGeneration):\(effectiveType):\(metaRequestID)"
    }

    private var episodeNumberingPrivate: Bool {
        initialTraktSessionID != nil || initialContinueWatchingIntent?.source.isPrivate == true ||
            initialTraktNextEpisodeOffer != nil || playbackQueueToken != nil || WatchPartyLobby.shared.isPartyPage(watchPartyPage)
    }

    private var episodeRailHistoryReady: Bool {
        guard meta?.id == metaRequestID else { return false }
        if core.usesNativeProfileState {
            return core.metaDetails?.watchedVideoIds != nil
                && core.nativeViewerTargetIsCurrent(.capture(core: core))
        }
        return true
    }

    private struct EpisodeRailFocusRequest: Equatable {
        let scope: String
        let season: Int
        let ids: [String]
        let watched: Set<String>
        let ready: Bool
        let preferred: String?
    }

    private struct EpisodeRailPositions: PreferenceKey {
        static let defaultValue: [String: CGFloat] = [:]
        static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
            value.merge(nextValue(), uniquingKeysWith: { _, new in new })
        }
    }

    private func jumpToChartEpisode(_ jump: EpisodeChartJump) {
        let target = jump.target
        guard !selectingEpisodes, !episodeSectionSuspended, meta?.id == target.title,
              jump.additionalValidation == nil || !episodeNumberingPrivate,
              jump.isCurrent(core: core, profiles: profiles, offer: initialTraktNextEpisodeOffer) else { return }
        didApplySeason = true
        episodeRailInitialPosition.userInteracted(scope: episodeRailScope, season: target.season)
        if episodeNavigation.filtered { episodeNavigation.search("") }
        if wholeEpisodePage?.index.hidden.contains(target.videoID) == true { revealAllEpisodes = true }
        season = target.season
        chartJump = jump
    }

    private func positionChartEpisode(pageProxy: ScrollViewProxy, railProxy: ScrollViewProxy? = nil) async {
        guard let jump = chartJump else { return }
        let target = jump.target
        defer { if chartJump?.id == jump.id { chartJump = nil } }
        func current() -> Bool {
            !Task.isCancelled && chartJump?.id == jump.id && season == target.season &&
                meta?.id == target.title && !selectingEpisodes && !episodeSectionSuspended &&
                (jump.additionalValidation == nil || !episodeNumberingPrivate) &&
                jump.isCurrent(core: core, profiles: profiles, offer: initialTraktNextEpisodeOffer)
        }
        // Let the season and any previous search retire before addressing the new lazy grid or rail.
        await Task.yield()
        guard current() else { return }
        if let railProxy {
            pageProxy.scrollTo(Self.episodesTopAnchor, anchor: .top)
            railProxy.scrollTo(target.videoID, anchor: .leading)
        } else {
            pageProxy.scrollTo(target.videoID, anchor: .center)
        }
        await Task.yield()
        guard current() else { return }
        chartFocus = target.videoID
        chartAccessibilityFocus = target.videoID
        // Keep the selected card ring visible for touch users while the grid settles.
        try? await Task.sleep(for: .seconds(2))
    }

    @ViewBuilder private func chartHighlight(_ videoID: String) -> some View {
        if chartJump?.target.videoID == videoID {
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .strokeBorder(Theme.Palette.accent, lineWidth: 3)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func episodeHeader(_ videos: [CoreVideo], count: Int) -> some View {
        let heading = iOSRailHeader(eyebrow: "\(count) episode\(count == 1 ? "" : "s")", title: "Episodes")
        let actions = Group {
            if let meta, meta.type == "series", meta.behaviorHints?.hasScheduledVideos != true, !selectingEpisodes {
                EpisodeChartControl(title: meta.id, viewer: episodeRailScope, videos: videos,
                                    watched: { episodeRailHistoryReady ? localWatchedSet : nil },
                                    scores: chartScores, offer: initialTraktNextEpisodeOffer,
                                    begin: { cancelPendingQuickWatch() }, jump: jumpToChartEpisode)
                if initialTraktNextEpisodeOffer == nil, playbackQueueToken == nil {
                    DetailGuestButton(item: meta, season: season, source: detailSeason,
                        watched: episodeRailHistoryReady ? localWatchedSet : [], revealed: revealedEpisodeIds,
                        hidden: revealAllEpisodes ? [] : wholeEpisodePage?.index.hidden ?? [],
                        spoilerSafe: spoilerSafe, jump: jumpToChartEpisode)
                }
                if !episodeNumberingPrivate, !episodeSectionSuspended, !meta.indicatesLive, profiles.active?.isKids == false {
                    EpisodeLinksControl(title: meta.id, videos: videos, season: season,
                                        begin: { cancelPendingQuickWatch() }, jump: jumpToChartEpisode,
                                        labels: $episodeNumberLabels)
                        .id("numbering-\(episodeRailScope)")
                }
            }
            if meta?.type == "series", meta?.indicatesLive == false, !selectingEpisodes,
               playbackQueueToken == nil, initialTraktNextEpisodeOffer == nil, profiles.active?.isKids == false,
               !WatchPartyLobby.shared.isPartyPage(watchPartyPage) {
                EpisodeShuffleButton(season: season) { choice in
                    guard !episodeSectionSuspended else { return }
                    selectRandomEpisode(choice)
                }
                .id("shuffle-\(episodeRailScope)-\(season)")
            }
            #if !os(tvOS)
            if downloads.permitsLibrary { episodeDownloadMenu(videos) }
            #endif
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.sm) {
                heading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                actions.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                heading
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) { actions }
            }
        }
    }

    private func retireEpisodeNavigation() {
        episodeNavigationLifetime = UUID()
        episodeOrderAnchor = nil
        episodeNavigation = EpisodeNavigator()
        revealedEpisodeIds = []
    }

    private func episodeFinder(_ page: EpisodeDetailPage, focus: EpisodeRailFocusRequest) -> some View {
        let owner = episodeRailScope, shown = season, lifetime = episodeNavigationLifetime
        func current() -> Bool {
            owner == episodeRailScope && shown == season && lifetime == episodeNavigationLifetime && !episodeSectionSuspended
        }
        func begin() {
            guard current() else { return }
            episodeRailInitialPosition.userInteracted(scope: owner, season: shown)
            didApplySeason = true
        }
        return EpisodeNavigationControls(navigation: episodeNavigation, sections: page.sections,
                                         showSort: true, canRank: page.canRank, begin: begin) { next in
            guard current(), next != episodeNavigation else { return }
            begin()
            episodeOrderAnchor = next.restoredAnchor(after: episodeNavigation, previousIDs: focus.ids,
                focused: chartFocus ?? chartAccessibilityFocus, firstVisible: wideDetailLayout ? 0 : episodeRailFirstVisible,
                resume: focus.preferred)
            episodeRailFirstVisible = 0
            episodeNavigation = next
        }
        .id(lifetime)
        .onValueChange(of: page.canRank) { available in
            if !available, episodeNavigation.order == .rating { episodeNavigation.order = .ascending }
        }
    }

    @ViewBuilder private func episodeList(viewportWidth: CGFloat, pageProxy: ScrollViewProxy) -> some View {
        if let videos = meta?.videos, !videos.isEmpty {
            let seasons = Array(Set(videos.compactMap { $0.season })).sorted()
            let watched = watchedSet
            let selected = episodes(videos)
            let choices = wholeEpisodePage
            let page = EpisodeDetailPage(navigation: episodeNavigation, selected: selected, available: videos,
                season: season, spoilerSafe: spoilerSafe, watched: watched, revealed: revealedEpisodeIds,
                ratings: episodeRatings.byEpisode, ratingSeason: episodeRatings.season,
                ratingTitle: episodeRatings.title, title: metaRequestID,
                hidden: revealAllEpisodes ? [] : choices?.index.hidden ?? [], hideSynopsis: detailOptions.hideSynopsis)
            let visibleEpisodes = choices?.index.present(page.episodes, reveal: revealAllEpisodes, id: \.id) ?? page.episodes
            let focusRequest = EpisodeRailFocusRequest(scope: episodeRailScope, season: season,
                ids: visibleEpisodes.map(\.id), watched: localWatchedSet, ready: episodeRailHistoryReady,
                preferred: episodeListTarget(videos)?.id)
            let cardWidth = CinemaRailLayout.episodeWidth(viewport: viewportWidth,
                                                         inset: Theme.Space.md, spacing: Theme.Space.md)
            // Once per render, never per card (see EpisodeCardRenderFacts).
            let cardFacts = EpisodeCardRenderFacts(upNextEpisodeID: { upNextEpisodeID },
                                                   seriesOrder: { sortedEpisodes(videos) })
            let pageSize = CinemaRailLayout.visibleEpisodes(viewport: viewportWidth, cardWidth: cardWidth,
                                                            inset: Theme.Space.md, spacing: Theme.Space.md)
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                episodeHeader(videos, count: visibleEpisodes.count)
                if let choices {
                    WholeEpisodeControls(page: choices, core: core, reveal: $revealAllEpisodes) {
                        cancelPendingQuickWatch()
                        episodeRailInitialPosition.userInteracted(scope: episodeRailScope, season: season)
                    }
                    if let meta {
                        DownloadTripLink(list: .series(meta, omit: choices.index.hidden.union(choices.index.omitted)))
                    }
                }
                if episodeLabelFailed {
                    Text("Couldn’t save the label. Check the episode or clear old labels in Settings.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                if let meta, meta.type == "series" {
                    SeriesSubtitleDetailControl(series: meta.id, title: meta.name)
                        .id("series-subtitles-" + meta.id)
                }

                // Always render the season chips (even single-season): they host the per-season /
                // whole-series Mark-Watched menu (long-press), the same as tvOS.
                if !seasons.isEmpty {
                    HStack(spacing: Theme.Space.sm) {
                        #if !os(tvOS)
                        // #119: persistent running count while multi-selecting, pinned OUTSIDE the
                        // scrolling chips (it must not scroll away on a long season row) so a pick
                        // made on another season stays visible after switching.
                        if downloads.permitsLibrary, selectingEpisodes, !selectedEpisodeIds.isEmpty {
                            Text(selectionCountLabel(videos))
                                .font(Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.accent)
                                .fixedSize()
                        }
                        #endif
                        // Season posters on every device (2026-10-15), the phone included.
                        seasonPosterStrip(seasons, watched: watched)
                    }
                    .id(Self.seasonStripAnchor)
                    .background {
                        GeometryReader { stripGeo in
                            Color.clear.preference(key: SeasonStripHeightPreferenceKey.self, value: stripGeo.size.height)
                        }
                    }
                }

                #if !os(tvOS)
                // #119: live batch progress / end-of-batch summary for THIS series, and the
                // multi-select action bar while picking episodes.
                if downloads.permitsLibrary {
                    batchStatusLine
                    if selectingEpisodes { episodeSelectionBar(videos) }
                }
                #endif

                if manualWatchedAction.isRunning {
                    ProgressView("Updating watched status…").font(Theme.Typography.label)
                } else if let error = manualWatchedAction.errorMessage {
                    Text(error).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }

                Color.clear
                    .frame(height: 1)
                    .id(Self.episodesTopAnchor)
                    .background {
                        GeometryReader { anchorGeo in
                            Color.clear.preference(
                                key: EpisodeTopOffsetPreferenceKey.self,
                                value: anchorGeo.frame(in: .named(Self.detailScrollSpace)).minY
                            )
                        }
                    }
                    .accessibilityHidden(true)

                if videos.count > 1 || episodeNavigation.filtered {
                    episodeFinder(page, focus: focusRequest)
                }

                // Mac / iPad: the whole season as a grid of the same cards, read top to bottom with the page.
                if visibleEpisodes.isEmpty && !selected.isEmpty && !episodeNavigation.filtered {
                    Text("All episodes in this season are hidden. Choose Reveal all episodes to see them.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else if visibleEpisodes.isEmpty && episodeNavigation.filtered {
                    Text("No matching episodes").foregroundStyle(Theme.Palette.textSecondary)
                } else if wideDetailLayout {
                    AnyView(episodeGrid(visibleEpisodes, watched: watched, viewportWidth: viewportWidth, facts: cardFacts))
                        .task(id: chartJump?.id) { await positionChartEpisode(pageProxy: pageProxy) }
                        .onValueChange(of: episodeNavigation) { _ in
                            guard chartJump == nil, let anchor = episodeOrderAnchor,
                                  focusRequest.ids.lazy.filter({ $0 == anchor }).prefix(2).count == 1 else { return }
                            pageProxy.scrollTo(anchor, anchor: .center)
                        }
                        // The grid's counterpart of the rail's opening scroll: the page opens on the episode the
                        // viewer is on (Naruto opened on episode 1 on Mac). Same one-shot claim per season, so a
                        // late history update never moves the page again; episode 1 keeps the hero in view.
                        .task(id: focusRequest) {
                            await Task.yield()
                            guard !Task.isCancelled, season == focusRequest.season,
                                  episodeRailScope == focusRequest.scope,
                                  let index = episodeRailInitialPosition.claim(
                                    scope: focusRequest.scope, season: focusRequest.season, ids: focusRequest.ids,
                                    watched: focusRequest.watched, ready: focusRequest.ready,
                                    preferred: focusRequest.preferred), index > 0 else { return }
                            pageProxy.scrollTo(focusRequest.ids[index], anchor: .center)
                        }
                    Color.clear
                        .frame(height: 1)
                        .background {
                            GeometryReader { endGeo in
                                Color.clear.preference(key: EpisodeBottomOffsetPreferenceKey.self,
                                                       value: endGeo.frame(in: .named(Self.detailScrollSpace)).minY)
                            }
                        }
                        .accessibilityHidden(true)
                } else {
                    // Phone: keep the episode rail horizontal so one large cinematic card owns the reader's attention.
                    // LazyHStack still bounds thumbnail construction for long seasons; the parent detail scroll
                    // remains vertical, so this rail does not create a competing cross-axis focus path.
                    AnyView(ScrollViewReader { railProxy in
                        VStack(spacing: Theme.Space.sm) {
                            ScrollView(.horizontal, showsIndicators: true) {
                                LazyHStack(alignment: .top, spacing: Theme.Space.md) {
                                    ForEach(visibleEpisodes, id: \.id) { v in
                                        episodeRow(v, isWatched: watched.contains(v.id), progress: episodeProgress(v),
                                                   cardWidth: cardWidth, facts: cardFacts)
                                            .focused($chartFocus, equals: v.id)
                                            .accessibilityFocused($chartAccessibilityFocus, equals: v.id)
                                            .overlay { chartHighlight(v.id) }
                                            .overlay(alignment: .bottomTrailing) {
                                                episodeActionsOverlay(v, isWatched: watched.contains(v.id))
                                            }
                                            .id(v.id)
                                            .background {
                                                GeometryReader { cardGeo in
                                                    Color.clear.preference(key: EpisodeRailPositions.self,
                                                        value: [v.id: cardGeo.frame(in: .named("cinema-episode-rail")).minX])
                                                }
                                            }
                                    }
                                }
                                .padding(.vertical, Theme.Space.xs)
                            }
                            .coordinateSpace(name: "cinema-episode-rail")
                            .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { value in
                                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                                episodeRailInitialPosition.userInteracted(scope: episodeRailScope, season: season)
                            })
                            .onPreferenceChange(EpisodeRailPositions.self) { positions in
                                if let index = visibleEpisodes.firstIndex(where: {
                                    guard let x = positions[$0.id] else { return false }
                                    return x + cardWidth > 1 && x < viewportWidth - Theme.Space.md * 2
                                }), index != episodeRailFirstVisible { episodeRailFirstVisible = index }
                            }
                            // One rail per season: the horizontal offset belongs to the season it was scrolled in.
                            // Without this the scroll view survived a season switch and kept, say, the far end of
                            // Season 1 when Season 2 was picked (the one-shot initial position is already spent
                            // for a season visited before, so nothing re-positioned it).
                            .id("episode-rail-\(season)")
                            .onValueChange(of: episodeNavigation) { _ in
                                guard chartJump == nil else { return }
                                if let anchor = episodeOrderAnchor,
                                   focusRequest.ids.lazy.filter({ $0 == anchor }).prefix(2).count == 1 {
                                    railProxy.scrollTo(anchor, anchor: .leading)
                                } else if let first = visibleEpisodes.first {
                                    railProxy.scrollTo(first.id, anchor: .leading)
                                }
                            }
                            HStack(spacing: Theme.Space.sm) {
                                episodePageButton(forward: false, count: visibleEpisodes.count, pageSize: pageSize) {
                                    pageEpisodes(forward: false, episodes: visibleEpisodes, pageSize: pageSize, proxy: railProxy)
                                }
                                Spacer(minLength: 0)
                                Text(visibleEpisodes.isEmpty ? "No episodes" : "\(min(episodeRailFirstVisible + 1, visibleEpisodes.count))–\(min(episodeRailFirstVisible + pageSize, visibleEpisodes.count)) of \(visibleEpisodes.count)")
                                    .font(Theme.Typography.label)
                                    .foregroundStyle(Theme.Palette.textSecondary)
                                    .accessibilityLabel("Visible episodes")
                                Spacer(minLength: 0)
                                episodePageButton(forward: true, count: visibleEpisodes.count, pageSize: pageSize) {
                                    pageEpisodes(forward: true, episodes: visibleEpisodes, pageSize: pageSize, proxy: railProxy)
                                }
                            }
                        }
                        .task(id: chartJump?.id) {
                            await positionChartEpisode(pageProxy: pageProxy, railProxy: railProxy)
                        }
                        .task(id: focusRequest) {
                            // Allow the lazy rail to lay out before its initial scroll. Cancellation and
                            // the one-shot policy prevent a late history update from stealing the position.
                            await Task.yield()
                            guard !Task.isCancelled, season == focusRequest.season,
                                  episodeRailScope == focusRequest.scope,
                                  let index = episodeRailInitialPosition.claim(
                                    scope: focusRequest.scope, season: focusRequest.season, ids: focusRequest.ids,
                                    watched: focusRequest.watched, ready: focusRequest.ready,
                                    preferred: focusRequest.preferred) else { return }
                            episodeRailFirstVisible = index
                            railProxy.scrollTo(focusRequest.ids[index], anchor: .leading)
                        }
                    })
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Episodes")
                }
            }
            .padding(.horizontal, Theme.Space.md)
            // Season poster art for the wide selector; the series poster stands in until (or unless) it lands.
            .task(id: meta?.id) {
                seasonPosters = [:]
                guard let id = meta?.id else { return }
                let postPlay = PostPlayCatalog.capture(id: id, type: "series")
                postPlay?.setFinale(nil)
                let posters = await TMDBClient.seasonPosters(metaID: id, postPlay: postPlay)
                guard !Task.isCancelled, meta?.id == id else { return }
                seasonPosters = posters
            }
            // Per-episode scores (IMDb, TMDB, Trakt) for the season on screen: the card's plate and Top rated.
            .task(id: "\(meta?.id ?? "")#\(season)") {
                guard let id = meta?.id else { return }
                let shown = season
                let scope = EpisodeChart.Scope(title: id, viewer: episodeRailScope)
                let owner = feedback.viewer
                let result = await TMDBClient.detailSeason(metaID: id, season: shown)
                let scores = result.scores
                guard !Task.isCancelled, meta?.id == id, season == shown else { return }
                guard owner == feedback.viewer, scope == EpisodeChart.Scope(title: id, viewer: episodeRailScope) else { return }
                detailSeason = .init(viewer: owner, request: scope.request, season: shown, result: result)
                chartScores.record(scores, season: shown, scope: scope)
                episodeRatings = EpisodeRatings(title: id, season: shown, byEpisode: scores,
                                                top: TMDBClient.topRatedEpisodes(scores.compactMapValues(\.headline)))
            }
            .modifier(EpisodeWatchPrefixConfirmation(core: core, title: detailTarget.id,
                available: !episodeSectionSuspended && !selectingEpisodes && initialTraktNextEpisodeOffer == nil,
                review: $episodeWatchReview, action: manualWatchedAction))
            // Initial season = the season you were LAST watching (Continue Watching), else first-unwatched,
            // else the first non-special, else 1, matching the tvOS rule. Re-applies when a large series'
            // episode metadata changes after the list first appears, including same-count season/release
            // corrections. The existing guard preserves a valid manual selection.
            .onAppear { applyEpisodeSeason(seasons); publishSeriesWatchRollup() }
            // The compatibility observer keeps this new-value action available at the iOS 16 floor.
            .onValueChange(of: videos) { _ in
                applyEpisodeSeason(Array(Set(videos.compactMap { $0.season })).sorted())
                publishSeriesWatchRollup()
            }
            .onValueChange(of: watched) { _ in
                publishSeriesWatchRollup()   // a mark flips the show-level badge (#143)
                applyEpisodeSeason(seasons)  // the opening season waits for this history
            }
            .onValueChange(of: episodeRailHistoryReady) { _ in applyEpisodeSeason(seasons) }
            .onValueChange(of: season) { _ in
                didApplySeason = true
                episodeRailFirstVisible = 0   // the fresh season rail starts at its first episode
                retireEpisodeNavigation()
            }
            .onDisappear { manualWatchedAction.cancel(); retireEpisodeNavigation() }
            .onValueChange(of: wholeEpisodeStore.revision) { _ in
                episodeRailFirstVisible = 0
                episodeLabelFailed = false
            }
            .onValueChange(of: revealAllEpisodes) { _ in episodeRailFirstVisible = 0 }
            .onValueChange(of: episodeRailScope) { _ in
                revealAllEpisodes = false
                episodeLabelFailed = false
                manualWatchedAction.cancel()
                chartScores = .init()
                chartJump = nil
                retireEpisodeNavigation()
                didApplySeason = false
                applyEpisodeSeason(seasons)
            }
        } else if let meta, effectiveType == "series", !LiveTypes.contains(type) {
            SupplementalEpisodeChoices(meta: meta, core: core) { choice in
                autoPlayConsumed = true
                randomPickPlayIntent?.revoke()
                supplementalChoice = choice
            }
            .padding(.horizontal, Theme.Space.md)
        }
    }

    /// The per-card actions disc (mark watched, download, ...), shared by the phone rail and the wide grid.
    @ViewBuilder private func episodeActionsOverlay(_ v: CoreVideo, isWatched: Bool) -> some View {
        if !selectingEpisodes {
            Menu {
                episodeActions(v, isWatched: isWatched)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .vortxGlassControl(in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 12)
            .padding(.bottom, 10)
            .accessibilityLabel("Actions for \(episodeCoordinate(v))")
        }
    }

    /// Mac / iPad: the season's episodes as a grid of the same cinematic cards the phone rail scrolls through,
    /// so a whole season reads at a glance and the page's own vertical scroll replaces horizontal paging.
    private func episodeGrid(_ episodes: [CoreVideo], watched: Set<String>, viewportWidth: CGFloat,
                             facts: EpisodeCardRenderFacts<CoreVideo>) -> some View {
        let grid = CinemaRailLayout.episodeGrid(viewport: viewportWidth, inset: Theme.Space.md,
                                                spacing: Theme.Space.md)
        let columns = Array(repeating: GridItem(.fixed(grid.cardWidth), spacing: Theme.Space.md, alignment: .top),
                            count: grid.columns)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.lg) {
            ForEach(episodes, id: \.id) { v in
                episodeRow(v, isWatched: watched.contains(v.id), progress: episodeProgress(v),
                           cardWidth: grid.cardWidth, facts: facts)
                    .focused($chartFocus, equals: v.id)
                    .accessibilityFocused($chartAccessibilityFocus, equals: v.id)
                    .overlay { chartHighlight(v.id) }
                    .overlay(alignment: .bottomTrailing) {
                        episodeActionsOverlay(v, isWatched: watched.contains(v.id))
                    }
                    .id(v.id)
            }
        }
        .padding(.vertical, Theme.Space.xs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Episodes")
    }

    #if os(macOS)
    private static let seasonPosterWidth: CGFloat = 96
    #else
    private static let seasonPosterWidth: CGFloat = 88
    #endif

    /// Mac / iPad season selector: each season as its own poster (the series poster stands in where TMDB has
    /// none), the current one ringed in ember and a check on a fully watched season. Right-click / long-press
    /// keeps the watched + download menu the phone's season chips carry.
    private func seasonPosterStrip(_ seasons: [Int], watched: Set<String>) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                ForEach(seasons, id: \.self) { s in
                    Button { season = s } label: {
                        seasonPosterTile(s, selected: season == s, watched: watched)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(seasonLabel(s))
                    .accessibilityAddTraits(season == s ? .isSelected : [])
                    .contextMenu { seasonContextMenu(s) }
                }
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private func seasonPosterTile(_ s: Int, selected: Bool, watched: Set<String>) -> some View {
        let width = Self.seasonPosterWidth
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
        let episodes = episodesInSeason(s)
        let complete = !episodes.isEmpty && episodes.allSatisfy { watched.contains($0.id) }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            iOSEpisodeThumbImage(url: seasonPosters[s], fallbackURLs: [meta?.poster])
                .frame(width: width, height: width * 1.5)
                .overlay(alignment: .bottomLeading) {
                    // The series poster is standing in: name the season on the art so the tiles differ.
                    if seasonPosters[s] == nil {
                        Text(s == 0 ? "SP" : "\(s)")
                            .font(Theme.Typography.sectionTitle.weight(.heavy))
                            .foregroundStyle(.white)
                            .padding(Theme.Space.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                                       startPoint: .top, endPoint: .bottom))
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(selected ? Theme.Palette.accent : Theme.Palette.textPrimary.opacity(0.08),
                                            lineWidth: selected ? 2.5 : 1))
                .overlay(alignment: .topTrailing) {
                    if complete {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Theme.Palette.accent)
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .opacity(selected ? 1 : 0.72)
                .shadow(color: selected ? Theme.Palette.accent.opacity(0.35) : .clear, radius: 12, y: 4)
            Text(seasonLabel(s))
                .font(Theme.Typography.label.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : Theme.Motion.state, value: selected)
    }

    /// Season watched + download menu, on the phone's season chips and the wide season posters alike.
    @ViewBuilder private func seasonContextMenu(_ s: Int) -> some View {
        seasonWatchedMenu(s)
        #if !os(tvOS)
        // #119: download ANY season straight from its selector, without first switching the visible season.
        if downloads.permitsLibrary {
            Divider()
            Button { startBatchDownload(episodesInSeason(s)) } label: {
                Label("Download \(seasonLabel(s))", systemImage: "arrow.down.circle")
            }
        }
        #endif
    }

    private func episodePageButton(forward: Bool, count: Int, pageSize: Int,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(forward ? "Next" : "Previous", systemImage: forward ? "chevron.forward" : "chevron.backward")
                .font(Theme.Typography.label)
                .padding(.horizontal, Theme.Space.sm)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .vortxGlass(in: Capsule())
        .disabled(forward ? episodeRailFirstVisible + pageSize >= count : episodeRailFirstVisible == 0)
        .accessibilityLabel(forward ? "Show next episodes" : "Show previous episodes")
    }

    private func pageEpisodes(forward: Bool, episodes: [CoreVideo], pageSize: Int, proxy: ScrollViewProxy) {
        guard !episodes.isEmpty else { return }
        episodeRailInitialPosition.userInteracted(scope: episodeRailScope, season: season)
        let index = CinemaRailLayout.pageStart(current: episodeRailFirstVisible, direction: forward ? 1 : -1,
                                               visible: pageSize, count: episodes.count)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            proxy.scrollTo(episodes[index].id, anchor: .leading)
        }
    }

    /// Per-season + whole-series Mark Watched / Unwatched, wired to the same CoreBridge methods the
    /// tvOS season-chip context menu uses.
    @ViewBuilder private func seasonWatchedMenu(_ s: Int) -> some View {
        Button { core.markSeasonWatched(s, true, expected: detailTarget) } label: {
            Label("Mark \(seasonLabel(s)) Watched", systemImage: "checkmark.circle")
        }
        Button { core.markSeasonWatched(s, false, expected: detailTarget) } label: {
            Label("Mark \(seasonLabel(s)) Unwatched", systemImage: "arrow.uturn.backward")
        }
        Button { core.markWatched(true, expected: detailTarget) } label: {
            Label("Mark Whole Series Watched", systemImage: "checkmark.circle.fill")
        }
        Button { core.markWatched(false, expected: detailTarget) } label: {
            Label("Mark Whole Series Unwatched", systemImage: "circle")
        }
    }

    /// Tapping an episode now PUSHES its own source-list screen (the full ranked sources + Quality
    /// picker) instead of silently auto-playing the best source, mirroring the tvOS `CoreEpisodeStreams`
    /// flow. The user sees every source for that episode and picks one, which plays via the primed path.
    /// Spoiler-safe veil for one episode on the detail list: mode ON, the episode is NOT watched, and it has
    /// not yet been revealed this session. Read-only against `watchedSet` (never a write), so it honours the
    /// per-profile watch invariant. It gates the reveal-first tap and the withheld synopsis; the thumbnail blur
    /// additionally unions the legacy `SpoilerBlurSetting` (see `episodeThumbnail`).
    private func spoilerVeiled(_ v: CoreVideo, isWatched: Bool) -> Bool {
        spoilerSafe && !isWatched && !revealedEpisodeIds.contains(v.id)
    }

    @ViewBuilder private func episodeRow(_ v: CoreVideo, isWatched: Bool, progress: Double,
                                         cardWidth: CGFloat, facts: EpisodeCardRenderFacts<CoreVideo>) -> some View {
        #if !os(tvOS)
        // #119 multi-select mode: rows toggle membership instead of pushing the source page. An
        // already-downloaded episode is still selectable; the coordinator skips it and the summary says so.
        if selectingEpisodes {
            let isSelected = selectedEpisodeIds.contains(v.id)
            Button {
                if isSelected { selectedEpisodeIds.remove(v.id) } else { selectedEpisodeIds.insert(v.id) }
            } label: {
                ZStack(alignment: .topTrailing) {
                    episodeRowLabel(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Theme.Palette.accent : Theme.Palette.textTertiary)
                        .padding(Theme.Space.sm)
                        .accessibilityHidden(true)
                }
            }
            .vortxCardButton(radius: Theme.Radius.card)
            .accessibilityValue(isSelected ? "Selected" : "")
        } else if spoilerVeiled(v, isWatched: isWatched) {
            // Spoiler-safe: a veiled row REVEALS on tap instead of pushing the source page, so the first tap can
            // never jump straight into a spoilery source list / backdrop. Once revealed it re-renders as the
            // normal navigation row, so a second tap opens the episode as usual.
            Button { revealedEpisodeIds.insert(v.id) } label: {
                episodeRowLabel(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
            }
            .vortxCardButton(radius: Theme.Radius.card)
            .accessibilityValue("Spoiler hidden")
            .accessibilityHint("Reveals this episode's artwork and description")
        } else {
            episodeRowNavigation(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
        }
        #else
        episodeRowNavigation(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
        #endif
    }

    /// The normal (non-selecting) episode row: a NavigationLink pushing the episode's source page.
    @ViewBuilder private func episodeRowNavigation(_ v: CoreVideo, isWatched: Bool, progress: Double,
                                                   cardWidth: CGFloat,
                                                   facts: EpisodeCardRenderFacts<CoreVideo>) -> some View {
        if let m = meta {
            NavigationLink {
                iOSEpisodeStreams(meta: m, video: v, season: v.season ?? season,
                                  detailSeason: detailSeason,
                                  rowReveal: .init(item: m, video: v),
                                  seasonEpisodes: facts.seriesOrder,
                                  initialStartAtSeconds: v.id == validInitialVideoID
                                      ? validInitialResumeSeconds
                                      : nil,
                                  initialResumeFromLink: initialResumeFromLink,
                                  initialTraktSessionID: initialTraktSessionID,
                                  initialContinueWatchingIntent: initialContinueWatchingIntent,
                                  initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                  playbackQueueToken: playbackQueueToken?.routingToken(
                                    contentID: m.id, videoID: v.id, type: "series"))
            } label: {
                episodeRowLabel(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
            }
            .vortxCardButton(radius: Theme.Radius.card)
            .disabled(initialTraktNextEpisodeOffer.map {
                $0.target.videoID != v.id || v.season != $0.target.season || v.episode != $0.target.episode
            } ?? false)
            .accessibilityValue(isWatched ? "Watched" : "")
            .contextMenu {
                episodeActions(v, isWatched: isWatched)
            }
        } else {
            episodeRowLabel(v, isWatched: isWatched, progress: progress, cardWidth: cardWidth, facts: facts)
        }
    }

    private func queueEpisode(_ video: CoreVideo, candidate: PlaybackTitleQueuePolicy.Candidate,
                              placement: PlaybackTitleQueuePolicy.Placement, lifetime: UUID,
                              target: PlaybackTitleQueue.PlaylistImportTarget) {
        guard lifetime == episodeNavigationLifetime, !episodeSectionSuspended, !selectingEpisodes,
              let meta, meta.id == candidate.contentID, meta.type == "series",
              meta.videos?.contains(video) == true, wholeEpisodePage?.index.hidden.contains(video.id) != true else { return }
        cancelPendingQuickWatch()
        let queue = PlaybackTitleQueue.shared
        if !queue.enqueue(candidate, placement: placement, target: target) { moviePlaybackMessage = queue.admissionProblem }
    }

    @ViewBuilder private func episodeActions(_ v: CoreVideo, isWatched: Bool) -> some View {
                if let page = wholeEpisodePage {
                    let lifetime = episodeNavigationLifetime
                    WholeEpisodeActions(page: page, video: v, core: core, active: {
                        guard lifetime == episodeNavigationLifetime, wholeEpisodePage?.series == page.series else { return false }
                        cancelPendingQuickWatch()
                        return true
                    }, failed: { episodeLabelFailed = true })
                }
                if let meta, meta.type == "series", !meta.indicatesLive, meta.showDetailCredits, meta.permitsRelease,
                   let season = v.season, let episode = v.episode, season >= 0, episode > 0,
                   v.permitsDetailPreview, v.permitsRelease,
                   wholeEpisodePage?.index.hidden.contains(v.id) != true,
                   let target = PlaybackTitleQueue.shared.capturePlaylistImportTarget(),
                   let candidate = PlaybackTitleQueuePolicy.Candidate(
                    contentID: meta.id, type: effectiveType, title: meta.name, videoIDHint: v.id,
                    episodeLabel: "S\(season)E\(episode)"
                ) {
                    let lifetime = episodeNavigationLifetime
                    Button("Play next in queue") {
                        queueEpisode(v, candidate: candidate, placement: .next, lifetime: lifetime, target: target)
                    }
                    Button("Add to queue") {
                        queueEpisode(v, candidate: candidate, placement: .last, lifetime: lifetime, target: target)
                    }
                }
                Button(isWatched ? "Mark as Unwatched" : "Mark as Watched") {
                    let target = PlaybackMutationTarget.capture(core: core)
                    let expected = detailTarget
                    let profileID = profiles.activeID
                    let isCurrent = {
                        guard profiles.activeID == profileID, target.stillOwnsCurrentContext(core: core),
                              let current = self.meta else { return false }
                        return current.id == expected.id && current.type == expected.type
                    }
                    manualWatchedAction.start(operation: {
                        guard isCurrent() else { return false }
                        do {
                            try await core.markNativeVideoWatched(v, !isWatched, expected: expected, target: target)
                            return isCurrent()
                        } catch { return false }
                    }, failureMessage: {
                        isCurrent() ? "Couldn't update watched status. Please try again."
                                    : "Profile or title changed. Please try again."
                    })
                }
                .disabled(manualWatchedAction.isRunning)
                if initialTraktNextEpisodeOffer == nil, let meta, meta.type == "series",
                   !selectingEpisodes, !episodeSectionSuspended {
                    let lifetime = episodeNavigationLifetime
                    EpisodeWatchPrefixButton(core: core, title: meta.id, video: v,
                                             review: $episodeWatchReview, action: manualWatchedAction) {
                        guard lifetime == episodeNavigationLifetime, !selectingEpisodes,
                              !episodeSectionSuspended else { return false }
                        episodeRailInitialPosition.userInteracted(scope: episodeRailScope, season: season)
                        return true
                    }
                }
                #if !os(tvOS)
                // #119: one-episode auto-pick download from the list (best source via the same
                // ranked pipeline), without opening the episode's source page.
                if downloadChipState(videoId: v.id) == .none {
                    Button { startBatchDownload([v]) } label: {
                        Label("Download Episode", systemImage: "arrow.down.circle")
                    }
                }
                #endif
    }

    private func episodeRowLabel(_ v: CoreVideo, isWatched: Bool, progress: Double,
                                 cardWidth: CGFloat, facts: EpisodeCardRenderFacts<CoreVideo>) -> some View {
        let hidden = spoilerVeiled(v, isWatched: isWatched)
        let rated = !hidden && episodeRatings.title == metaRequestID && episodeRatings.season == (v.season ?? season)
        let title = hidden ? episodeCoordinate(v) : v.episodeTitle
        let displayed = wholeEpisodePage?.labeledTitle(title, id: v.id) ?? title
        let model = GlassEpisodeCard.Model(
            number: v.episodeNumber,
            title: episodeNumberingPrivate ? displayed : (episodeNumberLabels?.title(displayed, video: v) ?? displayed),
            overview: hidden || detailOptions.hideSynopsis ? nil : v.overview,
            spoilerHint: hidden ? String(localized: "Tap to reveal") : nil,
            runtime: [episodeRuntimeLabel(v), episodeQualityLabel(v)].compactMap { $0 }.joined(separator: " · "),
            aired: EpisodeAirDate.short(v.released),
            isWatched: isWatched,
            isUpNext: facts.isUpNext(v.id),
            progress: progress,
            remaining: episodeRemainingLabel(v, progress: progress),
            scores: rated ? episodeRatings.byEpisode[v.episodeNumber]?.ratings : nil,
            topRated: rated && episodeRatings.top.contains(v.episodeNumber))
        return GlassEpisodeCard(
            model: model,
            width: cardWidth,
            artwork: AnyView(
                episodeThumbnail(v, isWatched: isWatched, progress: progress,
                                 width: cardWidth, height: cardWidth * 9 / 16, cardArt: true)
            ),
            trailingStatus: AnyView(
                Group {
                    #if !os(tvOS)
                    episodeDownloadStateBadge(v)
                    #else
                    EmptyView()
                    #endif
                }
            ),
            reservesActionSpace: !selectingEpisodes
        )
    }

    /// The episode the page's Play target points at (resume or next unwatched): the card's Up next chip.
    /// Read once per episode-list render through `EpisodeCardRenderFacts`, never per card.
    private var upNextEpisodeID: String? {
        guard let videos = meta?.videos, !videos.isEmpty else { return nil }
        return seriesPrimaryEpisode(videos)?.video.id
    }

    /// "21m left" for a started episode, only when its real duration is known.
    private func episodeRemainingLabel(_ v: CoreVideo, progress: Double) -> String? {
        guard progress > 0.01, progress < 0.99, let m = meta else { return nil }
        let duration: Double? = {
            guard let saved = core.detailEpisodePosition(id: m.id, type: m.type), saved.videoId == v.id else { return nil }
            return saved.durationMs
        }()
        guard let duration, duration.isFinite, (60_000...86_400_000).contains(duration) else { return nil }
        let minutes = Int((duration * (1 - progress) / 60_000).rounded())
        return minutes > 0 ? String(localized: "\(minutes)m left") : nil
    }

    private func episodeRuntimeLabel(_ video: CoreVideo) -> String? {
        guard let m = meta else { return nil }
        let duration: Double? = {
            guard let saved = core.detailEpisodePosition(id: m.id, type: m.type), saved.videoId == video.id else { return nil }
            return saved.durationMs
        }()
        if let duration, duration.isFinite, (60_000...86_400_000).contains(duration) {
            return "\(Int((duration / 60_000).rounded())) min"
        }
        // CoreVideo has no per-episode runtime. A title-level estimate must remain explicitly typical.
        guard let runtime = m.runtime?.trimmingCharacters(in: .whitespacesAndNewlines), !runtime.isEmpty else { return nil }
        return "\(String(localized: "Typical")) \(runtime)"
    }

    private func episodeQualityLabel(_ video: CoreVideo) -> String? {
        guard let m = meta else { return nil }
        #if !os(tvOS)
        switch downloadChipState(videoId: video.id) {
        case .unavailable: return nil
        case .done(let quality):
            if let quality, !quality.isEmpty { return "\(String(localized: "Downloaded")) · \(quality)" }
        case .none, .inProgress: break
        }
        #endif
        if let entry = LastStreamStore.entry(for: m.id, profileID: profiles.activeID),
           entry.videoId == video.id, let quality = entry.qualityText, !quality.isEmpty {
            return "\(String(localized: "Last played")) · \(quality)"
        }
        return nil
    }

    private func episodeCoordinate(_ v: CoreVideo) -> String {
        if let season = v.season { return "S\(season) · E\(v.episodeNumber)" }
        return "E\(v.episodeNumber)"
    }

    #if !os(tvOS)
    // MARK: Batch episode downloads (#119)

    /// Trailing per-row offline indicator: a check for a completed download, a spinner while one is
    /// queued / downloading / paused, nothing otherwise. Derived from the same `DownloadStore` records
    /// the hero chip reads, so state is always consistent with DownloadsView.
    @ViewBuilder private func episodeDownloadStateBadge(_ v: CoreVideo) -> some View {
        switch downloadChipState(videoId: v.id) {
        case .done:
            Image(systemName: "arrow.down.circle.fill")
                .font(.callout)
                .foregroundStyle(Theme.Palette.accent)
                .accessibilityLabel("Downloaded")
        case .inProgress:
            ProgressView().controlSize(.small)
                .accessibilityLabel("Downloading")
        case .none, .unavailable:
            EmptyView()
        }
    }

    /// The Episodes-header Download menu: whole current season in one tap, or the multi-select mode for
    /// a range / arbitrary picks. Shows a stop action while a batch is walking this series.
    @ViewBuilder private func episodeDownloadMenu(_ videos: [CoreVideo]) -> some View {
        Menu {
            Button { startBatchDownload(episodes(videos)) } label: {
                Label("Download \(seasonLabel(season))", systemImage: "arrow.down.circle")
            }
            Button { selectingEpisodes = true; selectedEpisodeIds = [] } label: {
                Label("Select Episodes", systemImage: "checklist")
            }
            if batch.runningSeriesIds.contains(id) {
                Divider()
                Button(role: .destructive) { batch.cancel() } label: {
                    Label("Stop Batch Download", systemImage: "xmark.circle")
                }
            }
        } label: {
            Label("Download", systemImage: "arrow.down.circle")
        }
        #if os(iOS)
        .menuStyle(.button)
        .buttonStyle(ChipButtonStyle(menu: true))
        #else
        .buttonStyle(ChipButtonStyle())
        #endif
    }

    /// Inline batch feedback for THIS series only. When this series' episode is the one resolving
    /// right now, the live "S1E5 · 3 of 8" line (per-series counters); when this series is queued
    /// behind another show's batch, a generic waiting line with ITS OWN count, never the other show's
    /// episode label; then the end-of-batch summary (queued / already downloaded / skipped) until
    /// dismissed.
    @ViewBuilder private var batchStatusLine: some View {
        if batch.runningSeriesIds.contains(id) {
            HStack(spacing: Theme.Space.sm) {
                ProgressView().controlSize(.small)
                if batch.currentSeriesId == id, let status = batch.statusText {
                    Text("Finding sources · \(status)")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Text("Batch downloading · \(batch.remainingBySeries[id] ?? 0) waiting")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer(minLength: 0)
                Button("Stop") { batch.cancel() }
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
                    .buttonStyle(.plain)
            }
        } else if let s = batch.summary, s.seriesIds.contains(id) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Image(systemName: "arrow.down.circle")
                    .font(.callout)
                    .foregroundStyle(Theme.Palette.accent)
                    .accessibilityHidden(true)
                Text(s.text)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { batch.dismissSummary() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
    }

    /// How many distinct seasons the current selection spans (0 when nothing is selected). Selection
    /// deliberately survives a season switch, so the Download label + count indicator must say when a
    /// pick reaches beyond the visible season instead of silently including invisible episodes.
    private func selectedSeasonSpan(_ videos: [CoreVideo]) -> Int {
        Set(videos.filter { selectedEpisodeIds.contains($0.id) }.map { $0.season ?? 1 }).count
    }

    /// "N selected" (plus the season span when it crosses seasons), shown beside the season chips
    /// while selecting so the running pick stays visible even after switching seasons.
    private func selectionCountLabel(_ videos: [CoreVideo]) -> String {
        let count = selectedEpisodeIds.count
        let span = selectedSeasonSpan(videos)
        guard span > 1 else { return String(localized: "\(count) selected") }
        return String(localized: "\(count) selected · \(span) seasons")
    }

    /// The multi-select action bar: Select Season adds the visible season's episodes to the pick,
    /// Download hands the selection (in airing order, across seasons) to the coordinator, Cancel exits.
    /// The Download label calls out a cross-season pick ("Download 7 · 2 seasons") so episodes selected
    /// on a season no longer on screen are never queued silently.
    @ViewBuilder private func episodeSelectionBar(_ videos: [CoreVideo]) -> some View {
        let span = selectedSeasonSpan(videos)
        FlowLayout(spacing: Theme.Space.sm) {
            Button { selectedEpisodeIds.formUnion(episodes(videos).map(\.id)) } label: {
                Label("Select \(seasonLabel(season))", systemImage: "checklist")
            }
            .buttonStyle(ChipButtonStyle())
            Button {
                let chosen = sortedEpisodes(videos).filter { selectedEpisodeIds.contains($0.id) }
                startBatchDownload(chosen)
                selectingEpisodes = false
                selectedEpisodeIds = []
            } label: {
                Label(span > 1 ? "Download \(selectedEpisodeIds.count) · \(span) seasons"
                               : "Download \(selectedEpisodeIds.count)",
                      systemImage: "arrow.down.circle")
            }
            .buttonStyle(ChipButtonStyle(selected: true))
            .disabled(selectedEpisodeIds.isEmpty)
            Button { selectingEpisodes = false; selectedEpisodeIds = [] } label: {
                Text("Cancel")
            }
            .buttonStyle(ChipButtonStyle())
        }
    }

    /// Hand an ordered episode list to the batch coordinator with the SAME ranking context a manual
    /// best-download captures right now (quality continuity, source pin, confirmed debrid cache, and
    /// the show's imdb id so the coordinator can refresh the TorBox-search / Singularity contributors
    /// exactly as the episode page would), so every episode's auto-pick matches a by-hand best-download.
    private func startBatchDownload(_ vids: [CoreVideo]) {
        guard downloads.permitsLibrary, let m = meta, !vids.isEmpty else { return }
        BatchDownloadCoordinator.shared.enqueue(
            seriesId: m.id, seriesName: m.name,
            // ROLES, not `ratingsImdbID`. That value is the show's tt-only ratings id: it is nil for a
            // TMDB/Kitsu-keyed show, and it is a default, not the selected episode. The coordinator applies
            // each episode's own current-video role as it walks.
            identityRoles: SourceIndexIdentity.Roles(
                catalogID: m.id,
                defaultVideoID: m.behaviorHints?.defaultVideoId,
                currentVideoID: nil,
                kind: .series
            ),
            fallbackPoster: m.poster,
            episodes: vids, continuity: rememberedQuality, pin: sourcePin,
            providers: debridCache.providerSnapshot)
    }
    #endif

    @ViewBuilder private func episodeThumbnail(_ v: CoreVideo, isWatched: Bool, progress: Double,
                                 width: CGFloat = 132, height: CGFloat = 74, cardArt: Bool = false) -> some View {
        // Effective spoiler-blur: the user's explicit setting wins; else the RemoteConfig fleet default
        // (`features.spoilerBlur`); else baked true. `let _ = spoilerBlur` keeps the view observing the
        // @AppStorage so a Settings toggle triggers a redraw.
        let _ = spoilerBlur
        // Hide future-episode imagery until you have watched OR revealed it. The blur fires under the new
        // spoiler-safe mode OR the legacy thumbnail-blur setting; either way a per-episode reveal (a tap on the
        // row, tracked in revealedEpisodeIds) clears it, so revealing an episode always shows its art.
        let revealed = revealedEpisodeIds.contains(v.id)
        let blurArt = !isWatched && !revealed && (spoilerSafe || SpoilerBlurSetting.isEnabled)
        // Was a bare `AsyncImage`, which decodes the add-on's FULL-SIZE still (commonly 780x439, ~1.4 MB
        // uncompressed) on the main thread and keeps it at full resolution behind a 132x74 frame. Shared
        // through PosterImageLoader instead: bounded concurrency, its own big URLCache, and an off-main
        // ImageIO downsample straight to the on-screen size (tvOS twin: EpisodeThumbImage in DetailView).
        if cardArt {
            // The glass episode card draws its own chips, progress and clip: just the art, spoiler-blurred.
            iOSEpisodeThumbImage(url: blurArt ? nil : v.thumbnail, fallbackURLs: blurArt ? [] : [meta?.background, meta?.poster])
                .frame(width: width, height: height)
                .blur(radius: blurArt ? 14 : 0)
                .overlay {
                    if blurArt {
                        Image(systemName: "eye.slash.fill").font(.title3)
                            .foregroundStyle(.white.opacity(0.85)).shadow(radius: 2).accessibilityHidden(true)
                    }
                }
        } else {
        iOSEpisodeThumbImage(url: blurArt ? nil : v.thumbnail, fallbackURLs: blurArt ? [] : [meta?.background, meta?.poster])
        .frame(width: width, height: height)
        .blur(radius: blurArt ? 14 : 0)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .overlay {
            if blurArt {
                Image(systemName: "eye.slash.fill").font(.footnote)
                    .foregroundStyle(.white.opacity(0.85)).shadow(radius: 2).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isWatched {
                Image(systemName: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(Theme.Palette.accent).padding(5).shadow(radius: 3)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if !isWatched, progress > 0.01 {
                iOSProgressStripe(value: progress).padding(4)
            }
        }
        }
    }

    private func episodes(_ videos: [CoreVideo]) -> [CoreVideo] {
        videos.filter { ($0.season ?? 1) == season }
            .sorted { $0.episodeNumber < $1.episodeNumber }
    }

    /// Ordered episodes of a SPECIFIC season (not the selected-season `episodes(_:)`), for the hero's
    /// primary play whose resume episode may live in a different season than the one on screen.
    private func episodesInSeason(_ s: Int) -> [CoreVideo] {
        (meta?.videos ?? []).filter { ($0.season ?? 1) == s }
            .sorted { $0.episodeNumber < $1.episodeNumber }
    }

    private func seasonLabel(_ s: Int) -> String { s == 0 ? "Specials" : "Season \(s)" }

    // MARK: Part of the Collection (franchise)

    /// The "Part of the … Collection" rail: every entry in this movie's TMDB collection in release order,
    /// each tappable to open its detail. Reuses the exact More-Like-This idiom (shared catalog card +
    /// NavigationLink to iOSDetailView), so it honors the same poster orientation / hide-labels settings.
    /// Rendered only when the collection has more than one entry (a one-item "collection" is not a franchise).
    @ViewBuilder private var collectionSection: some View {
        if liveChannelPage == nil, type == "movie", effectiveType == "movie",
           let viewer = profiles.activeID, PlayerBrowseMenu.viewerReady,
           let match = FilmWatchOrders.bundled?.match(type: effectiveType, ids: [id, metaRequestID, ratingsImdbID].compactMap { $0 }) {
            FilmOrderRail(match: match, viewer: viewer)
        } else if let collection, collection.parts.count > 1 {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                iOSRailHeader(eyebrow: "Collection", title: TMDBClient.collectionRowTitle(collection.name))
                    .padding(.horizontal, Theme.Space.md)
                if let plan = tripCollection, plan.viewer.isCurrent, !plan.films.isEmpty {
                    DownloadTripLink(list: .collection(plan.films))
                        .padding(.horizontal, Theme.Space.md)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.sm) {
                        ForEach(collection.parts) { item in
                            NavigationLink {
                                iOSDetailView(id: item.id, type: item.type, title: item.name)
                            } label: {
                                PosterCardiOS(id: item.id, type: item.type, name: item.name,
                                              poster: item.poster, progress: 0)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                }
            }
        }
    }

    // MARK: Relations (explicit prequel/sequel/related from the meta add-on)

    /// The ids that all mean "this very page", so the relations parser can never list the current
    /// title as its own prequel/sequel: the request/catalog id, the resolved tt id, and the meta's
    /// defaultVideoId (the tt id behind a tmdb:/kitsu: catalog entry).
    private var selfRelationIDs: Set<String> {
        var ids: Set<String> = [metaRequestID, id]
        if let imdb = ratingsImdbID { ids.insert(imdb) }
        if let dv = meta?.behaviorHints?.defaultVideoId { ids.insert(dv) }
        return ids
    }

    /// The EXPLICIT relation entries (prequel/sequel/related) the meta add-on attached, parsed
    /// straight off the FENCED meta — no fetch, no stored state — so a title change can never show
    /// a previous title's rail: the fence yields nil for the new page until its own meta lands.
    /// A meta without relation fields yields [] and no rail is rendered (never faked). Series and
    /// anime run through the same path (anime ids keep their real kitsu:/anilist:/mal: identity).
    private var mediaRelations: [MediaRelations.Entry] {
        guard let m = meta, !LiveTypes.contains(type) else { return [] }
        return MediaRelations.entries(from: m.links, selfIDs: selfRelationIDs)
    }

    /// The relations rail: each entry a tappable card opening the normal detail page
    /// (NavigationLink -> iOSDetailView, the SAME lifecycle as More Like This / the collection
    /// rail), with its declared kind as a small caption. Header says "Prequels & Sequels" only
    /// when a prequel/sequel is actually declared; otherwise "Related Titles".
    @ViewBuilder private var relationsSection: some View {
        let items = mediaRelations
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                iOSRailHeader(eyebrow: "Relations",
                              title: items.contains { $0.kind != .related } ? "Prequels & Sequels" : "Related Titles")
                    .padding(.horizontal, Theme.Space.md)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Space.sm) {
                        ForEach(items, id: \.identity) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.kind.label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                NavigationLink {
                                    iOSDetailView(id: item.id, type: item.type, title: item.name)
                                } label: {
                                    PosterCardiOS(id: item.id, type: item.type, name: item.name,
                                                  poster: item.poster, progress: 0)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                }
            }
        }
    }

    /// The movie "previous / next in the collection" rail, derived from the SAME TMDB collection
    /// fetch as `collectionSection`. RELEASE ORDER ONLY — labeled that way on the card captions,
    /// because TMDB collection parts carry release dates, not narrative positions; no story order
    /// is invented. Movies only (the fetch is already skipped for series); hidden when the movie
    /// is alone at an edge of its collection or not found in it.
    @ViewBuilder private var collectionChronologySection: some View {
        if let neighbors = collectionNeighbors,
           neighbors.previous != nil || neighbors.next != nil {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                iOSRailHeader(eyebrow: "Collection", title: "Previous & Next (Release Order)")
                    .padding(.horizontal, Theme.Space.md)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Space.sm) {
                        if let previous = neighbors.previous {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Previous (earlier release)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                NavigationLink {
                                    iOSDetailView(id: previous.id, type: previous.type, title: previous.name)
                                } label: {
                                    PosterCardiOS(id: previous.id, type: previous.type, name: previous.name,
                                                  poster: previous.poster, progress: 0)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if let next = neighbors.next {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Next (later release)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                NavigationLink {
                                    iOSDetailView(id: next.id, type: next.type, title: next.name)
                                } label: {
                                    PosterCardiOS(id: next.id, type: next.type, name: next.name,
                                                  poster: next.poster, progress: 0)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                }
            }
        }
    }

    // MARK: Trailers & Extras

    /// Every video TMDB lists for the title, each playing in VortX's own player like the Trailer button.
    private var extrasSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let extras, extras.key == videoKey, !extras.videos.isEmpty {
                let titleVideos = extras.videos
                iOSRailHeader(eyebrow: "\(titleVideos.count) video\(titleVideos.count == 1 ? "" : "s")",
                              title: "Trailers & Extras")
                    .padding(.horizontal, Theme.Space.md)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.md) {
                        ForEach(titleVideos) { video in
                            Button { if extras.key == videoKey { playExtra(video) } } label: {
                                TitleExtraCard(video: video, width: extraCardWidth,
                                               artwork: AnyView(iOSEpisodeThumbImage(url: video.thumbnail?.absoluteString)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                }
            }
        }
        .task(id: videoKey) {
            extras = nil
            guard let key = videoKey else { return }
            let videos = await TMDBClient.titleVideos(metaID: key.id, type: key.type)
            guard !Task.isCancelled, key == videoKey else { return }
            extras = (key, videos)
        }
    }

    private var extraCardWidth: CGFloat {
        #if os(macOS)
        return 340
        #else
        return wideDetailLayout ? 320 : 290
        #endif
    }

    private func playExtra(_ video: TMDBClient.TitleVideo) {
        guard presentation == nil, !LiveTypes.contains(type), !LiveTypes.contains(effectiveType) else { return }
        cancelPendingQuickWatch()
        // The extras task is keyed to the requested title, independent of add-on metadata.
        let label = "\(meta?.name ?? title) · \(video.name)"
        let expectedID = metaRequestID, expectedType = effectiveType
        let stationRevision = LiveStationPrivacy.shared.revision
        let playerRevision = FullscreenPlaybackGate.shared.presentationRevision
        let generation = quickWatchRouteGeneration
        let owner = PlaybackMutationTarget.capture(core: core)
        func isCurrent() -> Bool {
            playerRevision == FullscreenPlaybackGate.shared.presentationRevision
                && !Task.isCancelled && stationRevision == LiveStationPrivacy.shared.revision
                && generation == quickWatchRouteGeneration && presentation == nil
                && owner.stillOwnsCurrentContext(core: core) && TrailerLaunch.canPresent
                && expectedID == metaRequestID && expectedType == effectiveType
                && meta.map(LiveStationPrivacy.permitsTrailer) != false
        }
        manualTrailerTask = Task { @MainActor in
            defer { if !Task.isCancelled { manualTrailerTask = nil } }
            let launch = await Self.resolveManualTrailer(title: label, videoID: video.key, current: isCurrent)
            guard isCurrent() else { return }
            if let launch { presentTrailer(launch) } else { showTrailerNotice() }
        }
    }

    // MARK: More Like This

    @ViewBuilder private var moreLikeThisSection: some View {
        let visible = similarViewer == feedback.viewer && similarTitle == metaRequestID ? feedback.visible(similarItems) : []
        if !visible.isEmpty, let actions = RecommendationActions(similarViewer, notice: $recommendationNotice) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                iOSRailHeader(eyebrow: type == "series" ? "Similar Series" : "Similar Movies",
                              title: "More Like This")
                    .padding(.horizontal, Theme.Space.md)
                DetailRelatedPages(items: visible) { page in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: Theme.Space.sm) {
                            ForEach(page, id: \.recommendationIdentity) { item in
                                NavigationLink {
                                    iOSDetailView(id: item.id, type: item.type, title: item.name)
                                } label: {
                                    // Reuse the shared catalog card so the related rail honors the same poster
                                    // orientation (landscape/portrait) and hide-labels settings as every other
                                    // rail, instead of a hardcoded portrait tile (Bug: related rail stayed portrait).
                                    PosterCardiOS(id: item.id, type: item.type, name: item.name,
                                                  poster: item.poster, progress: 0, onNotInterested: { actions.hide(item) })
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, Theme.Space.md)
                    }
                }
                .id(metaRequestID)
            }
        }
    }

    private func loadSimilar(_ meta: CoreMetaItem) {
        guard let viewer = feedback.viewer else { return }
        guard !LiveTypes.contains(type), !meta.genres.isEmpty else { return }
        let postPlay = PostPlayCatalog.capture(id: meta.id, type: meta.type)
        let requestedTitle = metaRequestID
        Task {
            let items = await AddonClient.similar(type: type, excludingId: id, genres: meta.genres, title: meta.name)
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID else { return }
            var merged = items
            // Prepend TMDB recommendations (deduped) for richer "more like this". No key gate: the
            // recommendations call routes through the keyless catalogs edge when the user has no key.
            if let imdb = ratingsImdbID {
                let existing = Set(items.map(\.id))
                let recs = await AddonClient.tmdbSimilar(type: type, imdbID: imdb)
                    .filter { $0.id != id && $0.id != imdb && !existing.contains($0.id) }
                merged = recs + items
            }
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID else { return }
            similarTitle = requestedTitle
            similarViewer = viewer
            similarItems = merged
            postPlay?.setRelated(merged)
        }
    }

    /// More-Like-This when Cinemeta meta is (still) nil: a hub-seeded tt not yet in Cinemeta has no
    /// genres for the add-on path, but TMDB recommendations resolve from the tt id alone (keyless edge),
    /// so the rail still populates (#29). The full `loadSimilar` overwrites this once meta arrives.
    private func loadSimilarFallback() {
        guard let viewer = feedback.viewer else { return }
        guard (similarItems.isEmpty || similarViewer != viewer || similarTitle != metaRequestID), meta == nil,
              let imdb = ratingsImdbID, !LiveTypes.contains(type) else { return }
        let postPlay = PostPlayCatalog.capture(id: metaRequestID, type: effectiveType)
        let requestedTitle = metaRequestID
        Task {
            let recs = await AddonClient.tmdbSimilar(type: type, imdbID: imdb)
                .filter { $0.id != id && $0.id != imdb }
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID, similarItems.isEmpty || similarViewer != viewer || similarTitle != metaRequestID else { return }
            similarTitle = requestedTitle
            similarViewer = viewer
            similarItems = recs
            postPlay?.setRelated(recs)
        }
    }

    @ViewBuilder private var whereToWatchSection: some View {
        if let avail = watchAvail, !avail.providers.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                // S9: standardized header component (title-only; no natural kicker here).
                iOSRailHeader(title: "Where to Watch")
                    .padding(.horizontal, Theme.Space.md)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.md) {
                        ForEach(avail.providers) { provider in
                            VStack(spacing: 6) {
                                // TMDB watch-provider marks are dark / brand-hued app icons that read as
                                // "very dark" drawn straight on the app's dark chrome (#95). Sit each mark on
                                // the shared warm near-white plate (the same treatment the Streaming Services
                                // tiles and RemoteLogo use) with a small inset, so a dark logo stays legible
                                // and whole instead of blending into the background.
                                AsyncImage(url: URL(string: provider.logoURL ?? "")) { img in
                                    img.resizable().scaledToFit().padding(48 * BundledLogo.plateInsetFraction)
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.Palette.surface1)
                                }
                                .frame(width: 48, height: 48)
                                .background(BundledLogo.plateFill)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                Text(verbatim: provider.name.addonDisplayText)
                                    .font(Theme.Typography.label)
                                    .foregroundStyle(Theme.Palette.textTertiary)
                                    .lineLimit(1).frame(width: 64)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                }
            }
        }
    }

    /// Legal streaming availability for the title in the viewer's region (TMDB watch/providers). Only
    /// runs with a TMDB key + an IMDb id; a nil result simply hides the section.
    private func loadWatchProviders() {
        guard !LiveTypes.contains(type), let imdb = ratingsImdbID else { return }
        Task {
            let avail = await TMDBClient.watchProviders(imdbID: imdb, type: effectiveType)
            await MainActor.run { watchAvail = avail }
        }
    }

    // MARK: Shared

    /// Prime a picked stream for playback BEFORE the player launches, exactly what the tvOS `play()`
    /// does. Wires the engine Player (so progress records against the right library item) and, for
    /// torrents, asks the embedded server to start fetching peers. Without this, iOS/Mac launched the
    /// player against a torrent the server had never been told to create, so the stream never played.
    private func primePlayback(_ stream: CoreStream, origin: SourceOrigin? = nil) {
        if origin != nil || stream.mediaServerPlaybackURL != nil {
            // A synthetic server row must never fall back to an unrelated ready add-on.
            guard let current = SourceOrigin.current(for: stream, clicked: origin, groups: sourceList.groups) else { return }
            core.loadEnginePlayer(for: stream, sourceGroupID: current.id)
        } else {
            core.loadEnginePlayer(for: stream)
        }
        // Cancel any prior torrent prime before storing the new one, so a re-pick can't leave a stale
        // backoff loop running; the stored Task is also cancelled on view disappear.
        torrentPrime?.cancel()
        torrentPrime = prepareTorrentStream(stream)
    }

    /// Engine-history profiles resume from the engine; everyone else from the account/overlay.
    private func resume(_ pm: PlaybackMeta) async -> Double {
        if let engine = core.engineResumeSeconds(for: pm) { return engine }
        return await account.resumeOffset(for: pm)
    }

    // metaDetails is a single shared @Published on the CoreBridge singleton. Guard on the id so a
    // previous page's still-resident meta (A -> back -> B) can't render A's hero/title under B.
    private var meta: CoreMetaItem? {
        guard core.metaDetails?.selected?.liveProvider == liveChannelPage?.provider else { return nil }
        return ResidentMeta.fenced(core.metaDetails?.meta, pageID: metaRequestID) { $0.id }
    }
}

/// The visual, data-only body of a Cinema episode card. Navigation, spoiler reveal, download work,
/// and thumbnail loading remain with `iOSDetailView`; keeping this body independent lets the debug
/// smoke surface render the exact production geometry using an inert local artwork view.
struct CinemaEpisodeRailCard: View {
    let video: CoreVideo
    let isWatched: Bool
    let progress: Double
    let cardWidth: CGFloat
    var spoilerHidden = false
    var runtimeLabel: String? = nil
    var qualityLabel: String? = nil
    let artwork: AnyView
    let trailingStatus: AnyView
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var accessibilityContrast

    private var coordinate: String {
        if let season = video.season { return "S\(season) · E\(video.episodeNumber)" }
        return "E\(video.episodeNumber)"
    }

    private var status: String {
        if isWatched { return "Watched" }
        if progress > 0.01 { return "Resume · \(Int((progress * 100).rounded()))%" }
        return "Unwatched"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            artwork.opacity(isWatched ? 0.58 : 1)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.xs) {
                    Text(coordinate).font(Theme.Typography.eyebrow).tracking(1.2)
                        .foregroundStyle(Theme.Palette.accentBright)
                    Spacer(minLength: 0)
                    Text(status).font(Theme.Typography.eyebrow)
                        .foregroundStyle(isWatched ? Color.white.opacity(0.86) : Theme.Palette.accentBright)
                        .lineLimit(1)
                    trailingStatus
                }
                Text(verbatim: video.episodeTitle.addonDisplayText).font(Theme.Typography.cardTitle)
                    .foregroundStyle(isWatched ? Color.white.opacity(0.86) : Theme.Palette.textPrimary)
                    .lineLimit(2)
                if let aired = video.released, aired.count >= 10 {
                    Text(String(aired.prefix(10))).font(Theme.Typography.label)
                        .foregroundStyle(Color.white.opacity(0.86))
                }
                if let runtimeLabel {
                    Label(runtimeLabel, systemImage: "clock")
                        .font(Theme.Typography.label).foregroundStyle(Color.white.opacity(0.92))
                }
                if let qualityLabel {
                    Text(qualityLabel).font(Theme.Typography.label)
                        .foregroundStyle(Color.white.opacity(0.86)).lineLimit(2)
                }
                if spoilerHidden {
                    Label("Tap to reveal", systemImage: "eye.slash").font(Theme.Typography.label)
                        .foregroundStyle(Color.white.opacity(0.86)).accessibilityLabel("Description hidden")
                } else if let overview = video.overview, !overview.isEmpty {
                    Text(verbatim: overview.addonDisplayParagraph).font(Theme.Typography.body).foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
                Text(progress > 0.01 ? "Resume episode" : "Open sources")
                    .font(Theme.Typography.label).foregroundStyle(Color.white.opacity(0.86)).lineLimit(1)
            }
        }
        .padding(Theme.Space.md)
        .frame(width: cardWidth, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Color.black.opacity(VortXGlass.episodeShade)).allowsHitTesting(false)
        }
        .vortxGlassTintedSurface(
            in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
            fillAlpha: VortXGlass.sourceTint,
            tint: Theme.Palette.accent,
            tintAlpha: VortXInlineGlassPolicy.tintAlpha(
                reduceTransparency: reduceTransparency, highContrast: accessibilityContrast == .increased),
            shadow: .card,
            contained: true,
            forceOpaque: reduceTransparency || accessibilityContrast == .increased)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(coordinate): \(video.episodeTitle.addonDisplayText)")
        .accessibilityValue([status, runtimeLabel, qualityLabel].compactMap { $0 }.joined(separator: ", "))
    }
}

// MARK: - Per-episode source list (mirrors tvOS CoreEpisodeStreams)

/// The screen pushed when a series episode is tapped, the touch/Mac twin of the tvOS
/// `CoreEpisodeStreams`. It shows the episode's own backdrop, title, and overview, then the FULL
/// ranked source list (with the Quality picker) via the shared `iOSSourceList`, fed with that
/// episode's streamId. Picking a source primes playback (engine Player + torrent /create) and
/// presents the native player, exactly like the movie path. This replaces the old behaviour where
/// tapping an episode silently auto-played the best source and showed no sources / no quality picker.
struct iOSEpisodeStreams: View {
    @Environment(\.seriesMixStart) private var seriesMixStart
    @Environment(\.cinemaCompactBottomInset) private var compactBottomInset
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let meta: CoreMetaItem
    let video: CoreVideo
    let season: Int
    var detailSeason: DetailSeasonSelection? = nil
    var rowReveal: DetailEpisodeReveal? = nil
    @State private var detailReveal: DetailEpisodeReveal?
    @ObservedObject private var detailFeedback = RecommendationFeedback.shared
    let seasonEpisodes: [CoreVideo]   // ALL episodes across seasons, ordered (season, episode), for in-player Next/Prev/list + auto-advance ACROSS the season boundary (so the last episode of a season rolls into the next season's first)
    var initialStartAtSeconds: Double? = nil
    var initialResumeFromLink = false
    var initialTraktSessionID: TraktSessionID? = nil
    var initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil
    var initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil
    /// Set only by the Cinema quick-view route. It reuses this page's settled ranked Watch command; the
    /// ordinary episode-detail route remains source-list-first unless Smart Source Selection is enabled.
    var autoPlayOnAppear: Bool = false
    var randomPickPlayIntent: RandomPickPlayIntent? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var suppressPreferenceAutoPlay: Bool = false
    var keepsDownloadEpisode = false
    @Environment(\.watchPartyPage) private var watchPartyPage
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var profiles: ProfileStore   // engine-vs-overlay resume source for the binge re-anchor

    // Binge-advance re-anchor (binge-desync fix #4, the iOS twin of tvOS CoreEpisodeStreams.currentVideo):
    // this page stays mounted UNDER the full-screen player cover, so after continuous play advanced past
    // the launch episode it still showed - and its Watch button would REPLAY - the episode it was pushed
    // for (the stale Back target). `currentVideo` re-points to the engine's resume episode when the cover
    // dismisses AND on app foreground; every identity-bearing read below goes through `shownVideo` so the
    // hero, the source list scope, and the PlaybackMeta handed to the player all follow the CURRENT
    // episode. nil until a real move happens, so the pushed `video` drives the page exactly as before.
    @State private var currentVideo: CoreVideo? = nil
    @State private var episodeTargetGeneration = 0
    private var shownVideo: CoreVideo { currentVideo ?? video }
    private var episodeHidden: Bool {
        DetailEpisodeReveal.hidden(item: meta, video: shownVideo, row: rowReveal, revealed: detailReveal)
    }
    private var shownTitle: String {
        episodeHidden ? "S\(shownSeason) · E\(shownVideo.episodeNumber)" : shownVideo.episodeTitle
    }
    private var episodeInformation: some View {
        DetailEpisodeInformation(item: meta, video: shownVideo, source: detailSeason, hidden: episodeHidden) {
            detailReveal = .init(item: meta, video: shownVideo)
        }
        .environment(\.detailInteraction, {
            guard presentation == nil else { return }
            didAutoPick = true
            cancelPendingAutoPick()
            WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
        })
    }
    /// The season the page shows: follows `shownVideo` so a cross-season binge advance re-labels correctly.
    private var shownSeason: Int { shownVideo.season ?? season }

    /// The episode's full-screen cover content: a resolved content stream (`player`) or a #95 trailer row
    /// (`trailer`, isTrailer:true / no meta). Driven from ONE `@State` so only one cover is ever attached
    /// (see the note on `presentation`); reuses the movie view's `PlayerLaunch` / `TrailerLaunch` payloads.
    enum Presentation: Identifiable {
        case player(iOSDetailView.PlayerLaunch)
        case privatePlayback(PrivatePlaybackSession)
        case trailer(iOSDetailView.TrailerLaunch)
        var requiresVacancy: Bool { if case .trailer = self { true } else { false } }
        var id: String {
            switch self {
            case .privatePlayback(let session): "private-\(session.id)"
            case .player(let l): "player-\(l.id)"
            case .trailer(let t): "trailer-\(t.id)"
            }
        }
    }

    // A SINGLE presentation slot drives the episode's full-screen cover (player OR trailer), mirroring
    // iOSDetailView.presentation: on macOS `platformFullScreenPlayerCover(item:)` becomes `.sheet(item:)`,
    // and two sheets attached to the same view shadow each other, so a #95 trailer cover added ALONGSIDE the
    // player cover could stop Watch from presenting. One enum-typed slot guarantees exactly one cover.
    @State private var presentation: Presentation?
    @ObservedObject private var episodeDownloads = DownloadStore.shared
    @State private var downloadLaunchID: UUID?
    @State private var playbackReturnReceipt = EpisodeReturnReceiptState<UUID, PlaybackMeta>()
    @State private var handingOffToSources = false
    @State private var returningFromPrivatePlayback = false
    @Environment(\.manualEpisodeSourceID) private var manualEpisodeSourceID
    @State private var requestedManualSources = false
    @State private var playbackReturnTarget: PlaybackNavigationOwner?
    @State private var preparation = PlaybackPreparationState()
    private var preparing: Bool { preparation.isActive }
    @State private var episodePlaybackMessage: String?
    @State private var manualTrailerTask: Task<Void, Never>?
    @State private var retryServerSelection: UUID?
    /// The TorBox waits this page began for tapped NZB rows; leaving the page stops them and keeps the jobs.
    @State private var torBoxWaits = TorBoxUsenetWaitPage()
    @State private var launchEnginePreference: PlayerEngineRouter.Override? = nil
    @State private var initialStartGate = OneShotResumeAdmissionGate<TraktSessionID>()
    /// Smart Source Selection (Lane A) auto-pick: when `SourcePreferences.autoPickBest` is on, this page
    /// resolves + plays the best source on appear instead of making the viewer pick from the list. Guarded so
    /// it fires exactly once per appearance; backing out of the player reveals the full list (the escape hatch).
    @State private var didAutoPick = false
    /// Owns both the explicit Cinema Quick Watch task and the opt-in Smart Source Selection task. Both use
    /// the same exact title/profile/episode admission fence and are cancelled before an unresolved task can
    /// present a player for a departed route.
    @State private var autoPickTask: Task<Void, Never>?
    @State private var randomPickSourceReceipt: SourceListModel.PlaybackReceipt?
    @State private var quickWatchRouteGeneration = 0
    /// Owns this episode's source-list assembly + ranking OFF the SwiftUI render path (see
    /// `SourceListModel`): the body reads only the published output, scoped to this episode's stream
    /// id, so CoreBridge bumps while the list is open no longer rebuild it per body eval.
    @StateObject private var sourceList = SourceListModel()
    /// The account owner of the device when this episode's sources were requested. A download from the list
    /// belongs to it and starts nothing once another owner took the device.
    @State private var sourcesOwner = NativeDownloadOwner()
    @State private var lastBinge: String?   // release-group of the last pick; biases the next episode's source (#3 sticky autoplay)
    @State private var torrentPrime: Task<Void, Never>?  // outstanding torrent /create retry loop, cancelled on disappear / new pick
    @State private var sourceRefreshDebounce: Task<Void, Never>? = nil
    private static let sourceRefreshDebounceMs = 400     // trailing settle for this episode's add-on load storm
    @ObservedObject private var pinStore = SourcePinStore.shared   // pinned source for this show (#15)
    @ObservedObject private var debridKeys = DebridKeys.shared
    // Debrid cache awareness for THIS episode's source list. Empty (no badges, ranking unchanged) with no key.
    @StateObject private var debridCache = DebridCacheAwareness()
    // TorBox search-as-a-source for this episode: extra usenet + torrent sources for the SHOW (gated on a
    // TorBox key). Empty (list unchanged) with no key.
    @StateObject private var torboxSearch = TorBoxSearchSource()
    // Community source index ("Singularity") for this episode: SERVE (merges corroborated pooled sources
    // when the toggle is on + signed in) + HOARD (fire-and-forget descriptor contribution). Fully gated +
    // fail-soft inside `SourceIndexClient`; keyed on the episode content id (show:S:E).
    @StateObject private var sourceIndex = SourceIndexServeSource()
    // Media servers (Plex/Jellyfin/Emby) for THIS episode: direct-play hits resolved by SxEy. Dormant with no server.
    @StateObject private var mediaServers = MediaServerSource()
    /// A distinct provider-owner scope for this detail player. Its state never leaks into the visible
    /// source list or a later CW launch.
    @StateObject private var nextEpisodePreparer = iOSNextEpisodePreparer()

    /// A series pin is keyed by the show id, so every episode shares the pinned provider/quality.
    private var pinContext: SourcePinContext { SourcePinContext(metaId: meta.id, isSeries: true) }
    private var sourcePin: ResolvedPin? { pinStore.effectivePin(pinContext) }

    /// The show's identity ROLES, stated for the ONE shared resolver (tvOS twin: DetailView.swift
    /// `CoreStreamList.identityRoles`). Naming the roles is what stops an episode-scoped `defaultVideoId`
    /// ("tt0903747:1:1") from silently escaping under a conflicting catalog id merely because it occupied one
    /// position in an ordered array; conflicting valid heads now fail closed.
    ///
    /// The FIELD CASE is preserved (REQ-260721-05): a TMDB/Kitsu-identified series with no defaultVideoId
    /// (meta.id "tmdb:94997") holds its IMDb identity only on the EPISODE video id ("tt0460649:3:6"), which
    /// the `.series` kind still admits as the last role, so the IMDb-keyed paths keep a usable key.
    private var showIdentityRoles: SourceIndexIdentity.Roles {
        SourceIndexIdentity.Roles(
            catalogID: meta.id,
            defaultVideoID: meta.behaviorHints?.defaultVideoId,
            currentVideoID: shownVideo.id,
            kind: .series
        )
    }

    /// The show's resolved IMDb identity. ONE value: pool and TorBox take the same IMDb-only key.
    private var showIdentity: SourceIndexIdentity.Resolved {
        SourceIndexIdentity.resolve(showIdentityRoles)
    }

    private var backdropHeight: CGFloat {
        #if os(macOS)
        return 460
        #else
        return 320
        #endif
    }

    var body: some View {
        // Hard-cap the column to the viewport width (see iOSDetailView.body) so the episode hero's wide
        // single-line metaRow can't stretch the ZStack past the screen and clip the title/synopsis off the left.
        GeometryReader { geo in
        ScrollViewReader { proxy in
        Group {
        #if os(macOS)
        // The hero and source cards share one scrolling canvas. A fixed hero previously squeezed the
        // cards into a short clipped region and its separate background wash made a hard color seam.
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    macEpisodeBanner(width: geo.size.width, height: episodeBandHeight(viewport: geo.size.height))
                    episodeInformation
                        .padding(.horizontal, Theme.Space.md)
                    sourceListView(width: geo.size.width)
                }
                .padding(.bottom, Theme.Space.xl)
                .frame(width: geo.size.width, alignment: .leading)
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                hero(width: geo.size.width, viewport: geo.size.height)
                sourceListView(width: geo.size.width,
                               heroOwnsPrimaryPlay: SourcePresentationPolicy.mobileHeroActionOverlap(
                                   width: geo.size.width, viewport: geo.size.height) > 0)
            }
            .padding(.bottom, Theme.Space.xl)
            .frame(width: geo.size.width, alignment: .leading)
        }
        #endif
        }
        .modifier(SourceReturnToTop())
        .padding(.bottom, max(0, compactBottomInset - geo.safeAreaInsets.bottom))
        .environment(\.cinemaSourceJump, { anchor in
            withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                proxy.scrollTo(anchor, anchor: SourceReturnToTop.alignment(for: anchor, height: geo.size.height))
            }
        })
        }
        }
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
        .observeDetailTrailerCovers()
        .overlay(alignment: .top) {
            if manualTrailerTask != nil {
                ProgressView("Loading trailer…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.top, Theme.Space.xl).allowsHitTesting(false)
            }
        }
        // iOS-only: a macOS navigationTitle on this pushed episode-streams view crashes the shared NSToolbar.
        #if os(iOS)
        .navigationTitle(shownTitle.addonDisplayText)
        .inlineNavigationTitle()
        .toolbar(.hidden, for: .navigationBar)
        .background(RestoreSwipeBack().frame(width: 0, height: 0).allowsHitTesting(false))
        #endif
        .macBackAffordance()   // macOS in-content Back + Esc / Cmd-[ (no toolbar back exists)
        // The engine loads per-episode streams on demand; trigger that load for THIS episode, but only
        // when the resident streams aren't already this episode's, so a back/forward revisit doesn't churn.
        .onAppear {
            if initialTraktNextEpisodeOffer != nil,
               !episodeTargetIsCurrent(shownVideo, generation: episodeTargetGeneration) { return }
            if autoPlayOnAppear, let intent = randomPickPlayIntent, intent.isPending,
               !intent.bind(meta: meta, video: shownVideo, core: core, profiles: profiles) {
                didAutoPick = true
                return
            }
            quickWatchRouteGeneration &+= 1
            // Wire the source-list model to this episode's sources (idempotent; see SourceListModel).
            sourceList.bind(core: core, torbox: torboxSearch, singularity: sourceIndex,
                            mediaServers: mediaServers, debridCache: debridCache)
            // Load THIS episode's streams. The series meta is often ALREADY loaded (from the detail page)
            // WITHOUT this episode's stream path, so guarding on meta id alone skipped the stream request
            // entirely and the source list stayed empty ("no sources" / "no stream add-ons responded").
            // Also (re)load whenever the loaded streams aren't this episode's; the engine de-dups an
            // identical meta+stream load, so this is cheap when the right streams are already present.
            let hasThisEpisodeStreams = seriesMixStart?.isPrepared(ticketID: randomPickPlayIntent?.ticketID,
                                                                       showID: meta.id, video: shownVideo) == true
                || core.metaDetails?.allStreamGroups.contains { $0.request.path.id == shownVideo.id } == true
            if manualEpisodeSourceID == shownVideo.id, !requestedManualSources {
                requestedManualSources = true
                if refindEnabled {
                    refindEpisodeSources()
                } else {
                    sourcesOwner = NativeDownloadOwner()
                    core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: shownVideo.id)
                }
            } else if core.metaDetails?.meta?.id != meta.id || !hasThisEpisodeStreams {
                sourcesOwner = NativeDownloadOwner()
                core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: shownVideo.id)
            }
            // Smart Source Selection (Lane A) and Cinema quick-view Watch both use the same one-shot command.
            // Quick-view is accepted only after this page has authoritative target metadata; the command then
            // waits for the exact settled ranked source set before resolving and presenting the player. A viewer
            // who backs out of the player lands on the full source list.
            if initialTraktNextEpisodeOffer == nil, shouldAutoPickEpisode, !didAutoPick {
                didAutoPick = true
                let scope = captureQuickWatchScope(for: shownVideo)
                let routeGeneration = quickWatchRouteGeneration
                autoPickTask?.cancel()
                autoPickTask = Task { [scope, routeGeneration] in
                    await autoPickAndPlayEpisode(quickWatchScope: scope)
                    if quickWatchRouteGeneration == routeGeneration { autoPickTask = nil }
                }
            }
        }
        .onDisappear {
            downloadLaunchID = nil
            if initialTraktNextEpisodeOffer != nil { episodeTargetGeneration &+= 1 }
            cancelPendingAutoPick()
            torrentPrime?.cancel(); sourceRefreshDebounce?.cancel()
            leaveTorBoxWaits()
        }
        .background(TorBoxUsenetWaitAnnouncer())
        .onValueChange(of: profiles.activeID) { _ in cancelPendingAutoPick() }
        .onValueChange(of: account.credentialBoundaryGeneration) { _ in cancelPendingAutoPick() }
        .onReceive(core.metaDetailsPublisher) { randomPickPlayIntent?.invalidateMetadata($0) }
        // Debrid cache awareness for this episode's torrents + usenet: re-check as add-ons answer (de-duped
        // by hash set in refresh). Includes the TorBox search sources so those rows badge too. No-op with
        // no debrid key.
        .onValueChange(of: core.streamLoadProgress(forStreamId: shownVideo.id).loaded) { _ in scheduleSourceRefresh() }
        // The Singularity pool answers asynchronously, so re-run the cache check when its streams arrive, so
        // pooled sources for this episode resolve per-user rather than only rendering.
        .onValueChange(of: sourceIndex.streams.count) { _ in scheduleSourceRefresh() }
        // Auxiliary sources are keyed to the exact episode. Each owner clears its prior publication
        // synchronously before starting the replacement request, and SourceListModel independently checks
        // the same content token before merging.
        .onAppear {
            AuxiliarySourcePipeline.refresh(
                target: episodeTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            mediaServers.refresh(imdb: showIdentity.titleID, season: shownVideo.season, episode: shownVideo.episode,
                                 title: meta.name, year: SourceTitleMatch.year(from: meta.releaseInfo), publicationTarget: mediaServerTarget)
            refreshSourceIndex()
        }
        .onValueChange(of: shownVideo.id) { _ in
            AuxiliarySourcePipeline.refresh(
                target: episodeTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            mediaServers.refresh(imdb: showIdentity.titleID, season: shownVideo.season, episode: shownVideo.episode,
                                 title: meta.name, year: SourceTitleMatch.year(from: meta.releaseInfo), publicationTarget: mediaServerTarget)
            refreshSourceIndex()
            scheduleSourceRefresh()
        }
        // Binge-desync fix #4 (Back target): when the player cover dismisses, continuous play may have
        // advanced past the episode this page was pushed for - follow the engine's resume episode so Back
        // lands on the CURRENT episode and Watch-Now plays it, not the launch episode.
        .onValueChange(of: presentation?.id) { _ in
            if case .player(let launch) = presentation {
                returningFromPrivatePlayback = false
                beginPlaybackReturn(launch)
            } else if presentation == nil {
                if let requestID = playbackReturnReceipt.activeRequestID {
                    _ = playbackReturnReceipt.close(requestID: requestID)
                }
                if returningFromPrivatePlayback {
                    returningFromPrivatePlayback = false
                } else if handingOffToSources {
                    handingOffToSources = false
                } else {
                    reanchorToEngineEpisode()
                }
            } else {
                playbackReturnReceipt = .init()
                playbackReturnTarget = nil
            }
        }
        #if canImport(UIKit)
        // ...and ALSO on app foreground: across a background boundary no dismissal event fires (the cover
        // stays up / the page stays mounted), so this is the trigger that unfreezes the stale page.
        // Guarded inside on the cover being down, so a live player is never re-anchored from under.
        // macOS never suspends the process: not wired there (the dismissal trigger above covers it).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            reanchorToEngineEpisode()
        }
        #endif
        .alert("Playback", isPresented: Binding(
            get: { episodePlaybackMessage != nil },
            set: { if !$0 { episodePlaybackMessage = nil; retryServerSelection = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(episodePlaybackMessage ?? "")
        }
        .episodePlayerCover(item: $presentation, willChooseSources: { handingOffToSources = true },
                            requiresVacancy: \.requiresVacancy) { item in
            switch item {
            case .privatePlayback(let session):
                PlayerScreen(url: session.url, title: String(localized: "Private playback"), headers: session.headers,
                             recordQualityText: session.sourceHint, initialEnginePreference: launchEnginePreference,
                             privatePlayback: session, startedFromExplicitPick: true, onClose: {
                    guard presentation?.id == item.id else { return }
                    presentation = nil
                })
                .ignoresSafeArea()
                .id(session.id)
            case .player(let launch):
                PlayerScreen(
                    url: launch.url, title: launch.title, headers: launch.debridRef == nil ? launch.headers : nil, resumeSeconds: launch.resume,
                    recordMeta: launch.meta, recordQualityText: launch.qualityText,
                    recordBingeGroup: launch.bingeGroup, recordIsTorrent: launch.isTorrent,
                    recordDebridRef: launch.debridRef,
                    initialSourceStream: launch.sourceStream,
                    initialSourceAddon: launch.sourceAddon,
                    initialSourceInstallation: launch.sourceInstallation,
                    sourceCache: debridCache,
                    initialEnginePlayerVideoId: launch.enginePlayerVideoId,
                    initialEnginePreference: launch.enginePreference,
                    playbackQueueToken: launch.playbackQueueToken,
                    startedFromExplicitPick: launch.wasExplicitPick,
                    episodes: launch.downloadedPlayback == nil ? seasonEpisodes.map {
                        PlayerEpisodeRef(id: $0.id,
                                         label: "S\($0.season ?? 1)E\($0.episodeNumber) · \($0.episodeTitle)",
                                         season: $0.season,
                                         episode: $0.episode, released: $0.released,
                                         thumbnail: $0.thumbnail, overview: $0.overview, episodeTitle: $0.title, labelScope: $0.labelScope)
                    } : [],
                    // Detail metadata is a launch/current-season view, not proof of a settled full-title
                    // CoreMetaDetails aggregation. Terminal refresh may upgrade this only from its exact
                    // request-owned appleCWTerminalFullMeta receipt.
                    seriesInventoryAuthority: .launch,
                    loadEpisode: launch.downloadedPlayback == nil ? { await loadEpisodeStream($0) } : nil,
                    loadEpisodeWithMetadata: launch.downloadedPlayback == nil
                        ? { await loadEpisodeStream($0.id, refreshedVideo: $0) } : nil,
                    warmNextEpisode: launch.downloadedPlayback == nil
                        ? { await nextEpisodePreparer.warm($0, context: nextEpisodePreparationContext()) } : nil,
                    // A refresh re-warms the retained value's own source; it never re-runs fetch or ranking.
                    rewarmNextEpisode: launch.downloadedPlayback == nil
                        ? { (retained: PlayerEpisodeStream, request: NextEpisodePreparationRequest) async
                            -> PreparedEpisodeRewarm in
                            await nextEpisodePreparer.rewarm(retained, request: request,
                                                             context: nextEpisodePreparationContext())
                        } : nil,
                    // Engine feed only: the ACCOUNT write lives in PlayerScreen.saveAccountProgress, keyed on
                    // curMeta, so a binge advance attributes progress to the CURRENT episode (capturing
                    // launch.meta here saved every advance's progress against the launch episode).
                    onProgress: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                    onSeek: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                    onPlaybackIdentityCommitted: { committed in
                        guard presentation?.id == item.id else { return }
                        beginPlaybackReturn(launch)
                        guard playbackReturnTarget?.isCurrent(core: core, account: account) == true else { return }
                        _ = playbackReturnReceipt.record(committed, requestID: launch.id)
                    },
                    fromSeriesMix: launch.seriesMixLaunch != nil,
                    onSeriesMixStarted: { started in
                        guard presentation?.id == item.id else { return }
                        launch.seriesMixLaunch?.accept(started)
                    },
                    downloadedPlayback: launch.downloadedPlayback,
                    ownsDownloadedPresentation: { presentation?.id == item.id },
                    onDownloadedAdvance: { candidate, onFailure in
                        guard presentation?.id == item.id else { return }
                        beginPlaybackReturn(launch)
                        _ = playbackReturnReceipt.close(requestID: launch.id)
                        core.unloadEnginePlayer()
                        Task { @MainActor in
                            let prepared = await candidate.prepareForPlayback(core: core, refreshSeasonBoundary: false)
                            guard presentation?.id == item.id else { return }
                            guard let prepared else {
                                onFailure()
                                presentation = nil
                                return
                            }
                            presentation = .player(.downloaded(prepared.copy, resume: prepared.resume))
                        }
                    },
                    onClose: {
                        guard presentation?.id == item.id else { return }
                        beginPlaybackReturn(launch)
                        _ = playbackReturnReceipt.close(requestID: launch.id)
                        core.unloadEnginePlayer()
                        presentation = nil
                    }
                )
                .ignoresSafeArea()
                .id(launch.id)
                .onAppear { beginPlaybackReturn(launch) }
            case .trailer(let launch):
                launch.player { presentation = nil }.ignoresSafeArea()
            }
        }
    }

    private func beginPlaybackReturn(_ launch: iOSDetailView.PlayerLaunch) {
        guard playbackReturnReceipt.activeRequestID != launch.id,
              playbackReturnReceipt.closedReceipt?.requestID != launch.id,
              playbackReturnReceipt.closedAttempt?.requestID != launch.id else { return }
        playbackReturnReceipt.begin(requestID: launch.id)
        playbackReturnTarget = PlaybackNavigationOwner(core: core, account: account)
        _ = playbackReturnReceipt.recordAttempt(launch.meta, requestID: launch.id)
    }

    /// Return to the admitted player identity before consulting asynchronous history. This is navigation
    /// only: a failed attempt is never persisted as watched/progress, and another profile cannot reuse it.
    private func reanchorToEngineEpisode() {
        guard !keepsDownloadEpisode else { return }
        guard initialTraktNextEpisodeOffer == nil else { return }
        guard presentation == nil else { return }
        let engineID = core.detailEpisodePosition(id: meta.id, type: meta.type)?.videoId
        let ownsReceipt = playbackReturnTarget?.isCurrent(core: core, account: account) == true
        let committed = ownsReceipt ? playbackReturnReceipt.closedReceipt?.meta : nil
        let attempted = ownsReceipt ? playbackReturnReceipt.closedAttempt?.meta : nil
        let inventory = seasonEpisodes + (core.metaDetails?.meta?.id == meta.id ? core.metaDetails?.meta?.videos ?? [] : [])
        let id = EpisodeReturnIdentityPolicy.resolve(
            libraryID: meta.id,
            isVideoAvailable: { target in inventory.contains { $0.id == target } },
            committedLibraryID: committed?.libraryId, committedVideoID: committed?.videoId,
            engineVideoID: engineID,
            attemptedLibraryID: attempted?.libraryId, attemptedVideoID: attempted?.videoId)
        guard let id, id != shownVideo.id, let moved = inventory.first(where: { $0.id == id }) else { return }
        episodeTargetGeneration &+= 1
        sourcesOwner = NativeDownloadOwner()
        currentVideo = moved
        core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: moved.id)
    }

    private func captureQuickWatchScope(for target: CoreVideo) -> CinemaQuickWatchScope {
        CinemaQuickWatchScope(
            titleID: meta.id,
            titleType: meta.type,
            episodeID: target.id,
            profileID: profiles.activeID?.uuidString,
            accountBoundaryGeneration: account.credentialBoundaryGeneration,
            traktSessionID: TraktAuth.storedSessionID?.rawValue,
            routeGeneration: quickWatchRouteGeneration
        )
    }

    private func quickWatchScopeIsCurrent(_ scope: CinemaQuickWatchScope) -> Bool {
        guard randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false else { return false }
        if randomPickPlayIntent != nil, let receipt = randomPickSourceReceipt,
           !sourceList.playbackReceiptIsCurrent(receipt, pin: sourcePin) { return false }
        guard CinemaQuickWatchScopePolicy.accepts(
            scope,
            titleID: meta.id,
            titleType: meta.type,
            episodeID: shownVideo.id,
            profileID: profiles.activeID?.uuidString,
            accountBoundaryGeneration: account.credentialBoundaryGeneration,
            traktSessionID: TraktAuth.storedSessionID?.rawValue,
            routeGeneration: quickWatchRouteGeneration,
            taskCancelled: Task.isCancelled
        ) else { return false }
        return presentation == nil
    }

    /// The episode's existing generation/scope is checked once more at the atomic player handoff.
    private func admitRandomPickPlayback(quickWatchScope: CinemaQuickWatchScope?, ref: DebridPlaybackRef?, meta: PlaybackMeta) -> Bool {
        guard let quickWatchScope else {
            randomPickPlayIntent?.revoke()
            return admitQueuedSource(meta, ref: ref)
        }
        if randomPickPlayIntent != nil,
           randomPickSourceReceipt.map({ sourceList.playbackReceiptIsCurrent($0, pin: sourcePin) }) != true {
            randomPickPlayIntent?.revoke()
            ref?.nativeUsenetLease?.close()
            return false
        }
        guard quickWatchScopeIsCurrent(quickWatchScope),
              randomPickPlayIntent?.consume(core: core, profiles: profiles) != false else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        return admitQueuedSource(meta, ref: ref)
    }

    private func admitQueuedSource(_ meta: PlaybackMeta, ref: DebridPlaybackRef?) -> Bool {
        guard let playbackQueueToken else { return true }
        guard playbackQueueToken.admitResolvedSource(contentID: meta.libraryId,
                videoID: meta.videoId, type: meta.type) else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        return true
    }

    /// Back, the player covering the page, or any other way off it: stop this page's TorBox waits. TorBox keeps
    /// each job, and tapping the source again picks it up.
    private func leaveTorBoxWaits() {
        torBoxWaits.leave()
    }

    /// Cancel only unresolved source-selection work. Once the player presentation is accepted, the player
    /// owns that launch and the episode page's disappearance must not tear it down.
    private func cancelPendingAutoPick() {
        guard presentation == nil else { return }
        manualTrailerTask?.cancel()
        manualTrailerTask = nil
        downloadLaunchID = nil
        randomPickPlayIntent?.revoke()
        randomPickSourceReceipt = nil
        quickWatchRouteGeneration &+= 1
        let hadTask = autoPickTask != nil
        autoPickTask?.cancel()
        autoPickTask = nil
        if hadTask { preparation.cancel() }
        if autoPlayOnAppear { didAutoPick = true }
    }

    private func episodeTargetIsCurrent(
        _ target: CoreVideo,
        generation: Int,
        quickWatchScope: CinemaQuickWatchScope? = nil
    ) -> Bool {
        guard generation == episodeTargetGeneration && shownVideo.id == target.id else { return false }
        if let offer = initialTraktNextEpisodeOffer {
            guard !Task.isCancelled, offer.isCurrent(), initialTraktSessionID == offer.sessionID,
                  initialContinueWatchingIntent == offer.intent,
                  meta.id == offer.target.metaID, meta.type == offer.target.type,
                  let matched = offer.matchingVideo(details: core.metaDetails),
                  matched.id == target.id, matched.season == target.season,
                  matched.episode == target.episode else { return false }
        }
        guard let quickWatchScope else { return true }
        return quickWatchScopeIsCurrent(quickWatchScope)
    }

    private func debridHint(for target: CoreVideo) -> DebridEpisode? {
        let targetSeason = target.season ?? season
        // PRESENCE, not truthiness (see the note on `auxiliaryEpisode`): `?? target.episodeNumber` was
        // `?? 0`, which laundered an unresolved episode into an explicit E0 and then discarded it anyway.
        guard targetSeason >= 0, let targetEpisode = target.episode, targetEpisode >= 0 else { return nil }
        return DebridEpisode(season: targetSeason, episode: targetEpisode)
    }

    private var hasOwnEpisodeResolver: Bool {
        debridHint(for: shownVideo) != nil && debridKeys.hasAnyKey
    }

    private func canResolveEpisodeWithoutURL(_ stream: CoreStream, target: CoreVideo) -> Bool {
        EpisodePlaybackIdentity.mayResolveEpisodeTorrentWithoutURL(
            isEpisode: true, isRawTorrent: stream.isTorrent,
            hasPlayableURL: EpisodePlaybackIdentity.usableTorrentFallbackURL(stream.playableURL(isEpisode: true)) != nil,
            hasOwnEpisodeResolver: debridHint(for: target) != nil && debridKeys.hasAnyKey)
    }

    private func canAttemptEpisodePlayback(_ stream: CoreStream) -> Bool {
        stream.playableURL(isEpisode: true) != nil || canResolveEpisodeWithoutURL(stream, target: shownVideo)
    }

    /// Episode backdrop + show eyebrow + episode title + S·E / air date / facts + overview, mirroring
    /// the tvOS `CoreEpisodeStreams` header block.
    private func hero(width: CGFloat, viewport: CGFloat) -> some View {
        // Fixed backdrop banner (show eyebrow + episode title + meta overlaid) with the overview flowing
        // below on the canvas, same structure as iOSDetailView.hero, so a long episode synopsis can't push
        // the backdrop down behind the text.
        let overlap = SourcePresentationPolicy.mobileHeroActionOverlap(width: width, viewport: viewport)
        let cardWidth = CinemaHeroCardGeometry.innerWidth(viewport: width)
        return VStack(alignment: .leading, spacing: overlap > 0 ? 0 : Theme.Space.md) {
            ZStack(alignment: .bottomLeading) {
                backdrop(height: SourcePresentationPolicy.mobileHeroHeight(width: width, viewport: viewport))
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text(verbatim: meta.name.addonDisplayText.uppercased())
                        .font(Theme.Typography.eyebrow).tracking(1.5)
                        .foregroundStyle(Theme.Palette.accent)
                    Text(verbatim: shownTitle.addonDisplayText).accessibilityAddTraits(.isHeader)
                        .font(Theme.Typography.hero).tracking(-1)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(3).minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                    metaRow
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.lg + overlap)
                .frame(width: cardWidth, alignment: .leading)
            }
            #if os(iOS)
            .overlay(alignment: .topLeading) {
                CircleIconButton(systemName: "chevron.backward", diameter: Theme.Control.circleChrome) { dismiss() }
                    .accessibilityLabel("Back")
                    .padding(Theme.Space.md)
            }
            #endif
            .trailerExpandControl()
            .trailerIdleScope()
            .frame(width: cardWidth, alignment: .leading)
            .cinemaHeroCard()
            .padding(.horizontal, CinemaHeroCardGeometry.inset)
            .padding(.top, Theme.Space.xs)

            #if os(iOS)
            if overlap > 0 {
            episodePrimaryAction
                .padding(.horizontal, Theme.Space.md)
                .padding(.top, -overlap)
                .padding(.bottom, Theme.Space.md)
            }
            #endif
            episodeInformation
                .padding(.horizontal, Theme.Space.md)
        }
        .frame(width: width, alignment: .leading)
    }

    private var canWatchEpisodeEarly: Bool {
        guard lastBinge == nil, !autoPlayOnAppear, randomPickPlayIntent == nil, playbackQueueToken == nil,
              initialStartAtSeconds == nil, initialTraktNextEpisodeOffer == nil, initialContinueWatchingIntent == nil,
              !WatchPartyLobby.shared.isPartyPage(watchPartyPage) else { return false }
        let target = PlaybackMeta(libraryId: meta.id, videoId: shownVideo.id, type: "series",
            name: meta.name, poster: shownVideo.thumbnail ?? meta.poster, season: shownVideo.season, episode: shownVideo.episode)
        return (core.engineResumeSeconds(for: target) ?? profiles.resumeOffset(for: target)) < 1 &&
            sourceList.watchCanSkipRenewal(for: meta.id, episodeID: shownVideo.id)
    }

    private func watchEpisode(_ candidates: [CoreStream], best: CoreStream, earlyWatch: SourceListModel.EarlyWatch?) {
        guard let earlyWatch else {
            Task {
                guard sourceList.isSettled else { return }
                await playBest(candidates, labeledBest: best, explicitSourceChoice: true)
            }
            return
        }
        guard !preparing, presentation == nil else { return }
        didAutoPick = true
        cancelPendingAutoPick()
        let target = shownVideo, generation = episodeTargetGeneration
        let scope = captureQuickWatchScope(for: target)
        autoPickTask = Task {
            await sourceList.awaitEarlyWatchRank(earlyWatch, pin: sourcePin)
            guard !preparing, quickWatchScopeIsCurrent(scope),
                  episodeTargetIsCurrent(target, generation: generation, quickWatchScope: scope) else { return }
            autoPickTask = nil
            guard canWatchEpisodeEarly, canAttemptEpisodePlayback(best),
                  let origin = sourceList.admittedEarlyWatchOrigin(best, offer: earlyWatch, pin: sourcePin) else {
                episodePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                return
            }
            await playBest(sourceList.groups.flatMap(\.streams), labeledBest: best,
                           explicitSourceChoice: true, earlyOrigin: origin)
        }
    }

    #if os(iOS)
    /// The hero uses the same displayed source and resolution path as the source list.
    private var episodePrimaryAction: some View {
        let groups = rankedEpisode()
        let earlyWatch = sourceList.earlyWatchOffer.flatMap { canWatchEpisodeEarly ? $0 : nil }
        let best = earlyWatch?.stream ?? sourceList.best
        let loading = !sourceList.isSettled && earlyWatch == nil
        return Button {
            guard let best, canAttemptEpisodePlayback(best) else { return }
            watchEpisode(groups.flatMap(\.streams), best: best, earlyWatch: earlyWatch)
        } label: {
            HStack(spacing: Theme.Space.sm) {
                if loading || preparing { ProgressView().tint(Theme.Palette.onAccent) }
                else { Image(systemName: "play.fill") }
                Text(preparing ? preparation.step.label : loading ? String(localized: "Finding sources…") :
                     best.map { String(localized: "Watch in \(StreamRanking.watchLabel($0))") } ?? String(localized: "No sources available"))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .buttonStyle(HeroPlayButtonStyle())
        .disabled(loading || preparing || best.map { !canAttemptEpisodePlayback($0) } != false)
        .frame(maxWidth: 760, alignment: .leading)
    }
    #endif

    /// The RemoteConfig kill switch for the "Re-find sources" control (backend-first mandate). Baked ON.
    private var refindEnabled: Bool {
        RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources)
    }

    /// Re-find sources for THIS episode: bust the per-title auxiliary caches, force the engine to re-query the
    /// stream add-ons (Unload -> Load, not an eq_update no-op), and repaint the source list to its loading
    /// state. Uses the SAME per-episode stream args this page's `loadMeta` dispatches.
    private func refindEpisodeSources() {
        if initialTraktNextEpisodeOffer != nil,
           !episodeTargetIsCurrent(shownVideo, generation: episodeTargetGeneration) { return }
        guard refindEnabled else { return }
        torboxSearch.invalidateCachedResult(for: episodeTarget)
        mediaServers.invalidateCache()
        sourceIndex.clearResults()
        sourceList.beginRefresh()
        sourcesOwner = NativeDownloadOwner()
        core.refindSources(type: "series", id: meta.id, streamType: "series", streamId: shownVideo.id)
    }

    /// The episode source list (extracted so the iOS single-scroll body and the macOS pinned body render the
    /// EXACT same list). While the episode's player / trailer cover is up, skip the rankedGroups pass (pass []
    /// + isSuspended) so this hidden episode list stops re-rendering behind the video; it restores on close.
    private func sourceListView(width: CGFloat, heroOwnsPrimaryPlay: Bool = false) -> some View {
        let suspended = presentation != nil
        let earlyWatch = sourceList.earlyWatchOffer.flatMap { canWatchEpisodeEarly ? $0 : nil }
        let target = PlaybackMeta(libraryId: meta.id, videoId: shownVideo.id, type: "series",
                                  name: meta.name, poster: episodeHidden ? meta.poster : (shownVideo.thumbnail ?? meta.poster),
                                  season: shownVideo.season, episode: shownVideo.episode)
        return VStack(alignment: .leading, spacing: Theme.Space.md) {
        if !suspended {
            ContentAdvisoryButton(subject: .init(playback: target)) {
                didAutoPick = true
                cancelPendingAutoPick()
                WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
            }
            TrackerActionsButton(expectedID: meta.id, expectedType: meta.type, videoID: shownVideo.id,
                                season: shownVideo.season, episode: shownVideo.episode) {
                didAutoPick = true
                cancelPendingAutoPick()
                WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
            }
            TraktCommentsButton(expectedID: meta.id, expectedType: meta.type, videoID: shownVideo.id,
                                season: shownVideo.season, episode: shownVideo.episode) {
                didAutoPick = true
                cancelPendingAutoPick()
                WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
            }
            WatchPartyEntry(meta: target,
                            overview: episodeHidden || detailFeedback.detailOptions.hideSynopsis ? nil : (shownVideo.overview ?? meta.description),
                            artwork: meta.poster,
                            onInteraction: { cancelPendingAutoPick() })
            WatchPartySourceChoice(meta: target, list: sourceList, pin: sourcePin, play: { stream, origin, grant in
                guard presentation == nil, playbackQueueToken == nil, shownVideo.id == target.videoId,
                      let url = stream.playableURL(isEpisode: true) else { return }
                await play(stream, url: url, explicit: !grant.automatic, explicitSourceChoice: !grant.automatic,
                           sourceOrigin: origin, partyLaunch: grant)
            }, chooseAnother: { cancelPendingAutoPick() })
        }
        if !suspended, let copy = episodeDownloads.playableDownload(for: target) {
            Button {
                let launchID = UUID()
                let generation = episodeTargetGeneration
                cancelPendingAutoPick()
                downloadLaunchID = launchID
                Task { @MainActor in
                    let prepared = await copy.prepareForPlayback(core: core)
                    guard presentation == nil, downloadLaunchID == launchID,
                          episodeTargetIsCurrent(shownVideo, generation: generation),
                          let prepared, prepared.copy.record.matchesPlayback(target) else { return }
                    presentation = .player(.downloaded(prepared.copy, resume: prepared.resume))
                }
            } label: {
                Label("Play downloaded", systemImage: "play.fill")
            }
            .buttonStyle(ChipButtonStyle())
        }
        if !suspended { MediaServerSourceNotices(source: mediaServers, target: mediaServerTarget) }
        let confirmedCache = debridCache.confirmedCacheSnapshot
        iOSSourceList(
            groups: suspended ? [] : rankedEpisode(),
            sourceRows: suspended ? [] : sourceList.quickFilterGroups,
            sourceAddonIDs: suspended ? [] : sourceList.sourceAddonIDs,
            sourceReasons: suspended ? nil : sourceList.sourceReasons,
            progressStreamID: shownVideo.id,
            libraryModel: sourceList,
            playbackMeta: PlaybackMeta(
                libraryId: meta.id, videoId: shownVideo.id, type: "series", name: meta.name,
                poster: episodeHidden ? meta.poster : (shownVideo.thumbnail ?? meta.poster), season: shownVideo.season,
                episode: shownVideo.episode
            ),
            handoffRoute: .init(generation: quickWatchRouteGeneration, episodeGeneration: episodeTargetGeneration),
            handoffRouteIsCurrent: { [shownVideo] route in
                guard let generation = route.episodeGeneration else { return false }
                return route.generation == quickWatchRouteGeneration && presentation == nil &&
                    initialContinueWatchingIntent?.isCurrent() != false &&
                    episodeTargetIsCurrent(shownVideo, generation: generation)
            },
            states: !suspended && sourceList.isSettled ? core.streamAddonStates(forStreamId: shownVideo.id) : [],
            sourcesSettled: sourceList.isSettled,
            earlyWatchGeneration: earlyWatch?.generation,
            watchPreparation: preparing ? preparation.step : nil,
            continuity: rememberedQuality,
            pinContext: pinContext,
            cachedHashes: confirmedCache.hashes,
            checkedSwarms: torboxSearch.currentSwarmCounts(),
            cachedUsenetURLs: confirmedCache.usenetURLs,
            isEpisode: true,
            unresolvedEpisodeResolutionAvailable: hasOwnEpisodeResolver,
            unresolvedTorrentResolutionAvailable: debridKeys.hasAnyKey,
            showsPrimaryPlayButton: !heroOwnsPrimaryPlay,
            retryServerSelection: retryServerSelection,
            play: { stream, url in Task { await play(stream, url: url) } },
            playUnresolvedSource: { stream, origin, preference in
                Task { await play(stream, enginePreference: preference, sourceOrigin: origin) }
            },
            playWithAddon: { stream, url, origin, preference in
                Task { await play(stream, url: url, enginePreference: preference, sourceOrigin: origin) }
            },
            playWithEngine: { stream, url, preference in
                Task { await play(stream, url: url, enginePreference: preference) }
            },
            playPrivately: { session in
                guard presentation == nil, playbackQueueToken == nil, !preparing,
                      initialTraktNextEpisodeOffer == nil,
                      !WatchPartyLobby.shared.isPartyPage(watchPartyPage) else { return false }
                cancelPendingAutoPick()
                didAutoPick = true
                downloadLaunchID = nil
                returningFromPrivatePlayback = true
                presentation = .privatePlayback(session)
                return true
            },
            allowsExternalHandoff: initialTraktNextEpisodeOffer == nil,
            launchEnginePreference: launchEnginePreference,
            onLaunchEnginePreferenceChange: { launchEnginePreference = $0 },
            playAuto: { stream, url in Task { await play(stream, url: url, explicit: false) } },
            playBest: { candidates, best in watchEpisode(candidates, best: best, earlyWatch: earlyWatch) },
            bestStream: earlyWatch?.stream ?? sourceList.best,
            resolutionTiers: sourceList.tiers,
            sessionAudioLanguages: sourceList.sessionAudioLanguages,
            onSessionAudioLanguageChange: { sourceList.sessionAudioLanguages = $0 },
            download: episodeDownloadHandler,
            downloadWithAddon: episodeDownloadWithAddonHandler,
            allowsSourceDownload: { sourcesOwner.allows($0) },
            serverSource: mediaServers, serverTarget: mediaServerTarget,
            isSuspended: presentation != nil,
            refind: refindEnabled ? { refindEpisodeSources() } : nil,
            quickFilters: sourceList.quickFilters,
            preparingQuickFilters: sourceList.preparingQuickFilters,
            onQuickFiltersChange: { sourceList.setQuickFilters($0) },
            onManualBest: { sourceList.setManualBest($0) },
            onShortlist: {
                cancelPendingAutoPick()
                didAutoPick = true
                WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
            }
        )
        // Equatable gate: unrelated episode re-renders skip re-diffing the ranked list (the
        // groups compare is a buffer-identity fast path until the model republishes).
        .equatable()
        }
        .padding(.horizontal, Theme.Space.md)
        // #9: cap the source list to a readable column, centered, on wide iPad/Mac windows.
        .frame(maxWidth: width > Theme.Space.wideLayoutMinWidth ? Theme.Space.contentColumn : .infinity)
        .frame(maxWidth: .infinity)
    }

    #if os(macOS)
    /// The pinned episode banner for the macOS pinned model: the crisp backdrop art (bleeding under the top
    /// chrome) with the show eyebrow + episode title + meta overlaid at the bottom, sized to a near-fullscreen
    /// band. Mirrors `iOSDetailView.heroBanner`; the episode's own `.macBackAffordance()` supplies Back.
    private func macEpisodeBanner(width: CGFloat, height: CGFloat) -> some View {
        let cardWidth = CinemaHeroCardGeometry.innerWidth(viewport: width)
        return ZStack(alignment: .bottomLeading) {
            backdrop(height: height)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(verbatim: meta.name.addonDisplayText.uppercased())
                    .font(Theme.Typography.eyebrow).tracking(1.5)
                    .foregroundStyle(Theme.Palette.accent)
                Text(verbatim: shownTitle.addonDisplayText).accessibilityAddTraits(.isHeader)
                    .font(Theme.Typography.hero).tracking(-1)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(3).minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                metaRow
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.bottom, Theme.Space.lg)
            .frame(width: cardWidth, alignment: .leading)
        }
        .trailerExpandControl()
        .trailerIdleScope()
        .frame(width: cardWidth, alignment: .leading)
        .cinemaHeroCard()
        .padding(.horizontal, CinemaHeroCardGeometry.inset)
        .padding(.top, Theme.Space.xs)
    }

    /// Match the scrolling detail hero: cinematic first screen, a visible next section, no pinned canvas.
    private func episodeBandHeight(viewport: CGFloat) -> CGFloat {
        guard viewport > 0 else { return 620 }
        let reservedForContent: CGFloat = 320
        let band = min(1000, min(viewport * 0.72, viewport - reservedForContent))
        return max(280, band)
    }

    #endif

    private var backdrop: some View { backdrop(height: backdropHeight) }

    private func backdrop(height: CGFloat) -> some View {
        // Width anchor for the episode hero ZStack with the art centred across it (see iOSDetailView.backdrop).
        Color.clear
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .top) { FallbackArtwork(urls: [episodeHidden ? nil : shownVideo.thumbnail, meta.background, meta.poster]) }
            .clipped()
        .overlay(
            LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Theme.Palette.canvas.opacity(0.35), location: 0.55),
                .init(color: Theme.Palette.canvas.opacity(0.85), location: 0.85),
                .init(color: Theme.Palette.canvas, location: 1.0),
            ], startPoint: .top, endPoint: .bottom)
        )
        .overlay(
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.6), .clear],
                           startPoint: .leading, endPoint: .center)
        )
        .overlay {
            if presentation == nil, !preparing, autoPickTask == nil, manualTrailerTask == nil, episodePlaybackMessage == nil,
               episodeTargetIsCurrent(shownVideo, generation: episodeTargetGeneration) {
                EpisodeDetailTrailer(parent: meta, video: shownVideo, hidden: episodeHidden, height: height)
            }
        }
    }

    private var metaRow: some View {
        var facts: [String] = []
        if let released = shownVideo.released, released.count >= 10 { facts.append(String(released.prefix(10))) }
        if let rt = meta.runtime { facts.append(rt) }
        let genres = meta.genres
        if !genres.isEmpty { facts.append(genres.prefix(3).joined(separator: " · ")) }
        return HStack(spacing: 6) {
            Text("S\(shownSeason) · E\(shownVideo.episode ?? 0)")
            // One truncating tail line (see iOSDetailView.metaRow) so this row's minimum width stays tiny
            // and can't force the episode hero wider than the iPhone screen (right-edge clip).
            if !facts.isEmpty {
                Text(verbatim: facts.map(\.addonDisplayText).joined(separator: "  ·  ")).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// #95: play an episode source-list TRAILER row (an `isYouTubeTrailer` `ytId` stream) the SAME reliable
    /// way the movie source list and the Trailer button do. The resolve logic is shared via
    /// `iOSDetailView.resolveTrailerLaunch`; here it is presented via `.trailer` (isTrailer:true, meta:nil) so
    /// a dead trailer shows "Trailer unavailable" and never hops to the episode content. Presents nothing on a
    /// nil resolve (no playable trailer URL) rather than falling through to content.
    private func playTrailerStream(
        _ stream: CoreStream,
        quickWatchScope: CinemaQuickWatchScope? = nil
    ) async {
        if quickWatchScope == nil { cancelPendingAutoPick() }
        let target = shownVideo
        let targetGeneration = episodeTargetGeneration
        let name = "\(meta.name) Trailer"
        if initialTraktNextEpisodeOffer != nil,
           !episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) { return }
        let stationRevision = LiveStationPrivacy.shared.revision
        let playerRevision = FullscreenPlaybackGate.shared.presentationRevision
        let generation = quickWatchRouteGeneration
        let owner = PlaybackMutationTarget.capture(core: core)
        @MainActor func isCurrent() -> Bool {
            playerRevision == FullscreenPlaybackGate.shared.presentationRevision
                && !Task.isCancelled && stationRevision == LiveStationPrivacy.shared.revision
                && generation == quickWatchRouteGeneration && presentation == nil
                && owner.stillOwnsCurrentContext(core: core) && ManualTrailerLaunch.canPresent
                && episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope)
        }
        manualTrailerTask?.cancel()
        let task = Task { @MainActor in
            guard isCurrent() else { return }
            let launch = await iOSDetailView.resolveTrailerLaunch(for: stream, title: name, current: isCurrent)
            guard isCurrent() else { return }
            if let launch { presentation = .trailer(launch) } else { episodePlaybackMessage = "Trailer unavailable" }
        }
        manualTrailerTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if manualTrailerTask == task { manualTrailerTask = nil }
    }

    /// Play the tapped source: prime the engine + torrent (same path as the movie list), then present
    /// the native player carrying the stream's proxy headers.
    ///
    /// CACHED DEBRID: a raw torrent the user's debrid can serve plays as a direct link, resolving the
    /// SxEy file in a season pack via the episode hint. Fail-soft (no-key is a zero-await nil → the
    /// passed-in `url`/torrent path, unchanged). A debrid URL is a remote direct stream: skip the torrent
    /// prime and mark isTorrent:false.
    /// `explicit`: true when the user tapped this exact source row / quality (honor it in the player, no
    /// silent hop on a start-timeout). Auto picks retain the ordinary recovery policy.
    private func play(
        _ stream: CoreStream,
        url: URL? = nil,
        explicit: Bool = true,
        explicitSourceChoice: Bool = false,
        enginePreference: PlayerEngineRouter.Override? = nil,
        sourceOrigin: SourceOrigin? = nil,
        quickWatchScope: CinemaQuickWatchScope? = nil,
        partyLaunch: WatchPartySourceLaunch? = nil,
        automaticChoice: ServerEditionPlayback.Automatic? = nil
    ) async {
        // A repeat tap must not retire the launch already waiting on this row.
        guard !torBoxWaits.isWaiting(for: stream) else { return }
        if partyLaunch == nil, explicit, quickWatchScope == nil {
            WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id)
        }
        guard partyLaunch?.isCurrent != false else { return }
        if quickWatchScope == nil { cancelPendingAutoPick() }
        let stationRevision = LiveStationPrivacy.shared.revision
        let target = shownVideo
        let targetGeneration = episodeTargetGeneration
        let episodeRoute = quickWatchRouteGeneration
        guard sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            episodePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        // #95: a tapped TRAILER row (a Streailer/YouTube `ytId` source) inside an episode source list is NOT a
        // content stream. Route it to the trailer player (isTrailer:true, no meta) so a dead trailer shows
        // "Trailer unavailable" and STOPS instead of failing over to and playing the actual episode. This is
        // the FIRST check, before any content resolution/prime; content streams fall through unchanged below.
        if stream.isYouTubeTrailer {
            await playTrailerStream(stream, quickWatchScope: quickWatchScope)
            return
        }
        guard !preparing, !torBoxWaits.isWaiting(for: stream),
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else {
            if stream.isUsenet {
                let reason = preparing ? "already_preparing" : torBoxWaits.isWaiting(for: stream) ? "already_waiting" : "page_changed"
                DiagnosticsLog.log("usenet", "explicit play surface=episode ignored reason=\(reason)")
            }
            return
        }
        // A tapped NZB row waits for TorBox with progress and Stop waiting on its own row instead of the page's
        // preparing state, so the rest of the page stays usable. Automatic picks never wait.
        let torBoxWait = explicit && stream.isUsenet && quickWatchScope == nil ? torBoxWaits.begin(for: stream) : nil
        // Held until the play has started or given up, so a Ready offer is said only when it outlives the play.
        defer { torBoxWaits.finished(torBoxWait) }
        let preparingAttempt: UUID? = torBoxWait == nil ? preparation.begin() : nil
        defer { if let preparingAttempt { preparation.finish(preparingAttempt) } }
        if let preparingAttempt, stream.isUsenet { preparation.report(.usenet, for: preparingAttempt) }
        let ep = debridHint(for: target)
        let resolverOnly = canResolveEpisodeWithoutURL(stream, target: target)
        let permitsUncachedResolution = EpisodePlaybackIdentity.mayResolveUncachedTorrentPick(
            isExplicitChoice: explicit || explicitSourceChoice, resolverOnlyEligible: resolverOnly)
        let ref: DebridPlaybackRef?
        let isTorrent: Bool
        if partyLaunch?.automatic == true {
            guard WatchPartyCatalog.directMedia(stream, episode: true) != nil else { return }
            ref = nil
            isTorrent = false
        } else if explicit, stream.isUsenet {
            let started = ProcessInfo.processInfo.systemUptime
            DiagnosticsLog.log("usenet", "explicit play begin surface=episode \(UsenetPlaybackDiagnostics.routes(stream))")
            let result = await DebridCoordinator.shared.resolveExplicitUsenetPlayback(
                for: stream, episode: ep, titleID: meta.id, torBoxCachedUsenetURLs: debridCache.cachedUsenetURLs,
                wait: torBoxWait?.wait)
            DiagnosticsLog.log("usenet", "explicit play surface=episode \(UsenetPlaybackDiagnostics.outcome(result, stream: stream, startedAt: started))")
            guard torBoxWait == nil || (episodeRoute == quickWatchRouteGeneration && presentation == nil),
                  episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else {
                if case .ready(let rejected) = result { rejected.nativeUsenetLease?.close() }
                DiagnosticsLog.log("usenet", "explicit play surface=episode dropped reason=page_changed"); return
            }
            switch result {
            case .ready(let resolved):
                guard torBoxWaits.permitsPlayback(torBoxWait) else { resolved.nativeUsenetLease?.close(); return }
                ref = resolved
                isTorrent = false
            case .unsupported(let message), .failed(let message):
                guard torBoxWaits.permitsPlayback(torBoxWait) else { return }
                // Stopped or still preparing already shows on the row and is announced, so no alert on top.
                if !TorBoxUsenetWaitPresentation.rowCarries(message, waited: torBoxWait != nil) {
                    episodePlaybackMessage = message
                }
                return
            }
        } else if stream.mediaServerPlaybackURL != nil {
            ref = nil
            isTorrent = false
        } else {
            let evidence = debridCache.providerEvidence(for: stream)
            (ref, isTorrent) = await playbackRef(for: stream, episode: ep, cacheGated: !permitsUncachedResolution,
                                                 providerEvidence: evidence, permitsProviderCreate: explicit || explicitSourceChoice)
            guard ref != nil || evidence == nil else {
                episodePlaybackMessage = "This provider could not play the selected episode. Choose another source."
                return
            }
        }
        var didTransferPlayback = false
        var attemptPrime: Task<Void, Never>?
        defer {
            if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() }
        }
        guard stationRevision == LiveStationPrivacy.shared.revision, partyLaunch?.isCurrent != false, presentation == nil,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope),
              sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        guard let playURL = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: ref?.url,
            fallbackURL: permitsUncachedResolution
                ? EpisodePlaybackIdentity.usableTorrentFallbackURL(stream.playableURL(isEpisode: true))
                : stream.playableURL(isEpisode: true)
        ) else {
            if permitsUncachedResolution {
                episodePlaybackMessage = "This source could not be resolved for the selected episode. Try another source or check your debrid account."
            }
            return
        }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: playURL) else {
            episodePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        lastBinge = stream.behaviorHints?.bingeGroup   // seed the sticky release-group from the user's pick (#3)
        // Cancel any prior torrent prime before storing the new one, so a re-pick can't leave a stale
        // backoff loop running; the stored Task is also cancelled on view disappear. Debrid direct → no prime.
        torrentPrime?.cancel()
        torrentPrime = isTorrent ? prepareTorrentStream(stream) : nil
        attemptPrime = torrentPrime
        let name = "\(meta.name)  ·  S\(target.season ?? season)E\(target.episodeNumber)"
        let pm = PlaybackMeta(libraryId: meta.id, videoId: target.id, type: "series",
                              name: meta.name, poster: target.thumbnail ?? meta.poster,
                              season: target.season, episode: target.episode)
        guard offeredPlaybackIsCurrent(pm) else { return }
        let editionIsCurrent = automaticChoice?.isCurrent ?? ServerEditionPlayback.shared.launchAdmission(stream, meta: pm)
        let resumeProposal = await proposedResume(pm, source: stream)
        guard torBoxWaits.permitsPlayback(torBoxWait) else { return }
        guard torBoxWait == nil || episodeRoute == quickWatchRouteGeneration else { return }
        guard stationRevision == LiveStationPrivacy.shared.revision, partyLaunch?.isCurrent != false, presentation == nil,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        guard sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        guard !Task.isCancelled else { return }
        guard editionIsCurrent(), mediaServers.admits(stream, for: mediaServerTarget, url: playURL) else {
            episodePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard let resumeProposal else {
            retryServerSelection = stream.mediaServerSelectionID
            episodePlaybackMessage = ServerEditionPlayback.retryMessage
            return
        }
        let launchOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)
        let bindingBase = iOSEngineAddonBase(for: stream, in: sourceList.groups, clicked: sourceOrigin,
                                            native: core.usesNativeProfileState)
        let bindingSucceeded = bindingBase.map { base in core.loadEnginePlayer(
            for: stream, videoId: pm.videoId, libraryId: pm.libraryId, base: base, resolvedURL: ref?.url
        ) } ?? false
        let engineVideoID = EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: pm.videoId, bindingSucceeded: bindingSucceeded
        )
        guard stationRevision == LiveStationPrivacy.shared.revision, partyLaunch?.isCurrent != false, presentation == nil,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        guard initialContinueWatchingIntent?.isCurrent() != false, offeredPlaybackIsCurrent(pm),
              let admittedResume = initialStartGate.admit(
            resumeProposal,
            currentSessionID: TraktAuth.storedSessionID
        ) else { return }
        // Playing: the row goes back to a plain source row. A play that could not start keeps Play now.
        guard partyLaunch?.isCurrent != false else { return }
        guard stationRevision == LiveStationPrivacy.shared.revision,
              admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: ref, meta: pm) else { return }
        torBoxWait?.played()
        didTransferPlayback = true
        presentation = .player(iOSDetailView.PlayerLaunch(url: playURL, title: name, headers: stream.requestHeaders,
                                            resume: admittedResume.seconds ?? 0, meta: pm,
                                            qualityText: StreamRanking.signature(stream),
                                            bingeGroup: stream.behaviorHints?.bingeGroup,
                                            isTorrent: isTorrent, debridRef: ref,
                                            sourceStream: ServerEditionPlayback.shared.launch(stream, meta: pm),
                                            sourceAddon: launchOrigin?.addon,
                                            sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                            enginePlayerVideoId: engineVideoID,
                                            enginePreference: enginePreference ?? launchEnginePreference,
                                            wasExplicitPick: explicit,
                                            playbackQueueToken: playbackQueueToken,
                                            seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPickPlayIntent?.ticketID, meta: pm)))
    }

    /// Watch uses the ranked row. Only an untouched provider path may fall back to a single resolve.
    private func playBest(
        _ candidates: [CoreStream],
        labeledBest: CoreStream,
        explicitSourceChoice: Bool = false,
        quickWatchScope: CinemaQuickWatchScope? = nil,
        earlyOrigin: SourceOrigin? = nil
    ) async {
        if quickWatchScope == nil, explicitSourceChoice { WatchPartyLobby.shared.sources.manualPick(videoID: shownVideo.id) }
        if quickWatchScope == nil { cancelPendingAutoPick() }
        let target = shownVideo
        let targetGeneration = episodeTargetGeneration
        let quickWatchScope = earlyOrigin == nil ? quickWatchScope : captureQuickWatchScope(for: target)
        guard !preparing,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        guard mediaServers.admits(labeledBest, for: mediaServerTarget) else {
            episodePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        let episodeMeta = PlaybackMeta(libraryId: meta.id, videoId: target.id, type: "series",
            name: meta.name, poster: target.thumbnail ?? meta.poster, season: target.season, episode: target.episode)
        guard let automatic = ServerEditionPlayback.shared.automatic(labeledBest, candidates: candidates,
            meta: episodeMeta, explicit: false, needsChoice: mediaServers.needsVersionChoice(labeledBest)),
            mediaServers.admits(automatic.stream, for: mediaServerTarget) else {
            episodePlaybackMessage = String(localized: "Choose a server version from Sources.")
            return
        }
        guard earlyOrigin == nil || automatic.stream == labeledBest else {
            episodePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
            return
        }
        let labeledBest = automatic.stream
        if labeledBest.mediaServerPlaybackURL != nil {
            await play(labeledBest, explicit: false, explicitSourceChoice: explicitSourceChoice,
                       quickWatchScope: quickWatchScope, automaticChoice: automatic)
            return
        }
        let playbackOwner = UsenetLocalResolver.captureNativeOwner()
        let preparingAttempt = preparation.begin()
        if labeledBest.isUsenet { preparation.report(.usenet, for: preparingAttempt) }
        let ep = debridHint(for: target)
        let selection: DebridCoordinator.WatchResolution
        if let ep {
            selection = await DebridCoordinator.shared.resolveFirstPlayable(
                candidates: candidates, episode: ep, cachedHashes: debridCache.cachedHashes,
                cachedUsenetURLs: debridCache.cachedUsenetURLs, labeledBest: labeledBest,
                confirmedService: debridCache.confirmedService(for: labeledBest), permitsProviderCreate: explicitSourceChoice)
        } else {
            selection = .unattempted
        }
        if let win = selection.winner {
            var didTransferPlayback = false
            defer { if !didTransferPlayback { win.ref.nativeUsenetLease?.close() }; preparation.finish(preparingAttempt) }
            guard presentation == nil,
                  episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
            lastBinge = win.stream.behaviorHints?.bingeGroup
            torrentPrime?.cancel(); torrentPrime = nil   // debrid direct link: no torrent prime
            let name = "\(meta.name)  ·  S\(target.season ?? season)E\(target.episodeNumber)"
            let pm = PlaybackMeta(libraryId: meta.id, videoId: target.id, type: "series",
                                  name: meta.name, poster: target.thumbnail ?? meta.poster,
                                  season: target.season, episode: target.episode)
            guard offeredPlaybackIsCurrent(pm) else { return }
            guard let resumeProposal = await proposedResume(pm) else { return }
            guard !Task.isCancelled, await playbackOwner.isCurrent(), presentation == nil,
                  episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
            let launchOrigin = SourceOrigin.current(for: win.stream, clicked: nil, groups: sourceList.groups)
            let bindingBase = iOSEngineAddonBase(for: win.stream, in: sourceList.groups,
                                                native: core.usesNativeProfileState)
            let bindingSucceeded = bindingBase.map { base in core.loadEnginePlayer(
                for: win.stream, videoId: pm.videoId, libraryId: pm.libraryId, base: base, resolvedURL: win.ref.url
            ) } ?? false
            let engineVideoID = EpisodePlaybackIdentity.boundVideoID(
                requestedVideoID: pm.videoId, bindingSucceeded: bindingSucceeded
            )
            guard presentation == nil,
                  episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
            guard initialContinueWatchingIntent?.isCurrent() != false, offeredPlaybackIsCurrent(pm),
                  let admittedResume = initialStartGate.admit(
                resumeProposal,
                currentSessionID: TraktAuth.storedSessionID
            ) else { return }
            guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: win.ref, meta: pm) else { return }
            didTransferPlayback = true
            presentation = .player(iOSDetailView.PlayerLaunch(url: win.ref.url, title: name, headers: win.stream.requestHeaders,
                                                resume: admittedResume.seconds ?? 0, meta: pm,
                                                qualityText: StreamRanking.signature(win.stream),
                                                bingeGroup: win.stream.behaviorHints?.bingeGroup,
                                                isTorrent: false, debridRef: win.ref,
                                                sourceStream: win.stream,
                                                sourceAddon: launchOrigin?.addon,
                                                sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                                enginePlayerVideoId: engineVideoID,
                                                enginePreference: launchEnginePreference,
                                                playbackQueueToken: playbackQueueToken,
                                                seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPickPlayIntent?.ticketID, meta: pm)))
            return
        }
        preparation.finish(preparingAttempt)
        guard presentation == nil,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        guard !Task.isCancelled, await playbackOwner.isCurrent() else { return }
        guard selection.permitsFallback else {
            episodePlaybackMessage = "This source could not be resolved for the selected episode. Try another source or check your debrid account."
            return
        }
        let fallback = EpisodePlaybackIdentity.episodePlaybackFallback(labeledBest, candidates: candidates,
            hasOwnEpisodeResolver: ep != nil && debridKeys.hasAnyKey, isExplicitChoice: explicitSourceChoice)
        guard let best = fallback, earlyOrigin == nil || best == labeledBest else { return }
        await play(best, explicit: false, explicitSourceChoice: explicitSourceChoice,
                   sourceOrigin: earlyOrigin, quickWatchScope: quickWatchScope)
    }

    private var shouldAutoPickEpisode: Bool {
        autoPlayOnAppear || (!suppressPreferenceAutoPlay && SourcePreferences.shared.autoPickBest
            && !WatchPartyLobby.shared.isPartyPage(watchPartyPage))
    }

    /// Smart Source Selection waits for the exact complete-set receipt paired with the visible ranked rows.
    /// It then routes that settled set through the existing automatic cached-candidate resolver. This keeps
    /// page auto-pick from racing a late TorBox, Singularity, media-server, or raw add-on contributor.
    private func autoPickAndPlayEpisode(quickWatchScope: CinemaQuickWatchScope? = nil) async {
        let target = shownVideo
        let targetGeneration = episodeTargetGeneration
        guard presentation == nil,
              !preparing,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        _ = rankedEpisode()
        for await _ in sourceList.selectionUpdates.observe() {
            guard !Task.isCancelled, presentation == nil, shouldAutoPickEpisode,
                  episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
            if sourceList.playbackReceipt(pin: sourcePin) != nil { break }
        }
        let groups = sourceList.groups
        guard !Task.isCancelled, presentation == nil, !preparing, shouldAutoPickEpisode,
              let receipt = sourceList.playbackReceipt(pin: sourcePin), let best = sourceList.best,
              episodeTargetIsCurrent(target, generation: targetGeneration, quickWatchScope: quickWatchScope) else { return }
        if randomPickPlayIntent != nil {
            randomPickSourceReceipt = receipt
        }
        let sticky = SeriesSourceSticky.preference(for: meta.id)
        // Page auto-Watch launch pick: soft sticky so it re-ranks to the best available source for this
        // episode and only leans on the remembered pick to break ties between near-identical releases.
        let candidates = StreamRanking.rankedCandidates(
            groups, continuity: rememberedQuality, binge: lastBinge, pin: sourcePin,
            sticky: sticky, stickyAuthoritative: false,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
            debridCachedHashes: debridCache.cachedHashes
        )
        await playBest(candidates, labeledBest: best, quickWatchScope: quickWatchScope)
    }

    #if !os(tvOS)
    /// Per-row offline-download handler for the EPISODE source list (nil on tvOS). Resolves the URL the
    /// same way `play` does and queues a download for THIS episode, with the episode's `PlaybackMeta`.
    private var episodeDownloadHandler: ((CoreStream, URL) -> Void)? {
        { stream, url in
            let owner = sourcesOwner
            guard owner.ownsDevice else { return }
            Task { await downloadStream(stream, url: url, owner: owner) }
        }
    }

    private var episodeDownloadWithAddonHandler: ((CoreStream, URL, String) -> Void)? {
        { stream, url, addon in
            let owner = sourcesOwner
            guard owner.ownsDevice else { return }
            Task { await downloadStream(stream, url: url, sourceAddon: addon, owner: owner) }
        }
    }

    /// Queue an offline download of a chosen episode source. Resolves the URL exactly as `play` does
    /// (cached-debrid direct preferred, else `stream.playableURL`) and builds the same series-typed
    /// `PlaybackMeta`, so play-from-local records progress against the right episode. Device-local only.
    private func downloadStream(_ stream: CoreStream, url: URL, sourceAddon: String? = nil,
                                owner: NativeDownloadOwner) async {
        guard owner.isCurrent, owner.allows(stream) else { return }
        let target = shownVideo
        let targetGeneration = episodeTargetGeneration
        let ep = debridHint(for: target)
        if initialTraktNextEpisodeOffer != nil,
           !episodeTargetIsCurrent(target, generation: targetGeneration) { return }
        // A download is not a tap: keep the unconditional (non-cache-gated) resolve so it still resolves a
        // debrid direct link for an uncached-but-servable pick, exactly as before this play-path change.
        let evidence = debridCache.providerEvidence(for: stream)
        let (ref, isTorrent) = await playbackRef(for: stream, episode: ep, cacheGated: false,
                                                 providerEvidence: evidence, permitsProviderCreate: true)
        guard ref != nil || evidence == nil else { return }
        guard episodeTargetIsCurrent(target, generation: targetGeneration), owner.isCurrent, owner.allows(stream) else {
            ref?.nativeUsenetLease?.close()
            return
        }
        let pm = PlaybackMeta(libraryId: meta.id, videoId: target.id, type: "series",
                              name: meta.name, poster: target.thumbnail ?? meta.poster,
                              season: target.season, episode: target.episode)
        guard let resolvedURL = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: ref?.url,
            fallbackURL: stream.playableURL(isEpisode: true)
        ) else { return }
        guard episodeTargetIsCurrent(target, generation: targetGeneration) else { return }
        if isTorrent, StremioServer.isCustom, !NativeDownloadOwner.isLocalPeer(resolvedURL.absoluteString, isTorrent: true) {
            torrentPrime?.cancel()
            torrentPrime = prepareTorrentStream(stream)
        }
        let priorIDs = Set(DownloadStore.shared.records.map(\.id))
        let record = await DownloadManager.shared.download(stream: stream, meta: pm, resolvedURL: resolvedURL,
                                                    sourceName: stream.name, qualityText: StreamRanking.signature(stream),
                                                    nativeUsenetLease: ref?.nativeUsenetLease, nativeOwner: owner,
                                                    episodeReleaseDate: ReleaseAgenda.automaticEpisodeDate(target.released))
        if let notice = record.admissionNotice, owner.ownsDevice, owner.isCurrent,
           episodeTargetIsCurrent(target, generation: targetGeneration), meta.id == pm.libraryId {
            episodePlaybackMessage = notice
        }
        if !priorIDs.contains(record.id), let stored = DownloadStore.shared.record(id: record.id), stored.state != .failed, let sourceAddon {
            SeriesSourceSticky.record(seriesKey: meta.id, addon: sourceAddon,
                                      bingeGroup: stream.behaviorHints?.bingeGroup,
                                      resolution: StreamRanking.knownResolution(StreamRanking.signature(stream)))
        }
    }
    #else
    private var episodeDownloadHandler: ((CoreStream, URL) -> Void)? { nil }
    private var episodeDownloadWithAddonHandler: ((CoreStream, URL, String) -> Void)? { nil }
    #endif

    /// Resolve the URL to play for `stream` on this episode view, preferring a cached-debrid DIRECT link
    /// for a raw torrent. Mirrors the movie view's helper; returns `(ref, false)` when debrid served it
    /// (the ref carries the URL + reresolve provenance), else `(nil, stream.isTorrent)` so the caller uses
    /// `stream.playableURL`. Fail-soft and no-key byte-identical.
    ///
    /// INSTANT FIRST-PLAY: by default (`cacheGated`) the resolve is cache-gated on the account-confirmed sets,
    /// so a manual tap / auto fallback only blocks on a genuinely cached pick and otherwise falls straight
    /// through to the embedded torrent path (pre-511c973 snap). The DOWNLOAD path passes `cacheGated: false`
    /// to keep its unconditional resolve (a download isn't a tap and can afford the add-then-poll).
    private func playbackRef(for stream: CoreStream, episode: DebridEpisode?,
                             cacheGated: Bool, providerEvidence: DebridProviderEvidence?, permitsProviderCreate: Bool) async -> (ref: DebridPlaybackRef?, isTorrent: Bool) {
        // Never hand a raw episodic container to native debrid without a positive filename target. A valid
        // Stremio fileIdx may still play locally through playableURL(isEpisode:true); provider selection does
        // not get to fall back to largest-file behavior.
        if stream.url == nil, episode == nil { return (nil, stream.isTorrent) }
        let ref = await DebridCoordinator.shared.resolvedPlaybackRef(
            for: stream, episode: episode,
            confirmedCachedHashes: cacheGated ? debridCache.cachedHashes : nil,
            confirmedUsenetURLs: cacheGated ? debridCache.cachedUsenetURLs : nil,
            providerEvidence: providerEvidence, permitsProviderCreate: permitsProviderCreate)
        if let ref { return (ref, false) }
        return (nil, stream.isTorrent)
    }

    private func proposedResume(
        _ pm: PlaybackMeta,
        localFallback: Double? = nil,
        source: CoreStream? = nil
    ) async -> AccountBoundResumeProposal<TraktSessionID>? {
        if initialTraktNextEpisodeOffer != nil {
            return AccountBoundResumeProposal(seconds: nil, expectedSessionID: nil, consumesInitial: false)
        }
        if !initialStartGate.isConsumed,
           ServerEditionPlayback.permitsInitialOffset(for: source, explicitLink: initialResumeFromLink),
           pm.videoId == video.id,
           initialTraktSessionID == nil || TraktAuth.storedSessionID == initialTraktSessionID,
           let initialStartAtSeconds,
           initialStartAtSeconds.isFinite,
           initialStartAtSeconds > 0 {
            return AccountBoundResumeProposal(
                seconds: initialStartAtSeconds,
                expectedSessionID: initialTraktSessionID,
                consumesInitial: true,
                requiresUnconsumedInitial: true
            )
        }
        let seconds: Double
        if let source, source.mediaServerPlaybackURL != nil {
            guard let checked = await ServerEditionPlayback.shared.offset(source, meta: pm) else { return nil }
            seconds = checked
        } else if let localFallback {
            seconds = localFallback
        } else {
            seconds = await localResume(pm)
        }
        return AccountBoundResumeProposal(
            seconds: seconds,
            expectedSessionID: nil,
            consumesInitial: false
        )
    }

    private func offeredPlaybackIsCurrent(_ pm: PlaybackMeta) -> Bool {
        guard let offer = initialTraktNextEpisodeOffer else { return true }
        guard !Task.isCancelled, offer.isCurrent(), initialTraktSessionID == offer.sessionID,
              initialContinueWatchingIntent == offer.intent,
              pm.libraryId == offer.target.metaID, pm.type == offer.target.type,
              let matched = offer.matchingVideo(details: core.metaDetails) else { return false }
        return matched.id == pm.videoId && matched.season == pm.season && matched.episode == pm.episode
    }

    private func localResume(_ pm: PlaybackMeta) async -> Double {
        if let engine = core.engineResumeSeconds(for: pm) { return engine }
        return await account.resumeOffset(for: pm)
    }

    /// Direct-links-only: drop every torrent source so a user with the setting on never sees or
    /// auto-plays one, the same `displayGroups` filter the tvOS `CoreStreamList` applies. Merges the
    /// TorBox search sources first (no-op with no TorBox key / no results).
    private func displayGroups(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        let withSearch = AuxiliarySourcePipeline.merged(
            into: groups, target: episodeTarget,
            torBox: torboxSearch, sourceIndex: sourceIndex
        )
        guard PlaybackSettings.directLinksOnly else { return withSearch }
        return withSearch.compactMap { group in
            let streams = group.streams.filter { !$0.isTorrent }
            guard !streams.isEmpty else { return nil }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
        }
    }

    /// The ranked groups for the EPISODE source set, read from `SourceListModel`'s published output.
    /// The episode's stream id scopes the model's snapshot (streamGroups(forStreamId:)) so a struct
    /// instance reused for another episode can't serve a stale rank; setContext is cheap and
    /// equality-guarded, and the heavy assemble + rank runs off-main inside the model.
    private func rankedEpisode() -> [CoreStreamSourceGroup] {
        sourceList.setContext(
            metaId: meta.id, streamId: shownVideo.id, continuity: rememberedQuality, pin: sourcePin,
            auxiliaryTarget: episodeTarget,
            mediaServerTarget: mediaServerTarget,
            titleMatch: SourceTitleMatch.Target(title: meta.name, season: auxiliarySeason, episode: auxiliaryEpisode)
        )
        return sourceList.groups
    }

    /// The episode's pool `content_id` (show imdb id + `:S:E`), or nil when the show has no imdb id.
    private var auxiliarySeason: Int { shownVideo.season ?? season }

    /// The episode coordinate, PRESERVING nil.
    ///
    /// It used to read `shownVideo.episode ?? shownVideo.episodeNumber`, and `episodeNumber` is itself
    /// `episode ?? 0` (CoreModels.swift), so the whole expression was `episode ?? 0`: absence was laundered
    /// into the explicit value ZERO before any consumer saw it. Two things broke. The tuple-exact guard in
    /// `SourceIndexIdentity.contentKey` became UNREACHABLE from here, because a nil episode arrived as 0 and
    /// composed a complete-looking `tt...:S:0` key for an episode nobody had resolved yet. And an add-on that
    /// legitimately numbers a special E0 became indistinguishable from "not known yet".
    ///
    /// `episodeNumber` remains the DISPLAY helper it is named for (labels like "S1E4"); it must never enter a
    /// fetch, cache, pool, or publication identity, and nothing on this identity path reads it now.
    private var auxiliaryEpisode: Int? { shownVideo.episode }

    private var episodeDebridHint: DebridEpisode? {
        // Episode ZERO is a valid coordinate (specials), so this tests PRESENCE and non-negativity, never
        // truthiness. The old `> 0` silently dropped every E0 special from debrid episode matching.
        guard auxiliarySeason >= 0, let episode = auxiliaryEpisode, episode >= 0 else { return nil }
        return DebridEpisode(season: auxiliarySeason, episode: episode)
    }
    private var episodeTarget: SourceIndexIdentity.TargetResolution {
        SourceIndexIdentity.publicationTarget(
            showIdentityRoles, season: auxiliarySeason, episode: auxiliaryEpisode
        )
    }
    private var mediaServerTarget: SourceIndexIdentity.MediaServerTarget? {
        SourceIndexIdentity.mediaServerTarget(
            preferring: episodeTarget, metaID: meta.id, videoID: shownVideo.id,
            season: shownVideo.season, episode: shownVideo.episode
        )
    }

    /// Community source index (episode): SERVE refresh + HOARD contribution for THIS episode. Fully gated +
    /// fail-soft inside `SourceIndexClient` (consent / fleet flag / Singularity toggle / login). De-duped per
    /// content id; safe to call as the episode's sources stream in.
    ///
    /// SIGN-IN IDENTITY: the SERVE read is gated on the VORTX-SYNC account, not the Stremio account. The moat
    /// token that un-gates `sources.vortx.tv` is minted from the VortX session bearer (`VortXSyncManager`), so
    /// a Stremio-only sign-in mints no token and the worker returns an empty `login_required` list. Gate on the
    /// same identity that mints the token so a signed-in VortX user actually sees pooled sources.
    private func refreshSourceIndex(torboxMerged: [CoreStreamSourceGroup]? = nil,
                                    providerByHash: [String: String] = [:]) {
        AuxiliarySourcePipeline.refresh(
            target: episodeTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
            isSignedIn: VortXSyncManager.shared.isSignedIn
        )
        // Pool-EXCLUDED hoard set: the caller's episode-scoped torbox-base when it merged one, else self-merge.
        // NEVER the Singularity-pool-inclusive set: hoarding the pool's own results back into itself is wrong.
        // `providerByHash` tags each cached torrent with the provider the user's OWN cache-check confirmed.
        let groups = torboxMerged ?? AuxiliarySourcePipeline.torBoxMerged(
            into: core.streamGroups(forStreamId: shownVideo.id), target: episodeTarget, torBox: torboxSearch
        )
        guard !groups.isEmpty else { return }
        let target = episodeTarget
        Task.detached {
            await AuxiliarySourcePipeline.hoard(
                target: target, groups: groups, providerByHash: providerByHash
            )
        }
    }

    /// Trailing-debounced driver for THIS episode's add-on load storm: the raw `.onChange` fired per add-on
    /// completion, each doing full O(N) merge walks on main. Coalesce to one pass ~400 ms after the burst
    /// settles, computing the episode-scoped torbox-base ONCE so the debrid (pool-inclusive) and hoard
    /// (pool-excluded) sets share it. Cache awareness reads the pool-INCLUDED set (raw torrents the
    /// Direct-links-only filter would drop, plus the pool sources, so pooled sources resolve per-user).
    private func scheduleSourceRefresh() {
        sourceRefreshDebounce?.cancel()
        sourceRefreshDebounce = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.sourceRefreshDebounceMs))
            guard !Task.isCancelled else { return }
            let torboxBase = AuxiliarySourcePipeline.torBoxMerged(
                into: core.streamGroups(forStreamId: shownVideo.id), target: episodeTarget,
                torBox: torboxSearch
            )   // pool-EXCLUDED
            debridCache.refresh(from: AuxiliarySourcePipeline.sourceIndexMerged(
                into: torboxBase, target: episodeTarget, sourceIndex: sourceIndex
            ))   // pool-INCLUDED (debrid set)
            refreshSourceIndex(torboxMerged: torboxBase,
                               providerByHash: debridCache.cachedProviderByHash) // reuse the base; tag cached facts
        }
    }

    /// The quality this series last played in (per profile), so the episode's Watch-in pick keeps the
    /// same quality across episodes, the tvOS `LastStreamStore` continuity hint, keyed on the series id.
    private var rememberedQuality: String? {
        LastStreamStore.entry(for: meta.id, profileID: ProfileStore.shared.activeID)?.qualityText
    }

    /// Resolve an episode to a ready-to-play stream for the player's in-place Next / Prev / list. Reuses
    /// the same load → rank → direct-links → torrent-prime → resume path as a manual source tap, so the
    /// player can switch episodes without owning any of that logic. Returns nil when nothing is playable.
    private func loadEpisodeStream(_ videoId: String, refreshedVideo: CoreVideo? = nil) async -> PlayerEpisodeStream? {
        guard !Task.isCancelled else { return nil }
        let resolutionBudget = EpisodeResolutionBudget.current
            ?? EpisodeResolutionBudget(episodeID: videoId, origin: .manual, now: ProcessInfo.processInfo.systemUptime)
        guard resolutionBudget.episodeID == videoId else { return nil }
        let v: CoreVideo
        if let refreshedVideo {
            // PlayerScreen passes this only after its exact request-owned Apple CW receipt and target fences
            // admit the successor. Never replace it with a same-ID/global resident snapshot here.
            guard refreshedVideo.id == videoId else { return nil }
            v = refreshedVideo
        } else {
            guard let launchVideo = seasonEpisodes.first(where: { $0.id == videoId }) else { return nil }
            v = launchVideo
        }
        let targetTitle = v.episodeSourceTitle(for: meta.id)
        // The source the viewer picked BY HAND for this show (`SeriesSourceSticky`, keyed on `meta.id`, the SAME
        // show id the pin uses and every episode shares). This is the binge auto-next lane (`goToEpisode` calls
        // it through `loadEpisode`), so `StreamRanking.best` applies it only after the complete-set gate closes.
        let choice = SeriesSourceSticky.snapshot(for: meta.id)
        let sticky = choice.source
        let wantedAddon = sticky.addon
        let sourceOwner = EpisodeSourceOwner(core: core, account: account)
        let providers = debridCache.providerSnapshot
        func admitted() -> Bool {
            sourceOwner.isCurrent && SeriesSourceSticky.admits(choice)
        }
        let firstDeadline = resolutionBudget.firstDeadline(
            window: NextEpisodePreparationBudget.sourceWindow(wantedAddon: wantedAddon, ordinary: SourceSettlementPolicy.maximumWait),
            asksWatchedAlone: EpisodeSourceCollection.watchedAlone(
                in: sourceOwner.providers(seriesID: meta.id, videoID: v.id, preferring: choice), videoID: v.id) != nil)
        let allowEpisode: (CoreStream) -> Bool = {
            !SeriesSourceSticky.rejectedStreams.contains($0.id)
                && EpisodeRedirectVeto.permits($0.url, excluding: EpisodeRedirectVeto.resolving)
        }
        @MainActor func rankedSources(deadline: TimeInterval, refind: Bool) async
            -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
            if !refind, let ticket = EpisodeSourceCollection.receipt, let held = ticket.preparedAlternate,
               let ready = await ticket.recoverPreparedNext(held, video: v, from: ticket.previousMeta,
                   choice: choice, deadline: resolutionBudget.candidateDeadline, rank: rank) {
                return admitted() ? ready : nil
            }
            guard admitted() else { return nil }
            if refind { DiagnosticsLog.log("binge", "no eligible Next source, re-finding once") }
            guard let settledGroups = await EpisodeSourceCollection.collect(seriesID: meta.id, videoID: v.id,
                season: v.season, episode: v.episode, title: meta.name, indexSeasonFallback: season,
                defaultVideoID: meta.behaviorHints?.defaultVideoId,
                providers: sourceOwner.providers(seriesID: meta.id, videoID: v.id, preferring: choice), wantedAddon: wantedAddon,
                deadline: deadline,
                isSignedIn: VortXSyncManager.shared.isSignedIn, purpose: .advance(EpisodeSourceCollection.receipt),
                refind: refind, isCurrent: admitted), admitted() else { return nil }
            // A source selected automatically for a different episode must still match the watched release.
            let groups = sourceOwner.automaticGroups(settledGroups, choice: choice, season: v.season, episode: v.episode, episodeTitle: targetTitle,
                                                    cachedHashes: EpisodeCacheWitness.eligibleHashes(
                                                        in: providers, service: EpisodeSourceCollection.receipt?.directNext?.currentCachedService),
                                                    directOnly: false, cold: EpisodeSourceCollection.receipt,
                                                    checkingAudioFor: meta.name, recordingPeerCache: true, allowing: allowEpisode)
            if !refind, groups.isEmpty, let ticket = EpisodeSourceCollection.receipt,
               let continued = await ticket.firstCountedNext(v, choice: choice, rank: rank) {
                return admitted() ? continued : nil
            }
            return (groups, rank(groups))
        }
        @MainActor func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
            return StreamRanking.rankedCandidates(groups, continuity: rememberedQuality, binge: lastBinge, pin: sourcePin,
                                                sticky: sticky, stickyAuthoritative: false,
                                                preserveChosenRelease: true,
                                                desiredAudioLanguage: choice.audioLanguage,
                                                qualityFloor: choice.resolution,
                                                keepInstantSource: choice.keepsInstantSource, strictEpisode: true, episodeTitle: targetTitle,
                                                providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
                                                debridCachedHashes: providers.hashes)
                .filter(allowEpisode)
        }
        guard let (groups, candidates) = await resolutionBudget.collectRanked(
            firstDeadline: firstDeadline,
            refindEnabled: { RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources) },
            isCurrent: admitted, verifiedMemberRetry: EpisodeSourceCollection.receipt?.directNext?.rejected.isEmpty == false,
            verifiedSelection: EpisodeSourceCollection.receipt?.directNext?.selectedByViewer == true,
            reusesAnswer: { EpisodeSourceCollection.receipt?.reusesAnswer == true },
            keptWithoutAsking: { EpisodeSourceCollection.receipt?.keptWithoutAsking == true },
            returnToPrepared: { EpisodeSourceCollection.receipt?.returnToPrepared() == true },
            isUnanswered: { EpisodeSourceCollection.receipt?.isUnanswered == true },
            ifExhausted: {
                guard let receipt = EpisodeSourceCollection.receipt else { return nil }
                return await receipt.recoverNext(v, from: receipt.previousMeta, choice: choice, rank: rank)
            }, collect: rankedSources
        ), admitted() else { return nil }
        DiagnosticsLog.log("binge", "episode resolve sources settled origin=\(resolutionBudget.origin.rawValue) candidates=\(candidates.count) elapsed=\(Int(resolutionBudget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s")
        let targetSeason = v.season ?? season
        // PRESENCE, not truthiness: the display helper cannot tell absence from an explicit E0.
        let targetEpisode = v.episode
        let episodeHint = targetSeason >= 0 && (targetEpisode ?? -1) >= 0
            ? DebridEpisode(season: targetSeason, episode: targetEpisode ?? 0) : nil
        guard let selected = await iOSResolveRankedEpisodeCandidate(
            candidates, episode: episodeHint, providers: providers, requireInstant: choice.keepsInstantSource,
            continuePeer: choice.watchedClass == .peerToPeer,
            watchedCacheService: EpisodeSourceCollection.receipt?.directNext?.currentCachedService,
            waitForLocalUsenetNode: true, deadline: resolutionBudget.candidateDeadline,
            stillCurrent: admitted
        ) else { return nil }
        let (best, url, ref) = (selected.stream, selected.url, selected.ref)
        DiagnosticsLog.log("binge", "episode resolve candidate resolved index=\(selected.index) origin=\(resolutionBudget.origin.rawValue) elapsed=\(Int(resolutionBudget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s")
        let pm = PlaybackMeta(libraryId: meta.id, videoId: v.id, type: "series",
                              name: meta.name, poster: v.thumbnail ?? meta.poster,
                              season: v.season, episode: v.episode)
        let title = "\(meta.name)  ·  S\(v.season ?? season)E\(v.episodeNumber)"
        guard let resolvedResume = await BoundedPreloadWorkPool.valueBeforeDeadline(resolutionBudget.admissionDeadline, operation: {
            await localResume(pm)
        }) else { return nil }
        guard admitted(),
              resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else { return nil }
        lastBinge = best.behaviorHints?.bingeGroup   // keep the next episode on this release group (#3)
        torrentPrime?.cancel(); torrentPrime = ref == nil ? prepareTorrentStream(best) : nil
        return PlayerEpisodeStream(
            stream: best, url: url, meta: pm, title: title, resume: resolvedResume,
            debridRef: ref, engineAddonBase: iOSEngineAddonBase(for: best, in: groups),
            supplyingAddon: BingePickDiagnostics.supplyingAddon(of: best, in: groups, chosenAddon: sticky.addon),
            preparedAlternatives: StreamRanking.episodeAlternatives(groups, ranked: candidates, selected: best)
        )
    }

    /// Builds a fresh fence at the moment PlayerScreen requests E+1 work. The video supplier consults the
    /// current title metadata first, so a player that launched before its series inventory arrived can warm
    /// a later successor without issuing `core.loadMeta` or mutating the current playback slot.
    private func nextEpisodePreparationContext() -> iOSNextEpisodePreparationContext {
        let expectedProfileID = profiles.activeID
        let expectedAccountBoundary = account.credentialBoundaryGeneration
        let expectedTraktSession = initialTraktSessionID
        let expectedSources = account.streamSources
        let expectedAddonCapabilities = EpisodeSourceInventory(legacyAddons: account.addons)
        return iOSNextEpisodePreparationContext(
            seriesID: meta.id, seriesName: meta.name, defaultSeason: season,
            poster: meta.poster,
            sources: expectedSources, legacyAddons: account.addons,
            continuity: rememberedQuality, binge: lastBinge,
            pin: sourcePin, cachedHashes: debridCache.cachedHashes,
            videos: {
                let current = core.metaDetails?.meta
                guard current?.id == meta.id, let videos = current?.videos, !videos.isEmpty else {
                    return seasonEpisodes
                }
                return videos.orderedBySeasonEpisode
            },
            resumeOffset: { playbackMeta in await localResume(playbackMeta) },
            isCurrent: {
                profiles.activeID == expectedProfileID
                    && account.credentialBoundaryGeneration == expectedAccountBoundary
                    && account.streamSources == expectedSources
                    && EpisodeSourceInventory(legacyAddons: account.addons) == expectedAddonCapabilities
                    && (expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession)
            }
        )
    }

    /// Compatibility entry point retained while callers migrate to the reusable per-player preparer.
    /// The PlayerScreen closure above is the only active path; this delegates so detail and CW cannot drift.
    private func warmEpisodeStream(
        _ request: NextEpisodePreparationRequest
    ) async -> PlayerEpisodeStream? {
        await nextEpisodePreparer.warm(request, context: nextEpisodePreparationContext())
    }

    /*
    /// F6 preload: warm the next episode's likely source without disturbing the playing episode. Fetch
    /// its streams directly from every add-on (never `core.loadMeta`, which would evict the current
    /// episode's slot), rank with the same continuity hint, then start the chosen torrent's peer search
    /// or pull the first bytes of a direct file. Best-effort and silent; if nothing resolves, the later
    /// auto-advance simply pays the cold start it would have paid anyway.
    private func warmEpisodeStream(
        _ request: NextEpisodePreparationRequest
    ) async -> PlayerEpisodeStream? {
        let videoId = request.episodeID
        guard !Task.isCancelled,
              request.deadline > ProcessInfo.processInfo.systemUptime,
              let v = seasonEpisodes.first(where: { $0.id == videoId }) else { return nil }
        let sources = account.streamSources
        let preparationDeadline = request.deadline
        let choice = SeriesSourceSticky.snapshot(for: meta.id)
        let sticky = choice.source
        async let rawGroups = warmFetchEpisodeSourceGroups(
            sources: sources,
            request: request,
            wantedAddon: sticky.addon
        )

        let targetSeason = v.season ?? season
        let targetEpisode = v.episode
        let identityRoles = SourceIndexIdentity.Roles(
            catalogID: meta.id,
            defaultVideoID: meta.behaviorHints?.defaultVideoId,
            currentVideoID: v.id,
            kind: .series
        )
        let titleID = SourceIndexIdentity.resolve(identityRoles).titleID
        let target = SourceIndexIdentity.publicationTarget(
            identityRoles,
            season: targetSeason,
            episode: targetEpisode
        )
        let mediaTarget = SourceIndexIdentity.mediaServerTarget(
            preferring: target, metaID: meta.id, videoID: v.id, season: v.season, episode: v.episode
        )
        AuxiliarySourcePipeline.refresh(
            target: target, torBox: preloadTorboxSearch, sourceIndex: preloadSourceIndex,
            isSignedIn: VortXSyncManager.shared.isSignedIn
        )
        preloadMediaServers.refresh(
            imdb: titleID,
            season: v.season,
            episode: targetEpisode,
            title: meta.name,
            publicationTarget: mediaTarget
        )
        // These owners exist only to choose one prepared stream. Release their potentially large row arrays
        // on every exit (success, empty, stale, or cancelled); the retained PlayerEpisodeStream is the only
        // value that should survive through the second half of playback. Exact target guards prevent a stale
        // cancelled preparation from clearing a replacement episode that already reused these StateObjects.
        let clearAuxiliaryPublications = {
            if SourceIndexIdentity.mergeAuthorization(
                published: preloadTorboxSearch.publishedTarget, page: target
            ) != nil {
                preloadTorboxSearch.clearResults()
            }
            if SourceIndexIdentity.mergeAuthorization(
                published: preloadSourceIndex.publishedTarget, page: target
            ) != nil {
                preloadSourceIndex.clearResults()
            }
            if SourceIndexIdentity.mediaServerMergeAuthorization(
                published: preloadMediaServers.publishedTarget, page: mediaTarget
            ) != nil {
                preloadMediaServers.clearResults()
            }
        }
        defer { clearAuxiliaryPublications() }
        let auxiliary = await awaitWarmAuxiliarySettlement(
            target: target,
            mediaTarget: mediaTarget,
            deadline: min(
                preparationDeadline,
                ProcessInfo.processInfo.systemUptime
                    + NextEpisodePreparationBudget.addonFetchBudget
            )
        )
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else { return nil }
        var groups = await rawGroups
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else { return nil }
        groups = TorBoxSearchSource.merge(
            authorizedBy: SourceIndexIdentity.mergeAuthorization(
                published: preloadTorboxSearch.publishedTarget, page: target
            ),
            auxiliary.torbox, into: groups
        )
        groups = SourceIndexServeSource.merge(
            authorizedBy: SourceIndexIdentity.mergeAuthorization(
                published: preloadSourceIndex.publishedTarget, page: target
            ),
            auxiliary.sourceIndex, into: groups
        )
        groups = MediaServerSource.merge(
            authorizedBy: SourceIndexIdentity.mediaServerMergeAuthorization(
                published: preloadMediaServers.publishedTarget, page: mediaTarget
            ),
            auxiliary.mediaServers, into: groups
        )
        clearAuxiliaryPublications()
        let displayGroups = iOSDisplayGroups(groups)
        // Preload preserves the chosen release exactly as in `loadEpisodeStream`.
        // The two MUST match, or the warm would prepare a different source than the advance then picks.
        let candidates = StreamRanking.rankedCandidates(
            displayGroups,
            continuity: rememberedQuality,
            binge: lastBinge,
            pin: sourcePin,
            sticky: sticky, stickyAuthoritative: false,
            preserveChosenRelease: true,
            desiredAudioLanguage: choice.audioLanguage,
            qualityFloor: choice.resolution,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
            debridCachedHashes: debridCache.cachedHashes
        ).filter { !StreamRanking.continuityLanguageMismatch($0, desired: choice.audioLanguage) }
        // If this bounded contributor pass only yielded known wrong-language files, leave the
        // preparation policy free to retry instead of warming a file we already know cannot fit.
        guard !candidates.isEmpty else {
            DiagnosticsLog.log("binge", "next prepare deferred: no language-compatible candidate desired=\(choice.audioLanguage ?? "unknown")")
            return nil
        }
        // PRESENCE, not truthiness: the display helper cannot tell absence from an explicit E0.
        let hint = targetSeason >= 0 && (targetEpisode ?? -1) >= 0
            ? DebridEpisode(season: targetSeason, episode: targetEpisode ?? 0) : nil
        guard let selected = await iOSResolveRankedEpisodeCandidate(
            candidates, episode: hint, waitForLocalUsenetNode: true,
            deadline: preparationDeadline, stillCurrent: { SeriesSourceSticky.admits(choice) }
        ) else { return nil }
        let (best, url, ref) = (selected.stream, selected.url, selected.ref)

        // Prime raw torrents without touching CoreBridge's active episode slot. Ordinary direct/debrid links
        // get a bounded prefix read; an eligible AVPlayer remux instead produces its own startup cohort below,
        // never both. Required add-on headers stay on the original origin only.
        let requiresTorrentPreparation = ref == nil && best.url == nil
        let torrentLease: PreparedTorrentEngineLease?
        if requiresTorrentPreparation {
            guard let prepared = await prepareWarmTorrentEngine(best, request: request) else {
                return nil
            }
            torrentLease = prepared
        } else {
            torrentLease = nil
        }
        var retainTorrentLease = false
        defer {
            if let torrentLease, !retainTorrentLease {
                retireWarmTorrentEngine(torrentLease, reason: "preparation did not retain winner")
            }
        }
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else { return nil }
        let sourceSignature = StreamRanking.signature(best)
        let isDolbyVision = StreamRanking.isDolbyVision(sourceSignature)
        let preparedMode = VortXPreparedRemuxCallerPolicy.mode(
            avPlayerActive: request.prepareLocalAVPlayerRemux,
            mountIsOnDevice: request.prepareLocalAVPlayerRemux,
            rawTorrent: requiresTorrentPreparation,
            dolbyVision: isDolbyVision,
            dolbyVisionRemuxEligible: isDolbyVision
                && PlayerEngineRouter.shouldDVRemux(url: url),
            plainRemuxEligible: !isDolbyVision
                && PlayerEngineRouter.shouldPlainRemux(url: url)
        )
        var mediaRequest = URLRequest(url: url)
        mediaRequest.setValue("bytes=0-8388607", forHTTPHeaderField: "Range")
        for (name, value) in best.requestHeaders ?? [:] where name.lowercased() != "range" {
            mediaRequest.setValue(value, forHTTPHeaderField: name)
        }
        mediaRequest.timeoutInterval = max(
            1,
            preparationDeadline - ProcessInfo.processInfo.systemUptime
        )
        let mediaRequestSnapshot = mediaRequest
        let warmResult: BoundedRangeWarmup.Result?
        if VortXPreparedRemuxCallerPolicy.transportWarmPath(
            preparedMode: preparedMode
        ) == .prefixRange {
            warmResult = await BoundedPreloadWorkPool.valueBeforeDeadline(preparationDeadline) {
                try? await BoundedRangeWarmup.fetch(mediaRequestSnapshot, limit: 8 * 1_024 * 1_024)
            } ?? nil
        } else {
            warmResult = nil
        }
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else { return nil }
        if requiresTorrentPreparation, warmResult == nil { return nil }

        let pm = PlaybackMeta(libraryId: meta.id, videoId: v.id, type: "series",
                              name: meta.name, poster: v.thumbnail ?? meta.poster,
                              season: v.season, episode: v.episode)
        let title = "\(meta.name)  ·  S\(v.season ?? season)E\(v.episodeNumber)"
        let resolvedResume = await BoundedPreloadWorkPool.valueBeforeDeadline(preparationDeadline) {
            await localResume(pm)
        } ?? 0
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else { return nil }
        // Source settlement, debrid resolution, torrent create and any bounded range warm-up above all belong
        // to the 34-second attempt. A selected direct/debrid local-AVPlayer remux is different: it may wait
        // behind the current episode's single producer until credits, so begin it only after source work has
        // finished and do not race it against the expired source deadline.
        let preparedRemux: VortXPreparedRemuxAttachment?
        if let preparedMode {
            let owner = VortXPreparedRemuxOwnerIdentity(
                mediaID: pm.videoId,
                generation: request.preparedRemuxGeneration,
                sourceSignature: sourceSignature
            )
            if let handle = await AVPlayerEngineController.prepareRemuxTransport(
                input: url,
                headers: best.requestHeaders,
                mode: preparedMode,
                startAtSeconds: request.resumeOnNext ? resolvedResume : 0,
                ownerIdentity: owner,
                initialAudioLanguages: PlayerAutomaticCaptionChoice.preparedAudio(pm, episodeAudio: choice.audioLanguage)
            ) {
                preparedRemux = VortXPreparedRemuxAttachment(
                    handle: handle,
                    ownerIdentity: owner
                )
            } else {
                preparedRemux = nil
            }
        } else {
            preparedRemux = nil
        }
        guard !Task.isCancelled, SeriesSourceSticky.admits(choice) else {
            preparedRemux?.abandon(reason: "iOS preparation cancelled after transport readiness")
            return nil
        }
        DiagnosticsLog.log(
            "binge",
            "next prepare resolved target=\(VXProbeRedaction.identityToken(videoId)) settlement=\(String(describing: auxiliary.settlement)) groups=\(displayGroups.count) desiredAudio=\(choice.audioLanguage ?? "unknown") wantedAddon=\(VXProbeRedaction.identityToken(choice.addon ?? "")) wantedRelease=\(VXProbeRedaction.identityToken(choice.bingeGroup ?? "")) candidate=\(selected.index) warmBytes=\(warmResult?.byteCount ?? 0)"
        )
        retainTorrentLease = true
        return PlayerEpisodeStream(
            stream: best, url: url, meta: pm, title: title, resume: resolvedResume,
            debridRef: ref, engineAddonBase: iOSEngineAddonBase(for: best, in: displayGroups),
            preparationRequest: request,
            torrentPreparationLease: torrentLease,
            preparedRemux: preparedRemux
        )
    }

    private struct WarmAuxiliarySnapshot {
        let torbox: [CoreStream]
        let sourceIndex: [CoreStream]
        let mediaServers: [CoreStreamSourceGroup]
        let settlement: SourceSettlementDecision
    }

    /// Wait for every registered auxiliary contributor for the warm target. A legitimate empty or error is
    /// terminal; only a truly hung generation consumes the shared twenty-second ceiling.
    @MainActor
    private func awaitWarmAuxiliarySettlement(
        target: SourceIndexIdentity.TargetResolution,
        mediaTarget: SourceIndexIdentity.MediaServerTarget?,
        deadline: TimeInterval
    ) async -> WarmAuxiliarySnapshot {
        var decision: SourceSettlementDecision = .waiting
        repeat {
            decision = SourceSettlementPolicy.decide(
                raw: .terminal,
                auxiliary: [
                    preloadTorboxSearch.settlementState(for: target),
                    preloadSourceIndex.settlementState(for: target),
                    preloadMediaServers.settlementState(for: mediaTarget),
                ],
                deadlineExpired: ProcessInfo.processInfo.systemUptime >= deadline
            )
            if decision.isSettled { break }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                break
            }
        } while !Task.isCancelled

        return WarmAuxiliarySnapshot(
            torbox: SourceIndexIdentity.mergeAuthorization(
                published: preloadTorboxSearch.publishedTarget, page: target
            ) != nil
                ? preloadTorboxSearch.streams : [],
            sourceIndex: SourceIndexIdentity.mergeAuthorization(
                published: preloadSourceIndex.publishedTarget, page: target
            ) != nil
                ? preloadSourceIndex.streams : [],
            mediaServers: SourceIndexIdentity.mediaServerMergeAuthorization(
                published: preloadMediaServers.publishedTarget, page: mediaTarget
            ) != nil
                ? preloadMediaServers.settledGroups : [],
            settlement: decision
        )
    }
    */
}

// MARK: - iOS / macOS presentation helpers
//
// `ProgressStripe`, `RailHeader`, and the tvOS stream-label live in SourcesTV (tvOS-only), so the
// touch/Mac detail page brings its own small copies built from the shared Theme tokens, keeping the
// same visual language without depending on the tvOS-only target.

/// Section header: a small ember eyebrow over the section title (mirrors tvOS RailHeader).
struct iOSRailHeader: View {
    // Optional so every detail section can share this component (S9): sections with a natural kicker
    // (Episodes "N episodes", More Like This "Similar Series", Sources) pass one; sections without one
    // (Cast & Crew, Where to Watch) omit it and render title-only, rather than fabricating filler copy.
    var eyebrow: String? = nil
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let eyebrow {
                Text(verbatim: eyebrow.addonDisplayText.uppercased())
                    .font(Theme.Typography.eyebrow).tracking(1.5)
                    .foregroundStyle(Theme.Palette.accent)
            }
            Text(verbatim: title.addonDisplayText)
                .accessibilityAddTraits(.isHeader)
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A thin resume-progress bar (twin of the tvOS `ProgressStripe`, which lives in the tvOS-only
/// SourcesTV target). Sits under an episode thumbnail or the series Resume button.
private struct iOSProgressStripe: View {
    let value: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.black.opacity(0.55))
                Capsule().fill(Theme.Palette.accent)
                    .frame(width: max(4, geo.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 5)
    }
}

/// One episode still, decoded through the shared `PosterImageLoader` (bounded concurrency, dedicated URLCache,
/// off-main ImageIO downsample) instead of `AsyncImage`. Add-ons commonly serve 780x439 stills; `AsyncImage`
/// decodes and retains all of that behind a 132x74 frame, so a long season's worth of rows held megabytes of
/// pixels nobody could see (FAIL-260804-09). Twin of the tvOS `EpisodeThumbImage`, sized for this surface: a
/// warm-cache peek so a revisit never flashes blank, a glyph placeholder while it loads, and a `.task(id:)` load.
private struct iOSEpisodeThumbImage: View {
    let url: String?
    var fallbackURLs: [String?] = []
    private var candidates: [String] { ArtworkFallbackPolicy.candidates([url] + fallbackURLs) }

    /// ~300 px for a 132 pt-wide still: past 2x on every phone and iPad, and a fraction of the raw asset's
    /// pixels. Only what is drawn stays resident.
    private static let maxPixel: CGFloat = 300

    private var warmCache: VXPosterImage? {
        for candidate in candidates {
            if let parsed = URL(string: candidate),
               let cached = PosterImageLoader.cached(parsed, maxPixel: Self.maxPixel) { return cached }
        }
        return nil
    }

    @State private var image: VXPosterImage?
    @State private var imageRequest: [String] = []

    var body: some View {
        Group {
            if let img = (imageRequest == candidates ? image : nil) ?? warmCache {
                imageView(img).resizable().aspectRatio(contentMode: .fill)
            } else {
                Theme.Palette.surface2.overlay(
                    Image(systemName: "play.rectangle.fill").font(.title2)
                        .foregroundStyle(Theme.Palette.textTertiary))
            }
        }
        .task(id: candidates) {
            let request = candidates
            image = nil
            imageRequest = request
            let loaded = await ArtworkFallbackPolicy.firstAvailable(request) {
                await PosterImageLoader.load($0, maxPixel: Self.maxPixel)
            }
            guard !Task.isCancelled, imageRequest == request else { return }
            image = loaded
        }
    }

    private func imageView(_ img: VXPosterImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }
}

/// The grouped, filterable source list for the touch / Mac detail page, the twin of tvOS
/// `CoreStreamList`. Instead of a flat list of potentially thousands of streams, it offers:
///   • a **Watch in <quality>** primary button (best ranked source) + a **Quality** picker
///     (resolution tier → flavour variants, the same two-level model tvOS uses),
///   • an **All sources** toggle that reveals the full ranked list on demand,
///   • per-add-on **filter chips**, and
///   • the streams grouped under **collapsible per-add-on headers**, styled with Theme surface
///     cards, so reaching one add-on never means scrolling past every other add-on's sources.
///
/// It owns its own filter / collapse / picker UI state and plays a chosen source through the `play`
/// closure handed in by `iOSDetailView` (which resolves resume + presents the native player).
/// A stable-identity source row: a content id (`CoreStream.id`) plus an occurrence index disambiguates
/// duplicate streams that share the same id, so the ~4/sec republish keeps each row's identity stable (Lazy
/// diffing no longer reshuffles the list). Built bounded to the render window, so the per-row string work stays
/// capped no matter how many thousand sources a title returns.
private typealias SourceRow = SourceQuickFilterPolicy.Row

/// One add-on section in the windowed render plan: the group (for its header) plus only the rows that fit the
/// shared render budget. A collapsed group carries an empty `rows` (its header still shows the full count).
private struct WindowedGroup: Identifiable { let id: String; let group: CoreStreamSourceGroup; let rows: [SourceRow] }

private enum CinemaSourceJumpKey: EnvironmentKey {
    static var defaultValue: ((String) -> Void)? { nil }
}

/// Only the visibility threshold crosses the scroll boundary. Scrolling a long list must
/// not publish a new offset into the detail page or register a reader on every row.
private struct SourceReturnVisibility: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

private struct SourceReturnToTop: ViewModifier {
    static let viewport = "cinema-source-viewport"
    static let controls = "cinema-source-controls"
    @Environment(\.cinemaSourceJump) private var jump
    @State private var visible = false

    static func alignment(for anchor: String, height: CGFloat) -> UnitPoint {
        #if os(macOS)
        // Leave room for the floating Mac Back button above the Sources heading.
        if anchor == controls { return UnitPoint(x: 0.5, y: min(1, 64 / max(1, height))) }
        #endif
        return .top
    }

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: Self.viewport)
            .onPreferenceChange(SourceReturnVisibility.self) { visible = $0 }
            .overlay(alignment: .bottomTrailing) {
                if visible, let jump {
                    Button { jump(Self.controls) } label: {
                        Label("Back to top", systemImage: "arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .padding(.horizontal, Theme.Space.md)
                            .frame(minHeight: 46)
                            .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.pillFillAlpha, shadow: .disc)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Returns to the source controls and filters.")
                    .padding(Theme.Space.md)
                }
            }
    }
}

private extension EnvironmentValues {
    var cinemaSourceJump: ((String) -> Void)? {
        get { self[CinemaSourceJumpKey.self] }
        set { self[CinemaSourceJumpKey.self] = newValue }
    }
}

/// Detail-local counterpart to `RowFocusStyle`: it preserves the same focus/hover ring and motion
/// response while giving Cinema's source rows the profile-tinted contained glass used by Library.
private struct iOSSourceRowFocusStyle: ButtonStyle {
    let reduceTransparency: Bool
    let highContrast: Bool

    func makeBody(configuration: Configuration) -> some View {
        iOSSourceRowFocusContent(configuration: configuration,
                                 reduceTransparency: reduceTransparency,
                                 highContrast: highContrast)
    }
}

private struct iOSSourceRowFocusContent: View {
    let configuration: ButtonStyle.Configuration
    let reduceTransparency: Bool
    let highContrast: Bool
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var isHovered = false
    #endif

    var body: some View {
        #if os(macOS)
        let active = focused || isHovered
        #else
        let active = focused
        #endif
        let label = configuration.label
            .environment(\.sourceBadgeHighlighted, active)
            .vortxSourceGlass(
                in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                forceOpaque: reduceTransparency || highContrast)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.Palette.accent, lineWidth: active ? 3 : 0)
                    .allowsHitTesting(false)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .scaleEffect(active && !reduceMotion ? 1.015 : (configuration.isPressed ? 0.99 : 1))
            .shadow(color: active ? Theme.Palette.accent.opacity(0.28) : .clear, radius: 22, y: 10)
            .animation(reduceMotion ? nil : Theme.Motion.focus, value: active)
        #if os(macOS)
        return label.onHover { isHovered = $0 }
        #else
        return label
        #endif
    }
}

/// Keep live counts in small, visibility-gated views. A progress tick can change the
/// label without rebuilding the sorted window or replacing a row under the pointer.
private struct SourceLoadingLabel: View {
    enum Kind { case empty, more, best }
    let kind: Kind
    let streamID: String?
    @VisibleCore private var core

    var body: some View {
        let progress = streamID.map { core.streamLoadProgress(forStreamId: $0) } ?? core.streamLoadProgress()
        switch kind {
        case .empty:
            iOSLoadingRow(text: progress.total > 0
                          ? String(localized: "Finding sources…  \(progress.loaded)/\(progress.total)")
                          : String(localized: "Finding sources…"))
        case .more:
            if progress.total > 0 {
                Text("Still finding more · \(progress.loaded)/\(progress.total) add-ons")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
        case .best:
            Text(progress.total > 0 ? String(localized: "Finding best…  \(progress.loaded)/\(progress.total)") :
                 String(localized: "Finding best…"))
        }
    }
}

/// Give the lazy stack one predictable child per stable source ID. Expensive URL,
/// availability and pin checks belong to a realised row, never the whole window.
private struct SourceRowContent<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

struct iOSSourceList: View {
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    @Environment(\.manualEpisodeSourceID) private var manualEpisodeSourceID
    @Environment(\.cinemaSourceJump) private var jumpToSource
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
    let groups: [CoreStreamSourceGroup]
    let sourceRows: [SourceQuickFilterPolicy.Group]
    let sourceAddonIDs: [String]
    var sourceReasons: SourceExplanations? = nil
    let progressStreamID: String?
    var libraryModel: SourceListModel? = nil
    /// The resolved movie, episode, or live identity used for library scope and Infuse filename metadata.
    var playbackMeta: PlaybackMeta? = nil
    let handoffRoute: SourcePlayerChoicePolicy.HandoffRoute
    let handoffRouteIsCurrent: @MainActor (SourcePlayerChoicePolicy.HandoffRoute) -> Bool
    var liveHandoffIsCurrent: (@MainActor (CoreStream, SourceOrigin) -> Bool)? = nil
    /// Per-add-on resolution state, used ONLY to explain an empty result: an add-on that errored
    /// (fetch/timeout/TLS) is surfaced distinctly from one that returned nothing. Empty by default.
    var states: [CoreBridge.StreamAddonState] = []
    var sourcesSettled = false                         // complete contributor set or explicit bounded deadline
    var earlyWatchGeneration: Int? = nil
    var watchPreparation: PlaybackPreparationState.Step? = nil
    var continuity: String? = nil                       // remembered quality signature → same-quality Watch-in pick
    var pinContext: SourcePinContext? = nil             // title context for the per-row pin source menu/badge (#15)
    /// Raw-torrent infoHashes the user's debrid account has cached, lowercased, for the per-row "Cached"
    /// chip. Empty by default (no key / not yet checked) → no badges, identical to today.
    var cachedHashes: Set<String> = []
    var checkedSwarms: [String: Int] = [:]
    /// nzb links whose TorBox usenet download is confirmed cached, for the per-row ⚡ on USENET rows. Empty
    /// by default (no TorBox key / not yet checked) → no usenet badges, identical to today.
    var cachedUsenetURLs: Set<String> = []
    /// Episode lists must never synthesize the legacy hash-only `/0` torrent URL.
    var isEpisode = false
    /// Captured UI capability only; the owner rechecks its exact semantic target and credentials at tap.
    var unresolvedEpisodeResolutionAvailable = false
    /// The movie path needs an own configured resolver; episode calls additionally provide semantic authority.
    var unresolvedTorrentResolutionAvailable = false
    /// When false, the primary Watch / Quality / All-sources control bar is hidden and the grouped list is
    /// shown directly. The MOVIE detail page passes false because its hero already shows Watch + Quality +
    /// a "Sources" scroll button (rendering both looked like duplicate controls). The episode + live pages
    /// keep the default true; there the control bar is the only primary action.
    var showsPrimaryControls = true
    /// Episode detail on phones places Play at the hero seam; selectors and source controls remain here.
    var showsPrimaryPlayButton = true
    var retryServerSelection: UUID? = nil
    let play: (CoreStream, URL) -> Void
    /// In-app resolver-only action. No invented URL, external handoff or download authority is supplied.
    var playUnresolvedSource: ((CoreStream, SourceOrigin?, PlayerEngineRouter.Override?) -> Void)? = nil
    /// Explicit rows carry their real group identity through asynchronous resolution, never guessed from URL.
    var playWithAddon: ((CoreStream, URL, SourceOrigin, PlayerEngineRouter.Override?) -> Void)? = nil
    /// Explicit one-launch engine route from a source-row context menu. Optional for compatibility with
    /// narrow callers; normal taps continue through `play` and inherit the visible session picker.
    var playWithEngine: ((CoreStream, URL, PlayerEngineRouter.Override) -> Void)? = nil
    var playPrivately: (@MainActor (PrivatePlaybackSession) -> Bool)? = nil
    /// An external player cannot retain a native-only episode-offer receipt. Ordinary
    /// source routes keep their existing handoff; offered episodes use guarded in-app play.
    var allowsExternalHandoff = true
    var launchEnginePreference: PlayerEngineRouter.Override? = nil
    var onLaunchEnginePreferenceChange: ((PlayerEngineRouter.Override?) -> Void)? = nil
    /// AUTO single-resolve for the primary "Watch in <quality>" button's FALLBACK (used only when
    /// `playBest` is nil): the ranked-best source played as an AUTO pick, so the player may hop normally on
    /// a start-timeout. Distinct from `play` (a per-row / quality tap), which is an EXPLICIT choice the
    /// player honors in place. Defaults to `play` when the caller doesn't wire an auto variant.
    var playAuto: ((CoreStream, URL) -> Void)? = nil
    /// Watch passes the ranked group and label together so the chosen source can be verified.
    var playBest: (([CoreStream], CoreStream) -> Void)? = nil
    /// Ranked best playable stream, computed once off-main by SourceListModel; the control bar's Watch pick.
    /// Defaults nil so a caller that omits it keeps the Watch button hidden rather than crashing.
    var bestStream: CoreStream? = nil
    /// Resolution tiers, computed once off-main by SourceListModel; the control bar's Quality picker first level.
    /// Defaults empty so an omitting caller renders no Quality menu rather than re-ranking on every body eval.
    var resolutionTiers: [String] = []
    /// Session audio-language filter (ISO codes) + its setter, owned by the parent detail view's
    /// `SourceListModel`. Read for the menu label/highlight; written on selection. Optional so call sites
    /// that do not show the audio picker (or lack a model) simply omit them.
    var sessionAudioLanguages: [String]? = nil
    var onSessionAudioLanguageChange: (([String]?) -> Void)? = nil
    /// Offline download of a chosen source row (`#30`). Optional so call sites that don't support
    /// downloads (e.g. tvOS, where the whole feature is `#if !os(tvOS)`-gated) pass nil and no Download
    /// affordance renders. `url` is resolved by the caller EXACTLY as the play path resolves it.
    var download: ((CoreStream, URL) -> Void)? = nil
    var downloadWithAddon: ((CoreStream, URL, String) -> Void)? = nil
    /// Recheck the owner that requested this list. A later sign-in cannot authorise old sources.
    var allowsSourceDownload: ((CoreStream) -> Bool)? = nil
    var serverSource: MediaServerSource? = nil
    var serverTarget: SourceIndexIdentity.MediaServerTarget? = nil
    /// Set true by the detail page while a full-screen player (or trailer) cover is up. On macOS the detail
    /// tree stays MOUNTED behind the player (MacRootPlayerOverlay only sets opacity 0 + disabled, it does not
    /// unmount), and on tvOS the equivalent shell stays mounted too, so this hidden list keeps re-evaluating
    /// its body on every CoreBridge @Published bump. Rebuilding a 1000+ stream ranked list behind the video
    /// saturates the main thread and starves the mpv Metal surface of a layout pass (the "video stuck in a
    /// small rectangle / 30s stall" symptom). When suspended we render a same-size placeholder and skip the
    /// grouped list entirely; the view stays mounted so its filter / collapse / sort @State below survives, so
    /// closing the player restores the list exactly as it was. The caller ALSO passes `groups: []` when
    /// suspended, which skips the heavy `rankedGroups(displayGroups(...))` argument evaluation at the call site.
    var isSuspended: Bool = false
    /// "Re-find sources": re-query the stream add-ons fresh so expired sources are replaced. Optional so a
    /// caller that does not support it (or has the RemoteConfig kill switch off) passes nil and no control
    /// renders. The caller owns the whole action (bust the per-title auxiliary caches, call
    /// `core.refindSources`, and `sourceList.beginRefresh()`); this component only surfaces the control.
    var refind: (() -> Void)? = nil
    var quickFilters = SourceQuickFilterPolicy.Selection()
    var preparingQuickFilters = false
    var onQuickFiltersChange: (@MainActor (SourceQuickFilterPolicy.Selection) -> Void)? = nil
    var onManualBest: (@MainActor (Bool) -> Void)? = nil
    var onShortlist: (@MainActor () -> Void)? = nil

    #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
    private struct RepairChoice: Identifiable {
        let id = UUID()
        let grant: UsenetRepairAccess.Grant
        let current: ProtectedNzbControl.Current
        let origin: SourceOrigin
        let stream: CoreStream
        let meta: PlaybackMeta
        let link: String
        let selection: UsenetNodeClient.Selection
    }
    @State private var repairChoice: RepairChoice?

    private func repairChoice(for stream: CoreStream, origin: SourceOrigin) -> RepairChoice? {
        guard !isSuspended, stream.isUsenet, stream.infoHash == nil, stream.externalUrl == nil,
              stream.ytId == nil, stream.vortxProvider == nil, stream.servers?.isEmpty != false,
              let grant = UsenetRepairAccess.shared.grant, UsenetRepairAccess.shared.accepts(grant),
              let base = origin.engineBase, UsenetDownloadRepair.validLink(base),
              !ProfileStore.shared.isAddonDisabledForActive(base: base),
              let meta = playbackMeta, !meta.libraryId.isEmpty, !meta.videoId.isEmpty,
              allowsSourceDownload?(stream) == true else { return nil }
        guard let link = UsenetDownloadRepair.singleRepairLink(singular: stream.nzbUrl, plural: stream.nzbUrls) else { return nil }
        var file = UsenetNodeClient.Selection(fileIdx: stream.fileIdx, fileMustInclude: stream.fileMustInclude)
        if isEpisode {
            guard meta.type == "series", let season = meta.season, let episode = meta.episode else { return nil }
            file.episode = .init(season: season, episode: episode)
        } else if meta.type != "movie" { return nil }
        let core = CoreBridge.shared
        guard UsenetDownloadRepair.validSelection(file),
              let selected = core.captureNativeUsenetSelection(libraryID: meta.libraryId, type: meta.type,
                                                              episodeID: isEpisode ? meta.videoId : nil),
              let current = UsenetViewerFence.captureSource(epoch: core.streamsEpoch, events: core.streamsEpochPublisher,
                  installed: core.$addons.map { rows in
                      rows.lazy.filter { $0.transportUrl == base }.prefix(2).count == 1
                  }.eraseToAnyPublisher(), selection: selected) else { return nil }
        return RepairChoice(grant: grant, current: current, origin: origin, stream: stream, meta: meta,
                            link: link, selection: file)
    }

    private func isSelected(_ choice: RepairChoice) -> Bool {
        !isSuspended && choice.meta == playbackMeta && download != nil && allowsSourceDownload?(choice.stream) == true
            && choice.current() && UsenetRepairAccess.shared.accepts(choice.grant)
            && SourceOrigin.current(for: choice.stream, clicked: choice.origin, groups: groups) != nil
    }
    #endif

    @FocusState private var sourceSearchFocused: Bool
    @StateObject private var cloudSession = CloudSourceSession()
    private var libraryOrder: CloudSourceOrder? { cloudSession.activeOrder }
    @State private var sourceFilter: String? = nil      // Exact group ID; nil = all add-ons.
    @State private var selectedSourceAddon: String? = nil
    /// The tab (All = 0) the add-on row's ‹ › buttons last scrolled to the leading edge.
    @State private var addonStripStart = 0
    @State private var showAllSources = false           // the full ranked list is revealed on demand
    // Render only the top N ranked rows across the expanded groups; a popular title returns 4000+ sources and
    // reassigning row identity ~4x/sec starved diffing. "Show more" grows the window by a step. Ranking +
    // auto-pick still run over the FULL list (see controlBar); this caps RENDERING only.
    @State private var sourceWindow = SourceResultWindow()
    private static let sourceWindowInitial = 100
    private static let sourceWindowStep = 100
    /// Rows whose per-row download was tapped this session (keyed by playable URL), so the icon flips to
    /// a check and disables; the tap used to give ZERO feedback, reading as "does nothing" (#21).
    @State private var queuedDownloads: Set<String> = []
    @State private var collapsed: Set<String> = []      // per-add-on sections the user folded away
    @State private var qualityTier: String? = nil       // second-level quality sheet (a resolution tier)
    @State private var sortMode: SourceSort = .addon     // how the rows within each add-on are ordered
    @State private var sourceHandoff = SourcePlayerChoicePolicy.Handoff()
    @State private var privateOffer: PrivatePlaybackOffer?
    @State private var externalPlayerTargets: [ExternalPlayer.Target] = []
    @State private var externalPlayerErrorMessage = ""
    @State private var showExternalPlayerError = false
    @ObservedObject private var pinStore = SourcePinStore.shared   // re-render rows when a pin is added/removed (#15)

    /// Local to this source list. Watch and Quality retain their own ranking.
    enum SourceSort: String, CaseIterable, Identifiable {
        case addon = "Add-on", best = "Best", size = "Size", seeders = "Seeders"
        var id: String { rawValue }
    }

    /// The streams of `group`, reordered by the active sort. Best leaves the engine ranking intact;
    /// Size and Seeders sort descending with unknown values sinking to the bottom (sizeForSort 0,
    /// seedersForSort -1), so direct/debrid links don't outrank real torrents in a Seeders sort.
    private func sortedStreams(_ group: SourceQuickFilterPolicy.Group) -> [SourceRow] {
        let sorted: [SourceRow]
        switch sortMode {
        case .addon:   sorted = group.addonRows
        case .best:    sorted = group.rows
        case .size:    sorted = stableDescendingStreams(group.rows, key: { StreamRanking.sizeForSort($0.stream) })
        case .seeders: sorted = stableDescendingStreams(group.rows, key: { StreamRanking.seedersForSort($0.stream) })
        }
        return libraryOrder?.promoted(sorted, id: \.id) ?? sorted
    }

    /// Parse each comparison key once, keeping the ranked input order for equal keys. The group can
    /// contain thousands of streams even though only its first window of rows is rendered.
    private func stableDescendingStreams<Key: Comparable>(
        _ streams: [SourceRow], key: (SourceRow) -> Key
    ) -> [SourceRow] {
        let keyed: [(index: Int, stream: SourceRow, key: Key)] = streams.enumerated().map {
            (index: $0.offset, stream: $0.element, key: key($0.element))
        }
        let sorted = keyed.sorted { $0.key == $1.key ? $0.index < $1.index : $0.key > $1.key }
        return sorted.map { $0.stream }
    }

    private var streamCount: Int { groups.reduce(0) { $0 + $1.streams.count } }
    // Still loading unless every add-on answered, OR the settle timeout fired, which flips a hung
    // resolution to the real "No sources found" state instead of an endless spinner.
    private var loading: Bool { !sourcesSettled }
    private var visibleGroups: [SourceQuickFilterPolicy.Group] {
        sourceRows.filter { sourceFilter == nil || $0.group.id == sourceFilter }
    }

    /// Windowed render plan for the grouped list: share the initial budget between expanded groups,
    /// then honor individual requests for more. A collapsed group emits its header but no rows and spends
    /// nothing. Rows carry a stable content id (SourceRow), and the build is bounded to the budget, so the
    /// per-row string work stays capped. `expandable` is the count of rows that COULD still render (visible +
    /// not collapsed), so "Show more" is offered only when growing the window actually reveals more rows.
    private var windowedPlan: (groups: [WindowedGroup], shown: Int, expandable: Int) {
        let groups = visibleGroups
        let takes = sourceWindow.takes(groups.map { ($0.group.id, collapsed.contains($0.group.id) ? nil : $0.rows.count) },
                                       limit: Self.sourceWindowInitial)
        var shown = 0
        var expandable = 0
        var out: [WindowedGroup] = []
        for (display, take) in zip(groups, takes) {
            let group = display.group
            guard let take else {
                out.append(WindowedGroup(id: group.id, group: group, rows: []))
                continue
            }
            expandable += group.streams.count
            // Keep every header, but do no per-stream parsing/sorting once this group's row budget is zero.
            let rows = take > 0 ? Array(sortedStreams(display).prefix(take)) : []
            out.append(WindowedGroup(id: group.id, group: group, rows: rows))
            shown += rows.count
        }
        return (out, shown, expandable)
    }

    private func resetSourceWindow() {
        sourceWindow = SourceResultWindow()
    }

    /// Empty result, told apart by CAUSE. If one or more add-ons actually ERRORED (fetch / timeout /
    /// TLS), name them and show the reason instead of the misleading generic "returned nothing"; this
    /// is what surfaces, on-device, WHY a title finds no links (e.g. an iOS-only stream-fetch failure).
    @ViewBuilder private var emptyState: some View {
        let errored = states.filter { $0.error != nil }
        // Stream add-ons that ANSWERED (not still loading) without an error: either genuinely had
        // nothing (ready == 0) or returned streams that the current filter (e.g. direct-links-only)
        // removed. Naming them tells the user the add-ons WERE queried and came back empty, which is
        // the actionable case (add-on offline / config expired) vs StremioX not asking at all.
        let answeredEmpty = states.filter { $0.error == nil && !$0.loading }
        if !errored.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                iOSEmptyRow(text: String(localized: "\(errored.count) add-ons couldn't be reached for this title:"))
                ForEach(errored) { s in addonReasonRow(s.name, s.error ?? String(localized: "error")) }
            }
        } else if !answeredEmpty.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                iOSEmptyRow(text: String(localized: "Your stream add-ons returned no sources for this title:"))
                ForEach(answeredEmpty) { s in
                    addonReasonRow(s.name, s.ready > 0 ? String(localized: "\(s.ready) found, hidden by your filters") :
                                   String(localized: "no results"))
                }
                Text("If this title should have sources, the add-on may be offline or its config expired. Try another stream add-on.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Space.md)
            }
        } else {
            // Reached "no sources" with NO add-on having produced any stream state, so no STREAM add-on
            // was even queried (only catalog/metadata add-ons are active). This is the real "no links"
            // cause: a stream add-on is missing, or the engine dropped it (e.g. lost after a force-quit).
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                iOSEmptyRow(text: String(localized: "No stream add-ons responded for this title."))
                Text("Check Add-ons for one that lists \"Streams\" (not just Catalogs or Metadata). If you recently force-quit the app, reopen it so your add-ons reload, or re-add a stream add-on.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Space.md)
            }
        }
    }

    /// One "add-on name: reason" line in the empty state (errored or answered-empty).
    private func addonReasonRow(_ name: String, _ reason: String) -> some View {
        Text("\(name.addonDisplayText): \(reason)")
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.Space.md)
    }

    /// Add-ons whose stream request FAILED (fetch/timeout/TLS/ATS), the actionable transport failures.
    private var erroredAddons: [CoreBridge.StreamAddonState] { states.filter { $0.error != nil } }
    /// Add-ons that answered with no streams (queried, genuinely empty), distinct from "not queried".
    private var emptyAddons: [CoreBridge.StreamAddonState] {
        states.filter { $0.error == nil && !$0.loading && $0.ready == 0 }
    }

    /// Below a NON-empty source list, account for the add-ons that produced nothing, so a title that
    /// shows only a couple of add-ons doesn't read as "StremioX didn't ask the rest". Errored add-ons
    /// are named with their reason (the actionable case, e.g. an iOS-only stream-fetch failure); the
    /// rest that came back empty are summarised. This is the on-device evidence for "movies only show
    /// a few add-ons": errored → transport/dispatch issue, empty → the add-on genuinely had nothing.
    @ViewBuilder private var unresolvedFooter: some View {
        if !loading, !erroredAddons.isEmpty || !emptyAddons.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if !erroredAddons.isEmpty {
                    iOSEmptyRow(text: String(localized: "\(erroredAddons.count) add-ons couldn't be reached:"))
                    ForEach(erroredAddons) { addonReasonRow($0.name, $0.error ?? String(localized: "couldn't be reached")) }
                }
                if !emptyAddons.isEmpty {
                    Text(String(localized: "\(emptyAddons.count) other add-ons returned no sources for this title."))
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.Space.md)
                }
            }
            .padding(.top, Theme.Space.xs)
        }
    }

    var body: some View {
        // While a player/trailer cover is up, the detail page stays mounted behind it (macOS overlay +
        // tvOS shell), so this body re-evaluates on every engine bump. Skip the whole grouped list and hold
        // a placeholder of a similar height so scroll position is roughly preserved. The view stays mounted,
        // so the @State (filter / collapse / sort / queuedDownloads) survives and the list restores on close.
        if isSuspended {
            return AnyView(Color.clear.frame(height: 1))
        }
        return AnyView(sourceListBody
            .preference(key: DetailTrailerCoverKey.self, value: coversDetailTrailer)
            .privatePlaybackPrompt($privateOffer))
    }

    private var coversDetailTrailer: Bool {
        #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
        if repairChoice != nil { return true }
        #endif
        return privateOffer != nil || showExternalPlayerError
    }

    /// "Re-find sources" control: re-query the add-ons fresh so expired sources are replaced. Rendered by
    /// the Sources header and in the empty/error state; only present when the caller wired `refind`.
    @ViewBuilder private func refindControl(_ action: @escaping () -> Void) -> some View {
        Button { action() } label: {
            Label("Re-find sources", systemImage: "arrow.clockwise")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.accent)
        }
        .buttonStyle(.plain)
    }

    /// Search the full display projection, including rows beyond the render window.
    private func sourceSearchField(change: @escaping @MainActor (SourceQuickFilterPolicy.Selection) -> Void) -> some View {
        let count = visibleGroups.reduce(0) { $0 + $1.rows.count }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .accessibilityHidden(true)
                TextField("Search sources", text: Binding(
                    get: { quickFilters.search.text },
                    set: { change(quickFilters.searching($0)) }))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($sourceSearchFocused)
                    .submitLabel(.search)
                    .onSubmit { sourceSearchFocused = false }
                    .accessibilityLabel("Search sources")
                if !quickFilters.search.text.isEmpty {
                    Button {
                        change(quickFilters.searching(""))
                        sourceSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, Theme.Space.md)
            .vortxSourceGlass(in: Capsule())
            .overlay {
                Capsule().strokeBorder(Theme.Palette.accent, lineWidth: sourceSearchFocused ? 2 : 0)
                    .allowsHitTesting(false)
            }
            Group {
                if showSourceExplanations {
                    Text("Sources · \(count) of \(streamCount) · Every word must match the add-on, release or format.")
                } else {
                    Text("Sources · \(count) of \(streamCount)")
                }
            }
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if showSourceExplanations, quickFilters.search.isActive {
                Text(verbatim: quickFilters.search.explanation)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var sourceListBody: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .bottom, spacing: Theme.Space.sm) {
                iOSRailHeader(eyebrow: eyebrow, title: String(localized: "Sources"))
                if let refind { refindControl(refind) }
            }
            .id(SourceReturnToTop.controls)

            if !isSuspended, let playbackMeta, let onShortlist, !LiveTypes.contains(playbackMeta.type) {
                SourceProviderRetryControls(title: playbackMeta.libraryId, episode: progressStreamID) {
                    guard !isSuspended, handoffRouteIsCurrent(handoffRoute) else { return false }
                    sourceHandoff.retire()
                    onShortlist()
                    return true
                }
            }

            if groups.isEmpty {
                if loading {
                    SourceLoadingLabel(kind: .empty, streamID: progressStreamID)
                } else {
                    emptyState
                    if let refind {
                        refindControl(refind)
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.top, Theme.Space.xs)
                    }
                }
            } else {
                // Singularity renders INLINE ONLY: its merged group flows through the ranked list like
                // any add-on, sortable with the user's sort (owner decision; the old pinned duplicate
                // section above the list was removed on both platforms).
                if showsPrimaryControls { controlBar }
                if loading { SourceLoadingLabel(kind: .more, streamID: progressStreamID) }
                // Reveal the grouped list on demand (All-sources toggle) OR always when the control bar is
                // hidden; otherwise the movie rail would be empty, since the toggle lives in that bar.
                if showAllSources || !showsPrimaryControls {
                    if groups.count > 1 { sourceAddonTabs }
                    if let onQuickFiltersChange {
                        sourceSearchField(change: onQuickFiltersChange)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.Space.sm) {
                                if let libraryModel, let playbackMeta {
                                    if let onShortlist {
                                        SourceShortlistControl(model: libraryModel, meta: playbackMeta, filter: sourceFilter,
                                            onManual: {
                                                sourceHandoff.retire()
                                                onShortlist()
                                            }, current: {
                                                !isSuspended && handoffRouteIsCurrent(handoffRoute)
                                            }, play: { stream, url, origin in
                                                playSourceRow(stream, url, origin: origin)
                                            })
                                    }
                                    if sortMode == .addon {
                                        NZBOrderControl(model: libraryModel, filter: sourceFilter) {
                                            cloudSession.clear()
                                            resetSourceWindow()
                                        }
                                    }
                                    CloudSourceOrderControl(session: cloudSession, sourceList: libraryModel,
                                        meta: playbackMeta, isEpisode: isEpisode, filter: sourceFilter)
                                }
                                SourceQuickFilterControls(selection: quickFilters, change: onQuickFiltersChange)
                                if let meta = playbackMeta, !LiveTypes.contains(meta.type) {
                                    SourceWaitingFilterControls(groups: visibleGroups, selection: quickFilters,
                                                                apply: onQuickFiltersChange)
                                    SourceFileComparisonControls(groups: visibleGroups, selection: quickFilters,
                                                                 compare: onQuickFiltersChange)
                                }
                            }
                            .padding(.vertical, Theme.Space.xs)
                        }
                        SourceQuickFilterHelp(pinContext: pinContext, groups: visibleGroups, hasSourceMenu: { stream in
                            stream.playableURL(isEpisode: isEpisode) != nil || canResolveWithoutURL(stream)
                        })
                    }
                    sortBar
                    if preparingQuickFilters {
                        ProgressView("Finding sources…")
                    } else if visibleGroups.isEmpty {
                        Text("No sources match these list filters.")
                            .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                        Button("Reset list filters") {
                            onQuickFiltersChange?(.init())
                            selectSourceAddon(nil)
                        }
                        .buttonStyle(ChipButtonStyle())
                    } else {
                        groupedList
                    }
                    unresolvedFooter
                }
            }
        }
        // Reset the render window when the list collapses (re-expanding starts fresh at the top) or the title
        // changes (a new title must not inherit the previous one's grown window). pinContext carries the metaId,
        // so it flips on a title change even while this view stays mounted across a navigation.
        .onValueChange(of: showAllSources) { _ in if !showAllSources { resetSourceWindow() } }
        .onValueChange(of: retryServerSelection) { id in
            guard let id, let group = groups.first(where: { group in
                group.streams.contains { $0.mediaServerSelectionID == id }
            }) else { return }
            selectSourceAddon(group.id)
        }
        .onValueChange(of: pinContext) { _ in
            sortMode = .addon
            resetSourceWindow()
            sourceFilter = nil
            selectedSourceAddon = nil
            collapsed = []
        }
        .onValueChange(of: playbackMeta?.videoId) { _ in
            sortMode = .addon
            resetSourceWindow()
        }
        .onValueChange(of: sortMode) { mode in
            if libraryModel?.nzbOrder != .original { libraryModel?.nzbOrder = .original }
            onManualBest?(mode == .best)
            resetSourceWindow()
        }
        .onValueChange(of: sourceFilter) { selectedSourceAddon = $0 }
        .onValueChange(of: quickFilters) { _ in resetSourceWindow() }
        .onDisappear { sourceHandoff.disappear() }
        .onAppear {
            sourceHandoff.appear()
            if let manualEpisodeSourceID, playbackMeta?.videoId == manualEpisodeSourceID { showAllSources = true }
            if externalPlayerTargets.isEmpty {
                externalPlayerTargets = ExternalPlayer.installed
            }
            selectedSourceAddon = sourceFilter
        }
        #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
        .sheet(item: $repairChoice) { choice in
            UsenetRepairView(grant: choice.grant, link: choice.link, selection: choice.selection,
                             sourceCurrent: choice.current, selected: isSelected(choice))
        }
        #endif
        .alert("External player unavailable", isPresented: $showExternalPlayerError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(externalPlayerErrorMessage)
        }
    }

    // MARK: Controls (Watch-in-X · Quality picker · All sources)

    @ViewBuilder private var controlBar: some View {
        // Keep Play on its own row. Four competing controls in one HStack compressed labels into
        // vertical slivers on phones; the selectors now wrap at their natural sizes below it.
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            // Watch-in pick honors the remembered-quality continuity hint, so reopening a title lands
            // on the same quality it last played (same-release-group biased), matching tvOS.
            if let best = bestStream, best.playableURL(isEpisode: isEpisode) != nil || canResolveWithoutURL(best) {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if showsPrimaryPlayButton {
                    let waitingForWatch = loading && earlyWatchGeneration == nil
                    Button {
                        sourceHandoff.retire()
                        if let playBest { playBest(groups.flatMap(\.streams), best) }
                        else if let url = best.playableURL(isEpisode: isEpisode) { (playAuto ?? play)(best, url) }
                        else if canResolveWithoutURL(best) { playUnresolvedSource?(best, nil, nil) }
                    } label: {
                        if let watchPreparation {
                            HStack(spacing: Theme.Space.sm) {
                                ProgressView().tint(Theme.Palette.onAccent)
                                Text(watchPreparation.label)
                            }
                        } else if waitingForWatch {
                            HStack(spacing: Theme.Space.sm) {
                                ProgressView().tint(Theme.Palette.onAccent)
                                    #if os(macOS)
                                    .controlSize(.small)
                                    #endif
                                SourceLoadingLabel(kind: .best, streamID: progressStreamID)
                            }
                        } else {
                            // Restored 0.3.13 copy: the button names the quality of the source it plays, so
                            // "Watch in 1080p · DV" is a truthful promise about what this press plays.
                            Label("Watch in \(StreamRanking.watchLabel(best))", systemImage: "play.fill")
                        }
                    }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(waitingForWatch || watchPreparation != nil)
                    }
                    if showSourceExplanations, sourcesSettled, let reason = sourceReasons?.recommendation(best) {
                        Text(verbatim: reason)
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    FlowLayout(spacing: Theme.Space.sm) {
                        qualityMenu
                        launchPlayerMenu
                        audioLanguageMenu
                    }
                }
            }
            HStack(spacing: Theme.Space.sm) {
                Button { withAnimation { showAllSources.toggle() } } label: {
                    Label(showAllSources ? String(localized: "Hide sources") : String(localized: "All sources · \(streamCount)"),
                          systemImage: showAllSources ? "chevron.up" : "list.bullet")
                }
                .buttonStyle(ChipButtonStyle(selected: showAllSources, profileTinted: true))
                Spacer(minLength: 0)
            }
        }
    }

    /// The visible quality dropdown, two levels like tvOS: resolution tier first (4K / 1080p / 720p /
    /// Others), then the flavour variants inside it (Dolby Vision · Remux, HDR · Atmos, …). A native
    /// `Menu` with submenus is the touch / Mac idiom for the tvOS two-step `confirmationDialog`.
    @ViewBuilder private var qualityMenu: some View {
        let tiers = resolutionTiers
        if !tiers.isEmpty {
            Menu {
                ForEach(tiers, id: \.self) { tier in
                    Menu(tier) {
                        ForEach(StreamRanking.variantOptions(groups, tier: tier), id: \.stream.id) { option in
                            if let url = option.stream.playableURL(isEpisode: isEpisode) {
                                Button(option.label) { playSourceRow(option.stream, url, origin: SourceOrigin(id: option.groupID, addon: option.addon)) }
                            } else if canResolveWithoutURL(option.stream) {
                                Button(option.label) { playSourceRow(option.stream, nil, origin: SourceOrigin(id: option.groupID, addon: option.addon)) }
                            }
                        }
                    }
                }
            } label: {
                Label("Quality", systemImage: "chevron.up.chevron.down")
            }
            #if os(iOS)
            .menuStyle(.button)
            .buttonStyle(ChipButtonStyle(profileTinted: true, menu: true))
            #else
            .buttonStyle(ChipButtonStyle(profileTinted: true))
            #endif
        }
    }

    /// Session audio-language filter, one level (unlike the two-level Quality menu). "Auto" = the profile's
    /// preferred audio languages; picking a language re-ranks the list so releases carrying that audio float
    /// up. Session-scoped only: it writes `SourceListModel.sessionAudioLanguages`, never the profile pref.
    @ViewBuilder private var audioLanguageMenu: some View {
        let selected = sessionAudioLanguages?.first
        Menu {
            Button("Auto") { onSessionAudioLanguageChange?(nil) }
            ForEach(TrackPreferences.commonLanguages, id: \.id) { lang in
                Button(lang.label) { onSessionAudioLanguageChange?([lang.id]) }
            }
        } label: {
            Label(selected.flatMap { code in TrackPreferences.commonLanguages.first(where: { $0.id == code })?.label } ?? "Audio",
                  systemImage: "captions.bubble")
        }
        #if os(iOS)
        .menuStyle(.button)
        .buttonStyle(ChipButtonStyle(selected: selected != nil, profileTinted: true, menu: true))
        #else
        .buttonStyle(ChipButtonStyle(selected: selected != nil, profileTinted: true))
        #endif
    }

    /// Session-only route for the next launch from this source list. The parent owns the value, so
    /// rebuilding the list preserves it while leaving the user's persistent Settings default untouched.
    @ViewBuilder private var launchPlayerMenu: some View {
        if let onLaunchEnginePreferenceChange {
            Menu {
                Button("Auto") { onLaunchEnginePreferenceChange(nil) }
                Button("VortX Player") { onLaunchEnginePreferenceChange(.mpv) }
                Button("AVPlayer when compatible") { onLaunchEnginePreferenceChange(.avfoundation) }
                #if VORTX_AETHER_ENGINE
                if PlayerEngineRouter.aetherEngineAvailable {
                    Button("AetherEngine") { onLaunchEnginePreferenceChange(.aether) }
                }
                #endif
            } label: {
                Label(launchPlayerLabel, systemImage: "play.rectangle")
            }
            #if os(iOS)
            .menuStyle(.button)
            .buttonStyle(ChipButtonStyle(selected: launchEnginePreference != nil, profileTinted: true, menu: true))
            #else
            .buttonStyle(ChipButtonStyle(selected: launchEnginePreference != nil, profileTinted: true))
            #endif
            .accessibilityLabel("Player for next launch")
            .accessibilityHint("AVPlayer is used only for compatible sources")
        }
    }

    private var launchPlayerLabel: String {
        switch launchEnginePreference {
        case .mpv: return "VortX Player"
        case .avfoundation: return "AVPlayer when compatible"
        #if VORTX_AETHER_ENGINE
        case .aether: return "AetherEngine"
        #endif
        case .auto, .none: return "Player"
        }
    }

    // MARK: Per-add-on filter chips

    /// Add-on names are the primary Cinema source navigation, shown once, under All sources, in the accent
    /// tab style. Selecting one narrows the same grouped list, so the chosen add-on becomes the first visible
    /// card without a second scroll container or any change to stream identity / ranking. The ‹ › buttons
    /// scroll the row a few names at a time, since a mouse cannot swipe it the way a trackpad can.
    private var addonTabGroups: [CoreStreamSourceGroup] {
        SourceQuickFilterPolicy.inAddonOrder(groups, order: sourceAddonIDs)
    }

    private var sourceAddonTabs: some View {
        ScrollViewReader { proxy in
            HStack(spacing: Theme.Space.xs) {
                sourceAddonScrollButton(forward: false, proxy: proxy)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.sm) {
                        sourceAddonTab(title: String(localized: "All"), count: streamCount, selected: selectedSourceAddon == nil) {
                            selectSourceAddon(nil)
                        }
                        .id(SourceAddonTabAnchor.all)
                        ForEach(addonTabGroups) { group in
                            sourceAddonTab(title: group.addon, count: group.streams.count,
                                           selected: selectedSourceAddon == group.id) {
                                selectSourceAddon(group.id)
                            }
                            .id(SourceAddonTabAnchor.addon(group.id))
                        }
                    }
                    .padding(.vertical, Theme.Space.xs)
                }
                .onAppear {
                    proxy.scrollTo(sourceAddonTabAnchor(selectedSourceAddon), anchor: .center)
                }
                .onValueChange(of: selectedSourceAddon) { addon in
                    withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                        proxy.scrollTo(sourceAddonTabAnchor(addon), anchor: .center)
                    }
                }
                .accessibilityLabel("Source add-ons")
                sourceAddonScrollButton(forward: true, proxy: proxy)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Source add-ons, selection \(sourceAddonSelectionIndex + 1) of \(groups.count + 1)")
    }

    private var sourceAddonSelectionIndex: Int {
        guard let selectedSourceAddon,
              let index = addonTabGroups.firstIndex(where: { $0.id == selectedSourceAddon }) else { return 0 }
        return index + 1 // All is index 0; add-ons retain the incoming group order.
    }

    private enum SourceAddonTabAnchor: Hashable {
        case all
        case addon(String)
    }

    private func sourceAddonTabAnchor(_ addon: String?) -> SourceAddonTabAnchor {
        guard let addon, let group = groups.first(where: { $0.id == addon }) else { return .all }
        return .addon(group.id)
    }

    /// How many add-on names one ‹ › press moves the row by.
    private static let addonStripStep = 3

    private func sourceAddonScrollButton(forward: Bool, proxy: ScrollViewProxy) -> some View {
        let lastIndex = groups.count // All plus N groups gives valid indices 0...N.
        let start = min(addonStripStart, lastIndex)
        let disabled = forward ? start >= lastIndex : start == 0
        return Button {
            let next = min(lastIndex, max(0, start + (forward ? Self.addonStripStep : -Self.addonStripStep)))
            addonStripStart = next
            withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                proxy.scrollTo(next == 0 ? SourceAddonTabAnchor.all : .addon(addonTabGroups[next - 1].id), anchor: .leading)
            }
        } label: {
            Image(systemName: forward ? "chevron.forward" : "chevron.backward")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(disabled ? Theme.Palette.textTertiary : Theme.Palette.accent)
                .frame(width: 34, height: 34)
                .vortxGlassChip(selected: false)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(forward ? String(localized: "Scroll add-ons forward") : String(localized: "Scroll add-ons back"))
    }

    @ViewBuilder
    private func sourceAddonTab(title: String, count: Int, selected: Bool,
                                action: @escaping () -> Void) -> some View {
        let sourceCount = String(localized: "\(count) sources")
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title.addonDisplayText.uppercased())
                    .font(Theme.Typography.eyebrow)
                    .tracking(1.1)
                    .lineLimit(1)
                Text(sourceCount)
                    .font(Theme.Typography.eyebrow)
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Theme.Palette.onAccent : .white)
            .vortxGlassInk(!selected)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .frame(minWidth: 104, alignment: .leading)
            .vortxSourceGlass(
                in: Capsule(style: .continuous),
                selected: selected, shadow: .disc, forceOpaque: reduceTransparency || accessibilityContrast == .increased)
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(selected ? Theme.Palette.accent : .clear, lineWidth: selected ? 1.5 : 0)
                    .allowsHitTesting(false)
            }
        }
        .vortxCardButton(radius: 28)
        .accessibilityLabel(Text(verbatim: "\(title.addonDisplayText), \(sourceCount)"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func selectSourceAddon(_ addon: String?) {
        selectedSourceAddon = addon
        sourceFilter = addon
        showAllSources = true
        if let addon {
            collapsed.remove(addon)
        }
        let anchor = addon.flatMap { id in groups.first { $0.id == id }?.id }
            .map { "cinema-source-\($0)" } ?? "cinema-source-list"
        // Filtering/expanding realizes the selected header before the parent scroll view jumps to it.
        DispatchQueue.main.async { jumpToSource?(anchor) }
    }

    // MARK: Sort control

    @ViewBuilder private var sortBar: some View {
        if streamCount > 1 {
            HStack(spacing: Theme.Space.sm) {
                Text("Sort")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                ViewThatFits(in: .horizontal) {
                    VortXSegmented(options: SourceSort.allCases.map { .init(value: $0, title: LocalizedStringKey($0.rawValue)) },
                                   selection: $sortMode)
                        .accessibilityLabel("Sort sources")
                    Picker("Sort sources", selection: $sortMode) {
                        ForEach(SourceSort.allCases) { choice in
                            Text(LocalizedStringKey(choice.rawValue)).tag(choice)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    // MARK: Grouped, collapsible streams

    /// One collapsible section per add-on. LazyVStack so only on-screen rows are built, a popular
    /// title can return thousands of sources, and instantiating them all at once OOM-crashed on tvOS.
    private var groupedList: some View {
        let plan = windowedPlan
        let unfinished = plan.groups.filter { !collapsed.contains($0.id) && $0.rows.count < $0.group.streams.count }
        return LazyVStack(spacing: Theme.Space.sm) {
            ForEach(plan.groups) { wg in
                // Header + rows as flat SIBLINGS, NOT wrapped in `Section {} header: {}`. On macOS the
                // LazyVStack + Section(header:) combo mis-measures section geometry during lazy realization -
                // a not-yet-built section reserves a near-viewport-height blank, which is the reported
                // "sources vanish / big blank gaps on scroll". Emitting them flat removes that reservation
                // while KEEPING the LazyVStack, so a title with thousands of sources still won't OOM on tvOS.
                sectionHeader(wg.group)
                    .id("cinema-source-\(wg.group.id)")
                if !collapsed.contains(wg.group.id) {
                    ForEach(wg.rows) { row in
                        SourceRowContent {
                            streamRow(row)
                        }
                    }
                    if wg.rows.count < wg.group.streams.count {
                        showMoreButton(wg)
                    }
                }
            }
            if unfinished.count > 1 {
                Button {
                    sourceWindow.showAcross(unfinished.map { ($0.id, $0.rows.count, $0.group.streams.count) },
                                            step: Self.sourceWindowStep)
                } label: {
                    Label("Show more across add-ons", systemImage: "chevron.down")
                }
                .buttonStyle(ChipButtonStyle())
            }
        }
        .id("cinema-source-list")
        .background {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named(SourceReturnToTop.viewport))
                Color.clear.preference(key: SourceReturnVisibility.self, value: frame.minY < -64 && frame.maxY > 64)
            }
            .allowsHitTesting(false)
        }
        .padding(.bottom, 64)
        .modifier(SourceBadgeScope(rows: plan.shown, playback: isSuspended) {
            guard let group = plan.groups.first(where: { !$0.rows.isEmpty && !collapsed.contains($0.group.id) }),
                  let stream = group.rows.first?.stream else { return nil }
            return StreamRanking.displayedRowFacts(stream, debridCached: nil)
        })
    }

    private func showMoreButton(_ group: WindowedGroup) -> some View {
        let shown = group.rows.count
        let total = group.group.streams.count
        return Button {
            sourceWindow.showMore(id: group.id, shown: shown, total: total, step: Self.sourceWindowStep)
        } label: {
            VStack(spacing: 2) {
                Label("Show more", systemImage: "chevron.down")
                HStack(spacing: 4) {
                    Text(verbatim: group.group.addon.addonDisplayText).lineLimit(1).truncationMode(.middle)
                    Text("· \(shown) of \(total)").fixedSize()
                }
                .font(.caption)
            }
        }
        .buttonStyle(ChipButtonStyle())
        .accessibilityLabel("Show more from \(group.group.addon.addonDisplayText), \(shown) of \(total) shown")
    }

    /// Tappable add-on header: name + source count + a chevron that folds the section away. Styled as
    /// a Theme surface card so the grouping reads as a clean, deliberate section like tvOS.
    private func sectionHeader(_ group: CoreStreamSourceGroup) -> some View {
        let isCollapsed = collapsed.contains(group.id)
        let sourceCount = String(localized: "\(group.streams.count) sources")
        return Button {
            withAnimation(reduceMotion ? nil : Theme.Motion.state) {
                if isCollapsed { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
            }
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Text(verbatim: group.addon.addonDisplayText.uppercased())
                    .font(Theme.Typography.eyebrow).tracking(1.5)
                    .foregroundStyle(.white)
                Text("\(group.streams.count)")
                    .font(Theme.Typography.label).foregroundStyle(.white)
                Spacer(minLength: 0)
                Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .vortxGlassInk()
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Glass the collapsible per-addon section header so the grouping reads as a deliberate
            // raised card, matching the settings-card language used across the app's chrome.
            .vortxSourceGlass(
                in: RoundedRectangle(cornerRadius: Theme.Radius.card + 4, style: .continuous),
                forceOpaque: reduceTransparency || accessibilityContrast == .increased)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(group.addon.addonDisplayText), \(sourceCount)"))
        .accessibilityHint(isCollapsed ? String(localized: "Double-tap to expand") : String(localized: "Double-tap to collapse"))
        .accessibilityValue(isCollapsed ? String(localized: "Collapsed") : String(localized: "Expanded"))
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func streamRow(_ row: SourceRow) -> some View {
        let stream = row.stream
        let origin = SourceOrigin(id: row.groupID, addon: row.addon)
        let addon = origin.addon
        let cached = isDebridCached(stream)
        let reason: @MainActor (Bool) -> String? = { available in
            guard showSourceExplanations || !available else { return nil }
            return sourceReasons.map { reasons in
                reasons.caption(row, available: available, confirmed: cached, meta: libraryModel == nil ? nil : playbackMeta)
            }
        }
        if let archive = stream.archive {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: "\(addon.addonDisplayText) · \(archive.ordinal + 1) · \(archive.name)")
                Text(verbatim: archive.description).font(.callout).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if let url = stream.playableURL(isEpisode: isEpisode) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.sm) {
                Button { playSourceRow(stream, url, origin: origin) } label: {
                    iOSStreamLabel(addon: addon, stream: stream, enabled: true, pinned: isPinned(origin, stream),
                                   debridCached: cached, checkedSwarms: checkedSwarms, reason: reason(true))
                }
                .buttonStyle(iOSSourceRowFocusStyle(
                    reduceTransparency: reduceTransparency, highContrast: accessibilityContrast == .increased))
                .accessibilityHint("Double-tap to play. Long-press for player options and source actions.")
                .contextMenu {
                    sourcePlayerMenu(stream, url, origin: origin)
                    Divider()
                    pinMenu(origin, stream)
                    if let download, stream.mediaServerPlaybackURL == nil {
                        Button {
                            if let downloadWithAddon { downloadWithAddon(stream, url, addon) }
                            else { download(stream, url) }
                        } label: { Label("Download", systemImage: "arrow.down.circle") }
                        #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
                        if let choice = repairChoice(for: stream, origin: origin) {
                            Button {
                                guard isSelected(choice) else { return }
                                let live = isEpisode ? CoreBridge.shared.streamGroups(forStreamId: choice.meta.videoId)
                                                     : CoreBridge.shared.streamGroups()
                                guard SourceOrigin.current(for: choice.stream, clicked: choice.origin, groups: live) != nil,
                                      choice.current() else { return }
                                repairChoice = choice
                            } label: { Label("Repair a local download…", systemImage: "wrench.and.screwdriver") }
                        }
                        #endif
                    }
                }
                // A visible per-row Download affordance (the context menu carries the same action for
                // discoverability). `#if !os(tvOS)`-gated implicitly by the optional closure being nil there.
                if stream.mediaServerPlaybackURL != nil {
                    if let serverSource {
                        ServerOriginalSaveButton(source: serverSource, stream: stream, target: serverTarget, meta: playbackMeta)
                    }
                } else if let download {
                    let key = url.absoluteString
                    Button {
                        if let downloadWithAddon { downloadWithAddon(stream, url, addon) }
                        else { download(stream, url) }
                        queuedDownloads.insert(key)
                    } label: {
                        Image(systemName: queuedDownloads.contains(key) ? "checkmark.circle.fill" : "arrow.down.circle")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.Palette.accent)
                            // A full-size tap target: the bare 22pt glyph's hit area was near-untappable
                            // next to the big play row, which is why the icon read as dead (#21).
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(queuedDownloads.contains(key))
                    .accessibilityLabel(queuedDownloads.contains(key) ? "Download queued" : "Download this source")
                    .padding(.trailing, Theme.Space.xs)
                }
            }
            // An NZB the viewer chose to wait for: progress, then Play now, under its own row. The strip watches
            // the wait itself, so it updates although this list skips re-rendering unchanged rows.
            if stream.isUsenet {
                TorBoxUsenetWaitStrip(key: stream.torBoxWaitKey) { playSourceRow(stream, url, origin: origin) }
            }
            }
        } else if canResolveWithoutURL(stream) {
            Button { playSourceRow(stream, nil, origin: origin) } label: {
                iOSStreamLabel(addon: addon, stream: stream, enabled: true, pinned: isPinned(origin, stream),
                               debridCached: cached, checkedSwarms: checkedSwarms, reason: reason(true))
            }
            .buttonStyle(iOSSourceRowFocusStyle(
                reduceTransparency: reduceTransparency, highContrast: accessibilityContrast == .increased))
            .accessibilityHint(!isEpisode && stream.needsMovieFile
                ? Text("Double-tap to check the movie files and choose what to play.")
                : Text("Double-tap to resolve this source with your debrid account and play the selected title."))
            .contextMenu {
                Button("VortX Player") { playSourceRow(stream, nil, origin: origin, preference: .mpv) }
                Button("AVPlayer when compatible") { playSourceRow(stream, nil, origin: origin, preference: .avfoundation) }
                Divider()
                pinMenu(origin, stream)
            }
        } else {
            iOSStreamLabel(addon: addon, stream: stream, enabled: false, pinned: false,
                           debridCached: cached, checkedSwarms: checkedSwarms, reason: reason(false))
                .vortxSourceGlass(
                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                    forceOpaque: reduceTransparency || accessibilityContrast == .increased)
        }
    }

    private func canResolveWithoutURL(_ stream: CoreStream) -> Bool {
        if playUnresolvedSource != nil && !isEpisode && stream.needsMovieFile { return true }
        return playUnresolvedSource != nil && EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(
            isEpisode: isEpisode, isRawTorrent: stream.isTorrent,
            hasPlayableURL: EpisodePlaybackIdentity.usableTorrentFallbackURL(stream.playableURL(isEpisode: isEpisode)) != nil,
            hasOwnResolver: unresolvedTorrentResolutionAvailable,
            hasSemanticEpisode: unresolvedEpisodeResolutionAvailable)
    }

    /// One-launch choices for this exact source. Internal routes retain the existing resolver, headers,
    /// debrid metadata, torrent preparation, resume position, and explicit-pick behavior through `play`.
    /// External players are offered only for self-contained remote URLs because they cannot inherit headers
    /// or reach the embedded torrent/usenet machinery.
    private func playSourceRow(_ stream: CoreStream, _ url: URL?, origin: SourceOrigin,
                               preference: PlayerEngineRouter.Override? = nil) {
        sourceHandoff.retire()
        guard let url else {
            playUnresolvedSource?(stream, origin, preference)
            return
        }
        if let playWithAddon { playWithAddon(stream, url, origin, preference) }
        else if let preference, let playWithEngine { playWithEngine(stream, url, preference) }
        else { play(stream, url) }
    }

    @ViewBuilder private func sourcePlayerMenu(_ stream: CoreStream, _ url: URL, origin: SourceOrigin) -> some View {
        Button("VortX Player") {
            playSourceRow(stream, url, origin: origin, preference: .mpv)
        }
        if PlayerEngineRouter.canHonorAVPlayerChoice(
            for: url,
            isTorrent: stream.isTorrent,
            isDolbyVision: StreamRanking.isDolbyVision(StreamRanking.signature(stream)),
            dvDisplayCapable: DVDisplaySupport.isCapable,
            plainRemuxDelivery: VortXRemuxHLSServer.deliveryEnabled
        ) {
            Button("AVPlayer") {
                playSourceRow(stream, url, origin: origin, preference: .avfoundation)
            }
        }
        if let playPrivately, !stream.isYouTubeTrailer {
            Button {
                let route = handoffRoute
                let current = sourceHandoff.activate {
                    guard handoffRouteIsCurrent(route), let libraryModel else { return false }
                    return SourceOrigin.current(for: stream, clicked: origin, groups: libraryModel.groups) != nil
                }
                privateOffer = PrivatePlaybackOffer(stream: stream, url: url, sourceCurrent: current, present: playPrivately)
            } label: { Label("Play privately", systemImage: "eye.slash") }
        }
        if allowsExternalHandoff, SourcePlayerChoicePolicy.canHandOffExternally(
            url: url,
            isTorrent: stream.isTorrent,
            isUsenet: stream.isUsenet,
            requestHeaders: stream.requestHeaders,
            selectedServerURL: StremioServer.isCustom ? URL(string: StremioServer.base) : nil
        ), ExternalPlayer.canRouteExternally(url, isTorrent: stream.isTorrent) {
            let viewer = InfuseReturnCoordinator.captureViewer()
            let eligible = SourcePlayerChoicePolicy.captureHandoff(
                url: url, isTorrent: stream.isTorrent,
                selectedServer: {
                    (StremioServer.movieSelectionID,
                     StremioServer.isCustom && !PlaybackSettings.torrentsDisabled ? URL(string: StremioServer.base) : nil)
                },
                sourceIsCurrent: {
                    guard viewer(), !ProfileStore.shared.needsPicker else { return false }
                    if let liveHandoffIsCurrent { return liveHandoffIsCurrent(stream, origin) }
                    guard let libraryModel else { return false }
                    return SourceOrigin.current(for: stream, clicked: origin, groups: libraryModel.groups) != nil
                })
            ForEach(externalPlayerTargets) { target in
                if !target.isVidHub || (liveHandoffIsCurrent == nil && VidHubHandoff.canOffer(url, source: stream)) {
                    Button("Play in \(target.name)") {
                        let route = handoffRoute
                        guard allowsExternalHandoff, let current = sourceHandoff.activate(eligible, route: {
                            handoffRouteIsCurrent(route)
                        }) else { return }
                        ExternalPlayer.open(target, stream: url, metadata: playbackMeta, source: stream, isCurrent: current) { launched in
                            guard !launched, current() else { return }
                            externalPlayerErrorMessage = "Could not open \(target.name)."
                            showExternalPlayerError = true
                        }
                    }
                }
            }
        }
    }

    /// True when this row is confirmed cached in the user's debrid account (drives the row ⚡). A raw
    /// torrent matches by infoHash; a USENET row matches its nzb link against the usenet-cached set. False
    /// for every stream when both sets are empty (no key / not yet checked), so no chips render.
    private func isDebridCached(_ stream: CoreStream) -> Bool {
        if stream.isUsenet {
            return !cachedUsenetURLs.isEmpty && stream.usenetURLs.contains(where: cachedUsenetURLs.contains)
        }
        guard !cachedHashes.isEmpty, let h = stream.infoHash?.lowercased() else { return false }
        return cachedHashes.contains(h)
    }

    /// True when this stream is the one the effective pin floats to the top - drives the row's pin badge.
    private func isPinned(_ origin: SourceOrigin, _ stream: CoreStream) -> Bool {
        guard let ctx = pinContext, let pin = pinStore.effectivePin(ctx) else { return false }
        return SourcePinStore.matches(stream, addon: origin.addon, groupID: origin.id, pin: pin)
    }

    /// Long-press / right-click menu: pin this source for just this title, or for every title, or unpin.
    /// A pin is a strong preference (it tops the list + auto-pick), not a lock - failover still hops if dead.
    @ViewBuilder private func pinMenu(_ origin: SourceOrigin, _ stream: CoreStream) -> some View {
        if let ctx = pinContext {
            if pinStore.canPin(origin) {
                Button {
                    pinStore.pin(stream, origin: origin, scope: .entry, context: ctx)
                } label: { Label("Pin for this \(ctx.entryNoun)", systemImage: "pin") }
                Button {
                    pinStore.pin(stream, origin: origin, scope: .global, context: ctx)
                } label: { Label("Pin everywhere", systemImage: "pin.circle") }
            }
            if pinStore.entryPin(ctx) != nil {
                Button(role: .destructive) {
                    pinStore.unpin(scope: .entry, context: ctx)
                } label: { Label("Unpin this \(ctx.entryNoun)", systemImage: "pin.slash") }
            }
            if pinStore.global != nil {
                Button(role: .destructive) {
                    pinStore.unpin(scope: .global, context: ctx)
                } label: { Label("Unpin everywhere", systemImage: "pin.slash") }
            }
        }
    }

    private var eyebrow: String {
        let count = streamCount
        if count == 0 { return loading ? String(localized: "Searching") : String(localized: "None found") }
        return loading ? String(localized: "\(count) so far") : String(localized: "\(count) sources")
    }
}

/// Equatable so `.equatable()` lets SwiftUI SKIP diffing the (potentially 1000+ row) list when an
/// unrelated detail re-render passes identical inputs. The closures (play / download / ...) are
/// deliberately excluded: they are recreated per parent eval but never change behavior. `groups`
/// comes from `SourceListModel`'s published array, which stays the SAME instance until the model
/// republishes, so the array compare is a buffer-identity fast path, not an element walk.
extension iOSSourceList: @MainActor Equatable {
    static func == (lhs: iOSSourceList, rhs: iOSSourceList) -> Bool {
        lhs.isSuspended == rhs.isSuspended
            && lhs.isEpisode == rhs.isEpisode
            && lhs.playbackMeta?.videoId == rhs.playbackMeta?.videoId
            && lhs.handoffRoute == rhs.handoffRoute
            && lhs.serverSource === rhs.serverSource && lhs.serverTarget == rhs.serverTarget
            && lhs.unresolvedEpisodeResolutionAvailable == rhs.unresolvedEpisodeResolutionAvailable
            && lhs.unresolvedTorrentResolutionAvailable == rhs.unresolvedTorrentResolutionAvailable
            && lhs.sourcesSettled == rhs.sourcesSettled
            && lhs.earlyWatchGeneration == rhs.earlyWatchGeneration
            && lhs.watchPreparation == rhs.watchPreparation
            && lhs.showsPrimaryControls == rhs.showsPrimaryControls
            && lhs.showsPrimaryPlayButton == rhs.showsPrimaryPlayButton
            && lhs.retryServerSelection == rhs.retryServerSelection
            && lhs.allowsExternalHandoff == rhs.allowsExternalHandoff
            && (lhs.playPrivately != nil) == (rhs.playPrivately != nil)
            && lhs.progressStreamID == rhs.progressStreamID
            && lhs.continuity == rhs.continuity
            && lhs.pinContext == rhs.pinContext
            && lhs.cachedHashes == rhs.cachedHashes
            && lhs.checkedSwarms == rhs.checkedSwarms
            && lhs.cachedUsenetURLs == rhs.cachedUsenetURLs
            && lhs.states == rhs.states
            && lhs.bestStream == rhs.bestStream
            && lhs.resolutionTiers == rhs.resolutionTiers
            && lhs.sessionAudioLanguages == rhs.sessionAudioLanguages
            && lhs.launchEnginePreference == rhs.launchEnginePreference
            && lhs.groups == rhs.groups
            && lhs.sourceRows == rhs.sourceRows
            && lhs.sourceReasons === rhs.sourceReasons
            && lhs.libraryModel === rhs.libraryModel
            && lhs.quickFilters == rhs.quickFilters
            && lhs.preparingQuickFilters == rhs.preparingQuickFilters
    }
}

/// Source rows retain the add-on's authored formatter by default, matching the TV detail page. Quality, range
/// and audio pills come from the shared row parse; the Mac adds a facts line, and iPhone and iPad keep the
/// parsed flavour/size line behind the explicit compact preference.
struct iOSStreamLabel: View {
    let addon: String
    let stream: CoreStream
    let enabled: Bool
    var pinned: Bool = false
    /// This raw torrent is cached in the user's debrid account (coordinator-confirmed). The row ALSO lights
    /// the "⚡ CACHED" badge when the add-on's own text marks the source cached, so this only needs to be the
    /// native-hash signal; false by default so a coordinator with no key still defers to the text markers.
    var debridCached: Bool = false
    var checkedSwarms: [String: Int] = [:]
    var reason: String? = nil
    /// Compact rows (#117): keep only the parsed line (quality badge + flavour tags + size + add-on) and
    /// hide the raw release-name line beneath it. Device-local display preference; tvOS reads the SAME key.
    @AppStorage("vortx.streams.compactLabels") private var compactLabels = false

    var body: some View {
        // One parse per row: the quality, range and audio pills, the Mac facts line and the CACHED pill. A row
        // is cached when EITHER the native coordinator confirmed this raw torrent's hash (`debridCached`) OR
        // the add-on's own text carries a cache marker (⚡ / [RD+] / "cached" / …), never for the viewer's own
        // media server. Owner's streams are pre-resolved debrid-ADDON links, so the native hash check collects
        // nothing; the text-marker path is what actually lights the badge for him.
        let facts = StreamRanking.rowFacts(stream, debridCached: debridCached, checkedSwarms: checkedSwarms)
            .admitted(showSwarm: enabled)
        // A usenet release this device remembers: missing on every provider (listed last) or played.
        let release = StreamRanking.releaseLabel(stream)
        return HStack(alignment: .top, spacing: Theme.Space.md) {
            Image(systemName: enabled ? (stream.isTorrent ? "arrow.down.circle.fill" : "play.circle.fill") : "lock.circle")
                .font(.system(size: 26))
                .foregroundStyle(enabled ? Theme.Palette.accent : Theme.Palette.textTertiary)
                .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
            VStack(alignment: .leading, spacing: 6) {
                iOSSourceRowBadges(addon: addon, stream: stream, facts: facts, pinned: pinned, enabled: enabled,
                                   release: release, compactLabels: compactLabels)
                if let bytes = stream.indexerEvidence?.bytes { NZBReleaseSize(bytes: bytes) }
                if let reason {
                    Text(verbatim: reason)
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                #if os(macOS)
                let showsFacts = true
                #else
                let showsFacts = compactLabels
                #endif
                if let swarm = facts.swarmDescription, !showsFacts || facts.seeders == nil {
                    Text(verbatim: swarm).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                        .modifier(SourceBadgeStandardDetail(duplicate: facts.seeders != nil))
                }
                if !compactLabels || stream.mediaServerSelectionID != nil {
                    let lines = SourcePresentationPolicy.text(
                        name: stream.name?.addonDisplayParagraph, description: stream.description?.addonDisplayParagraph,
                        filename: stream.behaviorHints?.filename
                    )
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .accessibilityLabel(Text(verbatim: StreamRanking.spokenSourceText(line.withoutDisplayIsolates)))
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .modifier(SourceBadgeOpacity(enabled: enabled))
    }
}

/// A focusable-looking loading card while sources stream in.
private struct iOSLoadingRow: View {
    let text: String
    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            ProgressView().tint(Theme.Palette.accent)
            Text(text).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The "sources streaming in" card sits on the shared card glass (own padding kept, so the
        // settings-card composite's padding is not layered on top).
        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                    fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
    }
}

/// The "nothing playable" state card.
private struct iOSEmptyRow: View {
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.Palette.textTertiary)
            Text(text).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The "nothing playable" state card sits on the shared card glass (own padding kept).
        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous),
                    fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
    }
}

/// Add / remove the open title from the engine library, the touch/Mac twin of the tvOS LibraryChip.
private struct iOSLibraryChip: View {
    let expectedID: String
    let expectedType: String
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @EnvironmentObject private var profiles: ProfileStore
    @StateObject private var libraryAction = ProfileMutationPresentation()

    var body: some View {
        let saved = core.detailInLibrary
        TrackerLibraryAction(saved: saved, id: expectedID, type: expectedType) { routes in
            let target = PlaybackMutationTarget.capture(core: core)
            let profileID = profiles.activeID
            let meta = core.metaDetails?.meta
            let isCurrent = {
                profiles.activeID == profileID && target.stillOwnsCurrentContext(core: core)
                    && core.metaDetails?.meta?.id == expectedID
                    && core.metaDetails?.meta?.type == expectedType
            }
            libraryAction.start(operation: {
                guard isCurrent(), let meta else { return false }
                do {
                    try await TrackerLibrarySelection.$intent.withValue(routes) {
                        try await core.setNativeLibraryMembership(
                            id: meta.id, type: meta.type, name: meta.name, poster: meta.poster,
                            present: !saved, target: target)
                    }
                    return isCurrent()
                } catch { return false }
            }, failureMessage: {
                isCurrent() ? "Couldn't update Library. Please try again."
                            : "Profile or title changed. Please try again."
            })
        }
        .buttonStyle(ChipButtonStyle(selected: saved))
        .disabled(libraryAction.isRunning)
        .onDisappear { libraryAction.cancel() }
        .onValueChange(of: profiles.activeID) { _ in libraryAction.cancel() }
        .onValueChange(of: expectedType + ":" + expectedID) { _ in libraryAction.cancel() }
        if let error = libraryAction.errorMessage {
            Text(error).font(.caption).foregroundStyle(Theme.Palette.textSecondary)
        }
    }
}

/// Add / remove the open title from the local "want to watch" watchlist (`LibraryAutoAdd`), a pure app-side
/// bookmark separate from the engine Library, engine-safe ids only (tt / tmdb). Reads the open title from the
/// engine detail meta exactly like `iOSLibraryChip` reads `core.detailInLibrary`, so it needs no call-site
/// plumbing; a synthetic magnet / paste-a-link title (no tt / tmdb id) hides the chip since it can't be
/// watchlisted. The touch/Mac twin of the tvOS `WatchlistChip`.
private struct iOSWatchlistChip: View {
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @EnvironmentObject private var profiles: ProfileStore
    @State private var isWatchlisted = false
    @StateObject private var watchlistAction = ProfileMutationPresentation()

    var body: some View {
        if let meta = core.metaDetails?.meta, meta.id.hasPrefix("tt") || meta.id.hasPrefix("tmdb") {
            Button {
                let target = PlaybackMutationTarget.capture(core: core)
                let profileID = profiles.activeID
                let isCurrent = {
                    profiles.activeID == profileID && target.stillOwnsCurrentContext(core: core)
                        && core.metaDetails?.meta?.id == meta.id && core.metaDetails?.meta?.type == meta.type
                }
                watchlistAction.start(operation: {
                    guard isCurrent() else { return false }
                    do {
                        _ = try await LibraryAutoAdd.toggleWatchlistAcknowledged(
                            id: meta.id, type: meta.type, name: meta.name, poster: meta.poster, target: target)
                        return isCurrent()
                    } catch { return false }
                }, failureMessage: {
                    isCurrent() ? "Couldn't update Watchlist. Please try again." : "Profile changed. Please try again."
                }, onSuccess: {
                    guard isCurrent() else { return }
                    isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type)
                })
            } label: {
                Label(isWatchlisted ? "In Watchlist" : "Watchlist",
                      systemImage: isWatchlisted ? "star.fill" : "star")
            }
            .buttonStyle(ChipButtonStyle(selected: isWatchlisted))
            .disabled(watchlistAction.isRunning)
            .onAppear { isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type) }
            .onDisappear { watchlistAction.cancel() }
            .onValueChange(of: profiles.activeID) { _ in
                watchlistAction.cancel()
                isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type)
            }
            .onValueChange(of: meta.type + ":" + meta.id) { _ in
                watchlistAction.cancel()
                isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type)
            }
            .onReceive(NotificationCenter.default.publisher(for: LibraryAutoAdd.watchlistChangedNote)) { _ in
                isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type)
            }
            if let error = watchlistAction.errorMessage {
                Text(error).font(.caption).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
    }
}

#if os(iOS)
/// Re-arms UINavigationController's interactive edge-swipe back on a pushed detail whose system nav
/// bar is hidden (`.toolbar(.hidden, for: .navigationBar)`, the cinematic full-bleed hero): with the
/// bar hidden UIKit's built-in gesture delegate refuses to begin the pop, which left the chrome-less
/// live/sport detail with no swipe escape (#125). A zero-size hosted probe reaches the enclosing
/// navigation controller once it joins the UIKit hierarchy and points the recognizer at a shared
/// delegate that allows the pop whenever a page is actually pushed.
private struct RestoreSwipeBack: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ probe: Probe, context: Context) {}

    final class Probe: UIViewController {
        // Re-arm at both attach points: didMove(toParent:) fires when SwiftUI hosts the probe (the
        // navigation controller may not be reachable yet on the first push), viewWillAppear when the
        // page is definitely on the stack. Both are idempotent assignments, so double-firing is free.
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            rearm()
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            rearm()
        }
        private func rearm() {
            guard let pop = navigationController?.interactivePopGestureRecognizer else { return }
            pop.isEnabled = true
            // Hand the recognizer a LONG-LIVED shared delegate, never this soon-to-pop controller:
            // the recognizer only holds its delegate weakly, so a per-page delegate would dangle
            // after the pop and leave an ungated recognizer swallowing edge drags at root.
            // Note: swapping the delegate also bypasses the system's hidesBackButton refusal. Fine
            // today (no .navigationBarBackButtonHidden exists in the app); a future intentionally
            // trapped flow must extend SwipeBackGate to keep refusing there.
            pop.delegate = SwipeBackGate.shared
        }
    }
}

/// The one delegate for every re-armed pop recognizer: allow the interactive pop only while its own
/// navigation controller (recovered from the recognizer's view, since each tab's NavigationStack has
/// its own) has a page pushed. At root the gesture stays inert; grabbing it there wedges the stack.
private final class SwipeBackGate: NSObject, UIGestureRecognizerDelegate {
    static let shared = SwipeBackGate()
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        var responder: UIResponder? = gestureRecognizer.view
        while let r = responder {
            // Refuse while a push/pop is already animating (transitionCoordinator non-nil): beginning an
            // interactive pop mid-transition is the classic pop-while-pushing stack corruption.
            if let nav = r as? UINavigationController {
                return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
            }
            responder = r.next
        }
        return false
    }
}
#endif
