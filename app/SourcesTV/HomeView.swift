import Combine
import SwiftUI
import UIKit

/// Native tvOS Home, driven by the **stremio-core** engine (via `CoreBridge`): a "Continue Watching"
/// rail plus every catalog of every installed addon, on the StremioX design system (Theme.swift).
struct HomeView: View {
    var isActive: Bool = true
    @Environment(\.scenePhase) private var scenePhase
    /// The engine bridge, observed through `engineGate` only while Home is on screen: a pushed detail page
    /// streaming sources, the player, or another tab no longer re-evaluate Home underneath.
    private var core: CoreBridge { CoreBridge.shared }
    @StateObject private var engineGate = EngineChangeGate()
    @State private var homeContentVisible = true
    private var engineOpen: Bool { isActive && homeContentVisible && presenter.request == nil }
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks the tabs even with no Stremio account connected
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var presenter: PlayerPresenter   // gates the ambient hero trailer off while the player is up
    @StateObject private var focusModels = HomeFocusModels()   // owned, not observed: focus re-renders only the hero layers
    private var focusModel: FocusedItemModel { focusModels.focus }
    private var heroTrailer: HomeHeroTrailerModel { focusModels.trailer }
    @ObservedObject private var homeTaste = HomeTaste.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var recommendationNotice: RecommendationNotice?
    private var recommendationActions: RecommendationActions? {
        RecommendationActions(feedback.viewer, notice: $recommendationNotice)
    }
    private var visibleInterests: [ForYouRowsModel.Row] {
        feedback.visibleInterests(forYouRows, store: forYou)
    }
    @StateObject private var topPicks = TopPicksModel()   // local recommendations from this profile's history
    @StateObject private var becauseYouWatched = BecauseYouWatchedModel()   // "Because you watched <title>" rail, seeded from recent watches
    @StateObject private var traktRails = TraktRailsModel()   // Trakt watchlist as a client-side rail (dormant with empty creds)
    @StateObject private var simklRails = SIMKLRailsModel()   // SIMKL plan-to-watch as a client-side rail (dormant with empty creds)
    @StateObject private var mediaServerRails = MediaServerCatalogsModel()   // "Recently added" on connected Plex/Jellyfin/Emby servers (dormant with none)
    @StateObject private var releaseCalendar = ReleaseCalendarModel()   // "Upcoming Episodes" from the series library (next 45 days)
    @StateObject private var forYouRows = ForYouRowsModel()   // For You interest rows + smart collections pinned to Home
    @ObservedObject private var forYou = ForYouStore.shared   // the profile's interests and smart collections (synced)
    @State private var interestsPresentation: ForYouInterestsPresentation?
    /// Profiles already offered the interests picker this session, so dismissing it with Menu is "not now".
    @State private var interestsOffered: Set<UUID> = []
    @ObservedObject private var collectionsHub = CollectionsHubModel.shared   // Collections hub (shared singleton): Discover cards + Streaming-service tiles + Genre tiles
    @ObservedObject private var imported = ImportedCatalogs.shared   // user-imported list catalogs, rendered as Home rows
    @ObservedObject private var homeLayout = HomeCatalogueStore.shared
    @State private var homeWatchSnapshot: HomeWatchSnapshot?
    private var catalogueVisibility: HomeCatalogueVisibility {
        .init(revision: homeLayout.revision, owner: homeLayout.owner?.id, expanded: homeLayout.window.expanded,
              railHidden: railPrefs.isHidden(.addonCatalogs), hidden: catalogPrefs.hidden)
    }
    private var cataloguePresentation: HomeCataloguePresentation {
        .init(board: core.boardRows, layout: homeLayout.layout, hidden: catalogPrefs.hidden,
              demand: core.homeCatalogueDemand)
    }
    private var visibleHomeRows: [CoreBoardRow] {
        // Stations use the filtered Live shelf. Bare catalogue IDs are never
        // hero, recommendation, warm-up or keyboard candidates.
        guard !profiles.needsPicker, !railPrefs.isHidden(.addonCatalogs) else { return [] }
        return cataloguePresentation.visibleRows(expanded: homeLayout.window.expanded)
            .filter { !LiveGuideChannel.isLinearType($0.type) }
    }
    @ObservedObject private var railPrefs = HomeRailPreferences.shared   // user's Home row order + hidden set (Continue Watching stays pinned first)
    private var showCollectionsHub: Bool { catalogPrefs.showCollectionsHome }
    @AppStorage(ContinueWatchingPreferences.sourceKey) private var continueWatchingSource = "local"
    @AppStorage(ContinueWatchingPreferences.windowKey) private var continueWatchingWindow = "20"
    @State private var traktContinueWatchingRevision = 0
    @State private var traktNextEpisodeTarget: TraktNextEpisodeHomeRoute?
    @State private var homeSurpriseRoute: HomeSurpriseRoute?
    @State private var liveStation: LiveStationChoice?
    @State private var continueWatchingRequestID: UUID?
    @State private var resumeHoardTask: Task<Void, Never>?
    // Keep the destination alive when a metadata update replaces or recycles the lazy rail.
    @State private var manualSource: CWManualSourceRequest?
    @State private var detailTarget: CWDetailTarget? {
        didSet { if detailTarget != oldValue { continueWatchingRequestID = nil } }
    }
    private var detailTargetBinding: Binding<CWDetailTarget?> {
        Binding(get: { detailTarget }, set: { detailTarget = $0 })
    }

    private func clearWatchingRoutes() {
        continueWatchingRequestID = nil
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        manualSource = nil
        detailTarget = nil
    }

    @Environment(\.browseRendering) private var rendering
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared   // #105: rails vs poster-wall Home layout
    @ReducedMotion private var reduceMotion

    /// The owner profile rides the account's Continue Watching; overlay profiles ride their own
    /// private synced history.
    private var continueWatchingSnapshot: HomeContinueWatchingSelection.Snapshot {
        _ = traktContinueWatchingRevision
        return HomeContinueWatchingSelection.current(core: core, profiles: profiles)
    }
    private var continueWatchingSelection: TraktPlaybackShadow.ContinueWatchingSelection { continueWatchingSnapshot.selection }

    private var continueWatching: [CoreCWItem] { continueWatchingSelection.items }

    /// The profile-aware library, used (with Continue Watching) to seed + exclude in Top Picks.
    private var libraryItems: [CoreCWItem] {
        core.usesNativeProfileState || profiles.activeUsesEngineHistory ? (core.library?.catalog ?? []) : profiles.libraryItems
    }

    /// Non-secret account identity for personalized rails. The email publisher catches a Stremio
    /// same-slot replacement even when `isSignedIn` remains true; a settled Stremio UID or explicit
    /// nil-UID local-owner generation becomes authoritative once that history context settles.
    private var becauseYouWatchedOwnerKey: String {
        let binding = core.settledActiveAccountBinding()
        let localOwner = core.acceptedLocalRecommendationHistory()?.receipt.owner
        return BecauseYouWatchedModel.recommendationOwnerKey(
            profileKeychainAccount: profiles.activeKeychainAccount,
            isSignedIn: account.isSignedIn,
            usesEngineHistory: profiles.activeUsesEngineHistory,
            accountEmail: account.email,
            principal: binding?.uid ?? localOwner?.uid,
            authorityGeneration: binding?.generation ?? localOwner?.generation,
            credentialBoundaryGeneration: account.credentialBoundaryGeneration
        )
    }

    /// The engine snapshot is usable only after a settled binding and a newer published history
    /// revision. `BecauseYouWatchedModel` owns the post-boundary revision latch; this value carries the
    /// exact non-secret binding and the durable publication receipt into that model. `changedFields` is
    /// only the newest engine event, so it is intentionally not used as owner-history evidence here.
    private var becauseYouWatchedHistorySnapshot: BecauseYouWatchedHistoryPolicy.Snapshot {
        let binding = core.settledActiveAccountBinding()
        let localSource = core.acceptedLocalRecommendationHistory()
        let localOwner = localSource?.receipt.owner
        let receipt = binding == nil ? localSource?.receipt : core.lastAcceptedHistoryReceipt
        let validReceipt: BecauseYouWatchedHistoryPolicy.Snapshot? = receipt.flatMap { candidate in
            guard let owner = candidate.owner else { return nil }
            if let binding {
                return owner.profileID == binding.profileID &&
                    owner.keychainAccount == binding.keychainAccount &&
                    owner.uid == binding.uid &&
                    owner.generation == binding.generation ? candidate : nil
            }
            return owner == localOwner ? candidate : nil
        }
        return .init(
            owner: validReceipt?.owner ?? binding.map {
                .init(profileID: $0.profileID, keychainAccount: $0.keychainAccount,
                      uid: $0.uid, generation: $0.generation)
            } ?? localOwner,
            revision: validReceipt?.revision ?? 0,
            changedFields: validReceipt?.changedFields ?? []
        )
    }

    var body: some View {
        homeForYouHandlers
            .modifier(TopShelfHandoff(forYouRows: forYouRows, offer: { (rows: [ForYouRowsModel.Row]) -> Void in
                offerShelfRecommendations(rows: rows)
            }))
    }

    /// The Home shell: the hero backdrop, the rail strip, and the header overlay. Split out of
    /// `body` so the change-handler chain applied over it (see `homeChangeHandlers`) type-checks
    /// as its own expression.
    private var homeShell: some View {
        let renderedContinueWatching = continueWatchingSnapshot
        let watchHistory = homeWatchSnapshot?.presentation(for: renderedContinueWatching) ?? .init()
        let shelfContinueWatching = TopShelfSnapshotWriter.publicationSnapshot(
            core: core, profiles: profiles, renderedHome: renderedContinueWatching
        )
        let renderedNextEpisodes = renderedContinueWatching.nextEpisodes.filter(TraktNextEpisodeHomeRow.permitsOpening)
        // The focused Large poster and its caption need room to scale inside the rail mask.
        let stripHeight: CGFloat = catalogPrefs.posterWidth == .large && !catalogPrefs.hidePosterLabels ? 520 : 470
        return NavigationStack {
            ZStack {
                // The living backdrop: whichever poster is focused fills the screen with its
                // artwork and details. Pure presentation, never focusable, so pressing up from
                // the rails lands straight on the tab bar.
                // detailsBottom = strip height + a breathing gap, so the synopsis can never
                // run into the rail header regardless of tab-bar safe-area shifts.
                BrowseHeroBackdrop(model: focusModel, detailsBottom: stripHeight + 50) {
                    // #44: once focus SETTLES on a catalog item for ~3s, its trailer fades in
                    // over the still backdrop but UNDER the logo / meta / synopsis (and under the rails), so
                    // the hero details stay visible OVER the clip exactly as they read over the still art.
                    // (The clip used to be an `.overlay` here, which painted it above the details and blanked
                    // the hero of all its text while the clip played.) Gated on the same autoplay-trailers
                    // setting + reduce-motion as the detail hero, and keyed on the settled title so a focus
                    // change (which clears it) tears the libmpv layer down. Non-focusable + no hit-testing
                    // inside the view, so the focus engine is untouched.
                    // Also gated by the RemoteConfig fleet kill-switch `features.trailers`: a remote
                    // `false` force-disables ambient hero trailers fleet-wide (e.g. if the trailer worker
                    // is degraded). Baked default true => absent/null remote is identical to shipping; the
                    // user's "Auto-play trailers" setting still governs.
                    // `presenter.request == nil` (PR #106): the player presents OVER this shell, which stays
                    // mounted (opacity-hidden), so without this gate the hero clip's libmpv instance kept
                    // decoding its looping 1080p trailer under the whole movie (micro stutter + audio crackle
                    // on every stream). Unmounting tears it down the moment the player presents; it remounts
                    // fresh on close.
                    HomeHeroTrailerLayer(model: heroTrailer, focus: focusModels.liveFocus,
                                         enabled: isActive && homeContentVisible && scenePhase == .active
                                            && continueWatchingRequestID == nil
                                            && autoplayTrailers && !reduceMotion
                                            && RemoteConfig.snapshot.isFeatureOn("trailers", default: true),
                                         reel: focusModels.reel)
                        .trailerAutoplayCovered(interestsPresentation != nil)
                }
                // Leaves the hierarchy when a detail page is pushed over Home (or the tab is hidden).
                .onAppear { homeContentVisible = true }
                .onDisappear { homeContentVisible = false }
                // The rails live in a bottom strip. The focus engine centers focused rows inside
                // THIS viewport, so they are geometrically incapable of riding up over the hero.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        Color.clear.frame(height: 0).scrollToTopAnchor()   // re-select Home tab -> scroll here
                        TVHomeActions(isActive: isActive, candidates: homeSurpriseCandidates) { homeSurpriseRoute = $0 }
                        if !renderedContinueWatching.selection.items.isEmpty {
                            // The long-press menu is safe on every profile now: Details is pure
                            // navigation, and the dismiss routes into the overlay profile's own
                            // history inside CoreBridge.removeFromLibrary.
                            // Continue Watching stays a RAIL at the top in BOTH Home layouts (#105): it is a
                            // queue the user steps through in recency order, not a browse surface, so the
                            // poster-wall option never reshapes it. It is PINNED first (not part of
                            // HomeRailPreferences), so "Customize Home" never moves or hides it.
                            CoreContinueWatchingRow(
                                items: renderedContinueWatching.selection.items,
                                split: homeLayout.layout.watching.split,
                                continueWatchingRequestID: $continueWatchingRequestID,
                                resumeHoardTask: $resumeHoardTask,
                                manualSource: $manualSource,
                                detailTarget: $detailTarget,
                                // Private remote rows never seed generic hero enrichment, trailer, or
                                // artwork caches. The rail remains actionable and visibly sourced.
                                focusModel: renderedContinueWatching.selection.source.isPrivate ? nil : focusModel,
                                // A Trakt row is read-only here. Its local-engine dismiss would delete the
                                // wrong store, and remote playback deletion is outside this feature's scope.
                                menu: renderedContinueWatching.selection.source.isPrivate
                                    ? .none
                                    : .continueWatching,
                                traktSessionID: renderedContinueWatching.selection.sessionID,
                                intent: renderedContinueWatching.intent,
                                isCurrentLocalDownloadTarget: { target in
                                    let current = HomeContinueWatchingSelection.current(
                                        core: core, profiles: profiles, localOnly: true
                                    )
                                    return current.intent == renderedContinueWatching.intent
                                        && current.selection.items.contains {
                                            DownloadedContinueWatchingTarget(item: $0) == target
                                        }
                                },
                                isActive: engineOpen && scenePhase == .active && interestsPresentation == nil,
                                displayProgress: renderedContinueWatching.selection.displayProgress,
                                captions: renderedContinueWatching.selection.captions,
                                calendar: releaseCalendar
                            )
                        }
                        if let status = renderedContinueWatching.selection.status {
                            Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                                .padding(.horizontal, Theme.Space.screenEdge)
                        }
                        TraktNextEpisodeHomeRow(offers: renderedNextEpisodes) { offer in
                            guard TraktNextEpisodeHomeRow.permitsOpening(offer) else { return }
                            traktNextEpisodeTarget = TraktNextEpisodeHomeRoute(offer: offer)
                        }
                        .withholdsHomeTrailer()
                        LiveStationShelf(source: .home, active: isActive) { liveStation = $0 }
                            .withholdsHomeTrailer()
                        if let snapshot = homeWatchSnapshot, !watchHistory.recent.isEmpty {
                            recentlyWatchedRail(watchHistory.recent, snapshot: snapshot)
                        }
                        // Every other Home section renders in the user's arranged order, minus the hidden ones
                        // (HomeRailPreferences). Default order + nothing hidden == today's Home exactly, so this
                        // is a no-op until the user customizes via the "Customize Home" manage screen.
                        ForEach(railPrefs.arrange(HomeRail.tvDefaultOrder)) { section in
                            if !railPrefs.isHidden(section) {
                                homeSection(section, watchHistory: watchHistory)
                                    .withholdsHomeTrailer()
                            }
                        }
                        if renderedContinueWatching.selection.items.isEmpty && renderedNextEpisodes.isEmpty && watchHistory.recent.isEmpty && core.boardRows.isEmpty && core.homeCatalogueDemand == nil {
                            if account.isSignedIn || vortxSync.isSignedIn { LoadingRail() } else { CoreEmptyState.signedOut }
                        }
                    }
                    .padding(.top, Theme.Space.sm)
                    .padding(.bottom, Theme.Space.xl)
                }
                .environment(\.sourceFocusVisible, engineOpen && scenePhase == .active && interestsPresentation == nil)
                .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                    guard engineOpen, scenePhase == .active,
                          let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                          update.focusHeading.isEmpty == false else { return }
                    SourceFocus.shared.directionMoved()
                }
                .heroBottomStrip(height: stripHeight)
                .trailerChrome()
                // Re-selecting the active Home tab scrolls the rail strip back to the top.
                .scrollToTopOnBump(TabScrollKeys.home)
                .homeWatchReading(engineOpen ? homeLayout.watchRequest : nil, into: $homeWatchSnapshot)
                .task(id: isActive && scenePhase == .active && continueWatchingSource == "trakt") {
                    guard isActive, scenePhase == .active, continueWatchingSource == "trakt" else { return }
                    HomeContinueWatchingSelection.refreshVisibleTraktNextEpisodes(core: core, profiles: profiles)
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: 300_000_000_000) }
                        catch { return }
                        guard !Task.isCancelled, isActive, scenePhase == .active,
                              continueWatchingSource == "trakt" else { return }
                        HomeContinueWatchingSelection.refreshVisibleTraktNextEpisodes(core: core, profiles: profiles)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                header
                    .trailerChrome()
                    .padding(.top, 44)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .ignoresSafeArea()   // absolute top-left, clear of the hero title below
            }
            .modifier(HomeReelHost(reel: focusModels.reel, enabled: reelEnabled, titles: reelTitles))
            .modifier(HomeReelSelect(focus: focusModel) { detailTarget = CWDetailTarget(id: $0.id, type: $0.type, resumeSeconds: nil,
                                                                                       videoID: nil, traktSessionID: nil) })
            .trailerExpandControl()
            .trailerIdleScope(fadesPage: true)
            .environment(\.homeTrailerFocus, focusModels.liveFocus)
            .background(Theme.Palette.canvas.ignoresSafeArea())
            .background(TVTabStackAnchor(tab: 0))
            .navigationDestination(for: XperienceHomeRoute.self) { _ in
                XperienceCollectionsBrowserView()
            }
            .onReceive(profiles.$activeID) { incoming in
                if let route = homeSurpriseRoute, incoming != route.access.profile.id { homeSurpriseRoute = nil }
            }
            .onReceive(profiles.$profiles) { incoming in
                if let route = homeSurpriseRoute,
                   !route.access.matchesPublishedNavigationProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch) { homeSurpriseRoute = nil }
            }
            .onReceive(profiles.$pickedThisLaunch) { picked in
                if !picked, profiles.profiles.count > 1 {
                    homeSurpriseRoute = nil
                    clearWatchingRoutes()
                }
            }
            .onChange(of: profiles.activeID) { clearWatchingRoutes() }
            .onChange(of: account.credentialBoundaryGeneration) { clearWatchingRoutes() }
            .onReceive(core.$revision) { _ in
                if let route = homeSurpriseRoute, !route.access.isNavigationCurrent(profiles: profiles, core: core) { homeSurpriseRoute = nil }
            }
            .onReceive(account.$credentialBoundaryGeneration) { _ in homeSurpriseRoute = nil }
            .liveTVProfileBinding()
            .navigationDestination(item: $liveStation) { choice in
                LiveChannelPage(choice: choice, title: choice.channel.guideName)
            }
            .navigationDestination(item: $homeSurpriseRoute) { route in
                HomeSurpriseDestination(route: route)
            }
            .navigationDestination(item: $manualSource) { CWManualSourcePage(request: $0) }
            .navigationDestination(item: detailTargetBinding) { target in
                TVDetailLayer {
                    if target.intent?.permitsDetails(id: target.id, type: target.type, videoID: target.videoID) != false,
                       target.traktSessionID == nil || TraktAuth.storedSessionID == target.traktSessionID {
                        DetailView(
                            type: target.type,
                            id: target.id,
                            initialResumeSeconds: target.resumeSeconds,
                            initialVideoID: target.videoID,
                            initialTraktSessionID: target.traktSessionID,
                            initialContinueWatchingIntent: target.intent
                        )
                    }
                }
            }
            .navigationDestination(item: $traktNextEpisodeTarget) { target in
                TraktNextEpisodeHomeDestination(offer: target.offer)
            }
        }
        // The row must not depend on one refresh message arriving: while it waits on screen, read it
        // again. The pauses grow, so a signed-out Home does no steady work.
        .task(id: renderedContinueWatching.awaitsProducer && engineOpen) {
            guard renderedContinueWatching.awaitsProducer, engineOpen else { return }
            for pause in [1, 1, 2, 4, 8, 15, 30, 30, 30] {
                try? await Task.sleep(for: .seconds(pause))
                guard !Task.isCancelled else { return }
                traktContinueWatchingRevision &+= 1
            }
        }
        .onChange(of: TopShelfSnapshotWriter.publicationKey(for: shelfContinueWatching)) {
            // Re-read and validate the CURRENT context; never publish rows captured by an older render.
            TopShelfSnapshotWriter.publishCurrent()
        }
    }

    // Keep each group of Home modifiers in its own SwiftUI expression. A single
    // chain exceeds the tvOS type checker's budget once layout changes are observed.
    /// Seed on appear and respond to catalogue and layout changes.
    private var homeSeedHandlers: some View {
        homeShell
        .onAppear {
            core.refreshHomeCatalogueDemand()
            if isActive, scenePhase == .active { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles) }
            seed()
            refreshTopPicks()
            refreshReleaseCalendar()
            if showCollectionsHub { collectionsHub.load() }
        }
        .onChange(of: isActive) { _, active in
            if active, scenePhase == .active { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, isActive { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles) }
        }
        .onChange(of: showCollectionsHub) { _, show in if show { collectionsHub.load() } }   // no clear() on toggle-off: render is gated on showCollectionsHub, and clear() blanked the shared hub for Discover too
        .onChange(of: visibleHomeRows.first(where: { !$0.items.isEmpty })?.id) { seed() }
        .onChange(of: catalogueVisibility) {
            core.refreshHomeCatalogueDemand()
            focusModel.resetFocus()
            if isActive { seedHeroIfEmpty() }
        }
        // Built-in titles may arrive after an add-on has claimed the first
        // row. Coalesce board work separately from hero selection.
        .onReceive(core.$boardRows.dropFirst()) { _ in
            guard isActive else { return }
            TopShelfSnapshotWriter.publishAfterForYouSettles()
        }
    }

    private var homeHistoryHandlers: some View {
        homeSeedHandlers
        .onChange(of: core.continueWatching.first?.id) { seed(); refreshTopPicks() }
        // The old `.onChange(of: core.revision)` hook observed every board/meta event. Observe the
        // durable history-receipt revision instead: Home first appearing after a board event reads the
        // retained receipt above, while unrelated revisions do not fan out recommendation work.
        .onReceive(core.homeProfilePublished.receive(on: DispatchQueue.main)) { target in
            guard engineOpen, target.stillOwnsCurrentContext(core: core) else { return }
            traktContinueWatchingRevision &+= 1
            seedHeroIfEmpty()
        }
        .onChange(of: canSeedHero) { _, ready in
            if ready { seedHeroIfEmpty() }
        }
        // A replacement registry can revoke the artwork grant even when its count is unchanged.
        // Read the new value after @Published has finished committing the replacement.
        .onReceive(core.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            seedHeroIfEmpty()
        }
        .onChange(of: core.lastAcceptedHistoryReceipt?.revision) {
            guard core.lastAcceptedHistoryReceipt != nil else { return }
            seed()
            refreshTopPicks()
        }
        // An overlay profile draws its Continue Watching from `profiles.cwItems`, not the engine, so its own
        // plays must also re-seed the hero and Top Picks (the engine-CW onChange above never fires for them).
        // Overlay history is bounded, so observe the exact watched/progress fingerprint rather than only
        // the first id. Interior mutations must refresh recommendations for the active local profile.
        .onChange(of: BecauseYouWatchedModel.observationSignature(items: profiles.cwItems)) {
            seed(); refreshTopPicks()
        }
        .onChange(of: profiles.activeID) { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles); seed(); refreshTopPicks() }
        .onChange(of: continueWatchingSource) {
            HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            seed()
            refreshTopPicks()
        }
        .onChange(of: continueWatchingWindow) { seed() }
        .onReceive(NotificationCenter.default.publisher(for: ContinueWatchingPreferences.changedNote)) { _ in
            HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            traktContinueWatchingRevision &+= 1; seed()
        }
        // SIMKL sign-out clears the shadow on the SIMKLAuth actor, which posts there. Main-actor action: hop first.
        .onReceive(NotificationCenter.default.publisher(for: SIMKLContinueWatchingShadow.changedNote)
            .receive(on: DispatchQueue.main)) { _ in
            traktContinueWatchingRevision &+= 1; seed()
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktHomeNextEpisodeProducer.changedNote)) { _ in
            traktContinueWatchingRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktPlaybackShadow.changedNote)) { _ in
            traktContinueWatchingRevision &+= 1
            seed()
            refreshTopPicks()
        }
    }

    /// Second pass: the release-calendar / meta-source triggers and the focus-settled hero trailer.
    private var homeChangeHandlers: some View {
        homeHistoryHandlers
        // A profile change or a same-size replacement can invalidate the entire release schedule.
        .onValueChange(of: ReleaseCalendarModel.scope(core, account, profiles)) { _ in refreshReleaseCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshReleaseCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshReleaseCalendar() }
        .onChange(of: account.isSignedIn) { refreshTopPicks() }
        .onChange(of: homeTaste.revision) { refreshHistorySuggestions() }
        .onChange(of: railPrefs.hidden) { refreshHistorySuggestions() }
        .onChange(of: becauseYouWatchedOwnerKey) { refreshTopPicks() }
        // StremioAccount deliberately suppresses true -> true isSignedIn publication during a same-slot
        // replacement. Email is published by the successful sign-in path, so observe that event directly.
        .onReceive(account.$email) { _ in refreshTopPicks() }
        .onReceive(MediaServerStore.shared.objectWillChange) { _ in
            Task { @MainActor in mediaServerRails.refresh() }
        }
        .onValueChange(of: MediaServerOwner.current) { _ in mediaServerRails.refresh() }
        // A same-slot credential replacement can retain the same email and isSignedIn=true. The
        // non-secret account-boundary generation is published by StremioAccount and is the refresh edge
        // for that replacement; CoreBridge rotates its settled binding before a history receipt is accepted.
        .onReceive(account.$credentialBoundaryGeneration) { _ in refreshTopPicks() }
        .onChange(of: core.addons.count) { refreshReleaseCalendar() }
        // Trakt disconnect: drop the watchlist rail immediately rather than waiting for the refresh window.
        .onReceive(NotificationCenter.default.publisher(for: TraktRailsModel.disconnectedNote)) { _ in traktRails.clear() }
        // SIMKL disconnect: same contract as Trakt above, drop the plan-to-watch rail now.
        .onReceive(NotificationCenter.default.publisher(for: SIMKLRailsModel.disconnectedNote)) { _ in simklRails.clear() }
        // A watchlist bookmark toggle feeds the Upcoming rails (refreshUpcoming folds it in), so rebuild them now.
        .onReceive(NotificationCenter.default.publisher(for: LibraryAutoAdd.watchlistChangedNote)) { _ in refreshReleaseCalendar() }
    }

    /// Third pass: For You and smart collections follow the profile's synced choices, and the interests
    /// picker is offered once per profile the first time its choices are known and still undecided.
    private var homeForYouHandlers: some View {
        homeChangeHandlers
        .recommendationNotice($recommendationNotice)
        .onAppear { engineGate.setOpen(engineOpen, announce: false) }
        .onChange(of: engineOpen) { _, open in engineGate.setOpen(open, announce: true) }
        .onChange(of: forYou.interests) { refreshForYou() }
        .onChange(of: forYou.collections) { refreshForYou() }
        .onChange(of: forYou.ready) { refreshForYou() }
        .onChange(of: forYou.profileID) { refreshForYou() }
        .onChange(of: isActive) { offerInterestsIfNeeded() }
        .onChange(of: presenter.request == nil) { offerInterestsIfNeeded() }
        .onChange(of: profiles.needsPicker) { offerInterestsIfNeeded() }
        .disablePosterTrailers(interestsPresentation != nil || continueWatchingRequestID != nil)
        .fullScreenCover(item: $interestsPresentation) { presentation in
            ForYouInterestsView(session: presentation.session, firstRun: presentation.firstRun) {
                if interestsPresentation?.id == presentation.id { interestsPresentation = nil }
            }
            .environmentObject(theme)
        }
    }

    private var forYouEnabled: Bool {
        forYou.ready && forYou.profileID == profiles.activeID && profiles.active?.isKids != true
    }

    /// Refetches only when the profile, interests or pinned rules change; library and Continue Watching
    /// changes just re-filter the rows already fetched.
    private func refreshForYou() {
        let owned = Set((continueWatching + libraryItems)
            .filter { !$0.id.isEmpty && $0.removed != true && $0.temp != true }.map(\.id))
        forYouRows.refresh(profileID: profiles.activeID, interests: forYou.interests, collections: [],
                           owned: owned, watched: WatchedIndex.shared.ids, enabled: forYouEnabled)
        offerInterestsIfNeeded()
    }

    private func offerInterestsIfNeeded() {
        // Only once a viewer is chosen ("Who's watching?" settled) and this profile's own choices have loaded:
        // before that the store reads nil interests, which looks undecided for every profile.
        guard isActive, interestsPresentation == nil, presenter.request == nil, forYouEnabled, !profiles.needsPicker,
              let profile = profiles.activeID, forYou.ready, forYou.profileID == profile,
              forYou.interests?.decided != true, !interestsOffered.contains(profile),
              let session = try? forYou.captureInterestsEdit() else { return }
        interestsOffered.insert(profile)
        interestsPresentation = ForYouInterestsPresentation(firstRun: true, session: session)
    }

    private func tuneInterests() {
        guard let session = try? forYou.captureInterestsEdit() else { return }
        interestsPresentation = ForYouInterestsPresentation(firstRun: false, session: session)
    }

    /// Rank only the authenticated rows in their current display order.
    private var homeSuggestions: HomeTaste.Visible {
        let top = topPicks.currentItems(profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey)
        let watched = becauseYouWatched.currentRail(profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey)
        guard !top.isEmpty || watched != nil else { return .init() }
        let interests = forYouEnabled && !railPrefs.isHidden(.forYou)
            ? forYouRows.currentInterestItems(profileID: profiles.activeID, interests: forYou.interests) : []
        return feedback.visibleSuggestions(homeTaste.visible(top: top, watched: watched, interests: interests,
                                 order: railPrefs.arrange(HomeRail.tvDefaultOrder)))
    }

    private func refreshTopPicks() {
        refreshForYou()
        // These independently owned rails do not require the engine-history recommendation receipt.
        // Keep their throttled refreshes live even while personalized history admission is settling.
        traktRails.refresh()
        simklRails.refresh()
        mediaServerRails.refresh()
        refreshHistorySuggestions()
    }

    private func refreshHistorySuggestions() {
        guard homeTaste.permit(.topPicks, profile: profiles.activeID) != nil ||
              homeTaste.permit(.becauseYouWatched, profile: profiles.activeID) != nil else {
            topPicks.clear()
            becauseYouWatched.clear()
            return
        }
        let usesEngineHistory = profiles.activeUsesEngineHistory
        let activeKeychainAccount = profiles.activeKeychainAccount
        let historySnapshot = becauseYouWatchedHistorySnapshot
        if usesEngineHistory {
            // A selected B profile may coexist briefly with engine A while authentication settles. Do
            // not even hand A's arrays to a personalized recommender; retire both personalized rails now.
            guard let owner = historySnapshot.owner,
                  owner.profileID == profiles.activeID,
                  owner.keychainAccount == activeKeychainAccount else {
                topPicks.clear()
                becauseYouWatched.retireForUnsettledHistory(
                    profileID: profiles.activeID,
                    ownerKey: becauseYouWatchedOwnerKey,
                    historySnapshot: historySnapshot
                )
                return
            }
        }

        let localHistory: [CoreCWItem]
        let localLibrary: [CoreCWItem]
        if !usesEngineHistory {
            localHistory = profiles.cwItems
            localLibrary = profiles.libraryItems
        } else if core.settledActiveAccountBinding() != nil {
            localHistory = core.continueWatching
            localLibrary = core.library?.catalog ?? []
        } else {
            // A local VortX account's resident engine may still contain another owner's rows. Only
            // consume the values carried by its current source-owned receipt, never that resident union.
            guard let source = core.acceptedLocalRecommendationHistory(),
                  source.receipt.owner == historySnapshot.owner else {
                topPicks.clear()
                becauseYouWatched.retireForUnsettledHistory(
                    profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey,
                    historySnapshot: historySnapshot
                )
                return
            }
            localHistory = source.continueWatching
            localLibrary = source.library
        }
        becauseYouWatched.refresh(
            profileID: profiles.activeID,
            cw: localHistory,
            library: localLibrary,
            ownerKey: becauseYouWatchedOwnerKey,
            usesEngineHistory: usesEngineHistory,
            activeKeychainAccount: activeKeychainAccount,
            historySnapshot: historySnapshot
        )   // "Because you watched <title>" rail; no-ops on an unchanged seed set
        if becauseYouWatched.historyInputReady {
            topPicks.refresh(profileID: profiles.activeID, cw: localHistory, library: localLibrary, ownerKey: becauseYouWatchedOwnerKey)
        } else {
            topPicks.clear()
        }
    }

    private func refreshReleaseCalendar() {
        releaseCalendar.refreshUpcoming(core: core, account: account, profiles: profiles)
    }

    private var canSeedHero: Bool { engineOpen && scenePhase == .active && !profiles.needsPicker }

    private var localHeroHistory: [CoreCWItem] {
        let history = core.usesNativeProfileState || profiles.activeUsesEngineHistory ? core.continueWatching : profiles.cwItems
        return history.filter { !LiveGuideChannel.isLinearType($0.type) }
    }

    /// The first item can predate its profile grant. Retry with the current viewer's data
    /// without replacing a focused title or restarting prefetch and Top Shelf work.
    private func seedHeroIfEmpty() {
        guard canSeedHero else { return }
        focusModel.seedIfEmpty(localHeroHistory.first?.focusedHero
                               ?? visibleHomeRows.first(where: { !$0.items.isEmpty })?.items.first?.focusedHero)
    }

    private func seed() {
        seedHeroIfEmpty()
        if !rendering.lightweight { focusModel.warm(localHeroHistory.map(\.focusedHero)) }
        // Mirror Continue Watching onto the tvOS Home screen's Top Shelf. Hooked HERE because `seed()`
        // is already the point every input the shelf cares about converges on: it runs on appear and on
        // each of the Continue Watching / overlay-profile-history / active-profile changes, so the shelf
        // tracks the rail (including a profile switch, which must swap whose titles are on show, and a
        // sign-out, which must clear them). The writer resolves the profile-aware history itself and the
        // store diffs content, so an unchanged re-seed writes nothing and wakes no extension. The For You
        // titles are offered first, so the publication sees this profile's offer and never another's.
        offerShelfRecommendations(rows: forYouRows.interestRows)
        TopShelfSnapshotWriter.publishCurrent()
    }

    /// Offers the Top Shelf the For You titles Home shows, for the active profile, and publishes nothing.
    ///
    /// Only the interest rows go: never Top Picks, Because You Watched, a watchlist or a smart collection. The
    /// rows count only when they were produced for this profile, its interests and today, and they go as raw
    /// candidates, row by row in turn, so one interest does not fill the shelf; the writer filters them again
    /// on every publication. Until this profile's titles are there the offer is pending, which lets the writer
    /// use what it retained from an earlier launch; a profile with For You on and no interests answers with none.
    private func offerShelfRecommendations(rows: [ForYouRowsModel.Row]) {
        let titles = forYouRows.interestRowItems(from: rows, profileID: profiles.activeID, interests: forYou.interests)
        let candidates = TopShelfPlan.roundRobin(titles.map { (row: [MetaPreview]) -> [TopShelfPlan.RecommendationCandidate] in
            row.map { (preview: MetaPreview) -> TopShelfPlan.RecommendationCandidate in Self.shelfCandidate(preview) }
        })
        let plan = forYou.interests.map { (interests: ForYouInterests) -> [ForYouRowPlan] in ForYouQuery.plan(interests) } ?? []
        let settled = !candidates.isEmpty || (forYouEnabled && plan.isEmpty)
        TopShelfSnapshotWriter.offerRecommendations(profileID: profiles.activeID,
                                                    forYou: settled ? .answered(candidates) : .pending)
    }

    /// A For You title as a raw shelf candidate. Its only wide art is the backdrop that came with it on its own
    /// route, read from memory with no request; it has no summary, genre or release information of its own.
    nonisolated private static func shelfCandidate(_ preview: MetaPreview) -> TopShelfPlan.RecommendationCandidate {
        TopShelfPlan.RecommendationCandidate(id: preview.id, type: preview.type, title: preview.name, poster: preview.poster,
                                             background: TMDBClient.wideArtHint(for: preview.id), summary: nil,
                                             genre: nil, releaseInfo: nil)
    }

    /// Action-time resident pool from visible recommendations, then add-on catalogs. Private
    /// Continue Watching, hidden sections, upcoming rails and network fetching stay out of the pick.
    private func homeSurpriseCandidates() -> HomeSurprisePool {
        var pool = HomeSurprisePool()
        if !railPrefs.isHidden(.forYou), forYouEnabled {
            pool.recommendations += visibleInterests.flatMap(\.items).map(HomeSurpriseItem.init)
        }
        if profiles.active?.isKids != true, !railPrefs.isHidden(.topPicks) {
            pool.recommendations += homeSuggestions.top.map(HomeSurpriseItem.init)
        }
        if !railPrefs.isHidden(.addonCatalogs) {
            // Re-apply current visibility at action time: preference changes may precede the
            // coalesced board publication. allCatalogs retains disabled/tombstone admission.
            let allowed = Set(core.allCatalogs.map(\.key)).subtracting(CatalogPrefsStore.hidden())
            pool.catalogs = visibleHomeRows.filter { allowed.contains($0.id) }
                .flatMap(\.items).map(HomeSurpriseItem.init)
        }
        // The random choice is generated too. Leave the normal catalog rows untouched.
        guard let mask = feedback.mask else { return HomeSurprisePool() }
        pool.catalogs.removeAll { !mask.allows(type: $0.type, id: $0.id) }
        return pool
    }

    private var reelEnabled: Bool {
        isActive && homeContentVisible && scenePhase == .active && continueWatchingRequestID == nil
            && interestsPresentation == nil && !reduceMotion
    }

    /// What Home moves on to by itself: what this viewer is watching, what is trending and what is new. Without such
    /// a catalogue on Home, the recommendations and the other catalogues take their place.
    private func reelTitles() -> [[FocusedHero]] {
        let pool = homeSurpriseCandidates()
        let watching = localHeroHistory.map(\.focusedHero).filter { $0.allowsUltraHD == true }
        // The pool has passed every filter. A row only tells what kind of titles it holds.
        let allowed = Set(pool.catalogs.map { $0.type + ":" + $0.id })
        func titles(_ kind: HomeReel.Kind) -> [FocusedHero] {
            visibleHomeRows.filter { row in
                let catalog = row.id.split(separator: "|").last.map(String.init) ?? ""
                return HomeReel.kind(title: row.title, catalog: catalog, localized: AddonTerms.localize) == kind
            }.flatMap(\.items).map(HomeSurpriseItem.init).filter { allowed.contains($0.type + ":" + $0.id) }.compactMap(\.reelHero)
        }
        let trending = titles(.trending), new = titles(.new)
        if !trending.isEmpty || !new.isEmpty { return [watching, trending, new] }
        return [watching, pool.recommendations.compactMap(\.reelHero), pool.catalogs.compactMap(\.reelHero)]
    }

    /// Render one reorderable Home section. Each case is the section's ORIGINAL view, unchanged, moved behind
    /// a stable `HomeRail` key so `HomeRailPreferences` can order + hide it. Continue Watching is pinned
    /// separately (above), so it has no case here. Every internal gate (empty checks, `showCollectionsHub`,
    /// pagination) still applies, so a not-hidden section in default order is byte-identical to today.
    @ViewBuilder
    private func homeSection(_ section: HomeRail, watchHistory: HomeWatchHistory) -> some View {
        switch section {
        case .forYou:
            // Rows built from the profile's stated interests, each labelled with its reason. Never on a
            // kids profile, and never before this profile's saved choices are known on this device.
            if forYouEnabled {
                ForYouHomeSectionTV(rows: watchHistory.interestRows(visibleInterests), showInvite: forYou.interests?.isEmpty ?? true,
                                    focusModel: focusModel, watchHistory: watchHistory,
                                    onTune: { tuneInterests() })
                    .environment(\.recommendationActions, recommendationActions)
            }
        case .smartCollections:
            if forYouEnabled {
                CurationCollectionsHome(resolved: .init(interests: forYouRows.interestRows.flatMap(\.items)))
            }
        case .collectionsHub:
            // Collections hub (Discover cards, Streaming-service tiles, Genre tiles). Each tile opens a
            // sub-catalog browse grid. Needs a TMDB key; hidden without one.
            if showCollectionsHub, CollectionsHubModel.isAvailable {
                CurationDefaultsHomeShelf()
                TVCollectionsHub(model: collectionsHub)
            }
        case .topPicks:
            // Local recommendations seeded from this profile's recent watch history (#0.3.9).
            let picks = watchHistory.visible(homeSuggestions.top)
            if !picks.isEmpty {
                TopPicksRow(items: picks, focusModel: focusModel, watchHistory: watchHistory)
                    .environment(\.recommendationActions, recommendationActions)
            }
        case .becauseYouWatched:
            // "Because you watched <title>": recommendations named after the most recent seed.
            if let rail = homeSuggestions.watched {
                let items = watchHistory.visible(rail.items)
                if !items.isEmpty {
                    StreamingRow(title: rail.title, items: items, focusModel: focusModel, watchHistory: watchHistory)
                        .environment(\.recommendationActions, recommendationActions)
                }
            }
        case .traktWatchlist:
            // Trakt watchlist as a client-side rail. Zero engine writes; dormant with empty creds.
            if !traktRails.items.isEmpty {
                ExternalWatchlistRow(eyebrow: String(localized: "From Trakt"),
                                     title: String(localized: "Trakt Watchlist"),
                                     items: traktRails.items, focusModel: focusModel)
            }
        case .simklWatchlist:
            // SIMKL plan-to-watch as a client-side rail. Zero engine writes; dormant with empty creds.
            // The read-back half of SIMKL: before this the app only ever PUSHED to SIMKL and showed the
            // user nothing back.
            if !simklRails.items.isEmpty {
                ExternalWatchlistRow(eyebrow: String(localized: "From SIMKL"),
                                     title: String(localized: "SIMKL Watchlist"),
                                     items: simklRails.items, focusModel: focusModel)
            }
        case .mediaServers:
            // "Recently added on <server>": client-side rails from the user's own Plex/Jellyfin/Emby servers.
            ServerLibraryLinks()
                .padding(.horizontal, Theme.Space.screenInset)
            ForEach(mediaServerRails.notices) { notice in
                Text("\(notice.name) · \(notice.state.message)").font(Theme.Typography.label)
            }
            ForEach(mediaServerRails.rails) { rail in
                StreamingRow(title: rail.title, items: rail.items, focusModel: focusModel, serverRowID: rail.id)
                    .environment(\.sourceFocusVisible, false)
                    .environment(\.homeTrailerFocus, nil)
            }
        case .importedLists:
            // Imported lists (Integrations -> Import a list): each imported public list paints as its own row.
            ForEach(imported.catalogs) { catalog in
                let items = watchHistory.visible(catalog.previews)
                if !items.isEmpty {
                    StreamingRow(title: catalog.title, items: items, focusModel: focusModel, watchHistory: watchHistory)
                }
            }
        case .upcomingEpisodes:
            // "Upcoming Episodes": next-airing episode of each library series within 45 days, soonest first.
            if releaseCalendar.isCurrent, !releaseCalendar.visibleEpisodes.isEmpty {
                UpcomingEpisodesRow(items: releaseCalendar.visibleEpisodes, calendar: releaseCalendar, focusModel: focusModel)
            }
        case .upcomingMovies:
            // "Upcoming Movies": library movies with a future release date in the next 45 days.
            if releaseCalendar.isCurrent, !releaseCalendar.visibleMovies.isEmpty {
                upcomingMoviesSection
            }
        case .addonCatalogs:
            HomeCatalogueRows(presentation: cataloguePresentation, isActive: isActive, watchHistory: watchHistory,
                              watchRequest: homeWatchSnapshot?.request, onRelease: { route in
                continueWatchingRequestID = nil
                resumeHoardTask?.cancel()
                resumeHoardTask = nil
                homeSurpriseRoute = route
            }) { row, projected, needsPage in
                boardSection(row, projected: projected, needsPage: needsPage, watchHistory: watchHistory)
            }
            .environment(\.homeGenreHistory, watchHistory)
        case .editorialCollections:
            // No editorial rails on tvOS (iOS-only); never in tvDefaultOrder, so this never renders.
            EmptyView()
        }
    }

    private func recentlyWatchedRail(_ entries: [HomeWatchHistory.Recent], snapshot: HomeWatchSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: String(localized: "Recently Watched"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(entries, id: \.homeFocusID) { item in
                        PosterCard(title: item.name, poster: nil, type: item.type, id: item.id,
                                   privateArtwork: true, serverTitleOnly: true,
                                   onDetails: {
                                       guard let route = snapshot.detail(for: item) else { return }
                                       continueWatchingRequestID = nil
                                       resumeHoardTask?.cancel()
                                       resumeHoardTask = nil
                                       homeSurpriseRoute = route
                                   })
                            .accessibilityLabel(Text(verbatim: item.name.addonDisplayText))
                            .accessibilityHint("Opens details")
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Upcoming Movies" rail (extracted from the body so the section switch stays small).
    private var upcomingMoviesSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                RailHeader(eyebrow: String(localized: "Coming soon"), title: String(localized: "Upcoming Movies"))
                Spacer()
                UpcomingCalendarLink(model: releaseCalendar).padding(.trailing, Theme.Space.screenEdge)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(releaseCalendar.visibleMovies) { m in
                        VStack(alignment: .leading, spacing: 6) {
                            PosterCard(title: m.name, poster: m.poster, type: "movie", id: m.id, menu: .catalog,
                                       onFocus: { focusModel.focus(FocusedHero(id: m.id, type: "movie", title: m.name,
                                                                               backdrop: m.poster, metaLine: m.releaseDateLabel,
                                                                               overview: nil, genreLine: nil)) })
                            Text(m.releaseDateLabel).font(Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.lg)
            }
        }
    }

    /// One engine board catalog section (rail or poster-wall), with the vertical board-widening trigger on
    /// the LAST populated section. Unchanged from the previous inline `ForEach(core.boardRows)` body; see the
    /// long note there (kept below) for why the `.onAppear` sits at the section level for both layouts.
    @ViewBuilder
    private func boardSection(_ row: CoreBoardRow, projected: [CoreMeta]?, needsPage: Bool,
                              watchHistory: HomeWatchHistory) -> some View {
        let history = LiveTypes.contains(row.type) ? HomeWatchHistory() : watchHistory
        let cards = projected ?? history.visible(row.items)
        Group {
            if !cards.isEmpty || row.pageFailed {
                if LiveGuideChannel.isLinearType(row.type) {
                    LiveStationShelf(source: .provider(row.id), active: isActive,
                                     loadMore: { core.loadBoardRowNextPage(row) }) { liveStation = $0 }
                    if row.pageFailed {
                        Button { core.loadBoardRowNextPage(row, retry: true) } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    }
                } else if catalogPrefs.homeLayout == .wall {
                    CoreCatalogWallSection(row: row, focusModel: focusModel, cards: cards, watchHistory: history)
                } else {
                    CoreCatalogRowView(row: row, focusModel: focusModel, cards: cards, watchHistory: history)
                }
            }
        }
        // Vertical board widening (mirrors iOS Home): when the LAST populated board section appears, load the
        // next window of Home catalogs. At the SECTION level so it fires in BOTH the rail and wall layouts;
        // repeats are gated inside CoreBridge.loadBoardNextPage (boardHasNextPage + boardPageInFlight).
        .onAppear {
            if !cards.isEmpty || row.pageFailed, !cataloguePresentation.customised, row.id == core.boardRows.last?.id {
                core.loadBoardNextPage()
            }
        }
        if needsPage || history.needsPageControl(row.items) {
            HomeWatchPageControl(row: row, lastBoardRow: cards.isEmpty && !row.pageFailed
                && !cataloguePresentation.customised && row.id == core.boardRows.last?.id, owner: homeLayout.owner)
        }
    }

    /// The brand lockup: serif "Vort" + the gold vortex mark as the "X" (the mark follows the theme accent).
    /// The old trailing "Customize Home" control was removed (INS-260722-02): it lived inside this header,
    /// which is drawn as a `.topLeading` overlay that `.ignoresSafeArea()`, so it sat outside every
    /// focusable container and the tvOS focus engine could never route the remote to it (a dead,
    /// unfocusable affordance). The Home rows editor now lives as a focusable row under
    /// Settings > Appearance ("Customize Home"), reached through the normal tvOS navigation model.
    private var header: some View {
        VortXWordmark(fontSize: 42)
            .padding(.horizontal, Theme.Space.screenEdge)
    }
}

private enum TVHomePartyActivationKey: EnvironmentKey {
    static let defaultValue: Binding<UUID>? = nil
}

extension EnvironmentValues {
    var tvHomePartyActivation: Binding<UUID>? {
        get { self[TVHomePartyActivationKey.self] }
        set { self[TVHomePartyActivationKey.self] = newValue }
    }
}

/// Keep both actions together in the scrolling area. The shell owns the invite presentation.
private struct TVHomeActions: View {
    let isActive: Bool
    let candidates: () -> HomeSurprisePool
    let onOpen: (HomeSurpriseRoute) -> Void
    @Environment(\.tvHomePartyActivation) private var activation
    @ObservedObject private var lobby = WatchPartyLobby.shared

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            if isActive, lobby.eligible, let activation {
                Button { activation.wrappedValue = UUID() } label: {
                    Label("Watch Party", systemImage: "person.2.fill")
                }
                .buttonStyle(ChipButtonStyle(selected: lobby.connected, profileTinted: true))
                .fixedSize()
                .accessibilityHint("Start or join a party, or return to your room")
            }
            HomeCatalogueEditorLink()
            HomeSurpriseButton(isActive: isActive, candidates: candidates, onOpen: onOpen)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.screenEdge)
        // The stack gap and the two insets clear the 50-point fade above the first row.
        .padding(.top, Theme.Space.sm)
        .focusSection()
    }
}

/// What Home hands the Top Shelf as it changes, kept out of Home's own handler chains, which already sit at the
/// type checker's budget.
///
/// - The For You rows: `.onChange` runs after the new rows are stored and is handed those rows, which go to the
///   offer as they are. A published projection would deliver each value before it is stored, so its last row
///   would never be offered. The shelf is published after every offer, once the rows stop changing: they arrive
///   one at a time, and only the last of a burst is written.
/// - The active profile's PIN and Kids state: a PIN added, changed or removed, or a profile made Kids or not,
///   changes what the shelf may show, so it is published at once rather than at the next re-seed.
private struct TopShelfHandoff: ViewModifier {
    @ObservedObject var forYouRows: ForYouRowsModel
    @EnvironmentObject private var profiles: ProfileStore
    let offer: @MainActor ([ForYouRowsModel.Row]) -> Void

    /// The parts of the active profile the shelf's gate reads that Home does not already re-seed on.
    private struct ProfileLock: Equatable {
        let pin: String?
        let isKids: Bool
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: forYouRows.interestRows) { (_: [ForYouRowsModel.Row], rows: [ForYouRowsModel.Row]) in
                offer(rows)
                TopShelfSnapshotWriter.publishAfterForYouSettles()
            }
            .onChange(of: ProfileLock(pin: profiles.active?.pin, isKids: profiles.active?.isKids == true)) {
                TopShelfSnapshotWriter.publishCurrent()
            }
    }
}

/// The HOME featured-hero trailer driver (#44): plays the focused catalog item's trailer behind
/// the hero art, but only once focus has SETTLED on that item for ~3s. The 3s debounce is the whole point:
/// scrolling catalog-to-catalog must never fire a ytdl request, so the timer is re-armed on every focus
/// change and only the item the user actually lands on resolves a trailer. The trailer is torn down the
/// instant focus moves (the settled item clears), so the embedded server is
/// hit at most once per settled item, never on every rotation.
///
/// YouTube trailers resolve to the native `{serverBase}/yt/{id}` full-trailer resolver (the SAME path the
/// Trailer button plays; `StremioServer.trailerResolverBase` picks the in-process route on full builds and
/// the public `trailer.vortx.tv/yt` resolver on Lite, so Lite plays hero trailers too). The retired R2
/// `/clip` snippet is gone (owner directive). A resolve miss 404s into the player's still-backdrop fallback.
/// Home's focus-driven models, owned without HomeView observing them. A focus move re-renders only the
/// hero backdrop and the trailer layer, which observe these themselves, never the rails below.
@MainActor final class HomeFocusModels: ObservableObject {
    let focus = FocusedItemModel()
    let trailer = HomeHeroTrailerModel()
    let liveFocus = TrailerFocus()
    let reel = HomeReel()

    init() {
        // Drive the focus-settled hero trailer (#44): every hero change re-arms the focus debounce and tears
        // down the current trailer, so scrolling catalog-to-catalog never loads a clip.
        focus.onHeroIDChange = { [weak trailer] hero in trailer?.focusChanged(to: hero) }
        liveFocus.onChange = { [weak trailer] seat in trailer?.updateFocus(seat) }
        trailer.showsSeed = { [weak focus] in focus?.showsSeed == true }
        // The expanded preview is itself a presented screen.
        trailer.dialogIsOpen = { [weak liveFocus] in liveFocus?.held != true && Self.dialogIsOpen() }
        trailer.showsReel = { [weak focus] in focus?.showsReel == true }
        trailer.isRolling = { [weak reel] in reel?.isRolling == true }
        reel.shown = { [weak focus] in focus?.hero }
        reel.show = { [weak focus] in focus?.present($0) }
        reel.mayMove = { [weak trailer] in trailer?.dialogIsOpen() != true }
        reel.prepare = { [weak focus, weak trailer] hero in
            focus?.warm([hero])
            guard !ConnectivityMonitor.shared.networkUse.pausesAutomaticTrailers,
                  let preview = await trailer?.prepare(hero, selection: .chosen()) else { return .none }
            if preview.clip != nil || preview.request?.directURL != nil { return .whole }
            guard let clip = preview.request?.youTubeID else { return .none }
            // Kept for the moment this title is shown.
            _ = await YouTubeDirectResolver.resolve(videoID: clip, maxHeight: 1080)
            return .short
        }
    }

    /// A sheet, alert or menu over Home. A pushed page is not one, and already stops the preview by itself.
    private static func dialogIsOpen() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        func covered(_ controller: UIViewController) -> Bool {
            controller.presentedViewController != nil
                || controller.children.contains { $0.viewIfLoaded?.window != nil && covered($0) }
        }
        return windows.first(where: \.isKeyWindow)?.rootViewController.map(covered) ?? false
    }
}

private struct HomeTrailerWithheldKey: FocusedValueKey {
    typealias Value = Bool
}

private extension FocusedValues {
    var homeTrailerWithheld: Bool? {
        get { self[HomeTrailerWithheldKey.self] }
        set { self[HomeTrailerWithheldKey.self] = newValue }
    }
}

private extension View {
    /// For rows that draw their own cards (live, tracker, releases, collections): nothing previews while the
    /// remote is on one. A public poster inside such a row still reports its own title.
    func withholdsHomeTrailer() -> some View { focusedValue(\.homeTrailerWithheld, true) }
}

/// The hero's ambient trailer, observing the trailer model itself so a resolved or cleared clip re-renders
/// only this layer.
private struct HomeHeroTrailerLayer: View {
    @Environment(\.ambientShowing) private var ambientShowing
    @ObservedObject var model: HomeHeroTrailerModel
    @ObservedObject private var stationPrivacy = LiveStationPrivacy.shared
    @AppStorage(BrowseRendering.delayKey) private var delay = "auto"
    @EnvironmentObject private var presenter: PlayerPresenter
    @FocusedValue(\.homeTrailerWithheld) private var rowWithholds
    @State private var moving = false
    @State private var audible = false
    let focus: TrailerFocus
    let enabled: Bool
    @ObservedObject var reel: HomeReel

    private var presentation: UUID? {
        enabled && !ambientShowing && presenter.request == nil ? presenter.requestGeneration : nil
    }

    var body: some View {
        ZStack {
            if let presentation, let hero = model.settledHero(for: presentation), model.sourceStillCurrent() {
                TrailerAutoplayView(metaID: hero.id, type: hero.type, fetchDefault: { selection in
                    await model.fetchTrailer(for: hero, generation: presentation, selection: selection)
                }, stillFocused: {
                    model.settledHero(for: presentation) == hero && model.sourceStillCurrent()
                }, onEnd: { whole in reel.trailerEnded(whole ? .finished : .unavailable) })
                .id(presentation)
                .ignoresSafeArea()
            }
        }
        .onAppear {
            model.updateTiming(TrailerTiming(delay))
            model.updatePresentation(presenter, generation: presentation)
        }
        .onChange(of: presentation) { _, generation in
            model.updatePresentation(presenter, generation: generation)
        }
        .onChange(of: stationPrivacy.revision) { _, _ in model.privacyChanged() }
        .onChange(of: delay) { _, choice in model.updateTiming(TrailerTiming(choice)) }
        .onChange(of: rowWithholds == true, initial: true) { _, active in focus.withhold(active) }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { _ in
            model.focusMoved()
        }
        .onPreferenceChange(TrailerBackdropMovingKey.self) { [binding = $moving] in binding.wrappedValue = $0 }
        .onPreferenceChange(TrailerBackdropPlayingKey.self) { [binding = $audible] in binding.wrappedValue = $0 }
        .onChange(of: [moving, audible]) { model.noteReveal(moving: moving, audible: audible) }
        .onChange(of: moving) { reel.trailerMoves(moving) }
        .preference(key: TrailerContinuesKey.self, value: reel.isRolling)
        .onDisappear { model.updatePresentation(presenter, generation: nil) }
    }
}

@MainActor final class HomeHeroTrailerModel: ObservableObject {
    /// The settled item owns the entire preview, including the metadata lookup.
    @Published private var settled: FocusedHero?

    enum Block: String {
        case noTitle = "no-title", noFocus = "no-focus", mismatch, hidden = "private", covered, presenter
    }

    /// Home fills these in. Without a focused card, only the title Home picked itself may preview.
    var showsSeed: () -> Bool = { false }
    var dialogIsOpen: () -> Bool = { false }
    /// Home moved on to this title by itself, whatever card still holds the remote.
    var showsReel: () -> Bool = { false }
    /// One trailer follows another, so there is no focus to wait for.
    var isRolling: () -> Bool = { false }
    private var settling: Duration { showsReel() && isRolling() ? .zero : timing.beforeRequest(homeTV: true) }
    private var seat = TrailerFocus.Seat.resting
    /// The player takes the remote from a public poster and nothing hands it back, so that title may rest too.
    private var playedPoster: TrailerFocus.Title?
    private var lastNote: String?
    private var timing = TrailerTiming("auto")
    private let timer: MainQueueTimer.Start

    init(timer: @escaping MainQueueTimer.Start = MainQueueTimer.start) {
        self.timer = timer
    }

    func updateTiming(_ choice: TrailerTiming) {
        guard timing != choice else { return }
        timing = choice
        restartPreview()
    }

    func updateFocus(_ next: TrailerFocus.Seat) {
        guard seat != next else { return }
        // A poster in a row that reports itself leaves in two steps while the player opens: first the row, then nothing.
        if presenter?.request == nil {
            playedPoster = nil
        } else if case .poster(let title) = seat {
            playedPoster = title
        }
        seat = next
        if case .poster = next { VXProbe.log("trailer", "home poster focused enabled=\(presentationGeneration != nil)") }
        restartPreview()
    }

    /// A dialog takes the remote without telling a card, so a resting preview checks again when focus moves.
    func focusMoved() {
        if settled != nil, seat == .resting || showsReel(), dialogIsOpen() { restartPreview() }
    }

    /// Names no title, and only a change.
    private func note(_ line: String) {
        guard line != lastNote else { return }
        lastNote = line
        VXProbe.log("trailer", line)
    }

    private func note(blocked reason: Block) { note("home preview blocked reason=\(reason.rawValue)") }

    /// A settled title is not yet a picture. This follows the moving clip itself, and whether it is audible.
    func noteReveal(moving: Bool, audible: Bool) {
        if moving { note("home preview revealed sound=\(audible)") }
    }

    private var pending: DispatchWorkItem?
    private var focusedHero: FocusedHero?
    private weak var presenter: PlayerPresenter?
    private var presentationGeneration: UUID?
    private var resolvedSources: (title: PosterTrailer, endpoints: [URL], revision: UUID, shelfTicket: UUID?)?

    func sourceStillCurrent() -> Bool {
        guard let resolvedSources else { return true }
        return resolvedSources.revision == LiveStationPrivacy.shared.revision &&
            PosterTrailerSession.sources(resolvedSources.title) == resolvedSources.endpoints
    }

    /// Focus settled on (or moved to) an item. Tear down any current trailer immediately, then arm the
    /// settle timer; if focus moves again before it fires the timer is cancelled, so no request is made.
    /// `hero == nil` (focus left the rails) just tears down.
    func focusChanged(to hero: FocusedHero?) {
        guard hero?.id != focusedHero?.id || hero?.type != focusedHero?.type else { return }
        focusedHero = hero
        restartPreview()
    }

    /// A hidden Home keeps its settled focus, but stops the debounce and all associated resolution.
    /// A new presentation generation may resume only the title that is still focused.
    func updatePresentation(_ presenter: PlayerPresenter, generation: UUID?) {
        guard self.presenter !== presenter || presentationGeneration != generation else { return }
        self.presenter = presenter
        presentationGeneration = generation
        VXProbe.log("trailer", "home enabled=\(generation != nil)")
        restartPreview()
    }

    func privacyChanged() {
        prepared = []
        // Revoke the captured endpoints immediately. A still-focused poster must pass
        // a fresh debounce, profile check and provider lookup after a policy change.
        restartPreview()
    }

    func settledHero(for generation: UUID) -> FocusedHero? {
        presentationGeneration == generation ? settled : nil
    }

    private func restartPreview() {
        if let ticket = resolvedSources?.shelfTicket { TopShelfPreviews.cancel(ticket) }
        resolvedSources = nil
        pending?.cancel()
        pending = nil
        if settled != nil { settled = nil }
        guard let generation = presentationGeneration else {
            note(blocked: presenter?.request == nil ? .covered : .presenter)
            return
        }
        guard let hero = focusedHero else { return note(blocked: .noTitle) }
        if block(hero, generation: generation) == nil {
            note("home preview armed origin=\(origin) delay=\(settling.components.seconds)")
        }
        wait(settling, for: hero, generation: generation)
    }

    private func wait(_ delay: Duration, for hero: FocusedHero, generation: UUID) {
        let started = ContinuousClock.now
        pending = timer(delay) { [weak self] in
            guard let self else { return }
            if let block = self.block(hero, generation: generation) {
                self.note(blocked: block)
                // Closing a dialog reports nothing, so look again after another full delay, and never without one.
                if block == .covered {
                    self.wait(max(self.timing.beforeRequest(homeTV: true), .seconds(1)), for: hero, generation: generation)
                }
                return
            }
            let waited = String(format: "%.2f", (ContinuousClock.now - started) / .seconds(1))
            self.note("home poster settled origin=\(self.origin) waited=\(waited)")
            self.settled = hero
        }
    }

    private var origin: String { showsReel() ? "reel" : seat == .resting ? "resting" : "poster" }

    private func block(_ hero: FocusedHero, generation: UUID) -> Block? {
        guard focusedHero?.id == hero.id, focusedHero?.type == hero.type else { return .noTitle }
        guard presentationGeneration == generation,
              presenter?.request == nil && presenter?.requestGeneration == generation else { return .presenter }
        let title = TrailerFocus.Title(id: hero.id, type: hero.type)
        if showsReel() { return dialogIsOpen() ? .covered : nil }
        switch seat {
        case .poster(let focused): return focused == title ? nil : .mismatch
        case .withheld: return .hidden
        case .resting:
            guard showsSeed() || playedPoster == title else { return .noFocus }
            return dialogIsOpen() ? .covered : nil
        }
    }

    private func mayResolve(_ hero: FocusedHero, generation: UUID) -> Bool {
        !Task.isCancelled && block(hero, generation: generation) == nil
    }

    /// The same live registry and title admission as the explicit poster action. An IMDb id alone grants no
    /// provider access, and a change of viewer, privacy or provider ends it.
    private func admission(of title: PosterTrailer, sources: [URL],
                           wanted: @escaping @MainActor @Sendable () -> Bool) -> @MainActor @Sendable () -> Bool {
        let owner = PlaybackMutationTarget.capture(core: .shared)
        let revision = LiveStationPrivacy.shared.revision
        return {
            revision == LiveStationPrivacy.shared.revision && wanted()
                && owner.stillOwnsCurrentContext(core: .shared) && PosterTrailerSession.permitted(.shared)
                && PosterTrailerSession.sources(title) == sources
        }
    }

    private struct Prepared {
        let title: PosterTrailer
        let selection: TrailerAutoplay
        let preview: PosterTrailer.Preview
        let isCurrent: @MainActor @Sendable () -> Bool
    }
    private var prepared: [Prepared] = []

    /// Looks a title up while another one is on the page. Nothing is shown or offered from here.
    func prepare(_ hero: FocusedHero, selection: TrailerAutoplay) async -> PosterTrailer.Preview? {
        guard let generation = presentationGeneration,
              let title = PosterTrailer(type: hero.type, id: hero.id, title: hero.title) else { return nil }
        let sources = PosterTrailerSession.sources(title)
        let isCurrent = admission(of: title, sources: sources) { true }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.presentationGeneration == generation && isCurrent()
        }
        guard let preview = await title.preview(sources: sources, selection: selection, current: current),
              !Task.isCancelled, current() else { return nil }
        prepared = prepared.filter { $0.title != title }.suffix(5)
            + [Prepared(title: title, selection: selection, preview: preview, isCurrent: isCurrent)]
        return preview
    }

    /// Preserve the Home cache policy and stop at the first match.
    func fetchTrailer(for hero: FocusedHero, generation: UUID, selection: TrailerAutoplay = .init()) async -> PosterTrailer.Preview? {
        guard let title = PosterTrailer(type: hero.type, id: hero.id, title: hero.title),
              mayResolve(hero, generation: generation) else { return nil }
        let sources = PosterTrailerSession.sources(title)
        let revision = LiveStationPrivacy.shared.revision
        let current = admission(of: title, sources: sources) { [weak self] in
            self?.mayResolve(hero, generation: generation) == true
        }
        let ready = prepared.first { $0.title == title && $0.selection == selection && $0.isCurrent() }
        prepared.removeAll { $0.title == title }
        VXProbe.log("trailer", "home lookup providers=\(sources.count) prepared=\(ready != nil)")
        var found = ready?.preview
        if found == nil { found = await title.preview(sources: sources, selection: selection, current: current) }
        guard let found, current() else {
            if !Task.isCancelled { VXProbe.log("trailer", "home lookup result=\(current() ? "unavailable" : "retired")") }
            return nil
        }
        // The shelf holds a provider's own file, never one of the public pages.
        let ticket = found.request.flatMap { TopShelfPreviews.offer($0, for: title, sources: sources, stillFocused: current) }
        resolvedSources = (title, sources, revision, ticket)
        return found
    }
}

private extension HomeSurpriseItem {
    /// Only with wide art, because a portrait poster does not fill the screen.
    var reelHero: FocusedHero? {
        guard PosterTrailer(type: type, id: id, title: name) != nil,
              let art = background ?? TMDBClient.wideArtHint(for: id) ?? metahubBackground(for: id) else { return nil }
        return FocusedHero(id: id, type: type, title: name, backdrop: art,
                           metaLine: [releaseInfo ?? "", type.capitalized].filter { !$0.isEmpty }.joined(separator: "  ·  "),
                           overview: nil, genreLine: nil, logo: logo, allowsUltraHD: true)
    }
}

/// Eyebrow kicker + section title, the shared header for every rail.
struct RailHeader: View {
    var eyebrow: String? = nil
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let eyebrow { Text(verbatim: eyebrow.addonDisplayText).eyebrowStyle() }
            Text(verbatim: title.addonDisplayText).sectionTitleStyle()
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }
}

/// The BIG header for a nested collection GROUP (Streaming / Genres / Top New / New): reuses `RailHeader`'s
/// eyebrow + title styling but a visual tier UP, the screen-title font with an accent rule beneath, so a
/// group reads as a section ABOVE its child rails, distinct from an individual rail's `RailHeader`.
struct GroupHeader: View {
    var eyebrow: String? = nil
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let eyebrow { Text(verbatim: eyebrow.addonDisplayText).eyebrowStyle(Theme.Palette.accent) }
            Text(verbatim: title.addonDisplayText).screenTitleStyle()
            Rectangle()
                .fill(Theme.Palette.accent)
                .frame(width: 64, height: 4)
                .clipShape(Capsule())
        }
        .padding(.horizontal, Theme.Space.screenEdge)
        .padding(.top, Theme.Space.md)
    }
}

/// One nested collection group on tvOS: a `GroupHeader` over its child rails. Each child rail reuses the
/// existing `StreamingRow` (MetaPreview -> PosterCard -> DetailView routing + the focused-card backdrop),
/// so a grouped rail behaves identically to the flat streaming/editorial rails. A group with no rails is
/// never built (see `HomeGroupsModel`), so this always has content.
struct CollectionGroupSection: View {
    let group: CollectionGroup
    var focusModel: FocusedItemModel? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            GroupHeader(eyebrow: group.eyebrow, title: group.title)
            ForEach(group.rails) { rail in
                StreamingRow(title: rail.title, items: rail.items, focusModel: focusModel)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Target for opening a full detail page from a Continue Watching card's long-press menu.
struct CWDetailTarget: Identifiable, Hashable {
    let id: String
    let type: String
    let resumeSeconds: Double?
    let videoID: String?
    let traktSessionID: TraktSessionID?
    var intent: HomeContinueWatchingSelection.Intent? = nil
}

/// "Continue Watching" rail from the engine (`continue_watching_preview`), newest first, with a
/// resume-progress stripe on each poster.
struct CoreContinueWatchingRow: View {
    let items: [CoreCWItem]
    let split: Bool
    @Binding var continueWatchingRequestID: UUID?
    @Binding var resumeHoardTask: Task<Void, Never>?
    @Binding var manualSource: CWManualSourceRequest?
    @Binding var detailTarget: CWDetailTarget?
    var focusModel: FocusedItemModel? = nil
    var menu: PosterMenu = .continueWatching   // .none on overlay-profile rails (engine menu doesn't apply)
    var traktSessionID: TraktSessionID?
    var intent: HomeContinueWatchingSelection.Intent? = nil
    let isCurrentLocalDownloadTarget: @MainActor (DownloadedContinueWatchingTarget) -> Bool
    var isActive: Bool = true
    var displayProgress: [String: Double] = [:]
    var captions: [String: String] = [:]
    let calendar: ReleaseCalendarModel
    @ObservedObject private var watchingLayout = HomeCatalogueStore.shared
    @EnvironmentObject private var theme: ThemeManager   // observe so the rail's cards repaint on a theme change
    @EnvironmentObject private var presenter: PlayerPresenter
    @EnvironmentObject private var profiles: ProfileStore
    private var core: CoreBridge { CoreBridge.shared }   // actions only; not observed, so engine events do not re-render it
    @State private var unavailableContinueWatching: String?
    @State private var unavailableSource: CWManualSourceRequest?
    @State private var resumeTask: Task<Void, Never>?
    @State private var pendingPlay: AppleCWPendingPlay<HomeContinueWatchingSelection.Intent>?

    var body: some View {
        // Both rails share one request, detail destination and cancellation lifetime.
        // A second press in another section must supersede an in-flight first press.
        let display = CWDisplayProjection(source: intent?.source ?? .local, target: intent?.context.nativeTarget,
                                          calendar: calendar, active: isActive)
        let grouped = display.groups(items)
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            CWDisplayBar(display: display, hasMatches: !grouped.items.isEmpty)
            ForEach(HomeContinueSection.sections(items: grouped.items, split: split)
                    + display.unknownSections(grouped.unknown)) { group in
                rail(group, display: display)
            }
        }
        .modifier(AppleCWProgress(pending: resumeTask != nil && continueWatchingRequestID != nil,
                                  unavailable: $unavailableSource, choose: { fallback in
            guard isActive, detailTarget == nil, presenter.request == nil, fallback.intent == intent else { return }
            manualSource = fallback
        }) {
            continueWatchingRequestID = nil
            resumeTask?.cancel()
            resumeHoardTask?.cancel()
        })
        .onChange(of: continueWatchingRequestID) { _, request in
            if request == nil { resumeTask?.cancel(); resumeTask = nil; pendingPlay = nil }
        }
        .alert("Playback unavailable", isPresented: Binding(get: { unavailableContinueWatching != nil }, set: { if !$0 { unavailableContinueWatching = nil } })) {
            Button("OK", role: .cancel) { unavailableContinueWatching = nil }
        } message: { Text(unavailableContinueWatching ?? "") }
        .onChange(of: isActive) { _, active in
            if !active { continueWatchingRequestID = nil }
        }
        .onDisappear {
            continueWatchingRequestID = nil
            resumeTask?.cancel()
            resumeTask = nil
            resumeHoardTask?.cancel()
            resumeHoardTask = nil
        }
    }

    private func rail(_ group: HomeContinueSection<CoreCWItem>, display: CWDisplayProjection) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(
                eyebrow: intent?.source.isPrivate != true && traktSessionID == nil
                    ? String(localized: "Pick up where you left off")
                    : "From \(intent?.source.label ?? "Trakt")",
                title: group.title
            )
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(group.items) { item in
                        let watching = display.decoration(item)
                        let play = primaryAction(item, display: display)
                        VStack(alignment: .leading) {
                        PosterCard(title: item.name, poster: item.poster,
                                   type: item.type, id: item.id, progress: displayProgress[item.id] ?? item.progress,
                                   resumeSeconds: item.resumeSeconds,
                                   menu: menu,
                                   privateArtwork: intent?.source.isPrivate == true || traktSessionID != nil,
                                   focusedVideoID: item.isUpNext ? nil : item.state.videoId,
                                   onFocus: Self.permitsHeroEnrichment(source: intent?.source, traktSessionID: traktSessionID)
                                       ? focusModel.map { model in
                                           {
                                               guard intent?.isCurrent(core: core, profiles: profiles) != false else { return }
                                               model.focus(item.focusedHero)
                                           }
                                       } : nil,
                                   directPlay: play,
                                   onDetails: { openCardDetails(item) }, watching: watching)
                            .posterTrailerWhile { intent?.isCurrent(core: core, profiles: profiles) != false }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(
                                intent?.source.isPrivate != true && traktSessionID == nil
                                    ? item.name.addonDisplayText
                                    : "\(item.name.addonDisplayText), From \(intent?.source.label ?? "Trakt")"
                            )
                            .accessibilityValue(watching.value(displayProgress[item.id] ?? item.progress))
                            .accessibilityHint(watching.hint(play: play != nil))
                            .accessibilityAction(named: Text("Details")) { openCardDetails(item) }
                        if let caption = captions[item.id] {
                            Text(verbatim: caption.addonDisplayText).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        }
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func permitsCard(_ item: CoreCWItem) -> Bool {
        guard isActive, detailTarget == nil, manualSource == nil, presenter.request == nil,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              let intent, intent.isCurrent(core: core, profiles: profiles) else { return false }
        let card = AppleCWCard(item)
        if intent.source == .local { return card.isLocalHistoryCurrent(core: core, profiles: profiles) }
        // A provider can withdraw a card without changing sessions. Only validate the
        // original press against the current in-memory queue, never adopt its replacement.
        let current = HomeContinueWatchingSelection.current(core: core, profiles: profiles)
        return current.intent == intent && current.selection.items.contains { AppleCWCard($0) == card }
    }

    private func openCardDetails(_ item: CoreCWItem) {
        guard permitsCard(item) else { return }
        openDetails(item)
    }

    private func primaryAction(_ item: CoreCWItem, display: CWDisplayProjection) -> (() -> Void)? {
        let action = display.options.action(local: intent?.source == .local,
            knownType: item.type == "movie" || item.type == "series", permitted: true)
        switch action {
        case .play:
            guard let resume = directResume(item) else { return nil }
            return {
                guard permitsCard(item), watchingLayout.watchingDisplay.activation == .play else { return }
                resume()
            }
        case .details: return nil
        case .sources:
            return {
                guard permitsCard(item), watchingLayout.watchingDisplay.activation == .sources,
                      let owner = display.target, let intent, intent.source == .local, traktSessionID == nil else { return }
                let request = CWManualSourceRequest(card: AppleCWCard(item), title: item.name, owner: owner, intent: intent)
                guard request.isCurrent else { return }
                continueWatchingRequestID = nil
                resumeTask?.cancel()
                resumeHoardTask?.cancel()
                resumeHoardTask = nil
                manualSource = request
            }
        case nil: return nil
        }
    }

    private func openDetails(_ item: CoreCWItem) {
        continueWatchingRequestID = nil
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        guard intent?.isCurrent(core: core, profiles: profiles) != false,
              traktSessionID == nil || TraktAuth.storedSessionID == traktSessionID else { return }
        if let reason = intent?.unavailableReason(id: item.id, type: item.type, videoID: item.state.videoId) {
            unavailableContinueWatching = reason
            return
        }
        detailTarget = CWDetailTarget(id: item.id, type: item.type, resumeSeconds: item.resumeSeconds,
                                      videoID: item.state.videoId, traktSessionID: traktSessionID, intent: intent)
    }

    /// Focus stays native and usable, but private history never enters the generic
    /// hero metadata fetch/cache path, even if another caller supplies a focus model.
    static func permitsHeroEnrichment(source: ContinueWatchingService?, traktSessionID: TraktSessionID?) -> Bool {
        source?.isPrivate != true && traktSessionID == nil
    }

    private func directResume(_ item: CoreCWItem) -> (() -> Void)? {
        guard intent?.source == .local, traktSessionID == nil else { return rememberedDirectResume(item) }
        return {
            guard isActive, detailTarget == nil, presenter.request == nil, !profiles.needsPicker,
                  let intent, intent.isCurrent(core: core, profiles: profiles),
                  AppleCWCard(item).isLocalHistoryCurrent(core: core, profiles: profiles) else { return }
            if pendingPlay?.matches(continueWatchingRequestID, card: AppleCWCard(item), owner: intent) == true { return }
            resumeTask?.cancel()
            let profileID = profiles.activeID
            let remembered = LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: profileID)
            let rememberedURL = remembered.flatMap { $0.url.isEmpty ? nil : URL(string: $0.url) }
            if ConnectivityMonitor.shared.hasConfirmedOfflinePath,
               rememberedURL?.isFileURL != true, let target = DownloadedContinueWatchingTarget(item: item) {
                resumeOfflineDownload(item, target: target, profileID: profileID, remembered: remembered)
            } else if let resume = rememberedDirectResume(item) {
                resume()
            } else {
                resolveResume(item)
            }
        }
    }

    private func resolveResume(_ item: CoreCWItem) {
        guard intent?.source == .local, traktSessionID == nil else { openDetails(item); return }
        guard !ConnectivityMonitor.shared.hasConfirmedOfflinePath else {
            unavailableContinueWatching = "Connect to the internet or download this title to watch offline."
            return
        }
        let card = AppleCWCard(item)
        let request = UUID(), presentation = presenter.requestGeneration
        guard let lock = currentProfileLock(), upNextStartIsCurrent(lock),
              intent?.isCurrent(core: core, profiles: profiles) == true else { return }
        let remembered = LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: lock.profileID)
        let current: @MainActor () -> Bool = {
            !Task.isCancelled && continueWatchingRequestID == request && detailTarget == nil
                && presenter.requestGeneration == presentation && upNextStartIsCurrent(lock)
                && intent?.isCurrent(core: core, profiles: profiles) == true
                && card.isLocalHistoryCurrent(core: core, profiles: profiles)
                && LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: lock.profileID) == remembered
        }
        continueWatchingRequestID = request
        pendingPlay = intent.map { .init(requestID: request, card: card, owner: $0) }
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            defer { if continueWatchingRequestID == request { continueWatchingRequestID = nil } }
            guard current() else { return }
            VXProbe.log("cw-resume", "finding sources")
            guard let launch = await AppleCWSourceResolver.resolve(card, core: core, stillCurrent: current) else {
                if current(), let intent, let owner = intent.context.nativeTarget {
                    let fallback = CWManualSourceRequest(card: card, title: item.name, owner: owner,
                                                         intent: intent, afterAutomaticLookup: true)
                    guard fallback.isCurrent else { return }
                    VXProbe.log("cw-resume", "no safe automatic match, offering sources")
                    unavailableSource = fallback
                }
                return
            }
            guard current(), launch.isCurrent() else { launch.ref?.nativeUsenetLease?.close(); return }
            VXProbe.log("cw-resume", "starting selected source")
            let meta = launch.meta
            let stream = ServerEditionPlayback.shared.launch(launch.stream, meta: meta)
            let engineID = launch.bind(core)
            if launch.ref == nil, stream.isTorrent { tvPrimeTorrentStream(stream) }
            presenter.request = PlaybackRequest(url: launch.url, title: launch.title, meta: meta,
                episodes: launch.videos, sourceHint: StreamRanking.signature(stream),
                torrent: launch.ref == nil && stream.isTorrent, bingeGroup: stream.behaviorHints?.bingeGroup,
                headers: launch.ref == nil ? stream.requestHeaders : nil, debridRef: launch.ref, sourceStream: stream,
                sourceAddon: launch.origin.addon, sourceInstallation: launch.installation,
                debridProviders: launch.providers, enginePlayerVideoId: engineID,
                wasResume: launch.seconds != nil, preparedUpNext: launch.successorChoice != nil,
                preparedChoice: launch.successorChoice ?? launch.remembered, preparedUnproven: launch.successorUnproven,
                startAtSeconds: launch.seconds)
            if let cid = SourceIndexClient.resumeContentID(itemID: item.id, videoID: meta.videoId,
                                                            season: meta.season, episode: meta.episode) {
                resumeHoardTask = Task(priority: .utility) {
                    await SourceIndexClient.hoardResumedGroupsAfterPlayback(contentID: cid) {
                        CoreBridge.shared.streamGroups(forStreamId: meta.videoId)
                    }
                }
            }
        }
    }

    private func resumeOfflineDownload(
        _ item: CoreCWItem, target: DownloadedContinueWatchingTarget, profileID: UUID?,
        remembered: LastStreamStore.Entry?
    ) {
        let ownsRoute: @MainActor () -> Bool = {
            isActive && detailTarget == nil && presenter.request == nil && profiles.activeID == profileID
                && intent?.source == .local && traktSessionID == nil
                && intent?.isCurrent(core: core, profiles: profiles) == true
                && LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: profileID) == remembered
                && isCurrentLocalDownloadTarget(target)
        }
        guard ownsRoute() else { return }
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        guard let candidate = DownloadStore.shared.offlineContinueWatchingDownload(for: target) else {
            unavailableContinueWatching = "No matching download is available for offline playback."
            return
        }
        let requestID = UUID()
        continueWatchingRequestID = requestID
        presenter.presentDownloaded(
            candidate, core: core, displayedResume: target.resumeSeconds, requiresConfirmedOffline: true,
            onUnavailable: {
                if !ConnectivityMonitor.shared.hasConfirmedOfflinePath, let resume = rememberedDirectResume(item) {
                    resume()
                } else {
                    resolveResume(item)
                }
            }, stillCurrent: {
                continueWatchingRequestID == requestID && ownsRoute() && candidate.ownsCurrentContext(core: core)
            }
        )
    }

    /// A matching download or saved link skips the cold source lookup.
    private func rememberedDirectResume(_ item: CoreCWItem) -> (() -> Void)? {
        // SIMKL supplies percentages/next-episode identity, not a truthful seconds offset.
        // Resolve its captured target through Detail; never borrow this device's last stream.
        guard intent?.source != .simkl else { return nil }
        let pid = profiles.activeID
        // The remembered link belongs to the finished episode. Only a prepared successor can skip lookup.
        if item.isUpNext {
            guard let entry = preparedUpNextEntry(item, profileID: pid) else { return nil }
            return { startPreparedUpNext(item, entry: entry, profileID: pid) }
        }
        guard let entry = LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: pid) else {
            LastStreamStore.logResume("noEntry", libraryId: item.id, profileID: pid); return nil
        }
        guard !entry.url.isEmpty || entry.canRenew else {
            LastStreamStore.logResume("renewLink", libraryId: item.id, profileID: pid)
            return nil
        }
        if let url = URL(string: entry.url), url.isFileURL {
            return { resumeDownloaded(item, entry: entry, file: url, profileID: pid) }
        }
        guard item.resumeSeconds > 0, AppleCWCard(item).acceptsRemembered(entry) else {
            LastStreamStore.logResume(item.resumeSeconds > 0 ? "recheckSource" : "zeroOffset",
                                      libraryId: item.id, profileID: pid)
            return nil
        }
        if PlaybackSettings.torrentsDisabled && entry.torrent == true {
            LastStreamStore.logResume("torrentDisabled", libraryId: item.id, profileID: pid); return nil
        }
        let hasEpisodicPhysicalIdentity = EpisodePlaybackIdentity.isEpisodicContext(
            type: entry.type, season: entry.season, episode: entry.episode,
            videoID: entry.videoId
        )
        if hasEpisodicPhysicalIdentity, let cwVideo = item.state.videoId, cwVideo != entry.videoId {
            LastStreamStore.logResume("episodeMoved", libraryId: item.id, profileID: pid); return nil
        }
        if entry.debridService == nil,
           EpisodePlaybackIdentity.needsMovieFileSelection(torrent: entry.torrent, fileIdx: entry.fileIdx,
                                                          isEpisode: hasEpisodicPhysicalIdentity, refreshed: false) {
            return nil
        }
        LastStreamStore.logResume("hit", libraryId: item.id, profileID: pid)
        return { startRemembered(item, entry: entry, profileID: pid, upNextLock: nil) }
    }

    /// The next episode a player prepared for this Up next card, in the remembered-link shape the direct start
    /// plays. Nil leaves the provider refresh to the shared resolver. Both platforms check the
    /// finished episode, a live web link, the binge keep-source choice the pick was ranked under, torrents
    /// allowed, thirty-minute freshness, plus the Kids setting the ranking ran under.
    private func preparedUpNextEntry(_ item: CoreCWItem, profileID pid: UUID?) -> PreparedEpisodeLaunch? {
        let pick = PreparedEpisodePickStore.pick(for: item.id, profileID: pid)
        let sticky = SeriesSourceSticky.currentSnapshot(for: item.id)
        let decision = PreparedEpisodePickPolicy.upNextDecision(
            pick: pick, seriesID: item.id,
            finishedVideoID: item.state.videoId ?? LastStreamStore.entry(for: item.id, profileID: pid)?.videoId,
            choice: PreparedEpisodePickPolicy.KeepSourceChoice(
                addon: sticky.addon, bingeGroup: sticky.bingeGroup, audioLanguage: sticky.audioLanguage,
                resolution: sticky.resolution, watchedClass: sticky.watchedClass?.rawValue,
                installation: sticky.installation, measuredResolution: sticky.measuredResolution,
                displayedHeight: sticky.displayedHeight
            ),
            torrentsDisabled: PlaybackSettings.torrentsDisabled,
            now: Date(),
            activeIsKids: ProfileStore.activeIsKids()
        )
        guard decision == .startDirectly, let pick,
              CoreBridge.shared.metaDetails?.appleCWLaunchEpisodes(for: item.id).contains(where: {
                  $0.id == pick.videoID && !ReleaseAgenda.episodeHasAired($0.released)
              }) != true,
              EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true }).admitsPick(pick, choice: sticky) else {
            if case .fallback(let reason) = decision {
                LastStreamStore.logResume("upNext:\(reason)", libraryId: item.id, profileID: pid)
            } else {
                LastStreamStore.logResume("upNext:unverified", libraryId: item.id, profileID: pid)
            }
            return nil
        }
        LastStreamStore.logResume("upNextPrepared", libraryId: item.id, profileID: pid)
        let entry = LastStreamStore.Entry(
            videoId: pick.videoID, url: pick.url, title: pick.title,
            season: pick.season, episode: pick.episode, name: pick.name,
            poster: pick.poster, type: pick.type, qualityText: pick.qualityText,
            bingeGroup: pick.bingeGroup, torrent: pick.torrent, savedAt: pick.preparedAt,
            headers: pick.headers, debridService: pick.debridService, debridOrigin: pick.debridOrigin, infoHash: pick.infoHash,
            debridFileId: pick.debridFileId, debridTorrentId: pick.debridTorrentId,
            fileIdx: pick.fileIdx, linkSavedAt: pick.debridService != nil ? pick.preparedAt : nil
        )
        return PreparedEpisodeLaunch(entry: entry, choice: sticky)
    }

    /// An Up next press. The card was decided when it rendered, so decide again now, then capture the profile,
    /// PIN and Kids setting the press belongs to. Renew an expired pick only for its current owner.
    private func startPreparedUpNext(_ item: CoreCWItem, entry rendered: PreparedEpisodeLaunch, profileID pid: UUID?) {
        guard isActive, detailTarget == nil, presenter.request == nil,
              intent?.isCurrent(core: core, profiles: profiles) != false else { return }
        guard let lock = currentProfileLock(), lock.profileID == pid, upNextStartIsCurrent(lock) else { return }
        guard preparedUpNextEntry(item, profileID: pid) == rendered else {
            resolveResume(item)
            return
        }
        startRemembered(item, entry: rendered.entry, profileID: pid, upNextLock: lock, preparedChoice: rendered.choice)
    }

    private func currentProfileLock() -> PreparedEpisodePickPolicy.ProfileLock? {
        guard let profile = profiles.active, profiles.activeID == profile.id,
              profile.isKids == ProfileStore.activeIsKids() else { return nil }
        return PreparedEpisodePickPolicy.ProfileLock(profileID: profile.id, pin: profile.pin, isKids: profile.isKids)
    }

    /// Ownership covers the profile and its PIN and Kids settings. Only one player may start at a time.
    private func upNextStartIsCurrent(_ lock: PreparedEpisodePickPolicy.ProfileLock?) -> Bool {
        guard let lock else { return true }
        return PreparedEpisodePickPolicy.admitsUpNextStart(
            captured: lock, current: currentProfileLock(),
            pickerOwed: profiles.needsPicker,
            playerPresented: presenter.request != nil
        )
    }

    /// Start a remembered link (or a prepared Up next episode, with `upNextLock`) straight into the player.
    private func startRemembered(_ item: CoreCWItem, entry: LastStreamStore.Entry, profileID pid: UUID?,
                                 upNextLock: PreparedEpisodePickPolicy.ProfileLock?,
                                 preparedChoice: SeriesSourceSticky.Snapshot? = nil) {
        let hasEpisodicPhysicalIdentity = EpisodePlaybackIdentity.isEpisodicContext(
            type: entry.type, season: entry.season, episode: entry.episode,
            videoID: entry.videoId
        )
        let usesSeriesLifecycle = EpisodePlaybackIdentity.usesSeriesLifecycle(type: entry.type)
        let startsUpNext = upNextLock != nil
        guard let pressLock = currentProfileLock(), pressLock.profileID == pid, upNextStartIsCurrent(pressLock) else { return }
        let selectionEpoch = ContinueWatchingPreferences.selectionEpoch
        let credential = CredentialScopeRegistry.shared.capture()
        // This action may have been captured while rendering a card long before the actual tap.
        func ownsRememberedRequest() -> Bool {
            startsUpNext || (LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: pid) == entry
                && AppleCWCard(item).acceptsRemembered(entry))
        }
        // The card's offset belongs to the finished episode; the next one starts at its own resume point.
        let startAt: Double? = startsUpNext ? nil : item.resumeSeconds
        guard isActive, detailTarget == nil, presenter.request == nil, upNextStartIsCurrent(upNextLock),
              intent?.isCurrent(core: core, profiles: profiles) != false else { return }
        let requestID = UUID()
        let presentation = presenter.requestGeneration
        continueWatchingRequestID = requestID
        pendingPlay = intent.map { .init(requestID: requestID, card: AppleCWCard(item), owner: $0) }
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        guard traktSessionID == nil
                || TraktAuth.storedSessionID == traktSessionID else { return }
        let meta = PlaybackMeta(libraryId: item.id, videoId: entry.videoId, type: entry.type,
                                name: entry.name, poster: entry.poster,
                                season: entry.season, episode: entry.episode)
        // Reresolve the EXACT stored source FIRST (same debrid file, fresh link), so the card tap resumes
        // the source the user chose instead of replaying a stale, expired URL and dead-ending into the
        // cross-source auto-pick ("Tried N sources / this source didn't load"). CWResume mints a fresh
        // link for the SAME file when the entry carries debrid provenance; a non-debrid entry returns the
        // stored url unchanged (refreshed == false), so those paths are byte-identical to before.
        // Seed the community pool with the FULL assembled source groups this resume produces. A card resume
        // never opens the detail view, so the detail-view hoard never runs for it; the resume kicks a
        // background loadMeta (below, on every branch) that fills streamGroups, and this polls for that then
        // fires the same full-group hoard the detail view uses. The older single-source hoard no-op'd for
        // debrid/direct resumes (the common case), so those playbacks seeded nothing. Fire-and-forget,
        // deduped per content, gated inside SourceIndexClient (consent + fleet flag). No-op when the library
        // id is not a real imdb id or no groups assemble.
        // The key is built from the library item id, but the groups
        // below are polled by the STORED entry's videoId, and those are two independent ids. The old
        // guard compared episode NUMBERS, which cannot catch a title mismatch: item tt1375666 with a
        // stored video tt0903747:1:1 published the latter's groups under tt1375666:1:1. `resumeContentID`
        // compares canonical TITLE HEADS and returns nil when they disagree, which SKIPS the pool
        // contribution only. Playback below is untouched: a mismatch never blocks the user's own resume.
        if traktSessionID == nil,
           let cid = SourceIndexClient.resumeContentID(itemID: item.id, videoID: entry.videoId,
                                                       season: entry.season, episode: entry.episode) {
            let streamId = entry.videoId
            resumeHoardTask = Task(priority: .utility) {
                await SourceIndexClient.hoardResumedGroupsAfterPlayback(
                    contentID: cid
                ) {
                    CoreBridge.shared.streamGroups(forStreamId: streamId)
                }
            }
        }
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            defer { if continueWatchingRequestID == requestID { continueWatchingRequestID = nil } }
            guard !Task.isCancelled, continueWatchingRequestID == requestID, upNextStartIsCurrent(pressLock),
                  presenter.requestGeneration == presentation, presenter.request == nil,
                  upNextStartIsCurrent(upNextLock),
                  intent?.isCurrent(core: core, profiles: profiles) != false,
                  traktSessionID == nil || TraktAuth.storedSessionID == traktSessionID else { return }
            guard profiles.activeID == pid else { return }
            guard ownsRememberedRequest() else {
                resolveResume(item)
                return
            }
            let hashShort = (entry.infoHash?.prefix(8)).map(String.init) ?? "-"
            let (resolvedURL, refreshed, verifiedTorrentId, verifiedFileId) = await CWResume.resolvedURL(for: entry)
            guard !Task.isCancelled, continueWatchingRequestID == requestID,
                  presenter.requestGeneration == presentation, presenter.request == nil,
                  profiles.activeID == pid, upNextStartIsCurrent(upNextLock), upNextStartIsCurrent(pressLock),
                  intent?.isCurrent(core: core, profiles: profiles) != false else { return }
            guard traktSessionID == nil
                    || TraktAuth.storedSessionID == traktSessionID else { return }
            guard ownsRememberedRequest() else { return }
            guard AppleCWCard.permitsPlaybackURL(resolvedURL), refreshed || !entry.canRenew,
                  AppleCWCard.permitsMediaLocation(resolvedURL, season: entry.season, episode: entry.episode) else {
                resolveResume(item)
                return
            }
            let bridge = CoreBridge.shared   // this row has no `core` env-object; use the shared engine bridge
            if EpisodePlaybackIdentity.needsMovieFileSelection(torrent: entry.torrent, fileIdx: entry.fileIdx,
                                                               isEpisode: hasEpisodicPhysicalIdentity, refreshed: refreshed) {
                resolveResume(item)
                return
            }
            if hasEpisodicPhysicalIdentity, entry.torrent == true,
               entry.fileIdx == nil, !refreshed {
                LastStreamStore.logResume(
                    "episodeTorrentMissingFileIdx", libraryId: item.id, profileID: pid
                )
                resolveResume(item)
                return
            }
            @MainActor func launchIsCurrent() -> Bool {
                !Task.isCancelled && continueWatchingRequestID == requestID
                    && presenter.requestGeneration == presentation && presenter.request == nil
                    && profiles.activeID == pid && ContinueWatchingPreferences.selectionEpoch == selectionEpoch
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && upNextStartIsCurrent(upNextLock) && upNextStartIsCurrent(pressLock)
                    && (intent?.source != .local || AppleCWCard(item).isLocalHistoryCurrent(core: core, profiles: profiles))
                    && intent?.isCurrent(core: core, profiles: profiles) != false
                    && (traktSessionID == nil || TraktAuth.storedSessionID == traktSessionID)
            }
            @MainActor func launchEpisodes(requirePreparedRow: Bool) async -> [CoreVideo]? {
                guard usesSeriesLifecycle else { return [] }
                let proof = requirePreparedRow
                    ? EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true }).watchedRelease(preparedChoice) : nil
                // The saved link is ready to play. The player fills in the episode list behind it.
                let deadline = ContinuousClock.now + .milliseconds(requirePreparedRow ? 1_500 : 300)
                return await bridge.awaitCWLaunchEpisodes(for: item.id, deadline: deadline, isCurrent: launchIsCurrent, sourceReady: {
                    guard requirePreparedRow else { return true }
                    let groups = bridge.streamGroups(forStreamId: entry.videoId)
                    guard let exact = proof?.preparedRow(in: groups, url: resolvedURL, season: entry.season, episode: entry.episode)
                    else { return false }
                    return (exact.streams.first?.requestHeaders ?? [:]) == (entry.headers ?? [:])
                })
            }
            guard launchIsCurrent() else { return }
            if refreshed, let service = entry.debridService.flatMap(DebridService.init(rawValue:)),
               let hash = entry.infoHash, !hash.isEmpty {
                // Fresh link for the SAME source: play it as an EXPLICIT pick (no silent hop) so the resume
                // honors the user's chosen source, exactly as a manual source-row tap would. Carry the debrid
                // provenance so the play-record re-stores it and the NEXT resume can reresolve again.
                NSLog("[cw-probe] tv directResume: svc=%@ hash=%@ fileIdx=%@ reresolve=FRESH path=exact-source", service.rawValue, hashShort, entry.fileIdx.map(String.init) ?? "-")
                let requestType = usesSeriesLifecycle ? "series" : entry.type
                bridge.loadMeta(type: requestType, id: item.id,
                                streamType: requestType, streamId: entry.videoId)
                guard let eps = await launchEpisodes(requirePreparedRow: false),
                      launchIsCurrent(), ownsRememberedRequest() else { return }
                guard AppleCWCard.permitsPlaybackURL(resolvedURL) else { resolveResume(item); return }
                let groups = entry.resumeGroups(bridge.streamGroups(forStreamId: entry.videoId), profileID: pid)
                let source = resumeSource(entry: entry, url: resolvedURL, groups: groups,
                                          forceDirect: true)
                let engineVideoID = source.flatMap {
                    bindResumeEngine(bridge, source: $0, entry: entry, libraryID: item.id,
                                     hasEpisodicPhysicalIdentity: hasEpisodicPhysicalIdentity,
                                     groups: groups, resolvedURL: resolvedURL)
                }
                let ref = DebridPlaybackRef(url: resolvedURL, service: service, infoHash: hash,
                                            torrentId: verifiedTorrentId, fileId: verifiedFileId,
                                            fileIdx: entry.fileIdx, installedServiceID: entry.installedServiceID)
                presenter.request = PlaybackRequest(
                    url: resolvedURL, title: entry.title, meta: meta, episodes: eps,
                    sourceHint: entry.qualityText, torrent: false,
                    bingeGroup: entry.bingeGroup, headers: nil,
                    debridRef: ref, sourceStream: source,
                    sourceInstallation: preparedChoice?.installation ?? entry.releaseInstallation,
                    enginePlayerVideoId: engineVideoID,
                    // A prepared Up next episode continues the binge's own choice; it is not a manual pick.
                    wasExplicitPick: !startsUpNext, wasResume: !startsUpNext, preparedUpNext: startsUpNext,
                    // Resume at the exact offset printed on this card. For Trakt-sourced cards this
                    // deliberately overrides the unrelated local/account position for this one play.
                    startAtSeconds: startAt)
                return
            }
            // No fresh link (non-debrid entry, or the source is genuinely gone): replay the stored url as
            // before. Kick off a background load of the title's streams so a stale stored link auto-hops to a
            // FRESH source instead of dead-ending; the stored link still plays immediately. This runs for
            // BOTH movie and series so every resume branch assembles the title's stream groups, which also
            // gives the resume-path community hoard (above) the groups it polls for (series was previously
            // left unloaded here, so a series fallback resume seeded nothing).
            NSLog("[cw-probe] tv directResume: svc=%@ hash=%@ fileIdx=%@ reresolve=NIL path=fallback-stored-url", entry.debridService ?? "-", hashShort, entry.fileIdx.map(String.init) ?? "-")
            if bridge.metaDetails?.meta?.id != item.id
                || bridge.streamGroups(forStreamId: entry.videoId).isEmpty
                || (usesSeriesLifecycle && (bridge.metaDetails?.meta?.videos?.isEmpty ?? true)) {
                let requestType = usesSeriesLifecycle ? "series" : entry.type
                bridge.loadMeta(type: requestType, id: item.id,
                                streamType: requestType, streamId: entry.videoId)
            }
            guard let eps = await launchEpisodes(requirePreparedRow: startsUpNext),
                  launchIsCurrent(), ownsRememberedRequest() else { return }
            guard AppleCWCard.permitsPlaybackURL(resolvedURL) else { resolveResume(item); return }
            var groups = bridge.streamGroups(forStreamId: entry.videoId)
            let origin = startsUpNext ? nil : entry.directEpisodeOrigin(
                url: resolvedURL, profileID: pid, groups: groups,
                installed: EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true }).installed)
            if startsUpNext {
                guard isActive, detailTarget == nil, upNextStartIsCurrent(upNextLock) else { return }
                guard let details = bridge.metaDetails,
                      let next = AppleCWCard(item).target(in: details, core: bridge),
                      next.id == entry.videoId, next.episode?.season == entry.season, next.episode?.episode == entry.episode,
                      let fresh = preparedUpNextEntry(item, profileID: pid),
                      fresh.entry == entry, fresh.choice == preparedChoice,
                      let proof = EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true }).watchedRelease(preparedChoice),
                      let exact = proof.preparedRow(in: groups, url: resolvedURL, season: entry.season, episode: entry.episode),
                      AppleCWCard(item).acceptsPrepared(exact, target: next),
                      (exact.streams.first?.requestHeaders ?? [:]) == (entry.headers ?? [:]) else {
                    resolveResume(item)
                    return
                }
                groups = [exact]
            } else {
                groups = entry.resumeGroups(groups, profileID: pid)
            }
            let source = origin?.stream ?? resumeSource(entry: entry, url: resolvedURL, groups: groups)
            let engineVideoID = source.flatMap {
                bindResumeEngine(bridge, source: $0, entry: entry, libraryID: item.id,
                                 hasEpisodicPhysicalIdentity: hasEpisodicPhysicalIdentity,
                                 groups: groups, resolvedURL: nil)
            }
            if let source { tvPrimeTorrentStream(source) }
            presenter.request = PlaybackRequest(
                url: resolvedURL, title: entry.title, meta: meta,
                episodes: eps, sourceHint: entry.qualityText, torrent: entry.torrent ?? false,
                headers: entry.debridService == nil ? entry.headers : nil,
                sourceStream: source, sourceAddon: origin?.addon,
                sourceInstallation: preparedChoice?.installation ?? entry.releaseInstallation,
                enginePlayerVideoId: engineVideoID, wasResume: !startsUpNext, preparedUpNext: startsUpNext,
                preparedChoice: preparedChoice,
                startAtSeconds: startAt)
        }
    }

    private func resumeDownloaded(_ item: CoreCWItem, entry: LastStreamStore.Entry,
                                  file: URL, profileID: UUID?) {
        guard isActive, detailTarget == nil, presenter.request == nil, profiles.activeID == profileID,
              intent?.isCurrent(core: core, profiles: profiles) != false,
              LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: profileID) == entry,
              traktSessionID == nil || TraktAuth.storedSessionID == traktSessionID else { return }
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
        let meta = PlaybackMeta(libraryId: item.id, videoId: entry.videoId, type: entry.type,
                                name: entry.name, poster: entry.poster,
                                season: entry.season, episode: entry.episode)
        guard item.type == entry.type,
              let candidate = DownloadStore.shared.rememberedPlayableDownload(
                  for: meta, cardVideoID: item.state.videoId, file: file
              ) else { resolveResume(item); return }
        let requestID = UUID()
        continueWatchingRequestID = requestID
        presenter.presentDownloaded(candidate, core: core, displayedResume: item.resumeSeconds,
                                    onUnavailable: { resolveResume(item) }, stillCurrent: {
            continueWatchingRequestID == requestID && detailTarget == nil && profiles.activeID == profileID
                && (intent?.source != .local || AppleCWCard(item).isLocalHistoryCurrent(core: core, profiles: profiles))
                && LastStreamStore.entry(for: item.id, videoID: item.state.videoId, profileID: profileID) == entry
                && candidate.ownsCurrentContext(core: core)
                && intent?.isCurrent(core: core, profiles: profiles) != false
                && (traktSessionID == nil || TraktAuth.storedSessionID == traktSessionID)
        })
    }

    private func resumeSource(entry: LastStreamStore.Entry, url: URL,
                              groups: [CoreStreamSourceGroup], forceDirect: Bool = false) -> CoreStream? {
        let streams = groups.flatMap(\.streams)
        if let hash = entry.infoHash {
            let matches = streams.filter {
                $0.infoHash?.caseInsensitiveCompare(hash) == .orderedSame
            }
            if let fileIdx = entry.fileIdx,
               let exact = matches.first(where: { $0.fileIdx == fileIdx }) { return exact }
        }
        if let direct = streams.first(where: { $0.url == entry.url || $0.url == url.absoluteString }) {
            return direct
        }
        return entry.replayRow(url: forceDirect || entry.torrent != true ? url : nil, resolved: forceDirect)
    }

    private func bindResumeEngine(_ bridge: CoreBridge, source: CoreStream,
                                  entry: LastStreamStore.Entry, libraryID: String,
                                  hasEpisodicPhysicalIdentity: Bool,
                                  groups: [CoreStreamSourceGroup], resolvedURL: URL?) -> String? {
        guard hasEpisodicPhysicalIdentity else {
            bridge.loadEnginePlayer(for: source, sourceGroupID: groups.first(where: { $0.streams.contains(source) })?.id)
            return nil
        }
        let rawBase = groups.first(where: { $0.streams.contains(source) })?.id
        let base = rawBase.flatMap { URL(string: $0)?.scheme == nil ? nil : $0 }
        let succeeded = bridge.loadEnginePlayer(
            for: source, videoId: entry.videoId, libraryId: libraryID, base: base, resolvedURL: resolvedURL
        )
        return EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: entry.videoId, bindingSucceeded: succeeded
        )
    }
}

/// One engine catalog row from the board (all installed-addon catalogs).
struct CoreCatalogRowView: View {
    @Environment(\.homeCatalogueShape) private var homeCatalogueShape
    let row: CoreBoardRow
    var focusModel: FocusedItemModel? = nil
    let cards: [CoreMeta]
    let watchHistory: HomeWatchHistory
    @EnvironmentObject private var theme: ThemeManager
    private var core: CoreBridge { CoreBridge.shared }   // actions only; not observed, so engine events do not re-render it
    // Watched check + dim on catalog covers (#111): one shared per-profile id set, O(1) per card.
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: row.title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(cards, id: \.catalogIdentity) { item in
                        PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                                   isWatched: watchedIndex.ids.contains(item.id), dimHomeArtwork: watchHistory.dims(item),
                                   homeCatalogueShape: homeCatalogueShape, menu: .catalog,
                                   onFocus: focusModel.map { model in
                                       { model.focus(item.focusedHero) }
                                   })
                            // #95: horizontal infinite scroll. The last card asks the engine for this
                            // catalog's next page, so a Home row keeps loading instead of capping at ~20.
                            .onAppear { if item.catalogIdentity == cards.last?.catalogIdentity { core.loadBoardRowNextPage(row) } }
                    }
                    if row.pageFailed {
                        Button("Retry") { core.loadBoardRowNextPage(row, retry: true) }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One engine catalog section in the POSTER-WALL Home layout (#105): the same `RailHeader` (so the
/// localized title + any eyebrow treatment survive the mode switch) over a vertical `LazyVGrid` of the
/// row's items, instead of `CoreCatalogRowView`'s horizontal rail. Column math is SHARED with
/// `TVCategoryBrowse` through `TVGridMetrics` (#104): FIXED cells with the card told its EXACT cell
/// width, so cards can never overlap their neighbours regardless of the user's width preset; 4 landscape
/// / 7 portrait per row, the densest grid already proven safe against edge clipping on the TV.
/// Compositor-cheap by construction: `LazyVGrid` only materializes cells near the viewport, and
/// `PosterCard` is reused unchanged (no extra shadows). Each wall's grid is a `.focusSection()`; see the
/// comment on that modifier below for why grids get one while rails deliberately do not.
struct CoreCatalogWallSection: View {
    @Environment(\.homeCatalogueShape) private var homeCatalogueShape
    let row: CoreBoardRow
    var focusModel: FocusedItemModel? = nil
    let cards: [CoreMeta]
    let watchHistory: HomeWatchHistory
    @EnvironmentObject private var theme: ThemeManager
    private var core: CoreBridge { CoreBridge.shared }   // actions only; not observed, so engine events do not re-render it
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var apiKeys = ApiKeys.shared

    /// Cell widths and counts come from `TVGridMetrics` (SharedUI.swift), the single source shared with
    /// `TVCategoryBrowse` so the wall and the browse grid can never drift apart; see its doc comment for
    /// the #104 footprint math and the 145 cell-vs-card overlap regression.
    private var columns: [GridItem] {
        homeCatalogueShape.landscape(default: catalogPrefs.landscapeCards && apiKeys.hasTMDB)
            ? Array(repeating: GridItem(.fixed(TVGridMetrics.landscapeCellWidth), spacing: Theme.Space.lg), count: TVGridMetrics.landscapeColumns)
            : Array(repeating: GridItem(.fixed(TVGridMetrics.posterCellWidth), spacing: Theme.Space.lg), count: TVGridMetrics.posterColumns)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: row.title)
            LazyVGrid(columns: columns, spacing: Theme.Space.xl) {
                ForEach(cards, id: \.catalogIdentity) { item in
                    PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                               dimHomeArtwork: watchHistory.dims(item),
                               width: TVGridMetrics.posterCellWidth, landscapeWidth: TVGridMetrics.landscapeCellWidth,
                               homeCatalogueShape: homeCatalogueShape, menu: .catalog,
                               onFocus: focusModel.map { model in
                                   { model.focus(item.focusedHero) }
                               })
                        // #95 pagination, wall form: the SAME trailing-item trigger as the rail. LazyVGrid
                        // materializes cells as D-pad focus scrolls the section toward its end, so the last
                        // card's onAppear asks the engine for this catalog's next page and the section grows
                        // in place (no-op while in flight / once exhausted, gated inside CoreBridge).
                        .onAppear { if item.catalogIdentity == cards.last?.catalogIdentity { core.loadBoardRowNextPage(row) } }
                }
                if row.pageFailed {
                    Button("Retry") { core.loadBoardRowNextPage(row, retry: true) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.vertical, Theme.Space.lg)   // room for the focus halo, matching the rail
            // FOCUS: this MULTI-ROW grid is deliberately a focus section, and that is NOT the same case as
            // the hub rails. The BrowseGridView hub lesson (see `section(title:eyebrow:)` there) applies to
            // stacked 1-ROW rails: giving each single row its own focus section made tvOS route D-pad moves
            // by REGION heuristics and skip rows, so rails carry NO focusSection. A multi-row LazyVGrid is
            // the opposite shape: Apple's guidance is to bound the grid in `.focusSection()` so vertical
            // moves inside the wall stay tile-to-tile and the UP/DOWN hand-off at the grid's edges lands on
            // the neighbouring section predictably instead of a far-away nearest-neighbour hit. The only
            // pre-existing LazyVGrid screens (TVCategoryBrowse, LibraryView) live alone on their screens and
            // never needed this; a wall section is the first grid STACKED against other focusable sections.
            // Do not strip this as "inconsistent with the rails": rails without, grids with, is the intent.
            .focusSection()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Top Picks for you": local recommendations seeded from the active profile's recent watch history
/// (see `TopPicksModel`). Mirrors `CoreCatalogRowView`, but its items are `MetaPreview`s from the
/// recommender, so it builds a lightweight `FocusedHero` (metahub backdrop) for the living backdrop.
struct TopPicksRow: View {
    let items: [MetaPreview]
    var focusModel: FocusedItemModel? = nil
    var watchHistory = HomeWatchHistory()
    @Environment(\.recommendationActions) private var recommendationActions
    @EnvironmentObject private var theme: ThemeManager
    // Watched check + dim on catalog covers (#111): one shared per-profile id set, O(1) per card.
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(eyebrow: String(localized: "Based on what you watch"), title: String(localized: "Top Picks for you"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(items, id: \.recommendationIdentity) { item in
                        PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                                   isWatched: watchedIndex.ids.contains(item.id), dimHomeArtwork: watchHistory.dims(item),
                                   menu: .catalog,
                                   onNotInterested: recommendationActions.map { actions in { actions.hide(item) } },
                                   onFocus: focusModel.map { model in
                                       { model.focus(hero(for: item)) }
                                   })
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A bare hero for the backdrop; the FocusedItemModel enriches it (rating/synopsis/real backdrop)
    /// from the session cache or Cinemeta a beat after focus, exactly like a library card.
    private func hero(for item: MetaPreview) -> FocusedHero {
        FocusedHero(id: item.id, type: item.type, title: item.name,
                    backdrop: item.poster, metaLine: item.type.capitalized,
                    overview: nil, genreLine: nil)
    }
}

/// An external service's watchlist as a Home rail (Trakt's watchlist, SIMKL's plan-to-watch).
/// Structurally identical to `TopPicksRow` (MetaPreview cards that open the normal detail page by imdb
/// id); only the header differs, so the header is a PARAMETER rather than the reason to fork this view
/// per service. Zero engine writes.
struct ExternalWatchlistRow: View {
    let eyebrow: String
    let title: String
    let items: [MetaPreview]
    var focusModel: FocusedItemModel? = nil
    var watchHistory = HomeWatchHistory()
    @Environment(\.recommendationActions) private var recommendationActions
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(eyebrow: eyebrow, title: title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(items, id: \.recommendationIdentity) { item in
                        PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                                   isWatched: watchedIndex.ids.contains(item.id), dimHomeArtwork: watchHistory.dims(item),
                                   menu: .catalog,
                                   onNotInterested: recommendationActions.map { actions in { actions.hide(item) } },
                                   onFocus: focusModel.map { model in
                                       { model.focus(FocusedHero(id: item.id, type: item.type, title: item.name,
                                                                 backdrop: item.poster, metaLine: item.type.capitalized,
                                                                 overview: nil, genreLine: nil)) }
                                   })
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A "browse by streaming service" Home rail (Netflix, Disney+, ...): titles available on the service
/// in-region, from TMDB watch providers. Mirrors `TopPicksRow`; cards carry resolved Cinemeta (tt) ids so
/// they play through the engine like any catalog card. The service name is the rail title.
struct StreamingRow: View {
    let title: String
    let items: [MetaPreview]
    var focusModel: FocusedItemModel? = nil
    var watchHistory = HomeWatchHistory()
    @Environment(\.recommendationActions) private var recommendationActions
    var serverRowID: String?
    @EnvironmentObject private var theme: ThemeManager
    // Watched check + dim on catalog covers (#111): one shared per-profile id set, O(1) per card.
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(eyebrow: String(localized: "Streaming now"), title: title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(items, id: \.recommendationIdentity) { item in
                        let key = serverRowID.map { "\($0):\(item.id)" }
                        let titleOnly = key != nil && item.poster == nil
                        PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                                   isWatched: watchedIndex.ids.contains(item.id), dimHomeArtwork: watchHistory.dims(item),
                                   menu: .catalog, privateArtwork: titleOnly, serverTitleOnly: titleOnly,
                                   onNotInterested: recommendationActions.map { actions in { actions.hide(item) } },
                                   onFocus: focusModel.map { model in
                                       {
                                           if let key { model.focusServer(key, hero: titleOnly ? nil : hero(for: item)) }
                                           else { model.focus(hero(for: item)) }
                                       }
                                   })
                            .disablePosterTrailers(key != nil)
                            .onValueChange(of: item.poster) { _ in
                                if let key { focusModel?.refreshServer(key, hero: titleOnly ? nil : hero(for: item)) }
                            }
                            .onDisappear { if let key { focusModel?.retireServer(key) } }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A bare hero for the backdrop; the FocusedItemModel enriches it (rating/synopsis/real backdrop) from
    /// the session cache or Cinemeta a beat after focus, exactly like a Top Picks card.
    private func hero(for item: MetaPreview) -> FocusedHero {
        FocusedHero(id: item.id, type: item.type, title: item.name,
                    backdrop: item.poster, metaLine: item.type.capitalized,
                    overview: nil, genreLine: nil)
    }
}

/// "Upcoming Episodes": the next-airing episode of each series in the library within the next 45 days,
/// soonest first (see `ReleaseCalendarModel`). Mirrors `TopPicksRow`/`StreamingRow`, each card is the
/// series' `PosterCard` (so it routes to the series `DetailView` like any catalog card and resolves its
/// poster through `PosterArtwork`), with a small "S2E5 · Jun 30" caption under it. Series-only.
struct UpcomingEpisodesRow: View {
    let items: [ReleaseCalendarModel.UpcomingEpisode]
    let calendar: ReleaseCalendarModel
    var focusModel: FocusedItemModel? = nil
    @EnvironmentObject private var theme: ThemeManager
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var apiKeys = ApiKeys.shared

    /// Match `PosterCard`'s landscape-vs-portrait width so the per-card caption lines up under the card.
    /// Portrait cards follow the user's Poster Style width preset (#105), same mapping as `PosterCard.cardWidth`.
    private var captionWidth: CGFloat {
        (catalogPrefs.landscapeCards && apiKeys.hasTMDB) ? kLandscapeCardWidth : catalogPrefs.posterWidth.tvWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                RailHeader(eyebrow: String(localized: "Coming soon"), title: String(localized: "Upcoming Episodes"))
                Spacer()
                UpcomingCalendarLink(model: calendar).padding(.trailing, Theme.Space.screenEdge)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Space.lg) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            PosterCard(title: item.seriesName, poster: item.video.thumbnail,
                                       type: "series", id: item.seriesId,
                                       menu: .catalog,
                                       onFocus: focusModel.map { model in
                                           { model.focus(hero(for: item)) }
                                       })
                            // The episode + air date for THIS card (the series name is the poster title).
                            Text("\(item.episodeLabel) · \(item.airDateLabel)")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(Theme.Palette.textSecondary)
                                .lineLimit(1)
                                .frame(width: captionWidth, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A bare hero for the backdrop; the FocusedItemModel enriches it from the session cache or Cinemeta a
    /// beat after focus, exactly like a Top Picks card.
    private func hero(for item: ReleaseCalendarModel.UpcomingEpisode) -> FocusedHero {
        FocusedHero(id: item.seriesId, type: "series", title: item.seriesName,
                    backdrop: item.video.thumbnail, metaLine: "Series",
                    overview: nil, genreLine: nil)
    }
}

/// Skeleton rail shown while the engine is still loading (signed in). Calmer than a spinner.
struct LoadingRail: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            RailHeader(title: String(localized: "Loading your library"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Space.lg) {
                    ForEach(0..<6, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .fill(Theme.Palette.surface1)
                            .frame(width: kPosterWidth, height: kPosterWidth * 1.5)
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.lg)   // room for the focus halo
            }
        }
    }
}

/// tvOS manage screen to reorder + hide the Home rows. No drag on tvOS, so each row carries Up / Down and a
/// Show/Hide toggle (the same pattern as `TVReorderServicesView`), each row its own `.focusSection()`. Writes
/// straight to `HomeRailPreferences`, so the live Home re-lays out on dismiss. Continue Watching is pinned
/// first and is intentionally not listed. Pushed as a focusable Settings destination via NavigationLink (Settings > Appearance > Customize Home) under INS-260722-02; the remote's Menu button (or the
/// Done chip) closes it.
struct TVHomeRailEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var homeTaste = HomeTaste.shared
    @ObservedObject private var prefs = HomeRailPreferences.shared
    private let defaults = HomeRail.tvDefaultOrder

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                HStack(alignment: .center) {
                    Text("Customize Home").screenTitleStyle()
                    Spacer()
                    Button { dismiss() } label: { Text("Done") }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
                .padding(.horizontal, Theme.Space.screenEdge)

                Text("Reorder or hide the rows on your Home screen. Continue Watching always stays at the top.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.screenEdge).padding(.bottom, Theme.Space.sm)

                HomeCatalogueEditorLink().padding(.horizontal, Theme.Space.screenEdge)
                if let viewer = homeTaste.viewer {
                    let enabled = homeTaste.enabled(viewer)
                    Button { homeTaste.setEnabled(!enabled, for: viewer) } label: {
                        Label("Use my history and Library for recommendations",
                              systemImage: enabled ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(ChipButtonStyle(selected: enabled))
                    .padding(.horizontal, Theme.Space.screenEdge)
                    Text("Uses title IDs with TMDB and Cinemeta, plus Kitsu for anime, on this device. Top Picks requires your TMDB key.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .padding(.horizontal, Theme.Space.screenEdge)
                }
                let rails = prefs.arrange(defaults)
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ForEach(Array(rails.enumerated()), id: \.element.id) { index, rail in
                        row(index: index, rail: rail, count: rails.count)
                    }
                }

                Button { prefs.reset() } label: {
                    Label("Reset to default", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .padding(.horizontal, Theme.Space.screenEdge).padding(.top, Theme.Space.md)
            }
            .padding(.vertical, Theme.Space.lg)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onExitCommand { dismiss() }   // remote Menu button pops back to Settings (INS-260722-02: pushed, not a cover)
    }

    private func row(index: Int, rail: HomeRail, count: Int) -> some View {
        let hidden = prefs.isHidden(rail)
        return HStack(spacing: Theme.Space.md) {
            Text("\(index + 1)").font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.Palette.textTertiary).frame(width: 44)
            Image(systemName: rail.systemImage)
                .foregroundStyle(hidden ? Theme.Palette.textTertiary : Theme.Palette.accent)
            Text(rail.title).font(.system(size: 22, weight: .medium))
                .foregroundStyle(hidden ? Theme.Palette.textTertiary : Theme.Palette.textPrimary)
            Spacer()
            Button { prefs.setHidden(rail, !hidden) } label: {
                Label(hidden ? "Hidden" : "Shown", systemImage: hidden ? "eye.slash" : "eye")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Button { prefs.moveUp(rail, defaults: defaults) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(ChipButtonStyle(selected: false)).disabled(index == 0)
            Button { prefs.moveDown(rail, defaults: defaults) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(ChipButtonStyle(selected: false)).disabled(index == count - 1)
        }
        .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.sm)
        .focusSection()
    }
}
