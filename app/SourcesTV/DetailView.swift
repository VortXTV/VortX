import SwiftUI
import Combine
import UIKit

/// Stable ids shared by movie, series, and episode detail scroll views. The anchor is non-focusable; the
/// adjacent visible metadata target owns focus after an upward escape.
private enum DetailFocusAnchor {
    static let top = "vortx.detail.top"
}

/// Optional move-command scope used by action rows. The modifier is omitted when a caller has no detail
/// focus graph (for example the live page), so the native focus engine remains untouched there.
private struct DetailMoveCommandHandler: ViewModifier {
    let action: ((MoveCommandDirection) -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let action {
            content.onMoveCommand { action($0) }
        } else {
            content
        }
    }
}

/// The video is pinned behind the scroll view. Follow the title block so reading
/// sources or later rails cannot start audio. A series page scrolls itself to the
/// resume episode on entry, so it follows the whole episode list instead.
private struct TVDetailTrailerPosition: ViewModifier {
    var untilPassed = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { [untilPassed] proxy in
                let frame = proxy.frame(in: .global)
                return !frame.isEmpty && (untilPassed ? frame.maxY : frame.midY) > 0
            } action: { inView in
                visible = inView
                VXProbe.log("trailer", "detail position inView=\(inView) page=\(untilPassed ? "series" : "title")")
            }
            .transformPreference(DetailTrailerCoverKey.self) { $0 = $0 || !visible }
    }
}

/// As in the TV player, build each large subtree in its own SwiftUI body. Otherwise
/// navigating to a series constructs the whole page and its modifiers on one stack.
struct TVDetailLayer: View {
    private let render: @MainActor () -> AnyView

    init<Content: View>(@ViewBuilder _ content: @escaping @MainActor () -> Content) {
        render = { AnyView(content()) }
    }

    var body: some View { render() }
}

/// Meta detail, driven by the **stremio-core** engine (CoreBridge): a cinematic hero + overview, then
/// streams (movie) or a season selector with episode thumbnails (series). Streams come from the
/// engine's `meta_details`, the same complete, per-addon list the official app shows.
struct DetailView: View {
    @Environment(\.liveChannelPage) private var liveChannelPage
    @ObservedObject private var liveProtection = LiveTVPreferences.shared
    let type: String
    let id: String
    var autoPlayOnAppear = false
    var suppressPreferenceAutoPlay = false
    var randomPlayIntent: RandomPickPlayIntent? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    private struct TVRandomSeriesPlayRoute {
        let meta: CoreMetaItem
        let video: CoreVideo
        let episodes: [CoreVideo]
    }
    @State private var supplementalChoice: SupplementalEpisodeChoices.Selection?
    @State private var randomSeriesPlayRoute: TVRandomSeriesPlayRoute?
    @State private var didRouteRandomSeriesPlay = false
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
    var client: AddonClient = AddonClient()   // kept for call-site compatibility (Search)
    /// Set only for a title page opened by a Top Shelf link decided as a trailer. It answers true once for that
    /// link, so this page runs its trailer at most once and a page shown again for the same link does not.
    var shelfTrailerClaim: (@MainActor () -> Bool)? = nil
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var presenter: PlayerPresenter   // root-replacement player presentation (Trailer)
    @ObservedObject private var l10n = LocalizedMetadataStore.shared   // localized detail title/logo override
    /// Observed so the episode ticks repaint when an async Trakt shadow pull lands while this page is open.
    /// The Trakt episode mirror is read synchronously from a non-observable cache, so without this the page
    /// would show the pre-pull state until some unrelated event happened to re-evaluate it. WatchedIndex
    /// republishes nothing when the set is unchanged and never rebuilds during playback, so this costs
    /// nothing in the steady state.
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    // #44 in-hero trailer gating, the SAME keys iOS uses: the "Autoplay trailers" setting + reduce-motion.
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @ReducedMotion private var reduceMotion

    @State private var similarItems: [MetaPreview] = []
    @State private var similarViewer: RecommendationFeedback.Viewer?
    @State private var similarTitle: String?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    private var detailOptions: DetailPresentation { feedback.detailOptions }
    @State private var detailSeason: DetailSeasonSelection?
    @State private var recommendationNotice: RecommendationNotice?
    @State private var heroAccess: TVArtworkAccess?
    /// The title's trailers, featurettes, clips and behind-the-scenes videos (Trailers & Extras).
    @State private var titleVideos: [TMDBClient.TitleVideo] = []
    /// Franchise/collection this movie belongs to (TMDB belongs_to_collection -> parts, in release order),
    /// rendered as the "Part of the … Collection" rail JUST ABOVE More Like This. Nil for a standalone film /
    /// series / any miss, which hides the row. `collectionKey` de-dupes the fetch per imdb id.
    @State private var collection: TMDBClient.CollectionResult?
    @State private var collectionKey: String?
    @State private var tripCollection: (viewer: DownloadTripViewer, films: [DownloadTripList.Film])?
    /// The current movie's RELEASE-order neighbors inside its TMDB collection (previous/next by
    /// release date — explicitly NOT narrative order), from the SAME keyed/fenced fetch as
    /// `collection`. Movies only; nil hides the rail. Reset with the collection on a title change.
    @State private var collectionNeighbors: (previous: MetaPreview?, next: MetaPreview?)?
    @State private var mdbRatings: MDBListRatings?
    @State private var ratingsKey: RatingRequestKey?
    @State private var ratingsTask: Task<Void, Never>?
    @State private var ratingsGeneration: UUID?
    @State private var watchAvail: TMDBClient.WatchAvailability?
    @State private var financials: (id: String, values: TMDBClient.Financials)?
    @State private var releaseDates: TMDBClient.ReleaseDates?   // theatrical + digital, TMDB-fetched (movies only)

    /// H16 cast rail: full cast with photo + actor + character (TMDB credits via the keyless edge), placed
    /// JUST ABOVE More Like This. The meta's plain name list (`m.cast`) is the fallback so the rail never
    /// blanks without TMDB. `creditsKey` de-dupes the fetch per imdb id (mirrors iOSDetailView bug-10 work).
    @State private var castMembers: [TMDBClient.CastMember] = []
    @State private var castMatchRoute: CastMatchRoute?
    @State private var detailVisits = PassthroughSubject<Void, Never>()
    @State private var fallbackOverview: String?
    @State private var creditsKey: String?
    @State private var creditsViewer: RecommendationFeedback.Viewer?
    @AppStorage("vortx.detail.showFinancials") private var showFinancials = true   // budget + box office on movie detail (movies only, needs a TMDB key)

    /// "Also available in" language chips (P1, community-subtitle system): the union of the languages PARSED
    /// from this title's loaded stream names and the crowd-sourced language index. Codes only; gated on
    /// `features.languageIndex`, rendered only when non-empty. `langChipsKey` de-dupes the compute.
    @State private var langChips: [(code: String, label: String)] = []
    @State private var langChipsKey: (String, PlaybackMutationTarget, MetaLoadTarget, [String], [String])?
    @State private var langChipsDebounce: Task<Void, Never>? = nil
    private static let langChipsDebounceMs = 400   // settle window before the off-main name/regex parse, mirrors coalesceMs intent
    private struct HeroTrailerTarget {
        let fallbackURL: URL?
        let youTubeID: String?
        let presentation: UUID
    }
    @State private var cinemaIntro: CinemaIntroSession?
    @State private var trailerActionID = UUID()
    @State private var trailerActionTask: Task<Void, Never>?
    @State private var trailerUnavailable = false
    /// Dynamic dominant-color backdrop: the page art's average color (PosterImageLoader.averageColor),
    /// washed into the page background below the hero so the detail page carries the title's palette
    /// instead of flat canvas. nil (no art / not computed) keeps today's canvas exactly.
    @State private var dominantTint: Color?
    /// Actual production graph state. Visible title/row controls bind their FocusState to this enum, while
    /// lower-region handlers update it before requesting the next visible region.
    @FocusState private var detailFocusTarget: DetailFocusRegion?
    @FocusState private var loadingFocused: Bool
    @State private var entryFocus = TVDetailEntryFocus()
    @State private var detailFocusRegion: DetailFocusRegion = .top

    // BEGIN RANDOM PICK EPISODE STATE
    @State private var randomEpisodeSession = RandomPickPolicy.Session()
    @State private var randomEpisodeShuffle: EpisodeShuffleAdmission?
    @State private var randomEpisodeUnavailable = false
    @State private var randomEpisodePreview: RandomPickPolicy.Ticket?
    @State private var randomEpisodeAccess: RandomPickUIAccess?
    @State private var randomEpisodeSource: RandomPickPolicy.EpisodeSource?
    @State private var randomEpisodeRoute: RandomPickEpisodeRoute?
    // END RANDOM PICK EPISODE STATE

    /// The route/catalog ID remains `id`. Only engine metadata and stream requests move to this recovered
    /// IMDb ID, so existing catalog/source identity roles continue to receive the raw ID they require.
    @State private var recoveredIMDbID: String?
    @State private var metaRecoveryAttempted = false
    @State private var metaRecoveryInFlight = false
    @State private var metaWatchdogExpired = false
    @State private var metaAttempt = 0
    private static let metaWatchdogSeconds = 12

    /// The ONLY read of the engine's shared meta slot in this screen, id-fenced.
    ///
    /// THE DEFECT THIS CLOSES: `core.metaDetails` is one published slot on a singleton, and this view rendered
    /// whatever was resident in it with no `id == self.id` check. Navigating A -> back -> B therefore PAINTED
    /// title A's hero art, name, synopsis, and cast under title B's route until B's meta landed, and the same
    /// unfenced value fed the ratings id and the movie stream-request id, so B could also DISPATCH A's default
    /// video id. The iPhone/iPad screen had the fence; this one did not.
    ///
    /// Every resident-meta read below goes through this property. `IdentityCallerGateTests` fails if the raw
    /// `core.metaDetails?.meta` token reappears anywhere else in this file.
    private var fencedMeta: CoreMetaItem? {
        guard core.metaDetails?.selected?.liveProvider == liveChannelPage?.provider else { return nil }
        return ResidentMeta.fenced(core.metaDetails?.meta, pageID: metaRequestID) { $0.id }
    }

    /// Navigation-carried Trakt state is private to the credential session that created it. Revalidate at
    /// every use because the detail page can remain mounted across sign-out or an account replacement.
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
        guard let linkEpisode, let videos = fencedMeta?.videos else { return nil }
        let rows = videos.map { VortXLink.EpisodeRow(id: $0.id, season: $0.season, episode: $0.episode) }
        return VortXLink.videoID(for: linkEpisode, in: rows)
    }

    @ObservedObject private var detailDownloads = DownloadStore.shared
    @State private var downloadLaunchID: UUID?

    private func playDownloadedCopy(_ candidate: AppleDownloadedPlayback) {
        retireTrailerAction()
        randomPlayIntent?.revoke()
        detailVisits.send()
        let launchID = UUID()
        downloadLaunchID = launchID
        presenter.presentDownloaded(candidate, core: core, stillCurrent: { downloadLaunchID == launchID })
    }

    private var newerPlaybackVideoID: String? {
        let entry = LastStreamStore.entry(for: fencedMeta?.id ?? metaRequestID, profileID: profiles.activeID)
        return DetailEpisodeTargetPolicy.newerPlaybackID(
            videoID: entry?.videoId, savedAt: entry?.savedAt, openedAt: resumeHintOpenedAt)
    }

    var body: some View {
        if LiveStationPrivacy.permitsDetail(type: type, id: id, page: liveChannelPage,
            metadata: fencedMeta, from: core.metaDetails?.selectedEpisodeProvider) {
            TVDetailLayer { admittedDetail }.modifier(TopShelfPreviewWatch())
        } else {
            Text("The channel list has changed. Open Live TV to choose a channel.")
        }
    }

    @ViewBuilder private var detailContent: some View {
        let meta = fencedMeta
        let needsEpisodeFallback = effectiveType == "series" && meta?.videos?.isEmpty != false
        let offlineCopies = !LiveTypes.contains(type) && (meta == nil || needsEpisodeFallback)
            ? detailDownloads.playableDownloads(libraryID: meta?.id ?? id, type: effectiveType) : []
        Group {
            if !offlineCopies.isEmpty {
                // Reuse the offline surface for a partial series shell too. Its remote focus stays
                // on playable buttons instead of the empty movie source list.
                DownloadedTitleChoices(copies: offlineCopies, onPlay: playDownloadedCopy)
                    .padding(Theme.Space.screenEdge)
            } else if let meta {
                // Live (tv / channel / events) gets its own stripped-down page BEFORE the movie
                // fallback (today live falls through to moviePage): backdrop + name + a red LIVE
                // badge + the channel source list, with NO VOD chrome: no trailer chip, no movie
                // synopsis framing, no skip/chapter UI. The source list keeps PlaybackMeta(type: type)
                // so the player's live-tuned path engages (see TVPlayerView.initialLiveMode).
                if LiveTypes.contains(type) {
                    livePage(meta)
                // A series OR a COLLECTION/franchise meta (a non-series carrying >1 entries as videos[], e.g.
                // TVDB collections via AIOmetadata) renders the episodic list; a normal movie (0-1 video) falls
                // through to moviePage. Without the collection case it showed as one un-streamable entry (#102).
                } else if let videos = meta.videos, !videos.isEmpty,
                          (effectiveType == "series" || (videos.count > 1 && meta.behaviorHints?.hasScheduledVideos != true)) {
                    seriesPage(meta, videos: videos)
                } else if effectiveType == "series" {
                    seriesPage(meta, videos: [])
                } else {
                    moviePage(meta)
                }
            } else if !LiveTypes.contains(type), type != "series", metaRequestID.hasPrefix("tt"),
                      let placeholder = CoreMetaItem.placeholder(id: metaRequestID, type: type, name: "") {
                // Cinemeta meta is nil for this tt (a new/unreleased title: tt at TMDB, not yet in Cinemeta).
                // The page is meta-driven, so without this it sat on a spinner forever AND the streams guard
                // never passed -> "No sources found". Render moviePage from a metahub-by-tt placeholder so the
                // hero paints and the sources list shows; the relaxed streams guard fires on the tt directly.
                // When the real meta later arrives, onChange swaps to it.
                moviePage(placeholder)
            } else if metaUnavailable {
                metaUnavailablePage
            } else {
                ScrollView {
                    BigSpinner().padding(120)
                        .focusable()
                        .focused($loadingFocused)
                        .accessibilityLabel("Loading")
                }
                .tvDetailEntryFocus($loadingFocused, true, slot: .loading)
            }
        }
    }

    private var detailInteractions: some View {
        TVDetailLayer { detailContent }
        .environment(\.tvDetailEntry, entryFocus)
        .cinemaIntroCover($cinemaIntro, routeID: metaRequestID)
        .recommendationNotice($recommendationNotice)
        .supplementalEpisodeDestination($supplementalChoice, requestedID: metaRequestID, core: core, profiles: profiles)
        .castMatchDestination($castMatchRoute)
        .environment(\.detailInteraction, {
            guard presenter.request == nil else { return }
            randomPlayIntent?.revoke()
            downloadLaunchID = nil
            detailVisits.send()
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
            randomEpisodeRoute?.intent?.invalidateMetadata(details)
            // The admitted episode page owns metadata/source changes after handoff.
            guard randomEpisodePreview != nil, randomEpisodeRoute == nil,
                  let source = randomEpisodeSource else { return }
            let current = ResidentMeta.fenced(details?.meta, pageID: metaRequestID) { $0.id }
            if current.map(RandomPickPolicy.EpisodeSource.init) != source { clearRandomEpisodePick() }
        }
        .onChange(of: metaRequestID, initial: false) { _, _ in clearRandomEpisodePick() }
        .onChange(of: effectiveType, initial: false) { _, _ in clearRandomEpisodePick() }
        // Page disappearance also happens when an accepted episode/player covers it.
        // Only dismiss an uncommitted preview here; route pop clears the full receipt.
        .onDisappear {
            downloadLaunchID = nil
            if randomEpisodeRoute == nil { clearRandomEpisodePick() }
        }
        // END RANDOM PICK EPISODE LIFECYCLE
        // BEGIN TV RANDOM PLAY DETAIL LIFECYCLE
        .navigationDestination(isPresented: Binding(get: { randomSeriesPlayRoute != nil }, set: {
            if !$0 { randomPlayIntent?.revoke(); randomSeriesPlayRoute = nil }
        })) {
            if let route = randomSeriesPlayRoute, let intent = randomPlayIntent {
                CoreEpisodeStreams(meta: route.meta, video: route.video, season: route.video.season ?? 0,
                                   episodes: route.episodes, autoPlayOnAppear: true, randomPlayIntent: intent,
                                   playbackQueueToken: playbackQueueToken,
                                   suppressPreferenceAutoPlay: true)
            }
        }
        .onReceive(core.metaDetailsPublisher) { randomPlayIntent?.invalidateMetadata($0) }
        .onDisappear {
            if randomSeriesPlayRoute == nil { randomPlayIntent?.revoke() }
        }
        // END TV RANDOM PLAY DETAIL LIFECYCLE
    }

    private var admittedDetail: some View {
        TVDetailLayer { detailInteractions }
        // Dynamic dominant-color backdrop: canvas stays the base, with the art's average color washed in
        // BELOW the hero. Extracted to helpers (dominantColorBackground / tintArtURL / recomputeTint) so
        // the addition costs this large body's type-checker almost nothing (the b183 gate finding on iOS).
        .background(dominantColorBackground)
        // Compute the tint from the SAME art the hero backdrop paints (background, else poster), so tint
        // and art always agree; recomputes when the meta hydrates or the page repoints to another title.
        .task(id: tintArtURL) { await recomputeTint() }
        .task(id: metaWatchdogTaskID) {
            await runMetaWatchdog(requestID: metaRequestID, attempt: metaAttempt)
        }
        .task(id: metaRecoveryTaskID) { await recoverMetaIfNeeded() }
        .task(id: shelfTrailerTaskID) { await playShelfTrailerIfClaimed() }
        // NO ignoresSafeArea on the content: tvOS's safe-area insets exist to keep UI out of
        // TV overscan, and pushing the whole page into them clipped the top of the detail page
        // on TVs that crop (field report). The backdrops self-bleed (FullBleedBackdrop ignores
        // the safe area itself), so only text and controls moved back inside the safe zone.
        .onAppear {
            if initialContinueWatchingIntent != nil { VXProbe.log("cw-resume", "details appeared") }
            // A pre-existing shared metadata slot may belong to an earlier viewer. Only a
            // new delivery during this presentation can feed the browse cache.
            heroAccess = TVArtworkAccess()
            // Movies / live are a single video. Their stream request must carry the IMDB id, not the raw
            // catalog id: a TMDB/Kitsu catalog gives a tmdb:/kitsu: meta id, and imdb-keyed add-ons
            // (idPrefixes ["tt"]) are dropped from the plan for a non-imdb id (only AIOStreams-style broad
            // add-ons answer). The imdb id is in the meta's behaviorHints.defaultVideoId, known only after
            // the meta loads, so load meta FIRST then dispatch streams on meta-ready (loadMovieStreamsIfNeeded).
            // Series load streams per-episode (CoreEpisodeStreams), so a series detail loads meta only.
            guard liveChannelPage?.isCurrent != false else { return }
            if let provider = liveChannelPage?.provider {
                core.loadMeta(type: type, id: id, streamType: type, streamId: id, liveProvider: provider)
            } else if effectiveType == "series" {
                detailDownloads.refreshSeasonBoundaries(libraryID: fencedMeta?.id ?? id, type: effectiveType,
                                                    owner: PlaybackMutationTarget.capture(core: core))
                core.loadMeta(type: effectiveType, id: metaRequestID)
            } else if fencedMeta != nil || metaRequestID.hasPrefix("tt") {
                // The stream ID is known. One combined request starts both provider queues.
                loadMovieStreamsIfNeeded()
            } else {
                // Catalog IDs need the provider's defaultVideoId before requesting streams.
                core.loadMeta(type: effectiveType, id: metaRequestID)
            }
            loadCredits()
            loadCollection()
            if let m = fencedMeta {
                loadSimilar(m); loadRatings(); loadWatchProviders(); loadReleaseDates()
            } else {
                // Meta not resident (and it may NEVER arrive for a title Cinemeta doesn't know): fill
                // "More Like This" from the tt-keyed TMDB recommendations now (#29). If meta does land,
                // the onChange below re-runs the richer meta-seeded loadSimilar, which overwrites this.
                loadSimilarFallback()
            }
            refreshLanguageChips()
        }
        .alert("Trailer unavailable", isPresented: $trailerUnavailable) { Button("OK") {} }
        .onDisappear {
            heroAccess = nil
            retireTrailerAction()
            ratingsGeneration = nil
            ratingsTask?.cancel(); ratingsTask = nil
            langChipsDebounce?.cancel()
        }
        // Re-dispatch streams under the AUTHORITATIVE meta.type once it arrives (Collections-hub fix): if the
        // hub's TMDB guess was wrong, meta.type corrects it and the request re-fires under the type add-ons use.
        .onChange(of: fencedMeta?.type) { loadMovieStreamsIfNeeded(); loadRatings() }
        .onChange(of: currentRatingsRequest) { loadRatings() }
        .onChange(of: fencedMeta?.id) {
            captureHero()
            langChips = []; langChipsKey = nil   // new title: reset the language chips before recomputing
            castMembers = []; creditsKey = nil  // new title: reset the cast rail before refetching (H16)
            collection = nil; collectionKey = nil   // new title: drop the old franchise rail before refetching
            collectionNeighbors = nil   // ditto: drop the old release-order neighbors
            tripCollection = nil
            if effectiveType != "series" { loadMovieStreamsIfNeeded() }
            loadCredits()
            loadCollection()
            if let m = fencedMeta { loadSimilar(m); loadRatings(); loadWatchProviders(); loadReleaseDates() }
            refreshLanguageChips()
        }
        .onChange(of: CoreBridge.emptyInlineMovieID(in: core.metaDetails), initial: false) { _, readyID in
            if readyID == metaRequestID, core.canLoadEmptyInlineMovie(metaRequestID) {
                loadMovieStreamsIfNeeded()
            }
        }
        .onChange(of: core.streamsEpoch, initial: false) { _, _ in
            refreshLanguageChips()   // recompute the "Also available in" chips as more sources answer
        }
    }

    // MARK: Metadata recovery

    /// The engine request identity may move to a recovered IMDb ID. The route identity remains `id`
    /// and continues to feed source catalog roles and TMDB-number extraction.
    private var metaRequestID: String { recoveredIMDbID ?? id }

    private var currentMetaResolution: DetailMetaRecoveryPolicy.Resolution? {
        core.detailMetaResolution(for: metaRequestID)
    }

    /// Some catalog add-ons select a raw `tmdb:`/`tvdb:` path but return a canonical IMDb meta item.
    /// The selected-ID fence proves the ready item belongs to this request before its different ID is
    /// adopted, so the A-back-B residency guard remains intact.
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

    private var metaUnavailable: Bool {
        guard !LiveTypes.contains(type), fencedMeta == nil, metaIsTerminalOrStalled else { return false }
        if metaRequestID.hasPrefix("tt") { return true }
        return metaRecoveryAttempted && !metaRecoveryInFlight
    }

    private var metaUnavailablePage: some View {
        ScrollView {
            VStack(spacing: Theme.Space.lg) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundStyle(Theme.Palette.accent)
                Text("Details unavailable")
                    .font(Theme.Typography.screenTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text("This catalog item could not be matched to metadata your installed add-ons can load.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 720)
                Button("Try Again") { retryMeta() }
                    .buttonStyle(PrimaryActionStyle())
                    .focused($loadingFocused)
                    .tvDetailEntryFocus($loadingFocused, true, slot: .retry)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.vertical, 120)
        }
    }

    private func runMetaWatchdog(requestID: String, attempt: Int) async {
        guard !LiveTypes.contains(type) else { return }
        metaWatchdogExpired = false
        guard fencedMeta == nil else { return }
        try? await Task.sleep(for: .seconds(Self.metaWatchdogSeconds))
        guard !Task.isCancelled,
              requestID == metaRequestID,
              attempt == metaAttempt,
              fencedMeta == nil else { return }
        VXProbe.log(
            "detail",
            "meta watchdog expired id=\(VXProbeRedaction.identityToken(requestID))"
        )
        metaWatchdogExpired = true
    }

    private func recoverMetaIfNeeded() async {
        guard !LiveTypes.contains(type),
              fencedMeta == nil,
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
        // RE-ARM ON A PRE-NETWORK CANCEL. `metaRecoveryAttempted` is the one-attempt-per-page latch that
        // `metaUnavailable` reads to decide the page is dead, and it is claimed BEFORE the lookup below.
        // This task is keyed on `metaRecoveryTaskID`, so any engine republish that moves the resolution
        // (an add-on answering late, a republished meta) cancels and restarts it - and the restart used to
        // find the latch already consumed and bail, permanently showing "Details unavailable" even though
        // NO lookup had ever completed. Give the latch back whenever the attempt is cancelled before it
        // produced an answer; a completed attempt (resolved or not) keeps it, so the one-attempt rule and
        // the Try Again button behave exactly as before.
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
            core.loadMeta(type: requestType, id: imdb, streamType: requestType, streamId: imdb)
        } else {
            core.loadMeta(type: requestType, id: imdb)
            if requestType != "series" { loadMovieStreamsIfNeeded() }
        }
        loadCredits()
        loadCollection()
        loadRatings()
        loadWatchProviders()
        loadSimilarFallback()
    }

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

    /// The IMDb id to fetch MDBList ratings for: prefer the meta's imdb `defaultVideoId` (tt...) when the
    /// catalog id is non-imdb (tmdb:/kitsu:), else the catalog id when it is itself an imdb id.
    ///
    /// SCOPE, because this value used to be handed to the source paths as well and that was the residual of
    /// the inline-resolution defect: MDBList, credits, financials, and the collection rail are all IMDb-keyed
    /// services, so a tt-only shape is CORRECT here and this reads `defaultVideoId` raw on purpose. It is not
    /// correct for the pool, which is why the source paths now read `sourceIndexIdentityID` below.
    private var ratingsImdbID: String? {
        if let dv = fencedMeta?.behaviorHints?.defaultVideoId, dv.hasPrefix("tt") { return dv }
        return metaRequestID.hasPrefix("tt") ? metaRequestID : nil
    }

    /// The identity ROLES this page hands to the SOURCE paths (Singularity pool + the IMDb-keyed TorBox
    /// index). The page states what each id IS and lets the ONE shared resolver rank them; it does not pick.
    ///
    /// The catalog id is `self.id` (what the user opened) and the default-video id comes from the ID-FENCED
    /// meta, so a still-resident previous title can neither supply an identity nor outrank this page's own.
    /// Movie and live pages have no episode, so `currentVideoID` is nil here by construction.
    ///
    /// WHY IT IS NOT `ratingsImdbID`: that value is tt-only and nil for a TMDB-keyed catalog entry, which used
    /// to leave a tmdb-opened title contributing nothing at all on tvOS.
    private var sourceIndexRoles: SourceIndexIdentity.Roles {
        SourceIndexIdentity.Roles(
            catalogID: id,
            defaultVideoID: fencedMeta?.behaviorHints?.defaultVideoId,
            currentVideoID: nil,
            kind: SourceIndexIdentity.ContentKind.from(type: effectiveType, liveTypes: LiveTypes.all)
        )
    }

    @ViewBuilder private func ratingChip(videoID: String?) -> some View {
        if presenter.request == nil, liveChannelPage == nil {
            TrackerActionsButton(expectedID: metaRequestID, expectedType: effectiveType) {
                downloadLaunchID = nil
                randomPlayIntent?.revoke()
                WatchPartyLobby.shared.sources.manualPick(videoID: videoID)
            }
        }
    }

    /// The pool `content_key` for this title (P1). Movies/series key on the imdb id (no season/episode here,
    /// since the detail lists all sources across episodes). nil when no imdb id is known -> the feature no-ops.
    private var languageContentKey: String? {
        SubtitleReleaseFingerprint.contentKey(imdbId: ratingsImdbID)
    }

    /// P1: compute the "Also available in" chips from (a) languages PARSED from the loaded stream names and
    /// (b) the crowd-sourced language index, then fire-and-forget a name-provenance contribution. Gated on
    /// `features.languageIndex` inside the clients; de-duped by owner, selection and language codes as
    /// sources arrive. Fail-soft: any miss leaves the row hidden.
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
            let snapshot = core.streamGroups()
            // AGGREGATE across EVERY loaded source (all add-ons), scanning BOTH `name` AND `description` per
            // stream, then split into AUDIO vs SUBTITLE claims. The heavy flatten + regex parse runs OFF the
            // main thread; audioSubCodes is pure/static so it is safe to call from the detached task.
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
            // Community index + TMDB spoken_languages fetched in PARALLEL: the two verification sources. Both
            // fail soft to nil (no signal), so a missing source never falsely contradicts an audio claim.
            async let availabilityTask = LanguageIndexClient.fetch(contentKey: contentKey)
            async let spokenTask = TMDBClient.spokenLanguages(imdbID: imdb, type: mediaType)
            let availability = await availabilityTask
            let tmdbSpoken = await spokenTask
            guard current() else { return }
            langChipsKey = key
            // VERIFY: drop a name-only AUDIO language contradicted by BOTH TMDB and the community (the false-
            // claim fix, e.g. a Korean-only file whose release name says "English"). Subtitle + corroborated
            // codes are kept; nothing is dropped when a verification source is missing.
            langChips = LanguageIndexClient.verifiedAvailabilityChips(observedAudio: observed.audio,
                                                                      observedSub: observed.sub,
                                                                      availability: availability,
                                                                      tmdbSpoken: tmdbSpoken)
            Task.detached {
                await LanguageIndexClient.contribute(contentKey: contentKey,
                                                     audioLangs: observed.audio,
                                                     subLangs: observed.sub,
                                                     provenance: "name")
            }
        }
    }

    /// "Also available in" chips row (P1). Rendered only when the language merge produced something. A
    /// wrapping run of chips showing the FULL localized language NAMES (English · Français …, H11 - port of
    /// the iOS #8 fix; the label is already Locale-resolved by LanguageIndexClient), styled with Theme surface
    /// tokens. Names are wider than the old 2-letter codes, so fewer per row. No add-on wording: these are
    /// just the languages this title is available in.
    @ViewBuilder private var languageChips: some View {
        if !langChips.isEmpty {
            // These wrapped rows are display-only, not focus stops. Their count can be 0/1/many; the owning
            // movie detail page's Up handler remains the single escape route for every lower focusable rail.
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Also available in")
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                let perRow = 4
                let rowStarts = Array(stride(from: 0, to: langChips.count, by: perRow))
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ForEach(rowStarts, id: \.self) { start in
                        HStack(spacing: Theme.Space.sm) {
                            ForEach(langChips[start..<min(start + perRow, langChips.count)], id: \.code) { chip in
                                Text(chip.label)
                                    .font(Theme.Typography.label.weight(.semibold))
                                    .foregroundStyle(Theme.Palette.textSecondary)
                                    .padding(.horizontal, 16).padding(.vertical, 8)
                                    // Glass the static "Also available in" language pill: a non-selected
                                    // glass chip so it reads as raised VortX chrome, not a flat surface fill.
                                    .vortxGlassChip(selected: false)
                                    .accessibilityLabel(chip.label)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 1000, alignment: .leading)
        }
    }

    private func heroOverview(_ item: CoreMetaItem) -> String? {
        if let text = item.description, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        guard let imdb = ratingsImdbID, creditsViewer == feedback.viewer,
              creditsKey == effectiveType + ":" + imdb else { return nil }
        return fallbackOverview
    }

    /// H16: fetch the full cast (who-played-who + headshots) from the keyless TMDB credits edge, keyed per
    /// imdb id so meta arriving after the tt-only first load doesn't refetch. Works with meta=nil (a
    /// hub-seeded tt not yet in Cinemeta). Fail-soft: a miss leaves the meta-cast fallback rail.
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
                fallbackOverview = result.overview
                CastMatchCredits.remember(result, type: requestedType, imdb: imdb, for: viewer)
            }
        }
    }

    /// Fetch this movie's franchise/collection (TMDB belongs_to_collection -> parts, release order) from the
    /// keyless edge, keyed per imdb id so meta arriving after the tt-only first load doesn't refetch (works
    /// with meta=nil for a hub-seeded tt). Movies only. Fail-soft: a standalone film / miss leaves the row
    /// hidden. ONE fetch now also reports the movie's own TMDB id, so the release-order previous/next
    /// neighbors are derived from the SAME payload (MediaRelations.releaseNeighbors) — no second request.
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

    /// Fetch MDBList ratings for this title (no-op without a key / imdb id). Fail-soft: leaves the row
    /// hidden on any miss. Skipped for live channels, which carry no ratings.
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
            // VortX's keyless ratings service first (IMDb / RT / Metacritic / TMDB, no user key needed), then
            // reach for the user's own MDBList key ONLY to fill what VortX did not return. Mirrors iOS so both
            // surfaces show the same ratings row for every user, keyed or not (tvOS previously showed nothing
            // unless an MDBList key was set).
            let vx = await VortXRatingsClient.ratings(imdbID: requested.id, type: requested.type)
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
        guard showFinancials, effectiveType == "movie", let item = fencedMeta, item.type == "movie",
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

    /// Fetch theatrical + digital release dates (no-op for series / no key / no imdb id). Fail-soft; the row hides on a miss.
    private func loadReleaseDates() {
        guard type != "series", let imdb = ratingsImdbID, releaseDates == nil else { return }
        Task {
            let d = await TMDBClient.releaseDates(imdbID: imdb, type: type)
            await MainActor.run { releaseDates = d }
        }
    }

    /// The id to dispatch a movie/live stream request with: the meta's imdb `defaultVideoId` (tt...) when
    /// the catalog id is non-imdb (tmdb:/kitsu:), else the catalog id. Falls back to the catalog id before
    /// the meta loads. Matches official Stremio (and the engine's guess_stream), which key movie streams on
    /// default_video_id so imdb add-ons match.
    /// ID-FENCED (REQ-260721-30): it reads the meta only when that meta's own id is this page's id. It used
    /// to read the shared singleton directly, AROUND the residency guard, so title B could dispatch title A's
    /// still-resident default video id.
    ///
    /// It is deliberately NOT the pool identity. The pool key is a canonical title head; a stream request must
    /// carry the add-on's OWN video id verbatim, coordinates included, or imdb-keyed add-ons stop matching.
    /// Same title, different required shape: do not "unify" these two by canonicalizing this one.
    private var movieStreamId: String {
        if liveChannelPage?.provider != nil { return id }
        if let dv = fencedMeta?.behaviorHints?.defaultVideoId, !dv.isEmpty, dv != metaRequestID { return dv }
        return metaRequestID
    }

    /// The engine Unload -> Load for a movie/live "Re-find sources", wired into `CoreStreamList`. Uses the SAME
    /// stream args `loadMovieStreamsIfNeeded` dispatches, so imdb-keyed add-ons still match on the re-query.
    private func performMovieRefindLoad() {
        guard liveChannelPage?.isCurrent != false else { return }
        core.refindSources(type: effectiveType, id: metaRequestID,
                           streamType: effectiveType, streamId: movieStreamId, liveProvider: liveChannelPage?.provider)
    }

    /// The AUTHORITATIVE type for the stream request + series/movie render: the loaded meta's type once
    /// resident, else the incoming `type`. The Collections/Trending HUB passes a TMDB movie/tv GUESS as `type`
    /// (TMDBClient), which for TV-movies / mini-series / anime disagrees with the type stream add-ons index the
    /// title under -> a type-scoped request matched no add-on ("No sources found" from the hub, while the same
    /// title worked from an add-on catalog carrying the engine's authoritative type). Keying off meta.type
    /// fixes both directions; falling back to `type` keeps behavior unchanged until meta loads.
    private var effectiveType: String {
        if liveChannelPage?.provider != nil { return type }
        if let t = fencedMeta?.type, !t.isEmpty { return t }
        return type
    }

    /// Dispatch the movie/live stream request with the imdb-preferring id, unless those streams are already
    /// resident. No-op for series and until this title's meta loaded. The hasStreams guard keys on the
    /// EFFECTIVE id so no re-dispatch loop forms once the imdb-keyed streams arrive.
    private func loadMovieStreamsIfNeeded() {
        guard effectiveType != "series", liveChannelPage?.provider == nil,
              liveChannelPage?.isCurrent != false else { return }
        // Relaxed guard (build 137): the old `meta?.id == id` gate blocked streams whenever Cinemeta meta
        // was nil (a new/unreleased tt not yet in Cinemeta -> "No sources found"). Fire either when this
        // title's meta is resident (the imdb-defaultVideoId path) OR, with meta still absent, directly on
        // the catalog id when it is itself an imdb tt (the hub-card case). Non-imdb ids without meta still
        // wait (their stream id only resolves from the meta). hasStreams keys on the effective id, so no
        // re-dispatch loop forms once the streams arrive.
        let metaResident = fencedMeta != nil
        guard metaResident || metaRequestID.hasPrefix("tt") else { return }
        let streamId = movieStreamId
        // Keep every ordinary response and usable inline source. Only a confirmed empty
        // inline-only movie can still need its first ordinary request.
        let details = core.metaDetails
        let hasStreams = details?.coversMovieLookup(for: metaRequestID, type: effectiveType,
                                                    streamID: streamId, isLive: liveChannelPage != nil) == true
        guard !hasStreams || (liveChannelPage == nil && streamId == metaRequestID
            && core.canLoadEmptyInlineMovie(streamId)) else { return }
        if effectiveType != type {
            VXProbe.log(
                "detail",
                "stream type corrected guess=\(type) meta=\(effectiveType) id=\(VXProbeRedaction.identityToken(metaRequestID))"
            )
        }
        core.loadMeta(type: effectiveType, id: metaRequestID, streamType: effectiveType, streamId: streamId)
    }

    /// Only provider identities can navigate. Preserve the selected page's explicit roles
    /// separately when that page has no IDs that can be matched to the provider.
    private var railCastMembers: [TMDBClient.CastMember] {
        guard let item = fencedMeta, item.showDetailCredits else { return [] }
        let local = item.detailCastCredits
        let people = DetailPresentation.cast(from: local)
        guard let imdb = ratingsImdbID, creditsViewer == feedback.viewer, creditsKey == effectiveType + ":" + imdb, !castMembers.isEmpty else { return people }
        return local.contains(where: { $0.character != nil }) ? people + castMembers : castMembers
    }

    @ViewBuilder private var orderedDetailSections: some View {
        let options = detailOptions
        ForEach(options.order, id: \.self) { section in
            switch section {
            case .cast:
                if !options.hideCast { castSection }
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

    @ViewBuilder private var castSection: some View {
        if !LiveTypes.contains(type), !railCastMembers.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(title: "Cast")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                        ForEach(railCastMembers) { member in
                            CastMemberCard(member: member)
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.lg)
                }
                HStack(spacing: Theme.Space.sm) {
                    DetailCreditsButton(rows: railCastMembers.map { .init(member: $0, targets: []) })
                    CastMatchButton(id: id, requestID: metaRequestID, type: effectiveType, route: $castMatchRoute)
                }
                .padding(.horizontal, Theme.Space.screenEdge)
            }
        }
        if !LiveTypes.contains(type), let directors = fencedMeta?.directors, !directors.isEmpty {
            creditLine("Director", directors)
        }
        if !LiveTypes.contains(type), let writers = fencedMeta?.writers, !writers.isEmpty {
            creditLine("Writer", writers)
        }
    }

    private func creditLine(_ title: LocalizedStringKey, _ names: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: names.prefix(3).map(\.addonDisplayText).joined(separator: ", ")).lineLimit(2)
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    /// The "Part of the … Collection" rail: every entry in this movie's TMDB collection in release order,
    /// each a PosterCard that opens its detail, mirroring the More-Like-This rail exactly. Shown only when
    /// the collection has more than one entry (a one-item "collection" is not a franchise).
    @ViewBuilder private var collectionSection: some View {
        if liveChannelPage == nil, type == "movie", effectiveType == "movie",
           let viewer = profiles.activeID, PlayerBrowseMenu.viewerReady,
           let match = FilmWatchOrders.bundled?.match(type: effectiveType, ids: [id, metaRequestID, ratingsImdbID].compactMap { $0 }) {
            FilmOrderRail(match: match, viewer: viewer)
        } else if let collection, collection.parts.count > 1 {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(eyebrow: "Collection", title: TMDBClient.collectionRowTitle(collection.name))
                if let plan = tripCollection, plan.viewer.isCurrent, !plan.films.isEmpty {
                    DownloadTripLink(list: .collection(plan.films))
                        .padding(.horizontal, Theme.Space.screenEdge)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                        ForEach(collection.parts) { item in
                            PosterCard(title: item.name, poster: item.poster,
                                       type: item.type, id: item.id)
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.lg)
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
        if let dv = fencedMeta?.behaviorHints?.defaultVideoId { ids.insert(dv) }
        return ids
    }

    /// The EXPLICIT relation entries (prequel/sequel/related) the meta add-on attached, parsed
    /// straight off the FENCED meta — no fetch, no stored state — so a title change can never show
    /// a previous title's rail: the fence yields nil for the new page until its own meta lands.
    /// A meta without relation fields yields [] and no rail is rendered (never faked). Series and
    /// anime run through the same path (anime ids keep their real kitsu:/anilist:/mal: identity).
    private var mediaRelations: [MediaRelations.Entry] {
        guard let m = fencedMeta, !LiveTypes.contains(type) else { return [] }
        return MediaRelations.entries(from: m.links, selfIDs: selfRelationIDs)
    }

    /// The relations rail: each entry a focusable, tappable PosterCard (the SAME card + navigation
    /// lifecycle as More Like This) with its declared kind as a small caption. Header says
    /// "Prequels & Sequels" only when a prequel/sequel is actually declared; otherwise "Related".
    @ViewBuilder private var relationsSection: some View {
        let items = mediaRelations
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(eyebrow: "Relations",
                           title: items.contains { $0.kind != .related } ? "Prequels & Sequels" : "Related Titles")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                        ForEach(items, id: \.identity) { item in
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                Text(item.kind.label)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                PosterCard(title: item.name, poster: item.poster,
                                           type: item.type, id: item.id)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.lg)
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
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(eyebrow: "Collection", title: "Previous & Next (Release Order)")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                        if let previous = neighbors.previous {
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                Text("Previous (earlier release)")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                PosterCard(title: previous.name, poster: previous.poster,
                                           type: previous.type, id: previous.id)
                            }
                        }
                        if let next = neighbors.next {
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                Text("Next (later release)")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                PosterCard(title: next.name, poster: next.poster,
                                           type: next.type, id: next.id)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.lg)
                }
            }
        }
    }

    /// Trailers & Extras: every video TMDB lists for the title, played in VortX's own player like the Trailer
    /// chip, with the YouTube app as the rescue if the in-app load fails.
    private var extrasSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if !titleVideos.isEmpty {
                RailHeader(title: "Trailers & Extras")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                        ForEach(titleVideos) { video in
                            Button { playExtra(video) } label: {
                                TitleExtraCard(video: video, width: 520,
                                               artwork: AnyView(EpisodeThumbImage(url: video.thumbnail?.absoluteString)),
                                               tenFoot: true)
                            }
                            .buttonStyle(CardFocusStyle(scale: 1.04))
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.lg)
                }
            }
        }
        .task(id: LiveTypes.contains(type) ? nil : id) {
            titleVideos = []
            guard !LiveTypes.contains(type) else { return }
            let requested = id
            let videos = await TMDBClient.titleVideos(metaID: requested, type: effectiveType)
            guard !Task.isCancelled, id == requested else { return }
            titleVideos = videos
        }
    }

    @MainActor private func playExtra(_ video: TMDBClient.TitleVideo) {
        guard let m = fencedMeta, TrailerRequest.videoID(video.key) != nil,
              let action = beginTrailerAction(m) else { return }
        let label = "\(m.name) · \(video.name)"
        trailerActionTask = Task { @MainActor in
            guard ownsTrailerAction(action) else { return }
            let result = await YouTubeDirectResolver.resolve(videoID: video.key, maxHeight: 1080)
            guard ownsTrailerAction(action) else { return }
            if let resolved = result {
                // The viewer picked this very clip, so nothing else stands in for it.
                let opening = await TrailerOpening.choose(resolved.videoURL, youTubeID: video.key) { ownsTrailerAction(action) }
                guard opening.plays, ownsTrailerAction(action) else { return }
                let stopsEarly = opening == .firstMinute
                presenter.request = PlaybackRequest(url: resolved.videoURL, title: label, isTrailer: true,
                                                    trailerYouTubeID: stopsEarly ? nil : video.key,
                                                    trailerStopsEarly: stopsEarly, audioSidecarURL: resolved.audioURL)
                return
            }
            guard let url = TrailerRequest(title: label, youTubeID: video.key, directURL: nil)
                .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode) else { return }
            presenter.request = PlaybackRequest(url: url, title: label, isTrailer: true, trailerYouTubeID: video.key)
        }
    }

    @ViewBuilder private var moreLikeThisSection: some View {
        let visible = similarViewer == feedback.viewer && similarTitle == metaRequestID ? feedback.visible(similarItems) : []
        if !visible.isEmpty, let actions = RecommendationActions(similarViewer, notice: $recommendationNotice) {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(title: "More Like This")
                DetailRelatedPages(items: visible) { page in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                            ForEach(page, id: \.recommendationIdentity) { item in
                                PosterCard(title: item.name, poster: item.poster,
                                           type: item.type, id: item.id, onNotInterested: { actions.hide(item) })
                            }
                        }
                        .padding(.horizontal, Theme.Space.screenEdge)
                        .padding(.vertical, Theme.Space.lg)
                    }
                }
                .id(metaRequestID)
            }
        }
    }

    private func loadSimilar(_ meta: CoreMetaItem) {
        guard let viewer = feedback.viewer else { return }
        guard !LiveTypes.contains(type) else { return }
        // No genres to seed the add-on similarity walk with: fall back to the meta-independent TMDB
        // recommendations path so the rail still fills (#29).
        guard !meta.genres.isEmpty else { loadSimilarFallback(); return }
        let postPlay = PostPlayCatalog.capture(id: meta.id, type: meta.type)
        let requestedTitle = metaRequestID
        Task {
            let items = await AddonClient.similar(type: type, excludingId: id, genres: meta.genres, title: meta.name)
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID else { return }
            var merged = items
            // When a TMDB key is set, prepend TMDB recommendations (deduped) for richer "more like this".
            if ApiKeys.tmdbKey() != nil, let imdb = ratingsImdbID {
                let existing = Set(items.map(\.id))
                let recs = await AddonClient.tmdbSimilar(type: type, imdbID: imdb)
                    .filter { $0.id != id && $0.id != imdb && !existing.contains($0.id) }
                merged = recs + items
            }
            // Never clobber an already-filled rail (the #29 fallback) with an empty meta-seeded result.
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID, !merged.isEmpty else { return }
            similarTitle = requestedTitle
            similarViewer = viewer
            similarItems = merged
            postPlay?.setRelated(merged)
        }
    }

    /// #29: meta-independent "More Like This". A title Cinemeta doesn't know (a hub/custom-category card)
    /// never loads a meta, so the meta-gated `loadSimilar` never ran and the rail stayed empty while Play
    /// worked (streams fire directly on the tt id). TMDB recommendations key on the tt id alone, so fetch
    /// them directly. Fail-soft, and it only fills while the rail is still empty, so a later richer
    /// meta-seeded result is never clobbered.
    private func loadSimilarFallback() {
        guard let viewer = feedback.viewer else { return }
        guard !LiveTypes.contains(type), (similarItems.isEmpty || similarViewer != viewer || similarTitle != metaRequestID),
              let imdb = ratingsImdbID, ApiKeys.tmdbKey() != nil else { return }
        let postPlay = PostPlayCatalog.capture(id: metaRequestID, type: effectiveType)
        let requestedTitle = metaRequestID
        Task {
            let recs = await AddonClient.tmdbSimilar(type: effectiveType, imdbID: imdb)
                .filter { $0.id != id && $0.id != imdb }
            guard !recs.isEmpty else { return }
            guard !Task.isCancelled, feedback.viewer == viewer, requestedTitle == metaRequestID, similarItems.isEmpty || similarViewer != viewer || similarTitle != metaRequestID else { return }
            similarTitle = requestedTitle
            similarViewer = viewer
            similarItems = recs
            postPlay?.setRelated(recs)
        }
    }

    @ViewBuilder private var whereToWatchSection: some View {
        if let avail = watchAvail, !avail.providers.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                RailHeader(title: "Where to Watch")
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
                                    img.resizable().scaledToFit().padding(56 * BundledLogo.plateInsetFraction)
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(Theme.Palette.surface1)
                                }
                                .frame(width: 56, height: 56)
                                .background(BundledLogo.plateFill)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                                Text(verbatim: provider.name.addonDisplayText)
                                    .font(Theme.Typography.label)
                                    .foregroundStyle(Theme.Palette.textTertiary)
                                    .lineLimit(1).frame(width: 80)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.sm)
                }
            }
        }
    }

    /// Legal streaming availability for the title in the viewer's region (TMDB watch/providers). Only
    /// runs with a TMDB key + an IMDb id; a nil result simply hides the section.
    private func loadWatchProviders() {
        guard !LiveTypes.contains(type), let imdb = ratingsImdbID else { return }
        Task {
            let avail = await TMDBClient.watchProviders(imdbID: imdb, type: type)
            await MainActor.run { watchAvail = avail }
        }
    }

    /// Feed the browse pages' hero cache with what this page knows. The engine resolved this meta
    /// through the add-on system, so it works for every id scheme (tt, tmdb:, tvdb:, anything).
    private func captureHero() {
        guard let heroAccess, heroAccess.isCurrent, let m = fencedMeta else { return }
        FocusedItemModel.noteMeta(access: heroAccess, id: m.id, type: m.type, title: m.name,
                                  backdrop: m.background ?? m.poster,
                                  allowsUltraHD: m.background != nil,
                                  releaseInfo: m.releaseInfo, imdbRating: m.imdbRating,
                                  runtime: m.runtime, overview: m.description, genres: m.genres)
    }

    /// Request a visible focus region after scrolling it into the hero viewport. The focus seat is paired with
    /// a delayed visibility heal because tvOS can apply scroll and tab-bar layout passes on different turns.
    /// No invisible control is inserted; every target is a title block or an existing action control.
    private func focusDetailRegion(_ region: DetailFocusRegion, using proxy: ScrollViewProxy) {
        guard region != .shell else {
            detailFocusRegion = .shell
            detailFocusTarget = nil
            return
        }
        // Focus recovery is a navigation aid, not a decorative transition. Respect the user's
        // Reduce Motion setting while still restoring the same top anchor and visible focus target.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            proxy.scrollTo(DetailFocusAnchor.top, anchor: .top)
        }
        DispatchQueue.main.async {
            detailFocusRegion = region
            detailFocusTarget = region
            TabBarHealer.heal("detail-focus-\(String(describing: region))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            TabBarHealer.heal("detail-focus-\(String(describing: region))+layout")
        }
    }

    /// Row-aware Up handling. The nearest row scope owns the command, so secondary -> primary -> top is
    /// explicit. Once `.top` owns focus there is intentionally no local handler; the next Up belongs to the
    /// shell/menu focus graph. Horizontal movement and Down are never intercepted.
    private func handleDetailMove(_ direction: MoveCommandDirection,
                                  from region: DetailFocusRegion,
                                  using proxy: ScrollViewProxy) {
        detailFocusRegion = region
        guard direction == .up,
              let next = TVDetailActionFocusPolicy.destination(
                from: region,
                direction: .up,
                state: TVDetailActionFocusPolicy.persistentTitleActions
              ) else { return }
        switch next {
        case .top, .primary, .secondary:
            focusDetailRegion(next, using: proxy)
        case .lower, .shell:
            // `.shell` is not a local target. This branch is retained for policy completeness; top has no
            // handler, so the real top -> shell transition remains native and cannot be swallowed here.
            detailFocusRegion = next
        }
    }


    // BEGIN RANDOM PICK EPISODE HELPERS
    private var randomEpisodeScope: String { "detail:\(metaRequestID):\(effectiveType)" }

    private func selectRandomEpisode(_ choice: RandomPickPolicy.Shuffle? = nil) {
        randomPlayIntent?.revoke() // A new manual action supersedes the Library Play request.
        guard let currentMeta = fencedMeta else { clearRandomEpisodePick(); return }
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
        guard let currentMeta = fencedMeta,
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
        guard randomEpisodeSession.ticket == origin, let currentMeta = fencedMeta,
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
            CoreEpisodeStreams(meta: route.meta, video: route.video, season: route.video.season ?? 0,
                               episodes: route.orderedEpisodes, autoPlayOnAppear: route.autoPlay,
                               randomPlayIntent: route.intent, suppressPreferenceAutoPlay: true)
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

    // BEGIN TV RANDOM PLAY SERIES ROUTE
    private func routeRandomSeriesPlay(meta: CoreMetaItem, primary: CoreVideo?) {
        guard autoPlayOnAppear, !didRouteRandomSeriesPlay, let intent = randomPlayIntent,
              intent.isPending else { return }
        let eligible = RandomPickPolicy.eligibleEpisodes(meta.videos ?? [], now: Date())
        // A queue's exact episode hint is never replaced by the first episode of a partial inventory.
        let selected: CoreVideo?
        if let initialVideoID {
            selected = eligible.first(where: { $0.id == initialVideoID })
        } else {
            selected = primary.flatMap({ eligible.contains($0) ? $0 : nil }) ?? eligible.first
        }
        guard let video = selected,
              intent.bind(meta: meta, video: video, core: core, profiles: profiles) else { return }
        didRouteRandomSeriesPlay = true
        randomSeriesPlayRoute = TVRandomSeriesPlayRoute(meta: meta, video: video,
                                                       episodes: (meta.videos ?? []).orderedBySeasonEpisode)
    }
    // END TV RANDOM PLAY SERIES ROUTE

    /// Series keep the hero + episode-list layout (the page below the hero is full of content).
    private func seriesPage(_ meta: CoreMetaItem, videos: [CoreVideo]) -> some View {
        // VortX's own watched set (the authority), then the same set widened by the optional Trakt episode
        // mirror for DISPLAY. Additive only: the union can add a tick to an episode VortX never saw, never
        // remove one it recorded. `seriesPrimaryEpisode` takes both because resume must be decided on the
        // local set alone (see its doc). Mirrors iOSDetailView.localWatchedSet / watchedSet exactly.
        let localWatched = profiles.activeUsesEngineHistory
            ? core.metaDetails.map { core.effectiveWatchedVideoIDs(for: $0) } ?? []
            : profiles.watchedVideoIds(forMeta: meta.id)
        let watched = localWatched.union(
            TraktEpisodeShadow.watchedVideoIDs(showIdentity: meta.id, videos: videos))
        // The (season, episode, id) ordering of EVERY video, sorted ONCE per page evaluation and then handed
        // to everything that needs it. It used to be re-derived per consumer - `seriesPrimaryEpisode` and
        // `resumeSeasonHint` each sorted, the hero's play link sorted again, and `CoreSeasonedEpisodes` read
        // the computed `meta.orderedEpisodes` inside EVERY episode row's NavigationLink destination, which on
        // a 2000-video series meant one full sort per row per D-pad press. One array, computed here.
        let ordered = videos.orderedBySeasonEpisode
        let primary = seriesPrimaryEpisode(ordered: ordered, watched: watched, localWatched: localWatched, metaID: meta.id)
        let offlineCopies = detailDownloads.playableDownloads(libraryID: meta.id, type: meta.type)
        let primaryProgress = primary.map { episodeProgress($0.video, metaID: meta.id) } ?? 0
        let primaryResumeSeconds = primary.flatMap {
            if $0.video.id == validInitialVideoID, let validInitialResumeSeconds {
                return validInitialResumeSeconds
            }
            return $0.isResume ? primaryEpisodeResumeSeconds($0.video, metaID: meta.id) : nil
        }
        // FIX (build 137): the series/season hero was chopped at the top + not full-bleed because the
        // backdrop lived INSIDE hero(), i.e. inside the VStack inside the ScrollView, so its
        // .ignoresSafeArea() could not escape the top nav-bar safe-area inset. Hoist FullBleedBackdrop +
        // heroTrailerLayer to a page-root ZStack sibling (matching moviePage/livePage/CoreEpisodeStreams),
        // so they sit at the screen edge and bleed under the nav bar + to the bottom overscan. hero() then
        // drops its own (now duplicated) backdrop + trailer layer (see hero()).
        return ScrollViewReader { proxy in
            ZStack {
                // Carry the .fit/.fill branch EXACTLY: .fill when a real landscape background exists (the
                // common case, full-bleed, never pillarboxed); .fit only when a series falls back to its
                // portrait poster (no landscape background), to avoid cropping the tall art.
                FullBleedBackdrop(url: meta.background ?? meta.poster,
                                  contentMode: (meta.type == "series" && meta.background == nil) ? .fit : .fill,
                                  allowsUltraHD: meta.background != nil)
                heroTrailerLayer(meta).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        Color.clear.frame(height: 0).id(DetailFocusAnchor.top)
                        if !offlineCopies.isEmpty {
                            DownloadedTitleChoices(copies: offlineCopies, onPlay: playDownloadedCopy)
                        }
                        hero(meta, primaryEpisode: primary?.video, primaryIsResume: primary?.isResume == true,
                             primaryResumeSeconds: primaryResumeSeconds,
                             primaryProgress: primaryProgress,
                             orderedEpisodes: ordered,
                             scrollToContent: {
                                 withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                                     proxy.scrollTo("detailContent", anchor: .top)
                                 }
                             },
                             onDetailMove: { direction, region in
                                 handleDetailMove(direction, from: region, using: proxy)
                             })
                        if videos.isEmpty {
                            SeriesReminderButton(meta: meta).id(meta.id)
                                .padding(.horizontal, Theme.Space.screenEdge)
                            SupplementalEpisodeChoices(meta: meta, core: core) { choice in
                                didRouteRandomSeriesPlay = true
                                randomPlayIntent?.revoke()
                                supplementalChoice = choice
                            }
                            .padding(.horizontal, Theme.Space.screenEdge)
                            .id("detailContent")
                            .modifier(TVDetailTrailerPosition(untilPassed: true))
                        } else {
                            HStack(spacing: Theme.Space.md) {
                                SeriesReminderButton(meta: meta).id(meta.id)
                                if !meta.indicatesLive, meta.showDetailCredits, meta.permitsRelease,
                                   let candidate = PlaybackTitleQueuePolicy.Candidate(
                                    contentID: meta.id, type: effectiveType, title: meta.name
                                ) { PlaybackTitleQueueButton(candidate: candidate, onInteraction: { randomPlayIntent?.revoke() }) }
                            }
                            .padding(.horizontal, Theme.Space.screenEdge)
                            CoreSeasonedEpisodes(meta: meta, videos: videos,
                                                 orderedEpisodes: ordered,
                                                 watched: watched,
                                                 initialSeason: resumeSeasonHint(ordered: ordered, metaID: meta.id) ?? primary?.video.season,
                                                 initialTraktSessionID: initialTraktNextEpisodeOffer == nil ? nil : initialTraktSessionID,
                                                 initialContinueWatchingIntent: initialTraktNextEpisodeOffer == nil ? nil : initialContinueWatchingIntent,
                                                 initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                                 playbackQueueToken: playbackQueueToken,
                                                 episodeNumberingPrivate: initialTraktSessionID != nil ||
                                                     initialContinueWatchingIntent?.source.isPrivate == true,
                                                 onSeasonPickerFocus: {
                                                     proxy.scrollTo(CoreSeasonedEpisodes.seasonPickerAnchor, anchor: .center)
                                                 }, onShuffle: { selectRandomEpisode($0) }, detailSeason: $detailSeason)
                                .id("detailContent")
                                .modifier(TVDetailTrailerPosition(untilPassed: true))
                        }
                        orderedDetailSections
                            .onMoveCommand { handleDetailMove($0, from: .lower, using: proxy) }
                    }
                    .padding(.bottom, Theme.Space.xl)
                }
            }
        }
        .observeDetailTrailerCovers()
        .trailerExpandControl()
        .trailerIdleScope()
        .tvDetailEntryFocus($detailFocusTarget, .primary, slot: .series)
        .onAppear { routeRandomSeriesPlay(meta: meta, primary: primary?.video) }
        .onChange(of: videos, initial: false) { _, _ in routeRandomSeriesPlay(meta: meta, primary: primary?.video) }
        // Show-level watched rollup (issue #143): a series reads as watched once every AIRED, regular-season
        // episode is watched, so unaired episodes and Season 0 specials never hold a finished show back, and a
        // series whose episodes were MARKED (not played) still flips the poster badge even though the engine's
        // library `times_watched` stays 0. Read-only: fed into WatchedIndex, never a write. Recomputed when the
        // watched set changes (a mark) or the episode list streams in.
        .onAppear {
            guard !videos.isEmpty else { return }
            WatchedIndex.shared.noteSeriesWatched(meta.id,
                isFullyWatched: SeriesWatched.isFullyWatched(videos: videos, watched: watched))
        }
        .onChange(of: watched) {
            guard !videos.isEmpty else { return }
            WatchedIndex.shared.noteSeriesWatched(meta.id,
                isFullyWatched: SeriesWatched.isFullyWatched(videos: videos, watched: watched))
        }
        .onChange(of: videos) {
            guard !videos.isEmpty else { return }
            WatchedIndex.shared.noteSeriesWatched(meta.id,
                isFullyWatched: SeriesWatched.isFullyWatched(videos: videos, watched: watched))
        }
    }

    /// Movies get the full-bleed cinematic page. H12+H15 ANCHORED LAYOUT (owner 16:50): the FIRST SCREEN is
    /// a self-contained page sized to a full viewport height (`firstScreenHeight`, ~one tvOS canvas): the
    /// title/logo + meta + description block sits UP near the top, and the action band (language chips,
    /// trailer chip, and the Watch/Sources CoreStreamList) is pinned to the BOTTOM of that first screen by a
    /// flexible Spacer, so it is always fully visible on open with nothing cut off. Initial focus lands on
    /// Watch (CoreStreamList's own .defaultFocus). Everything below the fold (cast H16, Where to Watch, More
    /// Like This) sits in a SECOND section that only scrolls into view when the user deliberately navigates
    /// DOWN past the action band. This is the standard first-party tvOS detail pattern; it fixes the cut-off
    /// Watch button (H12) and removes the upward focus trap (H15) because the first screen's focus chain is
    /// fixed. The focus engine itself is untouched: only layout containers and a Spacer were added.
    ///
    /// 5a/6a (build 171): the bottom-anchor only holds while the first-screen content fits one viewport; a
    /// long synopsis grew the block past `firstScreenHeight`, collapsed the flexible Spacer, and pushed the
    /// Watch band DOWN (owner: "the button moves") AND scrolled the band into a region tvOS could not project
    /// focus back UP from, re-trapping the path to the tab bar (the H15 regression). The description is now
    /// clamped to a FIXED reserved line count, so its length can no longer change where the band lands: the
    /// Watch button holds one position across titles and the first-screen focus chain (Watch -> tab bar
    /// upward) stays fixed. Still non-focusable, so the focus engine is untouched.
    private func moviePage(_ m: CoreMetaItem) -> some View {
        ZStack {
            FullBleedBackdrop(url: m.background ?? m.poster, allowsUltraHD: m.background != nil)
            // #44: the muted, looping trailer fades in OVER the still backdrop (full-bleed, behind the
            // scrolling content). Non-focusable + no hit-testing, so the focus engine is untouched.
            heroTrailerLayer(m).ignoresSafeArea()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        Color.clear.frame(height: 0).id(DetailFocusAnchor.top)
                        // FIRST SCREEN: title block up top, action band anchored at the bottom.
                        VStack(alignment: .leading, spacing: Theme.Space.lg) {
                            Spacer().frame(height: 200)   // logo/description move UP (was 380)
                            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                titleOrLogo(m)
                                metaRow(m)
                                MovieWatchDetail(type: m.type, id: m.id)
                                financialsRow()
                                releaseDatesRow()
                                if !detailOptions.hideSynopsis, let d = heroOverview(m), !d.isEmpty {
                                    // 5a/6a (build 171): reserve space for a FIXED 3 lines (was an elastic 4)
                                    // so a short synopsis occupies the SAME height as a long one. The block above
                                    // the action band is now length-independent, so the bottom-anchored Watch
                                    // button holds one position across every title and the first screen can no
                                    // longer overflow into a scrolled state that traps the upward focus path.
                                    // Non-focusable, so Watch keeps default focus and the up-path is untouched.
                                    Text(verbatim: d.addonDisplayParagraph)
                                        .font(Theme.Typography.body)
                                        .foregroundStyle(Theme.Palette.textSecondary)
                                        .lineLimit(3, reservesSpace: true).lineSpacing(2)
                                        .frame(maxWidth: 1000, alignment: .leading)
                                }
                            }
                            .modifier(TVDetailTrailerPosition())
                            .focusable()
                            .focused($detailFocusTarget, equals: .top)
                            .accessibilityElement(children: .combine)
                            // Flexible gap pushes the action band down to the bottom of the first screen.
                            Spacer(minLength: Theme.Space.lg)
                            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                languageChips
                                CoreStreamList(title: m.name, profiles: profiles,
                                               meta: PlaybackMeta(libraryId: m.id, videoId: m.id,
                                                                  type: m.type.isEmpty ? effectiveType : m.type,
                                                                  name: m.name, poster: m.poster,
                                                                  season: nil, episode: nil),
                                               watchPartyOverview: detailOptions.hideSynopsis ? nil : m.description,
                                               detailVisits: detailVisits,
                                               retirePageTrailer: retireTrailerAction,
                                               cinemaIntro: $cinemaIntro,
                                               introRating: ratingsKey == currentRatingsRequest ? mdbRatings?.imdb : nil,
                                               titleMatchTarget: SourceTitleMatch.Target(title: m.name,
                                                   year: SourceTitleMatch.year(from: m.releaseInfo)),
                                               identityRoles: sourceIndexRoles,
                                               initialStartAtSeconds: validInitialResumeSeconds,
                                               initialResumeFromLink: initialResumeFromLink,
                                               initialTraktSessionID: initialTraktSessionID,
                                               initialContinueWatchingIntent: initialContinueWatchingIntent,
                                               initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                               autoPlayOnAppear: autoPlayOnAppear, randomPlayIntent: randomPlayIntent,
                                               playbackQueueToken: playbackQueueToken,
                                               randomPlayMetadata: fencedMeta, suppressPreferenceAutoPlay: suppressPreferenceAutoPlay || randomPlayIntent != nil,
                                               secondaryAction: hasFullTrailer(m, explicit: true) ? AnyView(trailerChip(m)) : nil,
                                               titleShareURL: titleShareURL,
                                               onDetailMove: { direction, region in
                                                   handleDetailMove(direction, from: region, using: proxy)
                                               },
                                               parentFocusTarget: $detailFocusTarget,
                                               performRefindLoad: { performMovieRefindLoad() })
                            }
                        }
                        .padding(.horizontal, Theme.Space.screenEdge)
                        .padding(.bottom, Theme.Space.lg)
                        .frame(minHeight: Self.firstScreenHeight, alignment: .top)   // first screen ~= one viewport tall (version-safe; no tvOS-17 containerRelativeFrame)
                        // Keep these secondary controls outside the fixed first screen.
                        HStack(spacing: Theme.Space.sm) {
                            DetailSynopsisButton(synopsis: heroOverview(m))
                            DetailOptionsButton(offersOriginal: originalDetailLogo(m) != nil)
                        }
                        .padding(.horizontal, Theme.Space.screenEdge)
                        .onMoveCommand { handleDetailMove($0, from: .lower, using: proxy) }
                        orderedDetailSections
                            .onMoveCommand { handleDetailMove($0, from: .lower, using: proxy) }
                    }
                    .padding(.bottom, Theme.Space.xl)
                }
            }
        }
        .observeDetailTrailerCovers()
        .trailerExpandControl()
        .trailerIdleScope()
    }

    private func originalDetailLogo(_ item: CoreMetaItem) -> String? {
        guard item.showDetailCredits else { return nil }
        return item.originalDetailLogo ?? l10n.originalLogo(for: metaRequestID, type: effectiveType)
    }

    /// The title block: an ERDB rating-baked logo (or the add-on's clearart logo) by id when available,
    /// otherwise the serif hero title text. Mirrors iOS `iOSDetailView.titleOrLogo`.
    @ViewBuilder private func titleOrLogo(_ m: CoreMetaItem) -> some View {
        // fanart.tv clearlogo first (when enabled), else the ERDB-aware add-on/metahub logo, else serif text.
        let original = detailOptions.preferOriginalArtwork ? originalDetailLogo(m) : nil
        ResolvedTitleLogo(id: original == nil ? (m.behaviorHints?.defaultVideoId ?? m.id) : nil, type: m.type,
                          fallbackLogo: original ?? l10n.logo(for: id) ?? m.logo,
                          maxWidth: 640, maxHeight: 200, shadowOpacity: 0.5, shadowRadius: 12,
                          accessibilityName: (l10n.title(for: id) ?? m.name).addonDisplayText) {
            heroTitleText(m)
        }
    }

    private func heroTitleText(_ m: CoreMetaItem) -> some View {
        Text(verbatim: (l10n.title(for: id) ?? m.name).addonDisplayText)
            .accessibilityAddTraits(.isHeader)
            .font(Theme.Typography.hero).tracking(-1.5)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(2).minimumScaleFactor(0.6)
            .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
    }

    /// Live channel page: the same full-bleed cinematic backdrop as a movie, but stripped of VOD chrome,
    /// no trailer chip, no movie-style synopsis paragraph, no skip/chapter UI. A red "LIVE" badge sits
    /// beside the title, then a now/next EPG strip (when the channel carries a schedule), and the
    /// channel's full source list lets the user pick a stream. The stream list carries the channel's
    /// live `type` in its `PlaybackMeta`, which the player reads via `LiveTypes` to engage live tuning
    /// and NO-OP resume/progress.
    // MARK: Dynamic dominant-color backdrop (helpers, kept OUT of the body chain for type-check budget)

    /// The art the tint derives from: the SAME background-else-poster pick the hero backdrop paints. Also
    /// the `.task(id:)` key, so a late meta hydrate (or a repoint to another title) recomputes.
    private var tintArtURL: String? {
        fencedMeta?.background ?? fencedMeta?.poster
    }

    /// Canvas with the dominant-color wash ramping in BELOW the hero (clear at the top, so the hero's
    /// canvas-fade seam stays seamless) and easing off toward the bottom. nil tint = today's flat canvas.
    private var dominantColorBackground: some View {
        ZStack {
            Theme.Palette.canvas.viewerBackground()
            if let dominantTint {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.30),
                    .init(color: dominantTint.opacity(0.25), location: 0.60),
                    .init(color: dominantTint.opacity(0.10), location: 1.0),
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }

    /// Off-main average-color compute (PosterImageLoader.averageColor, cached + downsampled); cross-fades
    /// the wash in. nil (no art / failure) keeps the plain canvas, the graceful fallback.
    private func recomputeTint() async {
        let tint = await PosterImageLoader.averageColor(tintArtURL)
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { dominantTint = tint }
    }

    private func livePage(_ m: CoreMetaItem) -> some View {
        ZStack {
            FullBleedBackdrop(url: m.background ?? m.poster, allowsUltraHD: m.background != nil)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    Spacer().frame(height: 380)
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
                            Text(verbatim: liveChannelPage?.channel.displayedTileName ??
                                 LiveAgendaCaption.displayText(m.name, event: !LiveGuideChannel.isLinearType(type)))
                                .font(Theme.Typography.hero).tracking(-1.5)
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .lineLimit(2).minimumScaleFactor(0.6)
                                .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                            liveBadge
                        }
                        metaRow(m)
                    }
                    epgStrip(m)
                    CoreStreamList(title: m.name, profiles: profiles,
                                   meta: PlaybackMeta(libraryId: m.id, videoId: m.id, type: type,
                                                      name: m.name, poster: m.poster,
                                                      season: nil, episode: nil),
                                   identityRoles: sourceIndexRoles,
                                   performRefindLoad: { performMovieRefindLoad() })
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.bottom, Theme.Space.xl)
            }
        }
    }

    /// Now/Next EPG strip for a live channel (tvOS twin of the iOS one; reuses the SAME `EPGSchedule`
    /// type, no duplicated selection logic). The schedule already rides in the meta JSON
    /// (`behaviorHints.hasScheduledVideos` + dated `videos[]`): no XMLTV/networking on the client.
    /// When `EPGSchedule` resolves, show a NOW row (title + "until <next start>") and a NEXT row
    /// (title + start time); otherwise fall back to the channel description. Display-only and
    /// non-focusable, so the focus order (title → source list) is unchanged. Times use the device
    /// LOCALE (short time), turning the UTC `released` into a local clock reading.
    @ViewBuilder private func epgStrip(_ m: CoreMetaItem) -> some View {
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
            .frame(maxWidth: 1000, alignment: .leading)
        } else if let d = m.description, !d.isEmpty {
            Text(verbatim: d.addonDisplayParagraph)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(3)
                .frame(maxWidth: 1000, alignment: .leading)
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

    /// Height of the anchored first screen of the movie detail (H12/H15). The tvOS SwiftUI canvas is
    /// 1080pt tall; after the top nav bar and the bottom overscan the usable band is ~900pt. Sizing the
    /// first section to this keeps the title block up top and the action band on the first screen without
    /// the tvOS-17-only `containerRelativeFrame`. A `minHeight` (not a fixed `frame`) so a very tall action
    /// band on a title with many chips grows rather than clips.
    private static let firstScreenHeight: CGFloat = 900

    /// Device-locale short-time formatter (UTC `released` → local clock reading). `static let` to
    /// avoid per-row allocation; locale/time-zone default to the device's current settings.
    private static let epgTime: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    /// The red "LIVE" pill that marks a live channel (the live counterpart to the VOD trailer / Watch
    /// affordances this page drops).
    private var liveBadge: some View {
        Text("LIVE")
            .font(Theme.Typography.eyebrow).tracking(1.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.Palette.danger, in: Capsule())
            .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
    }

    /// Full-bleed backdrop with a canvas-blended gradient and the title / metadata / synopsis on the
    /// lower band. The serif title is the editorial signature.
    private func hero(_ m: CoreMetaItem, primaryEpisode: CoreVideo? = nil, primaryIsResume: Bool = false,
                      primaryResumeSeconds: Double? = nil,
                      primaryProgress: Double = 0,
                      orderedEpisodes: [CoreVideo] = [],
                      scrollToContent: @escaping () -> Void,
                      onDetailMove: @escaping (MoveCommandDirection, DetailFocusRegion) -> Void) -> some View {
        // FIX (build 137): the backdrop + trailer layer are now hoisted to the seriesPage page-root ZStack
        // (so they bleed under the nav bar at the top + to the bottom overscan, like moviePage). hero() is
        // now a plain in-flow VStack: a leading Spacer pushes the title/actions block onto the lower band
        // where the FullBleedBackdrop's own bottom scrim keeps it readable. Mirrors moviePage exactly.
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Spacer().frame(height: 380)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                // This visible title/metadata block is the top focus destination for every lower rail.
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if detailOptions.preferOriginalArtwork, originalDetailLogo(m) != nil {
                        titleOrLogo(m)
                    } else {
                        Text(verbatim: m.name.addonDisplayText).accessibilityAddTraits(.isHeader)
                            .font(Theme.Typography.hero).tracking(-1.5)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(2).minimumScaleFactor(0.6)
                            .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                    }
                    metaRow(m)
                    financialsRow()
                    releaseDatesRow()
                    if !detailOptions.hideSynopsis, let d = heroOverview(m), !d.isEmpty {
                        Text(verbatim: d.addonDisplayParagraph)
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .lineLimit(3).lineSpacing(2)
                            .frame(maxWidth: 1000, alignment: .leading)
                    }
                }
                .focusable()
                .focused($detailFocusTarget, equals: .top)
                .accessibilityElement(children: .combine)
                // Playback and page actions stay below the visible focus anchor, in two semantic rows.
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    // Keep the playback/navigation row above the secondary integrations row. Each
                    // row is its own focus section, so up/down moves between semantic groups while
                    // left/right remains local to the currently focused row.
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        // PRIMARY: play/resume and episode navigation.
                        TVDetailActionRow(spacing: Theme.Space.sm,
                                          accessibilityLabel: String(localized: "Playback and episode actions"),
                                          onMoveCommand: { direction in onDetailMove(direction, .primary) }) {
                            if let primaryEpisode {
                                VStack(spacing: Theme.Space.xs) {
                                    NavigationLink {
                                        CoreEpisodeStreams(meta: m, video: primaryEpisode,
                                                           season: primaryEpisode.season ?? 0,
                                                           episodes: orderedEpisodes,
                                                           detailSeason: detailSeason,
                                                           initialStartAtSeconds: primaryResumeSeconds,
                                                           initialResumeFromLink: initialResumeFromLink && primaryEpisode.id == validInitialVideoID && validInitialResumeSeconds != nil,
                                                           initialTraktSessionID: initialTraktSessionID,
                                                           initialContinueWatchingIntent: initialContinueWatchingIntent,
                                                           initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                                           playbackQueueToken: playbackQueueToken?.routingToken(
                                                            contentID: m.id, videoID: primaryEpisode.id, type: m.type))
                                    } label: {
                                        Label(primaryEpisodeLabel(primaryEpisode, isResume: primaryIsResume,
                                                                  resumeSeconds: primaryResumeSeconds),
                                              systemImage: "play.fill")
                                    }
                                    .buttonStyle(PrimaryActionStyle())
                                    .focused($detailFocusTarget, equals: .primary)
                                    if primaryIsResume, primaryProgress > 0.01 {
                                        ProgressStripe(value: primaryProgress)
                                            .padding(.horizontal, Theme.Space.sm)
                                    }
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            if primaryEpisode == nil {
                                Button(action: scrollToContent) {
                                    Label(type == "series" ? "Episodes" : "Watch",
                                          systemImage: type == "series" ? "list.bullet" : "play.fill")
                                }
                                .buttonStyle(PrimaryActionStyle())
                                .focused($detailFocusTarget, equals: .primary)
                            } else {
                                Button(action: scrollToContent) {
                                    Label("Episodes", systemImage: "list.bullet")
                                }
                                .buttonStyle(ChipButtonStyle())
                            }
                        }

                        // SECONDARY: trailer, library, watchlist, ratings, and optional check-in.
                        TVDetailActionRow(spacing: Theme.Space.sm,
                                          accessibilityLabel: String(localized: "Trailer and title actions"),
                                          onMoveCommand: { direction in onDetailMove(direction, .secondary) }) {
                            if let episode = primaryEpisode {
                                WatchPartyEntry(meta: .init(libraryId: m.id, videoId: episode.id, type: "series",
                                    name: m.name, poster: m.poster, season: episode.season, episode: episode.episode),
                                    overview: detailOptions.hideSynopsis ? nil : heroOverview(m), artwork: m.poster,
                                    onInteraction: { randomPlayIntent?.revoke() })
                            }
                            DetailSynopsisButton(synopsis: heroOverview(m))
                            DetailOptionsButton(offersOriginal: originalDetailLogo(m) != nil)
                            // Library is the permanent secondary focus anchor. Trailer availability can change
                            // while metadata resolves, so it remains a neighbour rather than owning focus.
                            LibraryChip()
                                .focused($detailFocusTarget, equals: .secondary)
                            if hasFullTrailer(m, explicit: true) {
                                trailerChip(m)
                            }
                            if let titleShareURL { TVTitleShareChip(url: titleShareURL).id(titleShareURL) }
                            WatchlistChip()
                            ContentAdvisoryButton(subject: .init(type: m.type, id: m.id)) {
                                downloadLaunchID = nil
                                randomPlayIntent?.revoke()
                            }
                            ratingChip(videoID: primaryEpisode?.id)
                            if presenter.request == nil, liveChannelPage == nil {
                                TraktCommentsButton(expectedID: metaRequestID, expectedType: effectiveType) {
                                    downloadLaunchID = nil
                                    randomPlayIntent?.revoke()
                                    WatchPartyLobby.shared.sources.manualPick(videoID: primaryEpisode?.id)
                                }
                            }
                            // "I'm watching this" on Trakt, for a cinema or someone else's TV. A series checks
                            // into an EPISODE, so it passes the same episode the Play button above would start;
                            // a movie has none and passes nil. Hidden unless Trakt is connected and the action
                            // was turned on, so this costs a movie page nothing by default.
                            TraktCheckinChip(expectedID: metaRequestID, expectedType: effectiveType, season: primaryEpisode?.season, episode: primaryEpisode?.episode, videoID: primaryEpisode?.id)
                        }
                    }
                }
                .padding(.top, Theme.Space.xs)
            }
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.bottom, Theme.Space.lg)
        }
        // In-flow hero: the leading Spacer(380) reserves the top band for the hoisted full-bleed backdrop,
        // and the title/actions block sits on the lower scrimmed band. Greedy on width + leading aligned,
        // matching moviePage; no fixed minHeight (the backdrop now fills the page-root ZStack, not this view).
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Keep the still beneath the preview while the shared resolver looks for a trailer.
    /// A new full-screen presentation retires the whole attempt.
    @ViewBuilder private func heroTrailerLayer(_ m: CoreMetaItem) -> some View {
        if let target = heroTrailerTarget(m) {
            TrailerAutoplayView(metaID: m.id, type: m.type, defaultURL: target.fallbackURL,
                                defaultYouTubeID: target.youTubeID, detailTitle: m.permitsRelease ? m.name : nil)
                .id(target.presentation)
        }
    }

    private func heroTrailerTarget(_ m: CoreMetaItem) -> HeroTrailerTarget? {
        guard autoplayTrailers, !reduceMotion, !LiveTypes.contains(type), liveChannelPage == nil, presenter.request == nil,
              !trailerUnavailable, !randomEpisodeUnavailable, randomEpisodePreview == nil,
              randomEpisodeRoute == nil, randomSeriesPlayRoute == nil, supplementalChoice == nil,
              castMatchRoute == nil, recommendationNotice == nil,
              LiveStationPrivacy.permitsTrailer(m) else { return nil }
        let trailer = TrailerRequest.from(meta: m)
        return HeroTrailerTarget(fallbackURL: trailer?.playableURL,
                                 youTubeID: trailer?.directURL == nil ? trailer?.youTubeID : nil,
                                 presentation: presenter.requestGeneration)
    }

    private var titleShareURL: URL? {
        guard let m = fencedMeta, !LiveTypes.contains(type), m.behaviorHints?.hasScheduledVideos != true else { return nil }
        return VortXLink.titleShareURL(type: m.type, id: m.id)
    }

    private func hasFullTrailer(_ m: CoreMetaItem, explicit: Bool = false) -> Bool {
        !LiveTypes.contains(type) && LiveStationPrivacy.permitsTrailer(m)
            && TrailerRequest.from(meta: m, explicit: explicit) != nil
    }

    private func preferredTrailerYouTubeID(_ m: CoreMetaItem) async -> String? { await preferredTrailer(m)?.id }

    /// Resolve the preferred language once for both device and worker playback.
    private func preferredTrailer(_ m: CoreMetaItem) async -> (id: String, isLocalized: Bool)? {
        // D11: prefer a genuinely localized YouTube id (non-English prefs only), else the meta's default id.
        var yt = TrailerRequest.from(meta: m)?.youTubeID, isLocalized = false
        let languages = TMDBClient.preferredTrailerLanguages.filter { $0 != "en" }
        if !languages.isEmpty {
            let pick = await TMDBClient.preferredTrailerPick(metaID: m.id, type: m.type, preferredLanguages: languages)
            if pick.matchedPreferred, let localized = TrailerRequest.videoID(pick.key) {
                yt = localized
                isLocalized = true
            }
        }
        return yt.flatMap { $0.isEmpty ? nil : ($0, isLocalized) }
    }

    /// Trailer chip. Plays the meta's FULL trailer as a one-off through the player (no torrent, no meta,
    /// no progress / auto-next). Shown whenever the meta carries a trailer (direct stream or a YouTube id),
    /// on Lite the YouTube path resolves through the remote `trailer.vortx.tv/yt`, so the chip is no longer
    /// hidden there. The URL (incl. the D11 localized-id pick) is resolved on tap.
    @ViewBuilder private func trailerChip(_ m: CoreMetaItem) -> some View {
        if hasFullTrailer(m, explicit: true) {
            Button {
                startTrailerAction(m, external: false)
            } label: {
                Label("Trailer", systemImage: "movieclapper")
            }
            .buttonStyle(ChipButtonStyle())
            // #95 SECONDARY action (long-press): hand the trailer straight to the YouTube app. The
            // PRIMARY tap stays in-app playback; this is for viewers who prefer the YouTube app (its
            // account language/captions) or whose in-app path is failing. Only offered when the meta
            // actually carries a YouTube id (a direct-only trailer has nothing to open over there).
            .contextMenu {
                if TrailerRequest.from(meta: m)?.youTubeID != nil {
                    Button {
                        startTrailerAction(m, external: true)
                    } label: {
                        Label("Open in YouTube", systemImage: "arrow.up.forward.app")
                    }
                }
            }
        }
    }

    /// Keys the one run of a shelf trailer on the loaded meta: nil without a claim, so a page opened any other way
    /// starts no task, and the meta's id once it is loaded.
    private var shelfTrailerTaskID: String? {
        guard shelfTrailerClaim != nil else { return nil }
        return fencedMeta?.id
    }

    /// Runs the page's own Trailer action once for a Top Shelf trailer link: only when the loaded meta has a
    /// trailer and the claim answers, which it does once per parked link.
    @MainActor private func playShelfTrailerIfClaimed() async {
        guard let claim = shelfTrailerClaim, let m = fencedMeta, hasFullTrailer(m), claim() else { return }
        await playFullTrailerInApp(m)
    }

    /// #95 Capture at the tap, before any task can be scheduled. A later tap, dismissal,
    /// viewer change or intervening player presentation retires all pending work.
    private struct TrailerAction {
        let id: UUID
        let presentation: UUID
        let owner: PlaybackMutationTarget
        let meta: CoreMetaItem
        let stationRevision: UUID
    }

    private func retireTrailerAction() {
        trailerActionID = UUID()
        trailerActionTask?.cancel()
        trailerActionTask = nil
    }

    private func beginTrailerAction(_ m: CoreMetaItem) -> TrailerAction? {
        guard presenter.request == nil, fencedMeta?.hasSamePresentation(as: m) == true else { return nil }
        let owner = PlaybackMutationTarget.capture(core: core)
        guard owner.stillOwnsCurrentContext(core: core) else { return nil }
        retireTrailerAction()
        randomPlayIntent?.revoke()
        downloadLaunchID = nil
        detailVisits.send()
        return TrailerAction(id: trailerActionID, presentation: presenter.requestGeneration, owner: owner, meta: m,
                             stationRevision: LiveStationPrivacy.shared.revision)
    }

    private func ownsTrailerAction(_ action: TrailerAction) -> Bool {
        action.stationRevision == LiveStationPrivacy.shared.revision && !Task.isCancelled
            && action.id == trailerActionID && presenter.request == nil
            && action.presentation == presenter.requestGeneration && action.owner.stillOwnsCurrentContext(core: core)
            && fencedMeta?.hasSamePresentation(as: action.meta) == true
    }

    private func startTrailerAction(_ m: CoreMetaItem, external: Bool) {
        guard let action = beginTrailerAction(m) else { return }
        trailerActionTask = Task { @MainActor in
            guard ownsTrailerAction(action) else { return }
            if external { await openTrailerInYouTubeApp(action) }
            else { await playFullTrailerInApp(m, action: action) }
        }
    }

    @MainActor private func playFullTrailerInApp(_ m: CoreMetaItem, action tap: TrailerAction? = nil) async {
        // A shelf claim starts its own action and may only use the original trailer sources.
        guard !Task.isCancelled, let action = tap ?? beginTrailerAction(m), ownsTrailerAction(action),
              let request = TrailerRequest.from(meta: m, explicit: tap != nil) else { return }
        let title = "\(m.name) Trailer", started = Date()
        if let direct = request.directURL {
            let allowed = await AddonURLGuard.validate(direct, access: .publicNetwork) == nil
            guard ownsTrailerAction(action) else { return }
            if allowed {
                DirectTrailerSource.report("addon", since: started)
                presenter.request = PlaybackRequest(url: direct, title: title, isTrailer: true,
                                                    trailerYouTubeID: request.youTubeID)
                return
            }
            guard tap != nil || request.youTubeID != nil else {
                DirectTrailerSource.report("none", since: started)
                trailerUnavailable = true
                return
            }
        }
        let preferred = await preferredTrailer(m)
        guard ownsTrailerAction(action), tap != nil || preferred != nil else { return }
        let yt = preferred?.id
        let clip = await DirectTrailerSource.shared.clip(id: m.id, type: m.type, languages: TMDBClient.preferredTrailerLanguages,
                                                         hasLocalized: preferred?.isLocalized == true)
        guard ownsTrailerAction(action) else { return }
        if let clip {
            DirectTrailerSource.report(clip, since: started)
            presenter.request = PlaybackRequest(url: clip.picture, title: title, isTrailer: true,
                                                trailerYouTubeID: yt, audioSidecarURL: clip.sound)
            return
        }
        guard let yt else {
            DirectTrailerSource.report("none", since: started)
            trailerUnavailable = true
            return
        }
        let resolved = await YouTubeDirectResolver.resolve(videoID: yt, maxHeight: 1080)
        guard ownsTrailerAction(action), let url = resolved?.videoURL
                ?? TrailerRequest(title: title, youTubeID: yt, directURL: nil)
                    .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode) else {
            if ownsTrailerAction(action) { DirectTrailerSource.report("none", since: started) }
            return
        }
        let opening = await TrailerOpening.choose(url, youTubeID: yt) { ownsTrailerAction(action) }
        if opening != .abandoned {
            DirectTrailerSource.report("youtube", height: resolved?.height ?? 0, seconds: resolved?.seconds ?? 0,
                                       opening: opening.rawValue, since: started)
        }
        guard opening.plays, ownsTrailerAction(action) else { return }
        let stopsEarly = opening == .firstMinute
        presenter.request = PlaybackRequest(url: url, title: title, isTrailer: true, trailerYouTubeID: stopsEarly ? nil : yt,
                                            trailerStopsEarly: stopsEarly, audioSidecarURL: resolved?.audioURL)
    }

    @MainActor private func openTrailerInYouTubeApp(_ action: TrailerAction) async {
        guard let yt = await preferredTrailerYouTubeID(action.meta), ownsTrailerAction(action) else { return }
        YouTubeAppOpener.openTrailer(youTubeID: yt) { opened in
            guard !opened, ownsTrailerAction(action) else { return }
            trailerActionTask = Task { @MainActor in
                await playFullTrailerInApp(action.meta, action: action)
            }
        }
    }

    /// Ratings and facts share one line when they fit; with every provider's score present the ratings
    /// move to their own wrapping line above the facts instead of pushing the facts off the hero.
    private func metaRow(_ m: CoreMetaItem) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.md) {
                primaryRatings(m, wrapping: false)
                metaFacts(m)
            }
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                primaryRatings(m, wrapping: true)
                HStack(spacing: Theme.Space.md) { metaFacts(m) }
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
    }

    @ViewBuilder private func metaFacts(_ m: CoreMetaItem) -> some View {
        if let r = m.releaseInfo { Text(verbatim: r.addonDisplayText) }
        if let rt = m.runtime { Text(verbatim: rt.addonDisplayText) }
        let genres = m.genres
        if !genres.isEmpty { Text(verbatim: genres.prefix(3).map(\.addonDisplayText).joined(separator: " · ")).lineLimit(1) }
    }

    /// The PRIMARY rating position on the tvOS hero. VortX hosts the ratings backend, so this shows the FULL
    /// cross-provider set (IMDb star + RT / MC / TMDB, formatted once in `RatingsFormat`) once the keyless
    /// VortX ratings service resolves, and the engine metadata's IMDb rating INSTANTLY until then so the row
    /// never blanks. Both branches lead with the same accent star, so the extra scores fade in beside it with
    /// no reflow. Per-score fail-soft: a title with only IMDb keeps showing only IMDb.
    @ViewBuilder private func primaryRatings(_ m: CoreMetaItem, wrapping: Bool) -> some View {
        if let r = RatingPresentationPolicy.merged(ratingsKey == currentRatingsRequest ? mdbRatings : nil,
                                                   fallbackIMDb: m.imdbRating),
           case let tokens = RatingsFormat.tokens(r), !tokens.isEmpty {
            if wrapping {
                FlowLayout(spacing: Theme.Space.md) { ratingTokens(tokens) }
            } else {
                HStack(spacing: Theme.Space.md) { ratingTokens(tokens) }
            }
        }
    }

    private func ratingTokens(_ tokens: [RatingsFormat.Token]) -> some View {
        ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
            RatingScore(token: token, textSize: 20)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(token.label) \(token.value)")
        }
    }

    @ViewBuilder private func financialsRow() -> some View {
        if showFinancials, effectiveType == "movie", let item = fencedMeta, !item.indicatesLive,
           let amounts = DetailPresentation.amounts(item.boxOffice,
               tmdb: financials?.id == financialTitle ? financials?.values : nil) {
            DetailMoneyRow(amounts: amounts)
        }
    }

    /// "In theaters Mar 1, 2024  ·  Digital May 21, 2024" - both dates, each shown only when TMDB has it. Movies only.
    @ViewBuilder private func releaseDatesRow() -> some View {
        if type != "series", let d = releaseDates {
            let text = Self.releaseDatesText(d)
            if !text.isEmpty {
                Text(text).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
    }

    private static func releaseDatesText(_ d: TMDBClient.ReleaseDates) -> String {
        var parts: [String] = []
        if let t = d.theatrical { parts.append("In theaters \(t)") }
        if let g = d.digital { parts.append("Digital \(g)") }
        return parts.joined(separator: "  ·  ")
    }

    /// The season of the episode the viewer was LAST on (from the resume videoId), decoupled from the
    /// watched-gate seriesPrimaryEpisode applies. Opening Details from Continue Watching should land on the
    /// season you were last in, even if that episode is now marked watched (seriesPrimaryEpisode would jump to
    /// the next-unwatched season instead). nil when there is no resume position, so the caller falls back to the
    /// primary/next-unwatched season. seriesPrimaryEpisode still drives the Resume/Play button unchanged.
    /// `ordered` is the caller's already-sorted (season, episode, id) list, so the page sorts once instead of
    /// twice more inside this one helper.
    private func resumeSeasonHint(ordered: [CoreVideo], metaID: String) -> Int? {
        if let offer = initialTraktNextEpisodeOffer {
            return offer.matchingVideo(metaID: metaID, type: effectiveType, videos: ordered)?.season
        }
        if let preferredID = newerPlaybackVideoID ?? validInitialVideoID,
           let season = ordered.first(where: { $0.id == preferredID })?.season {
            return season
        }
        guard let videoId = core.detailEpisodePosition(id: metaID, type: effectiveType)?.videoId else { return nil }
        return ordered.first { $0.id == videoId }?.season
    }

    /// The hero's Resume/Play target. `watched` is the DISPLAY set (VortX ∪ the optional Trakt episode
    /// mirror) and picks the next unstarted episode; `localWatched` is VortX's OWN set and is the only
    /// thing allowed to veto a resume. Keeping them apart is what stops an optional mirror from overriding
    /// the account that owns the data (see the resume comment below). Twin of iOSDetailView's version.
    private func seriesPrimaryEpisode(ordered: [CoreVideo], watched: Set<String>,
                                      localWatched: Set<String>, metaID: String) -> (video: CoreVideo, isResume: Bool)? {
        if let offer = initialTraktNextEpisodeOffer {
            guard let video = offer.matchingVideo(metaID: metaID, type: effectiveType, videos: ordered),
                  !localWatched.contains(video.id) else { return nil }
            return (video, false)
        }
        if let preferred = DetailEpisodeTargetPolicy.preferred(
            orderedIDs: ordered.map(\.id), initialVideoID: validInitialVideoID,
            initialResumeSeconds: validInitialResumeSeconds, newerPlaybackID: newerPlaybackVideoID,
            localWatched: localWatched, watched: watched,
            initialIsExact: initialVideoID == nil && linkEpisodeVideoID != nil
                || (initialVideoID != nil && playbackQueueToken != nil),
            mayAdvanceTo: { ReleaseAgenda.episodeHasAired(ordered[$0].released) }),
           let video = ordered.first(where: { $0.id == preferred.videoID }) {
            return (video, preferred.isResume)
        }
        // A partial inventory cannot authorize a different episode while the exact CW target is absent.
        if newerPlaybackVideoID != nil || validInitialVideoID != nil { return nil }
        // RESUME is decided against VortX's OWN watched set, never the Trakt-unioned one. The resume
        // position and the local watched flag are two halves of one fact this device recorded: "you are
        // partway through this episode". A Trakt watched flag on that same episode is a staler claim from
        // an optional mirror (you finished it elsewhere, or on an account that scrobbles other devices),
        // and if it were allowed to answer here it would suppress the Resume button and jump the user to
        // the NEXT episode with their half-watched one silently abandoned. The VortX account is primary:
        // it alone decides where you are. Trakt only contributes below, to skip episodes VortX has no
        // record of at all.
        if let resume = core.detailEpisodePosition(id: metaID, type: effectiveType), resume.timeOffsetMs > 0,
           let video = ordered.first(where: { $0.id == resume.videoId }),
           !localWatched.contains(video.id) {
            return (video, true)
        }
        if let next = EpisodeDefaultSelectionPolicy.firstUnwatched(in: ordered, season: { $0.season },
                                                                   isWatched: { watched.contains($0.id) },
                                                                   mayAdvancePast: { ReleaseAgenda.episodeHasAired($0.released) }) {
            return ReleaseAgenda.episodeHasAired(next.released) ? (next, false) : nil
        }
        return EpisodeDefaultSelectionPolicy.fallback(in: ordered, season: { $0.season })
            .flatMap { ReleaseAgenda.episodeHasAired($0.released) ? ($0, false) : nil }
    }

    private func primaryEpisodeLabel(_ video: CoreVideo, isResume: Bool, resumeSeconds: Double? = nil) -> String {
        let prefix = isResume ? String(localized: "Resume") : String(localized: "Play")
        let base: String = {
            guard let season = video.season else { return "\(prefix) \(String(localized: "Episode")) \(video.episodeNumber)" }
            return "\(prefix) S\(season) E\(video.episodeNumber)"
        }()
        // On a resume, append where playback picks up ("Resume S1 E3 · 1:03"), the timestamp the button seeks to.
        if let timecode = resumeSeconds.flatMap(resumeTimecode) { return "\(base)  ·  \(timecode)" }
        return base
    }

    /// Only the selected episode can inherit the saved position.
    private func primaryEpisodeResumeSeconds(_ video: CoreVideo, metaID: String) -> Double? {
        guard let saved = core.detailEpisodePosition(id: metaID, type: effectiveType) else { return nil }
        guard saved.timeOffsetMs > 0, saved.videoId == video.id else { return nil }
        return saved.timeOffsetMs / 1000
    }

    // `seasonEpisodes` / `sortedEpisodes` used to live here. Both were byte-identical re-implementations of
    // the shared `Array<CoreVideo>.orderedBySeasonEpisode` (CoreModels), and `seriesPage` now sorts ONCE and
    // passes the result down, so nothing called them any more.

    private func episodeProgress(_ video: CoreVideo, metaID: String) -> Double {
        guard let saved = core.detailEpisodePosition(id: metaID, type: effectiveType), saved.videoId == video.id else { return 0 }
        return saved.progress
    }
}

/// Series episodes grouped by season: a season selector, then the chosen season's episodes with
/// thumbnails. Selecting an episode loads that episode's streams from the engine.
struct CoreSeasonedEpisodes: View {
    @Environment(\.layoutDirection) private var layoutDirection
    static let seasonPickerAnchor = "detailSeasonPicker"
    let meta: CoreMetaItem
    let videos: [CoreVideo]
    /// EVERY video ordered (season, episode, id), sorted ONCE by the parent page and handed down. Each row's
    /// player link needs the cross-season list, and it used to read the COMPUTED `meta.orderedEpisodes` inline
    /// inside its `NavigationLink` destination - a destination SwiftUI builds eagerly, for every row, on every
    /// body evaluation. A 2000-video series therefore re-sorted 2000 videos once per row per D-pad press,
    /// because `focusedEpisode` is `@FocusState` on this very view. Passed in, it is sorted once per page.
    var orderedEpisodes: [CoreVideo] = []
    var watched: Set<String> = []
    var initialSeason: Int?
    var initialTraktSessionID: TraktSessionID? = nil
    var initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil
    var initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var episodeNumberingPrivate = false
    /// Scroll the season picker into the parent viewport before this view seats focus on its selected chip.
    /// Only the first episode row requests this; deeper rows keep native previous-row navigation.
    var onSeasonPickerFocus: (() -> Void)?
    var onShuffle: ((RandomPickPolicy.Shuffle) -> Void)? = nil
    @Binding var detailSeason: DetailSeasonSelection?
    @Environment(\.detailInteraction) private var beginTitleInteraction
    @ObservedObject private var feedback = RecommendationFeedback.shared
    private var detailOptions: DetailPresentation { feedback.detailOptions }
    private var hideDetailSynopsis: Bool { detailOptions.hideSynopsis }
    @AppStorage("vortx.spoilerBlur") private var spoilerBlur = true   // observed so a Settings toggle redraws; effective value via SpoilerBlurSetting (user wins over the RemoteConfig fleet default)
    // Spoiler-safe mode (SourcePreferences.spoilerSafeKey): veil an UNWATCHED episode's art + synopsis until it
    // is revealed. On tvOS the reveal is FOCUS: the focused row (focusedEpisode == v.id) un-blurs + shows its
    // synopsis, peripheral unwatched rows stay veiled. Observed via @AppStorage on the same flat key so a later
    // Settings toggle redraws. Read-only against `watched` (never a watch write).
    @AppStorage("vortx.detail.spoilerSafe") private var spoilerSafe = true
    @State private var showBulkMenu = false
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager   // observe so accent ticks recolor on theme change
    @EnvironmentObject private var profiles: ProfileStore   // per-profile progress + live updates
    @EnvironmentObject private var account: StremioAccount
    @StateObject private var manualWatchedAction = ProfileMutationPresentation()
    @State private var episodeWatchReview: EpisodeWatchReview?
    @State private var initialPosition = TVEpisodeInitialPositionPolicy()

    @EnvironmentObject private var presenter: PlayerPresenter   // observe the player closing (#7 return-to-episode)
    @State private var season: Int = 1
    @State private var didApplyInitial = false   // once the initial-season hint lands (or the user taps a season), stop re-applying it
    @State private var seasonClampPending = false   // the next season change is the programmatic validity clamp, not a real pick, so it must not lock the hint
    @FocusState private var focusedEpisode: String?   // drives focus (and tvOS auto-scroll) to the current episode
    @State private var numberedFocus: String?
    @FocusState private var focusedSeason: Int?
    @State private var seasonFocusRequest = 0
    @State private var focusInteractionGeneration: UInt64 = 0
    /// A programmatic focus request that must SCROLL before it can land. The episode list is a `LazyVStack`,
    /// so a row far down the season does not exist until it is scrolled near; assigning `focusedEpisode`
    /// straight to it would silently do nothing. Setting this instead scrolls the row into existence first
    /// (see the `ScrollViewReader` in `body`), then seats focus on the next runloop turn.
    @State private var pendingFocusEpisode: EpisodeFocusRequest?
    // Cached so a re-render (watch-state updates arrive often) does not re-filter and
    // re-sort the episode list every time. seasons depends only on the immutable
    // `videos`; episodes additionally on `season`.
    @State private var seasons: [Int] = []
    @State private var episodes: [CoreVideo] = []
    @State private var selectedEpisodes: [CoreVideo] = []
    @ObservedObject private var wholeEpisodeStore = WholeEpisodeStore.shared
    @State private var wholeEpisodeCache = WholeEpisodeDetailCache()
    @State private var revealAllEpisodes = false
    @State private var episodeLabelFailed = false
    @Environment(\.watchPartyPage) private var watchPartyPage

    private var wholeEpisodePage: WholeEpisodeDetail? {
        guard playbackQueueToken == nil, initialTraktNextEpisodeOffer == nil,
              !WatchPartyLobby.shared.isPartyPage(watchPartyPage), presenter.request == nil, meta.type == "series" else { return nil }
        return wholeEpisodeCache.page(series: meta.id, videos: videos, core: core, store: wholeEpisodeStore)
    }

    @State private var episodeNavigation = EpisodeNavigator()
    @State private var episodeNavigationLifetime = UUID()
    @State private var finderFocusRequest = 0
    @State private var episodeSections: [EpisodeNavigator.Section] = []
    @State private var canRankEpisodes = false
    @State private var lastFocusedEpisode: String?
    @FocusState private var orderFocused: Bool
    @State private var episodeIDs: [String] = []
    @State private var eligibleEpisodeIDs: Set<String> = []
    /// TMDB season poster art for the season selector, keyed by season number (0 = Specials).
    @State private var seasonPosters: [Int: String] = [:]
    /// TMDB ratings for the season on screen (episode number to rating) and its Top rated episodes.
    private struct EpisodeRatingsState: Equatable { var title: String? = nil; var season: Int? = nil; var byEpisode: [Int: EpisodeScores] = [:]; var top: Set<Int> = [] }
    @State private var episodeRatings = EpisodeRatingsState()
    @State private var chartScores = EpisodeChart.Scores()
    @State private var chartJump: EpisodeChartJump?
    @State private var episodeNumberLabels: EpisodeNumberLabels?
    /// The episode grid's column count; the first row owns the Up escape to the season posters.
    static let episodeColumns = 4
    /// Four glass cards across the 1920pt screen inside the screen edges.
    static let episodeCardWidth: CGFloat = (1920 - 2 * Theme.Space.screenEdge - 3 * Theme.Space.lg) / 4
    private static let seasonPosterWidth: CGFloat = 150
    private var detailTarget: LibraryWatchedMutationPolicy.DetailTarget {
        .init(id: meta.id, type: meta.type)
    }

    private var episodeScope: String {
        "\(profiles.activeID?.uuidString ?? "none"):\(account.credentialBoundaryGeneration):\(meta.type):\(meta.id)"
    }

    // Display ticks include the optional Trakt mirror. Initial placement, like the phone rail,
    // uses the active profile's own accepted history so a mirror cannot suppress its resume.
    private var localWatched: Set<String> {
        guard profiles.activeUsesEngineHistory else { return profiles.watchedVideoIds(forMeta: meta.id) }
        guard let details = core.metaDetails, details.meta?.id == meta.id,
              details.meta?.type == meta.type else { return [] }
        return core.effectiveWatchedVideoIDs(for: details)
    }

    private var episodeHistoryReady: Bool {
        guard core.metaDetails?.meta?.id == meta.id, core.metaDetails?.meta?.type == meta.type else { return false }
        if core.usesNativeProfileState {
            return core.metaDetails?.watchedVideoIds != nil
                && core.nativeViewerTargetIsCurrent(.capture(core: core))
        }
        return true
    }

    private struct InitialPositionRequest: Equatable {
        let scope: String
        let season: Int
        let ids: [String]
        let eligibleIDs: Set<String>
        let watched: Set<String>
        let currentID: String?
        let currentInProgress: Bool
        let ready: Bool
        let target: PlaybackMutationTarget
    }

    private var hiddenEpisodeIDs: Set<String> {
        revealAllEpisodes ? [] : wholeEpisodePage?.index.hidden ?? []
    }

    private var initialPositionRequest: InitialPositionRequest {
        let current = resumeVideoId
        let inProgress: Bool = {
            guard let current, !localWatched.contains(current) else { return false }
            guard let saved = core.detailEpisodePosition(id: meta.id, type: meta.type), saved.videoId == current else { return false }
            return saved.timeOffsetMs > 0
        }()
        let hidden = hiddenEpisodeIDs
        let visibleIDs = hidden.isEmpty ? episodeIDs : episodeIDs.filter { !hidden.contains($0) }
        return .init(scope: episodeScope, season: season, ids: visibleIDs, eligibleIDs: eligibleEpisodeIDs,
                     watched: localWatched, currentID: current, currentInProgress: inProgress,
                     ready: episodeHistoryReady, target: .capture(core: core))
    }

    private struct EpisodeFocusRequest: Equatable {
        let generation = UUID()
        let scope: String
        let season: Int
        let videoID: String
        let target: PlaybackMutationTarget
        let validation: (@MainActor () -> Bool)?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.generation == rhs.generation }
    }

    private func focusRequestIsCurrent(_ request: EpisodeFocusRequest) -> Bool {
        pendingFocusEpisode == request && request.scope == episodeScope && request.season == season
            && presenter.request == nil && request.target.stillOwnsCurrentContext(core: core)
            && request.validation?() != false
            && episodes.contains { $0.id == request.videoID }
    }

    private func requestEpisodeFocus(_ id: String, validation: (@MainActor () -> Bool)? = nil) {
        guard episodes.contains(where: { $0.id == id }) else { return }
        pendingFocusEpisode = .init(scope: episodeScope, season: season, videoID: id,
                                    target: .capture(core: core), validation: validation)
    }

    private func noteEpisodeInteraction() {
        focusInteractionGeneration &+= 1
        initialPosition.userInteracted(scope: episodeScope, season: season)
        pendingFocusEpisode = nil
        didApplyInitial = true
    }

    private func selectSeason(_ selected: Int) {
        noteEpisodeInteraction()
        initialPosition.userInteracted(scope: episodeScope, season: selected)
        season = selected
    }

    /// The engine's CURRENT resume episode id for this series (advances as continuous-play moves through
    /// episodes), read from the same source as resumeSeasonHint: the engine library for the main profile,
    /// the per-profile overlay otherwise. This is where Back should land after continuous play (#7).
    private var resumeVideoId: String? {
        resolvedResumeVideoID(committed: nil)
    }

    private func resolvedResumeVideoID(committed: PlaybackMeta?, attempted: PlaybackMeta? = nil) -> String? {
        EpisodeReturnIdentityPolicy.resolve(
            libraryID: meta.id,
            isVideoAvailable: { id in videos.contains { $0.id == id } },
            committedLibraryID: committed?.libraryId,
            committedVideoID: committed?.videoId,
            engineVideoID: core.detailEpisodePosition(id: meta.id, type: meta.type)?.videoId,
            attemptedLibraryID: attempted?.libraryId,
            attemptedVideoID: attempted?.videoId
        )
    }
    private var resumeSeason: Int? { resumeVideoId.flatMap { id in videos.first { $0.id == id }?.season } }

    private func recomputeSeasons() { seasons = Array(Set(videos.map { $0.season ?? 0 })).sorted() }
    // Display order is local to this detail page. Launch, Up Next and initial placement all
    // use the same chronological list, including when a caller has no precomputed list.
    private var playbackEpisodes: [CoreVideo] {
        orderedEpisodes.isEmpty ? videos.orderedBySeasonEpisode : orderedEpisodes
    }

    private func reverseEpisodeOrder() {
        setEpisodeOrder(episodeNavigation.order == .ascending ? .descending : .ascending)
    }

    private func setEpisodeOrder(_ order: EpisodeNavigator.Order) {
        noteEpisodeInteraction()
        episodeNavigation.order = order
        refreshEpisodePage()
        if let id = lastFocusedEpisode, episodes.lazy.filter({ $0.id == id }).prefix(2).count == 1 {
            requestEpisodeFocus(id)
        }
    }

    private func recomputeEpisodes() {
        selectedEpisodes = playbackEpisodes.filter { ($0.season ?? 0) == season }
        episodeIDs = selectedEpisodes.map(\.id)
        if let id = lastFocusedEpisode, !episodeIDs.contains(id) { lastFocusedEpisode = nil }
        let now = Date()
        eligibleEpisodeIDs = Set(selectedEpisodes.filter {
            TVEpisodeInitialPositionPolicy.isEligible(releasedDate: $0.releasedDate, released: $0.released, asOf: now)
        }.map(\.id))
        refreshEpisodePage()
    }

    private func refreshEpisodePage() {
        let hidden = hiddenEpisodeIDs
        let page = EpisodeDetailPage(navigation: episodeNavigation, selected: selectedEpisodes, available: videos,
            season: season, spoilerSafe: spoilerSafe, watched: watched, ratings: episodeRatings.byEpisode,
            ratingSeason: episodeRatings.season, ratingTitle: episodeRatings.title, title: meta.id, hidden: hidden,
            hideSynopsis: hideDetailSynopsis)
        episodes = hidden.isEmpty ? page.episodes : page.episodes.filter { !hidden.contains($0.id) }
        episodeSections = page.sections
        canRankEpisodes = page.canRank
        if !page.canRank, episodeNavigation.order == .rating { episodeNavigation.order = .ascending }
    }

    private func retireEpisodeNavigation() {
        episodeNavigationLifetime = UUID()
        episodeNavigation = EpisodeNavigator()
        pendingFocusEpisode = nil
    }

    private func jumpToChartEpisode(_ jump: EpisodeChartJump) {
        let target = jump.target
        guard presenter.request == nil, meta.id == target.title,
              jump.additionalValidation == nil || !episodeNumberingPrivate,
              jump.isCurrent(core: core, profiles: profiles, offer: initialTraktNextEpisodeOffer) else { return }
        numberedFocus = jump.additionalValidation == nil ? nil : target.videoID
        if target.season != season {
            // The ordinary season change rebuilds the grid and clears any pending focus request.
            chartJump = jump
            selectSeason(target.season)
            return
        }
        noteEpisodeInteraction()
        if wholeEpisodePage?.index.hidden.contains(target.videoID) == true {
            revealAllEpisodes = true
            refreshEpisodePage()
        }
        if episodeNavigation.filtered {
            episodeNavigation.search("")
            refreshEpisodePage()
        }
        requestEpisodeFocus(target.videoID, validation: jump.additionalValidation)
    }

    @ViewBuilder private var episodeShuffleControl: some View {
        if let onShuffle, !meta.indicatesLive, playbackQueueToken == nil, initialTraktNextEpisodeOffer == nil,
           profiles.active?.isKids == false, !WatchPartyLobby.shared.isPartyPage(watchPartyPage) {
            EpisodeShuffleButton(season: season) { choice in
                guard presenter.request == nil else { return }
                noteEpisodeInteraction()
                onShuffle(choice)
            }
            .id("shuffle-\(episodeScope)-\(season)")
        }
    }

    private var episodeFinder: some View {
        let owner = episodeScope, shown = season, lifetime = episodeNavigationLifetime
        func current() -> Bool {
            owner == episodeScope && shown == season && lifetime == episodeNavigationLifetime && presenter.request == nil
        }
        return EpisodeNavigationControls(navigation: episodeNavigation, sections: episodeSections,
                                         focusRequest: finderFocusRequest, begin: { if current() { noteEpisodeInteraction() } }) { next in
            guard current(), next != episodeNavigation else { return }
            noteEpisodeInteraction()
            episodeNavigation = next
            refreshEpisodePage()
        }
        .id(lifetime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                RailHeader(eyebrow: "\(episodes.count) episode\(episodes.count == 1 ? "" : "s")", title: "Episodes")
                if videos.count > 1 || episodeNavigation.filtered {
                    Spacer()
                    episodeFinder
                    if selectedEpisodes.count > 1 {
                        let descending = episodeNavigation.order == .descending
                        Button(action: reverseEpisodeOrder) {
                            Image(systemName: descending ? "arrow.down" : "arrow.up")
                        }
                        .buttonStyle(ChipButtonStyle(selected: descending || episodeNavigation.order == .ascending))
                        .accessibilityLabel(Text(verbatim: (episodeNavigation.order == .ascending
                            ? EpisodeNavigator.Order.descending : .ascending).label))
                        .focused($orderFocused)
                        EpisodeOrderButton(order: episodeNavigation.order, canRank: canRankEpisodes,
                                           change: setEpisodeOrder)
                            .id(episodeNavigationLifetime)
                    }
                }
            }
            // A single season poster is at the opposite edge from the order chip.
            .padding(.trailing, Theme.Space.screenEdge)
            .focusSection()

            if let page = wholeEpisodePage {
                WholeEpisodeControls(page: page, core: core, reveal: $revealAllEpisodes, begin: noteEpisodeInteraction)
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .focusSection()
                DownloadTripLink(list: .series(meta, omit: page.index.hidden.union(page.index.omitted)))
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .focusSection()
            }
            if episodeLabelFailed {
                Text("Couldn’t save the label. Check the episode or clear old labels in Settings.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge)
            }

            // Always render the season chips, even for a single season: they are the
            // only home of the bulk watched menu (long press), so hiding them left
            // single-season shows with no season or series level mark-watched at all.
            if !seasons.isEmpty {
                if meta.type == "series" {
                    if !episodeNumberingPrivate, !meta.indicatesLive, initialTraktNextEpisodeOffer == nil,
                       playbackQueueToken == nil, presenter.request == nil, profiles.active?.isKids == false,
                       !WatchPartyLobby.shared.isPartyPage(watchPartyPage) {
                        EpisodeLinksControl(title: meta.id, videos: videos, season: season,
                                            begin: noteEpisodeInteraction, jump: jumpToChartEpisode,
                                            labels: $episodeNumberLabels)
                            .id("numbering-\(episodeScope)")
                            .padding(.horizontal, Theme.Space.screenEdge)
                            .focusSection()
                    }
                    HStack(spacing: Theme.Space.sm) {
                        if meta.behaviorHints?.hasScheduledVideos != true {
                            episodeShuffleControl
                            EpisodeChartControl(title: meta.id, viewer: episodeScope, videos: videos,
                                                watched: { episodeHistoryReady ? localWatched : nil },
                                                scores: chartScores, offer: initialTraktNextEpisodeOffer,
                                                begin: noteEpisodeInteraction, jump: jumpToChartEpisode)
                            if initialTraktNextEpisodeOffer == nil, playbackQueueToken == nil {
                                DetailGuestButton(item: meta, season: season, source: detailSeason,
                                    watched: episodeHistoryReady ? localWatched : [], hidden: hiddenEpisodeIDs,
                                    spoilerSafe: spoilerSafe, jump: jumpToChartEpisode)
                                    .environment(\.detailInteraction, {
                                        noteEpisodeInteraction()
                                        beginTitleInteraction()
                                    })
                            }
                        }
                        SeriesSubtitleDetailControl(series: meta.id, title: meta.name, onFocus: noteEpisodeInteraction)
                            .id("series-subtitles-" + meta.id)
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .focusSection()
                }
                ScrollViewReader { chips in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .center, spacing: Theme.Space.md) {
                        ForEach(seasons, id: \.self) { s in
                            Button { selectSeason(s) } label: { seasonPosterTile(s, selected: season == s) }
                                .vortxCardButton(radius: Theme.Radius.chip)
                                .accessibilityLabel(seasonLabel(s))
                                .accessibilityAddTraits(season == s ? .isSelected : [])
                                .focused($focusedSeason, equals: s)
                                .id(s)
                                .contextMenu {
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
                        }
                        // The discoverable face of the bulk menu (long-pressing a season
                        // chip is the shortcut for the same actions).
                        Button { noteEpisodeInteraction(); showBulkMenu = true } label: {
                            Image(systemName: "ellipsis")
                        }
                        .buttonStyle(ChipButtonStyle())
                        .confirmationDialog("Mark watched", isPresented: $showBulkMenu, titleVisibility: .visible) {
                            Button("\(seasonLabel(season)) watched") { core.markSeasonWatched(season, true, expected: detailTarget) }
                            Button("\(seasonLabel(season)) unwatched") { core.markSeasonWatched(season, false, expected: detailTarget) }
                            Button("Whole series watched") { core.markWatched(true, expected: detailTarget) }
                            Button("Whole series unwatched") { core.markWatched(false, expected: detailTarget) }
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
                }
                .id(Self.seasonPickerAnchor)
                .onChange(of: seasonFocusRequest) {
                    let selectedSeason = season
                    let scope = episodeScope
                    let generation = focusInteractionGeneration
                    guard seasons.contains(selectedSeason) else { return }
                    chips.scrollTo(selectedSeason, anchor: .center)
                    DispatchQueue.main.async {
                        guard scope == episodeScope, generation == focusInteractionGeneration,
                              selectedSeason == season else { return }
                        focusedSeason = selectedSeason
                    }
                }
                }
            }

            if manualWatchedAction.isRunning {
                ProgressView("Updating watched status…").font(Theme.Typography.label)
            } else if let error = manualWatchedAction.errorMessage {
                Text(error).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }

            if episodes.isEmpty && !selectedEpisodes.isEmpty && !episodeNavigation.filtered && !hiddenEpisodeIDs.isEmpty {
                Text("All episodes in this season are hidden. Choose Reveal all episodes to see them.")
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge)
            } else if episodes.isEmpty && episodeNavigation.filtered {
                Text("No matching episodes").foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge)
            }

            // LAZY, not eager (FAIL-260804-09): this was a plain `VStack`, so opening a large series' detail
            // page materialized EVERY row of the selected season at once - thumbnail decode, blur, focus node
            // and all. A 256-episode season allocated hundreds of megabytes in a few seconds and the OS
            // jetsam-killed the app before the list ever appeared. `LazyVStack` builds only the on-screen
            // window, matching every other rail on this page (the poster rails and the source list already
            // cap or lazily build). Spacing, padding and per-row focus binding are unchanged; the `.id` is
            // added so a programmatic focus request can scroll its row into existence first.
            ScrollViewReader { rows in
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.episodeCardWidth), spacing: Theme.Space.lg, alignment: .top),
                                         count: Self.episodeColumns),
                          alignment: .leading, spacing: Theme.Space.lg) {
                    ForEach(Array(episodes.enumerated()), id: \.element.id) { index, v in
                        let row = episodeRow(v).focused($focusedEpisode, equals: v.id).id(v.id)
                        if TVDetailEpisodeListFocusPolicy.rowOwnsUpEscape(at: index, columns: Self.episodeColumns) {
                            // The grid's first row is its sole upward boundary. Each first-row card routes every
                            // direction explicitly (Up to the season posters, Down to the card below, Left/Right
                            // along the row), so a registered handler cannot swallow a native move. Every deeper
                            // card has no move-command owner and keeps tvOS's native grid navigation.
                            row.modifier(DetailMoveCommandHandler(action: episodeMoveHandler(from: index)))
                        } else {
                            row
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                // Lazy rows make focus-then-scroll impossible, so invert it: scroll the target row into the
                // built window, then seat focus one runloop later, once it exists. tvOS keeps the row centred
                // from there exactly as focus auto-scroll used to.
                .onChange(of: pendingFocusEpisode) {
                    guard let request = pendingFocusEpisode, focusRequestIsCurrent(request) else { return }
                    let target = request.videoID
                    rows.scrollTo(target, anchor: .center)
                    DispatchQueue.main.async {
                        guard focusRequestIsCurrent(request) else { return }
                        focusedEpisode = target
                        // VERIFY, then retry ONCE. Seating focus is a REQUEST: tvOS refuses it for a row the
                        // lazy stack has not built yet (a far-off season jump can need more than one turn to
                        // realize the target), and the refusal is silent - it leaves focus wherever it was and
                        // used to clear the request anyway, so the row you asked for never got focus and Back
                        // returned to the wrong episode. Check on the FOLLOWING turn, because the framework
                        // reconciles the request after this one. Bounded at a single retry, never a loop.
                        DispatchQueue.main.async {
                            // A newer request owns the seat now: leave it alone.
                            guard focusRequestIsCurrent(request) else { return }
                            if focusedEpisode == target { pendingFocusEpisode = nil; return }
                            rows.scrollTo(target, anchor: .center)
                            DispatchQueue.main.async {
                                guard focusRequestIsCurrent(request) else { return }
                                focusedEpisode = target
                                // Fail-open (MIS-260731-03): give up here whatever happens. Focus stays wherever
                                // tvOS put it - the grid is still fully usable - rather than looping on a row
                                // that, for whatever reason, will not take focus.
                                pendingFocusEpisode = nil
                            }
                        }
                    }
                }
            }
        }
        .preference(key: DetailTrailerCoverKey.self, value: showBulkMenu || episodeWatchReview != nil)
        .modifier(EpisodeWatchPrefixConfirmation(core: core, title: meta.id,
            available: presenter.request == nil && initialTraktNextEpisodeOffer == nil,
            review: $episodeWatchReview, action: manualWatchedAction))
        .onAppear { applyPreferredSeason() }
        .task(id: meta.id) {
            seasonPosters = [:]
            let id = meta.id
            let postPlay = PostPlayCatalog.capture(id: id, type: "series")
            postPlay?.setFinale(nil)
            let posters = await TMDBClient.seasonPosters(metaID: id, postPlay: postPlay)
            guard !Task.isCancelled, meta.id == id else { return }
            seasonPosters = posters
        }
        // Per-episode scores (IMDb, TMDB, Trakt) for the season on screen: the card's plate and Top rated.
        .task(id: "\(meta.id)#\(season)") {
            let id = meta.id, shown = season
            let scope = EpisodeChart.Scope(title: id, viewer: episodeScope)
            let owner = feedback.viewer
            let result = await TMDBClient.detailSeason(metaID: id, season: shown)
            let scores = result.scores
            guard !Task.isCancelled, meta.id == id, season == shown else { return }
            guard owner == feedback.viewer, scope == EpisodeChart.Scope(title: id, viewer: episodeScope) else { return }
            detailSeason = .init(viewer: owner, request: scope.request, season: shown, result: result)
            chartScores.record(scores, season: shown, scope: scope)
            episodeRatings = EpisodeRatingsState(title: id, season: shown, byEpisode: scores,
                                                 top: TMDBClient.topRatedEpisodes(scores.compactMapValues(\.headline)))
        }
        .task(id: initialPositionRequest) {
            let request = initialPositionRequest
            await Task.yield()
            guard !Task.isCancelled, request.scope == episodeScope, request.season == season,
                  presenter.request == nil, request.target.stillOwnsCurrentContext(core: core),
                  let index = initialPosition.claim(scope: request.scope, season: request.season,
                    ids: request.ids, eligibleIDs: request.eligibleIDs, watched: request.watched,
                    currentID: request.currentID, currentInProgress: request.currentInProgress,
                    ready: request.ready) else { return }
            didApplyInitial = true
            requestEpisodeFocus(request.ids[index])
        }
        .onChange(of: focusedEpisode) { previous, _ in
            if let previous, previous == numberedFocus, pendingFocusEpisode?.videoID != previous {
                numberedFocus = nil
            }
            guard let id = focusedEpisode else { return }
            lastFocusedEpisode = id
            if id != pendingFocusEpisode?.videoID { noteEpisodeInteraction() }
        }
        .onChange(of: wholeEpisodeStore.revision) { episodeLabelFailed = false }
        .onChange(of: hiddenEpisodeIDs) {
            let previous = pendingFocusEpisode?.videoID ?? focusedEpisode ?? lastFocusedEpisode
            let oldIndex = episodes.firstIndex { $0.id == previous } ?? 0
            refreshEpisodePage()
            guard presenter.request == nil, let previous, hiddenEpisodeIDs.contains(previous),
                  !episodes.contains(where: { $0.id == previous }) else { return }
            pendingFocusEpisode = nil
            if episodes.isEmpty {
                focusedEpisode = nil
                lastFocusedEpisode = nil
                seasonFocusRequest &+= 1
            } else {
                requestEpisodeFocus(episodes[min(oldIndex, episodes.count - 1)].id)
            }
        }
        .onChange(of: episodeRatings) { refreshEpisodePage() }
        .onChange(of: watched) { refreshEpisodePage() }
        .onChange(of: spoilerSafe) { refreshEpisodePage() }
        .onChange(of: hideDetailSynopsis) { refreshEpisodePage() }
        .onChange(of: orderFocused) {
            if orderFocused { noteEpisodeInteraction() }
        }
        .onChange(of: focusedSeason) {
            if focusedSeason != nil { noteEpisodeInteraction() }
        }
        .onDisappear {
            focusInteractionGeneration &+= 1
            manualWatchedAction.cancel()
            retireEpisodeNavigation()
            initialPosition.userInteracted(scope: episodeScope, season: season)
        }
        .onChange(of: episodeScope) {
            revealAllEpisodes = false
            episodeLabelFailed = false
            focusInteractionGeneration &+= 1
            chartScores = .init()
            chartJump = nil
            numberedFocus = nil
            manualWatchedAction.cancel()
            focusedEpisode = nil
            lastFocusedEpisode = nil
            retireEpisodeNavigation()
            didApplyInitial = false
            applyPreferredSeason()
        }
        .onChange(of: episodeHistoryReady) { applyPreferredSeason() }
        .onChange(of: initialSeason) { applyPreferredSeason() }
        // #7: when the player closes, continuous-play may have advanced to a LATER episode (even a later
        // season). The detail page stays mounted behind the player, so this panel keeps the season/focus it
        // launched from. On close, jump to the episode the engine now resumes at: switch season if it moved,
        // then focus that row (tvOS auto-scrolls focus into view) so Back returns to the CURRENT episode, not
        // the one originally launched. Async so the row exists after a season switch and the shell is frontmost.
        .onChange(of: presenter.request == nil) {
            if presenter.request == nil { refreshEpisodePage() }
            guard presenter.request?.privatePlayback == nil, !presenter.closedPrivatePlayback else { return }
            reanchorGridToEngineEpisode(preferPlaybackCloseReceipt: true)
        }
        // Binge-desync fix #4: ALSO re-derive on app foreground, not just player dismissal. This page can
        // sit in the nav stack across a background boundary with no dismissal event (the player is not
        // torn down on background), so returning to the app used to find the grid frozen on the episode
        // it launched from. Same guarded re-point as the dismissal path; a live player keeps input focus
        // (the guard inside skips while the cover is up - dismissal then re-points as before).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            reanchorGridToEngineEpisode(preferPlaybackCloseReceipt: false)
        }
        .onChange(of: season) {
            // A manual tap or the programmatic preferred-season apply locks the auto-pick, so a later
            // videos-arrived pass never clobbers the season you chose. The validity CLAMP below is exempt:
            // it is a stopgap while episodes stream in, and locking on it would shut out a not-yet-loaded
            // Continue-Watching hint before it can land.
            lastFocusedEpisode = nil
            retireEpisodeNavigation()
            if seasonClampPending { seasonClampPending = false }
            else { didApplyInitial = true }
            recomputeEpisodes()
            if let jump = chartJump {
                chartJump = nil
                if jump.target.season == season { jumpToChartEpisode(jump) }
            }
        }
        // Metadata can replace a same-sized inventory with populated artwork, corrected seasons, or titles.
        // Observe content, not just count, so cached rows refresh too. The resolver retains a valid manually
        // selected season; focus state is untouched and unrelated focus/watch repaints do not re-sort rows.
        .onChange(of: videos) { applyPreferredSeason() }
    }

    /// #7 return-to-episode, shared by BOTH triggers (player dismissal + app foreground): jump the grid to
    /// the episode the engine now resumes at - switch season if it moved, then focus that row (tvOS
    /// auto-scrolls focus into view) so Back returns to the CURRENT episode, not the one originally
    /// launched. Guarded on the player being down (never steal focus from a live player; the dismissal
    /// trigger re-points the moment it closes) and on the engine naming a known episode.
    private func reanchorGridToEngineEpisode(preferPlaybackCloseReceipt: Bool) {
        if preferPlaybackCloseReceipt, episodeNavigation.filtered {
            retireEpisodeNavigation()
            refreshEpisodePage()
        }
        let committed = preferPlaybackCloseReceipt ? presenter.playbackCloseReceipt : nil
        let attempted = preferPlaybackCloseReceipt ? presenter.playbackCloseAttempt : nil
        guard presenter.request == nil,
              let id = resolvedResumeVideoID(committed: committed, attempted: attempted),
              videos.contains(where: { $0.id == id }) else { return }
        if wholeEpisodePage?.index.hidden.contains(id) == true {
            revealAllEpisodes = true
            refreshEpisodePage()
        }
        if let s = videos.first(where: { $0.id == id })?.season,
           s != season, seasons.contains(s) { season = s }
        // Route through the pending-focus request rather than assigning `focusedEpisode` directly: the list
        // is lazy now, so episode 200 of a season is not built until it is scrolled to, and a focus binding
        // pointed at a row that does not exist is dropped on the floor. The async hop still lets the season
        // switch above rebuild `episodes` first.
        let scope = episodeScope
        let target = PlaybackMutationTarget.capture(core: core)
        let selectedSeason = season
        let generation = focusInteractionGeneration
        initialPosition.userInteracted(scope: scope, season: season)
        didApplyInitial = true
        DispatchQueue.main.async {
            guard scope == episodeScope, selectedSeason == season, generation == focusInteractionGeneration,
                  presenter.request == nil,
                  target.stillOwnsCurrentContext(core: core) else { return }
            requestEpisodeFocus(id)
        }
    }

    /// Resolve and apply the preferred season, re-applying the Continue-Watching `initialSeason` hint until it
    /// actually lands on a season present in `seasons` (guarded by `didApplyInitial` so a manual tap is never
    /// overridden when late videos arrive). This is what makes "open Details on the season I was last watching"
    /// survive the common case where a large series' episode list streams in after the panel first appears.
    private func applyPreferredSeason() {
        recomputeSeasons()
        if !didApplyInitial, episodeHistoryReady {
            let preferred = initialSeason ?? firstUnwatchedSeason ?? seasons.first { $0 > 0 } ?? seasons.first ?? 1
            if seasons.contains(preferred) {
                season = preferred   // triggers onChange(season) -> didApplyInitial = true
            }
        }
        if !seasons.contains(season) {
            let clamped = seasons.first { $0 > 0 } ?? seasons.first ?? 1
            if clamped != season { seasonClampPending = true; season = clamped }
        }
        recomputeEpisodes()
    }

    private var firstUnwatchedSeason: Int? {
        let now = Date()
        let ordered = videos.filter {
            TVEpisodeInitialPositionPolicy.isEligible(releasedDate: $0.releasedDate, released: $0.released, asOf: now)
        }
            .sorted {
                let leftSeason = $0.season ?? 0
                let rightSeason = $1.season ?? 0
                if leftSeason != rightSeason { return leftSeason < rightSeason }
                let leftEpisode = $0.episode ?? 0
                let rightEpisode = $1.episode ?? 0
                if leftEpisode != rightEpisode { return leftEpisode < rightEpisode }
                return $0.id < $1.id
            }
        return EpisodeDefaultSelectionPolicy.firstUnwatched(in: ordered, season: { $0.season },
                                                             isWatched: { localWatched.contains($0.id) })?.season
    }

    /// Spoiler-safe veil for one episode on the detail list: mode ON, the episode is NOT watched, and it is
    /// NOT the currently focused row. Read-only against `watched` (never a write), so it honours the
    /// per-profile watch invariant. Keep a programmatic numbering jump covered until the viewer returns.
    private func spoilerVeiled(_ v: CoreVideo, isWatched: Bool) -> Bool {
        spoilerSafe && !isWatched && (focusedEpisode != v.id || numberedFocus == v.id)
    }

    /// The only row-level handler belongs to row zero. Its two owned directions have explicit destinations:
    /// Up returns to the selected season chip, while Down seats focus on row one by its stable CoreVideo id. This does
    /// not rely on `onMoveCommand` propagation semantics for the first downward list movement.
    private func episodeMoveHandler(from index: Int) -> ((MoveCommandDirection) -> Void)? {
        return { direction in
            noteEpisodeInteraction()
            switch TVDetailEpisodeListFocusPolicy.destination(
                for: direction,
                fromEpisodeIndex: index,
                episodeCount: episodes.count,
                columns: Self.episodeColumns,
                layoutDirection: layoutDirection
            ) {
            case .seasonPicker:
                guard !seasons.isEmpty else { return }
                onSeasonPickerFocus?()
                seasonFocusRequest &+= 1
            case .episode(let targetIndex):
                guard episodes.indices.contains(targetIndex) else { return }
                focusedEpisode = episodes[targetIndex].id
            case .native:
                break
            }
        }
    }

    private func episodeRow(_ v: CoreVideo) -> some View {
        let lifetime = episodeNavigationLifetime
        let isWatched = watched.contains(v.id)
        let progress = episodeProgress(v)
        return NavigationLink {
            // `orderedEpisodes` (sorted once by the page), NOT the computed `meta.orderedEpisodes`: this
            // destination is built eagerly for every row on every body evaluation. ALL seasons → cross-season auto-advance.
            CoreEpisodeStreams(meta: meta, video: v, season: v.season ?? season, episodes: playbackEpisodes,
                               detailSeason: detailSeason, rowReveal: .init(item: meta, video: v),
                               initialTraktSessionID: initialTraktSessionID,
                               initialContinueWatchingIntent: initialContinueWatchingIntent,
                               initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                               playbackQueueToken: playbackQueueToken?.routingToken(
                                contentID: meta.id, videoID: v.id, type: meta.type))
        } label: {
            // The glass episode card (2026-10-15): the still, glass chips, the frosted panel below.
            let hidden = spoilerVeiled(v, isWatched: isWatched)
            let number = v.episode ?? 0
            let rated = !hidden && episodeRatings.title == meta.id && episodeRatings.season == (v.season ?? season)
            let title = hidden ? "S\(v.season ?? season) · E\(number)" : episodeTitle(v)
            let displayed = wholeEpisodePage?.labeledTitle(title, id: v.id) ?? title
            GlassEpisodeCard(
                model: .init(number: number, title: episodeNumberingPrivate ? displayed :
                                (episodeNumberLabels?.title(displayed, video: v) ?? displayed),
                             overview: hidden || detailOptions.hideSynopsis ? nil : v.overview,
                             spoilerHint: hidden ? (numberedFocus == v.id ? String(localized: "Move away and back to reveal")
                                : String(localized: "Focus to reveal")) : nil,
                             runtime: meta.runtime, aired: EpisodeAirDate.short(v.released),
                             isWatched: isWatched, isUpNext: v.id == upNextEpisodeID, progress: progress,
                             scores: rated ? episodeRatings.byEpisode[number]?.ratings : nil,
                             topRated: rated && episodeRatings.top.contains(number)),
                width: Self.episodeCardWidth,
                artwork: AnyView(thumbnail(v, isWatched: isWatched, progress: progress, cardArt: true)),
                tenFoot: true)
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Theme.Palette.accent, lineWidth: focusedEpisode == v.id ? 4 : 0)
            }
        }
        .buttonStyle(CardFocusStyle(scale: 1.04))
        .disabled(initialTraktNextEpisodeOffer.map {
            $0.target.videoID != v.id || v.season != $0.target.season || v.episode != $0.target.episode
        } ?? false)
        .contextMenu {
            if let page = wholeEpisodePage {
                WholeEpisodeActions(page: page, video: v, core: core, active: {
                    guard lifetime == episodeNavigationLifetime, presenter.request == nil,
                          wholeEpisodePage?.series == page.series else { return false }
                    noteEpisodeInteraction()
                    return true
                }, failed: { episodeLabelFailed = true })
            }
            Button(isWatched ? "Mark as Unwatched" : "Mark as Watched") {
                markEpisodeWatched(v, isWatched: isWatched)
            }
            .disabled(manualWatchedAction.isRunning)
            if initialTraktNextEpisodeOffer == nil, meta.type == "series", presenter.request == nil {
                EpisodeWatchPrefixButton(core: core, title: meta.id, video: v,
                                         review: $episodeWatchReview, action: manualWatchedAction) {
                    guard lifetime == episodeNavigationLifetime, presenter.request == nil else { return false }
                    noteEpisodeInteraction()
                    return true
                }
            }
            if !episodeSections.isEmpty {
                Button("Find an episode") {
                    guard lifetime == episodeNavigationLifetime, presenter.request == nil else { return }
                    noteEpisodeInteraction()
                    onSeasonPickerFocus?()
                    finderFocusRequest &+= 1
                }
            }
        }
    }

    private func markEpisodeWatched(_ video: CoreVideo, isWatched: Bool) {
        noteEpisodeInteraction()
        let target = PlaybackMutationTarget.capture(core: core)
        let expected = detailTarget
        let profileID = profiles.activeID
        let isCurrent = { [profiles, core] in
            profiles.activeID == profileID && target.stillOwnsCurrentContext(core: core)
                && core.metaDetails?.meta?.id == expected.id && core.metaDetails?.meta?.type == expected.type
        }
        manualWatchedAction.start(operation: { [core] in
            guard isCurrent() else { return false }
            do {
                try await core.markNativeVideoWatched(video, !isWatched, expected: expected, target: target)
                return isCurrent()
            } catch { return false }
        }, failureMessage: {
            isCurrent() ? "Couldn't update watched status. Long-press the episode to try again."
                        : "Profile or title changed. Please try again."
        })
    }

    /// The episode the page's Play target points at: the engine's current episode while unwatched, else the
    /// next unwatched one after it (a finished episode keeps its series as up next).
    private var upNextEpisodeID: String? {
        let ordered = playbackEpisodes
        guard let current = resumeVideoId else { return ordered.first { ($0.season ?? 1) > 0 && !watched.contains($0.id) }?.id }
        if !watched.contains(current) { return current }
        guard let index = ordered.firstIndex(where: { $0.id == current }) else { return nil }
        return ordered[ordered.index(after: index)...].first { !watched.contains($0.id) }?.id
    }

    @ViewBuilder private func thumbnail(_ v: CoreVideo, isWatched: Bool, progress: Double, cardArt: Bool = false) -> some View {
        // Effective spoiler-blur: the user's explicit setting wins; else the RemoteConfig fleet default
        // (`features.spoilerBlur`); else baked true, identical to shipping when no remote config is present.
        // `let _ = spoilerBlur` keeps the view observing the @AppStorage so a Settings toggle triggers a redraw.
        let _ = spoilerBlur
        // Hide future-episode imagery until watched OR revealed. On tvOS the reveal is FOCUS, and only in the
        // new spoiler-safe mode: gating focus-reveal on `spoilerSafe` keeps the legacy thumbnail-blur setting
        // behaving exactly as shipped (blurred regardless of focus) when the new mode is off.
        let revealed = isWatched || (spoilerSafe && !spoilerVeiled(v, isWatched: isWatched))
        let blurArt = !revealed && (spoilerSafe || SpoilerBlurSetting.isEnabled)
        // Was a bare `AsyncImage`, which decodes the add-on's FULL-SIZE still (commonly 780x439, ~1.4 MB
        // uncompressed) on the main thread and keeps it at full resolution behind a 300x170 frame. Shared
        // through PosterImageLoader instead: bounded concurrency, its own big URLCache, and an off-main
        // ImageIO downsample straight to the on-screen size, so only the pixels actually drawn are resident.
        if cardArt {
            // The glass card draws its own chips, progress bar and clip: only the art, spoiler-blurred.
            EpisodeThumbImage(url: blurArt ? nil : v.thumbnail, fallbackURLs: blurArt ? [] : [meta.background, meta.poster])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: blurArt ? 20 : 0)
                .overlay {
                    if blurArt {
                        Image(systemName: "eye.slash.fill").font(.title2).foregroundStyle(.white.opacity(0.85)).shadow(radius: 3)
                    }
                }
        } else {
        EpisodeThumbImage(url: blurArt ? nil : v.thumbnail, fallbackURLs: blurArt ? [] : [meta.background, meta.poster])
        .frame(maxWidth: .infinity)
        .aspectRatio(16 / 9, contentMode: .fit)
        .blur(radius: blurArt ? 20 : 0)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .overlay {
            if blurArt {
                Image(systemName: "eye.slash.fill").font(.title3).foregroundStyle(.white.opacity(0.85)).shadow(radius: 3)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isWatched {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2).foregroundStyle(Theme.Palette.accent).padding(8).shadow(radius: 3)
            }
        }
        .overlay(alignment: .bottom) {
            if !isWatched, progress > 0.01 {
                ProgressStripe(value: progress).padding(Theme.Space.xs)
            }
        }
        .opacity(isWatched ? 0.55 : 1)        }
    }

    private func episodeProgress(_ v: CoreVideo) -> Double {
        guard let saved = core.detailEpisodePosition(id: meta.id, type: meta.type), saved.videoId == v.id else { return 0 }
        return saved.progress
    }

    private func episodeTitle(_ v: CoreVideo) -> String {
        let title = v.title ?? ""
        return title.isEmpty ? "Episode \(v.episode ?? 0)" : title
    }
    private func seasonLabel(_ s: Int) -> String { s == 0 ? "Specials" : "Season \(s)" }

    /// One season as its poster (the series poster stands in where TMDB has none, numbered so the tiles
    /// differ), ringed in ember while selected and checked when every episode in it is watched.
    private func seasonPosterTile(_ s: Int, selected: Bool) -> some View {
        let width = Self.seasonPosterWidth
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
        let inSeason = videos.filter { ($0.season ?? 0) == s }
        let complete = !inSeason.isEmpty && inSeason.allSatisfy { watched.contains($0.id) }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            EpisodeThumbImage(url: seasonPosters[s], fallbackURLs: [meta.poster])
                .frame(width: width, height: width * 1.5)
                .overlay(alignment: .bottomLeading) {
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
                                            lineWidth: selected ? 3 : 1))
                .overlay(alignment: .topTrailing) {
                    if complete {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Theme.Palette.accent)
                            .padding(8)
                    }
                }
                .opacity(selected ? 1 : 0.7)
            Text(seasonLabel(s))
                .font(Theme.Typography.label.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
    }
}

/// One episode still, decoded through the shared `PosterImageLoader` (bounded concurrency, dedicated
/// URLCache, off-main ImageIO downsample) instead of `AsyncImage`. Add-ons commonly serve 780x439 stills;
/// `AsyncImage` decodes and retains all of that behind a 300x170 frame, so a long season's worth of rows
/// held megabytes of pixels nobody could see. Mirrors `UpcomingPosterThumb` / `AddonLogoIcon`: a warm-cache
/// peek so a revisit never flashes blank, a glyph placeholder while it loads, and a `.task(id:)` load.
private struct EpisodeThumbImage: View {
    let url: String?
    var fallbackURLs: [String?] = []
    private var candidates: [String] { ArtworkFallbackPolicy.candidates([url] + fallbackURLs) }

    /// 600 px for a 300 pt-wide still: covers the 2x render scale with room to spare while keeping roughly
    /// half the decoded bytes of the raw asset. Only what is drawn stays resident.
    private static let maxPixel = CGFloat(HeroArtworkQualityPolicy.episodeStillLongEdge)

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
                    Image(systemName: "play.rectangle.fill").font(.title).foregroundStyle(Theme.Palette.textTertiary))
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

/// Loads + shows the streams for one episode (engine `meta_details` with the episode as stream path).
struct CoreEpisodeStreams: View {
    @Environment(\.seriesMixStart) private var seriesMixStart
    @Environment(\.manualEpisodeSourceID) private var manualEpisodeSourceID
    let meta: CoreMetaItem
    let video: CoreVideo
    let season: Int
    var autoPlayOnAppear = false
    var randomPlayIntent: RandomPickPlayIntent? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var suppressPreferenceAutoPlay = false
    var keepsDownloadEpisode = false
    var episodes: [CoreVideo] = []
    var detailSeason: DetailSeasonSelection?
    var rowReveal: DetailEpisodeReveal?
    @State private var detailVisits = PassthroughSubject<Void, Never>()
    @State private var detailReveal: DetailEpisodeReveal?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    var initialStartAtSeconds: Double? = nil
    var initialResumeFromLink = false
    var initialTraktSessionID: TraktSessionID? = nil
    var initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil
    var initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var profiles: ProfileStore   // per-profile engine-history gate (activeUsesEngineHistory)
    @EnvironmentObject private var presenter: PlayerPresenter   // observe the player closing (binge-advance refresh)
    @ReducedMotion private var accessibilityReduceMotion

    // The episode this page currently SHOWS. Seeded from the pushed `video`, but re-pointed on player dismissal
    // when continuous play advanced past it: this page stays mounted behind the player (no onAppear re-fires), so
    // without this it froze on the launch episode forever (symptom 1) and its Watch-Now built a PlaybackMeta for
    // the wrong episode (symptom 3's identity half). Every label, the backdrop, and the PlaybackMeta handed to
    // CoreStreamList derive from `currentVideo`, so the page shows and plays the binge-advanced episode. This is
    // the pushed-page twin of the CoreSeasonedEpisodes #7 return-to-episode signal, which only covered the grid.
    @State private var currentVideo: CoreVideo
    @State private var episodeTargetGeneration = 0
    /// The visible episode title/metadata block is the top escape target for the episode's source list.
    @FocusState private var episodeFocusTarget: DetailFocusRegion?
    @State private var entryFocus = TVDetailEntryFocus()

    init(
        meta: CoreMetaItem,
        video: CoreVideo,
        season: Int,
        episodes: [CoreVideo] = [],
        detailSeason: DetailSeasonSelection? = nil,
        rowReveal: DetailEpisodeReveal? = nil,
        initialStartAtSeconds: Double? = nil,
        initialResumeFromLink: Bool = false,
        initialTraktSessionID: TraktSessionID? = nil,
        initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil,
        initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil,
        autoPlayOnAppear: Bool = false,
        randomPlayIntent: RandomPickPlayIntent? = nil,
        playbackQueueToken: PlaybackTitleQueue.Token? = nil,
        suppressPreferenceAutoPlay: Bool = false,
        keepsDownloadEpisode: Bool = false
    ) {
        self.meta = meta
        self.video = video
        self.season = season
        self.episodes = episodes
        self.detailSeason = detailSeason
        self.rowReveal = rowReveal
        self.initialStartAtSeconds = initialStartAtSeconds
        self.initialResumeFromLink = initialResumeFromLink
        self.initialTraktSessionID = initialTraktSessionID
        self.initialContinueWatchingIntent = initialContinueWatchingIntent
        self.initialTraktNextEpisodeOffer = initialTraktNextEpisodeOffer
        self.autoPlayOnAppear = autoPlayOnAppear
        self.randomPlayIntent = randomPlayIntent
        self.playbackQueueToken = playbackQueueToken
        self.suppressPreferenceAutoPlay = suppressPreferenceAutoPlay
        self.keepsDownloadEpisode = keepsDownloadEpisode
        _currentVideo = State(initialValue: video)
    }

    /// The engine's CURRENT resume episode id for this series (advances as continuous play moves through
    /// episodes): the account-level engine library for the main profile, the per-profile overlay otherwise.
    /// Same source the grid's #7 signal reads. With fix 2 the engine's `state.videoId` is trustworthy input.
    private var resumeVideoId: String? {
        resolvedResumeVideoID(committed: nil)
    }

    private func resolvedResumeVideoID(committed: PlaybackMeta?, attempted: PlaybackMeta? = nil) -> String? {
        EpisodeReturnIdentityPolicy.resolve(
            libraryID: meta.id,
            isVideoAvailable: { id in episodes.contains { $0.id == id } },
            committedLibraryID: committed?.libraryId,
            committedVideoID: committed?.videoId,
            engineVideoID: core.detailEpisodePosition(id: meta.id, type: meta.type)?.videoId,
            attemptedLibraryID: attempted?.libraryId,
            attemptedVideoID: attempted?.videoId
        )
    }

    /// The season the page shows: follows `currentVideo` so a cross-season binge advance re-labels correctly.
    private var shownSeason: Int { currentVideo.season ?? season }
    private var episodeHidden: Bool {
        DetailEpisodeReveal.hidden(item: meta, video: currentVideo, row: rowReveal, revealed: detailReveal)
    }

    private var offeredVideoIsCurrent: Bool {
        guard let offer = initialTraktNextEpisodeOffer else { return true }
        guard offer.isCurrent(), initialTraktSessionID == offer.sessionID,
              initialContinueWatchingIntent == offer.intent,
              meta.id == offer.target.metaID, meta.type == offer.target.type,
              let matched = offer.matchingVideo(details: core.metaDetails) else { return false }
        return matched.id == currentVideo.id && matched.season == currentVideo.season
            && matched.episode == currentVideo.episode
    }

    private func moveToEpisodeTop(using proxy: ScrollViewProxy) {
        // Keep programmatic episode-top recovery deterministic without animating for users who
        // requested reduced motion.
        withAnimation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.25)) {
            proxy.scrollTo(DetailFocusAnchor.top, anchor: .top)
        }
        DispatchQueue.main.async {
            episodeFocusTarget = .top
            TabBarHealer.heal("episode-detail-focus-top")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            TabBarHealer.heal("episode-detail-focus-top+layout")
        }
    }

    var body: some View {
        ZStack {
            FullBleedBackdrop(url: episodeHidden ? nil : currentVideo.thumbnail,
                              fallbackURLs: [meta.background, meta.poster],
                              allowsUltraHD: currentVideo.thumbnail != nil || meta.background != nil)
            if presenter.request == nil, offeredVideoIsCurrent {
                EpisodeDetailTrailer(parent: meta, video: currentVideo, hidden: episodeHidden)
                    .id(presenter.requestGeneration)
                    .ignoresSafeArea()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.lg) {
                        Color.clear.frame(height: 0).id(DetailFocusAnchor.top)
                        Spacer().frame(height: 400)   // let the episode still own the top of the screen
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text(verbatim: meta.name.addonDisplayText.uppercased())
                                .font(Theme.Typography.eyebrow).tracking(1.5)
                                .foregroundStyle(Theme.Palette.accent)
                            Text(verbatim: episodeTitle.addonDisplayText).accessibilityAddTraits(.isHeader)
                                .font(Theme.Typography.screenTitle)
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .lineLimit(2).minimumScaleFactor(0.7)
                                .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                            episodeMetaRow
                            if !episodeHidden, !feedback.detailOptions.hideSynopsis, let overview = currentVideo.overview, !overview.isEmpty {
                                Text(verbatim: overview.addonDisplayParagraph)
                                    .font(Theme.Typography.body)
                                    .foregroundStyle(Theme.Palette.textSecondary)
                                    .lineLimit(4).lineSpacing(2)
                                    .frame(maxWidth: 1000, alignment: .leading)
                            }
                        }
                        .modifier(TVDetailTrailerPosition())
                        .focusable()
                        .focused($episodeFocusTarget, equals: .top)
                        .accessibilityElement(children: .combine)
                        CoreStreamList(title: "\(meta.name) · S\(shownSeason)·E\(currentVideo.episode ?? 0)", profiles: profiles,
                                   meta: PlaybackMeta(libraryId: meta.id, videoId: currentVideo.id, type: meta.type,
                                                      name: meta.name, poster: meta.poster,
                                                      season: currentVideo.season, episode: currentVideo.episode),
                                   watchPartyOverview: episodeHidden || feedback.detailOptions.hideSynopsis
                                       ? nil : (currentVideo.overview ?? meta.description),
                                   detailVisits: detailVisits,
                                   titleMatchTarget: SourceTitleMatch.Target(title: meta.name,
                                       season: currentVideo.season, episode: currentVideo.episode),
                                   episodes: episodes,
                                   // Detail metadata is a launch/current-season view, not proof of a settled full-title
                                   // CoreMetaDetails aggregation. Terminal refresh may upgrade this only from its exact
                                   // request-owned appleCWTerminalFullMeta receipt.
                                   seriesInventoryAuthority: .launch,
                                   episodeStreamId: currentVideo.id,   // scope by episodic context (covers collections/franchise too)
                                   episodeTargetGeneration: episodeTargetGeneration,
                                   episodeTargetIsCurrent: { videoID, generation in
                                       videoID == currentVideo.id && generation == episodeTargetGeneration
                                   },
                                   // Roles, not an ordered candidate list: this page states what each id IS
                                   // and the ONE shared resolver requires all applicable valid heads to agree.
                                   // A conflicting catalog/default/current combination fails closed, while the FIELD CASE survives --
                                   // a TMDB-identified series with no defaultVideoId ("tmdb:94997") holds its
                                   // IMDb identity only on the EPISODE video id ("tt0460649:3:6"), which the
                                   // series kind still admits as the last role.
                                   identityRoles: SourceIndexIdentity.Roles(
                                       catalogID: meta.id,
                                       defaultVideoID: meta.behaviorHints?.defaultVideoId,
                                       currentVideoID: currentVideo.id,
                                       kind: .series
                                   ),
                                   initialStartAtSeconds: initialStartAtSeconds,
                                   initialResumeFromLink: initialResumeFromLink,
                                   initialTraktSessionID: initialTraktSessionID,
                                   initialContinueWatchingIntent: initialContinueWatchingIntent,
                                   initialTraktNextEpisodeOffer: initialTraktNextEpisodeOffer,
                                   autoPlayOnAppear: autoPlayOnAppear, randomPlayIntent: randomPlayIntent,
                                   playbackQueueToken: playbackQueueToken,
                                   randomPlayMetadata: meta, randomPlayVideo: currentVideo,
                                   suppressPreferenceAutoPlay: suppressPreferenceAutoPlay,
                                   onDetailMove: { direction, region in
                                       guard direction == .up,
                                             TVDetailActionFocusPolicy.destination(
                                                from: region,
                                                direction: .up,
                                                state: TVDetailActionFocusPolicy.persistentTitleActions
                                             ) == .top else { return }
                                       moveToEpisodeTop(using: proxy)
                                   },
                                   // Re-find sources: same per-episode stream args this page's loadMeta uses.
                                   performRefindLoad: {
                                       guard offeredVideoIsCurrent else { return }
                                       core.refindSources(type: "series", id: meta.id,
                                                          streamType: "series", streamId: currentVideo.id)
                                   })
                        DetailEpisodeInformation(item: meta, video: currentVideo, source: detailSeason, hidden: episodeHidden) {
                            detailReveal = .init(item: meta, video: currentVideo)
                        }
                        .environment(\.detailInteraction, {
                            guard presenter.request == nil else { return }
                            randomPlayIntent?.revoke()
                            detailVisits.send()
                        })
                        .focusSection()
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.bottom, Theme.Space.xl)
            }
        }
        }
        .observeDetailTrailerCovers()
        .trailerExpandControl()
        .trailerIdleScope()
        .modifier(TopShelfPreviewWatch())
        .environment(\.tvDetailEntry, entryFocus)
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
        .onAppear {
            guard offeredVideoIsCurrent else { return }
            // A manual recovery starts from CoreStreamList after it binds the auxiliary contributors.
            guard manualEpisodeSourceID != currentVideo.id,
                  seriesMixStart?.isPrepared(ticketID: randomPlayIntent?.ticketID, showID: meta.id,
                                             video: currentVideo) != true else { return }
            core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: currentVideo.id)
        }
        .onDisappear {
            if initialTraktNextEpisodeOffer != nil { episodeTargetGeneration &+= 1 }
        }
        // Binge-advance refresh: when the player closes, continuous play may have advanced past the episode this
        // page launched from. Follow the engine's resume episode so the page (title, backdrop, meta, and the
        // Watch-Now PlaybackMeta) shows the CURRENT episode, and re-point meta_details at it so a second Watch-Now
        // resolves + plays THAT episode's streams. Guarded on a real move to a known episode, so a no-op close
        // (paused, same episode) leaves the page untouched.
        .onChange(of: presenter.request == nil) {
            guard presenter.request?.privatePlayback == nil, !presenter.closedPrivatePlayback else { return }
            reanchorPageToEngineEpisode(preferPlaybackCloseReceipt: true)
        }
        // Binge-desync fix #4: ALSO re-derive on app foreground, not just player dismissal. This pushed
        // page stays mounted behind the player across a background boundary (no dismissal event fires),
        // so returning to the app used to find it - and the Back target it IS - frozen on the launch
        // episode. Guarded inside: while the player cover is still up nothing moves (its dismissal
        // re-points as before), so the live player's engine slot is never reloaded from under it.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            reanchorPageToEngineEpisode(preferPlaybackCloseReceipt: false)
        }
    }

    /// Binge-advance re-point, shared by BOTH triggers (player dismissal + app foreground): follow the
    /// engine's resume episode so the page (title, backdrop, meta, and the Watch-Now PlaybackMeta) shows
    /// the CURRENT episode, and re-point meta_details at it so a second Watch-Now resolves + plays THAT
    /// episode's streams. Guarded on the player being down (a foreground with the cover still up leaves
    /// the live player's engine slot alone) and on a real move to a known episode, so a no-op close
    /// (paused, same episode) leaves the page untouched.
    private func reanchorPageToEngineEpisode(preferPlaybackCloseReceipt: Bool) {
        guard !keepsDownloadEpisode else { return }
        guard initialTraktNextEpisodeOffer == nil else { return }
        let committed = preferPlaybackCloseReceipt ? presenter.playbackCloseReceipt : nil
        let attempted = preferPlaybackCloseReceipt ? presenter.playbackCloseAttempt : nil
        guard presenter.request == nil,
              let id = resolvedResumeVideoID(committed: committed, attempted: attempted),
              id != currentVideo.id,
              let moved = episodes.first(where: { $0.id == id }) else { return }
        episodeTargetGeneration &+= 1
        currentVideo = moved
        core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: moved.id)
    }

    /// Season/episode, air date, then the show-level facts (runtime, rating, genres) for context.
    private var episodeMetaRow: some View {
        HStack(spacing: Theme.Space.md) {
            Text("S\(shownSeason) · E\(currentVideo.episode ?? 0)")
            if let released = currentVideo.released, released.count >= 10 { Text(String(released.prefix(10))) }
            if let rt = meta.runtime { Text(verbatim: rt.addonDisplayText) }
            let genres = meta.genres
            if !genres.isEmpty { Text(verbatim: genres.prefix(3).map(\.addonDisplayText).joined(separator: " · ")).lineLimit(1) }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
    }

    private var episodeTitle: String {
        let t = episodeHidden ? "" : (currentVideo.title ?? "")
        return t.isEmpty ? "Episode \(currentVideo.episode ?? 0)" : t
    }
}

struct TVBackdropRequest: Equatable {
    struct Focus: Equatable {
        let grant: UUID
        let id: UUID
    }
    let candidates: [String]
    let maxPixel: Int
    let focus: Focus?
}

/// One decoded frame per mounted backdrop. Only a browse focus change under the same grant
/// may borrow that frame, and only until the replacement succeeds or exhausts its candidates.
@MainActor final class TVBackdropFrame<Artwork>: ObservableObject {
    @Published private var decoded: (request: TVBackdropRequest, image: Artwork)?
    private var ticket: UUID?

    func display(for request: TVBackdropRequest) -> (image: Artwork, dimmed: Bool)? {
        guard let decoded else { return nil }
        if decoded.request == request { return (decoded.image, false) }
        guard let focus = request.focus, decoded.request.focus?.grant == focus.grant,
              !request.candidates.isEmpty else { return nil }
        return (decoded.image, true)
    }

    func retire() {
        ticket = nil
        if decoded != nil { decoded = nil }
    }

    /// A 4K original takes seconds to arrive. `draft` is the same picture in a small size, shown until then.
    func load(_ request: TVBackdropRequest, draft: String? = nil, isCurrent: @MainActor () -> Bool,
              fetch: @MainActor (String, Int) async -> Artwork?) async {
        guard !Task.isCancelled else { return }
        guard isCurrent(), !request.candidates.isEmpty else { retire(); return }
        let attempt = UUID()
        ticket = attempt
        if decoded != nil, display(for: request) == nil { decoded = nil }
        if let draft, decoded?.request != request {
            let small = await fetch(draft, HeroArtworkQualityPolicy.mobileLongEdge)
            guard ticket == attempt, !Task.isCancelled else { return }
            guard isCurrent() else { retire(); return }
            if let small { decoded = (request, small) }
        }
        let image: Artwork? = await ArtworkFallbackPolicy.firstAvailable(request.candidates) { url in
            guard self.ticket == attempt, isCurrent() else { return nil }
            return await fetch(url, request.maxPixel)
        }
        guard ticket == attempt, !Task.isCancelled else { return }
        guard isCurrent() else { retire(); return }
        // Without the original, its small copy stays. Another title's picture never does.
        guard let image else { return decoded?.request == request && draft != nil ? () : retire() }
        decoded = (request, image)
    }
}

/// Full-screen backdrop for the cinematic pages: the artwork fills the entire viewport (no dead black
/// band anywhere), with canvas scrims that keep the lower text block and the leading edge readable
/// while the image stays vivid up top. Content scrolls over it.
struct FullBleedBackdrop: View {
    @Environment(\.viewerGradient) private var gradient
    @Environment(\.browseRendering) private var rendering
    let url: String?
    var fallbackURLs: [String?] = []
    // Series often have no landscape `background` and fall back to the PORTRAIT poster: .fill would crop a
    // tall image inside the wide hero band, so the series hero passes .fit. Defaults to .fill (movies + all
    // other call sites have a 16:9 backdrop and want it edge-to-edge), keeping those paths unchanged.
    var contentMode: ContentMode = .fill
    var allowsUltraHD = true
    var focus: TVBackdropRequest.Focus? = nil
    var animatesFocus = false
    var isCurrent: @MainActor () -> Bool = { true }
    @EnvironmentObject private var theme: ThemeManager
    @StateObject private var frame = TVBackdropFrame<UIImage>()

    private var maxPixel: Int {
        let bounds = UIScreen.main.nativeBounds
        let requested = HeroArtworkQualityPolicy.maxPixel(
            for: .tvOS,
            displayLongEdge: Int(max(bounds.width, bounds.height))
        )
        // Settings > Effects and performance can cap hero art at 1080p even on a 4K display.
        let budget = allowsUltraHD && !VisualEffects.hdArtworkOnly ? requested : min(requested, HeroArtworkQualityPolicy.fullHDLongEdge)
        return rendering.heroPixels(budget, display: Int(max(bounds.width, bounds.height)))
    }

    private var artworkCandidates: [String] {
        ArtworkFallbackPolicy.candidates(([url] + fallbackURLs).map {
            HeroArtworkQualityPolicy.preferredURL($0, maxPixel: maxPixel)
        })
    }

    var body: some View {
        let edgeColor = gradient.tint ?? Theme.Palette.canvas
        let request = TVBackdropRequest(candidates: artworkCandidates, maxPixel: maxPixel, focus: focus)
        Color.clear
            .overlay {
                if isCurrent(), let visible = frame.display(for: request) {
                    Image(uiImage: visible.image).resizable().aspectRatio(contentMode: contentMode)
                        .opacity(visible.dimmed ? 0.42 : 1)
                        .animation(animatesFocus ? .easeOut(duration: 0.22) : nil, value: visible.dimmed)
                        .accessibilityHidden(true)
                } else {
                    Theme.Palette.surface1
                }
            }
            .clipped()
            .overlay(
                // Light hand: the artwork stays vivid across most of the screen; just enough
                // canvas at the bottom for rows and at the leading edge for the text block.
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: edgeColor.opacity(0.18), location: 0.50),
                    .init(color: edgeColor.opacity(0.55), location: 0.78),
                    .init(color: edgeColor.opacity(0.88), location: 1.0),
                ], startPoint: .top, endPoint: .bottom))
            .overlay(
                LinearGradient(colors: [edgeColor.opacity(0.6), .clear],
                               startPoint: .leading, endPoint: .center))
            .ignoresSafeArea()
            .task(id: request) {
                if request.focus != nil {
                    guard await rendering.readyForArtwork(), isCurrent() else { return }
                }
                let draft = HeroArtworkQualityPolicy.draftURL(url, maxPixel: maxPixel)
                await frame.load(request, draft: draft, isCurrent: isCurrent) { url, size in
                    await PosterImageLoader.load(url, maxPixel: CGFloat(size), grant: request.focus?.grant)
                }
            }
            .onDisappear { frame.retire() }
    }
}

/// The per-addon stream list from the engine: source filter chips + each addon's streams shown
/// exactly as the addon labelled them (name + full description), with direct/debrid vs torrent.
/// A stable-identity source row: a content id (`CoreStream.id`) plus an occurrence index disambiguates
/// duplicate streams that share the same id, so the ~4/sec republish no longer reassigns every row's identity
/// (which stranded the tvOS focus handle and defeated Lazy diffing). Built bounded to the render window, so the
/// per-row string work stays capped no matter how many thousand sources a title returns.
private typealias SourceRow = SourceQuickFilterPolicy.Row

struct CoreStreamList: View {
    @Environment(\.manualMovieSources) private var manualMovieSources
    @Environment(\.seriesMixStart) private var seriesMixStart
    @State private var requestedManualSources = false
    @Environment(\.manualEpisodeSourceID) private var manualEpisodeSourceID
    @Environment(\.watchPartyPage) private var watchPartyPage
    @Environment(\.liveChannelPage) private var liveChannelPage
    let title: String
    /// The mounting detail/episode view's existing owner; never replace pending intent authority with a singleton.
    @ObservedObject var profiles: ProfileStore
    var meta: PlaybackMeta? = nil
    var watchPartyOverview: String? = nil
    var detailVisits = PassthroughSubject<Void, Never>()
    var retirePageTrailer: () -> Void = {}
    // Only the movie page supplies a presentation slot. Episode and live pages cannot opt in.
    var cinemaIntro: Binding<CinemaIntroSession?>? = nil
    var introRating: Double? = nil
    /// The mounting movie or episode owns the release target. Live pages leave it nil.
    var titleMatchTarget: SourceTitleMatch.Target? = nil
    var episodes: [CoreVideo] = []               // the season's episodes (series only), for the player's Prev/Next/Episodes
    var seriesInventoryAuthority: AppleCWSeriesInventory.Authority = .launch
    /// The episode id to scope stream assembly + the readiness gate to (binge-desync fix, symptom 3). Set by the
    /// episodic page (CoreEpisodeStreams) so the list only ever assembles + plays THIS episode's groups, never the
    /// episode the engine's meta_details last resolved. Scoped by episodic CONTEXT, not meta.type, so franchise /
    /// collection pages (a non-series meta routed to seriesPage) are covered too. nil on movie/live pages -> unscoped.
    var episodeStreamId: String? = nil
    var episodeTargetGeneration = 0
    var episodeTargetIsCurrent: ((String?, Int) -> Bool)? = nil
    /// The identity ROLES of the title this list belongs to, stated by the page that mounts it. The list
    /// never derives an identity of its own: it forwards these to the ONE shared resolver, so the pool key,
    /// the TorBox key, and the publication token are the same identity by construction rather than by three
    /// call sites agreeing. A live channel typically resolves to nothing, which disables both contributors.
    var identityRoles = SourceIndexIdentity.Roles(
        catalogID: nil, defaultVideoID: nil, currentVideoID: nil, kind: .movie
    )
    /// One navigation-carried resume offset, consumed by the first content play only.
    var initialStartAtSeconds: Double? = nil
    var initialResumeFromLink = false
    /// Exact Trakt session that owns `initialStartAtSeconds`. nil means the offset is local, not remote.
    var initialTraktSessionID: TraktSessionID? = nil
    var initialContinueWatchingIntent: HomeContinueWatchingSelection.Intent? = nil
    var initialTraktNextEpisodeOffer: TraktNextEpisodeOffer? = nil
    // BEGIN TV RANDOM PLAY SOURCE INPUT
    var autoPlayOnAppear = false
    var randomPlayIntent: RandomPickPlayIntent? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var randomPlayMetadata: CoreMetaItem? = nil
    var randomPlayVideo: CoreVideo? = nil
    var suppressPreferenceAutoPlay = false
    private struct RandomPlayAttempt {
        let intent: RandomPickPlayIntent
        let claim: UUID
        let source: SourceListModel.PlaybackReceipt
    }
    // END TV RANDOM PLAY SOURCE INPUT
    /// Optional detail action supplied by the mounting page (the movie trailer). It joins the secondary
    /// row so every action remains in one of the two semantic focus sections instead of forming a stray
    /// third row above the source controls. `AnyView` keeps this view's generic surface unchanged for the
    /// live and episodic call sites, which have no secondary page-owned action.
    var secondaryAction: AnyView? = nil
    var titleShareURL: URL? = nil
    /// Parent detail focus graph callback. The source list owns its action/lower row transitions; it invokes
    /// this only when the primary row must hand focus to the visible metadata/top target.
    var onDetailMove: ((MoveCommandDirection, DetailFocusRegion) -> Void)? = nil
    /// Movie lower rails live outside this child view, so they share the movie page's visible focus state for
    /// the source secondary row. Episode pages leave this nil and use the source-local focus state instead.
    var parentFocusTarget: FocusState<DetailFocusRegion?>.Binding? = nil
    /// "Re-find sources": the exact engine `refindSources` call, wired by the mounting page (which owns the
    /// title/episode stream args). This list owns the auxiliary contributors + the `SourceListModel`, so its
    /// own `refindSources()` handler busts the per-title caches and repaints, then invokes this to Unload ->
    /// Load the engine meta. nil (or the RemoteConfig kill switch off) hides the control.
    var performRefindLoad: (() -> Void)? = nil

    /// The title's resolved IMDb identity. ONE value: the pool and the IMDb-keyed TorBox index take the same
    /// IMDb-only key (decision REQ-260721-33), so there is no second field for a caller to pick wrongly.
    private var titleIdentity: SourceIndexIdentity.Resolved {
        SourceIndexIdentity.resolve(identityRoles)
    }

    @ViewBuilder private var ratingChip: some View {
        if let meta, !isLive, liveChannelPage == nil, presenter.request == nil, privateOffer == nil {
            TrackerActionsButton(expectedID: meta.libraryId, expectedType: meta.type, videoID: episodeStreamId,
                                 season: meta.season, episode: meta.episode) {
                cancelForReview(videoID: meta.videoId)
            }
        }
    }

    @EnvironmentObject private var core: CoreBridge
    @State private var sourceFilter: String? = nil
    // A temporary choice for this title. Preserve it through partial replies and Re-find.
    @State private var sourceSort: SourceSortPolicy.Mode = .addon
    @State private var sourceRefreshDebounce: Task<Void, Never>? = nil
    @State private var sourceContributionTask: Task<Void, Never>? = nil
    @State private var sourceContributionPolicy = SourceContributionWorkPolicy()
    @State private var sourceRefreshPlaybackGate = SourceRefreshPlaybackGate()
    private static let sourceRefreshDebounceMs = 400   // trailing settle for the add-on load storm, mirrors coalesceMs intent
    @State private var showAllSources = false   // the full ranked list is revealed on demand (Watch-Now first)
    // Render only the top N ranked rows at a time; a popular title returns 4000+ sources and instantiating
    // every row (even lazily) plus reassigning identity ~4x/sec starved the tvOS focus engine. "Show more"
    // grows the window by a step. Ranking + auto-pick still run over the FULL list; this caps RENDERING only.
    @State private var sourceWindow = SourceResultWindow()
    private static let sourceWindowInitial = 100
    private static let sourceWindowStep = 100
    @State private var showQualityPicker = false   // level 1: pick a resolution tier
    @State private var qualityTier: String? = nil  // level 2: pick a flavor inside that tier
    @State private var showAudioLanguagePicker = false   // session audio-language filter dialog
    @State private var launchEnginePreference: PlayerEngineRouter.Override? = nil
    @State private var showPlayerPicker = false
    @State private var sourceHandoff = SourcePlayerChoicePolicy.Handoff()
    @State private var privateOffer: PrivatePlaybackOffer?
    @State private var sourcePlaybackMessage: String?
    @StateObject private var movieFiles = MovieFileChooser()
    @State private var usenetResolutionInFlight = false
    @State private var watchPreparation = PlaybackPreparationState()
    /// The TorBox waits this page began for explicit NZB plays; leaving the page stops them and keeps the jobs.
    @State private var torBoxWaits = TorBoxUsenetWaitPage()
    /// Focus anchors are visible action controls: Watch/Resume owns `.primary`, and the first secondary action
    /// owns `.secondary`. Setting either target performs a real row transition; no dummy button is inserted.
    @FocusState private var sourceFocusTarget: DetailFocusRegion?
    // One primary focus binding follows the loading, Watch and unavailable controls.
    @FocusState private var watchFocused: Bool
    @EnvironmentObject private var presenter: PlayerPresenter   // root-replacement player presentation
    @ObservedObject private var pinStore = SourcePinStore.shared   // pinned source floats to top + row menu/badge (#15)
    // Debrid cache AWARENESS: which raw torrents the user's debrid account has cached, so they badge +
    // rank up. Empty (no badges, ranking unchanged) with no debrid key configured.
    @StateObject private var debridCache = DebridCacheAwareness()
    // TorBox search-as-a-source (gated on a TorBox key): extra usenet + torrent sources from the public
    // TorBox search index, merged into the list. Empty (list unchanged) with no TorBox key.
    @StateObject private var torboxSearch = TorBoxSearchSource()
    // Community source index ("Singularity"): SERVE (merges corroborated pooled sources when the toggle is
    // on + signed in) + HOARD (fire-and-forget descriptor contribution). Fully gated + fail-soft inside
    // `SourceIndexClient`; keyed on this title's content id (imdb, plus :S:E for an episode's PlaybackMeta).
    @StateObject private var sourceIndex = SourceIndexServeSource()
    // Media servers (Plex/Jellyfin/Emby): resolves this title on the user's connected servers and merges the
    // direct-play hits as their own tier. Empty (list unchanged) with no server connected (dormant).
    @StateObject private var mediaServers = MediaServerSource()
    // Stremio account (api.strem.io). NOTE: the source-index SERVE read is gated on the VORTX-SYNC account
    // (VortXSyncManager, the moat-token identity), NOT this one -- see refreshSourceIndex().
    @EnvironmentObject private var account: StremioAccount
    // Offline-download state (#30, tvOS): the device-local index drives the Download chip's three
    // affordances (Download / Downloading / Downloaded) the same way iOS does. Device-local only; nothing
    // here syncs or touches the account library.
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var downloadSettings = DownloadTripSettings.shared
    @State private var downloadLaunchID: UUID?
    /// Once the user has confirmed (and dismissed) the storage-eviction warning the first time, never show
    /// it again. Per device (a plain @AppStorage bool), not synced.
    @AppStorage("stremiox.downloadEvictionAck") private var downloadEvictionAck = false
    /// Compact rows (#117): show each source as its parsed quality line (resolution · format · size)
    /// instead of the add-on's raw release name/blurb. Device-local; iOS/Mac read the SAME key.
    @AppStorage("vortx.streams.compactLabels") private var compactLabels = false
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    /// Drives the first-download confirmation dialog; carries the resolve closure to run on confirm.
    @State private var pendingDownload: (() -> Void)?
    /// Smart Source Selection (Lane A) auto-pick guard. Set once when the auto-pick fires so it never
    /// re-triggers; a viewer who backs out of the player lands on the full source list (the escape hatch).
    @State private var didAutoPick = false
    @State private var initialStartGate = OneShotResumeAdmissionGate<TraktSessionID>()
    @State private var trackerPlaybackTask: Task<Void, Never>?
    /// Only the most recent tap, including the title's own trailer, may present a player.
    @State private var sourceRowTask: Task<Void, Never>?

    private var coversDetailTrailer: Bool {
        showAllSources || watchPreparation.isActive || usenetResolutionInFlight
            || showQualityPicker || qualityTier != nil || showAudioLanguagePicker || showPlayerPicker
            || privateOffer != nil || sourcePlaybackMessage != nil || pendingDownload != nil
            || movieFiles.question != nil || movieFiles.message != nil
    }

    /// Pin context derived from the title being shown - a movie pin or a show pin, both keyed by the
    /// library (meta) id. A series episode list passes a `type: "series"` PlaybackMeta, so every episode
    /// shares the one show pin.
    private var pinContext: SourcePinContext? { meta.map { SourcePinContext(metaId: $0.libraryId, isSeries: $0.type == "series") } }
    private var sourcePin: ResolvedPin? { pinContext.flatMap { pinStore.effectivePin($0) } }
    /// A live channel has no fixed file to save, so the offline Download chip is hidden for it.
    private var isLive: Bool { meta.map { LiveTypes.contains($0.type) } ?? false }

    /// The RemoteConfig kill switch for the "Re-find sources" control (backend-first mandate). Baked ON, so a
    /// device that cannot reach RemoteConfig behaves exactly as today; an explicit remote OFF hides the control.
    /// Also requires the mounting page to have wired `performRefindLoad` (its exact engine stream args).
    private var refindEnabled: Bool {
        performRefindLoad != nil
            && RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources)
    }

    /// Re-find sources: bust this title/episode's per-title auxiliary caches, repaint the list to its loading
    /// state, then Unload -> Load the engine meta (via `performRefindLoad`) so expired sources are replaced. A
    /// plain re-Load would be an engine eq_update no-op; the Unload -> Load is what re-queries the add-ons.
    private func refindSources() {
        sourceHandoff.retire()
        trackerPlaybackTask?.cancel()
        sourceRowTask?.cancel()
        randomPlayIntent?.revoke()
        if initialTraktNextEpisodeOffer != nil,
           !targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration) { return }
        guard refindEnabled else { return }
        torboxSearch.invalidateCachedResult(for: auxiliaryTarget)
        mediaServers.invalidateCache()
        sourceIndex.clearResults()
        sourceList.beginRefresh()
        sourcesOwner = NativeDownloadOwner()
        performRefindLoad?()
    }

    /// The saved resume position (seconds) for this title/episode, or nil when there is none. Reads the
    /// SAME per-profile source `play(_:)` seeks to: the engine library item for engine-history profiles
    /// (via `engineResumeSeconds`), the overlay's own entry otherwise (via `ProfileStore.resumeOffset`).
    /// Suppressed for live channels (they no-op resume). Read-only; writes nothing.
    private var resumeSeconds: Double? {
        guard initialTraktNextEpisodeOffer == nil else { return nil }
        guard let meta, !isLive else { return nil }
        let secs = core.engineResumeSeconds(for: meta) ?? ProfileStore.shared.resumeOffset(for: meta)
        return secs >= 1 ? secs : nil
    }

    private var canWatchEarly: Bool {
        guard !isLive, let meta, !autoPlayOnAppear, randomPlayIntent == nil, playbackQueueToken == nil,
              initialStartAtSeconds == nil, initialTraktNextEpisodeOffer == nil, initialContinueWatchingIntent == nil,
              !WatchPartyLobby.shared.isPartyPage(watchPartyPage), resumeSeconds == nil else { return false }
        return sourceList.watchCanSkipRenewal(for: meta.libraryId, episodeID: episodeStreamId)
    }

    /// The runtime used to turn Trakt's playback PERCENT into a timecode. Prefers the engine's real
    /// (mpv-measured) duration and falls back to the meta's PROVISIONAL `runtime` string; nil when neither
    /// is known, which suppresses the chip rather than inventing a timecode. Unlike iOS, this view's `meta`
    /// is a PlaybackMeta (no runtime), so the fallback reads the loaded CoreMetaItem off the bridge.
    /// (`state.duration` is milliseconds, like `state.timeOffset`.)
    private var traktDurationSeconds: Double? {
        if let meta, let row = core.metaDetails?.libraryItem, row.id == meta.libraryId,
           !meta.usesSeriesLifecycle || row.state.videoId == meta.videoId,
           row.state.duration.isFinite, row.state.duration > 0 { return row.state.duration / 1000.0 }
        return ResidentMeta.fenced(core.metaDetails?.meta, pageID: meta?.libraryId ?? "") { $0.id }?.runtimeSeconds
    }

    /// A position Trakt holds from ANOTHER device worth offering, or nil. Read-only and advisory: it is NOT
    /// consulted by `resumeSeconds` or by the primary Watch/Resume button, which keep reading VortX's own
    /// authority. All policy lives in `TraktPlaybackShadow`, shared with iOS so the two cannot drift.
    /// Suppressed for live channels, which have no resume point to offer.
    private var traktSuggestion: AcceptedTrackerResume? {
        guard initialTraktNextEpisodeOffer == nil else { return nil }
        guard let meta, !isLive else { return nil }
        return AcceptedTrackerResume.offer(for: meta, localSeconds: resumeSeconds,
                                           durationSeconds: traktDurationSeconds)
    }

    /// Owns the source-list assembly + ranking OFF the SwiftUI render path (see `SourceListModel`):
    /// snapshot -> merge -> tombstone subtraction -> direct-links filter -> rank, coalesced at ~250 ms
    /// and run off-main, publishing once per real change. This body reads only the published output,
    /// so the CoreBridge revision storm during source search costs it nothing (the earlier
    /// DetailRankMemo cached only the rank and still re-assembled + re-signed per body eval).
    @StateObject private var sourceList = SourceListModel()
    @StateObject private var cloudSession = CloudSourceSession()
    /// The account owner of the device when this list's sources were requested. The listed addresses and
    /// headers were resolved for it, so Download best belongs to it and starts nothing once another owner
    /// took the device.
    @State private var sourcesOwner = NativeDownloadOwner()

    /// Source-page row graph. The row handler is the only move-command owner inside CoreStreamList: it moves
    /// secondary -> primary locally, lower -> the nearest available row, and delegates primary -> top to the
    /// mounting detail page. When the mounting page has no bridge (the live page), the returned handler is nil
    /// and the native focus engine owns the complete path. Left/right and Down return immediately to the native
    /// focus engine.
    private func sourceMoveHandler(from region: DetailFocusRegion,
                                   state: TVDetailActionState) -> ((MoveCommandDirection) -> Void)? {
        guard onDetailMove != nil else { return nil }
        return { direction in
            handleSourceMove(direction, from: region, state: state)
        }
    }

    private func handleSourceMove(_ direction: MoveCommandDirection,
                                  from region: DetailFocusRegion,
                                  state: TVDetailActionState) {
        guard direction == .up,
              let next = TVDetailActionFocusPolicy.destination(from: region, direction: .up, state: state) else { return }
        switch next {
        case .secondary:
            if let parentFocusTarget {
                sourceFocusTarget = nil
                parentFocusTarget.wrappedValue = .secondary
            } else {
                watchFocused = false
                sourceFocusTarget = .secondary
            }
        case .primary:
            parentFocusTarget?.wrappedValue = nil
            sourceFocusTarget = nil
            watchFocused = true
        case .top:
            onDetailMove?(direction, .primary)
        case .lower, .shell:
            break
        }
    }

    /// Use the mounting movie page's focus graph when supplied; otherwise keep episode focus local to the
    /// source list. A single control must not carry two active FocusState bindings during a row transition.
    @ViewBuilder
    private func focusSecondary<Content: View>(_ content: Content) -> some View {
        if let parentFocusTarget {
            content.focused(parentFocusTarget, equals: .secondary)
        } else {
            content.focused($sourceFocusTarget, equals: .secondary)
        }
    }

    private struct SourcePage: Identifiable {
        let id: String
        let addon: String
        let shown: Int
        let total: Int
    }

    private struct SourceDisplay {
        var rows: [SourceRow] = []
        var afterRow: [UUID: SourcePage] = [:]
        var trailing: [SourcePage] = []
        var unfinished: [SourcePage] = []
    }

    private func sourceDisplay(_ visible: [SourceQuickFilterPolicy.Group]) -> SourceDisplay {
        guard showAllSources else { return SourceDisplay() }
        var display = SourceDisplay()
        var rows: [SourceRow] = []
        var counts: [String: Int] = [:]
        var lastRows: [String: UUID] = [:]
        let order = cloudSession.activeOrder
        if sourceSort == .addon || sourceSort == .best {
            let takes = sourceWindow.takes(visible.map { ($0.id, $0.rows.count) }, limit: Self.sourceWindowInitial)
            for (group, take) in zip(visible, takes) {
                let count = take ?? 0
                let sourceRows = sourceSort == .addon ? group.addonRows : group.rows
                counts[group.id] = count
                guard count > 0 else { continue }
                let ordered = order?.promoted(sourceRows, id: \.id) ?? sourceRows
                rows.append(contentsOf: ordered.prefix(count))
                lastRows[group.id] = ordered[count - 1].id
            }
        } else {
            // Size and Seeders interleave add-ons. Keep one global order and put the
            // named expansion buttons at its end, even for add-ons outside the first page.
            let sorted = SourceSortPolicy.sorted(visible.flatMap(\.rows), by: sourceSort,
                size: { (row: SourceRow) -> Double in StreamRanking.sizeForSort(row.stream) },
                seeders: { (row: SourceRow) -> Int in StreamRanking.seedersForSort(row.stream) })
            let ordered = order?.promoted(sorted, id: \.id) ?? sorted
            (rows, counts) = sourceWindow.sortedRows(ordered, limit: Self.sourceWindowInitial, id: \.groupID)
        }
        display.rows = rows
        for group in visible {
            let shown = counts[group.id] ?? 0
            guard shown < group.rows.count else { continue }
            let page = SourcePage(id: group.id, addon: group.group.addon, shown: shown, total: group.rows.count)
            display.unfinished.append(page)
            if let last = lastRows[group.id] { display.afterRow[last] = page }
            else { display.trailing.append(page) }
        }
        return display
    }

    private var sourceBackToTop: some View {
        Button {
            parentFocusTarget?.wrappedValue = nil
            sourceFocusTarget = nil
            watchFocused = true
        } label: {
            Label("Back to top", systemImage: "arrow.up")
        }
        .buttonStyle(ChipButtonStyle())
        .accessibilityHint("Returns to the source controls.")
    }

    private func sourcePageButton(_ page: SourcePage) -> some View {
        HStack(spacing: Theme.Space.md) {
            Button {
                sourceWindow.showMore(id: page.id, shown: page.shown, total: page.total, step: Self.sourceWindowStep)
            } label: {
                HStack(spacing: Theme.Space.sm) {
                    Label("Show more", systemImage: "chevron.down").fixedSize()
                    Text(verbatim: page.addon.addonDisplayText).lineLimit(1).truncationMode(.middle)
                    Text("· \(page.shown) of \(page.total)").fixedSize()
                }
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityLabel("Show more from \(page.addon.addonDisplayText), \(page.shown) of \(page.total) shown")
            sourceBackToTop.fixedSize()
        }
    }

    var body: some View {
        // While the player is up the tvOS shell stays MOUNTED behind it (RootView renders the player over an
        // opacity(0).disabled() RootTabView, it does not unmount the shell), so this body re-evaluates on every
        // CoreBridge @Published bump. Rebuilding a 1000+ stream ranked list behind the video saturates the main
        // thread and starves the mpv Metal surface of a layout pass (the "video stuck in a small rectangle /
        // 30s stall" symptom). Skip the whole rankedGroups(displayGroups(...)) + best + watchReady work and hold
        // a same-size placeholder; the view stays mounted so its @State (filter / collapse / picker) survives and
        // the list + focus target restore unchanged when the player closes (presenter.request flips back to nil).
        if presenter.request != nil {
            return AnyView(Color.clear.frame(minHeight: 1))
        }
        if initialTraktNextEpisodeOffer != nil,
           !targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration) {
            return AnyView(Text("This episode offer is no longer current. Return to Home to refresh."))
        }
        // Per-series quality memory: bias Watch Now toward the quality signature of
        // whatever this title played last (per profile), so a series you watch in a
        // specific quality keeps opening in it. Cached/instant still outranks it.
        let remembered = meta.flatMap { LastStreamStore.entry(for: $0.libraryId, profileID: ProfileStore.shared.activeID)?.qualityText }
        // Read the ranked list from the SourceListModel's published output. This body still re-evaluates
        // on every CoreBridge @Published bump while the list is open, but each eval is now a couple of
        // published-array reads: the assembly (merges + tombstones + direct-links filter) AND the rank
        // both run off-main inside the model, coalesced to at most ~4 rebuilds/sec. setContext is a few
        // cheap reads behind an equality guard, safe from body.
        // SCOPE TO THIS EPISODE (binge-desync fix, symptom 3's stream half): the episodic page passes the
        // episode's own id (episodeStreamId) so the list only ever assembles + plays THIS episode's stream
        // groups, never whatever episode the engine's meta_details last resolved (a binge-advanced later
        // episode). Mirrors iOS, which already passes `streamId: video.id`. Scoping by the explicit
        // episodic-context id, not meta.type, keeps franchise/collection pages (a non-series meta routed to
        // seriesPage) scoped too. Movies and live pass nil -> unscoped, unchanged.
        sourceList.setContext(
            metaId: meta?.libraryId ?? "", streamId: episodeStreamId, continuity: remembered, pin: sourcePin,
            auxiliaryTarget: auxiliaryTarget,
            mediaServerTarget: mediaServerTarget,
            titleMatch: titleMatchTarget
        )
        let requiredBase = liveChannelPage.flatMap { $0.provider == nil ? nil : $0.channel.addonBase }
        let groups = sourceList.groups
        let best = sourceList.best
        let streamCount = groups.reduce(0) { $0 + $1.streams.count }
        let visible = sourceList.quickFilterGroups.filter {
            (sourceFilter == nil || $0.group.id == sourceFilter) && (requiredBase == nil || $0.group.id == requiredBase)
        }
        // The display window never limits the ranked candidates for Watch or auto-pick.
        let display = sourceDisplay(visible)
        let shownRows = display.rows
        let visibleCount = visible.reduce(0) { $0 + $1.rows.count }
        // Scope the readiness gate to THIS episode too (binge-desync fix): the unscoped progress counts every
        // episode's add-ons that ever loaded into meta_details, so a stale page would read "ready" off the
        // binge-advanced episode's counts and one press would resolve against streams that are not this
        // episode's. Scoped, Watch-Now waits on THIS episode's add-ons (worst case it shows "Finding best…").
        let addons = episodeStreamId.map { core.streamLoadProgress(forStreamId: $0) } ?? core.streamLoadProgress()
        let loadingAddons = addons.total == 0 || addons.loaded < addons.total

        // Only an explicit Watch press can use an eligible partial result. Downloads, secondary
        // actions and automatic playback keep their complete-set requirement.
        let watchReady = sourceList.isSettled
        let earlyWatch = sourceList.earlyWatchOffer.flatMap { canWatchEarly ? $0 : nil }
        let primaryReady = watchReady || earlyWatch != nil
        let actionState = TVDetailActionState(
            isLive: isLive,
            hasTrailer: secondaryAction != nil,
            best: best == nil ? .absent : (primaryReady ? .ready : .settling),
            download: downloadChipState()
        )
        let actionRows = TVDetailActionFocusPolicy.rows(for: actionState)

        return AnyView(VStack(alignment: .leading, spacing: Theme.Space.md) {
            MediaServerSourceNotices(source: mediaServers, target: mediaServerTarget)
            // Singularity renders INLINE ONLY: its merged group flows through the ranked list like any
            // add-on, sortable with the user's sort (owner decision; the pinned duplicate section that
            // floated an unsortable top-6 above the list was removed on both platforms).
            //
            // The primary source row is intentionally separate from the independent secondary row below.
            // In particular, the secondary row is not nested in `if let best`: a movie trailer remains
            // visible and playable while add-ons are loading, when no source is returned, and after a failed
            // source request.
            if let meta, !isLive {
                WatchPartySourceChoice(meta: meta, list: sourceList, pin: sourcePin, play: { stream, origin, grant in
                    guard presenter.request == nil, playbackQueueToken == nil,
                          targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration),
                          playableURL(for: stream) != nil else { return }
                    retirePendingPlayback()
                    sourceHandoff.retire()
                    await playResolving(stream, explicit: !grant.automatic, startProposal: proposedInitialStart(fromStart: false),
                                        sourceOrigin: origin, partyLaunch: grant)
                }, chooseAnother: {
                    randomPlayIntent?.revoke()
                    didAutoPick = true
                    showAllSources = true
                })
            }
            // PRIMARY: playback and source selection decisions. The same semantic row remains mounted while
            // the source state changes from loading -> ready -> failed, so its focus target never disappears.
            TVDetailActionRow(accessibilityLabel: String(localized: "Playback and source actions"),
                              onMoveCommand: sourceMoveHandler(from: .primary, state: actionState)) {
                if let meta, !isLive, let copy = downloads.playableDownload(for: meta) {
                    Button {
                        let launchID = UUID()
                        let generation = episodeTargetGeneration
                        let videoID = episodeStreamId
                        downloadLaunchID = launchID
                        retirePageTrailer()
                        sourceHandoff.retire()
                        trackerPlaybackTask?.cancel()
                        sourceRowTask?.cancel()
                        watchPreparation.cancel()
                        randomPlayIntent?.revoke()
                        presenter.presentDownloaded(copy, core: core, stillCurrent: {
                            downloadLaunchID == launchID && targetIsCurrent(videoID: videoID, generation: generation)
                        })
                    } label: {
                        Label("Play downloaded", systemImage: "play.fill")
                    }
                    .buttonStyle(ChipButtonStyle())
                }
                if let best = earlyWatch?.stream ?? best {
                    // Keep the button focusable while loading. A press always names the displayed row.
                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            if primaryReady, earlyWatch != nil || sourceList.isSettled {
                                guard cinemaIntro?.wrappedValue == nil else { return }
                                if presentCinemaIntro(best, early: earlyWatch) { return }
                                playBest(best, in: groups, earlyWatch: earlyWatch)
                            }
                        } label: {
                            if watchPreparation.isActive {
                                HStack(spacing: Theme.Space.sm) {
                                    ProgressView().tint(Theme.Palette.onAccent)
                                    Text(watchPreparation.step.label)
                                }
                            } else if primaryReady {
                                // watchLabel derives from the EXACT stream this button plays, so it can never
                                // promise a quality it doesn't deliver. A saved resume position turns the
                                // lead-in into "Resume · 1:03" (playback already seeks there).
                                let lead = resumeSeconds.flatMap(resumeTimecode).map { timecode in
                                    String(localized: "Resume") + "  ·  " + timecode + "  ·  "
                                } ?? String(localized: "Watch in ")
                                Label { Text(verbatim: lead + StreamRanking.watchLabel(best)) } icon: { Image(systemName: "play.fill") }
                            } else {
                                HStack(spacing: Theme.Space.sm) {
                                    ProgressView().tint(Theme.Palette.onAccent)
                                    Text(verbatim: String(localized: "Finding best…  \(addons.loaded)/\(addons.total)"))
                                }
                            }
                        }
                        .buttonStyle(PrimaryActionStyle())
                        .focused($watchFocused)   // FIX H: target of the page's default focus
                    }
                } else if loadingAddons {
                    // The primary action slot remains present while sources are loading, so the source row's
                    // focus graph never points at a disappearing target. This is status, not a fake button.
                    HStack(spacing: Theme.Space.sm) {
                        ProgressView().tint(Theme.Palette.textPrimary)
                        Text(addons.total > 0 ? "Finding sources…  \(addons.loaded)/\(addons.total)" : "Finding sources…")
                    }
                    .vortxSourceCaption()
                    .fixedSize(horizontal: true, vertical: false)
                    .focusable()
                    .focused($watchFocused)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "Finding sources"))
                    .accessibilityHint(String(localized: "Sources are still loading."))
                } else {
                    // Done, nothing playable: a focusable status keeps the primary row in the graph, while
                    // the optional Re-find control below remains the meaningful recovery action.
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "exclamationmark.triangle")
                        Text("No sources found")
                    }
                    .vortxSourceCaption()
                    .fixedSize(horizontal: true, vertical: false)
                    .focusable()
                    .focused($watchFocused)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "No sources found"))
                    .accessibilityHint(String(localized: "Use Re-find sources to try again."))
                }

                if let best, watchReady {
                    // "Play from start" (backlog E): a secondary chip beside the primary "Resume · 1:03",
                    // shown only when a saved resume position exists. Plays the SAME best source the primary
                    // Watch/Resume would (never re-runs source selection, per the play-from-start invariant),
                    // just from 0:00, and leaves the stored resume point untouched. Mirrors iOS iOSDetailView.
                    if resumeSeconds != nil {
                        // Fires the instant it is shown: it lives inside `if let best` (a candidate already
                        // exists) and only appears for a title that has played before, so a returning press
                        // replays the remembered source from 0 via playBest's exact-source path. It does NOT
                        // share Watch-Now's `watchReady` add-on-settle gate: that gate made the chip a silent
                        // no-op during the multi-second settle window (the "Play from start does nothing"
                        // report), while the primary button at least showed a spinner. No dead press here.
                        Button { playBest(best, in: groups, fromStart: true) } label: {
                            Label("Play from start", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(ChipButtonStyle())
                    }

                    // "Resume from 41:23": a position Trakt holds from another device that is ahead of this
                    // one's. A SUGGESTION, never an override: the primary Watch/Resume above still plays from
                    // THIS device's own saved position, and tapping this only changes where this one playback
                    // begins (the same seam "Play from start" uses, via playBest's exact-source path, so it
                    // never re-picks the source either). Nothing here writes engine state, the account, or
                    // Trakt. Hidden unless the user opted in. Mirrors iOS iOSDetailView.
                    if let suggestion = traktSuggestion, let stamp = resumeTimecode(suggestion.seconds) {
                        Button {
                            playBest(
                                best,
                                in: groups,
                                resumeSuggestion: suggestion
                            )
                        } label: {
                            Label("Resume from \(stamp)", systemImage: "arrow.triangle.branch")
                        }
                        .buttonStyle(ChipButtonStyle())
                    }

                    // The visible quality dropdown, two levels: resolution tier first (4K / 1080p /
                    // 720p / Others), then the flavors inside it (Dolby Vision · Remux, HDR · Atmos, …).
                    if !sourceList.tiers.isEmpty {
                        Button { randomPlayIntent?.revoke(); showQualityPicker = true } label: {
                            Label("Quality", systemImage: "chevron.up.chevron.down")
                        }
                        .buttonStyle(ChipButtonStyle())
                        .confirmationDialog("Pick a quality", isPresented: $showQualityPicker, titleVisibility: .visible) {
                            ForEach(sourceList.tiers, id: \.self) { tier in
                                Button(tier) {
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 250_000_000)   // let level 1 dismiss first
                                        qualityTier = tier
                                    }
                                }
                            }
                        }
                        .background {
                            Color.clear.confirmationDialog(qualityTier ?? "",
                                                           isPresented: Binding(get: { qualityTier != nil },
                                                                                set: { if !$0 { qualityTier = nil } }),
                                                           titleVisibility: .visible) {
                                if let tier = qualityTier {
                                    ForEach(StreamRanking.variantOptions(groups, tier: tier), id: \.stream.id) { option in
                                        Button(option.label) { play(option.stream, sourceOrigin: SourceOrigin(id: option.groupID, addon: option.addon)) }
                                    }
                                }
                            }
                        }

                        // Session audio-language filter: one level (Auto + the curated language list). Picking a
                        // language re-ranks the list so releases carrying that audio float up; Auto = profile pref.
                    }
                    Button { randomPlayIntent?.revoke(); showAudioLanguagePicker = true } label: {
                        Label("Audio", systemImage: "captions.bubble")
                    }
                    .buttonStyle(ChipButtonStyle(selected: sourceList.sessionAudioLanguages != nil))
                    .confirmationDialog("Pick audio language", isPresented: $showAudioLanguagePicker, titleVisibility: .visible) {
                        Button("Auto") { randomPlayIntent?.revoke(); sourceList.sessionAudioLanguages = nil }
                        ForEach(TrackPreferences.commonLanguages, id: \.id) { lang in
                            Button(lang.label) { randomPlayIntent?.revoke(); sourceList.sessionAudioLanguages = [lang.id] }
                        }
                    }

                    Button { randomPlayIntent?.revoke(); showPlayerPicker = true } label: {
                        Label(launchPlayerLabel, systemImage: "play.rectangle")
                    }
                    .buttonStyle(ChipButtonStyle(selected: launchEnginePreference != nil))
                    .accessibilityHint("AVPlayer is used only for compatible sources. Other sources use the safe player route.")
                    .confirmationDialog("Pick a player", isPresented: $showPlayerPicker, titleVisibility: .visible) {
                        Button("Auto") { randomPlayIntent?.revoke(); launchEnginePreference = nil }
                        Button("VortX Player") { randomPlayIntent?.revoke(); launchEnginePreference = .mpv }
                        Button("AVPlayer when compatible") { randomPlayIntent?.revoke(); launchEnginePreference = .avfoundation }
                        #if VORTX_AETHER_ENGINE
                        if PlayerEngineRouter.aetherEngineAvailable {
                            Button("AetherEngine") { randomPlayIntent?.revoke(); launchEnginePreference = .aether }
                        }
                        #endif
                    }
                }

                // Keep the disclosure in one focus seat from first result through settlement.
                if actionRows.showsSourceList {
                    Button {
                        if !showAllSources {
                            if WatchPartyLobby.shared.isPartyPage(watchPartyPage) {
                                WatchPartyLobby.shared.sources.manualPick(videoID: meta?.videoId)
                            }
                            didAutoPick = true
                            randomPlayIntent?.revoke()
                        }
                        withAnimation { showAllSources.toggle() }
                    } label: {
                        Label(showAllSources ? "Hide sources" : "All sources · \(streamCount)",
                              systemImage: showAllSources ? "chevron.up" : "list.bullet")
                    }
                    .buttonStyle(ChipButtonStyle(selected: showAllSources))
                }

                // Re-find only after settlement. Leave a warmed next episode alone.
                if best != nil, watchReady, refindEnabled {
                    Button { refindSources() } label: {
                        Label("Re-find sources", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(ChipButtonStyle())
                }
                if let meta, !isLive {
                    WatchPartyEntry(meta: meta, overview: watchPartyOverview, artwork: meta.poster, onInteraction: {
                        randomPlayIntent?.revoke()
                        didAutoPick = true
                    })
                }
            }

            // SECONDARY: source-independent title actions are permanently mounted. Library is first and owns
            // this row's focus seat, so Trailer and Download may appear or disappear without invalidating a
            // focused target during a source refresh.
            if actionRows.showsSecondary {
                TVDetailActionRow(accessibilityLabel: String(localized: "Download and title actions"),
                                  onMoveCommand: sourceMoveHandler(from: .secondary, state: actionState)) {
                    if actionRows.showsLibrary {
                        focusSecondary(LibraryChip())
                    }
                    if actionRows.showsTrailer, let secondaryAction {
                        secondaryAction
                    }
                    if let titleShareURL { TVTitleShareChip(url: titleShareURL).id(titleShareURL) }
                    if actionRows.showsDownload, best != nil, let meta {
                        // Ranking thousands of possible downloads belongs to the tap, never to
                        // a redraw. Only a delayed confirmation can change the candidate.
                        downloadChip(ready: watchReady) {
                            let owner = sourcesOwner
                            guard owner.ownsDevice, owner.isCurrent else { return }
                            guard sourceList.isSettled, self.meta == meta,
                                  let candidate = downloadSettings.candidates(sourceList.groups, meta: meta, continuity: remembered,
                                      pin: sourcePin, cached: debridCache.cachedHashes).first else {
                                sourcePlaybackMessage = String(localized: "No available source meets your download quality or permissions.")
                                return
                            }
                            let immediate = downloadEvictionAck
                            requestDownload {
                                guard owner.ownsDevice, owner.isCurrent, self.meta == meta, sourceList.isSettled,
                                      immediate || downloadSettings.candidates(sourceList.groups, meta: meta, continuity: remembered,
                                          pin: sourcePin, cached: debridCache.cachedHashes).first == candidate
                                else { return }
                                Task { await downloadBest(candidate, owner: owner) }
                            }
                        }
                    }
                    WatchlistChip()
                    if let meta, !isLive {
                        ContentAdvisoryButton(subject: .init(playback: meta)) {
                            cancelForReview(videoID: meta.videoId)
                        }
                    }
                    if let meta, !isLive, liveChannelPage == nil, presenter.request == nil, privateOffer == nil,
                       let candidate = PlaybackTitleQueuePolicy.Candidate(
                        contentID: meta.libraryId, type: meta.type, title: meta.name,
                        videoIDHint: meta.type == "series" ? meta.videoId : nil,
                        episodeLabel: meta.season.flatMap { season in meta.episode.map { "S\(season)E\($0)" } }
                    ) { PlaybackTitleQueueButton(candidate: candidate, onInteraction: { randomPlayIntent?.revoke() }) }
                    if let meta, !isLive, liveChannelPage == nil, presenter.request == nil, privateOffer == nil {
                        TraktCommentsButton(expectedID: meta.libraryId, expectedType: meta.type, videoID: episodeStreamId,
                                            season: meta.season, episode: meta.episode) {
                            cancelForReview(videoID: meta.videoId)
                        }
                    }
                    ratingChip
                }
            }

            if let meta, !isLive, liveChannelPage == nil, presenter.request == nil, privateOffer == nil {
                SourceProviderRetryControls(title: meta.libraryId, episode: episodeStreamId) {
                    guard presenter.request == nil, privateOffer == nil,
                          targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration) else { return false }
                    cancelForReview(videoID: meta.videoId)
                    return true
                }
                .modifier(DetailMoveCommandHandler(action: sourceMoveHandler(from: .lower, state: actionState)))
            }

            if let best = earlyWatch?.stream ?? best {
                // #16: why the recommended source was auto-picked - the rank decision the per-row tags don't show.
                if showSourceExplanations, let reason = sourceList.sourceReasons?.recommendation(best) {
                    Text(verbatim: reason)
                        .font(Theme.Typography.label).vortxSourceCaption()
                }
                if loadingAddons && addons.total > 0 {
                    Text("Still finding more · \(addons.loaded)/\(addons.total) add-ons")
                        .font(Theme.Typography.label).vortxSourceCaption()
                }
                if showAllSources {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        if TVDetailSourceColumnFocusPolicy.filterBarOwnsUpEscape(groupsCount: groups.count, hasQuickFilters: true) {
                            // The filter bar is the column's top boundary: Up from any filter chip returns to
                            // the nearest semantic action row. (#206)
                            filterBar(SourceQuickFilterPolicy.inAddonOrder(groups, order: sourceList.sourceAddonIDs),
                                      total: streamCount)
                                .modifier(DetailMoveCommandHandler(action: sourceMoveHandler(from: .lower, state: actionState)))
                        }
                        SourceQuickFilterHelp(pinContext: pinContext, groups: visible, hasSourceMenu: hasSourceMenu)
                        if showSourceExplanations, sourceList.quickFilters.search.isActive {
                            Text(verbatim: sourceList.quickFilters.search.explanation)
                                .font(Theme.Typography.label).vortxSourceCaption()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if sourceList.preparingQuickFilters {
                            ProgressView("Finding sources…").vortxSourceCaption()
                        } else if visibleCount == 0 {
                            Text("No sources match these list filters.")
                                .font(Theme.Typography.body).vortxSourceCaption()
                            Button("Reset list filters") {
                                sourceList.setQuickFilters(.init())
                                sourceFilter = nil
                            }
                            .buttonStyle(ChipButtonStyle())
                        }
                        // LazyVStack so only on-screen rows are built; the window caps how many rows exist at all,
                        // keeping the focus tree small. Rows carry a stable content id (SourceRow), so the ~4/sec
                        // republish no longer reshuffles the focus handle mid-scroll.
                        let confirmedCache = debridCache.confirmedCacheSnapshot
                        LazyVStack(spacing: Theme.Space.sm) {
                            ForEach(Array(shownRows.enumerated()), id: \.element.id) { index, row in
                                let cached = isDebridCached(row.stream, hashes: confirmedCache.hashes,
                                                             usenetURLs: confirmedCache.usenetURLs)
                                let rowView = streamRow(row, cached: cached)
                                if TVDetailSourceColumnFocusPolicy.sourceRowOwnsUpEscape(at: index, groupsCount: groups.count, hasQuickFilters: true) {
                                    // No filter bar: the FIRST row is the column's top boundary, so Up from it
                                    // alone returns to the action row. Up from any deeper row stays native and
                                    // moves one row up in the list (#206).
                                    rowView.modifier(DetailMoveCommandHandler(action: sourceMoveHandler(from: .lower, state: actionState)))
                                } else {
                                    rowView
                                }
                                if let page = display.afterRow[row.id] {
                                    sourcePageButton(page)
                                }
                            }
                            ForEach(display.trailing) { page in sourcePageButton(page) }
                            if display.unfinished.count > 1 {
                                Button {
                                    sourceWindow.showAcross(display.unfinished.map { ($0.id, $0.shown, $0.total) },
                                                            step: Self.sourceWindowStep)
                                } label: {
                                    Label("Show more across add-ons", systemImage: "chevron.down")
                                }
                                .buttonStyle(ChipButtonStyle())
                            }
                            if let last = shownRows.last, display.afterRow[last.id] == nil && display.trailing.isEmpty {
                                sourceBackToTop
                            }
                        }
                    }
                    // The source column is its own focus section; only its top boundary (the filter bar, or the
                    // first row when there is no filter bar) owns the Up return to the nearest semantic action
                    // row. Up inside the list stays native so it moves one row up (#206). There is no page-level
                    // duplicate handler to swallow top -> shell.
                    .focusSection()
                    .modifier(SourceBadgeScope(rows: shownRows.count, playback: presenter.request != nil) {
                        guard let stream = shownRows.first?.stream else { return nil }
                        return StreamRanking.displayedRowFacts(stream, debridCached: nil)
                    })
                }
            } else {
                // Error/no-source status is a lower region. Its single handler covers Re-find as well as the
                // explanatory text's surrounding focus scope and returns to the nearest available action row.
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("None of your \(addons.total) add-on\(addons.total == 1 ? "" : "s") returned a playable source for this title.")
                        .font(Theme.Typography.body).vortxSourceCaption()
                    if refindEnabled {
                        Button { refindSources() } label: {
                            Label("Re-find sources", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(ChipButtonStyle())
                    }
                }
                .modifier(DetailMoveCommandHandler(action: sourceMoveHandler(from: .lower, state: actionState)))
            }
        }
        // Greedy width so the column never shrinks to its widest child. Without this, the Watch-Now state
        // (just two buttons + a status line, no full-width row yet) collapsed to button-width and an
        // enclosing ScrollView centered it, the "black bar with two buttons in the middle" bug.
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvDetailEntryFocus($watchFocused, true, slot: best != nil || earlyWatch != nil
            ? .watch : (loadingAddons ? .finding : .empty))
        .preference(key: DetailTrailerCoverKey.self, value: coversDetailTrailer)
        .movieFileDialog(movieFiles)
        .privatePlaybackPrompt($privateOffer)
        .alert("Playback", isPresented: Binding(
            get: { sourcePlaybackMessage != nil },
            set: { if !$0 { sourcePlaybackMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sourcePlaybackMessage ?? "")
        }
        // Warm the Trakt playback shadow so the "Resume from <time>" chip decides off a cache rather than
        // blocking the page on a network call. Internally throttled, opt-in gated, and a no-op when Trakt is
        // unconfigured or disconnected, so it costs nothing for everyone else. Mirrors iOS iOSDetailView.
        .onAppear { TraktPlaybackShadow.shared.refreshIfStale(core: core) }
        .onReceive(detailVisits) { _ in
            if presenter.request == nil { cancelForReview(videoID: meta?.videoId) }
        }
        // BEGIN TV RANDOM PLAY SOURCE LIFECYCLE
        .task(id: randomPlayMetadata?.id) {
            guard autoPlayOnAppear, let intent = randomPlayIntent, intent.isPending,
                  let metadata = randomPlayMetadata,
                  intent.bind(meta: metadata, video: randomPlayVideo, core: core, profiles: profiles) else { return }
            // No detached resolver: SwiftUI cancellation reaches every async boundary below.
            for await _ in sourceList.selectionUpdates.observe() {
                guard !Task.isCancelled, presenter.request == nil,
                      intent.isCurrent(core: core, profiles: profiles) else { intent.revoke(); return }
                if let best = sourceList.best, let source = sourceList.playbackReceipt(pin: sourcePin),
                   let claim = intent.claim(core: core, profiles: profiles) {
                    didAutoPick = true
                    let attempt = RandomPlayAttempt(intent: intent, claim: claim, source: source)
                    await playBestResolving(best, in: sourceList.groups, fromStart: false,
                                            startProposal: proposedInitialStart(fromStart: false), randomAttempt: attempt)
                    intent.revoke() // Failure/cancellation cannot retry this command on reappearance.
                    return
                }
            }
            intent.revoke()
        }
        .onReceive(core.metaDetailsPublisher) { randomPlayIntent?.invalidateMetadata($0) }
        .onChange(of: sourceFilter, initial: false) { _, _ in randomPlayIntent?.revoke() }
        .onChange(of: sourcePin, initial: false) { _, _ in randomPlayIntent?.revoke() }
        .onChange(of: sourceList.sessionAudioLanguages, initial: false) { _, _ in randomPlayIntent?.revoke() }
        .onDisappear {
            downloadLaunchID = nil
            randomPlayIntent?.revoke()
        }
        // END TV RANDOM PLAY SOURCE LIFECYCLE
        // Smart Source Selection (Lane A): auto-pick my best source, scoped to a SERIES episode page (meta
        // type "series"), which is only ever reached by pushing CoreEpisodeStreams. The inline movie / live
        // detail list (meta type "movie" / a live type) is deliberately excluded, so opening a movie detail
        // never auto-starts playback. Waits for SourceListModel's generation-owned complete-set receipt,
        // then routes through the EXISTING `playBest` auto-pick. Fires once; a manual pick (presenter.request
        // set) or backing out cancels/short-circuits it, leaving the full list.
        .task {
            guard !suppressPreferenceAutoPlay, randomPlayIntent == nil,
                  !WatchPartyLobby.shared.isPartyPage(watchPartyPage),
                  initialTraktNextEpisodeOffer == nil,
                  SourcePreferences.shared.autoPickBest,
                  meta?.usesSeriesLifecycle == true,
                  !didAutoPick else { return }
            for await _ in sourceList.selectionUpdates.observe() {
                guard !Task.isCancelled, presenter.request == nil, !didAutoPick,
                      SourcePreferences.shared.autoPickBest,
                      !WatchPartyLobby.shared.isPartyPage(watchPartyPage) else { return }
                if let best = sourceList.best, sourceList.playbackReceipt(pin: sourcePin) != nil {
                    didAutoPick = true
                    playBest(best, in: sourceList.groups, explicitSourceChoice: false)
                    return
                }
            }
        }
        // Debrid cache awareness: as add-ons answer (the load count climbs), check which raw torrents the
        // user's debrid account has cached. `refresh` de-dups by the hash set, so this only hits a provider
        // when the torrents change; with no debrid key it returns an empty set and nothing renders or re-ranks.
        .onChange(of: core.streamLoadProgress().loaded, initial: false) { _, _ in scheduleSourceRefresh() }
        // The Singularity pool answers asynchronously (a network fetch), so re-run the debrid cache check when
        // its streams arrive: each pooled torrent infohash is checked against the user's own debrid account
        // and resolves per-user instead of merely rendering.
        .onChange(of: sourceIndex.streams.count, initial: false) { _, _ in scheduleSourceRefresh() }
        // Reset the render window when the list collapses (so re-expanding starts fresh at the top) or the
        // title changes (a new list should not inherit the previous title's expanded window).
        .onChange(of: showAllSources, initial: false) { _, _ in if !showAllSources { sourceWindow = SourceResultWindow() } }
        .onChange(of: sourceList.quickFilters, initial: false) { _, _ in sourceWindow = SourceResultWindow() }
        .onChange(of: sourceSort, initial: false) { _, mode in
            if sourceList.nzbOrder != .original { sourceList.nzbOrder = .original }
            sourceList.setManualBest(mode == .best)
            sourceWindow = SourceResultWindow()
        }
        .onChange(of: meta?.libraryId, initial: false) { _, _ in
            sourceHandoff.retire()
            sourceSort = .addon
            trackerPlaybackTask?.cancel()
            sourceRowTask?.cancel()
            watchPreparation.cancel()
            sourceWindow = SourceResultWindow()
        }
        .onChange(of: episodeStreamId, initial: false) { _, _ in
            sourceHandoff.retire()
            sourceSort = .addon
            trackerPlaybackTask?.cancel()
            sourceRowTask?.cancel()
            watchPreparation.cancel()
            sourceWindow = SourceResultWindow()
        }
        // Auxiliary contributors carry the exact title/episode token. Each owner clears the old publication
        // before loading a replacement, and SourceListModel checks the same token again before merging.
        .onAppear {
            sourceHandoff.appear()
            sourcesOwner = NativeDownloadOwner()
            sourceList.bind(core: core, torbox: torboxSearch, singularity: sourceIndex,
                            mediaServers: mediaServers, debridCache: debridCache)
            if let manualMovieSources, let meta, meta.type == "movie", meta.libraryId == manualMovieSources,
               !requestedManualSources {
                requestedManualSources = true
                showAllSources = true
            }
            if let manualEpisodeSourceID, let meta, meta.videoId == manualEpisodeSourceID, !requestedManualSources {
                requestedManualSources = true
                showAllSources = true
                if refindEnabled {
                    refindSources()
                } else {
                    core.loadMeta(type: "series", id: meta.libraryId, streamType: "series", streamId: meta.videoId)
                }
            }
            AuxiliarySourcePipeline.refresh(
                target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            mediaServers.refresh(imdb: titleIdentity.titleID, season: meta?.season, episode: meta?.episode,
                                 title: meta?.name, year: titleMatchTarget?.year, publicationTarget: mediaServerTarget)
            refreshSourceIndex()
        }
        .onChange(of: SourceRefreshKey(publication: auxiliaryTarget, server: mediaServerTarget), initial: false) { _, _ in
            sourcesOwner = NativeDownloadOwner()
            AuxiliarySourcePipeline.refresh(
                target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            mediaServers.refresh(imdb: titleIdentity.titleID, season: meta?.season, episode: meta?.episode,
                                 title: meta?.name, year: titleMatchTarget?.year, publicationTarget: mediaServerTarget)
            refreshSourceIndex()
            scheduleSourceRefresh()
        }
        .onChange(of: core.playerActive, initial: false) { _, active in
            if active {
                sourceHandoff.retire()
                trackerPlaybackTask?.cancel()
                sourceRowTask?.cancel()
                sourceRefreshPlaybackGate.playbackStarted()
                sourceRefreshDebounce?.cancel()
                sourceRefreshDebounce = nil
                cancelSourceContribution(reason: "playback started")
            } else if sourceRefreshPlaybackGate.playbackEnded() {
                scheduleSourceRefresh()
            }
        }
        .onDisappear {
            sourceHandoff.disappear()
            sourceRefreshDebounce?.cancel()
            sourceRefreshDebounce = nil
            sourceRefreshPlaybackGate.reset()
            trackerPlaybackTask?.cancel()
            sourceRowTask?.cancel()
            trackerPlaybackTask = nil
            watchPreparation.cancel()
            cancelSourceContribution(reason: "detail disappeared")
            leaveTorBoxWaits()
        }
        .background(TorBoxUsenetWaitAnnouncer())
        // First-download storage-eviction warning (#30). Apple TV has no user-visible file system and the
        // OS can reclaim app storage under pressure, so a saved download may be removed by the system. Show
        // this once; on confirm we remember the ack and run the queued download, on cancel we drop it.
        .confirmationDialog("Save this download to Apple TV?",
                            isPresented: Binding(get: { pendingDownload != nil },
                                                 set: { if !$0 { pendingDownload = nil } }),
                            titleVisibility: .visible) {
            Button("Download") {
                downloadEvictionAck = true
                let run = pendingDownload
                pendingDownload = nil
                run?()
            }
            Button("Cancel", role: .cancel) { pendingDownload = nil }
        } message: {
            Text("tvOS can reclaim app storage when the device runs low, so a saved download may be removed by the system. Re-download it any time it is gone.")
        })
    }

    // MARK: Offline download (#30)

    /// The offline-download state for this list's video id, derived from `DownloadStore`. Mirrors iOS's
    /// `downloadChipState`: no record -> offer a download, an active record -> "Downloading", a completed
    /// record -> "Downloaded". Returns `.none` when there is no `meta` (e.g. a bare Search call site).
    private func downloadChipState() -> TVDetailDownloadState {
        guard !isLive, downloads.permitsLibrary else { return .unavailable }
        guard let meta else { return .none }
        switch downloads.detailStatus(libraryID: meta.libraryId, videoID: meta.videoId) {
        case .unavailable: return .unavailable
        case .none: return .none
        case .inProgress: return .inProgress
        case .done: return .done
        }
    }

    /// A focus-driven Download chip with state feedback (#30), the tvOS twin of the iOS `downloadChip`. The
    /// idle state offers a download (enabled only when `ready`); while a record is active it shows a spinner
    /// + "Downloading" and is disabled; once complete it shows a "Downloaded" check and is disabled. The
    /// action runs only from the idle state, so a press can't re-queue an in-flight or finished download.
    @ViewBuilder private func downloadChip(ready: Bool, action: @escaping () -> Void) -> some View {
        let state = downloadChipState()
        Button {
            if state == .none { action() }
        } label: {
            switch state {
            case .done:
                Label("Downloaded", systemImage: "checkmark.circle.fill")
            case .inProgress:
                HStack(spacing: Theme.Space.sm) {
                    ProgressView()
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

    /// Gate a download behind the one-time eviction warning. The first time, stash the resolve closure and
    /// open the confirmation dialog (which runs it on confirm); after the user has acknowledged it once,
    /// run immediately.
    private func requestDownload(_ run: @escaping () -> Void) {
        if downloadEvictionAck { run() } else { pendingDownload = run }
    }

    /// "Download best": the offline twin of Watch Now, downloading the already-ranked best source. Resolves
    /// the URL EXACTLY as `playResolving` does (cached-debrid direct link preferred, else the source's
    /// `playableURL`) and hands the SAME `PlaybackMeta` this list carries to `DownloadManager`. Device-local
    /// only; writes nothing to the account / libraryItem docs. No-op without a `meta` or a playable URL.
    @MainActor private func downloadBest(_ best: CoreStream, owner: NativeDownloadOwner) async {
        guard downloads.permitsLibrary, owner.isCurrent, owner.allows(best) else { return }
        let targetVideoID = episodeStreamId
        let targetGeneration = episodeTargetGeneration
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration) else { return }
        guard let pm = meta else { return }
        let hint = downloadEpisode(pm)
        let evidence = debridCache.providerEvidence(for: best)
        let ref: DebridPlaybackRef?
        if episodeStreamId != nil, best.url == nil, hint == nil {
            ref = nil
        } else {
            ref = await DebridCoordinator.shared.resolvedPlaybackRef(
                for: best, episode: hint, providerEvidence: evidence, permitsProviderCreate: true)
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration
            ), owner.isCurrent, owner.allows(best) else { ref?.nativeUsenetLease?.close(); return }
        }
        guard ref != nil || evidence == nil else { return }
        guard let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: best.isUsenet, resolvedURL: ref?.url,
            fallbackURL: best.playableURL(isEpisode: episodeStreamId != nil)
        ), targetIsCurrent(videoID: targetVideoID, generation: targetGeneration),
           DownloadSourcePolicy.permits(best, episode: hint, minimum: downloadSettings.minimum(for: pm), resolved: url)
        else { ref?.nativeUsenetLease?.close(); return }
        let record = await DownloadManager.shared.download(stream: best, meta: pm, resolvedURL: url,
                                        sourceName: best.name, qualityText: StreamRanking.signature(best),
                                        nativeUsenetLease: ref?.nativeUsenetLease, nativeOwner: owner,
                                        episodeReleaseDate: ReleaseAgenda.automaticEpisodeDate(episodes.first { $0.id == pm.videoId }?.released))
        if let notice = record.admissionNotice, owner.ownsDevice, owner.isCurrent, meta?.libraryId == pm.libraryId,
           meta?.videoId == pm.videoId, targetIsCurrent(videoID: targetVideoID, generation: targetGeneration) {
            sourcePlaybackMessage = notice
        }
    }

    /// The episode context for a debrid resolve, so a series episode resolves to the right file inside a
    /// season pack (matching `iOSDetailView.downloadBestSeries`). Nil for a movie / live.
    private func downloadEpisode(_ pm: PlaybackMeta) -> DebridEpisode? {
        guard episodeStreamId != nil, let s = pm.season, s >= 0,
              let e = pm.episode, e > 0 else { return nil }
        return DebridEpisode(season: s, episode: e)
    }

    /// Episode safety is keyed by the explicit stream target, not PlaybackMeta.type. Franchise and collection
    /// pages also pass an episodeStreamId while preserving their original metadata type.
    private var isEpisodePlayback: Bool { episodeStreamId != nil }

    private func targetIsCurrent(videoID: String?, generation: Int, randomAttempt: RandomPlayAttempt? = nil) -> Bool {
        guard !Task.isCancelled else { return false }
        if let randomAttempt {
            guard !Task.isCancelled, presenter.request == nil,
                  randomAttempt.intent.accepts(randomAttempt.claim, core: core, profiles: profiles,
                    sourceIsCurrent: sourceList.playbackReceiptIsCurrent(randomAttempt.source, pin: sourcePin)) else { return false }
        }
        guard initialContinueWatchingIntent?.isCurrent() != false else { return false }
        if let offer = initialTraktNextEpisodeOffer {
            guard !Task.isCancelled, offer.isCurrent(), initialTraktSessionID == offer.sessionID,
                  initialContinueWatchingIntent == offer.intent, let meta,
                  meta.libraryId == offer.target.metaID, meta.type == offer.target.type,
                  meta.videoId == offer.target.videoID, videoID == offer.target.videoID,
                  meta.season == offer.target.season, meta.episode == offer.target.episode,
                  let matched = offer.matchingVideo(details: core.metaDetails),
                  matched.id == meta.videoId else { return false }
        }
        if let episodeTargetIsCurrent {
            return episodeTargetIsCurrent(videoID, generation)
        }
        return videoID == episodeStreamId && generation == episodeTargetGeneration
    }

    private func consumeRandomPlay(_ attempt: RandomPlayAttempt?, ref: DebridPlaybackRef? = nil) -> Bool {
        if let attempt {
            guard !Task.isCancelled, presenter.request == nil,
                  attempt.intent.consume(attempt.claim, core: core, profiles: profiles,
                    sourceIsCurrent: sourceList.playbackReceiptIsCurrent(attempt.source, pin: sourcePin)) else { return false }
        }
        guard let playbackQueueToken else { return true }
        guard let meta, playbackQueueToken.admitResolvedSource(contentID: meta.libraryId,
                videoID: meta.videoId, type: meta.type) else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        return true
    }

    private var episodeHint: DebridEpisode? {
        guard isEpisodePlayback, let season = meta?.season, season >= 0,
              let episode = meta?.episode, episode > 0 else { return nil }
        return DebridEpisode(season: season, episode: episode)
    }

    private func playableURL(for stream: CoreStream) -> URL? {
        stream.playableURL(isEpisode: isEpisodePlayback)
    }

    private func canResolveNatively(_ stream: CoreStream) -> Bool {
        !isEpisodePlayback || stream.url != nil || episodeHint != nil
    }

    private func hasSourceMenu(_ stream: CoreStream) -> Bool {
        playableURL(for: stream) != nil || (canResolveNatively(stream) && (stream.isTorrent || stream.isUsenet))
    }

    private func liveChoiceIsCurrent(_ stream: CoreStream, origin: SourceOrigin?) -> Bool {
        if let meta, !LiveStationPrivacy.permitsDetail(type: meta.type, id: meta.libraryId, page: liveChannelPage) {
            return false
        }
        return liveChannelPage?.admitsPlayback(type: meta?.type, id: meta?.libraryId,
            origin: admittedSourceOrigin(for: stream, clicked: origin)?.engineBase,
            selected: core.metaDetails?.selected?.liveProvider) != false
    }

    private func admittedSourceOrigin(for stream: CoreStream, clicked: SourceOrigin?,
                                      in groups: [CoreStreamSourceGroup]? = nil) -> SourceOrigin? {
        SourceOrigin.current(for: stream, clicked: clicked, groups: groups ?? sourceList.groups)
    }

    private var targetCoreGroups: [CoreStreamSourceGroup] {
        episodeStreamId.map { core.streamGroups(forStreamId: $0) } ?? core.streamGroups()
    }

    /// Movies retain the historical engine lookup. Every explicit episode target uses the synchronous
    /// attribution overload and opens its writer gate only after that overload confirms dispatch.
    @discardableResult
    private func bindEngine(to stream: CoreStream, resolvedURL: URL? = nil,
                            in groups: [CoreStreamSourceGroup]? = nil, sourceOrigin: SourceOrigin? = nil) -> String? {
        guard let origin = admittedSourceOrigin(for: stream, clicked: sourceOrigin, in: groups) else { return nil }
        guard let videoID = episodeStreamId else {
            core.loadEnginePlayer(for: stream, sourceGroupID: origin.id)
            return nil
        }
        guard let base = origin.engineBase ?? (core.usesNativeProfileState ? "vortx://player" : nil) else { return nil }
        let succeeded = core.loadEnginePlayer(
            for: stream, videoId: videoID, libraryId: meta?.libraryId, base: base, resolvedURL: resolvedURL
        )
        return EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: videoID, bindingSucceeded: succeeded
        )
    }

    /// Reconstruct the exact stored source for a refreshed Continue Watching link. Episode torrents only
    /// match on the full hash and file-index pair. If that source row is no longer resident, the refreshed
    /// direct URL is authoritative and must not inherit provenance from the current ranked candidate.
    private func exactResumeSource(entry: LastStreamStore.Entry, url: URL,
                                   in groups: [CoreStreamSourceGroup]) -> CoreStream? {
        let streams = groups.flatMap(\.streams)
        if let hash = entry.infoHash, !hash.isEmpty {
            let matchingHash = streams.filter {
                $0.infoHash?.caseInsensitiveCompare(hash) == .orderedSame
            }
            if let fileIdx = entry.fileIdx,
               let exact = matchingHash.first(where: { $0.fileIdx == fileIdx }) {
                return exact
            }
            if entry.fileIdx == nil, !isEpisodePlayback, let legacyMovie = matchingHash.first {
                return legacyMovie
            }
        }
        if let direct = streams.first(where: {
            $0.url == entry.url || $0.url == url.absoluteString
        }) {
            return direct
        }
        let json: [String: Any] = ["url": url.absoluteString, "name": entry.title]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(CoreStream.self, from: data)
    }

    /// One resolver-built publication target for every auxiliary owner on this page. A role mismatch or a
    /// partial episode tuple is carried as a typed failure, so no caller can silently widen it to a title key.
    private var auxiliaryTarget: SourceIndexIdentity.TargetResolution {
        SourceIndexIdentity.publicationTarget(
            identityRoles, season: meta?.season, episode: meta?.episode
        )
    }

    // A rejected server target must not hide an episode change from the other contributors.
    private struct SourceRefreshKey: Equatable {
        let publication: SourceIndexIdentity.TargetResolution
        let server: SourceIndexIdentity.MediaServerTarget?
    }

    private var mediaServerTarget: SourceIndexIdentity.MediaServerTarget? {
        guard !isLive else { return nil }
        if let episodeStreamId {
            return SourceIndexIdentity.mediaServerTarget(
                preferring: auxiliaryTarget, metaID: meta?.libraryId ?? titleIdentity.titleID,
                videoID: episodeStreamId, season: meta?.season, episode: meta?.episode
            )
        }
        return SourceIndexIdentity.mediaServerTarget(
            preferring: auxiliaryTarget,
            metaID: meta?.libraryId ?? titleIdentity.titleID,
            videoID: meta?.videoId
        )
    }

    /// Community source index (tvOS): SERVE refresh + HOARD contribution for this title/episode. Fully gated
    /// + fail-soft inside `SourceIndexClient` (consent / fleet flag / Singularity toggle / login). De-duped
    /// per content id; safe to call as sources stream in.
    ///
    /// SIGN-IN IDENTITY: the SERVE read is gated on the VORTX-SYNC account, not the Stremio account. The moat
    /// token that un-gates `sources.vortx.tv` is minted from the VortX session bearer (`VortXSyncManager`), so
    /// a Stremio-only sign-in mints no token and the worker returns an empty `login_required` list. Gate on the
    /// same identity that mints the token so a signed-in VortX user actually sees pooled sources.
    private func refreshSourceIndex(torboxMerged: [CoreStreamSourceGroup]? = nil,
                                    providerByHash: [String: String] = [:]) {
        guard sourceRefreshPlaybackGate.permitsRefresh(
            playerActive: core.playerActive
        ) else { return }
        AuxiliarySourcePipeline.refresh(
            target: auxiliaryTarget, torBox: torboxSearch, sourceIndex: sourceIndex,
            isSignedIn: VortXSyncManager.shared.isSignedIn
        )
        guard let target = SourceIndexIdentity.validatedTarget(auxiliaryTarget) else { return }
        // Pool-EXCLUDED hoard set: the caller's torbox-base when it already merged one (avoids a second walk),
        // else self-merge. NEVER the Singularity-pool-inclusive set: hoarding the pool's own results back into
        // itself would be wrong. `providerByHash` tags each cached torrent with the provider the user's OWN
        // cache-check confirmed.
        let groups = torboxMerged ?? AuxiliarySourcePipeline.torBoxMerged(
            into: targetCoreGroups, target: auxiliaryTarget, torBox: torboxSearch
        )
        guard !groups.isEmpty else { return }
        requestSourceContribution(
            target: target, groups: groups, providerByHash: providerByHash
        )
    }

    /// One contribution owner for the detail page. A source-load storm marks the owner dirty instead of
    /// launching another full descriptor extraction. When the owner finishes, one newest-snapshot refresh
    /// catches any rows that arrived meanwhile. Covered detail pages do no contribution work during playback.
    private func requestSourceContribution(
        target: SourceIndexIdentity.PublicationTarget,
        groups: [CoreStreamSourceGroup],
        providerByHash: [String: String]
    ) {
        guard !core.playerActive else { return }
        guard case .launch(let claim) = sourceContributionPolicy.request() else { return }
        VXProbe.log(
            "perf",
            "source contribution start target=\(VXProbeRedaction.identityToken(target.contentID)) claim=\(claim.generation) groups=\(groups.count)"
        )
        sourceContributionTask = Task.detached(priority: .utility) {
            guard await SourceIndexClient.contributionAllowedNow() else {
                await MainActor.run {
                    finishSourceContribution(
                        claim: claim,
                        target: nil,
                        acceptedByProcess: false,
                        reason: "rate-limited"
                    )
                }
                return
            }
            let descriptors = SourceIndexClient.descriptors(
                from: groups, providerByHash: providerByHash
            )
            guard !Task.isCancelled else { return }
            guard !descriptors.isEmpty else {
                await MainActor.run {
                    finishSourceContribution(
                        claim: claim,
                        target: nil,
                        acceptedByProcess: false,
                        reason: "no-descriptors"
                    )
                }
                return
            }
            let fingerprint = SourceIndexClient.descriptorFingerprint(descriptors)
            guard !Task.isCancelled else { return }
            guard !fingerprint.isEmpty else {
                await MainActor.run {
                    finishSourceContribution(
                        claim: claim,
                        target: nil,
                        acceptedByProcess: false,
                        reason: "empty-fingerprint"
                    )
                }
                return
            }
            let contributionTarget = SourceContributionWorkPolicy.Target(
                contentID: target.contentID, descriptorFingerprint: fingerprint
            )
            let shouldSubmit = await MainActor.run {
                !CoreBridge.shared.playerActive
                    && sourceContributionPolicy.shouldSubmit(contributionTarget, for: claim)
            }
            guard shouldSubmit else {
                await MainActor.run {
                    finishSourceContribution(
                        claim: claim,
                        target: contributionTarget,
                        acceptedByProcess: false,
                        reason: "player-active-or-dup"
                    )
                }
                return
            }
            let outcome = await SourceIndexClient.contribute(
                contentID: target.contentID,
                descriptors: descriptors
            )
            guard !Task.isCancelled else { return }
            let accepted = outcome == .acceptedByProcess
            await MainActor.run {
                finishSourceContribution(
                    claim: claim,
                    target: contributionTarget,
                    acceptedByProcess: accepted,
                    reason: accepted ? "accepted" : "worker-deferred"
                )
            }
        }
    }

    private func finishSourceContribution(
        claim: SourceContributionWorkPolicy.Claim,
        target: SourceContributionWorkPolicy.Target?,
        acceptedByProcess: Bool,
        reason: String
    ) {
        let completion = sourceContributionPolicy.complete(
            claim,
            target: target,
            acceptedByProcess: acceptedByProcess
        )
        guard case .current(let needsNewestSnapshot) = completion else {
            return
        }
        sourceContributionTask = nil
        // `accepted=false` has FIVE distinct producers (rate-limited / no-descriptors / empty-fingerprint /
        // player-active-or-dup / worker-deferred); `reason` names which one so the log is diagnosable instead
        // of a bare boolean.
        VXProbe.log(
            "perf",
            "source contribution end claim=\(claim.generation) accepted=\(acceptedByProcess ? "true" : "false") reason=\(reason) deferred=\(needsNewestSnapshot ? "true" : "false")"
        )
        if needsNewestSnapshot, !core.playerActive {
            scheduleSourceRefresh()
        }
    }

    /// Back, the player taking over, or any other way off the page: stop this page's TorBox waits. TorBox keeps
    /// each job, and selecting the source again picks it up.
    private func leaveTorBoxWaits() {
        torBoxWaits.leave()
    }

    private func cancelSourceContribution(reason: String) {
        let wasActive = sourceContributionTask != nil
        sourceContributionTask?.cancel()
        sourceContributionTask = nil
        sourceContributionPolicy.cancel()
        if wasActive {
            VXProbe.log("perf", "source contribution cancel reason=\(reason)")
        }
    }

    /// Trailing-debounced driver for the add-on load storm: the raw `.onChange` fired per add-on completion,
    /// each doing full O(N) merge walks on main. Coalesce to one pass ~400 ms after the burst settles, and
    /// compute the torbox-base ONCE so the debrid (pool-inclusive) and hoard (pool-excluded) sets share it.
    private func scheduleSourceRefresh() {
        guard sourceRefreshPlaybackGate.permitsRefresh(
            playerActive: core.playerActive
        ) else {
            sourceRefreshDebounce?.cancel()
            sourceRefreshDebounce = nil
            return
        }
        sourceRefreshDebounce?.cancel()
        sourceRefreshDebounce = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.sourceRefreshDebounceMs))
            guard !Task.isCancelled else { return }
            guard sourceRefreshPlaybackGate.permitsRefresh(
                playerActive: core.playerActive
            ) else {
                sourceRefreshDebounce = nil
                return
            }
            let torboxBase = AuxiliarySourcePipeline.torBoxMerged(
                into: targetCoreGroups, target: auxiliaryTarget, torBox: torboxSearch
            )   // pool-EXCLUDED (hoard set)
            // Pool-INCLUDED: cache awareness needs raw torrents and TorBox-search NZBs that the Direct-links-only
            // filter would drop, plus Singularity's torrent-only pool sources. Torrents resolve through debrid;
            // TorBox-search NZBs resolve through TorBox. This remains orthogonal to the display filter.
            debridCache.refresh(from: AuxiliarySourcePipeline.sourceIndexMerged(
                into: torboxBase, target: auxiliaryTarget, sourceIndex: sourceIndex
            ))
            refreshSourceIndex(torboxMerged: torboxBase,
                               providerByHash: debridCache.cachedProviderByHash) // reuse the base; tag cached facts
            sourceRefreshDebounce = nil
        }
    }

    /// Play a stream by handing a request to the root, which swaps the whole shell out for the player
    /// (the only reliable tvOS focus isolation, see RootView). Wires the engine + prepares torrents first.
    ///
    /// CACHED DEBRID: for a RAW TORRENT the user's debrid account can serve, play the debrid DIRECT link
    /// instead of starting the local torrent engine. The resolve is bounded and FAIL-SOFT: any
    /// failure/timeout (and the entire no-key path, with zero await) falls through to today's embedded path,
    /// byte-identical. A debrid URL is a remote direct link, so it is presented with `torrent: false` and
    /// skips `prepareTorrent` (no `/create`); the player keys torrent behaviour off the URL shape, so it
    /// treats this as a direct stream automatically (no warm-up, no `closeTorrent`).
    private func play(
        _ stream: CoreStream,
        enginePreference: PlayerEngineRouter.Override? = nil,
        sourceOrigin: SourceOrigin? = nil
    ) {
        guard liveChoiceIsCurrent(stream, origin: sourceOrigin),
              sourceOrigin == nil || SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups) != nil else { return }
        if stream.isUsenet {
            guard !usenetResolutionInFlight, !torBoxWaits.isWaiting(for: stream) else { return }
        }
        retirePendingPlayback()
        sourceHandoff.retire()
        WatchPartyLobby.shared.sources.manualPick(videoID: meta?.videoId)
        // #95: a tapped TRAILER row (a Streailer/YouTube `ytId` source) is NOT a content stream. Route it to
        // the trailer path (isTrailer:true, meta:nil) so a dead trailer hits TVPlayerView's isTrailer guard
        // ("Trailer unavailable") and STOPS, instead of failing over to the title's content streams and
        // playing the actual movie. Every normal content stream still goes through `playResolving` unchanged.
        if stream.isYouTubeTrailer {
            sourceRowTask = Task { @MainActor in await playTrailerStream(stream) }
            return
        }
        // TorBox waits belong to individual releases. A newer tap withdraws permission
        // to open the player, but leaves those waits to finish on their own rows.
        let waitIsCurrent: SourcePlayerChoicePolicy.Handoff.Check?
        if stream.isUsenet {
            guard let current = sourceHandoff.activate({ presenter.request == nil }) else { return }
            waitIsCurrent = current
            usenetResolutionInFlight = true
        } else {
            waitIsCurrent = nil
        }
        let proposedStart = proposedInitialStart(fromStart: false)
        let task = Task { @MainActor in
            defer { if stream.isUsenet { usenetResolutionInFlight = false } }
            guard !Task.isCancelled, waitIsCurrent?() != false else { return }
            await playResolving(
                stream,
                explicit: true,
                startProposal: proposedStart,
                enginePreference: enginePreference,
                sourceOrigin: sourceOrigin,
                waitIsCurrent: waitIsCurrent
            )
        }
        if !stream.isUsenet { sourceRowTask = task }
    }

    /// #95: play a source-list TRAILER row (an `isYouTubeTrailer` `ytId` stream) the SAME reliable way the
    /// built-in `trailerChip` does: resolve the YouTube id device-direct first (InnerTube on the user's own
    /// IP, adaptive 1080p+ with an audio sidecar), and only on a miss fall back to the worker `/yt/{id}` URL
    /// WITH a `?lang=` hint so the worker returns the user's dub. Tagged `isTrailer: true` (dead link shows
    /// "Trailer unavailable", never hops to content) with NO meta (no Continue-Watching, no auto-next).
    @MainActor private func playTrailerStream(_ stream: CoreStream) async {
        let stationRevision = LiveStationPrivacy.shared.revision
        let targetVideoID = episodeStreamId
        let targetGeneration = episodeTargetGeneration
        func isCurrent() -> Bool {
            stationRevision == LiveStationPrivacy.shared.revision && presenter.request == nil
                && targetIsCurrent(videoID: targetVideoID, generation: targetGeneration)
        }
        guard isCurrent() else { return }
        let name = title.isEmpty ? "Trailer" : "\(title) Trailer"
        if let yt = stream.youTubeTrailerID,
           let resolved = await YouTubeDirectResolver.resolve(videoID: yt, maxHeight: 1080) {
            guard isCurrent() else { return }
            NSLog("[yt-direct] tvOS trailer row: %@ h=%d", resolved.isMuxed ? "direct-muxed" : "direct-pair", resolved.height)
            // The viewer picked this very clip, so nothing else stands in for it.
            let opening = await TrailerOpening.choose(resolved.videoURL, youTubeID: yt) { isCurrent() }
            guard opening.plays, isCurrent() else { return }
            let stopsEarly = opening == .firstMinute
            presenter.request = PlaybackRequest(url: resolved.videoURL, title: name,
                                                isTrailer: true, trailerYouTubeID: stopsEarly ? nil : yt,
                                                trailerStopsEarly: stopsEarly, audioSidecarURL: resolved.audioURL)
            return
        }
        // Device-direct missed: the worker URL WITH the language hint (the plain `playableURL` appends none).
        guard let url = stream.youTubeTrailerWorkerURL(languageCode: TMDBClient.trailerLanguageBaseCode)
                ?? stream.playableURL, isCurrent() else { return }
        NSLog("[yt-direct] tvOS trailer row: fallback-worker")
        // #95: the id rides along so a dead /yt route is rescued by the YouTube app before the note.
        presenter.request = PlaybackRequest(url: url, title: name, isTrailer: true,
                                            trailerYouTubeID: stream.youTubeTrailerID)
    }

    private func trackerChoiceIsCurrent(_ choice: AcceptedTrackerResume?) -> Bool {
        guard !Task.isCancelled, presenter.request == nil else { return false }
        return choice?.isCurrent(for: meta) ?? true
    }

    /// A separate handoff owns its own eligibility check and generation.
    private func retirePendingPlayback() {
        retirePageTrailer()
        downloadLaunchID = nil
        didAutoPick = true
        randomPlayIntent?.revoke() // A manual source/trailer selection wins over pending auto Play.
        trackerPlaybackTask?.cancel()
        sourceRowTask?.cancel()
    }

    /// A review or manual choice owns focus even if an automatic resolver is already in flight.
    private func cancelForReview(videoID: String?) {
        didAutoPick = true
        sourceHandoff.retire()
        downloadLaunchID = nil
        randomPlayIntent?.revoke()
        trackerPlaybackTask?.cancel()
        sourceRowTask?.cancel()
        watchPreparation.cancel()
        WatchPartyLobby.shared.sources.manualPick(videoID: videoID)
    }

    private func presentCinemaIntro(_ stream: CoreStream, early: SourceListModel.EarlyWatch?) -> Bool {
        guard let cinemaIntro, let meta, !watchPreparation.isActive, presenter.request == nil,
              privateOffer == nil, CinemaIntroSession.optedIn else { return false }
        let entry = CinemaIntro.Entry(titleID: meta.libraryId,
            offset: core.engineResumeSeconds(for: meta) ?? profiles.resumeOffset(for: meta),
            resume: initialStartAtSeconds != nil || initialContinueWatchingIntent != nil ||
                initialTraktSessionID != nil || initialTraktNextEpisodeOffer != nil,
            episode: episodeStreamId != nil || meta.type != "movie" || isLive || liveChannelPage != nil,
            automatic: autoPlayOnAppear || randomPlayIntent != nil,
            linked: initialResumeFromLink, party: watchPartyPage != nil, queued: playbackQueueToken != nil,
            playerOverride: launchEnginePreference != nil, otherPlayback: downloadLaunchID != nil || usenetResolutionInFlight)
        let generation = presenter.requestGeneration
        guard let session = CinemaIntroSession(entry: entry, source: stream, early: early, list: sourceList,
            pin: sourcePin, rating: introRating, routeIsCurrent: {
                presenter.request == nil && presenter.requestGeneration == generation && privateOffer == nil &&
                    (core.engineResumeSeconds(for: meta) ?? profiles.resumeOffset(for: meta)) == 0 && launchEnginePreference == nil
            }, restoreFocus: { watchFocused = true }, launch: { session in
                playBest(session.source, in: sourceList.groups, earlyWatch: session.early, intro: session)
            }) else { return false }
        sourceHandoff.retire()
        trackerPlaybackTask?.cancel()
        sourceRowTask?.cancel()
        retirePageTrailer()
        cinemaIntro.wrappedValue = session
        return true
    }

    /// Watch resolves the exact ranked source once. The ordinary path remains available
    /// only when the provider has not been asked to resolve the row.
    /// `resumeSuggestion` is "Play from start" generalized past 0:00: begin at an explicit second, still WITHOUT
    /// re-picking the source and still WITHOUT touching the stored resume point. It carries the Trakt
    /// "Resume from <time>" chip's offer down to the player and is the ONLY way that feature reaches
    /// playback. Revalidation uses only cached state. Mirrors iOS `playMovie(fromStart:resumeSuggestion:)`.
    private func playBest(
        _ best: CoreStream,
        in groups: [CoreStreamSourceGroup],
        explicitSourceChoice: Bool = true,
        fromStart: Bool = false,
        resumeSuggestion: AcceptedTrackerResume? = nil,
        earlyWatch: SourceListModel.EarlyWatch? = nil,
        intro: CinemaIntroSession? = nil
    ) {
        guard !watchPreparation.isActive else { return }
        downloadLaunchID = nil
        WatchPartyLobby.shared.sources.manualPick(videoID: meta?.videoId)
        randomPlayIntent?.revoke() // Explicit Watch Now/quality/resume supersedes a pending request.
        guard trackerChoiceIsCurrent(resumeSuggestion) else { return }
        retirePageTrailer()
        // Manual Watch owns this tap even if the final rank changes during admission.
        if explicitSourceChoice { didAutoPick = true }
        sourceHandoff.retire()
        trackerPlaybackTask?.cancel()
        sourceRowTask?.cancel()
        let target = episodeStreamId, generation = episodeTargetGeneration
        let stillCurrent = earlyWatch == nil ? nil : sourceHandoff.activate {
            presenter.request == nil && targetIsCurrent(videoID: target, generation: generation)
        }
        let proposedStart = proposedInitialStart(
            fromStart: fromStart,
            resumeSuggestion: resumeSuggestion
        )
        let attempt = explicitSourceChoice ? watchPreparation.begin() : nil
        if let attempt, best.isUsenet { watchPreparation.report(.usenet, for: attempt) }
        let task = Task {
            defer {
                if let attempt, watchPreparation.owner == attempt {
                    watchPreparation.finish(attempt)
                    trackerPlaybackTask = nil
                }
            }
            guard !Task.isCancelled, presenter.request == nil,
                  targetIsCurrent(videoID: target, generation: generation) else { return }
            if let intro {
                guard intro.current else { return }
                guard intro.sourceIsCurrent(pin: sourcePin) else {
                    sourcePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                    return
                }
            }
            let earlyOrigin: SourceOrigin?
            if let earlyWatch {
                guard let stillCurrent, stillCurrent() else { return }
                await sourceList.awaitEarlyWatchRank(earlyWatch, pin: sourcePin)
                guard !Task.isCancelled, stillCurrent() else { return }
                guard canWatchEarly,
                      let origin = sourceList.admittedEarlyWatchOrigin(best, offer: earlyWatch, pin: sourcePin) else {
                    sourcePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
                    return
                }
                earlyOrigin = origin
            } else { earlyOrigin = nil }
            await playBestResolving(
                best,
                in: earlyOrigin == nil ? groups : sourceList.groups,
                fromStart: fromStart,
                explicitSourceChoice: explicitSourceChoice,
                startProposal: proposedStart, trackerResume: resumeSuggestion,
                earlyOrigin: earlyOrigin
            )
        }
        // An automatic pick can still be awaiting its first playable source when the viewer
        // opens the shortlist or reviews. Those interactions must be able to cancel it too.
        trackerPlaybackTask = task
    }

    private func proposedInitialStart(
        fromStart: Bool,
        resumeSuggestion: AcceptedTrackerResume? = nil
    ) -> AccountBoundResumeProposal<TraktSessionID> {
        if initialTraktNextEpisodeOffer != nil {
            return AccountBoundResumeProposal(seconds: nil, expectedSessionID: nil, consumesInitial: false)
        }
        if fromStart {
            return AccountBoundResumeProposal(
                seconds: nil,
                expectedSessionID: nil,
                consumesInitial: true
            )
        }
        if let resumeSuggestion {
            return resumeSuggestion.proposal
        }
        guard !initialStartGate.isConsumed,
              initialTraktSessionID == nil || TraktAuth.storedSessionID == initialTraktSessionID,
              let initialStartAtSeconds,
              initialStartAtSeconds.isFinite,
              initialStartAtSeconds > 0 else {
            return AccountBoundResumeProposal(
                seconds: nil,
                expectedSessionID: nil,
                consumesInitial: false
            )
        }
        return AccountBoundResumeProposal(
            seconds: initialStartAtSeconds,
            expectedSessionID: initialTraktSessionID,
            consumesInitial: true,
            requiresUnconsumedInitial: true
        )
    }

    @MainActor private func playBestResolving(
        _ best: CoreStream,
        in groups: [CoreStreamSourceGroup],
        fromStart: Bool = false,
        explicitSourceChoice: Bool = false,
        startProposal: AccountBoundResumeProposal<TraktSessionID>,
        trackerResume: AcceptedTrackerResume? = nil,
        randomAttempt: RandomPlayAttempt? = nil,
        earlyOrigin: SourceOrigin? = nil
    ) async {
        guard trackerChoiceIsCurrent(trackerResume) else { return }
        let stationRevision = LiveStationPrivacy.shared.revision
        let targetVideoID = episodeStreamId
        let targetGeneration = episodeTargetGeneration
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) else { return }
        guard mediaServers.admits(best, for: mediaServerTarget) else {
            sourcePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard let automatic = ServerEditionPlayback.shared.automatic(best, candidates: groups.flatMap(\.streams),
            meta: meta, explicit: false, needsChoice: mediaServers.needsVersionChoice(best)),
            mediaServers.admits(automatic.stream, for: mediaServerTarget) else {
            sourcePlaybackMessage = String(localized: "Choose a server version from Sources.")
            return
        }
        guard earlyOrigin == nil || automatic.stream == best else {
            sourcePlaybackMessage = String(localized: "Sources changed. Press Watch again.")
            return
        }
        let best = automatic.stream
        let movieAttempt = movieFiles.begin(best, movie: !isEpisodePlayback && meta?.type == "movie",
            providerBase: admittedSourceOrigin(for: best, clicked: nil)?.engineBase)
        // A failed refresh cannot authorise a fresh submission.
        let playbackOwner = UsenetLocalResolver.captureNativeOwner()
        let providers = debridCache.providerSnapshot
        if best.mediaServerPlaybackURL == nil, initialTraktNextEpisodeOffer == nil, let m = meta,
           let entry = LastStreamStore.entry(for: m.libraryId, profileID: ProfileStore.shared.activeID),
           URL(string: entry.url)?.isFileURL != true,
           entry.debridService != nil, let hash = entry.infoHash, !hash.isEmpty,
           // Movie: always this title. Series: only when the stored episode is the one being played.
           (!isEpisodePlayback || entry.videoId == (episodeStreamId ?? m.videoId)),
           !(PlaybackSettings.torrentsDisabled && entry.torrent == true) {
            guard earlyOrigin == nil else { return }
            let resumeResult: (url: URL, refreshed: Bool, torrentId: Int?, fileId: Int?)
            if isEpisodePlayback, entry.fileIdx == nil, episodeHint == nil {
                resumeResult = (URL(string: entry.url) ?? URL(fileURLWithPath: "/"), false, nil, nil)
            } else {
                resumeResult = await CWResume.resolvedURL(for: entry)
                guard !Task.isCancelled, await playbackOwner.isCurrent(), trackerChoiceIsCurrent(trackerResume), targetIsCurrent(
                    videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
                ) else { return }
            }
            let (url, refreshed, verifiedTorrentId, verifiedFileId) = resumeResult
            if refreshed, !url.isFileURL, let service = entry.debridService.flatMap(DebridService.init(rawValue:)) {
                // A fresh link for the SAME source: play it as an EXPLICIT pick (no silent hop) so the resume
                // honors the user's chosen source, exactly as a manual source-row tap would. Carry the debrid
                // provenance so the play-record re-stores it and the NEXT resume can reresolve again.
                let ref = DebridPlaybackRef(url: url, service: service,
                                            infoHash: hash, torrentId: verifiedTorrentId,
                                            fileId: verifiedFileId, fileIdx: entry.fileIdx, installedServiceID: entry.installedServiceID)
                guard let resumeSource = exactResumeSource(entry: entry, url: url, in: groups) else {
                    return
                }
                guard targetIsCurrent(
                    videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
                ) else { return }
                guard stationRevision == LiveStationPrivacy.shared.revision else { return }
                guard trackerChoiceIsCurrent(trackerResume) else { return }
                let launchOrigin = admittedSourceOrigin(for: resumeSource, clicked: nil, in: groups)
                let engineVideoID = bindEngine(to: resumeSource, resolvedURL: url, in: groups)
                guard targetIsCurrent(
                    videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
                ) else { return }
                guard stationRevision == LiveStationPrivacy.shared.revision else { return }
                guard trackerChoiceIsCurrent(trackerResume) else { return }
                guard let admittedStart = initialStartGate.admit(
                    startProposal,
                    currentSessionID: TraktAuth.storedSessionID
                ) else { return }
                guard consumeRandomPlay(randomAttempt, ref: ref) else { return }
                presenter.request = PlaybackRequest(url: url, title: title, meta: meta, episodes: episodes,
                                                    seriesInventoryAuthority: seriesInventoryAuthority,
                                                    sourceHint: entry.qualityText, torrent: false,
                                                    bingeGroup: entry.bingeGroup, headers: entry.headers,
                                                    initialEnginePreference: launchEnginePreference,
                                                    debridRef: ref, sourceStream: resumeSource,
                                                    sourceAddon: launchOrigin?.addon,
                                                    sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                                    debridProviders: providers,
                                                    enginePlayerVideoId: engineVideoID,
                                                    wasExplicitPick: true, wasResume: true, startFromZero: fromStart,
                                                    startAtSeconds: admittedStart.seconds, trackerResume: trackerResume,
                                                    playbackQueueToken: playbackQueueToken,
                                                    seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPlayIntent?.ticketID, meta: meta))
                return
            }
            sourcePlaybackMessage = "The saved link could not be refreshed. Choose a source to play."
            return
        }
        // Candidate order = the already-ranked list order (continuity/binge/pin preserved), best first.
        let candidates = groups.flatMap(\.streams)
        let selection: DebridCoordinator.WatchResolution
        if best.mediaServerPlaybackURL == nil, !isEpisodePlayback || episodeHint != nil {
            selection = await DebridCoordinator.shared.resolveFirstPlayable(
                candidates: candidates, episode: episodeHint, cachedHashes: providers.hashes,
                cachedUsenetURLs: debridCache.cachedUsenetURLs, labeledBest: best,
                confirmedService: debridCache.confirmedService(for: best), permitsProviderCreate: explicitSourceChoice)
        } else {
            selection = .unattempted
        }
        if let win = selection.winner {
            var randomHandedOff = false
            defer { if !randomHandedOff { win.ref.nativeUsenetLease?.close() } }
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
            ) else { return }
            // The provider returned a remote direct link: present it exactly as the single-resolve
            // debrid branch does (engine wired for state, torrent:false, no /create, no closeTorrent).
            guard stationRevision == LiveStationPrivacy.shared.revision else { return }
            guard trackerChoiceIsCurrent(trackerResume) else { return }
            let launchOrigin = admittedSourceOrigin(for: win.stream, clicked: nil, in: groups)
            let engineVideoID = bindEngine(to: win.stream, resolvedURL: win.ref.url, in: groups)
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
            ) else { return }
            guard stationRevision == LiveStationPrivacy.shared.revision else { return }
            guard trackerChoiceIsCurrent(trackerResume) else { return }
            guard let admittedStart = initialStartGate.admit(
                startProposal,
                currentSessionID: TraktAuth.storedSessionID
            ) else { return }
            guard consumeRandomPlay(randomAttempt, ref: win.ref) else { return }
            randomHandedOff = true
            presenter.request = PlaybackRequest(url: win.ref.url, title: title, meta: meta, episodes: episodes,
                                                seriesInventoryAuthority: seriesInventoryAuthority,
                                                sourceHint: StreamRanking.signature(win.stream), torrent: false,
                                                bingeGroup: win.stream.behaviorHints?.bingeGroup,
                                                headers: win.stream.requestHeaders,
                                                initialEnginePreference: launchEnginePreference,
                                                debridRef: win.ref,
                                                sourceStream: win.stream,
                                                sourceAddon: launchOrigin?.addon,
                                                sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                                debridProviders: providers,
                                                enginePlayerVideoId: engineVideoID, startFromZero: fromStart,
                                                startAtSeconds: admittedStart.seconds, trackerResume: trackerResume,
                                                playbackQueueToken: playbackQueueToken,
                                                seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPlayIntent?.ticketID, meta: meta))
            return
        }
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) else { return }
        guard !Task.isCancelled, await playbackOwner.isCurrent(), stationRevision == LiveStationPrivacy.shared.revision,
              trackerChoiceIsCurrent(trackerResume) else { return }
        guard selection.permitsFallback else {
            sourcePlaybackMessage = "This source could not be resolved. Try another source or check your debrid account."
            return
        }
        await playResolving(
            best,
            explicit: false,
            explicitSourceChoice: explicitSourceChoice,
            fromStart: fromStart,
            startProposal: startProposal, trackerResume: trackerResume,
            sourceOrigin: earlyOrigin, randomAttempt: randomAttempt,
            automaticChoice: automatic, capturedMovie: movieAttempt,
            earlyOwner: earlyOrigin == nil ? nil : playbackOwner
        )
    }

    /// `explicit`: true when the user tapped this exact source row / quality (honor it in the player, no
    /// silent hop on a start-timeout); false when it is the auto Watch-Now single-resolve fallback.
    @MainActor private func playResolving(
        _ stream: CoreStream,
        explicit: Bool,
        explicitSourceChoice: Bool = false,
        fromStart: Bool = false,
        startProposal: AccountBoundResumeProposal<TraktSessionID>,
        trackerResume: AcceptedTrackerResume? = nil,
        enginePreference: PlayerEngineRouter.Override? = nil,
        sourceOrigin: SourceOrigin? = nil,
        randomAttempt: RandomPlayAttempt? = nil,
        partyLaunch: WatchPartySourceLaunch? = nil,
        automaticChoice: ServerEditionPlayback.Automatic? = nil,
        capturedMovie: MovieFileChooser.Attempt? = nil,
        earlyOwner: UsenetLocalResolver.NativeOwner? = nil,
        waitIsCurrent: SourcePlayerChoicePolicy.Handoff.Check? = nil
    ) async {
        let stationRevision = LiveStationPrivacy.shared.revision
        var partyLaunchIsCurrent: Bool {
            guard stationRevision == LiveStationPrivacy.shared.revision else { return false }
            guard let partyLaunch else { return true }
            return presenter.request == nil && partyLaunch.isCurrent
        }
        guard liveChoiceIsCurrent(stream, origin: sourceOrigin),
              partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
        let targetVideoID = episodeStreamId
        let targetGeneration = episodeTargetGeneration
        let targetHint = episodeHint
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt),
              sourceOrigin == nil || admittedSourceOrigin(for: stream, clicked: sourceOrigin) != nil else { return }
        guard mediaServers.admits(stream, for: mediaServerTarget) else {
            sourcePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        let movieOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)
        let movieAttempt = automaticChoice == nil
            ? movieFiles.begin(stream, movie: !isEpisodePlayback && meta?.type == "movie", providerBase: movieOrigin?.engineBase)
            : capturedMovie
        // Most manual picks retain the instant cache gate and their embedded fallback. A raw torrent
        // without a usable fallback needs an explicit own-provider attempt; episodes also require a semantic target.
        let resolverOnly = EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(
            isEpisode: isEpisodePlayback, isRawTorrent: stream.isTorrent,
            hasPlayableURL: (!isEpisodePlayback && stream.hasMoviePeerRoute)
                || EpisodePlaybackIdentity.usableTorrentFallbackURL(playableURL(for: stream)) != nil,
            hasOwnResolver: DebridKeys.shared.hasAnyKey, hasSemanticEpisode: targetHint != nil)
        let permitsUncachedResolution = EpisodePlaybackIdentity.mayResolveUncachedTorrentPick(
            isExplicitChoice: explicit || explicitSourceChoice, resolverOnlyEligible: resolverOnly)
        let providers = debridCache.providerSnapshot
        let evidence = providers.evidence(for: stream)
        let ref: DebridPlaybackRef?
        // The viewer's own tap on an NZB row waits for TorBox with progress on the row; nothing else does.
        var torBoxWait: TorBoxUsenetWaitTicket?
        // Held until the play has started or given up, so a Ready offer is said only when it outlives the play.
        defer { torBoxWaits.finished(torBoxWait) }
        if partyLaunch?.automatic == true {
            guard WatchPartyCatalog.directMedia(stream, episode: isEpisodePlayback) != nil else { return }
            ref = nil
        } else if explicit, stream.isUsenet {
            let started = ProcessInfo.processInfo.systemUptime
            DiagnosticsLog.log("usenet", "explicit play begin surface=tv \(UsenetPlaybackDiagnostics.routes(stream))")
            torBoxWait = torBoxWaits.begin(for: stream)
            // A wait shows on its own row and can take minutes, so it does not hold the page's other NZB rows.
            if torBoxWait != nil { usenetResolutionInFlight = false }
            let result = await DebridCoordinator.shared.resolveExplicitUsenetPlayback(
                for: stream, episode: targetHint, titleID: meta?.libraryId,
                torBoxCachedUsenetURLs: debridCache.cachedUsenetURLs, wait: torBoxWait?.wait)
            DiagnosticsLog.log("usenet", "explicit play surface=tv \(UsenetPlaybackDiagnostics.outcome(result, stream: stream, startedAt: started))")
            guard waitIsCurrent?() != false, partyLaunchIsCurrent,
                  targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) else {
                if case .ready(let resolved) = result { resolved.nativeUsenetLease?.close() }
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
                    sourcePlaybackMessage = message
                }
                return
            }
        } else if stream.mediaServerPlaybackURL == nil, canResolveNatively(stream) {
            ref = await DebridCoordinator.shared.resolvedPlaybackRef(
                for: stream, episode: targetHint,
                confirmedCachedHashes: permitsUncachedResolution ? nil : providers.hashes,
                confirmedUsenetURLs: debridCache.cachedUsenetURLs, providerEvidence: evidence,
                permitsProviderCreate: explicit || explicitSourceChoice)
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
            ) else { ref?.nativeUsenetLease?.close(); return }
        } else {
            ref = nil
        }
        if let earlyOwner {
            guard await earlyOwner.isCurrent(), !Task.isCancelled, presenter.request == nil else {
                ref?.nativeUsenetLease?.close()
                return
            }
        }
        if let ref {
            guard sourceOrigin == nil || admittedSourceOrigin(for: stream, clicked: sourceOrigin) != nil else {
                ref.nativeUsenetLease?.close(); return
            }
            var randomHandedOff = false
            defer { if !randomHandedOff { ref.nativeUsenetLease?.close() } }
            guard torBoxWait == nil || presenter.request == nil else { return }
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
            ) else { return }
            guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
            let launchOrigin = admittedSourceOrigin(for: stream, clicked: sourceOrigin)
            let engineVideoID = bindEngine(to: stream, resolvedURL: ref.url, sourceOrigin: sourceOrigin)
            guard targetIsCurrent(
                videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt
            ) else { return }
            guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
            guard let admittedStart = initialStartGate.admit(
                startProposal,
                currentSessionID: TraktAuth.storedSessionID
            ) else { return }
            // Clear the row only once the play has been admitted.
            guard partyLaunchIsCurrent, liveChoiceIsCurrent(stream, origin: sourceOrigin) else { return }
            guard consumeRandomPlay(randomAttempt, ref: ref) else { return }
            randomHandedOff = true
            torBoxWait?.played()
            presenter.request = PlaybackRequest(url: ref.url, title: title, meta: meta, episodes: episodes,
                                                seriesInventoryAuthority: seriesInventoryAuthority,
                                                sourceHint: StreamRanking.signature(stream), torrent: false,
                                                bingeGroup: stream.behaviorHints?.bingeGroup,
                                                headers: stream.requestHeaders,
                                                initialEnginePreference: enginePreference ?? launchEnginePreference,
                                                debridRef: ref,
                                                sourceStream: stream,
                                                sourceAddon: launchOrigin?.addon,
                                                sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                            debridProviders: providers,
                                            enginePlayerVideoId: engineVideoID, wasExplicitPick: explicit,
                                            startFromZero: fromStart,
                                            startAtSeconds: admittedStart.seconds, trackerResume: trackerResume,
                                            playbackQueueToken: playbackQueueToken,
                                            seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPlayIntent?.ticketID, meta: meta))
            return
        }
        // A raw NZB URL is a descriptor for the resolver, never media bytes for the player.
        guard ref != nil || evidence == nil else {
            sourcePlaybackMessage = "This provider could not play the selected source. Choose another source."
            return
        }
        @MainActor func movieCurrent() -> Bool {
            guard let movieOrigin, presenter.request == nil, !isEpisodePlayback, meta?.type == "movie",
                  partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume),
                  targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt)
            else { return false }
            return admittedSourceOrigin(for: stream, clicked: movieOrigin) != nil
        }
        var playbackStream = stream
        if let movieAttempt {
            guard movieOrigin != nil else {
                if movieFiles.admits(movieAttempt) { movieFiles.message = String(localized: "Choose the movie from Sources to confirm its provider.") }
                return
            }
            guard movieAttempt.source == stream,
                  let chosen = await movieFiles.resolve(movieAttempt, current: movieCurrent) else { return }
            playbackStream = chosen
        }
        guard let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: nil,
            fallbackURL: permitsUncachedResolution
                ? EpisodePlaybackIdentity.usableTorrentFallbackURL(playableURL(for: playbackStream)) : playableURL(for: playbackStream)
        ) else {
            if (explicit || explicitSourceChoice), stream.isTorrent,
               targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) {
                sourcePlaybackMessage = "This source could not be resolved. Try another source or check your debrid account."
            }
            return
        }
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) else { return }
        guard sourceOrigin == nil || admittedSourceOrigin(for: stream, clicked: sourceOrigin) != nil else { return }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            sourcePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        var serverStart: Double?
        let editionIsCurrent = automaticChoice?.isCurrent ?? ServerEditionPlayback.shared.launchAdmission(stream, meta: meta)
        guard editionIsCurrent() else { return }
        if stream.mediaServerPlaybackURL != nil, !fromStart, trackerResume == nil,
           startProposal.seconds == nil || !ServerEditionPlayback.permitsInitialOffset(for: stream, explicitLink: initialResumeFromLink) {
            serverStart = await ServerEditionPlayback.shared.offset(stream, meta: meta)
            guard !Task.isCancelled, editionIsCurrent(), partyLaunchIsCurrent,
                  targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt),
                  mediaServers.admits(stream, for: mediaServerTarget, url: url),
                  sourceOrigin == nil || admittedSourceOrigin(for: stream, clicked: sourceOrigin) != nil else { return }
            guard serverStart != nil else {
                sourceFilter = sourceList.groups.first { group in
                    group.streams.contains { $0.mediaServerSelectionID == stream.mediaServerSelectionID }
                }?.id
                showAllSources = true
                sourcePlaybackMessage = ServerEditionPlayback.retryMessage
                return
            }
        }
        guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
        let launchOrigin = admittedSourceOrigin(for: stream, clicked: sourceOrigin)
        let engineVideoID = bindEngine(to: stream, sourceOrigin: sourceOrigin)
        guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
        if movieAttempt == nil { prepareTorrent(stream) }
        guard targetIsCurrent(videoID: targetVideoID, generation: targetGeneration, randomAttempt: randomAttempt) else { return }
        guard mediaServers.admits(stream, for: mediaServerTarget, url: url) else {
            sourcePlaybackMessage = MediaServerSource.staleSelectionMessage
            return
        }
        guard partyLaunchIsCurrent, trackerChoiceIsCurrent(trackerResume) else { return }
        guard let admittedStart = initialStartGate.admit(
            startProposal,
            currentSessionID: TraktAuth.storedSessionID
        ) else { return }
        guard partyLaunchIsCurrent, liveChoiceIsCurrent(stream, origin: sourceOrigin) else { return }
        if let movieAttempt { guard movieFiles.admits(movieAttempt), movieCurrent() else { return } }
        guard consumeRandomPlay(randomAttempt) else { return }
        presenter.request = PlaybackRequest(url: url, title: title, meta: meta, episodes: episodes,
                                            seriesInventoryAuthority: seriesInventoryAuthority,
                                            sourceHint: StreamRanking.signature(playbackStream), torrent: stream.isTorrent,
                                            bingeGroup: stream.behaviorHints?.bingeGroup,
                                            headers: stream.requestHeaders,
                                            initialEnginePreference: enginePreference ?? launchEnginePreference,
                                            sourceStream: ServerEditionPlayback.shared.launch(playbackStream, meta: meta),
                                            sourceAddon: launchOrigin?.addon,
                                            sourceInstallation: launchOrigin.flatMap { PlaybackInstallation.token(for: $0.id, profile: ProfileStore.shared.activeID?.uuidString ?? "") },
                                            debridProviders: providers,
                                            enginePlayerVideoId: engineVideoID,
                                            wasExplicitPick: explicit,
                                            startFromZero: fromStart,
                                            startAtSeconds: serverStart ?? admittedStart.seconds, trackerResume: trackerResume,
                                            playbackQueueToken: playbackQueueToken,
                                            seriesMixLaunch: seriesMixStart?.handoff(ticketID: randomPlayIntent?.ticketID, meta: meta),
                                            liveNavigation: stream.isTorrent ? nil : meta.flatMap {
                                                let selected = admittedSourceOrigin(for: stream, clicked: sourceOrigin)
                                                return liveChannelPage?.navigation(
                                                    type: $0.type, id: $0.libraryId, stationOrigin: selected,
                                                    schedule: LiveProgrammeSchedule.capture(
                                                        type: $0.type, id: $0.libraryId, origin: selected))
                                            })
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

    private func filterBar(_ groups: [CoreStreamSourceGroup], total: Int) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                TVSourceSearchControls(selection: sourceList.quickFilters, change: sourceList.setQuickFilters, sort: $sourceSort)
                if sourceSort == .addon, !isLive {
                    NZBOrderControl(model: sourceList, filter: sourceFilter) {
                        randomPlayIntent?.revoke()
                        cloudSession.clear()
                        sourceWindow = SourceResultWindow()
                    }
                }
                if groups.count > 1 {
                    Button { randomPlayIntent?.revoke(); sourceFilter = nil } label: { Text("All (\(total))") }
                        .buttonStyle(ChipButtonStyle(selected: sourceFilter == nil))
                    ForEach(groups) { group in
                        Button { randomPlayIntent?.revoke(); sourceFilter = group.id } label: { Text("\(group.addon.addonDisplayText) (\(group.streams.count))") }
                            .buttonStyle(ChipButtonStyle(selected: sourceFilter == group.id))
                            .accessibilityAddTraits(sourceFilter == group.id ? .isSelected : [])
                    }
                }
                if let meta {
                    if !isLive {
                        SourceShortlistControl(model: sourceList, meta: meta, filter: sourceFilter, onManual: {
                            cancelForReview(videoID: meta.videoId)
                        }, current: {
                            presenter.request == nil && !watchPreparation.isActive &&
                                targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration)
                        }, play: { stream, _, origin in
                            play(stream, sourceOrigin: origin)
                        })
                    }
                    CloudSourceOrderControl(session: cloudSession, sourceList: sourceList,
                        meta: meta, isEpisode: isEpisodePlayback, filter: sourceFilter,
                        onManual: { randomPlayIntent?.revoke() })
                }
                SourceQuickFilterControls(selection: sourceList.quickFilters, change: sourceList.setQuickFilters)
                if !isLive {
                    SourceWaitingFilterControls(groups: sourceList.quickFilterGroups,
                                                selection: sourceList.quickFilters, apply: sourceList.setQuickFilters)
                    SourceFileComparisonControls(groups: sourceFilter == nil ? sourceList.quickFilterGroups : [],
                                                 selection: sourceList.quickFilters, compare: sourceList.setQuickFilters)
                }
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    @ViewBuilder private func streamRow(_ row: SourceRow, cached: Bool) -> some View {
        let stream = row.stream
        let origin = SourceOrigin(id: row.groupID, addon: row.addon)
        let addon = origin.addon
        let reason: @MainActor (Bool) -> String? = { available in
            guard showSourceExplanations || !available else { return nil }
            return sourceList.sourceReasons.map { reasons in
                reasons.caption(row, available: available, confirmed: cached, meta: isLive ? nil : meta)
            }
        }
        if let archive = stream.archive {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: "\(addon.addonDisplayText) · \(archive.ordinal + 1) · \(archive.name)")
                Text(verbatim: archive.description).font(.callout).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.md)
            .foregroundStyle(Theme.Palette.textPrimary)
            .vortxSourceGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .accessibilityElement(children: .combine)
            .focusable()
        } else if hasSourceMenu(stream) {
            let played = sourceList.sourceReasons?.lastStarted(row, meta: isLive ? nil : meta) == true
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Button { play(stream, sourceOrigin: origin) } label: { streamLabel(addon, stream, enabled: true, pinned: isPinned(origin, stream), debridCached: cached, lastPlayed: played, checkedSwarms: torboxSearch.currentSwarmCounts(), reason: reason(true)) }
                    .buttonStyle(RowFocusStyle(source: true))
                    .accessibilityHint("Press to play. Long-press for player options and source actions.")
                    .contextMenu {
                        sourcePlayerMenu(stream, origin: origin)
                        Divider()
                        pinMenu(origin, stream)
                        Divider()
                        sourceBackToTop
                    }
                if stream.mediaServerPlaybackURL != nil {
                    ServerOriginalSaveButton(source: mediaServers, stream: stream, target: mediaServerTarget, meta: meta)
                }
                // An NZB the viewer chose to wait for: progress, then Play now, under its own row.
                if stream.isUsenet {
                    TorBoxUsenetWaitStrip(key: stream.torBoxWaitKey) { play(stream, sourceOrigin: origin) }
                }
            }
        } else {
            // Non-playable (Ratings/RPDB, external/youtube): keep it FOCUSABLE via an inert Button so
            // the tvOS focus engine can land here and keep scrolling DOWN past it. A bare non-focusable
            // first row blocked the whole "All sources" list from scrolling (issue #77). The enabled:false
            // label still dims and shows the lock icon, so it reads as non-playable.
            Button {} label: { streamLabel(addon, stream, enabled: false, reason: reason(false)) }
                .buttonStyle(RowFocusStyle(source: true))
                .contextMenu { sourceBackToTop }
        }
    }

    /// One-launch choices for this exact source. Internal choices keep the existing resolver, headers,
    /// debrid provenance, torrent preparation, resume position, and explicit-pick behavior. External
    /// handoff is limited to detected players and self-contained remote URLs.
    @ViewBuilder private func sourcePlayerMenu(_ stream: CoreStream, origin: SourceOrigin) -> some View {
        Button("VortX Player") {
            play(stream, enginePreference: .mpv, sourceOrigin: origin)
        }
        if !stream.isYouTubeTrailer,
           let url = playableURL(for: stream),
           PlayerEngineRouter.canHonorAVPlayerChoice(
               for: url,
               isTorrent: stream.isTorrent,
               isDolbyVision: StreamRanking.isDolbyVision(StreamRanking.signature(stream)),
               dvDisplayCapable: DVDisplaySupport.isCapable,
               plainRemuxDelivery: VortXRemuxHLSServer.deliveryEnabled
           ) {
            Button("AVPlayer") {
                play(stream, enginePreference: .avfoundation, sourceOrigin: origin)
            }
        }
        #if VORTX_AETHER_ENGINE
        if !stream.isYouTubeTrailer, PlayerEngineRouter.aetherEngineAvailable {
            Button("AetherEngine") {
                play(stream, enginePreference: .aether, sourceOrigin: origin)
            }
        }
        #endif
        if !isLive, liveChannelPage == nil, meta != nil, !stream.isYouTubeTrailer, let url = playableURL(for: stream) {
            Button {
                retirePendingPlayback()
                sourceHandoff.retire()
                let current = sourceHandoff.activate {
                    presenter.request == nil && playbackQueueToken == nil && !watchPreparation.isActive
                        && !usenetResolutionInFlight && initialTraktNextEpisodeOffer == nil
                        && !WatchPartyLobby.shared.isPartyPage(watchPartyPage)
                        && targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration)
                        && admittedSourceOrigin(for: stream, clicked: origin) != nil
                }
                privateOffer = PrivatePlaybackOffer(stream: stream, url: url, sourceCurrent: current) { session in
                    presenter.request = PlaybackRequest(
                        url: session.url, title: String(localized: "Private playback"),
                        sourceHint: session.sourceHint, headers: session.headers,
                        initialEnginePreference: launchEnginePreference, wasExplicitPick: true,
                        startFromZero: true, privatePlayback: session)
                    return true
                }
            } label: { Label("Play privately", systemImage: "eye.slash") }
        }
        if let url = playableURL(for: stream),
           SourcePlayerChoicePolicy.canHandOffExternally(
               url: url,
               isTorrent: stream.isTorrent,
               isUsenet: stream.isUsenet,
               requestHeaders: stream.requestHeaders,
               selectedServerURL: StremioServer.isCustom ? URL(string: StremioServer.base) : nil
           ) {
            let viewer = InfuseReturnCoordinator.captureViewer()
            let eligible = SourcePlayerChoicePolicy.captureHandoff(
                url: url, isTorrent: stream.isTorrent,
                selectedServer: {
                    (StremioServer.movieSelectionID,
                     StremioServer.isCustom && !PlaybackSettings.torrentsDisabled ? URL(string: StremioServer.base) : nil)
                },
                sourceIsCurrent: {
                    viewer() && !ProfileStore.shared.needsPicker && presenter.request == nil &&
                    targetIsCurrent(videoID: episodeStreamId, generation: episodeTargetGeneration) &&
                    admittedSourceOrigin(for: stream, clicked: origin) != nil &&
                    liveChoiceIsCurrent(stream, origin: origin)
                })
            let players = ExternalPlayers.detected().filter {
                if $0.isVidHub { return !isLive && VidHubHandoff.canOffer(url, source: stream) }
                return $0.scheme != "nativeplayer" || (!stream.isTorrent && !stream.isYouTubeTrailer &&
                    url.user == nil && url.password == nil)
            }
            ForEach(players) { player in
                Button("Play in \(player.name)") {
                    guard let current = sourceHandoff.activate(eligible) else { return }
                    retirePendingPlayback()
                    ExternalPlayers.open(url, in: player, metadata: meta, durationSeconds: traktDurationSeconds,
                                         source: stream, isCurrent: current, completion: { launched in
                        guard !launched, current() else { return }
                        sourcePlaybackMessage = "Could not open \(player.name). Check that it is installed or choose VortX Player."
                    })
                }
            }
        }
    }

    /// True when this row is confirmed cached in the user's debrid account (drives the row ⚡). A raw torrent
    /// matches by infoHash; a USENET row matches its nzb link against the usenet-cached set. False for every
    /// stream when both sets are empty (no key / not yet checked), so no chips render.
    private func isDebridCached(_ stream: CoreStream, hashes: Set<String>, usenetURLs: Set<String>) -> Bool {
        if stream.isUsenet {
            return !usenetURLs.isEmpty && stream.usenetURLs.contains(where: usenetURLs.contains)
        }
        guard !hashes.isEmpty, let h = stream.infoHash?.lowercased() else { return false }
        return hashes.contains(h)
    }

    /// True when this stream matches the effective pin - drives the row's pin badge.
    private func isPinned(_ origin: SourceOrigin, _ stream: CoreStream) -> Bool {
        guard let pin = sourcePin else { return false }
        return SourcePinStore.matches(stream, addon: origin.addon, groupID: origin.id, pin: pin)
    }

    /// Long-press menu: pin this source for the show/movie or for everything, or unpin. A pin floats its
    /// source to the top of the list + the one-press Watch pick, but failover still hops off it if dead.
    @ViewBuilder private func pinMenu(_ origin: SourceOrigin, _ stream: CoreStream) -> some View {
        if let ctx = pinContext {
            if pinStore.canPin(origin) {
                Button {
                    randomPlayIntent?.revoke()
                    pinStore.pin(stream, origin: origin, scope: .entry, context: ctx)
                } label: { Label("Pin for this \(ctx.entryNoun)", systemImage: "pin") }
                Button {
                    randomPlayIntent?.revoke()
                    pinStore.pin(stream, origin: origin, scope: .global, context: ctx)
                } label: { Label("Pin everywhere", systemImage: "pin.circle") }
            }
            if pinStore.entryPin(ctx) != nil {
                Button(role: .destructive) {
                    randomPlayIntent?.revoke()
                pinStore.unpin(scope: .entry, context: ctx)
                } label: { Label("Unpin this \(ctx.entryNoun)", systemImage: "pin.slash") }
            }
            if pinStore.global != nil {
                Button(role: .destructive) {
                    randomPlayIntent?.revoke()
                pinStore.unpin(scope: .global, context: ctx)
                } label: { Label("Unpin everywhere", systemImage: "pin.slash") }
            }
        }
    }

    private func streamLabel(_ addon: String, _ stream: CoreStream, enabled: Bool, pinned: Bool = false,
                             debridCached: Bool = false, lastPlayed: Bool = false,
                             checkedSwarms: [String: Int] = [:], reason: String? = nil) -> some View {
        // One parse per row: the quality, range and audio pills, the facts line and the CACHED pill. Cached
        // when EITHER the native coordinator confirmed this raw torrent's hash OR the add-on's own text
        // advertises it cached (⚡ / [RD+] / "cached" / …), and never for the viewer's own media server.
        let facts = StreamRanking.rowFacts(stream, debridCached: debridCached, checkedSwarms: checkedSwarms)
            .admitted(showSwarm: enabled)
        // A usenet release this device remembers: missing on every provider (listed last) or played. Compact
        // rows already lead their detail line with it.
        // A row that already shows "✓ PLAYED" (the source this title last played) does not repeat "Played fine".
        let showsRelease = !(lastPlayed && StreamRanking.releaseVerdict(stream) == .played)
        let release = compactLabels || !showsRelease ? nil : StreamRanking.releaseLabel(stream)
        return HStack(alignment: .top, spacing: Theme.Space.md) {
            Image(systemName: enabled ? (stream.isTorrent ? "arrow.down.circle.fill" : "play.circle.fill") : "lock.circle")
                .font(.system(size: 30))
                .foregroundStyle(enabled ? Theme.Palette.accent : Theme.Palette.textPrimary)
                .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
            VStack(alignment: .leading, spacing: 8) {
                TVSourceRowBadgeLine(addon: addon, facts: facts, isTorrent: stream.isTorrent, pinned: pinned,
                                     lastPlayed: lastPlayed, release: release, compact: compactLabels)
                if let bytes = stream.indexerEvidence?.bytes { NZBReleaseSize(bytes: bytes) }
                if let reason {
                    Text(verbatim: reason)
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                if let swarm = facts.swarmDescription, compactLabels || facts.seeders == nil {
                    Text(verbatim: swarm).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                        .modifier(SourceBadgeStandardDetail(duplicate: facts.seeders != nil))
                }
                if compactLabels && stream.mediaServerSelectionID == nil {
                    // Compact rows (#117): one parsed line ("4K · Remux · DV · Atmos · 12.4 GB") from the
                    // SAME StreamRanking parse that powers the Watch affordances, instead of the add-on's
                    // raw release name + multi-line blurb.
                    let info = StreamRanking.sourceRowDetail(stream, showsRelease: showsRelease)
                    Text(info.size.map { "\(info.tags) · \($0)" } ?? info.tags)
                        .font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
                        .modifier(SourceBadgeStandardDetail(release: showsRelease ? StreamRanking.releaseLabel(stream) : nil))
                } else {
                    if let name = stream.name?.addonDisplayParagraph, !name.isEmpty {
                        Text(verbatim: name).font(Theme.Typography.cardTitle)
                            .accessibilityLabel(Text(verbatim: StreamRanking.spokenSourceText(name.withoutDisplayIsolates)))
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
                    }
                    if let desc = stream.description?.addonDisplayParagraph, !desc.isEmpty {
                        Text(verbatim: desc).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                            .accessibilityLabel(Text(verbatim: StreamRanking.spokenSourceText(desc.withoutDisplayIsolates)))
                            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                            .modifier(SourceBadgeOpacity(enabled: enabled, detail: true))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .modifier(SourceBadgeOpacity(enabled: enabled))
        .overlay(
            // #134: a persistent accent ring on the last-played row so the chosen source stands out while
            // scanning the list even when unfocused. Matches the row shape (Theme.Radius.card, same as
            // vortxGlassRow); RowFocusStyle draws its own brighter 3px accent ring on top when focused.
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.Palette.accent.opacity(0.55), lineWidth: lastPlayed ? 2 : 0)
        )
    }

    /// Torrents: ask the embedded server to start fetching peers before playback. No-op for url/debrid.
    private func prepareTorrent(_ stream: CoreStream) {
        guard !PlaybackSettings.torrentsDisabled else { return }
        guard stream.url == nil, let hash = stream.infoHash?.lowercased(),
              let url = URL(string: "\(StremioServer.base)/\(hash)/create") else { return }
        // The server's first-create-wins contract means the FIRST /create's source list sticks for
        // the engine's life, and this is the PRIMARY play path, so it must carry the TCP/TLS
        // trackers (UDP/DHT alone is unreliable in the tvOS sandbox), exactly like every other
        // create path. The old `dht:` + addon-udp-only list left a sandboxed swarm unable to form.
        let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
        let body: [String: Any] = ["torrent": ["infoHash": hash],
                                   "peerSearch": ["sources": sources, "min": 40, "max": 150]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        URLSession.shared.dataTask(with: request).resume()
    }
}

/// One horizontal, focus-contained action row for detail-page controls.
///
/// Detail actions are split into adjacent semantic rows by their caller. A regular HStack receives the
/// page's finite width proposal and lets its children compress; on tvOS that makes longer labels wrap
/// inside otherwise small pills. The scroll view removes that horizontal constraint, while the
/// intrinsic-width HStack keeps each control legible and lets the Siri Remote traverse the complete row.
/// `focusSection` keeps left/right navigation local to this row, and adjacent rows in the caller's VStack
/// provide the reliable up/down transfer between semantic groups.
private struct TVDetailActionRow<Content: View>: View {
    private let spacing: CGFloat
    private let accessibilityLabel: String
    private let onMoveCommand: ((MoveCommandDirection) -> Void)?
    private let content: Content

    init(spacing: CGFloat = Theme.Space.md,
         accessibilityLabel: String,
         onMoveCommand: ((MoveCommandDirection) -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.accessibilityLabel = accessibilityLabel
        self.onMoveCommand = onMoveCommand
        self.content = content()
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) {
                content
            }
            // The horizontal scroll view supplies an unconstrained width. Keep the row at its
            // natural width so buttons never receive a smaller proposal that would wrap their labels.
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, Theme.Space.xs)
        }
        // Focused controls scale beyond their layout bounds; keep the rail's glow and focus ring
        // visible at the viewport edge while the row scrolls.
        .scrollClipDisabled()
        .focusSection()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .modifier(DetailMoveCommandHandler(action: onMoveCommand))
    }
}


/// The watch-later button: saves the open title to the library (the same library
/// the Library tab and the engine's sync use), or removes it again. State comes
/// from the engine's own library entry for this title, so it stays truthful
/// across Continue Watching, catalog, and Library entrances.
struct LibraryChip: View {
    @EnvironmentObject private var core: CoreBridge
    @StateObject private var libraryAction = ProfileMutationPresentation()

    var body: some View {
        let saved = core.detailInLibrary
        // The button stays the root view so the caller's focus wrapper keeps attaching to it.
        TrackerLibraryAction(saved: saved, id: core.metaDetails?.meta?.id ?? "",
                             type: core.metaDetails?.meta?.type ?? "", failed: libraryAction.errorMessage != nil) { routes in
            // The acknowledged native path, as on iPhone and iPad: the change is saved first, then mirrored
            // to Trakt/SIMKL watchlists, and only while this profile and title still own the gesture.
            let target = PlaybackMutationTarget.capture(core: core)
            let profileID = ProfileStore.shared.activeID
            let meta = core.metaDetails?.meta
            let isCurrent = {
                ProfileStore.shared.activeID == profileID && target.stillOwnsCurrentContext(core: core)
                    && core.metaDetails?.meta?.id == meta?.id && core.metaDetails?.meta?.type == meta?.type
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
        .accessibilityHint(libraryAction.errorMessage ?? "")
        .onDisappear { libraryAction.cancel() }
    }
}

/// Add / remove the open title from the local "want to watch" watchlist (`LibraryAutoAdd`), a pure app-side
/// bookmark separate from the engine Library, engine-safe ids only (tt / tmdb). Reads the open title from the
/// engine detail meta exactly like `LibraryChip` reads `core.detailInLibrary`, so it needs no call-site
/// plumbing; a synthetic magnet / paste-a-link title (no tt / tmdb id) hides the chip since it can't be
/// watchlisted. The tvOS twin of the touch `iOSWatchlistChip`.
struct WatchlistChip: View {
    @EnvironmentObject private var core: CoreBridge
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
            .onChange(of: profiles.activeID, initial: false) { _, _ in
                watchlistAction.cancel()
                isWatchlisted = LibraryAutoAdd.isWatchlisted(meta.id, type: meta.type)
            }
            .onChange(of: meta.type + ":" + meta.id, initial: false) { _, _ in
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

/// H16 one tvOS cast entry: a circular TMDB headshot (initials disc fallback), the actor name, and the
/// character beneath. Wrapped in a focusable, borderless Button so the tvOS focus engine can land on the
/// rail and travel through it (a bare non-focusable card would block downward scrolling, the same class as
/// issue #77's non-playable source rows). Focus lifts + brightens the photo, matching the other rails.
/// One round headshot that opens the Person page: the detail cast row and the People row in Search.
struct CastMemberCard: View {
    let member: TMDBClient.CastMember
    @FocusState private var focused: Bool

    var body: some View {
        // A real TMDB person id (> 0) opens the Person page; the meta name-only fallback carries a synthetic
        // NEGATIVE id (railCastMembers) with no TMDB person to look up, so it stays a focusable-but-inert card
        // exactly as before. Both stay focusable so the rail never blocks downward focus travel (see above).
        if member.id > 0 {
            NavigationLink {
                PersonView(personID: member.id, name: member.name, profileURL: member.profileURL)
            } label: { cardBody }
            // `.plain` does NOT shed the tvOS focus platter, so every focused cast member wore a rounded
            // SQUARE white slab behind its CIRCULAR photo, and the name below rendered white-on-white.
            // `cardBody` already draws this card's whole focus treatment (photo lift + ring + name
            // brighten, keyed off `focused`), so take the ring-less, scale-less variant: it stands the
            // system platter down and adds nothing that could double up on what the card already does.
            .vortxSelfFocusButton()
            .focused($focused)
            .accessibilityElement(children: .combine)
        } else {
            Button {} label: { cardBody }
            // Same as the navigable card above: the platter goes, `cardBody` keeps owning the focus look.
            .vortxSelfFocusButton()
            .focused($focused)
            .accessibilityElement(children: .combine)
        }
    }

    private var cardBody: some View {
        VStack(spacing: Theme.Space.sm) {
            photo
                .scaleEffect(focused ? 1.08 : 1)
                .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: focused ? 14 : 0, y: 6)
                .animation(.easeOut(duration: 0.18), value: focused)
            Text(verbatim: member.name.addonDisplayText)
                .font(Theme.Typography.label)
                .foregroundStyle(focused ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .lineLimit(2).multilineTextAlignment(.center)
            if let role = member.character, !role.isEmpty {
                Text(verbatim: role.addonDisplayText)
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .frame(width: 180)
    }

    private var photo: some View {
        AsyncImage(url: URL(string: member.profileURL ?? "")) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                ZStack {
                    Color.clear.vortxGlassListRow(in: Circle())
                    Text(member.name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined())
                        .font(Theme.Typography.cardTitle.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            }
        }
        .frame(width: 140, height: 140)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Theme.Palette.textPrimary.opacity(focused ? 0.3 : 0.08), lineWidth: focused ? 3 : 1))
    }
}

/// Display only the same public title link shared by the phone and Mac.
private struct TVTitleShareChip: View {
    let url: URL
    @State private var sharing = false

    var body: some View {
        Button { sharing = true } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(ChipButtonStyle())
        .preference(key: DetailTrailerCoverKey.self, value: sharing)
        .sheet(isPresented: $sharing) {
            StreamLinkQRView(title: String(localized: "Share title"), link: url.absoluteString,
                onClose: { sharing = false }, closeHighlighted: false,
                instruction: String(localized: "Scan with your phone to open this title"), exposesNativeClose: true)
                .vortxDialogSurface()
        }
    }
}
