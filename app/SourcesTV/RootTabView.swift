import SwiftUI
import UIKit
import os

/// A request to play something full-screen.
struct PlaybackRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    var meta: PlaybackMeta? = nil
    var episodes: [CoreVideo] = []
    var seriesInventoryAuthority: AppleCWSeriesInventory.Authority = .launch
    /// Quality signature of the stream being played, so auto-next can prefer the
    /// same release family for the following episode.
    var sourceHint: String? = nil
    /// True when the stream rides the embedded torrent engine, which needs warm-up
    /// patience the player gives it.
    var torrent: Bool = false
    /// The add-on's release-group tag for the playing stream, so auto-next can lock
    /// the next episode to the same release.
    var bingeGroup: String? = nil
    /// HTTP request headers the stream's add-on requires (behaviorHints.proxyHeaders).
    var headers: [String: String]? = nil
    /// Force the libmpv player even when the router would pick AVPlayer (the last-resort escape hatch).
    /// TVPlayerView now demotes a failed AVPlayer item to libmpv IN PLACE (`avEngineFailed`), so this is no
    /// longer needed for the common load failure; it remains for any path that wants to bypass AVPlayer
    /// routing entirely and mount libmpv directly.
    var forceMPV: Bool = false
    var shareCaptions: NetworkShareCaptions? = nil
    /// Detail-page, launch-local engine choice. It never modifies the global setting.
    var initialEnginePreference: PlayerEngineRouter.Override? = nil
    /// FIX I: this request plays a TRAILER clip (the {server}/yt/{id} route), not a content stream. When a
    /// trailer fails to load, the player must NOT fall back to the engine's content streams (that would
    /// substitute the actual/random movie for the dead trailer); it shows the error overlay and stops.
    var isTrailer: Bool = false
    /// #95: the YouTube id behind a trailer request (the D11 language-preferred pick when one resolved,
    /// else the meta's default id), so a dead in-app trailer can be RESCUED by handing it to the YouTube
    /// app instead of dead-ending on "Trailer unavailable". nil for a direct (non-YouTube) trailer stream
    /// whose meta carries no YouTube id, and for every content play.
    var trailerYouTubeID: String? = nil
    /// Only the first minute of this trailer can be had, and no other app plays the rest. It ends without a word.
    var trailerStopsEarly = false
    /// When this request plays a NATIVELY-resolved debrid link, its provenance so the play-record can store
    /// enough to reresolve a fresh link on a later Continue-Watching resume. nil for torrent/direct/trailer.
    var debridRef: DebridPlaybackRef? = nil
    /// Exact source row that produced the URL, retained for raw-torrent selector provenance.
    var sourceStream: CoreStream? = nil
    var sourceAddon: String? = nil
    var sourceInstallation: String? = nil
    /// Account-confirmed debrid-cache snapshot captured at launch, so the player's cached-advance / binge /
    /// failover re-rank (`rankedCandidates` / `best` / `bestCachedResolution`) sees the same cache awareness
    /// the source list ranked with (Beta 26 A2). Default empty keeps every existing request site compiling.
    var debridProviders: DebridProviderSnapshot? = nil
    /// Exact series engine identity confirmed by the launch path. nil keeps engine writes closed.
    var enginePlayerVideoId: String? = nil
    /// yt-direct adaptive pair (trailers / pasted YouTube links): the separate AUDIO stream mpv mounts
    /// alongside the video-only `url` (`--audio-files`). Forces the libmpv engine in TVPlayerView.
    var audioSidecarURL: URL? = nil
    /// True when the user explicitly chose this exact source (a tapped source-list row / quality pick),
    /// false for an auto-pick (Watch Now / a Continue-Watching resume). TVPlayerView honors an explicit
    /// pick on a start-timeout (retries in place) instead of silently hopping to a lower-quality source.
    var wasExplicitPick: Bool = false
    /// True when this play is a Continue-Watching RESUME (directResume). A resume plays its exact stored source
    /// FIRST (like an explicit pick, so a slow warming link retries in place rather than hopping), but on a HARD
    /// load failure it MUST hop to a fresh source instead of dead-ending: a stored debrid link expires, and the
    /// resume's job is to get you watching. Distinct from wasExplicitPick, where a manual source-row tap dead-ends.
    var wasResume: Bool = false
    var preparedUpNext: Bool = false
    var preparedChoice: SeriesSourceSticky.Snapshot? = nil
    var preparedUnproven: Bool = false
    /// "Play from start" (backlog E): start this playback at 0:00 even when a saved resume position exists,
    /// WITHOUT re-running source selection. It rides the SAME source-resolution path as Watch Now / Resume
    /// (so the source is identical, per the play-from-start invariant); only the start position differs. The
    /// stored resume point is left untouched. TVPlayerView reads it to skip its engine/account resume lookup.
    var startFromZero: Bool = false
    /// An explicit start position in seconds: the same idea as `startFromZero` generalized past 0:00. Set by
    /// the Trakt "Resume from <time>" chip, which offers a position another device reported to Trakt. Like
    /// `startFromZero` it changes only WHERE this playback begins, never WHICH source plays, and it leaves
    /// the stored resume point untouched: VortX remains the sole resume authority and re-records its own
    /// position from here as playback proceeds. Takes precedence over `startFromZero` (a caller sets one).
    var startAtSeconds: Double? = nil
    var trackerResume: AcceptedTrackerResume? = nil
    var privatePlayback: PrivatePlaybackSession? = nil
    /// Identity for a queue-admitted launch. The queue token is not a source URL or a watch receipt;
    /// TVPlayerView uses it only to acknowledge accepted first-frame/completion ownership.
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var seriesMixLaunch: SeriesMixStart.Launch? = nil
    var downloadedPlayback: AppleDownloadedPlayback? = nil
    var liveNavigation: LiveChannelNavigation? = nil

    static func downloaded(_ playback: AppleDownloadedPlayback, resume: Double) -> Self {
        .init(url: playback.url, title: playback.record.displayTitle, meta: playback.record.playbackMeta,
              sourceHint: playback.record.qualityText, torrent: false, wasExplicitPick: true,
              startAtSeconds: resume, downloadedPlayback: playback)
    }
}

/// Holds the active playback request. Set it to present the player; clear it to dismiss.
final class PlayerPresenter: ObservableObject {
    /// The request is the single change observed by the shell and mounted detail pages. Stage both
    /// receipts before closing it so they do not independently invalidate those views on open and exit.
    private(set) var playbackCloseReceipt: PlaybackMeta?
    /// The closing request's intended target, retained separately from the first-frame receipt. It is used only
    /// to keep a failed-before-first-frame return on the episode the user tried to play; it is never persisted as
    /// watched/progress/scrobble state and is cleared when a newer request begins.
    private(set) var playbackCloseAttempt: PlaybackMeta?
    private var receiptState = EpisodeReturnReceiptState<UUID, PlaybackMeta>()

    // A private close has no episode receipt. Avoid jumping to an older ordinary resume point.
    private(set) var closedPrivatePlayback = false
    private(set) var requestGeneration = UUID()
    @Published var request: PlaybackRequest? {
        didSet {
            closedPrivatePlayback = request == nil && oldValue?.privatePlayback != nil
            if request?.id != oldValue?.id { requestGeneration = UUID() }
            if request?.torrent == true && PlaybackSettings.torrentsDisabled {
                request = nil
            }
            if let request {
                receiptState.begin(requestID: request.id)
                playbackCloseReceipt = nil
                playbackCloseAttempt = nil
            } else if let closing = oldValue,
                      receiptState.activeRequestID == closing.id {
                _ = receiptState.recordAttempt(closing.meta, requestID: closing.id)
                playbackCloseReceipt = receiptState.close(requestID: closing.id)
                playbackCloseAttempt = receiptState.closedAttempt?.meta
            }
        }
    }

    func recordCommittedPlayback(_ meta: PlaybackMeta, requestID: UUID) {
        _ = receiptState.record(meta, requestID: requestID)
    }

    @MainActor func presentDownloaded(
        _ candidate: AppleDownloadedPlayback, core: CoreBridge,
        replacing expectedRequestID: UUID? = nil,
        displayedResume: Double? = nil,
        requiresConfirmedOffline: Bool = false,
        onUnavailable: (@MainActor () -> Void)? = nil,
        stillCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        guard request?.id == expectedRequestID, stillCurrent() else { return }
        if requiresConfirmedOffline, !ConnectivityMonitor.shared.hasConfirmedOfflinePath {
            onUnavailable?()
            return
        }
        let presentation = requestGeneration
        Task { @MainActor in
            let prepared = await candidate.prepareForPlayback(
                core: core, displayedResume: displayedResume,
                refreshSeasonBoundary: expectedRequestID == nil && !requiresConfirmedOffline
            )
            guard !Task.isCancelled, requestGeneration == presentation,
                  request?.id == expectedRequestID, stillCurrent() else { return }
            if requiresConfirmedOffline, !ConnectivityMonitor.shared.hasConfirmedOfflinePath {
                onUnavailable?()
                return
            }
            if let prepared, !requiresConfirmedOffline
                || (prepared.copy.record == candidate.record && prepared.copy.url == candidate.url) {
                let copy = requiresConfirmedOffline
                    ? prepared.copy.requiringConfirmedOfflineAtInitialMount() : prepared.copy
                request = .downloaded(copy, resume: prepared.resume)
            } else if let expectedRequestID {
                close(requestID: expectedRequestID)
            } else {
                onUnavailable?()
            }
        }
    }

    /// Observers of a nil request run before didSet. Record the exact first-frame and attempted
    /// identities here so neither detail page falls back to stale history on a normal player exit.
    @discardableResult
    func close(requestID: UUID) -> Bool {
        guard let closing = request, closing.id == requestID else { return false }
        _ = receiptState.recordAttempt(closing.meta, requestID: requestID)
        playbackCloseReceipt = receiptState.close(requestID: requestID)
        playbackCloseAttempt = receiptState.closedAttempt?.meta
        request = nil
        return true
    }
}

/// Select on an ambient Continue Watching slide: one title page that plays the title the way Library Play does,
/// at the episode and time the slide showed. Its intent is the one-shot permission to start playback.
struct AmbientResumeRoute {
    let id: UUID
    let type: String
    let contentID: String
    let videoID: String?
    let resumeSeconds: Double?
    let intent: RandomPickPlayIntent
}

/// App root, three focus rules learned the hard way:
///  - The shell (and its UITabBarController) is mounted ONCE and never torn down. Conditionally
///    recreating the TabView (the 0.2.9 "root replacement" picker) made UIKit initialize the tab
///    bar's auto-hide offsets against a mid-transition layout, intermittently parking the bar
///    absurdly far offscreen (observed live at y = -1288) where the focus engine cannot summon it:
///    THE vanishing tab bar bug, which did not exist while the shell was permanent (through 0.2.8).
///  - The profile picker presents as a REAL modal (fullScreenCover). UIKit moves focus into actual
///    presentations natively on a Siri remote; the hand-rolled ZStack overlay it replaces could
///    never receive focus on device. (The editor and login covers prove modal focus works here.)
///  - The player presents OVER the live but hidden + disabled shell, so closing it returns to the
///    exact page playback started from; the player's catcher window owns the remote (TVPlayerView).
struct RootView: View {
    @EnvironmentObject private var presenter: PlayerPresenter
    @EnvironmentObject private var profiles: ProfileStore
    private var core: CoreBridge { CoreBridge.shared }   // actions only; not observed, so engine events do not re-render it
    @ObservedObject private var router = DeepLinkRouter.shared   // parked `vortx://` destination (Top Shelf taps)
    @StateObject private var profileAuthentication = AccountAuthenticationPresentation()
    @ObservedObject private var playbackQueue = PlaybackTitleQueue.shared
    @State private var presentedShellCover: ShellCover?
    /// Snapshot the exact item that the current cover acknowledged. SwiftUI may nil the binding before calling
    /// onDismiss; this prevents that setter from clearing a newer queue route or a newer deep link.
    @State private var acknowledgedShellCover: ShellCover?
    @State private var shellCoverDismissing = false
    @State private var shellDismissalReason: ShellDismissalReason = .user
    /// A parked link waiting for a Kids profile's own Continue Watching to load, and when the wait began.
    @State private var linkHold: LinkHold?
    /// Ambient screen (Settings > Ambient screen, off by default): when it appears, and the title a select press
    /// on it asked to resume, played once the ambient screen has gone.
    @StateObject private var ambient = AmbientIdleMonitor()
    @Environment(\.scenePhase) private var scenePhase
    @State private var ambientResume: AmbientResumeRoute?
    @State private var episodeSources: PlayerDestination?
    @State private var pendingAmbientResume: (slide: AmbientSlide, access: RandomPickUIAccess)?

    private struct LinkHold: Equatable {
        let target: DeepLinkDetailTarget
        let since: Date
    }

    /// How long a parked link may wait for a Kids profile's Continue Watching before it is dropped.
    private static let linkHoldLimit: TimeInterval = 10
    /// How often a held link is looked at again while it waits.
    private static let linkHoldPoll: TimeInterval = 1

    private enum ShellDismissalReason {
        case user
        case hostBoundary
    }

    private enum ShellCoverID: Hashable {
        case deepLink(type: String, id: String, action: TopShelfPlan.LinkAction)
        case queueDetail(UUID)
        case queueEditor(UUID)
        case ambientResume(UUID)
        case episodeSources(UUID)
    }

    /// One shell-child cover owns all ordinary detail/editor presentations. Typed IDs remain stable while the
    /// underlying queue ticket/deep-link is alive; a new queue ticket can never be mistaken for its predecessor.
    private enum ShellCover: Identifiable {
        /// A parked link and the action it was decided to present.
        case deepLink(DeepLinkDetailTarget, TopShelfPlan.LinkAction)
        case queueDetail(PlaybackTitleQueue.Route)
        case queueEditor(UUID)
        /// Select on an ambient Continue Watching slide: the title page, playing as Library Play does.
        case ambientResume(AmbientResumeRoute)
        case episodeSources(PlayerDestination)

        var partyPage: WatchPartyPage? {
            guard case let .deepLink(target, _) = self else { return nil }
            return .tv(target.parkedAt)
        }

        var id: ShellCoverID {
            switch self {
            case .deepLink(let target, let action): return .deepLink(type: target.type, id: target.id, action: action)
            case .queueDetail(let route): return .queueDetail(route.id)
            case .queueEditor(let id): return .queueEditor(id)
            case .ambientResume(let route): return .ambientResume(route.id)
            case .episodeSources(let request): return .episodeSources(request.id)
            }
        }
    }

    var body: some View {
        ZStack {
            // Keep the brand canvas visible while the profile picker presents so Home cannot flash underneath.
            Theme.Palette.canvas.ignoresSafeArea()
                // Every press and touch on the remote restarts the ambient countdown. The observer recognises
                // nothing, so the focused control still gets every press.
                .background(AmbientActivityProbe { ambient.noteActivity() })
                // Its own child, because the shell child and the ZStack each already carry a cover.
                .fullScreenCover(isPresented: ambientPresented, onDismiss: ambientDidDismiss) {
                    if let since = ambient.shownSince {
                        AmbientScreen(shownSince: since, calendar: ambient.calendar, onPress: handleAmbientPress)
                    }
                }
            RootTabView(launchReady: shellVisible)
                .modifier(PosterTrailerHost(enabled: shellVisible && presentedShellCover == nil && !shellCoverDismissing))
                .environment(\.tvShellCovered, presentedShellCover != nil || shellCoverDismissing || ambient.phase == .showing)
                .trailerAutoplayCovered(!shellVisible || presentedShellCover != nil || shellCoverDismissing)
                .environment(\.ambientShowing, ambient.phase == .showing)
                // Keep profile/account boundary invalidation mounted while the player covers the shell.
                .modifier(PlaybackTitleQueueBoundaryObserver())
                .opacity(shellVisible ? 1 : 0)
                .disabled(!shellVisible)
                // A `vortx://open` link (today: a Top Shelf tap) opens the title's detail page.
                //
                // Presented as a REAL modal over the shell, wrapped in its own NavigationStack, which is
                // the idiom the Upcoming screen's detail sheet already uses. It deliberately does NOT
                // push into Home's navigation stack: the shell is mounted once and never rebuilt (see the
                // focus rules above), and reaching into a tab's stack from outside is exactly the kind of
                // mid-flight mutation that parked the tab bar offscreen. UIKit moves focus into a real
                // presentation natively, so the Siri remote lands in the detail page and Menu dismisses it
                // back to wherever the user was.
                //
                // Hung on the shell child rather than on the ZStack because the profile picker's cover is
                // already on the ZStack, and two presentation modifiers on ONE view do not both present.
                .fullScreenCover(item: shellCoverBinding, onDismiss: acknowledgeShellCover) { cover in
                    Group {
                        switch cover {
                        case .deepLink(let target, let action):
                            // A link never plays a title by itself: the page opens as any title page does, on the
                            // episode and time a shared link names with Watch focused, and only a link presented as a
                            // trailer hands it the one claim that lets it run its trailer.
                            NavigationStack {
                                DetailView(type: target.type, id: target.id,
                                           initialResumeSeconds: target.startSeconds.map(Double.init),
                                           initialResumeFromLink: true,
                                           linkEpisode: target.episode,
                                           shelfTrailerClaim: shelfTrailerClaim(for: target, presenting: action))
                            }
                        case .queueDetail(let route):
                            NavigationStack {
                                DetailView(type: route.entry.candidate.type,
                                           id: route.entry.candidate.contentID,
                                           autoPlayOnAppear: true,
                                           randomPlayIntent: route.intent,
                                           playbackQueueToken: route.token,
                                           initialVideoID: route.entry.candidate.videoIDHint)
                                    .safeAreaInset(edge: .top) { PlaybackTitleQueueRouteActions(routeID: route.id) }
                            }
                        case .queueEditor:
                            PlaybackTitleQueueEditor()
                        case .episodeSources(let request):
                            NavigationStack { request.page }
                        case .ambientResume(let route):
                            NavigationStack {
                                DetailView(type: route.type, id: route.contentID,
                                           autoPlayOnAppear: true,
                                           randomPlayIntent: route.intent,
                                           initialResumeSeconds: route.resumeSeconds,
                                           initialVideoID: route.videoID)
                            }
                        }
                    }
                    .environment(\.watchPartyPage, cover.partyPage)
                }
            if let req = presenter.request {
                // #76: AVPlayer is now FIRST-CLASS under the full TVPlayerView chrome. Every request goes to
                // TVPlayerView, which picks the engine per stream in `playerSurface` (AVPlayer for HLS / Dolby
                // Vision in an AVPlayer-playable container, libmpv for torrents / MKV / everything else) and
                // demotes AVPlayer to libmpv in place on a load failure. The chrome (control bar, scrubber,
                // panels, failover) renders identically over either engine, and remote input always stays on
                // the UIKit RemoteCatcher, so AVKit never fights the Siri-remote focus engine. `forceMPV` (the
                // last-resort escape hatch) just means TVPlayerView mounts libmpv directly.
                TVPlayerView(url: req.url, title: req.title, meta: req.meta, episodes: req.episodes,
                             seriesInventoryAuthority: req.seriesInventoryAuthority,
                             sourceHint: req.sourceHint, torrent: req.torrent, bingeGroup: req.bingeGroup,
                             headers: req.debridRef == nil ? req.headers : nil, forceMPV: req.forceMPV, shareCaptions: req.shareCaptions,
                             initialEnginePreference: req.initialEnginePreference, isTrailer: req.isTrailer,
                             trailerYouTubeID: req.trailerYouTubeID,
                             trailerStopsEarly: req.trailerStopsEarly,
                             audioSidecarURL: req.audioSidecarURL, debridRef: req.debridRef,
                             initialSourceStream: req.sourceStream,
                             initialSourceAddon: req.sourceAddon,
                             initialSourceInstallation: req.sourceInstallation,
                             initialEnginePlayerVideoId: req.enginePlayerVideoId,
                             debridProviders: req.debridProviders,
                             startedFromExplicitPick: req.wasExplicitPick, startedFromResume: req.wasResume, startedPreparedUpNext: req.preparedUpNext,
                             initialPreparedChoice: req.preparedChoice, initialPreparedUnproven: req.preparedUnproven,
                             startFromZero: req.startFromZero, startAtSeconds: req.startAtSeconds,
                             trackerResume: req.trackerResume,
                             privatePlayback: req.privatePlayback,
                             playbackQueueToken: req.playbackQueueToken,
                             onPlaybackIdentityCommitted: {
                                 presenter.recordCommittedPlayback($0, requestID: req.id)
                             },
                             onSeriesMixStarted: { started in
                                 guard presenter.request?.id == req.id else { return }
                                 req.seriesMixLaunch?.accept(started)
                             },
                             // Tear down the engine Player on a genuine exit so a stale Player from this session
                             // cannot absorb the next title's TimeChanged ticks (matches iOS onClose). onClose is
                             // the single user-exit choke point (leavePlayback routes through it); a request-id
                             // rebuild fires onDisappear, not onClose, so an in-session source switch is untouched.
                             liveNavigation: req.liveNavigation,
                             ownsLivePresentation: { presenter.request?.id == req.id },
                             downloadedPlayback: req.downloadedPlayback,
                             onDownloadedAdvance: { candidate in
                                 guard presenter.request?.id == req.id else { return }
                                 core.unloadEnginePlayer()
                                 presenter.presentDownloaded(candidate, core: core, replacing: req.id)
                             },
                             onClose: {
                                 guard presenter.request?.id == req.id else { return }
                                 if req.privatePlayback == nil { core.unloadEnginePlayer() }
                                 presenter.close(requestID: req.id)
                             })
                    .environment(\.chooseEpisodeSources, { request in
                        guard presenter.request?.id == req.id, episodeSources == nil, request.canPresent else { return false }
                        episodeSources = .sources(request)
                        return true
                    })
                    .environment(\.offerPostPlay, { request in
                        guard presenter.request?.id == req.id, req.seriesMixLaunch == nil,
                              episodeSources == nil, router.detailTarget == nil, ambientResume == nil,
                              request.canPresent else { return false }
                        episodeSources = .postPlay(request)
                        return true
                    })
                    .environment(\.choosePlayerTitle, { request in
                        guard presenter.request?.id == req.id, episodeSources == nil, request.canPresent else { return false }
                        episodeSources = .title(request)
                        return true
                    })
                    .id(req.id)   // clean player teardown per request
            }
        }
        .fullScreenCover(isPresented: pickerPresented) {
            ProfilePickerView(authentication: profileAuthentication, pickerPresentation: profiles.pickerPresentation())
                .onAppear { DiagnosticsLog.log("profile", "TV picker appeared") }
        }
        .modifier(WatchPartyLifetime())
        .modifier(ProfilePickerRecoveryOffer(profiles: profiles, canPresent: presenter.request == nil && presentedShellCover == nil))
        .onAppear {
            syncShellCover()
            ambient.start()
            updateAmbientBlock()
        }
        .onChange(of: shellVisible) { _, _ in updateAmbientBlock() }
        .onChange(of: presentedShellCover?.id) { _, _ in updateAmbientBlock() }
        .onChange(of: scenePhase) { _, _ in updateAmbientBlock() }
        .onChange(of: playbackQueue.change) { _, _ in syncShellCover() }
        .onChange(of: router.detailTarget) { _, _ in syncShellCover() }
        // A link held for a Kids profile is looked at again when Continue Watching changes. The publisher fires
        // before the new value is stored, so the look waits one main-queue turn.
        .onReceive(core.$continueWatching) { _ in
            guard linkHold != nil else { return }
            DispatchQueue.main.async { syncShellCover() }
        }
        // Re-sync the bar's visibility after playback ends: two shots, because the desync can
        // assert itself after the first layout settles.
        .onChange(of: presenter.request?.id) {
            // Dismiss a queue/deep-link cover as soon as the sibling player mounts. The player remains the
            // foreground even while its source is loading or showing an error; the queue ticket stays pending
            // because host-boundary dismissal never calls dismissRoute.
            syncShellCover()
            // The title now playing is the one the publication on leaving the player puts first, so its wide
            // image is asked for now. The writer decides whether this profile and group allow it.
            if let meta = presenter.request?.meta {
                TopShelfSnapshotWriter.prefetchWideArtwork(type: meta.type, id: meta.libraryId)
            }
            guard presenter.request == nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { TabBarHealer.heal("player-closed") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { TabBarHealer.heal("player-closed+3s") }
            // Republish the Top Shelf on playback EXIT: what you just watched is the thing the Home
            // screen should now be offering to resume. Delayed a beat so the engine has landed the play
            // record first, otherwise the snapshot captures the pre-play progress. Home's own re-seed
            // also publishes, so this is the freshness pass for the case where the user leaves the app
            // straight from the player and never lands back on Home. Cheap and self-deduping: the store
            // diffs content and writes nothing when the shelf has not actually moved.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { TopShelfSnapshotWriter.publishCurrent() }
        }
        // The picker dismissing (or a profile switch settling) makes the shell visible again; re-assert
        // the bar in case it desynced while hidden, so the menu is never missing on return (issue #75).
        .onChange(of: profiles.needsPicker) {
            syncShellCover()
            guard !profiles.needsPicker, presenter.request == nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { TabBarHealer.heal("picker-dismissed") }
        }
    }

    /// Cold start with a real choice, or Settings' "Switch Profile". Dismissing with Menu counts
    /// as picking the current profile, so the binding's setter just marks the launch as picked.
    /// Home stays hidden until a profile is settled: while the picker is owed (more
    /// than one profile, none chosen this launch) the shell is invisible, so nothing
    /// of the main profile leaks out before the picker arrives.
    private var shellVisible: Bool {
        presenter.request == nil && !profiles.needsPicker && !profileAuthentication.blocksDismissal
    }

    private var pickerPresented: Binding<Bool> {
        Binding(
            get: { profileAuthentication.blocksDismissal || (profiles.needsPicker && presenter.request == nil) },
            set: { presented in
                guard !profileAuthentication.blocksDismissal else { return }
                if !presented { profiles.pickedThisLaunch = true }
            }
        )
    }

    /// A host dismissal preserves queue and deep-link routes across player and profile transitions.
    /// An ambient resume instead retires its one-shot route as soon as the player takes over.
    private var shellCoverBinding: Binding<ShellCover?> {
        let expectedID = presentedShellCover?.id
        return Binding(
            get: { presentedShellCover },
            set: { incoming in
                guard case nil = incoming, let current = presentedShellCover,
                      current.id == expectedID else { return }
                // Preserve the exact acknowledgement, but revoke pending source work immediately when
                // the viewer cancels. An old binding's late nil cannot dismiss a newer cover identity.
                shellDismissalReason = .user
                shellCoverDismissing = true
                presentedShellCover = nil
                dismissShellCover(current)
            }
        )
    }

    private func acknowledgeShellCover() {
        let dismissed = acknowledgedShellCover
        let reason = shellDismissalReason
        acknowledgedShellCover = nil
        shellCoverDismissing = false
        shellDismissalReason = .user
        if case .user = reason, let dismissed { dismissShellCover(dismissed) }
        presentedShellCover = nil
        // Route selection is deliberately deferred until the old cover is gone. A queue completion can have
        // published a successor while the old detail was still animating away.
        DispatchQueue.main.async { syncShellCover() }
    }

    private func beginHostDismissal() {
        shellDismissalReason = .hostBoundary
        shellCoverDismissing = true
        presentedShellCover = nil
    }

    private func dismissShellCover(_ cover: ShellCover) {
        switch cover {
        case .deepLink(let target, _):
            // Clear only the exact link the cover displayed. A newer link remains parked.
            guard router.detailTarget == target else { return }
            router.detailTarget = nil
        case .queueDetail(let route):
            playbackQueue.dismissRoute(route.id)
        case .queueEditor(let id):
            playbackQueue.dismissEditor(id)
        case .episodeSources(let request):
            if episodeSources?.id == request.id { episodeSources = nil }
        case .ambientResume(let route):
            guard ambientResume?.id == route.id else { return }
            route.intent.revoke()
            ambientResume = nil
        }
    }

    // MARK: Ambient screen

    /// Ambient never appears during playback, over a profile picker or PIN, over another cover, or while the
    /// app is not in the foreground.
    private func updateAmbientBlock() {
        let blocked = !shellVisible || presentedShellCover != nil || scenePhase != .active
        ambient.setBlocked(blocked, playbackActive: presenter.request != nil)
    }

    private var ambientPresented: Binding<Bool> {
        Binding(
            get: { ambient.phase == .showing && ambient.shownSince != nil },
            set: { presented in if !presented { ambient.dismissed() } }
        )
    }

    /// Any press closes the ambient screen without doing anything else, except select on a Continue Watching
    /// slide, which resumes that title once the ambient screen has gone.
    private func handleAmbientPress(_ press: AmbientIdle.Press, _ slide: AmbientSlide, _ access: RandomPickUIAccess?) {
        let outcome = AmbientIdle.pressOutcome(phase: ambient.phase, press: press, resumable: slide.resumable)
        pendingAmbientResume = nil
        if outcome == .resume, let access, !AmbientIdle.usesGenericArt(),
           access.isCurrent(profiles: profiles, core: core) {
            pendingAmbientResume = (slide, access)
        }
        ambient.dismissed()
    }

    private func ambientDidDismiss() {
        guard let (slide, access) = pendingAmbientResume else { return }
        pendingAmbientResume = nil
        guard slide.resumable, shellVisible, presentedShellCover == nil, scenePhase == .active,
              !AmbientIdle.usesGenericArt(), access.isCurrent(profiles: profiles, core: core) else { return }
        let routeID = UUID()
        let intent = RandomPickPlayIntent(ticketID: routeID, access: access) { ambientResume?.id == routeID }
        ambientResume = AmbientResumeRoute(id: routeID, type: slide.type, contentID: slide.id,
                                           videoID: slide.videoID, resumeSeconds: slide.resumeSeconds,
                                           intent: intent)
        syncShellCover()
    }

    /// Synchronizes one shell-child presentation owner. Queue detail has priority over a parked deep link,
    /// but the deep link is never destroyed while waiting. Queue detail dismisses when a player request mounts;
    /// the source-admitted queue receipt remains pending until that player accepts its actual first frame.
    private func syncShellCover() {
        // The shared manager owns the original profile/account boundary. Refresh it before any host
        // presentation decision; this does not replace the manager's captured-owner guards.
        playbackQueue.invalidateIfNeeded()
        guard !shellCoverDismissing else { return }
        if let presented = presentedShellCover {
            switch presented {
            case .deepLink(let target, _):
                guard shellVisible, router.detailTarget == target else {
                    beginHostDismissal(); return
                }
            case .queueDetail(let route):
                guard shellVisible, playbackQueue.route?.id == route.id else {
                    beginHostDismissal(); return
                }
            case .queueEditor(let id):
                guard shellVisible, playbackQueue.editorID == id else {
                    beginHostDismissal(); return
                }
            case .episodeSources(let request):
                guard shellVisible, episodeSources?.id == request.id, request.canPresent else {
                    dismissShellCover(presented)
                    beginHostDismissal(); return
                }
            case .ambientResume(let route):
                // Starting playback dismisses this title page, so leaving playback returns to the shell.
                // A profile or account change also ends this route.
                guard shellVisible, ambientResume?.id == route.id,
                      route.intent.routeIsCurrent(core: core, profiles: profiles) else {
                    dismissShellCover(presented)
                    beginHostDismissal(); return
                }
            }
            return
        }
        if let request = episodeSources, !shellVisible || !request.canPresent {
            // Never replay an old failed episode after another player, picker or queue takes over.
            episodeSources = nil
        }
        guard shellVisible else { return }
        let next: ShellCover?
        if let route = ambientResume {
            guard route.intent.routeIsCurrent(core: core, profiles: profiles) else {
                route.intent.revoke()
                ambientResume = nil
                return
            }
            next = .ambientResume(route)
        } else if let route = playbackQueue.route {
            next = .queueDetail(route)
        } else if let editorID = playbackQueue.editorID {
            next = .queueEditor(editorID)
        } else if let request = episodeSources {
            next = .episodeSources(request)
        } else if let target = router.detailTarget {
            // Decided here, where the title page would be presented, because the profile picker and a PIN have
            // run by now: the link may have arrived before either.
            let isKids = profiles.active?.isKids == true
            let kids = isKids ? kidsContinueWatching(target) : (loaded: false, contains: false)
            switch TopShelfPlan.linkDecision(
                requested: target.action, isKids: isKids, selectionLoaded: kids.loaded,
                isInContinueWatching: kids.contains,
                isPublishedRecommendation: TopShelfSnapshotWriter.isPublishedRecommendation(type: target.type, id: target.id),
                trailersEnabled: RemoteConfig.snapshot.isFeatureOn("trailers", default: true)) {
            case .present(let action):
                linkHold = nil
                next = .deepLink(target, action)
            case .hold:
                holdLink(target)
                return
            case .drop:
                dropLink(target)
                return
            }
        } else {
            next = nil
        }
        guard let next else { return }
        acknowledgedShellCover = next
        presentedShellCover = next
    }

    /// Keeps `target` parked while a Kids profile's Continue Watching loads, and drops it once it has waited longer
    /// than the limit. The wait starts at the first hold, not when the link was parked, so time spent in the
    /// profile picker does not count against it.
    private func holdLink(_ target: DeepLinkDetailTarget) {
        guard let hold = linkHold, hold.target == target else {
            linkHold = LinkHold(target: target, since: Date())
            lookAgainWhileHeld(target)
            return
        }
        guard Date().timeIntervalSince(hold.since) > Self.linkHoldLimit else { return }
        dropLink(target)
    }

    /// Looks at a held link again every second while it waits, and once more just after the limit. The engine's
    /// Continue Watching announces itself, but a selection from Trakt or SIMKL does not, so without these looks a
    /// Kids profile on either would wait the whole limit for a link it may open; and a selection that never loads
    /// still ends the wait. A look does nothing once the link is presented, dropped or replaced.
    private func lookAgainWhileHeld(_ target: DeepLinkDetailTarget) {
        let delays: [TimeInterval] = Array(stride(from: Self.linkHoldPoll, to: Self.linkHoldLimit, by: Self.linkHoldPoll))
            + [Self.linkHoldLimit + 0.5]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard linkHold?.target == target else { return }
                syncShellCover()
            }
        }
    }

    /// Forgets `target` without presenting anything. Only the exact link decided is cleared; a newer one stays parked.
    private func dropLink(_ target: DeepLinkDetailTarget) {
        linkHold = nil
        DiagnosticsLog.log("deeplink", "dropped for a Kids profile")
        guard router.detailTarget == target else { return }
        router.detailTarget = nil
    }

    /// Whether the active Kids profile's own Continue Watching has loaded, and whether it holds the link's title. It
    /// is the selection the shelf publishes for that profile. One that is not current for the profile, or still
    /// empty, has not loaded: the link waits for it rather than being dropped before the engine has answered.
    private func kidsContinueWatching(_ target: DeepLinkDetailTarget) -> (loaded: Bool, contains: Bool) {
        let snapshot = TopShelfSnapshotWriter.publicationSnapshot(core: core, profiles: profiles)
        guard snapshot.intent.isCurrent(core: core, profiles: profiles), !snapshot.selection.items.isEmpty else {
            return (loaded: false, contains: false)
        }
        let contains = snapshot.selection.items.contains { (item: CoreCWItem) -> Bool in
            item.type == target.type && item.id == target.id
        }
        return (loaded: true, contains: contains)
    }

    /// The claim the title page of a link asks before it runs its trailer: none unless the link was decided to
    /// present a trailer, and then true once for that parked link.
    private func shelfTrailerClaim(for target: DeepLinkDetailTarget,
                                   presenting action: TopShelfPlan.LinkAction) -> (@MainActor () -> Bool)? {
        guard action == .trailer else { return nil }
        let claim: @MainActor () -> Bool = { () -> Bool in DeepLinkRouter.shared.claimTrailer(for: target) }
        return claim
    }
}

/// The warning and the QR code share one focus scope. Only Select starts the sign-in request.
private struct TVSyncSignInNotice: View {
    @EnvironmentObject private var sync: VortXSyncManager
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var presenter: PlayerPresenter
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @Environment(\.tvShellCovered) private var shellCovered
    let available: () -> Bool
    @Binding var reservesShell: Bool
    @Namespace private var noticeFocus
    @State private var pairing = false
    @State private var presentingNotice = false
    @State private var sheetAppeared = false
    @State private var lastActivity = UUID()
    @State private var lastEligibleViewer: PlaybackMutationTarget?
    @State private var pendingSignIn: Request?
    @State private var signInSheet: Request?

    private struct Request {
        let id = UUID()
        let viewer: PlaybackMutationTarget
        let owner: CoreBridge.NativeNavigationTarget
    }

    private var eligibleViewer: PlaybackMutationTarget? {
        guard available(), sync.shouldPresentSyncSignInNotice, presenter.request == nil, !playback.playerActive,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              profiles.nativeProfileError == nil else { return nil }
        let core = CoreBridge.shared
        let target = core.captureNativePlaybackTarget()
        guard case .native(let binding?) = target, case .account(let id) = binding.credential.scope,
              id.uuidString.lowercased() == sync.account?.id,
              core.isUnrestrictedActiveAdult(target) else { return nil }
        return target
    }

    private var noOtherPresentation: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
        else { return false }
        return root.presentedViewController == nil && !root.isBeingDismissed
    }

    private struct QuietHome: Equatable {
        let viewer: PlaybackMutationTarget
        let input: UUID
    }

    private func interacted() {
        guard !reservesShell else { return }
        lastActivity = UUID()
        pendingSignIn = nil
    }

    private func waitForQuietHome(_ quiet: QuietHome) async {
        let core = CoreBridge.shared
        guard let owner = core.captureNativeNavigationTarget() else { return }
        do {
            try await Task.sleep(for: .seconds(3))
            while !Task.isCancelled, !reservesShell, available(), lastActivity == quiet.input,
                  core.nativeNavigationTargetIsCurrent(owner) {
                if eligibleViewer == quiet.viewer {
                    if noOtherPresentation {
                        guard core.nativeNavigationTargetIsCurrent(owner) else { return }
                        queueSignIn(for: quiet.viewer, owner: owner)
                        return
                    }
                } else {
                    // A merge briefly removes playback access without changing the navigation owner.
                    guard case .native(nil) = core.captureNativePlaybackTarget() else { return }
                }
                // The picker or update prompt can still be dismissing after its binding clears.
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch { return }
    }

    private func queueSignIn(for viewer: PlaybackMutationTarget, owner: CoreBridge.NativeNavigationTarget) {
        guard pendingSignIn == nil, available(), !reservesShell, noOtherPresentation else { return }
        pendingSignIn = Request(viewer: viewer, owner: owner)
    }

    private func presentSignIn(_ request: Request) async {
        defer { if pendingSignIn?.id == request.id { pendingSignIn = nil } }
        let core = CoreBridge.shared
        guard await core.settleSyncSignInViewer(request.owner) else { return }
        // A second sheet can appear while the account settles. Keep waiting only for this viewer.
        while !Task.isCancelled, pendingSignIn?.id == request.id, !reservesShell, available(),
              core.nativeNavigationTargetIsCurrent(request.owner) {
            if eligibleViewer == request.viewer {
                if noOtherPresentation {
                    guard core.nativeNavigationTargetIsCurrent(request.owner) else { return }
                    signInSheet = request
                    reservesShell = true
                    presentingNotice = true
                    return
                }
            } else {
                guard case .native(nil) = core.captureNativePlaybackTarget() else { return }
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func beginPairing(_ request: Request) {
        guard presentingNotice, !mustYieldScreen, signInSheet?.id == request.id,
              CoreBridge.shared.nativeNavigationTargetIsCurrent(request.owner) else { return }
        pairing = true
    }

    private var mustYieldScreen: Bool {
        shellCovered || presenter.request != nil || playback.playerActive
    }

    private func keepsSheet(_ request: Request, eligible: PlaybackMutationTarget?, blocked: Bool) -> Bool {
        // A scene pause or an account merge can temporarily hide the binding.
        // A Top Shelf link or incoming player needs the presentation slot.
        !mustYieldScreen && !blocked && (eligible == nil || eligible == request.viewer)
            && CoreBridge.shared.nativeNavigationTargetIsCurrent(request.owner)
    }

    private var retainedSheet: Request? {
        guard let request = signInSheet, sync.shouldPresentSyncSignInNotice,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              profiles.nativeProfileError == nil, !ProfileStore.activeIsKids() else { return nil }
        let core = CoreBridge.shared
        let target = core.captureNativePlaybackTarget()
        let temporarilyMissing: Bool
        if case .native(nil) = target { temporarilyMissing = true } else { temporarilyMissing = false }
        guard keepsSheet(request, eligible: temporarilyMissing ? nil : target,
                         blocked: !temporarilyMissing && !core.isUnrestrictedActiveAdult(target))
        else { return nil }
        return request
    }

    private func answerSignIn(_ request: Request) {
        guard presentingNotice, !mustYieldScreen, signInSheet?.id == request.id,
              CoreBridge.shared.nativeNavigationTargetIsCurrent(request.owner) else { return }
        sync.dismissSyncSignInNotice()
        presentingNotice = false
    }

    private func retireSignIn() {
        presentingNotice = false
        // A player or deep link can take the slot before SwiftUI presents the sheet.
        // No dismissal callback is guaranteed in that case.
        if !sheetAppeared { finishSignIn() }
    }

    private func finishSignIn() {
        // A system dismissal or a profile switch is not an answer. Keep the
        // shell reserved until the dismissal animation actually completes.
        signInSheet = nil
        sheetAppeared = false
        pairing = false
        reservesShell = false
    }

    /// A redraw during a merge must not cancel the existing quiet timer. Only
    /// keep the task key here. The request still needs the real playback binding.
    private var temporarilyHiddenViewer: PlaybackMutationTarget? {
        guard let lastEligibleViewer, available(), sync.shouldPresentSyncSignInNotice,
              case .native(nil) = CoreBridge.shared.captureNativePlaybackTarget() else { return nil }
        return lastEligibleViewer
    }

    var body: some View {
        let viewer = reservesShell ? nil : eligibleViewer ?? temporarilyHiddenViewer
        let quiet = viewer.map { QuietHome(viewer: $0, input: lastActivity) }
        let sheet = retainedSheet
        Color.clear.frame(width: 0, height: 0)
        .background {
            if viewer != nil || pendingSignIn != nil {
                AmbientActivityProbe(onActivity: interacted)
                    .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                        guard let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                              !update.focusHeading.isEmpty,
                              update.previouslyFocusedItem !== update.nextFocusedItem else { return }
                        interacted()
                    }
            }
        }
        .task(id: quiet) {
            // Keep the timer restartable if a press cancels the queued request
            // during a second merge. A restored binding need not cause a redraw.
            lastEligibleViewer = quiet?.viewer
            if let quiet { await waitForQuietHome(quiet) }
        }
        .task(id: pendingSignIn?.id) {
            if let request = pendingSignIn { await presentSignIn(request) }
        }
        .onChange(of: available()) { _, ready in
            if !ready { pendingSignIn = nil }
        }
        .onChange(of: presentingNotice && sheet == nil) { _, retired in
            if retired { retireSignIn() }
        }
        .sheet(isPresented: $presentingNotice, onDismiss: finishSignIn) {
            if let sheet {
                VStack(spacing: Theme.Space.lg) {
                    if pairing {
                        VortXAccountJoinerView(onSignedIn: {
                            if signInSheet?.id == sheet.id { presentingNotice = false }
                        })
                        Button("Cancel") { pairing = false }
                            .buttonStyle(ChipButtonStyle())
                    } else {
                        Label("This TV isn’t saving changes to your account.", systemImage: "exclamationmark.icloud.fill")
                            .font(Theme.Typography.sectionTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .multilineTextAlignment(.center)
                        Button("Sign in again") { beginPairing(sheet) }
                            .buttonStyle(PrimaryActionStyle())
                            .prefersDefaultFocus(true, in: noticeFocus)
                        Button("Not now") { answerSignIn(sheet) }
                            .buttonStyle(ChipButtonStyle())
                    }
                }
                .frame(maxWidth: 860)
                .padding(Theme.Space.xl)
                .focusScope(noticeFocus)
                .vortxDialogSurface()
                .onAppear { sheetAppeared = true }
                .onExitCommand {
                    if pairing { pairing = false } else { answerSignIn(sheet) }
                }
            }
        }
    }
}

/// The app shell: Home · Discover · Library · Add-ons · Search · Settings.
///
/// Uses the native tvOS `TabView` so the top tab bar gets correct focus behaviour for free: tabs switch
/// as focus crosses them, and focus moves cleanly between the tab bar and the page content (up/down). The
/// player no longer depends on the shell being a custom bar, it locks focus on its own catcher while up,
/// so the native tab bar can't steal the remote.
struct RootTabView: View {
    @Environment(\.simpleViewOptions) private var simpleViewOptions
    let launchReady: Bool

    @Environment(\.scenePhase) private var scenePhase
    @GlassDeviceTier private var tabBarTier
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var theme: ThemeManager
    @ObservedObject private var updates = UpdateChecker.shared
    /// Observed only to SKIP arming the seeding nag while something is playing (the player covers the
    /// shell); the same shared object RootView drives the player with.
    @EnvironmentObject private var presenter: PlayerPresenter
    /// Phase-0 seeding nag (com.vortx move): armed once per launch by MoveSeeding.armLaunchNag.
    @State private var showSeedingNag = false
    @State private var showReconnectNotice = false
    @State private var homeTrailerExpanded = false
    @State private var selection = 0
    @StateObject private var navigation = TVTabNavigation()
    @Environment(\.tvShellCovered) private var shellCovered
    @State private var homePartyActivation = UUID()
    @ObservedObject private var partyLobby = WatchPartyLobby.shared
    private var showsPartyTab: Bool { launchReady && partyLobby.eligible }
    private var canOfferSyncSignIn: Bool {
        launchReady && presenter.request == nil && scenePhase == .active && selection == 0
            && !navigation.homeHasDestination && !navigation.hasDestination(tab: 0)
            && !shellCovered && updates.prompt == nil && !showSeedingNag
            && !homeTrailerExpanded
    }

    // Per-tab identity token. Each tab owns its own NavigationStack whose pushed pages persist
    // while the tab stays alive (tvOS keeps tabs mounted). Bumping the token of the tab you LEAVE
    // changes that tab's view identity, so the next time you open it SwiftUI rebuilds it fresh at
    // its root instead of re-showing the detail page you had pushed (the "Search still shows the
    // series I opened" bug). Cheap because the data lives in CoreBridge, not in the view.
    @State private var resetTokens = [Int](repeating: 0, count: 7)
    /// Per-tab bar visibility (#117): hide Live / Discover / Library / Search from the bar (Settings >
    /// Tab bar). Home, Add-ons, and Settings are not hideable, so the shell always keeps its landing
    /// anchor and the way back to this setting. Live's value is seeded from the legacy
    /// stremiox.hideLiveTab toggle in init; selection heals to Home whenever the active tab is hidden
    /// (the onChange observers below), so the TabView never points at a tag that no longer exists.
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false
    @AppStorage(TabBarPrefs.hideDiscover) private var hideDiscoverTab = false
    @AppStorage(TabBarPrefs.hideLibrary) private var hideLibraryTab = false
    @AppStorage(TabBarPrefs.hideSearch) private var hideSearchTab = false
    /// Live connectivity (#120): drives the quiet "You're offline" chip and the one-shot offline
    /// launch routing below. The monitor debounces changes, so a brief flap never thrashes the shell.
    @ObservedObject private var connectivity = ConnectivityMonitor.shared
    /// One-shot latch for the offline LAUNCH routing (#120): set when the monitor's first verdict is
    /// consumed, so no later connectivity change can ever move tabs (mid-session offline = chip only).
    @State private var offlineLaunchRouted = false

    /// Seed the per-tab Live key from the legacy toggle before the first @AppStorage read, so a user
    /// who had hidden Live keeps it hidden across the #117 generalization.
    init(launchReady: Bool) {
        self.launchReady = launchReady
        TabBarPrefs.migrateLegacyLiveKey()
    }

    /// The tvOS scroll-to-top key for a tab tag, matching the `TabScrollKeys` the screens observe.
    /// tvOS `TabView` selection uses integer tags; only Home / Discover / Library carry a scrollable
    /// hero screen wired for scroll-to-top. Search / Add-ons / Settings are lists or their own
    /// containers, and Live (tag 6) is an EPG grid, so they are intentionally omitted here (returning
    /// nil means a re-select is a plain no-op, not a bump nobody observes).
    private func scrollKey(for tag: Int) -> String? {
        switch tag {
        case 0: return TabScrollKeys.home
        case 1: return TabScrollKeys.discover
        case 2: return TabScrollKeys.library
        default: return nil
        }
    }

    /// Human-readable name for a tab tag, used for VXProbe route/nav probes. Matches the tab tags
    /// (Live 6, Search 4, Add-ons 3, Settings 5) so a diagnostic log names the screen the user is on.
    static func tabName(_ tag: Int) -> String {
        switch tag {
        case 0: return "Home"
        case 1: return "Discover"
        case 2: return "Library"
        case 3: return "Add-ons"
        case 4: return "Search"
        case 5: return "Settings"
        case 6: return "Live"
        case 7: return "Watch Party"
        default: return "tab\(tag)"
        }
    }

    /// Selection binding that turns a re-select of the ALREADY-active tab into a scroll-to-top signal.
    /// tvOS `TabView` calls this setter when the user activates a tab item; when the new value equals the
    /// current selection (re-tapping the active tab) we bump that tab's token instead of a no-op set, so
    /// the mounted screen scrolls to its top. A genuine tab switch sets `selection` as before.
    private var selectionBinding: Binding<Int> {
        Binding(
            get: { selection },
            set: { newValue in
                if newValue == selection, let key = scrollKey(for: newValue) {
                    // Focus may fall onto the selected tab while a destination changes
                    // controls. Keep the originating rail and its saved focus in place.
                    if !navigation.hasDestination(tab: selection) { TabScrollToTop.shared.bump(key) }
                } else {
                    selection = newValue
                }
            }
        )
    }

    /// Only the selected tab, and none while the player covers the shell, follows engine events live.
    private func engineVisible(_ tag: Int) -> Bool { selection == tag && presenter.request == nil }

    private var browsingTabs: some View {
        TabView(selection: selectionBinding) {
            HomeView(isActive: selection == 0).id(resetTokens[0])
                .modifier(TopShelfPreviewWatch())
                .onPreferenceChange(TrailerExpandedKey.self) { [binding = $homeTrailerExpanded] in binding.wrappedValue = $0 }
                .environment(\.tvHomePartyActivation, launchReady && presenter.request == nil ? $homePartyActivation : nil)
                .environment(\.engineObservationActive, engineVisible(0))
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            // Discover / Live / Library / Search are the hideable tabs (#117): each drops out of the
            // TabView entirely when its Settings > Tab bar toggle hides it, and the matching .onChange
            // below heals the selection to Home so the TabView never points at a missing tag.
            if !hideDiscoverTab {
                DiscoverView().id(resetTokens[1])
                    .environment(\.engineObservationActive, engineVisible(1))
                    .tabItem { Label("Discover", systemImage: "safari.fill") }.tag(1)
            }
            // Live TV sits after Discover. Tags 0-5 were already taken (Search uses 4, Add-ons 3),
            // so Live takes the next free tag 6 and reset slot 6, the selection-reset .onChange
            // below stays in bounds against the resized 7-slot array.
            if !hideLiveTab {
                LiveView().id(resetTokens[6])
                    .environment(\.engineObservationActive, engineVisible(6))
                    .tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }.tag(6)
            }
            if !hideLibraryTab {
                LibraryView().id(resetTokens[2])
                    .environment(\.engineObservationActive, engineVisible(2))
                    .tabItem { Label("Library", systemImage: "books.vertical.fill") }.tag(2)
            }
            if !hideSearchTab {
                NavigationStack { SearchView().background(TVTabStackAnchor(tab: 4)) }.id(resetTokens[4])
                    .environment(\.engineObservationActive, engineVisible(4))
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(4)
            }
            AddonsView().id(resetTokens[3])
                .environment(\.engineObservationActive, engineVisible(3))
                .tabItem { Label("Add-ons", systemImage: "puzzlepiece.extension.fill") }.tag(3)
            SettingsView().id(resetTokens[5])
                .environment(\.engineObservationActive, engineVisible(5))
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag(5)
            if showsPartyTab {
                ZStack {
                    if engineVisible(7) {
                        TVWatchPartyTab { selection = 0 }
                    } else {
                        Color.clear
                    }
                }
                .tabItem { Label("Watch Party", systemImage: "person.2.fill") }.tag(7)
            }
        }
        .tint(theme.accent)
    }

    var body: some View {
        // A TabView inset can cover the focused poster's caption on tvOS. Measure the
        // entire tab above the notices so Home retains its full scrolling viewport.
        VStack(spacing: 0) {
            browsingTabs
                .modifier(ViewerTypography())
                .padding(.horizontal, simpleViewOptions.tvHorizontalInset)
                .padding(.vertical, simpleViewOptions.tvVerticalInset)
                .environment(\.tvTabNavigation, navigation)
                .environment(\.tvShellCovered, shellCovered || updates.prompt != nil || showSeedingNag || showReconnectNotice)
                .disablePosterTrailers(updates.prompt != nil || showSeedingNag || showReconnectNotice)
                .trailerAutoplayCovered(updates.prompt != nil || showSeedingNag || showReconnectNotice)
            offlineBanner
            // The presenter stays mounted through dismissal, even if Home becomes covered.
            TVSyncSignInNotice(available: { canOfferSyncSignIn }, reservesShell: $showReconnectNotice)
            if launchReady, presenter.request == nil {
                VStack(spacing: 0) {
                    NativeWatchedMigrationNotice()
                    // The room tab reviews invites itself. Other tabs retain one invisible presenter.
                    if selection != 7 {
                        WatchPartyEntry(activation: homePartyActivation)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(Theme.Palette.canvas)
            }
        }
        .animation(.easeOut(duration: 0.25), value: connectivity.isOffline)
        // Offline-at-LAUNCH routing (#120): the monitor's FIRST verdict (and only that one) may move
        // the initial selection off Home to the Library tab, where the Downloads section
        // (TVDownloadsView) lives, so an Apple TV opened with no connection lands on something usable.
        // Strictly one-shot and pre-navigation: the latch consumes the verdict, and the
        // `selection == 0` guard skips the redirect if the user already moved on their own (a late
        // first verdict must never yank navigation). Going offline MID-SESSION only shows the chip.
        .onReceive(connectivity.$launchOffline) { verdict in
            guard let verdict, !offlineLaunchRouted else { return }
            offlineLaunchRouted = true
            // Never route to a hidden tab (#117 x #120): a user who hid Library keeps the offline
            // chip but stays on Home, the same fallback every other healer uses.
            guard verdict, selection == 0, !navigation.hasDestination(tab: 0), !hideLibraryTab else { return }
            selection = 2   // Library (tag 2): Downloads section + the cached library grid
        }
        // Back/Menu floor, depth-aware. A closer exit handler (search, grid, overlay)
        // still runs first. Only a true Home root leaves Menu to the tvOS shell.
        .onExitCommand(perform: navigation.exitAction(
            tab: selection,
            available: launchReady && !shellCovered && presenter.request == nil
                && updates.prompt == nil && !showSeedingNag && !showReconnectNotice && scenePhase == .active,
            returnHome: { selection = 0 }
        ))
        // Automatic update popup on the shell (never over the player, which replaces this view). Appears once
        // per launch when a newer build exists, and again when the hourly re-check finds a still-newer one.
        .sheet(item: updatePromptBinding, onDismiss: {
            Task { await armSeedingNag() }
        }) { release in
            UpdatePromptView(release: release) {
                updates.dismissPrompt(matching: release.key)
            }
        }
        // Phase-0 seeding nag for the com.vortx move (see MoveSeeding): once per launch, only while this
        // Apple TV still owes its first VortX-account sync. armLaunchNag waits out the splash + the
        // profile picker so the sheet never fights a modal; skipped while something is playing. Always
        // dismissible, never blocks the app.
        .sheet(isPresented: $showSeedingNag, onDismiss: {
            // Menu/back, successful setup, Done, and Not now all close the same launch reminder.
            // Persist the receipt at the sheet boundary so no dismissal path can make it return on
            // every launch of this build. Settings still keys only on the first real sync.
            MoveSeeding.recordLaunchNagDismissal()
            presentUpdateIfReady()
        }) { MoveSeedingNagTV() }
        .task { await armSeedingNag() }
        .onAppear {
            applyTabBarAccent()
            // Same idea as applyTabBarAccent, for the other tvOS system-white default: the UITextField
            // card. Stand it down once at shell appear so every field on tvOS shows the VortX surface
            // authored behind it instead of an opaque near-white slab. See VortXGlass.applyTextFieldAppearance.
            VortXGlass.applyTextFieldAppearance()
            updates.startMonitoring()   // cached result immediately, network at most once per hour
            presentUpdateIfReady()
            let name = Self.tabName(selection)
            VXProbeState.shared.setRoute(name)
            VXProbe.event("nav", "tab \(name)")
        }
        .onChange(of: canOfferSyncSignIn && !showReconnectNotice) { _, ready in
            if ready { presentUpdateIfReady() }
        }
        .onChange(of: launchReady) { _, _ in presentUpdateIfReady() }
        .onChange(of: showsPartyTab) { _, visible in
            if !visible, selection == 7 { selection = 0 }
            applyTabBarAccent()
        }
        .onChange(of: updates.available?.key) { _, _ in presentUpdateIfReady() }
        // A tvOS shell commonly stays mounted across background/foreground, so onAppear cannot be the only
        // automatic check trigger. The checker applies the hourly and single-flight gates itself.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { updates.startMonitoring() }
            else { updates.stopMonitoring() }
        }
        // A manual check may rediscover a release already shown earlier this launch. Its nonce is the explicit
        // request to present again, bypassing the once-per-launch claim while preserving the launch/player gate.
        .onChange(of: updates.forcePresentationNonce) { _, _ in presentUpdateIfReady(force: true) }
        // Reset the tab being LEFT to its root, so returning to it lands on the root page.
        .onChange(of: selection) { old, new in
            navigation.reset(tab: old)
            if old >= 0, old < resetTokens.count { resetTokens[old] += 1 }
            presentUpdateIfReady()
            let name = Self.tabName(new)
            VXProbeState.shared.setRoute(name)
            VXProbe.event("nav", "tab \(name)")
            if new == 3 { VXProbe.logChargedMemory(opening: "add-ons") }
        }
        // If a hideable tab is hidden while it was the selected one (Settings toggle, or synced from
        // another device), fall back to Home so the TabView never points at a tag that no longer exists
        // (the TabBarHealer-adjacent selection heal, one observer per hideable tab).
        .onChange(of: hideLiveTab) { _, hidden in
            if hidden, selection == 6 { selection = 0 }
        }
        .onChange(of: hideDiscoverTab) { _, hidden in
            if hidden, selection == 1 { selection = 0 }
        }
        .onChange(of: hideLibraryTab) { _, hidden in
            if hidden, selection == 2 { selection = 0 }
        }
        .onChange(of: hideSearchTab) { _, hidden in
            if hidden, selection == 4 { selection = 0 }
        }
        // The mounted native bar does not rebuild with SwiftUI material changes. Refresh only its
        // appearance when glass, Performance Auto or system transparency changes effective eligibility.
        // This does not change selection/reset tokens or capture account/profile/theme preferences.
        .onChange(of: tabBarTier) { _, _ in applyTabBarAccent() }
        // The active profile owns the theme: mirror Settings changes into it so they survive a switch.
        .onChange(of: theme.accentID) { applyTabBarAccent(); ProfileStore.shared.captureTheme() }
        .onChange(of: theme.oled) { applyTabBarAccent(); ProfileStore.shared.captureTheme() }
        .onChange(of: theme.textScale) { ProfileStore.shared.captureTheme() }
    }

    /// Quiet, persistent "You're offline" chip (#120), pinned to the bottom of the shell while the
    /// device has no network path. A subdued surface capsule, not an alert: it says the app knows,
    /// points at what still works (Downloads in Library), and clears on its own when connectivity
    /// returns (the monitor's debounced signal, so a brief flap never flashes it). Hit-testing is off
    /// so the focus engine never sees it; the remote keeps driving the tabs and content beneath.
    @ViewBuilder private var offlineBanner: some View {
        if connectivity.isOffline {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 22, weight: .semibold))
                Text("You're offline. Downloads in your Library still play.")
                    .font(Theme.Typography.label)
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.vertical, Theme.Space.sm)
            // glass-Browse: the edge-flush strip preset (shared blur + warm tint, top-highlight only)
            // in place of the flat surface1 capsule + hairline stroke.
            .vortxGlassStrip(edge: .bottom)
            .padding(.bottom, Theme.Space.lg)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The focused / selected tab pill is system white by default; recolor it to the active accent
    /// with dark on-accent ink, and push the appearance onto any live tab bars so an accent change
    /// repaints without a relaunch.
    /// Phase-0 seeding nag arm (com.vortx move): a named method (not an inline closure) so the shell
    /// body's already-tight type-check budget pays nothing for it. Skips arming while something is
    /// playing (the player covers the shell); MoveSeeding gates once-per-launch + needs-seeding.
    private func armSeedingNag() async {
        await MoveSeeding.armLaunchNag {
            guard presenter.request == nil, updates.prompt == nil, !showReconnectNotice,
                  !VortXSyncManager.shared.accountSignInAgainRequired else { return false }
            showSeedingNag = true
            return true
        }
    }

    /// Present only after the real Home shell is visible, never behind the splash, picker, or player.
    private func presentUpdateIfReady(force: Bool = false) {
        guard launchReady, selection == 0, !showSeedingNag, !showReconnectNotice else { return }
        updates.presentAvailableIfNeeded(force: force)
    }

    private var updatePromptBinding: Binding<UpdateChecker.Release?> {
        Binding(get: { updates.prompt }, set: { if $0 == nil { updates.dismissPrompt() } })
    }

    private func applyTabBarAccent() {
        let tier = tabBarTier
        let item = UITabBarItemAppearance()
        let normalInk = UIColor.white
        item.normal.titleTextAttributes = [.foregroundColor: normalInk]
        item.normal.iconColor = normalInk
        let selectedInk = UIColor(Theme.Palette.onAccent)
        item.selected.titleTextAttributes = [.foregroundColor: selectedInk]
        item.selected.iconColor = selectedInk
        item.focused.titleTextAttributes = [.foregroundColor: selectedInk]
        item.focused.iconColor = selectedInk
        let appearance = UITabBarAppearance()
        // tvOS 26 draws glass underneath UITabBarAppearance. Even the default UIKit
        // background adds a second dark material over the floating tab bar.
        switch tier {
        case .liquid:
            appearance.backgroundColor = nil
            appearance.backgroundEffect = nil
            appearance.backgroundImage = nil
        case .frost, .tint:
            appearance.configureWithTransparentBackground()
            appearance.backgroundColor = UIColor(Theme.Palette.accent.opacity(VortXGlass.navigationTint))
        case .solid:
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = UIColor(Theme.Palette.surface1)
        }
        let active = UIColor(Theme.Palette.accent)
        appearance.selectionIndicatorTintColor = tier == .solid ? active : UIColor(VortXGlass.selectedFace(Theme.Palette.accent))
        appearance.inlineLayoutAppearance = item
        appearance.stackedLayoutAppearance = item
        appearance.compactInlineLayoutAppearance = item
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                retintTabBars(under: window.rootViewController, with: appearance, tier: tier)
            }
        }
    }

    private func retintTabBars(under controller: UIViewController?, with appearance: UITabBarAppearance,
                               tier: VortXGlassTier) {
        guard let controller else { return }
        if let tabs = controller as? UITabBarController {
            tabs.tabBar.standardAppearance = appearance
            tabs.tabBar.scrollEdgeAppearance = appearance
            applyTabBarShadow(to: tabs.tabBar, tier: tier)
            tabs.tabBar.setNeedsLayout()
        }
        controller.children.forEach { retintTabBars(under: $0, with: appearance, tier: tier) }
        retintTabBars(under: controller.presentedViewController, with: appearance, tier: tier)
    }

    /// Keep the system glass clear and give the floating menu a light shadow underneath.
    private func applyTabBarShadow(to tabBar: UITabBar, tier: VortXGlassTier) {
        guard tier != .solid else {
            tabBar.layer.shadowOpacity = 0
            return
        }
        let shadow = tier == .liquid ? VortXGlass.Shadow.pill : VortXGlass.Shadow.bar
        tabBar.layer.shadowColor = UIColor(shadow.color).cgColor
        tabBar.layer.shadowOpacity = tier == .liquid ? 0.45 : 1
        tabBar.layer.shadowRadius = shadow.radius
        tabBar.layer.shadowOffset = CGSize(width: shadow.x, height: shadow.y)
        tabBar.clipsToBounds = false
    }
}

/// Re-sync the tab bar's visibility after something full-screen (the player, the system keyboard)
/// takes focus and gives it back. Symptom caught live: focus could sit ON the bar's pills (Right
/// switched tabs) while the bar itself stayed invisible, its container parked offscreen, until a
/// tab change forced a real layout pass. The heal uses the SUPPORTED visibility API (frame surgery
/// on the private container gets stomped by the next layout pass) and logs what it saw, so a
/// failed heal explains itself in the log.
@MainActor
enum TabBarHealer {
    private static let log = Logger(subsystem: "com.stremiox.app", category: "tabbar")

    static func restoreRoot(_ tabs: UITabBarController, settled: Bool) {
        let bar = tabs.tabBar
        let outside = !tabs.view.bounds.intersects(bar.convert(bar.bounds, to: tabs.view))
        var hidden = bar.isHidden
        if #available(tvOS 18.0, *) {
            hidden = hidden || tabs.isTabBarHidden
            if hidden || (settled && outside) {
                // A cancelled visibility transition can leave the bar offscreen even
                // though the controller reports it as visible. Reconcile via UIKit.
                if !tabs.isTabBarHidden { tabs.setTabBarHidden(true, animated: false) }
                tabs.setTabBarHidden(false, animated: false)
            }
        }
        if hidden || outside {
            bar.setNeedsLayout()
            tabs.view.setNeedsLayout()
        }
        VXProbe.log("nav", "root menu settled=\(settled) hidden=\(hidden) outside=\(outside)")
    }

    static func heal(_ reason: String) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                guard let tabs = firstTabBarController(under: window.rootViewController) else { continue }
                let bar = tabs.tabBar
                let container = bar.superview
                let containerY = container?.frame.origin.y ?? .nan
                // Logger interpolation retains value reads, never UIKit references.
                let barHidden = bar.isHidden
                if #available(tvOS 18.0, *) {
                    let controllerHidden = tabs.isTabBarHidden
                    log.info("heal(\(reason, privacy: .public)): containerY=\(containerY, privacy: .public) barHidden=\(barHidden) controllerHidden=\(controllerHidden)")
                    if tabs.isTabBarHidden {
                        tabs.setTabBarHidden(false, animated: false)
                        log.info("heal: setTabBarHidden(false) applied")
                    }
                } else {
                    log.info("heal(\(reason, privacy: .public)): containerY=\(containerY, privacy: .public) barHidden=\(barHidden)")
                }
                // Re-home a parked container as well; harmless if the layout pass recomputes it.
                if let container, container.frame.origin.y < -(max(container.frame.height, 68) * 3) {
                    container.frame.origin.y = -max(container.frame.height, 68)
                    log.info("heal: re-homed parked container")
                }
                tabs.view.setNeedsLayout()
                tabs.view.layoutIfNeeded()
                return
            }
        }
        log.info("heal(\(reason, privacy: .public)): no tab bar controller found")
    }

    private static func firstTabBarController(under controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        if let tabs = controller as? UITabBarController { return tabs }
        for child in controller.children {
            if let tabs = firstTabBarController(under: child) { return tabs }
        }
        return firstTabBarController(under: controller.presentedViewController)
    }
}

/// A normal tab keeps remote navigation available while the lobby outlives the panel.
private struct TVWatchPartyTab: View {
    let onClose: () -> Void
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var lobby = WatchPartyLobby.shared
    @State private var room: WatchPartyPanelModel?
    @State private var mounted = false

    var body: some View {
        // tvOS can insert and remove a cached tab in one pass. Only a tab that
        // survives that pass may claim the room and start an invitation review.
        let ready = mounted && phase == .active
        ZStack {
            if let room, room === lobby.model {
                TVWatchPartyRoomPresentation(model: room, onClose: onClose)
            } else {
                ProgressView("Checking Watch Party…")
            }
        }
        .onAppear { mounted = true }
        .task(id: ready) {
            guard ready, !Task.isCancelled else { return }
            guard let current = lobby.open() else { onClose(); return }
            room = current
        }
        .onChange(of: lobby.model.map(ObjectIdentifier.init)) { _, _ in
            if let room, room !== lobby.model { onClose() }
        }
        .onDisappear {
            mounted = false
            let previous = room
            room = nil
            previous?.closePanel()
        }
    }
}
