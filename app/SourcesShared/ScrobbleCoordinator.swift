import Foundation
import os

/// The single fan-out point from the players + library actions to every external sync provider (Trakt,
/// SIMKL). Fire-and-forget and fully fail-soft, mirroring `WatchSignalClient`'s shape: each entry point
/// is synchronous, reads the gates on the caller's thread (the players call from the main actor, exactly
/// where `markPlaybackWatched` already reads `activeUsesEngineHistory`), claims its once-latch under a
/// lock, then hops to a detached task for the network fan-out. Nothing here ever blocks playback.
///
/// GATES (every push must pass all three, per the lane invariants):
///   1. OVERLAY/GUEST: `ProfileStore.activeUsesEngineHistory` (MAIN profile only). The provider token is
///      a single device-global Keychain slot, so an overlay/guest profile must never push to the owner's
///      external account. Read at the synchronous entry (main thread) and captured before the detached hop.
///   2. Provider signed-in: `provider.isConnected()` (configured + connected), checked in the fan-out.
///   3. Per-provider toggle: `provider.scrobbleEnabled` / `watchlistEnabled` (the @AppStorage switches).
///
/// ONCE-LATCHES (per playback session, mirroring the players' `markedWatched`): the watch record fires
/// from BOTH the 90% marker and the EOF path (and the shared `markPlaybackWatched` chokepoint), so a single
/// `completed` latch makes the definitive watch record fire EXACTLY once per session; `startSent` makes the
/// scrobble start fire once (it gates the start dispatch); `stopSent` makes the sub-completion resume-save
/// stop fire once. SIMKL, which has no live scrobble, only ever sees the completion op, so it can never
/// spam `/sync/history`.
///
/// A session is (item key + playback token). `playbackStarted` resets the latches ONLY when the item OR
/// the token changes, so a same-title recovery re-entry (a stall failover, an AVPlayer->libmpv demote, a
/// same-source retry, a retry reload) re-fires `playbackStarted` with the SAME key + token and the latches
/// SURVIVE: a completion already recorded can never fire a second (duplicate) history record. A genuine
/// rewatch arrives with a fresh per-playback token from the player, so it opens a new session and scrobbles
/// again.
///
/// libraryItem POISON invariant: nothing here touches any engine `libraryItem` field. External state
/// lives only on the providers' own HTTP endpoints; the watch record is a provider history/scrobble call,
/// never an engine watched-mark dispatch.
final class ScrobbleCoordinator: Sendable {
    static let shared = ScrobbleCoordinator()
    private init() {
        TraktAuthBoundary.observe(key: "scrobble-coordinator") { [weak self] _ in
            self?.invalidateTraktSession()
        }
        SIMKLAuthBoundary.observe(key: "scrobble-coordinator") { [weak self] _ in
            self?.invalidateSIMKLSession()
        }
    }

    // MARK: - Session latch state (one checked lock-owned value)

    private struct State: Sendable {
        /// The exact provider sessions captured when this item+player-token lifecycle began. Boundaries clear
        /// only the affected owner, so a later event from an account-A playback can never adopt account B.
        var sessionOwnership = PlaybackScrobbleSessionOwnership<TraktSessionID, SIMKLSessionID>()
        var viewer: TrackerViewer?
        var playbackViewers: [String: TrackerViewer] = [:]
        var startSent = false
        var stopSent = false
        var watchEventID = UUID()
        var traktCompleted = false
        var simklCompleted = false
    }
    private let storage = OSAllocatedUnfairLock(initialState: State())
    /// One network lane for Trakt's stateful start/pause/stop lifecycle. In particular, a slow initial
    /// start must finish before a later pause/stop, or its late arrival would erase the saved pause point.
    private let lifecycleQueue = TraktScrobbleLifecycleQueue()

    /// A stable per-item key. Series episodes key by show+season+episode so an episode switch is a new
    /// session (fresh latches); movies key by the library id.
    private func sessionKey(_ meta: PlaybackMeta) -> String {
        "\(meta.libraryId)|\(meta.videoId)|\(meta.season.map(String.init) ?? "")|\(meta.episode.map(String.init) ?? "")"
    }

    // MARK: - Player transitions (called from the player's main-actor handlers)

    /// Playback started (first frame) or an episode began. Opens a FRESH session (resets every latch and
    /// sends the live scrobble start) ONLY when the item or the playback `token` changed; a same-title
    /// recovery re-entry (same key + token) keeps the latches so a completion recorded before the reload
    /// is not re-sent. `token` is the player's per-playback id (a genuine rewatch supplies a fresh one).
    /// When duration is not known yet, progress is 0 and the real percentage is deferred to a later
    /// pause/resume/stop transition. Routine progress ticks never emit `start`.
    @MainActor func playbackStarted(_ meta: PlaybackMeta, position: Double, duration: Double, sessionToken token: String) {
        guard let viewer = TrackerViewer.capture(),
              TrackerTitle.valid(isSeries: meta.usesSeriesLifecycle, season: meta.season, episode: meta.episode)
        else { return }
        let currentTraktSessionID = ExternalSyncToggle.isOn(ExternalSyncToggle.traktScrobble) ? TraktAuth.storedSessionID : nil
        let currentSIMKLSessionID = ExternalSyncToggle.isOn(ExternalSyncToggle.simklScrobble) ? SIMKLAuth.storedSessionID : nil
        let key = sessionKey(meta)
        let (sendStart, providerSessions) = storage.withLock { state in
            let isFreshPlayback = state.sessionOwnership.beginPlayback(
                itemKey: key,
                playbackToken: token,
                traktSessionID: currentTraktSessionID,
                simklSessionID: currentSIMKLSessionID
            )
            if isFreshPlayback {
                state.watchEventID = UUID()
                state.viewer = viewer
                state.playbackViewers = [
                    "trakt": viewer.scoped(to: ExternalSyncToggle.traktScrobble),
                    "simkl": viewer.scoped(to: ExternalSyncToggle.simklScrobble)
                ]
                state.startSent = false; state.stopSent = false
                state.traktCompleted = false; state.simklCompleted = false
            }
            let sendStart = !state.startSent
            state.startSent = true
            return (sendStart, state.sessionOwnership.snapshot)
        }
        guard sendStart else { return }   // same-session re-entry: the start already fired, do not repeat it
        let sample = TrackerSample(.start, position: position, duration: duration)
        dispatchLifecycle(
            meta,
            progress: sample.progress, sample: sample,
            providerSessions: providerSessions
        ) { ref, provider, session in
            guard provider.capabilities.liveScrobble, provider.scrobbleEnabled else { return }
            await provider.scrobbleStart(ref, session: session)
        }
    }

    /// Playback paused. Live scrobble only; providers without it (SIMKL) are skipped by the capability
    /// guard, so a pause never reaches a history endpoint.
    @MainActor func playbackPaused(_ meta: PlaybackMeta, position: Double, duration: Double, sessionToken: String) {
        guard let providerSessions = attachSession(meta, token: sessionToken) else { return }
        let sample = TrackerSample(.pause, position: position, duration: duration)
        dispatchLifecycle(
            meta,
            progress: sample.progress, sample: sample,
            providerSessions: providerSessions
        ) { ref, provider, session in
            guard provider.capabilities.liveScrobble, provider.scrobbleEnabled else { return }
            await provider.scrobblePause(ref, session: session)
        }
    }

    /// Playback resumed from pause. In Trakt's model a resume is a fresh scrobble start.
    @MainActor func playbackResumed(_ meta: PlaybackMeta, position: Double, duration: Double, sessionToken: String) {
        guard let providerSessions = attachSession(meta, token: sessionToken) else { return }
        let sample = TrackerSample(.start, position: position, duration: duration)
        dispatchLifecycle(
            meta,
            progress: sample.progress, sample: sample,
            providerSessions: providerSessions
        ) { ref, provider, session in
            guard provider.capabilities.liveScrobble, provider.scrobbleEnabled else { return }
            await provider.scrobbleStart(ref, session: session)
        }
    }

    /// Playback stopped (a genuine exit or EOF). At/above the completion threshold this records the watch
    /// once (shared `completed` latch with `watched`); below it, a one-time live scrobble stop saves the
    /// resume/pause point. Duration unknown => percentage deferred (treated as sub-completion, resume-save
    /// only), never a bogus completion.
    @MainActor func playbackStopped(_ meta: PlaybackMeta, position: Double, duration: Double, sessionToken: String) {
        guard let providerSessions = attachSession(meta, token: sessionToken) else { return }
        // EOF ends this play even if a watched callback already recorded completion.
        let completed = storage.withLock { state in
            state.stopSent = true
            return state.traktCompleted
        }
        guard !completed else { return }
        let sample = TrackerSample(.stop, position: position, duration: duration)
        if sample.watched {
            recordCompletion(meta, providerSessions: providerSessions, sample: sample)
            return
        }
        // Sub-completion exit: save a resume/pause point once (live scrobble only).
        dispatchLifecycle(
            meta,
            progress: sample.progress, sample: sample,
            providerSessions: providerSessions
        ) { ref, provider, session in
            guard provider.capabilities.liveScrobble, provider.scrobbleEnabled else { return }
            await provider.scrobbleStop(ref, session: session)
        }
    }

    /// The shared watched chokepoint (`CoreBridge.markPlaybackWatched`): the 90% marker, the EOF path, or
    /// a manual in-player mark. Records the definitive watch exactly once per session.
    @MainActor func watched(_ meta: PlaybackMeta, sessionToken: String) {
        guard let providerSessions = attachSession(meta, token: sessionToken) else { return }
        recordCompletion(meta, providerSessions: providerSessions)
    }

    // MARK: - Library actions (called from the shared detail add/remove chokepoints)

    /// A title was added to the library from a detail page: mirror it to each connected provider's
    /// watchlist. Whole-title intent (movie or show), gated on the watchlist toggle.
    @MainActor func addedToLibrary(_ meta: PlaybackMeta) {
        guard passesOwnerGate() else { return }
        dispatch(meta, removing: false, progress: 0) { ref, provider, session in
            guard provider.capabilities.watchlist, provider.watchlistEnabled else { return }
            await provider.addToWatchlist(ref, session: session)
        }
    }

    /// A title was removed from the library from a detail page: remove it from each provider's watchlist.
    @MainActor func removedFromLibrary(_ meta: PlaybackMeta) {
        guard passesOwnerGate() else { return }
        dispatch(meta, removing: true, progress: 0) { ref, provider, session in
            guard provider.capabilities.watchlist, provider.watchlistEnabled else { return }
            await provider.removeFromWatchlist(ref, session: session)
        }
    }

    // MARK: - Internals

    /// The OWNER/MAIN-profile gate. Read synchronously on the caller (main) thread, the same read
    /// `markPlaybackWatched` already does at these call sites. An overlay/guest profile pushes nothing.
    @MainActor private func passesOwnerGate() -> Bool { ProfileStore.shared.activeUsesEngineHistory }

    /// A late callback cannot take over the current playback or reset its once-only latches.
    @MainActor private func attachSession(
        _ meta: PlaybackMeta, token: String
    ) -> PlaybackProviderSessionSnapshot<TraktSessionID, SIMKLSessionID>? {
        guard let viewer = TrackerViewer.capture() else { return nil }
        let key = sessionKey(meta)
        return storage.withLock { state in
            guard state.viewer == viewer, !state.stopSent,
                  state.sessionOwnership.owns(itemKey: key, playbackToken: token) else { return nil }
            return state.sessionOwnership.snapshot
        }
    }

    /// Boundaries invalidate only that provider's owner. Latches and the item+token identity survive, so
    /// same-player recovery cannot rebind to the replacement account or duplicate the unaffected provider.
    private func invalidateTraktSession() {
        storage.withLock { $0.sessionOwnership.invalidateTrakt() }
    }

    private func invalidateSIMKLSession() {
        storage.withLock { $0.sessionOwnership.invalidateSIMKL() }
    }

    /// Claim the completion latch and, if won, fan out the definitive watch record at 100% progress.
    @MainActor private func recordCompletion(
        _ meta: PlaybackMeta,
        providerSessions: PlaybackProviderSessionSnapshot<TraktSessionID, SIMKLSessionID>,
        sample: TrackerSample? = nil
    ) {
        let (sendTrakt, sendSIMKL, watchEventID) = storage.withLock { state in
            let sendTrakt = !state.traktCompleted
            let sendSIMKL = !state.simklCompleted
            state.traktCompleted = true
            state.simklCompleted = true
            return (sendTrakt, sendSIMKL, state.watchEventID)
        }
        guard sendTrakt || sendSIMKL else { return }
        dispatchLifecycle(
            meta,
            progress: 100, sample: sample,
            providerSessions: providerSessions
        ) { ref, provider, session in
            guard provider.capabilities.history, provider.scrobbleEnabled else { return }
            if provider.id == "trakt", !sendTrakt { return }
            if provider.id == "simkl", !sendSIMKL { return }
            var ref = ref
            ref.watchEventID = watchEventID
            await provider.recordWatched(ref, session: session)
        }
    }

    /// Resolve the neutral media ref (identity resolution: tt directly, tmdb: via the cached/async
    /// resolver, else the numeric tmdb fallback) and run `op` for every provider, off the main thread.
    /// A ref with no usable id (kitsu-only / pasted magnet) is dropped. Fully fail-soft.
    private struct DispatchContext: Sendable {
        let isSeries: Bool
        let libraryId: String
        let season: Int?
        let episode: Int?
        let title: String?
        /// Captured synchronously when the operation is enqueued. nil is a fail-closed Trakt operation.
        let traktSessionID: TraktSessionID?
        /// Captured synchronously for SIMKL, preventing a delayed account-A intent from using account B.
        let simklSessionID: SIMKLSessionID?
    }

    private func dispatchContext(
        _ meta: PlaybackMeta,
        providerSessions: PlaybackProviderSessionSnapshot<TraktSessionID, SIMKLSessionID>
    ) -> DispatchContext {
        DispatchContext(
            isSeries: meta.usesSeriesLifecycle,
            libraryId: meta.libraryId,
            season: meta.season,
            episode: meta.episode,
            title: meta.name,
            traktSessionID: providerSessions.traktSessionID,
            simklSessionID: providerSessions.simklSessionID
        )
    }

    @MainActor private func dispatch(_ meta: PlaybackMeta, removing: Bool, progress: Double,
                          _ op: @escaping @Sendable (
                            ExternalMediaRef,
                            ExternalScrobbleProvider,
                            ExternalProviderSession?
                          ) async -> Void) {
        // DORMANCY (no-keys build): bail synchronously, before spawning any task or resolving any id, when
        // NEITHER provider is configured. `makeRef` can do up to two HTTP lookups to turn a tmdb: id into a
        // tt id, so without this a tmdb-catalog play on the shipped credential-less build would emit resolver
        // traffic. `isConfigured` is a synchronous constant check.
        guard TraktAuth.isConfigured || SIMKLAuth.isConfigured else { return }
        guard let viewer = TrackerViewer.capture() else { return }
        guard let selected = TrackerLibrarySelection.intent,
              selected.id == meta.libraryId, selected.type == meta.type, selected.removing == removing,
              selected.profileID == viewer.profileID, selected.target == viewer.target,
              !selected.routes.isEmpty else { return }
        let routes = selected.routes
        let context = dispatchContext(meta, providerSessions: .init(traktSessionID: selected.trakt, simklSessionID: selected.simkl))
        Task.detached(priority: .utility) { [routes] in
            await TrackerViewer.$origin.withValue(viewer) {
                await Self.performDispatch(context, progress: progress, libraryViewers: routes, op)
            }
        }
    }

    /// Enqueue a stateful playback transition. Unlike library/watchlist writes, these operations may not
    /// overtake one another: Trakt `start` clears a paused-playback record, so a late start after pause/stop
    /// would destroy the position the later transition just saved.
    @MainActor private func dispatchLifecycle(
        _ meta: PlaybackMeta,
        progress: Double, sample: TrackerSample?,
        providerSessions: PlaybackProviderSessionSnapshot<TraktSessionID, SIMKLSessionID>,
        _ op: @escaping @Sendable (
            ExternalMediaRef,
            ExternalScrobbleProvider,
            ExternalProviderSession?
        ) async -> Void
    ) {
        guard TraktAuth.isConfigured || SIMKLAuth.isConfigured else { return }
        let (owner, playbackViewers) = storage.withLock { ($0.viewer, $0.playbackViewers) }
        guard let viewer = owner,
              providerSessions.traktSessionID != nil || providerSessions.simklSessionID != nil else { return }
        let context = dispatchContext(meta, providerSessions: providerSessions)
        lifecycleQueue.enqueue {
            guard await viewer.isCurrent() else { return }
            await TrackerViewer.$origin.withValue(viewer) {
                await Self.performDispatch(context, progress: progress, playbackViewers: playbackViewers, sample: sample, op)
            }
        }
    }

    private static func performDispatch(
        _ context: DispatchContext,
        progress: Double,
        playbackViewers: [String: TrackerViewer]? = nil,
        libraryViewers: [String: TrackerViewer]? = nil,
        sample: TrackerSample? = nil,
        _ op: @escaping @Sendable (
            ExternalMediaRef,
            ExternalScrobbleProvider,
            ExternalProviderSession?
        ) async -> Void
    ) async {
        // Resolve ids only once at least one provider is actually CONNECTED (configured AND signed in):
        // a configured-but-signed-out provider must not trigger `makeRef`'s network lookups on a routine
        // catalog play. Collect the connected providers here so `op` runs against exactly those.
        var connected: [(ExternalScrobbleProvider, ExternalProviderSession)] = []
        for provider in ExternalScrobbleRegistry.providers {
            if let libraryViewers {
                guard provider.watchlistEnabled, await libraryViewers[provider.id]?.isCurrent() == true else { continue }
            }
            if let playbackViewers {
                // An explicit completion has no clock sample. A history-only provider
                // cannot receive a start, pause or sub-threshold stop.
                guard (sample?.watched ?? true) ? provider.capabilities.history : provider.capabilities.liveScrobble,
                      provider.scrobbleEnabled, await playbackViewers[provider.id]?.isCurrent() == true else { continue }
            }
            if provider.id == "trakt" {
                guard let captured = context.traktSessionID,
                      TraktAuth.storedSessionID == captured else { continue }
                guard await provider.isConnected(),
                      TraktAuth.storedSessionID == captured else { continue }
                connected.append((provider, .trakt(captured)))
                continue
            }
            if provider.id == "simkl" {
                guard let captured = context.simklSessionID,
                      SIMKLAuth.storedSessionID == captured else { continue }
                guard await provider.isConnected(),
                      SIMKLAuth.storedSessionID == captured else { continue }
                connected.append((provider, .simkl(captured)))
            }
        }
        guard !connected.isEmpty else { return }
        if let viewer = TrackerViewer.origin, !(await viewer.isCurrent()) { return }
        if let playbackViewers, !(await hasPlaybackRoute(connected, playbackViewers)) { return }
        guard let ref = await makeRef(
            libraryId: context.libraryId,
            isSeries: context.isSeries,
            season: context.season,
            episode: context.episode,
            title: context.title,
            progress: progress, manual: libraryViewers != nil
        ) else { return }
        if let viewer = TrackerViewer.origin, !(await viewer.isCurrent()) { return }
        // ID resolution can suspend. Only a still-connected route with the original
        // permission can submit a sample. Both providers share the same validated decision.
        var resolved = ref
        var completion = sample?.watched ?? true
        if let sample, let playbackViewers, RemoteConfig.snapshot.isFeatureOn("trackerReceipts", default: true) {
            guard await hasPlaybackRoute(connected, playbackViewers) else { return }
            let intent = sample.decision { input in
                guard RemoteConfig.snapshot.isFeatureOn("trackerReceipts", default: true) else { return nil }
                return SourcePolicy.resolve(action: "scrobble", input: input)?["result"]
            }
            if intent.fromTrial, RemoteConfig.snapshot.isFeatureOn("trackerReceipts", default: true) {
                completion = intent.watched
                resolved.progress = intent.watched ? 100 : intent.progress
            }
        }
        let delivery = resolved
        let history = completion
        await withTaskGroup(of: Void.self) { group in
            for (provider, session) in connected {
                group.addTask {
                    if let libraryViewers {
                        guard let original = libraryViewers[provider.id], await original.isCurrent(),
                              provider.watchlistEnabled else { return }
                        return await TrackerViewer.$origin.withValue(original) { await op(ref, provider, session) }
                    }
                    guard let playbackViewers else { return }
                    guard history ? provider.capabilities.history : provider.capabilities.liveScrobble,
                          let viewer = playbackViewers[provider.id], await viewer.isCurrent(),
                          provider.scrobbleEnabled else { return }
                    await TrackerViewer.$origin.withValue(viewer) { await op(delivery, provider, session) }
                }
            }
        }
    }

    /// Checking another service or resolving a title can outlive the last opted-in route.
    @MainActor private static func hasPlaybackRoute(
        _ connected: [(ExternalScrobbleProvider, ExternalProviderSession)],
        _ viewers: [String: TrackerViewer]
    ) -> Bool {
        connected.contains { provider, session in
            guard viewers[provider.id]?.isCurrent() == true, provider.scrobbleEnabled else { return false }
            switch session {
            case .trakt(let original): return TraktAuth.storedSessionID == original
            case .simkl(let original): return SIMKLAuth.storedSessionID == original
            }
        }
    }

    /// Build an `ExternalMediaRef`, resolving the play identity to a Trakt/SIMKL-usable id set. A `tt…`
    /// id is used directly; a `tmdb:…` id resolves to its tt (cached, else one async lookup) and keeps the
    /// numeric tmdb as a fallback; anything else yields no usable id. `nil` when nothing is usable.
    ///
    /// Non-private so the user-initiated check-in path (`TraktCheckinModel`) resolves identity through this
    /// SAME resolver. It is the one place that knows how an engine `libraryId` becomes a service id, and a
    /// second copy would drift the moment either side learned a new id form. Callers outside the fan-out
    /// must apply the gates themselves: this resolves an identity, it does not authorize a push.
    static func makeRef(libraryId: String, isSeries: Bool, season: Int?, episode: Int?,
                        title: String?, progress: Double, manual: Bool = false) async -> ExternalMediaRef? {
        // Manual actions bind to exactly the ID the title offered. No opportunistic cross-provider lookup.
        if manual {
            guard let target = TrackerRatingTarget(catalogID: libraryId, type: isSeries ? "series" : "movie",
                                                   season: season, episode: episode) else { return nil }
            return ExternalMediaRef(isSeries: isSeries, imdb: target.imdb, tmdb: target.tmdb, season: season,
                                    episode: episode, title: nil, year: nil, progress: progress)
        }
        var imdb: String?
        var tmdb: Int?
        if libraryId.range(of: #"^tt\d{6,}$"#, options: .regularExpression) != nil {
            imdb = libraryId
        } else if libraryId.lowercased().hasPrefix("tmdb") {
            if let cached = CommunityTrickplay.cachedIMDbID(for: libraryId) {
                imdb = cached
            } else {
                imdb = await CommunityTrickplay.resolveIMDbID(rawId: libraryId, seriesHint: isSeries)
            }
            tmdb = numericTMDB(libraryId)
        }
        let ref = ExternalMediaRef(isSeries: isSeries, imdb: imdb, tmdb: tmdb,
                                   season: season, episode: episode, title: title, year: nil,
                                   progress: progress)
        return ref.hasUsableID ? ref : nil
    }

    /// Extract the numeric TMDB id from "tmdb:12345" (tolerating "tmdb:movie:12345" / "tmdb:tv:12345").
    private static func numericTMDB(_ raw: String) -> Int? {
        raw.lowercased().split(separator: ":").compactMap { Int($0) }.first
    }
}
