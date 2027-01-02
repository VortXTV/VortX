// Standalone wiring contract for public issue #164.
//
// Run with:
//   swiftc -parse-as-library -o /tmp/issue164-trakt \
//     app/Tests/Issue164TraktContractTests.swift && /tmp/issue164-trakt

import Foundation

@main
struct Issue164TraktContractTests {
    @MainActor
    private static var checks = 0

    @MainActor
    static func main() {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let coordinator = read(app, "SourcesShared/ScrobbleCoordinator.swift")
        let sessionPolicy = read(app, "SourcesShared/ExternalSyncSessionPolicy.swift")
        let provider = read(app, "SourcesShared/ExternalScrobbleProvider.swift")
        let settings = read(app, "SourcesShared/ExternalServicesSettingsView.swift")
        let shadow = read(app, "SourcesShared/TraktPlaybackShadow.swift")
        let homeCWSelection = read(app, "SourcesShared/HomeContinueWatchingSelection.swift")
        let auth = read(app, "SourcesShared/TraktAuth.swift")
        let service = read(app, "SourcesShared/TraktService.swift")
        let syncEngine = read(app, "SourcesShared/TraktSyncEngine.swift")
        let ratingsStore = read(app, "SourcesShared/TraktRatingsStore.swift")
        let traktRails = read(app, "SourcesShared/TraktRailsModel.swift")
        let checkinModel = read(app, "SourcesShared/TraktCheckinModel.swift")
        let cacheStorage = read(app, "SourcesShared/TraktPlaybackCacheStorage.swift")
        let privateStorage = read(app, "SourcesShared/PrivateExternalSyncStorage.swift")
        let simklAuth = read(app, "SourcesShared/SIMKLAuth.swift")
        let simklService = read(app, "SourcesShared/SIMKLService.swift")
        let simklRatings = read(app, "SourcesShared/SIMKLRatingsStore.swift")
        let simklWatched = read(app, "SourcesShared/SIMKLWatchedShadow.swift")
        let simklRails = read(app, "SourcesShared/SIMKLRailsModel.swift")
        let releaseCalendar = read(app, "SourcesShared/ReleaseCalendarModel.swift")
        let catalogs = read(app, "SourcesShared/CatalogPreferences.swift")
        let myLists = read(app, "SourcesShared/TraktMyListsClient.swift")
        let player = read(app, "Sources/PlayerScreen.swift")
        let tvPlayer = read(app, "SourcesTV/TVPlayerView.swift")
        let tvHome = read(app, "SourcesTV/HomeView.swift")
        let tvDetail = read(app, "SourcesTV/DetailView.swift")
        let tvSharedUI = read(app, "SourcesTV/SharedUI.swift")
        let iosHome = read(app, "SourcesiOS/iOSRootView.swift")
        let iosDetail = read(app, "SourcesiOS/iOSDetailView.swift")

        let watchedCall = segment(in: provider, from: "func recordWatched(_ ref: ExternalMediaRef, session: ExternalProviderSession?) async {",
                                  to: "func addToWatchlist(")
        require(appearsInOrder(in: coordinator, ["if isFreshPlayback", "state.watchEventID = UUID()",
                    "state.watchEventID)", "ref.watchEventID = watchEventID", "await provider.recordWatched("]) &&
                watchedCall.contains("TraktSyncEngine.shared.recordWatched(") &&
                !watchedCall.contains("TraktService.shared.scrobbleStop(") && !watchedCall.contains("enqueueIfTransient("),
                "one per-play identity must reach the protected queue before the first watched stop")
        require(appearsInOrder(in: service, ["try await auth.performSessionBoundWrite(",
                    "guard try await TrackerViewer.traktWrite(", "try beforeDispatch?()",
                    "try? await TrackerViewer.traktWrite(", "throw AuthenticatedHTTPTransportError.requestNotSent",
                    "try await transport.send(",
                    "reportNotSent: beforeDispatch != nil"]),
                "a watched claim belongs after token and viewer checks, immediately before the request")

        // Blocker 1: start is a lifecycle transition only, and lifecycle operations cannot overtake.
        require(!coordinator.contains("func playbackProgressed("),
                "coordinator must not expose periodic progress-as-start")
        require(!player.contains("playbackProgressed"),
                "shared Apple player must not turn progress ticks into Trakt starts")
        require(!tvPlayer.contains("playbackProgressed"),
                "tvOS player must not turn progress/seek ticks into Trakt starts")
        require(occurrences(of: "await provider.scrobbleStart(ref, session: session)", in: coordinator) == 2,
                "only initial play and resume may send Trakt start")
        require(coordinator.contains("private let lifecycleQueue = TraktScrobbleLifecycleQueue()"),
                "Trakt lifecycle operations must share the FIFO")
        require(occurrences(of: "dispatchLifecycle(", in: coordinator) >= 6,
                "start, pause, resume, stop, and completion must use the serialized lane")

        // Existing issue #164 surface contracts.
        require(provider.contains("scrobble requested="),
                "Trakt operations must leave sanitized success/failure receipts")
        require(provider.contains("static let traktContinueWatching = \"vortx.trakt.continueWatching\""),
                "Continue Watching source key must stay stable")
        require(settings.contains("Choose Local / VortX, Trakt, or SIMKL")
                    && read(app, "SourcesShared/ContinueWatchingSettingsView.swift").contains("Continue Watching source"),
                "Trakt source selection must be user-visible")
        require(shadow.contains("TraktContinueWatchingFold.fold(playbackRows)"),
                "whole playback snapshots must feed the shared fold")
        require(shadow.contains("?extended=full"),
                "runtime-bearing Trakt rows must be requested")
        require(tvHome.contains("HomeContinueWatchingSelection.current(core: core, profiles: profiles)")
                    && homeCWSelection.contains("fallback: localItems")
                    && homeCWSelection.contains("libraryItems: core.library?.catalog ?? []"),
                "tvOS Home must consume the selected Trakt source and local catalog artwork")
        require(iosHome.contains("HomeContinueWatchingSelection.current(core: core, profiles: profiles,")
                    && homeCWSelection.contains("fallback: localItems")
                    && homeCWSelection.contains("libraryItems: core.library?.catalog ?? []"),
                "iOS and macOS Home must consume the selected Trakt source and local catalog artwork")

        // Blocker 2: the offset printed on a Trakt card is the direct player's start offset.
        require(occurrences(of: "startAtSeconds: startAt)", in: tvHome) == 2
                    && tvHome.contains("let startAt: Double? = startsUpNext ? nil : item.resumeSeconds"),
                "both tvOS direct-resume branches must pass the displayed card offset (Up next starts its own episode)")
        require(iosHome.contains("if let displayed = item.resumeSeconds"),
                "iOS direct resume must prefer the displayed card offset")

        // Blocker 3: generation validation covers the disk commit, not only the memory assignment.
        let playbackCommit = segment(in: shadow, from: "private func commitPlayback(", to: "/// Gate on")
        let playbackPull = segment(in: shadow, from: "private func pullPlayback(", to: "/// Fold one")
        require(appearsInOrder(
            in: playbackCommit,
            [
                "guard context.isCurrent(owner: owner) else { return false }",
                "return storage.withLock { state in",
                "guard TraktPlaybackSnapshotPolicy.canCommit(",
                "guard context.isCurrent(owner: owner), Self.saveCache(",
                "guard context.isCurrent(owner: owner), TraktPlaybackSnapshotPolicy.canCommit(",
                "_ = Self.resetCache()",
                "state.lastActivityStamps = activity",
                "return true",
            ]
        ) && appearsInOrder(in: playbackPull, [
            "guard commitPlayback(",
            "context: context,",
            "owner: owner",
            "Self.postChanged(context: context, owner: owner)",
        ]), "cache save and post-save validation share the checked generation lock before original-owner notification")

        // These are real production class declarations, not a parallel unchecked fixture owner.
        require(shadow.contains("final class TraktPlaybackShadow: Sendable")
                    && shadow.contains("private struct State: Sendable")
                    && shadow.contains("private let storage: OSAllocatedUnfairLock<State>")
                    && coordinator.contains("final class ScrobbleCoordinator: Sendable")
                    && coordinator.contains("private struct State: Sendable")
                    && coordinator.contains("private let storage = OSAllocatedUnfairLock(initialState: State())")
                    && !shadow.contains("@unchecked Sendable")
                    && !coordinator.contains("@unchecked Sendable")
                    && !shadow.contains("NSLock()") && !coordinator.contains("NSLock()"),
                "singleton mutation belongs to checked state; neither class adds an unchecked conformance")

        // Blocker 4: Trakt rows never route their dismiss into the local engine.
        require(tvHome.contains("menu: renderedContinueWatching.selection.source.isPrivate")
                    && tvHome.contains("? .none"),
                "tvOS must use actual row provenance before omitting local dismiss")
        require(iosHome.contains("menu: renderedContinueWatching.provenance.source.isPrivate")
                    && iosHome.contains("? .none"),
                "iOS/macOS must use actual row provenance before omitting local dismiss")

        // Blocker 5: each playback kind has its own invalidation cursor.
        require(shadow.contains("TraktPlaybackActivityStamps(movies: movies, episodes: episodes)"),
                "movie and episode activity timestamps must remain separate")
        require(shadow.contains("activity == known"),
                "the refresh gate must compare the full movie/episode activity pair")

        // Blocker 6: authentication forces a pull and signed-out work cannot consume its throttle window.
        require(appearsInOrder(
            in: settings,
            ["pollForToken(", "TraktPlaybackShadow.shared.refreshNow()"]
        ), "successful Trakt auth must force the playback-shadow refresh")
        require(shadow.contains("TraktPlaybackRefreshThrottlePolicy.shouldArm("),
                "refresh completion must use the signed-in throttle policy")

        // Security boundary: every lifecycle and pending retry is tied to one random auth session.
        require(auth.contains("private static let sessionAccount = TraktTokenSlots.legacySession")
                    && auth.contains("TraktSessionID.random()"),
                "every authenticated credential set must carry a random session id")
        require(auth.contains("func performSessionBoundWrite<Result: Sendable>(")
                    && auth.contains("activeSessionWrites += 1")
                    && auth.contains("await waitForSessionWrites()"),
                "auth boundaries and provider writes must share the non-racing lease authority")
        require(appearsInOrder(
            in: coordinator,
            [
                "traktSessionID: selected.trakt",
                "TraktAuth.storedSessionID == captured",
                "guard await provider.isConnected()",
                "guard let ref = await makeRef(",
            ]
        ), "stale Trakt sessions must fail before identity resolution")
        require(service.contains("auth.performSessionBoundWrite(")
                    && occurrences(of: "expectedSession: sessionID", in: provider) >= 6,
                "provider writes must revalidate inside the auth authority")
        require(syncEngine.contains("let sessionID: TraktSessionID")
                    && syncEngine.contains("snapshot.sessionID == sessionID")
                    && syncEngine.contains("pendingPushes.filter { $0.sessionID == stateSessionID }")
                    && syncEngine.contains("expectedSession: review.session")
                    && syncEngine.contains("push.watchProfileID == viewer.profileID")
                    && syncEngine.contains("state.stateSessionID == sessionID"),
                "legacy and cross-account pending pushes must fail closed")
        require(appearsInOrder(
            in: provider,
            [
                "func addToWatchlist(_ ref: ExternalMediaRef, session: ExternalProviderSession?) async",
                "guard case .trakt(let sessionID) = session,",
                "TraktAuth.storedSessionID == sessionID",
                "TraktService.shared.addToWatchlist(",
                "expectedSession: sessionID",
                "enqueueIfTransient(ref, .watchlistAdd, sessionID: sessionID, error)",
            ]
        )
                    && coordinator.contains("provider.addToWatchlist(ref, session: session)")
                    && coordinator.contains("provider.removeFromWatchlist(ref, session: session)"),
                "watchlist writes and their transient retries must retain the enqueue-time session")
        require(appearsInOrder(
            in: ratingsStore,
            [
                "owner.session == .trakt(sessionID)",
                "TraktAuth.storedSessionID == sessionID",
                "Self.persistLocked(staged)",
                "TrackerViewer.$origin.withValue(owner.viewer)",
                "TrackerDestination.$attempt.withValue",
            ]
        )
                    && occurrences(of: "expectedSession: sessionID", in: ratingsStore) == 2
                    && ratingsStore.contains("state.generation == generation")
                    && ratingsStore.contains("updated.core.replace(entry, pushed: delivered")
                    && service.contains("attempt.change.confirms(status, data)")
                    && simklService.contains("attempt.change.confirms(response.statusCode, response.data)")
                    && service.contains("allowRefresh: playback && TraktPlaybackRetry.profileID == nil")
                    && auth.contains("if allowRefresh {")
                    && auth.contains("!existing.isExpired(leeway: 0)"),
                "rating writes and retries require a durably claimed edit, existing credential and a verified response")
        require(occurrences(of: "let sessionID = TraktAuth.storedSessionID", in: checkinModel) >= 3
                    && occurrences(of: "expectedSession: sessionID", in: checkinModel) == 3,
                "check-in, replace, and cancel must capture and transport-bind one session")
        require(checkinModel.contains("TraktAuthBoundary.observe(key: \"trakt-checkin-model\")")
                    && checkinModel.contains("active?.sessionID == sessionID"),
                "a stale check-in receipt must not expose a cancel action in a replacement account")
        require(!service.contains("func cancelCheckIn()")
                    && occurrences(of: "expectedSession: TraktSessionID", in: service) >= 10,
                "Trakt mutation APIs must require an explicit captured session")

        // Private playback snapshots are visible and durable only for their exact current session.
        require(shadow.contains("TraktAuthBoundary.observe(key: \"trakt-playback-shadow\")")
                    && occurrences(of: "TraktAuth.storedSessionID", in: shadow) >= 8,
                "the playback shadow must synchronously observe and verify every auth boundary")
        require(shadow.contains("validToken(for: sessionID)")
                    && shadow.contains("token: token,")
                    && shadow.contains("sessionID: sessionID"),
                "one captured auth session and bearer must bind every pull leg")
        require(cacheStorage.contains("let sessionID: TraktSessionID")
                    && cacheStorage.contains("guard snapshot.sessionID == sessionID"),
                "disk snapshots must reject legacy or mismatched sessions")
        require(cacheStorage.contains("for: .cachesDirectory")
                    && cacheStorage.contains("values.isExcludedFromBackup = true")
                    && cacheStorage.contains(".protectionKey: FileProtectionType.complete"),
                "reconstructed viewing state must use protected backup-excluded cache storage")
        require(cacheStorage.contains("try deleteLegacy()")
                    && !shadow.contains("applicationSupportDirectory"),
                "the old sessionless Application Support cache must be deleted, never migrated")
        require(!shadow.contains("images.metahub.space"),
                "private Trakt rows must not construct a new direct poster request")
        require(!shadow.contains("CinemetaPreviewResolver")
                    && shadow.contains("poster: seed.poster ?? existing?.poster"),
                "private Trakt rows may reuse existing art but must not trigger metadata disclosure")

        // Boundary admission closes before drain, and remote token recovery cannot assume account sameness.
        require(appearsInOrder(
            in: auth,
            [
                "pendingCredentialBoundaries += 1",
                "await acquireCredentialBoundary()",
                "await waitForSessionWrites()",
                "mutation()",
            ]
        )
                    && occurrences(of: "pendingCredentialBoundaries == 0", in: auth) >= 4,
                "Trakt boundaries must announce pending intent before drain and block new admissions")
        require(auth.contains("different refresh token may")
                    && auth.contains("await performCredentialBoundary {")
                    && auth.contains("replaceCredentialsWithNewSession("),
                "synced Trakt recovery without account proof must rotate the session boundary")
        require(auth.contains("signOut(ifCurrent: expectedSession, ownerCapture: capture)"),
                "an old Trakt refresh failure must not sign out a replacement account")

        // SIMKL has the same exact-session transport authority as Trakt.
        require(simklAuth.contains("private static let sessionAccount = SIMKLTokenSlots.legacySession")
                    && simklAuth.contains("SIMKLSessionID.random()")
                    && simklAuth.contains("func performSessionBoundWrite<Result: Sendable>("),
                "SIMKL credentials must carry random session identity and a final write lease")
        require(appearsInOrder(
            in: simklAuth,
            [
                "pendingCredentialBoundaries += 1",
                "await acquireCredentialBoundary()",
                "while activeSessionWrites > 0",
                "mutation()",
            ]
        )
                    && occurrences(of: "pendingCredentialBoundaries == 0", in: simklAuth) >= 3,
                "SIMKL boundaries must close admission before draining active writes")
        require(appearsInOrder(
            in: simklService,
            [
                "try await rateGate()",
                "auth.performSessionBoundWrite(",
                "expectedSession: expectedSession",
                "transport.send(",
            ]
        ), "SIMKL writes must rate-wait before acquiring their exact-session credential lease")
        require(simklService.contains("auth.validToken(for: expectedSession)")
                    && occurrences(of: "guard await auth.sessionID == expectedSession", in: simklService) >= 2
                    && simklService.contains("auth.signOut(ifCurrent: expectedSession)"),
                "SIMKL reads and automatic auth loss must remain tied to their captured session")
        require(coordinator.contains("simklSessionID: selected.simkl")
                    && coordinator.contains("connected.append((provider, .simkl(captured)))")
                    && simklService.contains("guard case .simkl(let sessionID) = session,"),
                "the coordinator and provider must transport the captured SIMKL session end to end")

        // Provider boundaries invalidate only that provider's exact playback owner. The item+player token
        // and completion latches survive, so the old playback cannot adopt a replacement account.
        let providerInvalidation = segment(
            in: coordinator,
            from: "private func invalidateTraktSession()",
            to: "private func recordCompletion("
        )
        let lifecycleDispatch = segment(
            in: coordinator,
            from: "private func dispatchLifecycle(",
            to: "private static func performDispatch("
        )
        require(providerInvalidation.contains("sessionOwnership.invalidateTrakt()")
                    && providerInvalidation.contains("sessionOwnership.invalidateSIMKL()")
                    && !providerInvalidation.contains("traktCompleted = false")
                    && !providerInvalidation.contains("simklCompleted = false")
                    && coordinator.contains("SIMKLAuthBoundary.observe(key: \"scrobble-coordinator\")")
                    && lifecycleDispatch.contains("providerSessions:")
                    && !lifecycleDispatch.contains("TraktAuth.storedSessionID")
                    && !lifecycleDispatch.contains("SIMKLAuth.storedSessionID")
                    && sessionPolicy.contains("struct PlaybackScrobbleSessionOwnership")
                    && coordinator.contains("if provider.id == \"simkl\", !sendSIMKL { return }"),
                "active playback must retain exact provider ownership across both account boundaries")

        // Ratings, watched caches, and rails publish only into the exact current account session.
        require(ratingsStore.contains("TraktAuthBoundary.observe(key: \"trakt-ratings-store\")")
                    && ratingsStore.contains("snapshot.sessionID == sessionID")
                    && ratingsStore.contains("stateSessionID == currentSession")
                    && syncEngine.contains("context.sessionID == expectedSession")
                    && syncEngine.contains("TraktService.shared.ratings("),
                "Trakt ratings memory, disk, and in-flight pulls must share one exact session")
        require(simklRatings.contains("SIMKLAuthBoundary.observe(key: \"simkl-ratings-store\")")
                    && simklRatings.contains("snapshot.sessionID == sessionID")
                    && simklRatings.contains("SIMKLService.shared.ratings(")
                    && simklRatings.contains("expectedSession: sessionID"),
                "SIMKL ratings state and durable unpushed edits must share one exact session")
        let watchedPull = segment(
            in: syncEngine,
            from: "private func pullWatched(",
            to: "/// Synchronous fence usable before/after every network/token suspension"
        )
        let watchedCommit = segment(
            in: watchedPull,
            from: "let committed = cache.withLock { state in",
            to: "guard committed else { return }"
        )
        let watchedPullFailure = segment(
            in: watchedPull,
            from: "} catch {",
            to: "// Evaluate external intent outside the engine lock"
        )
        require(syncEngine.contains("TraktAuthBoundary.observe(key: \"trakt-sync-engine\")")
                    && syncEngine.contains("snapshot.sessionID == sessionID")
                    && syncEngine.contains("stateSessionID == expectedSession")
                    && watchedPull.contains("let complete = try await TraktWatchedSnapshotReader.read(")
                    && watchedPull.contains("snapshot = complete")
                    && watchedPullFailure.contains("return")
                    && !watchedPullFailure.contains("state.")
                    && appearsInOrder(in: watchedCommit, [
                        "state.generation == gen, state.stateSessionID == expectedSession",
                        "state.watchedReadFlight == flight, state.pendingPushes == prepared.candidate.pendingPushes",
                        "TraktAuth.storedSessionID == expectedSession",
                        "try storage.save(prepared.data)",
                        "} catch {",
                        "return false",
                        "state.watchedIDs = snapshot.watchedIDs",
                        "state.watchedEpisodeKeys = snapshot.episodeKeys",
                        "state.lastActivityFingerprint = snapshot.activityFingerprint",
                        "state.watchedReadVersion = TraktWatchedSnapshotReader.readVersion",
                        "state.watchedShowInventory = snapshot.shows",
                        "state.watchedInventoryRevision = prepared.candidate.watchedInventoryRevision",
                    ])
                    && !watchedCommit.contains("!snapshot.watchedIDs.isEmpty")
                    && !watchedCommit.contains("!snapshot.episodeKeys.isEmpty"),
                "Trakt watched state must reject stale sessions and accept truthful empty replacements")
        require(simklWatched.contains("SIMKLAuthBoundary.observe(key: \"simkl-watched-shadow\")")
                    && simklWatched.contains("snapshot.sessionID == sessionID")
                    && appearsInOrder(in: simklWatched, [
                        "guard allOK else { return }",
                        "let watchedIDs = next",
                        "let changed = lock.withLock { state in",
                        "state.generation == gen",
                        "state.stateSessionID == expectedSession",
                        "SIMKLAuth.storedSessionID == expectedSession",
                        "let changed = state.core.replace(with: watchedIDs)",
                        "if changed { Self.persistLocked(state) }",
                    ])
                    && !simklWatched.contains("guard !next.isEmpty")
                    && !simklWatched.contains("guard !watchedIDs.isEmpty"),
                "SIMKL watched state must reject stale sessions and accept truthful empty replacements")
        require(appearsInOrder(
            in: traktRails,
            [
                "let sessionID = TraktAuth.storedSessionID",
                "if stateSessionID != sessionID",
                "if let last = lastRefresh",
            ]
        )
                    && traktRails.contains("TraktAuthBoundary.observe(")
                    && traktRails.contains("TraktAuthBoundary.removeObserver(key: boundaryObserverKey)")
                    && traktRails.contains("expectedSession: sessionID")
                    && traktRails.contains("TraktAuth.storedSessionID == expectedSession"),
                "Trakt rail auth/session gates must precede throttle and fence response publication")
        require(appearsInOrder(
            in: simklRails,
            [
                "let sessionID = SIMKLAuth.storedSessionID",
                "if stateSessionID != sessionID",
                "if let last = lastRefresh",
            ]
        )
                    && simklRails.contains("SIMKLAuthBoundary.observe(")
                    && simklRails.contains("SIMKLAuthBoundary.removeObserver(key: boundaryObserverKey)")
                    && simklRails.contains("expectedSession: sessionID")
                    && simklRails.contains("SIMKLAuth.storedSessionID == expectedSession"),
                "SIMKL rail auth/session gates must precede throttle and fence response publication")

        // Every private durable class uses the protected, backup-excluded storage authority.
        require(hasProtectedPrivateStorage(privateStorage),
                "private storage must protect and exclude loaded files and the staged save namespace/payload before writing")
        // Source mutants pin the real protected paths; none is compiled or used for private I/O.
        for (needle, boundary) in [
            ("try protect(fileURL)", "loaded file protection"),
            ("try excludeFromBackup(fileURL)", "loaded file backup exclusion"),
            ("try protect(directory, isDirectory: true)", "parent directory protection"),
            ("try excludeFromBackup(directory)", "parent directory backup exclusion"),
            ("Darwin.fchmod(namespaceFD, mode_t(0o700))", "owner-only staging namespace"),
            ("try protect(namespace.url, isDirectory: true)", "staging namespace protection"),
            ("try excludeFromBackup(namespace.url)", "staging namespace backup exclusion"),
            ("Darwin.fchmod(descriptor, mode_t(0o600))", "owner-only staged payload"),
            ("try protect(namespace.payloadURL)", "staged payload protection"),
            ("try excludeFromBackup(namespace.payloadURL)", "staged payload backup exclusion"),
            ("values.isExcludedFromBackup = true", "backup exclusion resource flag"),
            (".protectionKey: FileProtectionType.complete", "Apple complete file protection"),
            (".posixPermissions: isDirectory ? 0o700 : 0o600", "desktop owner-only permissions"),
        ] {
            require(occurrences(of: needle, in: privateStorage) == 1,
                    "private storage negative control has one actual anchor for \(boundary)")
            require(!hasProtectedPrivateStorage(privateStorage.replacingOccurrences(of: needle, with: "")),
                    "private storage source guard rejects removal of \(boundary)")
        }
        require(occurrences(of: "try barrier?(.fileSync, namespace.payloadURL)", in: privateStorage) == 1,
                "private storage delayed-exclusion control has one actual post-write anchor")
        let latePayloadExclusion = privateStorage
            .replacingOccurrences(of: "try excludeFromBackup(namespace.payloadURL)", with: "")
            .replacingOccurrences(of: "try barrier?(.fileSync, namespace.payloadURL)",
                with: "try excludeFromBackup(namespace.payloadURL)\n        try barrier?(.fileSync, namespace.payloadURL)")
        require(occurrences(of: "try excludeFromBackup(namespace.payloadURL)", in: latePayloadExclusion) == 1,
                "private storage delayed-exclusion control retains the exclusion call")
        require(!hasProtectedPrivateStorage(latePayloadExclusion),
                "private storage source guard rejects payload backup exclusion delayed until after bytes are written")
        require(syncEngine.contains("file: \"sync-state.json\"")
                    && syncEngine.contains("watchedIDs:")
                    && syncEngine.contains("pendingPushes:")
                    && syncEngine.contains("lastActivityFingerprint:")
                    && ratingsStore.contains("file: \"ratings.json\"")
                    && simklRatings.contains("file: \"ratings.json\"")
                    && simklWatched.contains("file: \"watched.json\""),
                "watched, ratings, queue, and activity-fingerprint persistence must use protected snapshots")
        let queueEnqueue = segment(in: syncEngine, from: "func enqueue(_ push: PendingPush)", to: "enum WatchReceipt")
        let reviewed = segment(in: syncEngine, from: "func retry(_ review: PendingReview)", to: "// MARK: - Protected persistence")
        let refresh = segment(in: syncEngine, from: "func refreshIfStale()", to: "func refreshNow()")
        require(queueEnqueue.contains("Self.persistLocked(candidate)")
                    && !refresh.contains("retry(") && !syncEngine.contains("drainQueue(")
                    && !simklRatings.contains("refresh.unpushed")
                    && appearsInOrder(in: reviewed, [
                        "await review.viewer.isCurrent()",
                        "cache.withLock({ state in",
                        "state.generation == review.generation",
                        "state.reviewToken == review.token",
                        "state.stateSessionID == review.session",
                        "TraktAuth.storedSessionID == review.session",
                        "state.reviewToken = UUID()",
                        "TrackerViewer.$origin.withValue(viewer)",
                        "for push in review.watches",
                        "await TrackerViewer.traktWrite(",
                        "self.deliverWatch(push, item: item, viewer: viewer",
                        "expectedSession: review.session, queuedGeneration: review.generation",
                    ])
                    && watchedCommit.contains("try storage.save(prepared.data)")
                    && syncEngine.contains("try? Self.storage?.reset()")
                    && ratingsStore.contains("try? Self.storage?.reset()")
                    && simklRatings.contains("try? Self.storage?.reset()")
                    && simklWatched.contains("try? Self.storage?.reset()"),
                "private saves and resets must share each store's generation/lock fence")
        for (source, owner, lockName) in [
            (ratingsStore, "TraktRatingsStore", "cache"),
            (syncEngine, "TraktSyncEngine", "cache"),
            (simklRatings, "SIMKLRatingsStore", "lock"),
            (simklWatched, "SIMKLWatchedShadow", "lock"),
        ] {
            require(source.contains("final class \(owner): Sendable")
                        && source.contains("private struct State: Sendable")
                        && source.contains("private let \(lockName): OSAllocatedUnfairLock<State>")
                        && source.contains("private static func persistLocked(_ state: State)")
                        && !source.contains("NSLock()")
                        && !source.contains("@unchecked")
                        && !source.contains("@preconcurrency")
                        && !source.contains("nonisolated(unsafe)")
                        && !source.contains("assumeIsolated"),
                    "\(owner) must keep every mutable admission/cache field in a checked lock-owned State")
        }

        // Connection-scoped imported catalogs disappear on automatic as well as manual boundaries.
        require(catalogs.contains("var connectionSessionID: TraktSessionID?")
                    && catalogs.contains("TraktAuthBoundary.observe(key: \"imported-catalogs\")")
                    && catalogs.contains("removeConnectionScoped(provider: .trakt)")
                    && catalogs.contains("TraktAuth.storedSessionID == sessionID")
                    && catalogs.contains("ImportedCatalogPersistencePolicy.isDurable("),
                "private imported Trakt lists must be fingerprinted and cleared on every auth boundary")
        let myListsImport = segment(
            in: myLists,
            from: "static func importList(",
            to: "// MARK: - HTTP"
        )
        require(myLists.contains("validToken(for: expectedSession)")
                    && myLists.contains("connectionSessionID: list.requiresConnection ? sessionID : nil")
                    && occurrences(of: "TraktAuth.storedSessionID == sessionID", in: myLists) >= 3
                    && !myListsImport.contains("DiagnosticsLog.log(\"trakt-my-lists\", \"\\(list.kind.rawValue) '\\(list.name)'"),
                "private list reads, publication, persistence, and logs must remain session-bound and private")

        // A failed direct resume keeps either local or remote CW identity through source choice.
        require(tvHome.contains("resumeSeconds: item.resumeSeconds")
                    && tvHome.contains("videoID: item.state.videoId")
                    && !tvHome.contains("traktSessionID == nil ? nil : item.resumeSeconds")
                    && tvHome.contains(".navigationDestination(item: detailTargetBinding) { target in")
                    && tvHome.contains("initialResumeSeconds: target.resumeSeconds")
                    && tvHome.contains("initialVideoID: target.videoID")
                    && tvHome.contains("initialTraktSessionID: target.traktSessionID")
                    && tvHome.contains("initialContinueWatchingIntent: target.intent")
                    && tvSharedUI.contains("else if let onDetails"),
                "tvOS direct-resume fallback must retain both local and Trakt resume targets")
        require(tvDetail.contains("var initialResumeSeconds: Double? = nil")
                    && tvDetail.contains("var initialVideoID: String? = nil")
                    && occurrences(of: "var initialTraktSessionID: TraktSessionID? = nil", in: tvDetail) >= 3
                    && occurrences(of: "TraktAuth.storedSessionID == initialTraktSessionID", in: tvDetail) >= 3
                    && tvDetail.contains("OneShotResumeAdmissionGate<TraktSessionID>()")
                    && occurrences(of: "initialStartGate.admit(", in: tvDetail) == 4
                    && occurrences(of: "currentSessionID: TraktAuth.storedSessionID", in: tvDetail) == 4,
                "tvOS detail/source selection must revalidate the remote session and consume only after launch")
        require(iosHome.contains("resumeSeconds: item.resumeSeconds")
                    && iosHome.contains("videoID: item.cwVideoId")
                    && !iosHome.contains("carriesTraktResume ?")
                    && iosHome.contains("initialResumeSeconds: target.resumeSeconds")
                    && iosHome.contains("initialTraktSessionID: target.traktSessionID"),
                "iOS direct-resume fallback must retain both local and Trakt resume targets")
        let iosContinueWatchingProvenance = segment(
            in: iosHome,
            from: "private struct iOSCWProducerProvenance: @unchecked Sendable",
            to: "struct iOSHomeView: View"
        )
        require(iosContinueWatchingProvenance.contains("guard intent.isCurrent() else { return false }")
                    && iosContinueWatchingProvenance.contains("case .local:")
                    && iosContinueWatchingProvenance.contains("return traktSessionID == nil")
                    && iosContinueWatchingProvenance.contains("case .trakt:")
                    && iosContinueWatchingProvenance.contains(
                        "guard let traktSessionID else { return false }"
                    )
                    && iosContinueWatchingProvenance.contains(
                        "return currentSessionID == traktSessionID"
                    ),
                "iOS remote Continue Watching provenance must reject A-to-B account changes")
        let iosContinueWatchingSnapshot = segment(
            in: iosHome,
            from: "private var continueWatchingRenderSnapshot: iOSCWRenderSnapshot",
            to: "#if os(macOS)"
        )
        require(iosContinueWatchingSnapshot.contains("cached.selection.intent.isCurrent(core: core, profiles: profiles)")
                    && iosContinueWatchingSnapshot.contains("return cached.render")
                    && iosContinueWatchingSnapshot.contains("snapshot = HomeContinueWatchingSelection.current")
                    && iosContinueWatchingSnapshot.contains("let selection = snapshot.selection")
                    && iosContinueWatchingSnapshot.contains("let items = selection.items.map")
                    && iosContinueWatchingSnapshot.contains("items: items")
                    && iosContinueWatchingSnapshot.contains("source: selection.source")
                    && iosContinueWatchingSnapshot.contains("traktSessionID: selection.sessionID")
                    && iosContinueWatchingSnapshot.contains("intent: snapshot.intent")
                    && iosContinueWatchingSnapshot.contains("iOSCWPresentationSnapshot(selection: snapshot, render: render,"),
                "iOS rendered Continue Watching items and provenance must come from one selection snapshot")
        let iosHomeBody = segment(
            in: iosHome,
            from: """
            private var homeNavigation: some View {
                    let renderedContinueWatching = continueWatchingRenderSnapshot
            """,
            to: "private func refreshReleaseCalendar()"
        )
        require(iosHomeBody.contains(
                    "let renderedContinueWatching = continueWatchingRenderSnapshot"
                )
                    && iosHomeBody.contains("items: renderedContinueWatching.items")
                    && occurrences(
                        of: "provenance: renderedContinueWatching.provenance",
                        in: iosHomeBody
                    ) == 2
                    && !iosHomeBody.contains("continueWatchingSelection")
                    && !iosHomeBody.contains("continueWatchingItems"),
                "iOS stale rendered cards must retain their original producer/session in every action")
        let iosContinueWatchingTap = segment(
            in: iosHome,
            from: "private func handleContinueWatchingTap(",
            to: "private func cwDetailTarget("
        )
        // The local download check may re-read the rendered rail solely to validate the same
        // intent and target. The tap, launch and fallback must retain the original producer.
        require(iosContinueWatchingTap.contains("provenance: iOSCWProducerProvenance")
                    && appearsInOrder(in: iosContinueWatchingTap, [
                    "guard provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID) else { return }",
                    "let requestID = UUID()",
                    "continueWatchingRequestID = requestID",
                    "let start = iOSContinueWatchingStart(for: item, profiles: profiles)",
                    "let stillCurrent: @MainActor () -> Bool = {",
                    "!Task.isCancelled && continueWatchingRequestID == requestID",
                    "&& start.isCurrent(profiles: profiles, playerPresented: player != nil)",
                    "&& provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID)",
                    "Task { @MainActor in",
                    "guard stillCurrent() else { return }",
                    "let launch = await iOSDirectResume(",
                    "expectedTraktSession: provenance.traktSessionID,",
                    "isCurrentLocalDownloadTarget: { target in",
                    "guard provenance.source == .local else { return false }",
                    "let rendered = continueWatchingRenderSnapshot",
                    "return rendered.provenance.intent == provenance.intent",
                    "&& rendered.items.contains { $0.offlineDownloadTarget == target }",
                    "&& localItems.contains { DownloadedContinueWatchingTarget(item: $0) == target }",
                    "stillCurrent: stillCurrent",
                    "guard stillCurrent() else { return }",
                    "if let launch {",
                    "player = launch",
                    "resumeHoardTask?.cancel()",
                    "await SourceIndexClient.hoardResumedGroupsAfterPlayback(",
                    "cwDetailTarget(for: item, provenance: provenance)"
                ])
                    && !iosContinueWatchingTap.contains("continueWatchingSelection")
                    && !iosContinueWatchingTap.contains("continueWatchingSnapshot")
                    && !iosContinueWatchingTap.contains("cachedContinueWatching")
                    && occurrences(of: "continueWatchingRenderSnapshot", in: iosContinueWatchingTap) == 1,
                "iOS stale A cards must fail before launch, fallback, or hoard after local/B replaces A")
        let iosCapturedFallback = segment(
            in: iosHome,
            from: "private func cwDetailTarget(\n        for item: RailItem,",
            to: "@ViewBuilder private var emptyState"
        )
        require(iosCapturedFallback.contains("provenance: iOSCWProducerProvenance")
                    && iosCapturedFallback.contains(
                        "guard provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID)"
                    )
                    && iosCapturedFallback.contains("resumeSeconds: item.resumeSeconds")
                    && iosCapturedFallback.contains("videoID: item.cwVideoId")
                    && iosCapturedFallback.contains("traktSessionID: provenance.traktSessionID")
                    && !iosCapturedFallback.contains("continueWatchingSelection"),
                "iOS A-to-B account changes during direct-resume await must fail closed before fallback")
        let iosMovieContentLaunches = segment(
            in: iosDetail,
            from: "private func playMovie(",
            to: "#if !os(tvOS)\n    // MARK: Offline download"
        )
        let iosEpisodeContentLaunches = segment(
            in: iosDetail,
            from: "private func play(\n        _ stream: CoreStream,\n        url: URL? = nil,",
            to: "private func autoPickAndPlayEpisode("
        )
        let iosEpisodeAutoPick = segment(
            in: iosDetail,
            from: "private func autoPickAndPlayEpisode(",
            to: "#if !os(tvOS)"
        )
        require(iosDetail.contains("var initialResumeSeconds: Double? = nil")
                    && iosDetail.contains("var initialVideoID: String? = nil")
                    && occurrences(of: "var initialTraktSessionID: TraktSessionID? = nil", in: iosDetail) >= 2
                    && occurrences(of: "TraktAuth.storedSessionID == initialTraktSessionID", in: iosDetail) >= 3
                    && occurrences(of: "OneShotResumeAdmissionGate<TraktSessionID>()", in: iosDetail) == 2
                    && occurrences(of: "initialResumeGate.admit(", in: iosMovieContentLaunches) == 4
                    && occurrences(of: "currentSessionID: TraktAuth.storedSessionID", in: iosMovieContentLaunches) == 4
                    && occurrences(of: "presentation = .player", in: iosMovieContentLaunches) == 4
                    && occurrences(of: "initialStartGate.admit(", in: iosEpisodeContentLaunches) == 2
                    && occurrences(of: "currentSessionID: TraktAuth.storedSessionID", in: iosEpisodeContentLaunches) == 2
                    && occurrences(of: "presentation = .player", in: iosEpisodeContentLaunches) == 2
                    && iosEpisodeAutoPick.contains("await playBest(candidates, labeledBest: best")
                    && !iosEpisodeAutoPick.contains("presentation = .player")
                    && !iosDetail.contains("didConsumeInitialResume")
                    && !iosDetail.contains("didConsumeInitialStart"),
                "iOS detail/source selection must revalidate the remote session on the first content play")
        require(shadow.contains("AccountBoundResumeSuggestion<TraktSessionID>?")
                    && shadow.contains("AccountBoundResumeSuggestion(seconds: seconds, sessionID: currentSession)")
                    && tvDetail.contains("resumeSuggestion: suggestion")
                    && iosDetail.contains("playMovie(resumeSuggestion: suggestion, explicitSourceChoice: true)")
                    && occurrences(of: "TraktAuth.storedSessionID", in: segment(
                        in: tvDetail,
                        from: "if let suggestion = traktSuggestion",
                        to: ".buttonStyle(ChipButtonStyle())"
                    )) == 0
                    && occurrences(of: "TraktAuth.storedSessionID", in: segment(
                        in: iosDetail,
                        from: "if movieReady, let suggestion = movieTraktSuggestion",
                        to: ".buttonStyle(ChipButtonStyle())"
                    )) == 0
                    && tvDetail.contains("return resumeSuggestion.proposal")
                    && iosDetail.contains("return resumeSuggestion.proposal"),
                "rendered Trakt suggestions must carry their producer session through final admission")
        require(traktRails.contains("ExternalRailFetchOutcome<MetaPreview>")
                    && traktRails.contains("case .success:")
                    && traktRails.contains("case .failure:")
                    && simklRails.contains("ExternalRailFetchOutcome<MetaPreview>")
                    && simklRails.contains("case .success:")
                    && simklRails.contains("case .failure:"),
                "successful empty rails must clear while failed reads preserve the last complete snapshot")
        require(traktRails.contains("guard !entries.isEmpty else { return .success([]) }")
                    && traktRails.contains("guard !capped.isEmpty else { return .failure }")
                    && simklRails.contains("guard !entries.isEmpty else { return .success([]) }")
                    && simklRails.contains("guard !capped.isEmpty else { return .failure }"),
                "only an authoritative empty provider response may clear a rail")

        // Final review boundaries: stale login attempts, aggregate reads, Upcoming, and remote CW privacy.
        require(auth.contains("struct TraktLoginAttemptAuthority")
                    && auth.contains("expectedLoginGeneration: loginGeneration")
                    && auth.contains("loginAttempts.owns(code: session")
                    && auth.contains("CredentialScopeRegistry.shared.isCurrent(capture)")
                    && auth.contains("func cancelLoginAttempt()"),
                "Trakt device-login responses must remain owned by one live generation")
        require(simklAuth.contains("struct SIMKLLoginAttemptAuthority")
                    && simklAuth.contains("expectedLoginGeneration: loginGeneration")
                    && simklAuth.contains("loginAttempts.owns(code: userCode")
                    && simklAuth.contains("func cancelLoginAttempt()"),
                "SIMKL PIN responses must remain owned by one live generation")
        let planToWatch = segment(
            in: simklService,
            from: "func planToWatch(expectedSession:",
            to: "private static func entry("
        )
        require(appearsInOrder(in: planToWatch, [
                    "for type in SIMKLListType.allCases", "out += try await ServiceHealthHistory.$batch.withValue(permit)",
                    "try await list(type: type, status: .planToWatch, expectedSession: expectedSession)", "return out"
                ])
                    && !planToWatch.contains("catch")
                    && !planToWatch.contains("continue"),
                "SIMKL plan-to-watch must fail as a whole instead of publishing mixed partial data")
        require(releaseCalendar.contains("private let simklBoundaryObserverKey = \"release-calendar-model-\\(UUID().uuidString)\"")
                    && releaseCalendar.contains("SIMKLAuthBoundary.observe(key: simklBoundaryObserverKey)")
                    && releaseCalendar.contains("SIMKLAuthBoundary.removeObserver(key: simklBoundaryObserverKey)")
                    && releaseCalendar.contains("simklSeedSessionID == currentSession")
                    && releaseCalendar.contains("simklSeedGeneration == generation")
                    && releaseCalendar.contains("SIMKLAuth.storedSessionID == sessionID"),
                "SIMKL Upcoming seeds, throttle, resolution, and publication must share one exact session")
        require(shadow.contains("let sessionID: TraktSessionID?")
                    && tvHome.contains("TraktAuth.storedSessionID == traktSessionID")
                    && iosHome.contains("TraktAuth.storedSessionID == expectedTraktSession"),
                "remote Continue Watching actions and targets must carry and revalidate their exact Trakt session")
        require(tvHome.contains("cw: localHistory")
                    && tvHome.contains("focusModel: renderedContinueWatching.selection.source.isPrivate ? nil")
                    && tvSharedUI.contains("struct WarmPosterArt")
                    && iosHome.contains("struct WarmCachedPosterImage")
                    && iosHome.contains("From Trakt")
                    && iosHome.contains("accessibilityProvenance"),
                "private remote rows must stay out of generic recommendation, hero, and artwork-fetch paths with visible provenance")

        print("PASS: \(checks) issue #164 Trakt wiring checks")
    }

    private static func read(_ app: URL, _ relative: String) -> String {
        let url = app.appendingPathComponent(relative)
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            fputs("FAIL: could not read \(relative)\n", stderr)
            exit(1)
        }
        return source
    }

    @MainActor
    private static func require(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    /// Pin privacy at the actual load and staged-save boundaries. Counting exclusions on fileURL would
    /// miss that save protects its owner-only namespace and empty payload before rename publishes it.
    private static func hasProtectedPrivateStorage(_ source: String) -> Bool {
        let load = segment(in: source, from: "func load() throws -> Data? {",
                           to: "func save(_ data: Data) throws {")
        let save = segment(in: source, from: "func save(_ data: Data, barrier: SaveBarrier?) throws {",
                           to: "private struct SaveNamespace")
        let directory = segment(in: source, from: "private func prepareDirectory() throws {",
                                to: "private func excludeFromBackup(")
        let exclusion = segment(in: source, from: "private func excludeFromBackup(",
                                to: "private func protect(")
        let protection = segment(in: source, from: "private func protect(",
                                 to: "private func deleteLegacy(")
        return appearsInOrder(in: load, [
            "try prepareDirectory()", "try protect(fileURL)", "try excludeFromBackup(fileURL)",
            "return try Data(contentsOf: fileURL)",
        ]) && appearsInOrder(in: directory, [
            "try manager.createDirectory(", "attributes: [.posixPermissions: 0o700]",
            "try excludeFromBackup(directory)", "try protect(directory, isDirectory: true)",
        ]) && appearsInOrder(in: save, [
            "Darwin.mkdirat(directoryFD, namespaceName, mode_t(0o700))",
            "let namespaceFD = Darwin.openat(",
            "Darwin.fchmod(namespaceFD, mode_t(0o700))",
            "descriptor = Darwin.openat(",
            "O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600)",
            "try protect(namespace.url, isDirectory: true)", "try excludeFromBackup(namespace.url)",
            "Darwin.fchmod(descriptor, mode_t(0o600))",
            "try protect(namespace.payloadURL)", "try excludeFromBackup(namespace.payloadURL)",
            "Darwin.write(descriptor,", "try sync(descriptor, error: .write)",
            "Darwin.renameat(namespaceFD, SaveNamespace.payloadName, directoryFD, fileURL.lastPathComponent)",
            "try sync(namespaceFD, error: .uncertainCommit)", "try sync(directoryFD, error: .uncertainCommit)",
        ]) && appearsInOrder(in: exclusion, [
            "values.isExcludedFromBackup = true", "try mutableURL.setResourceValues(values)",
            "throw PrivateExternalSyncStorageError.backupExclusion",
        ]) && protection.contains("#if os(iOS) || os(tvOS)")
            && protection.contains(".protectionKey: FileProtectionType.complete")
            && protection.contains(".posixPermissions: isDirectory ? 0o700 : 0o600")
            && occurrences(of: "throw PrivateExternalSyncStorageError.protection", in: protection) == 2
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    private static func appearsInOrder(in source: String, _ needles: [String]) -> Bool {
        var remainder = source[...]
        for needle in needles {
            guard let range = remainder.range(of: needle) else { return false }
            remainder = remainder[range.upperBound...]
        }
        return true
    }

    private static func segment(in source: String, from start: String, to end: String) -> String {
        guard let startRange = source.range(of: start) else { return "" }
        let tail = source[startRange.lowerBound...]
        guard let endRange = tail.range(of: end) else { return String(tail) }
        return String(tail[..<endRange.lowerBound])
    }
}
