import Foundation
import os

/// Additive-READ Trakt shadow: on sign-in and foreground (throttled) it pulls the user's watched
/// history + watchlist into a LOCAL cache (Application Support JSON) and exposes the watched id set
/// (imdb `tt…` AND `tmdb:<id>` forms) so `WatchedIndex` can UNION it into the read path behind the
/// opt-in `traktImportWatched` toggle.
/// Refresh is read-only. Only a confirmed review can retry a watch that demonstrably did not land.
///
/// EPISODE GRAIN: explicitly paginated `/sync/watched/shows?extended=progress` pages carry the
/// per-season / per-episode breakdown. The default response no longer includes that progress.
/// Both complete title legs and all episode keys commit together; incomplete or oversized pulls keep
/// the previous cache. Presence is positive watched-badge evidence, not absence-as-unwatched or
/// authoritative next-episode evidence. No per-show fan-out is needed for this badge import.
///
/// HARD INVARIANT (libraryItem POISON): this NEVER writes an engine `libraryItem`. Nothing here dispatches
/// an engine watched-mark. The shadow set lives only in this cache and is unioned into a read-only badge
/// index; no engine account sync is touched, so a Trakt pull can never poison account sync the way the
/// `ProfileSync.repairPoisonedLibrary` history exists to guard against. The episode grain widens WHAT the
/// shadow knows, not what it writes: it stays additive-read, and the union direction means Trakt can only
/// ever ADD a badge, never clear one VortX recorded. The VortX account stays the authority.
///
/// Fully fail-soft: any pull error / offline / not-configured leaves the last cache intact and never
/// disturbs playback or the UI.
final class TraktSyncEngine: Sendable {
    static let shared = TraktSyncEngine()

    /// Minimum gap between network refreshes; foreground + rail rebuilds call `refreshIfStale` freely.
    private static let refreshInterval: TimeInterval = 5 * 60
    /// Bound the retry queue so a long offline stretch can't grow it without limit.
    private static let queueCap = 200
    /// The reader fails closed at this key cap; it never commits a truncated episode history.
    private static let episodeKeyCap = TraktWatchedSnapshotReader.Limits().episodeKeys

    private struct State: Sendable {
        /// The watched id set pulled from Trakt (movies + shows), unioned into `WatchedIndex`. Holds BOTH
        /// identity forms per title: imdb `tt…` and `tmdb:<id>` (plus `tmdb:movie:<id>` / `tmdb:tv:<id>`),
        /// so a cover keyed by either identity matches. A cover carries one id; the union covers both.
        var watchedIDs: Set<String> = []
        /// Per-episode watched keys, `<showIdentity>|<season>|<episode>` (e.g. `tt0944947|1|1`), holding the
        /// SAME identity forms per show as `watchedIDs` does per title, for the same reason: the reader knows
        /// the show by whatever identity its catalog used, so we index every form Trakt gave us and let the
        /// lookup match on one. Deliberately keyed on (season, episode) rather than the app's video id: video
        /// ids are opaque add-on strings, and Trakt speaks season/number, so mapping through the numbers keeps
        /// us from ever parsing a video id's format.
        var watchedEpisodeKeys: Set<String> = []
        /// The review token is consumed under the same lock as the durable queue.
        var reviewToken = UUID()
        var pendingPushes: [PendingPush] = []
        // A staged stop may be seen by refresh while token or viewer checks are suspended.
        var sendingWatches: [PendingPush] = []
        var recentWatchEvents: [UUID] = []
        /// `<movies.watched_at>|<episodes.watched_at>` from the last SUCCESSFUL pull, per `/sync/last_activities`.
        /// It can skip a read only when paired with the current complete-pagination read version.
        var lastActivityFingerprint: String?
        var watchedReadVersion: Int?
        var watchedShowInventory: [TraktWatchedShowInventoryEntry]?
        var watchedInventoryRevision: UUID?
        /// Never carries raw state across an account boundary; guarded by the same lock as the cache.
        var snapshotRetention: TraktSyncSnapshotEnvelope?
        var snapshotPersistenceBlocked = false
        /// One watched read across badge and selected-CW callers. A reset invalidates its owner token;
        /// the retired flight's defer cannot release a successor flight.
        var watchedReadFlight: UUID?
        var lastWatchedRead: Date?
        var lastRefresh: Date?
        var refreshing = false
        /// Set by `refreshNow()` when a force arrives while a refresh is already in flight. The single-flight
        /// guard would otherwise swallow the force, and this refresh's `defer` re-arms the very throttle the
        /// force cleared, so the in-flight refresh honors it once on completion with one more pass. Guarded by
        /// the checked state lock.
        var refreshAgain = false
        /// Bumped by `reset()` (disconnect / sign-out). An in-flight refresh captures it before its network
        /// awaits and refuses to write back if it changed meanwhile, so a pull/drain that started before a
        /// disconnect can never resurrect the wiped shadow cache or push queue into the next account.
        var generation = 0
        /// Exact Trakt credential session that owns every field above.
        var stateSessionID: TraktSessionID?
    }
    private let cache: OSAllocatedUnfairLock<State>

    private struct PersistedSnapshot: Codable, Sendable {
        let sessionID: TraktSessionID
        let watchedIDs: [String]
        let watchedEpisodeKeys: [String]
        let pendingPushes: [PendingPush]
        let lastActivityFingerprint: String?
        /// Optional for backward-compatible decoding. A missing/old version invalidates only the
        /// skip cursor, preserving old badge sets and same-session pending pushes until a good read.
        let watchedReadVersion: Int?
        let watchedShowInventory: [TraktWatchedShowInventoryEntry]?
        let watchedInventoryRevision: UUID?
    }

    private static let storage = try? PrivateExternalSyncStorage.live(
        provider: "Trakt",
        file: "sync-state.json",
        legacyFiles: [
            "trakt-shadow-watched.json",
            "trakt-shadow-watched-episodes.json",
            "trakt-retry-queue.json",
            "trakt-shadow-activity.json"
        ]
    )

    private init() {
        let initialSession = TraktAuth.storedSessionID
        let loaded = initialSession.map(Self.load(for:))
        let snapshot = loaded?.snapshot
        var initial = State()
        initial.stateSessionID = initialSession
        initial.watchedIDs = Set(snapshot?.watchedIDs ?? [])
        initial.watchedEpisodeKeys = Set((snapshot?.watchedEpisodeKeys ?? []).prefix(Self.episodeKeyCap))
        initial.pendingPushes = Self.uniqueWatches(
            (snapshot?.pendingPushes ?? []).filter { $0.sessionID == initialSession }
        )
        initial.lastActivityFingerprint = snapshot?.lastActivityFingerprint
        initial.watchedReadVersion = snapshot?.watchedReadVersion
        initial.watchedShowInventory = snapshot?.watchedShowInventory
        initial.watchedInventoryRevision = snapshot?.watchedInventoryRevision
        initial.snapshotRetention = loaded?.retention
        initial.snapshotPersistenceBlocked = loaded?.blocked ?? false
        cache = OSAllocatedUnfairLock(initialState: initial)
        TraktAuthBoundary.observe(key: "trakt-sync-engine") { [weak self] sessionID in
            self?.reset(to: sessionID)
        }
        let currentSession = TraktAuth.storedSessionID
        if currentSession != initialSession { reset(to: currentSession) }
    }

    // MARK: - Read side (WatchedIndex consumes this)

    /// nil is unavailable/not yet complete; a returned empty entries array is a proven empty
    /// account inventory. Consumers must recheck session, revision and membership after awaits.
    func currentWatchedShowInventory(
        expectedSession: TraktSessionID, purpose: TraktWatchedReadPurpose = .badgeImport
    ) -> TraktWatchedShowInventory? {
        guard Self.watchedPurposeIsCurrent(purpose) else { return nil }
        return cache.withLock { state in
            guard !state.snapshotPersistenceBlocked, state.stateSessionID == expectedSession,
                  TraktAuth.storedSessionID == expectedSession,
                  state.watchedReadVersion == TraktWatchedSnapshotReader.readVersion,
                  let entries = state.watchedShowInventory, let revision = state.watchedInventoryRevision else { return nil }
            return .init(sessionID: expectedSession, revision: revision,
                         readVersion: TraktWatchedSnapshotReader.readVersion,
                         activityFingerprint: state.lastActivityFingerprint, entries: entries)
        }
    }

    /// Read-only refresh for a captured caller purpose. Never drains provider writes, pulls ratings,
    /// or changes the badge-import toggle. An existing flight is not joined by an unrelated intent:
    /// return the current complete cache (or nil), and let a later visible-lane read retry.
    func refreshWatchedShowInventory(
        expectedSession: TraktSessionID, purpose: TraktWatchedReadPurpose
    ) async -> TraktWatchedShowInventory? {
        guard TraktAuth.isConfigured, Self.watchedPurposeIsCurrent(purpose),
              TraktAuth.storedSessionID == expectedSession else { return nil }
        let context: (generation: Int, recent: Bool)? = cache.withLock { state in
            guard state.stateSessionID == expectedSession else { return nil }
            let recent = state.lastWatchedRead.map { Date().timeIntervalSince($0) < Self.refreshInterval } ?? false
            return (state.generation, recent)
        }
        guard let context else { return nil }
        if !context.recent { await pullWatched(expectedSession: expectedSession, gen: context.generation, purpose: purpose) }
        guard watchedPullIsCurrent(expectedSession: expectedSession, gen: context.generation, purpose: purpose) else { return nil }
        return currentWatchedShowInventory(expectedSession: expectedSession, purpose: purpose)
    }

    /// The shadow watched id set (imdb + tmdb forms), or empty when the import toggle is off. Synchronous
    /// + lock-guarded so `WatchedIndex.rebuild` can union it inline. Gated on the toggle here so a single
    /// call site in WatchedIndex stays clean.
    func shadowWatchedIDs() -> Set<String> {
        guard ExternalSyncToggle.isOn(ExternalSyncToggle.traktImportWatched, default: false) else { return [] }
        guard let currentSession = TraktAuth.storedSessionID else { return [] }
        return cache.withLock { state in
            guard state.stateSessionID == currentSession,
                  TraktAuth.storedSessionID == currentSession else { return [] }
            return state.watchedIDs
        }
    }

    /// True when Trakt records `season`x`episode` of the show known by `showIdentity` as watched. Gated on
    /// the same opt-in toggle as the title-level shadow, so import-off answers false everywhere. Synchronous
    /// + lock-guarded to match `shadowWatchedIDs`; callers batch a series' episodes through
    /// `TraktEpisodeShadow` rather than calling this per cell.
    func shadowWatchedEpisode(showIdentity: String, season: Int, episode: Int) -> Bool {
        guard ExternalSyncToggle.isOn(ExternalSyncToggle.traktImportWatched, default: false) else { return false }
        guard let currentSession = TraktAuth.storedSessionID else { return false }
        return cache.withLock { state in
            guard state.stateSessionID == currentSession,
                  TraktAuth.storedSessionID == currentSession else { return false }
            guard !state.watchedEpisodeKeys.isEmpty else { return false }
            return state.watchedEpisodeKeys.contains(TraktWatchedFold.episodeKey(showIdentity, season, episode))
        }
    }

    /// True when the episode shadow holds anything at all. Lets a caller skip per-episode work entirely
    /// (the overwhelmingly common import-off / never-pulled case) without hashing a single key.
    func hasEpisodeShadow() -> Bool {
        guard ExternalSyncToggle.isOn(ExternalSyncToggle.traktImportWatched, default: false) else { return false }
        guard let currentSession = TraktAuth.storedSessionID else { return false }
        return cache.withLock { state in
            guard state.stateSessionID == currentSession,
                  TraktAuth.storedSessionID == currentSession else { return false }
            return !state.watchedEpisodeKeys.isEmpty
        }
    }

    // MARK: - Disconnect

    /// Wipe ALL local Trakt shadow state (memory + disk): the watched shadow caches (title AND episode),
    /// the activity fingerprint, AND the pending push queue. Called on disconnect / sign-out so (1) the
    /// imported watched badges drop immediately and (2) a queued push can never drain into the NEXT account
    /// that signs in on this device (cross-account contamination). Clearing the fingerprint matters as much
    /// as clearing the data: it is what tells the next account's first pull that it has never run, so the
    /// `/sync/last_activities` gate cannot mistake the NEW account's timestamps for the old one's and skip
    /// the pull. The caller notifies `WatchedIndex` so the read path rebuilds.
    func reset() {
        reset(to: TraktAuth.storedSessionID)
    }

    private func reset(to sessionID: TraktSessionID?) {
        cache.withLock { state in
            // The previous flight can outlive sign-in and block the new account's first pull.
            if state.refreshing, let sessionID, sessionID != state.stateSessionID {
                state.refreshAgain = true
            }
            state.watchedIDs = []
            state.watchedEpisodeKeys = []
            state.pendingPushes = []
            state.sendingWatches = []
            state.recentWatchEvents = []
            state.lastActivityFingerprint = nil
            state.watchedReadVersion = nil
            state.watchedShowInventory = nil
            state.watchedInventoryRevision = nil
            state.snapshotRetention = nil
            state.snapshotPersistenceBlocked = false
            state.watchedReadFlight = nil
            state.lastWatchedRead = nil
            state.lastRefresh = nil
            state.stateSessionID = sessionID
            state.generation &+= 1   // invalidate any in-flight refresh so it cannot write its pre-reset result back
            try? Self.storage?.reset()
        }
        DispatchQueue.main.async { WatchedIndex.shared.externalShadowChanged() }
    }

    // MARK: - Refresh (sign-in + foreground, throttled)

    /// Pull watched history and ratings, at most once per `refreshInterval`. A no-op when
    /// Trakt is unconfigured / not connected. On a successful pull that changes the set, it nudges
    /// `WatchedIndex` to rebuild so imported badges appear without waiting for an engine event.
    func refreshIfStale() {
        guard TraktAuth.isConfigured,
              let sessionID = TraktAuth.storedSessionID else { return }
        let admission: Int? = cache.withLock { state in
            guard state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID, !state.refreshing else { return nil }
            if let last = state.lastRefresh, Date().timeIntervalSince(last) < Self.refreshInterval { return nil }
            state.refreshing = true
            return state.generation
        }
        guard let gen = admission else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                let force = self.cache.withLock { state in
                    state.refreshing = false
                    // Only stamp lastRefresh when no disconnect/reset happened mid-refresh. A reset bumps
                    // generation and nulls lastRefresh; re-stamping it here would make refreshIfStale early-
                    // return for up to refreshInterval, silently delaying the reconnected account's first
                    // watched pull. Leaving it nil on a stale generation lets the next call
                    // pull immediately.
                    if state.generation == gen,
                       state.stateSessionID == sessionID,
                       TraktAuth.storedSessionID == sessionID {
                        state.lastRefresh = Date()
                    }
                    // A force (refreshNow) arrived mid-refresh and was swallowed by the single-flight guard;
                    // its throttle clear was then re-armed by the stamp above. Honor it now with one more pass
                    // so a just-enabled import is never deferred to the next unrelated engine event.
                    let force = state.refreshAgain
                    state.refreshAgain = false
                    return force
                }
                if force { self.refreshNow() }
            }
            guard TraktAuth.storedSessionID == sessionID else { return }
            await self.pullWatched(expectedSession: sessionID, gen: gen)
            await self.pullRatings(expectedSession: sessionID)
        }
    }

    /// Force an immediate refresh, bypassing the `refreshInterval` staleness throttle. Called when the user
    /// just turned import ON. The subtlety it exists for: while the import toggle is OFF, `refreshIfStale`
    /// still runs on every `WatchedIndex` rebuild (it also pulls ratings) and
    /// STAMPS `lastRefresh`, even though its `pullWatched` no-op's on the toggle. So by the time the user
    /// flips import on, the throttle is almost always armed, and a plain `refreshIfStale` would early-return
    /// and defer the FIRST watched pull by up to `refreshInterval` - the just-enabled Trakt badges would not
    /// appear until an unrelated engine event happened to fire minutes later (the "I turned it on and nothing
    /// happened" report). Clearing the stamp lets the pull run now. If a refresh is already in flight, latch
    /// `refreshAgain` so it re-runs on completion rather than being lost to the single-flight guard. Still
    /// gated on config / sign-in / import-toggle downstream: this forces the SCHEDULE, never the gates.
    func refreshNow() {
        let inFlight = cache.withLock { state in
            state.lastRefresh = nil
            let inFlight = state.refreshing
            if inFlight { state.refreshAgain = true }
            return inFlight
        }
        if !inFlight { refreshIfStale() }
    }

    /// Pull `GET /sync/ratings/{movies,shows}` and hand each leg to `TraktRatingsStore.merge`, which owns
    /// every rule about what a Trakt row may change (see that type's comment). This function deliberately
    /// contains NO merge policy: it only fetches and forwards, and a leg that fails contributes nothing
    /// rather than an empty array (an empty array is indistinguishable from "the user rated nothing", and
    /// the store must never see a failure as evidence).
    private func pullRatings(expectedSession: TraktSessionID) async {
        guard ExternalSyncToggle.isOn(ExternalSyncToggle.traktRatings) else { return }
        let store = TraktRatingsStore.shared
        // Capture the generation BEFORE the network so a disconnect mid-pull discards the result rather
        // than resurrecting the wiped shadow into the next account.
        let context = store.currentContext
        guard context.sessionID == expectedSession else { return }
        var changed = false
        for type in [TraktCollectionType.movies, .shows] {
            guard let rows = try? await TraktService.shared.ratings(
                type: type,
                expectedSession: expectedSession
            ) else { continue }
            if store.merge(
                entries: rows,
                isSeries: type == .shows,
                gen: context.generation,
                sessionID: expectedSession
            ) {
                changed = true
            }
        }
        if changed { await MainActor.run { NotificationCenter.default.post(name: TraktRatingsStore.changedNote, object: nil) } }
    }

    /// Fetch a complete paginated badge snapshot, then publish its sets, cursor, and read version
    /// in one lock-protected persistence transaction. Nothing commits on a failed page/leg/boundary.
    private func pullWatched(
        expectedSession: TraktSessionID, gen: Int, purpose: TraktWatchedReadPurpose = .badgeImport
    ) async {
        guard watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose) else { return }
        let context: (flight: UUID, fingerprint: String?, version: Int?)? = cache.withLock { state in
            guard !state.snapshotPersistenceBlocked, state.generation == gen, state.stateSessionID == expectedSession,
                  state.watchedReadFlight == nil else { return nil }
            let flight = UUID()
            state.watchedReadFlight = flight
            let seenVersion = state.watchedShowInventory != nil && state.watchedInventoryRevision != nil ? state.watchedReadVersion : nil
            return (flight, state.lastActivityFingerprint, seenVersion)
        }
        guard let context else { return }
        let flight = context.flight
        defer { finishWatchedRead(flight: flight) }
        let snapshot: TraktWatchedSnapshotReader.Snapshot
        do {
            let complete = try await TraktWatchedSnapshotReader.read(
                previousFingerprint: context.fingerprint,
                previousReadVersion: context.version,
                isCurrent: { self.watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose) },
                parsingIsCurrent: { self.watchedParsingIsCurrent(expectedSession: expectedSession, gen: gen) },
                request: { path in
                    try await self.watchedData(path: path, expectedSession: expectedSession, gen: gen, purpose: purpose)
                }
            )
            guard let complete else {
                guard watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose) else { return }
                cache.withLock { state in
                    if state.generation == gen, state.stateSessionID == expectedSession, state.watchedReadFlight == flight {
                        state.lastWatchedRead = Date()
                    }
                }
                return
            }
            snapshot = complete
        } catch {
            // Provider failures, oversized/incomplete traversals, stale sessions and cancellation
            // leave the prior complete cache, cursor and pending queue exactly as they were.
            return
        }
        // Evaluate external intent outside the engine lock: a caller predicate is never invoked
        // under our lock. The consumer independently fences its own publication after this await.
        guard Self.watchedPurposeIsCurrent(purpose) else { return }
        let prepared: (candidate: PersistedSnapshot, data: Data, changed: Bool)? = cache.withLock { state in
            guard !Task.isCancelled,
                  state.generation == gen,
                  state.watchedReadFlight == flight,
                  state.stateSessionID == expectedSession,
                  TraktAuth.storedSessionID == expectedSession else { return nil }
            let changed = snapshot.watchedIDs != state.watchedIDs || snapshot.episodeKeys != state.watchedEpisodeKeys
            let revision = UUID()
            // Preflight the complete retained envelope before publishing any part of the transaction.
            // Raw inventory rows can be large; overflow must not become a partial or memory-only cursor.
            let candidate = PersistedSnapshot(sessionID: expectedSession,
                watchedIDs: Array(snapshot.watchedIDs), watchedEpisodeKeys: Array(snapshot.episodeKeys),
                pendingPushes: state.pendingPushes.filter { $0.sessionID == expectedSession },
                lastActivityFingerprint: snapshot.activityFingerprint,
                watchedReadVersion: TraktWatchedSnapshotReader.readVersion,
                watchedShowInventory: snapshot.shows, watchedInventoryRevision: revision)
            guard let data = Self.persistedDataLocked(candidate, state: state) else { return nil }
            return (candidate, data, changed)
        }
        guard let prepared else { return }
        // Recheck Home intent after potentially expensive envelope encoding. If a queue edit or
        // reset wins while unlocked, discard this candidate instead of overwriting the newer state.
        guard Self.watchedPurposeIsCurrent(purpose) else { return }
        let committed = cache.withLock { state in
            guard !Task.isCancelled, state.generation == gen, state.stateSessionID == expectedSession,
                  state.watchedReadFlight == flight, state.pendingPushes == prepared.candidate.pendingPushes,
                  TraktAuth.storedSessionID == expectedSession else { return false }
            guard let storage = Self.storage else { return false }
            do {
                try storage.save(prepared.data)
            } catch {
                // A bounded candidate is not a durable replace acknowledgement. Keep all old memory
                // state/cursors when protected persistence is unavailable; a later pull can retry.
                return false
            }
            state.watchedIDs = snapshot.watchedIDs
            state.watchedEpisodeKeys = snapshot.episodeKeys
            state.lastActivityFingerprint = snapshot.activityFingerprint
            state.watchedReadVersion = TraktWatchedSnapshotReader.readVersion
            state.watchedShowInventory = snapshot.shows
            state.watchedInventoryRevision = prepared.candidate.watchedInventoryRevision
            state.lastWatchedRead = Date()
            // The one saved envelope includes both sets and cursor, even if only its version changed.
            return true
        }
        guard committed else { return }
        if prepared.changed && ExternalSyncToggle.isOn(ExternalSyncToggle.traktImportWatched, default: false) {
            await MainActor.run { WatchedIndex.shared.externalShadowChanged() }
        }
    }

    /// Synchronous fence usable before/after every network/token suspension and immediately at commit.
    private static func watchedPurposeIsCurrent(_ purpose: TraktWatchedReadPurpose) -> Bool {
        guard !Task.isCancelled else { return false }
        switch purpose {
        case .badgeImport: return ExternalSyncToggle.isOn(ExternalSyncToggle.traktImportWatched, default: false)
        case .selectedContinueWatching(let isCurrent): return isCurrent()
        }
    }

    private func finishWatchedRead(flight: UUID) {
        cache.withLock { state in
            if state.watchedReadFlight == flight { state.watchedReadFlight = nil }
        }
    }

    /// Cheap loop fence: no Keychain, defaults, or caller callbacks. The generation preserves ABA
    /// protection even if a reset rebinds to an equal session identifier during parsing.
    private func watchedParsingIsCurrent(expectedSession: TraktSessionID, gen: Int) -> Bool {
        guard !Task.isCancelled else { return false }
        return cache.withLock { $0.generation == gen && $0.stateSessionID == expectedSession }
    }

    private func watchedPullIsCurrent(
        expectedSession: TraktSessionID, gen: Int, purpose: TraktWatchedReadPurpose
    ) -> Bool {
        guard Self.watchedPurposeIsCurrent(purpose) else { return false }
        return cache.withLock { state in
            state.generation == gen && state.stateSessionID == expectedSession
                && TraktAuth.storedSessionID == expectedSession
        }
    }

    /// Keep the existing guarded bearer transport, endpoint, timeout, redirect policy and 8 MiB
    /// streamed response cap. Only constant reader-owned paths/queries are passed to this method.
    private func watchedData(
        path: String, expectedSession: TraktSessionID, gen: Int, purpose: TraktWatchedReadPurpose
    ) async throws -> Data {
        guard watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose) else {
            throw CancellationError()
        }
        let token = try await TraktAuth.shared.validToken(for: expectedSession)
        guard watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose),
              let url = URL(string: TraktAuth.apiBase + path) else { throw CancellationError() }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(TraktAuth.clientID, forHTTPHeaderField: "trakt-api-key")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response = try await AuthenticatedHTTPTransport.shared.send(
            request,
            allowedHosts: ["api.trakt.tv"],
            maxResponseBytes: AuthenticatedHTTPTransport.snapshotResponseLimit
        )
        guard watchedPullIsCurrent(expectedSession: expectedSession, gen: gen, purpose: purpose) else {
            throw CancellationError()
        }
        guard response.statusCode == 200 else { throw AuthenticatedHTTPTransportError.invalidResponse }
        return response.data
    }

    // MARK: - Retry queue (offline pushes)

    /// A push that must survive an offline stretch: watchlist add/remove, a watched record, or a rating
    /// set/clear. An uncertain watched stop stays in the bounded queue without automatic replay.
    ///
    /// `rating` / `ratedAtEpoch` are Optionals and carry the ratings payload only. Optionals decode as nil
    /// when the key is absent, so a queue file written before ratings existed still decodes. Envelope
    /// admission isolates unknown rows before decoding this executable projection; those rows remain
    /// raw in same-session storage rather than being discarded or interpreted as new actions.
    struct PendingPush: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable {
            case watchlistAdd, watchlistRemove, watched, unconfirmedWatch
            /// Set a 1...10 rating (`POST /sync/ratings`). Carries `rating` + `ratedAtEpoch`.
            case ratingSet
            /// Clear a rating (`POST /sync/ratings/remove`). Carries `ratedAtEpoch`, `rating` is nil.
            case ratingRemove
        }
        private(set) var kind: Kind
        var heldWatch: Self {
            var held = self
            held.kind = .unconfirmedWatch
            return held
        }
        let isSeries: Bool
        let imdb: String?
        let tmdb: Int?
        let season: Int?
        let episode: Int?
        /// Auth session captured when this push was created. nil decodes legacy queue rows, which are
        /// rejected fail closed because their account cannot be proven.
        let sessionID: TraktSessionID?
        let watchProfileID: UUID?
        /// Missing only on older rows, which cannot disambiguate two plays of the same title.
        let watchEventID: UUID?
        /// Ratings only: the 1...10 score to send. nil for every other kind, and for `ratingRemove`.
        var rating: Int?
        /// Original timestamp of a legacy rating. Retained for compatibility, never replay authority.
        var ratedAtEpoch: Double?

        init(
            kind: Kind,
            isSeries: Bool,
            imdb: String?,
            tmdb: Int?,
            season: Int?,
            episode: Int?,
            sessionID: TraktSessionID? = TraktAuth.storedSessionID,
            watchProfileID: UUID? = nil,
            watchEventID: UUID? = nil,
            rating: Int? = nil,
            ratedAtEpoch: Double? = nil
        ) {
            self.kind = kind
            self.isSeries = isSeries
            self.imdb = imdb
            self.tmdb = tmdb
            self.season = season
            self.episode = episode
            self.sessionID = sessionID
            self.watchProfileID = watchProfileID
            self.watchEventID = watchEventID
            self.rating = rating
            self.ratedAtEpoch = ratedAtEpoch
        }

        var isWatch: Bool { kind == .watched || kind == .unconfirmedWatch }

    }

    /// Resolve exact duplicates before review. An existing hold or contradictory event always wins.
    private static func uniqueWatches(_ pushes: [PendingPush]) -> [PendingPush] {
        var result: [PendingPush] = []
        for push in pushes {
            if push.isWatch, let index = result.firstIndex(where: { other in
                guard other.isWatch else { return false }
                if let id = push.watchEventID { return other.watchEventID == id }
                return other.heldWatch == push.heldWatch
            }) {
                if result[index] != push { result[index] = result[index].heldWatch }
            } else {
                result.append(push)
            }
        }
        return result
    }

    /// At the storage limit refuse a new claim. Never forget another interrupted action to make room.
    private static func appendPending(_ push: PendingPush, to state: inout State) -> Bool {
        guard state.pendingPushes.count < queueCap else { return false }
        state.pendingPushes.append(push)
        return true
    }

    static let pendingChanged = Notification.Name("vortx.trakt.pending.changed")

    private func notifyPendingChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.pendingChanged, object: nil) }
    }

    /// Watchlist failures have no proof of non-application. Keep them for review, never as replay authority.
    func enqueue(_ push: PendingPush) {
        guard let sessionID = push.sessionID, push.watchProfileID != nil,
              push.kind == .watchlistAdd || push.kind == .watchlistRemove,
              Self.usablePendingAction(push) else { return }
        let saved = cache.withLock { state in
            guard state.stateSessionID == sessionID, TraktAuth.storedSessionID == sessionID,
                  !state.pendingPushes.contains(push) else { return false }
            var candidate = state
            guard Self.appendPending(push, to: &candidate), Self.persistLocked(candidate) else { return false }
            state.pendingPushes = candidate.pendingPushes
            return true
        }
        if saved { notifyPendingChanged() }
    }

    enum WatchReceipt: String, Sendable {
        case confirmed, rejected, queued, held, skipped
    }

    /// A new play is durable and retryable before token refresh. The service changes it to a hold
    /// only after its final viewer check, immediately before the non-idempotent POST.
    func recordWatched(
        _ item: TraktScrobbleItem, eventID: UUID, expectedSession: TraktSessionID
    ) async -> WatchReceipt {
        guard let viewer = TrackerViewer.origin, await viewer.isCurrent() else { return .skipped }
        let ids: TraktIDs
        let episode: TraktEpisode?
        if case .movie(let movie) = item {
            ids = movie.ids
            episode = nil
        } else if case .episodeInShow(let show, let entry) = item {
            ids = show.ids
            episode = entry
        } else {
            return .skipped
        }
        let push = PendingPush(kind: .watched, isSeries: episode != nil, imdb: ids.imdb, tmdb: ids.tmdb,
                               season: episode?.season, episode: episode?.number, sessionID: expectedSession,
                               watchProfileID: viewer.profileID, watchEventID: eventID)
        return await deliverWatch(push, item: item, viewer: viewer,
                                  expectedSession: expectedSession, queuedGeneration: nil)
    }

    private func deliverWatch(
        _ push: PendingPush, item: TraktScrobbleItem, viewer: TrackerViewer,
        expectedSession: TraktSessionID, queuedGeneration: Int?
    ) async -> WatchReceipt {
        guard let sessionID = push.sessionID, sessionID == expectedSession,
              push.watchProfileID == viewer.profileID, Self.usablePendingAction(push) else { return .skipped }
        let generation: Int? = cache.withLock { state in
            guard !Task.isCancelled, state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID, !state.sendingWatches.contains(push) else { return nil }
            if let queuedGeneration {
                guard state.generation == queuedGeneration, state.pendingPushes.contains(push) else { return nil }
            } else {
                guard let id = push.watchEventID, !state.recentWatchEvents.contains(id),
                      !state.pendingPushes.contains(where: { $0.watchEventID == id }) else { return nil }
                var candidate = state
                guard Self.appendPending(push, to: &candidate), Self.persistLocked(candidate) else { return nil }
                state.pendingPushes = candidate.pendingPushes
                state.recentWatchEvents.append(id)
                if state.recentWatchEvents.count > Self.queueCap { state.recentWatchEvents.removeFirst() }
            }
            state.sendingWatches.append(push)
            return state.generation
        }
        guard let generation else { return .skipped }
        defer {
            cache.withLock { state in
                if state.generation == generation { state.sendingWatches.removeAll { $0 == push } }
            }
            notifyPendingChanged()
        }

        let result: WatchReceipt
        do {
            let response = try await TraktService.shared.scrobbleStop(
                item: item, progress: 100, expectedSession: sessionID,
                beforeDispatch: { [self] in
                    try cache.withLock { state in
                        guard !Task.isCancelled, state.generation == generation, state.stateSessionID == sessionID,
                              TraktAuth.storedSessionID == sessionID, state.sendingWatches.contains(push),
                              let index = state.pendingPushes.firstIndex(of: push) else { throw CancellationError() }
                        var candidate = state
                        candidate.pendingPushes[index] = push.heldWatch
                        guard Self.persistLocked(candidate) else { throw CancellationError() }
                        state.pendingPushes = candidate.pendingPushes
                    }
                }
            )
            result = Self.acknowledges(response, push) ? .confirmed : .held
        } catch AuthenticatedHTTPTransportError.requestNotSent, TraktServiceError.rateLimited {
            result = .queued
        } catch TraktServiceError.ignored, TraktServiceError.unauthorized, TraktServiceError.badURL {
            result = .rejected
        } catch TraktServiceError.server(let status) where [400, 403, 404, 405, 410, 413, 415, 422].contains(status) {
            result = .rejected
        } catch {
            // Even sessionChanged can follow a completed request. Only the durable state
            // distinguishes a failure before dispatch from an indeterminate response.
            result = .held
        }
        // Revert only this exact claim when the service proved there was no
        // accepted write. Its original profile must still authorise any retry.
        if result != .queued, !(await viewer.isCurrent()) { return .skipped }
        return cache.withLock { state in
            guard result == .queued || !Task.isCancelled,
                  state.generation == generation, state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID else { return .skipped }
            if state.pendingPushes.contains(push) { return .queued }
            guard result != .held, let index = state.pendingPushes.firstIndex(of: push.heldWatch) else { return .held }
            var candidate = state
            if result == .queued {
                candidate.pendingPushes[index] = push
            } else {
                candidate.pendingPushes.remove(at: index)
            }
            guard Self.persistLocked(candidate) else { return .held }
            state.pendingPushes = candidate.pendingPushes
            return result
        }
    }

    private static func acknowledges(_ response: TraktScrobbleResponse, _ push: PendingPush) -> Bool {
        guard response.action == .scrobble, let id = response.id, id > 0,
              (0...100).contains(response.progress) else { return false }
        if push.isSeries {
            guard response.movie == nil, let episode = response.episode,
                  episode.season == push.season, episode.number == push.episode else { return false }
        } else if response.episode != nil || response.show != nil {
            return false
        }
        // An episode id never proves the show. Require a positive match and reject every contradiction.
        guard let ids = push.isSeries ? response.show?.ids : response.movie?.ids else { return false }
        if let imdb = ids.imdb, let expected = push.imdb, !expected.isEmpty, imdb != expected { return false }
        if let tmdb = ids.tmdb, let expected = push.tmdb, tmdb != expected { return false }
        return (push.imdb?.isEmpty == false && ids.imdb == push.imdb) ||
               (push.tmdb != nil && ids.tmdb == push.tmdb)
    }

    /// The prompt shows counts only. Its immutable selection cannot grow while it is on screen.
    struct PendingReview: Sendable {
        fileprivate let session: TraktSessionID
        fileprivate let viewer: TrackerViewer
        fileprivate let generation: Int
        fileprivate let token: UUID
        fileprivate let watches: [PendingPush]
        let uncertain: Int
        var pending: Int { watches.count }
    }

    @MainActor func review(viewer: TrackerViewer, session: TraktSessionID) -> PendingReview? {
        guard viewer.isCurrent() else { return nil }
        return cache.withLock { state in
            guard !state.snapshotPersistenceBlocked, state.stateSessionID == session,
                  TraktAuth.storedSessionID == session else { return nil }
            let visible = state.pendingPushes.filter { row in
                row.sessionID == session && row.watchProfileID == viewer.profileID &&
                    !state.sendingWatches.contains { $0.heldWatch == row.heldWatch }
            }
            let eligible = visible.filter {
                $0.kind == .watched && $0.watchEventID != nil && Self.usablePendingAction($0) &&
                    ($0.tmdb ?? 1) <= Int32.max && ($0.season ?? 0) <= 9999 && ($0.episode ?? 1) <= 99999 &&
                    ($0.imdb.map { (9...12).contains($0.utf8.count) && $0.dropFirst(2).contains(where: { $0 != "0" }) } ?? true)
            }
            return PendingReview(session: session, viewer: viewer, generation: state.generation,
                                 token: state.reviewToken, watches: eligible, uncertain: visible.count - eligible.count)
        }
    }

    /// Only watched events persist a pre-dispatch claim. All older, identity-less or uncertain rows stay held.
    /// Reusing the same event id, lease and durable claim prevents two taps from sending the same play.
    @discardableResult
    func retry(_ review: PendingReview) async -> Int {
        guard !review.watches.isEmpty, await review.viewer.isCurrent(),
              cache.withLock({ state in
                  guard state.generation == review.generation, state.reviewToken == review.token,
                        state.stateSessionID == review.session, TraktAuth.storedSessionID == review.session,
                        !Task.isCancelled else { return false }
                  state.reviewToken = UUID()
                  return true
              }) else { return 0 }
        let viewer = review.viewer
        return await TraktPlaybackRetry.$profileID.withValue(viewer.profileID) {
            await TrackerViewer.$origin.withValue(viewer) {
                var confirmed = 0
                for push in review.watches {
                    guard !Task.isCancelled, await viewer.isCurrent(),
                          TraktAuth.storedSessionID == review.session,
                          (try? await TrackerViewer.traktWrite(path: "/scrobble/stop")) != nil else { break }
                    let ids = TraktIDs(imdb: push.imdb?.isEmpty == false ? push.imdb : nil, tmdb: push.tmdb)
                    let item: TraktScrobbleItem
                    if push.isSeries {
                        guard let season = push.season, let number = push.episode else { continue }
                        item = .episodeInShow(show: TraktShow(ids: ids), episode: TraktEpisode(season: season, number: number))
                    } else {
                        item = .movie(TraktMovie(ids: ids))
                    }
                    if await self.deliverWatch(push, item: item, viewer: viewer,
                                               expectedSession: review.session, queuedGeneration: review.generation) == .confirmed {
                        confirmed += 1
                    }
                }
                return confirmed
            }
        }
    }

    // MARK: - Protected persistence

    private struct LoadedSnapshot {
        let snapshot: PersistedSnapshot?
        let retention: TraktSyncSnapshotEnvelope?
        let blocked: Bool
    }
    private static func load(for sessionID: TraktSessionID) -> LoadedSnapshot {
        let empty = LoadedSnapshot(snapshot: nil, retention: nil, blocked: false)
        let blocked = LoadedSnapshot(snapshot: nil, retention: nil, blocked: true)
        guard let storage else { return empty }
        let data: Data
        do {
            guard let stored = try storage.load() else { return empty }
            data = stored
        } catch {
            return blocked
        }
        do {
            let prepared = try TraktSyncSnapshotEnvelope.prepare(data, expectedSession: sessionID) { row in
                Self.pendingRowKey(row, expectedSession: sessionID)
            }
            let snapshot = try JSONDecoder().decode(PersistedSnapshot.self, from: prepared.owned)
            guard snapshot.sessionID == sessionID,
                  snapshot.watchedEpisodeKeys.count <= episodeKeyCap,
                  snapshot.watchedIDs.count <= TraktWatchedSnapshotReader.Limits().rows * 3 else { return blocked }
            if let entries = snapshot.watchedShowInventory {
                guard entries.count <= TraktWatchedSnapshotReader.Limits().rows,
                      Set(entries.map(\.traktID)).count == entries.count else { return blocked }
            }
            return LoadedSnapshot(snapshot: snapshot, retention: prepared.retention, blocked: false)
        } catch TraktSyncSnapshotEnvelope.Failure.wrongSession {
            // Established foreign owner: keep the existing account-boundary reset behavior.
            try? storage.reset()
            return empty
        } catch {
            // Unknown/malformed/over-budget same-file state cannot be retained safely. Do not turn
            // that into permission to erase it or overwrite it with a lossy projection.
            return blocked
        }
    }

    private static func pendingRowKey(_ row: Data, expectedSession: TraktSessionID) -> Data? {
        guard let push = try? JSONDecoder().decode(PendingPush.self, from: row),
              push.sessionID == expectedSession, usablePendingAction(push) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(push)
    }

    /// Codable is only a shape check, not permission to execute a queued action. Unusable source
    /// rows are kept byte-for-byte by the envelope's opaque lane; they never enter pendingPushes.
    private static func usablePendingAction(_ push: PendingPush) -> Bool {
        if push.watchEventID != nil && !push.isWatch { return false }
        let imdb = push.imdb ?? ""
        if !imdb.isEmpty {
            guard imdb.utf8.count <= 32, imdb.hasPrefix("tt"), imdb.utf8.count > 2,
                  imdb.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        }
        if let tmdb = push.tmdb, tmdb <= 0 { return false }
        guard !imdb.isEmpty || push.tmdb != nil else { return false }
        if let stamp = push.ratedAtEpoch, !stamp.isFinite { return false }
        switch push.kind {
        case .watched, .unconfirmedWatch:
            // Keep old session-only watches in the opaque cache. They cannot prove a viewer.
            guard push.watchProfileID != nil else { return false }
            // Actual recordWatched/scrobbleItem callers require episode coordinates for a show.
            // A whole-show watched row must never fall through to a movie with the same numeric id.
            if push.isSeries {
                guard let season = push.season, let episode = push.episode,
                      season >= 0, episode > 0 else { return false }
            } else if push.season != nil || push.episode != nil { return false }
            return push.rating == nil && push.ratedAtEpoch == nil
        case .watchlistAdd, .watchlistRemove:
            // Actual watchlist callers queue title-level intent but may copy episode coordinates.
            return push.rating == nil && push.ratedAtEpoch == nil
        case .ratingSet:
            guard let rating = push.rating, (1...10).contains(rating) else { return false }
            return push.season == nil && push.episode == nil
        case .ratingRemove:
            return push.rating == nil && push.season == nil && push.episode == nil
        }
    }

    /// Called only with the checked cache lock held, so no stale save can overtake a boundary reset.
    @discardableResult
    private static func persistLocked(_ state: State) -> Bool {
        guard !state.snapshotPersistenceBlocked else { return false }
        guard let storage = Self.storage, let stateSessionID = state.stateSessionID else {
            try? Self.storage?.reset()
            return false
        }
        let snapshot = PersistedSnapshot(
            sessionID: stateSessionID,
            watchedIDs: Array(state.watchedIDs),
            watchedEpisodeKeys: Array(state.watchedEpisodeKeys),
            pendingPushes: state.pendingPushes.filter { $0.sessionID == stateSessionID },
            lastActivityFingerprint: state.lastActivityFingerprint,
            watchedReadVersion: state.watchedReadVersion,
            watchedShowInventory: state.watchedShowInventory,
            watchedInventoryRevision: state.watchedInventoryRevision
        )
        guard let data = persistedDataLocked(snapshot, state: state),
              TraktAuth.storedSessionID == stateSessionID else { return false }
        do { try storage.save(data); return true }
        catch { return false }
    }

    private static func persistedDataLocked(_ snapshot: PersistedSnapshot, state: State) -> Data? {
        guard !state.snapshotPersistenceBlocked, let stateSessionID = state.stateSessionID,
              snapshot.sessionID == stateSessionID,
              TraktAuth.storedSessionID == stateSessionID else { return nil }
        guard let owned = try? JSONEncoder().encode(snapshot),
              owned.count <= TraktSyncSnapshotEnvelope.maximumBytes else { return nil }
        let data: Data
        if let snapshotRetention = state.snapshotRetention {
            guard let retained = try? snapshotRetention.merging(owned, expectedSession: stateSessionID, knownRowKey: {
                Self.pendingRowKey($0, expectedSession: stateSessionID)
            }) else { return nil }
            data = retained
        } else {
            data = owned
        }
        return data
    }
}
