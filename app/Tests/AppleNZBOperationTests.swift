import Foundation

private final class Owner: @unchecked Sendable {
    private let lock = NSLock()
    private var current = true
    func invalidate() { lock.withLock { current = false } }
    func check() -> Bool { lock.withLock { current } }
}
#if NZB_OPERATION_FIXTURE && !NZB_WARM_CAPTURE_BASELINE
private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var steps = [PlaybackPreparationState.Step]()
    func append(_ step: PlaybackPreparationState.Step) { lock.withLock { steps.append(step) } }
    var recorded: [PlaybackPreparationState.Step] { lock.withLock { steps } }
}
#endif
private final class CloseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

// The baseline adapter changes only the old URL return shape so the same wire assertions run.
// It supplies no operation ID, cancellation, owner monitoring, or selector behavior absent in production.
#if NZB_OPERATION_BASELINE
extension UsenetNodeClient {
    final class OperationLease: @unchecked Sendable, Equatable {
        static func == (lhs: OperationLease, rhs: OperationLease) -> Bool { lhs === rhs }
        let id = "baseline-has-no-operation"
        func close() {}
    }
    struct Selection: Sendable {
        struct Episode: Sendable { let season: Int; let episode: Int }
        var fileIdx: Int? = nil
        var fileMustInclude: String? = nil
        var episode: Episode? = nil
    }
    struct CreatedStream: Sendable { let url: URL; let lease: OperationLease? }
}
#endif

@main @MainActor private enum AppleNZBOperationTests {
    static var base: String { CommandLine.arguments[1] }
    static func snapshot() async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + "/__snapshot")!)
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    static func creates() async throws -> [[String: Any]] { try await snapshot()["creates"] as! [[String: Any]] }
    static func cancelled(_ id: String) async -> Bool {
        ((try? await snapshot()["cancels"] as? [String]) ?? []).contains(id)
    }
    static func eventually(_ predicate: () async -> Bool) async -> Bool {
        for _ in 0..<60 {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }
    static func create(_ scenario: String = "ready", owner: Owner = Owner(),
                       selection: UsenetNodeClient.Selection = .init(), native: Bool = true) async throws -> UsenetNodeClient.CreatedStream {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        #if NZB_OPERATION_BASELINE
        let url = try await UsenetNodeClient.createStream(endpoint: .init(base: base, requiresNativeCapabilities: native),
            nzbURLs: ["https://fixture.invalid/" + scenario],
            servers: ["nntps://fixture:first@one.invalid:563/2", "nntps://fixture:second@two.invalid:563/2"],
            session: session, timeout: 4)
        return .init(url: url, lease: native ? .init() : nil)
        #else
        // Current production has no legacy capability/lease opt-out.
        return try await UsenetNodeClient.createStream(endpoint: .init(base: base),
            nzbURLs: ["https://fixture.invalid/" + scenario],
            servers: ["nntps://fixture:first@one.invalid:563/2", "nntps://fixture:second@two.invalid:563/2"],
            session: session, timeout: 4, selection: selection, ownerIsCurrent: { owner.check() })
        #endif
    }

    #if NZB_OPERATION_FIXTURE && !NZB_WARM_CAPTURE_BASELINE
    static func checkDirectResolution(_ check: (Bool, String) -> Void) async {
        let cache = FixtureEvidenceCache()
        let coordinator = CoordinatorFixture()
        var direct = FixtureStream(usenetURLs: [], usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        direct.url = "https://fixture.invalid/direct.m3u8"
        let watch = await coordinator.resolveFirstPlayable(candidates: [direct], cachedHashes: [],
            labeledBest: direct, confirmedService: nil, permitsProviderCreate: false)
        let stale = await coordinator.resolveFirstPlayable(candidates: [], cachedHashes: [],
            labeledBest: direct, confirmedService: nil, permitsProviderCreate: false)
        check(watch.permitsFallback && !stale.permitsFallback, "Watch still requires the labelled direct row")
        for manual in [false, true] {
            let ref = await coordinator.resolvedPlaybackRef(for: direct, providerEvidence: cache.providerEvidence(for: direct),
                                                             permitsProviderCreate: manual)
            check(ref == nil, "direct URL remains the player's input for " + (manual ? "manual selection" : "Watch"))
        }
        let entries = await coordinator.resolverEntries
        print("Direct selection: 2 requests, \(entries) coordinator entries, \(cache.snapshotReads) provider snapshots")
        check(entries == 0 && cache.snapshotReads == 0, "direct selection avoids provider snapshots and coordinator work")

        var torrent = direct
        torrent.url = nil
        torrent.infoHash = "CACHED"
        let evidence = cache.providerEvidence(for: torrent)
        _ = await coordinator.resolvedPlaybackRef(for: torrent, providerEvidence: evidence)
        let torrentEntries = await coordinator.resolverEntries
        check(evidence?.service == .torBox && torrentEntries == entries + 1,
              "cached torrent retains its exact provider and enters the resolver")
        _ = await coordinator.resolvedPlaybackRef(for: direct, providerEvidence: evidence)
        check(await coordinator.resolverEntries == torrentEntries, "mismatched evidence stays rejected at admission")

        func checkBound(_ label: String, _ bind: (inout FixtureStream) -> Void) async {
            var bound = direct
            bind(&bound)
            let before = await coordinator.resolverEntries
            let evidence = cache.providerEvidence(for: bound)
            let ref = await coordinator.resolvedPlaybackRef(for: bound, providerEvidence: evidence)
            let after = await coordinator.resolverEntries
            check(evidence == nil && ref == nil && after == before + 1, label + " retains normal checks")
        }
        await checkBound("mixed URL and hash") { $0.infoHash = "cached" }
        await checkBound("installed service") { $0.installedServiceID = InstalledDebridAccess.unresolved }
        await checkBound("server edition") { $0.mediaServerSelectionID = UUID() }
        await checkBound("server route") { $0.mediaServerPlaybackURL = URL(string: "https://fixture.invalid/server") }
        await checkBound("provider") { $0.vortxProvider = "jsplugin:fixture" }
        await checkBound("community grant") { $0.communityPlaybackGrant = UUID() }
        await checkBound("indexer evidence") { $0.indexerEvidence = .init(scope: Data(), provider: Data(), link: Data()) }
        let beforeCancel = await coordinator.resolverEntries
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.resolvedPlaybackRef(for: direct)
        }.value
        let afterCancel = await coordinator.resolverEntries
        check(cancelled == nil && afterCancel == beforeCancel + 1, "cancelled direct selection keeps the cancellation check")
    }
    #endif

    static func main() async throws {
        var failed = 0
        var passed = 0
        func check(_ value: Bool, _ name: String) {
            if value { passed += 1; print("PASS " + name) }
            else { failed += 1; print("FAIL " + name) }
        }
        #if NZB_OPERATION_FIXTURE && !NZB_WARM_CAPTURE_BASELINE
        await checkDirectResolution(check)
        check(!DebridCoordinator.shouldRecordProviderFailure(URLError(.cancelled)),
              "a stopped URL request does not penalize the provider")
        check(!DebridCoordinator.shouldRecordProviderFailure(CancellationError()),
              "cancelling a resolver is not a provider failure")
        check(!DebridCoordinator.shouldRecordProviderFailure(DebridError.sessionChanged),
              "a new account is not a provider failure")
        let countedAfterStop = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return DebridCoordinator.shouldRecordProviderFailure(URLError(.networkConnectionLost))
        }.value
        check(!countedAfterStop, "a cancelled resolver ignores a late transport error")
        check(DebridCoordinator.shouldRecordProviderFailure(URLError(.timedOut)),
              "a real provider timeout still counts")
        #endif
        #if !NZB_OPERATION_BASELINE
        let gib: Int64 = 1024 * 1024 * 1024
        check(UsenetDiskAllowance.bytes(stored: nil, freeDisk: 100 * gib) == nil,
              "an untouched Streaming cache leaves the engine's own usenet disk default")
        check(UsenetDiskAllowance.bytes(stored: 0, freeDisk: 100 * gib) == 0, "Off turns the usenet disk download off")
        check(UsenetDiskAllowance.bytes(stored: -1, freeDisk: 100 * gib) == 50 * gib,
              "Unlimited allows half of free space, enough for a whole film")
        check(UsenetDiskAllowance.bytes(stored: 20 * gib, freeDisk: 100 * gib) == 20 * gib, "a chosen size is used as is")
        check(UsenetDiskAllowance.bytes(stored: 80 * gib, freeDisk: 100 * gib) == 50 * gib,
              "a chosen size never exceeds half of free space")
        check(UsenetDiskAllowance.bytes(stored: -1, freeDisk: nil) == 2 * gib,
              "unknown free space falls back to 2 GB")
        #endif
        let selected = try await create(selection: .init(fileIdx: 0, fileMustInclude: "/S01E02/i", episode: .init(season: 1, episode: 2)))
        let first = try await creates().last!
        let id = selected.lease!.id
        #if !NZB_OPERATION_BASELINE
        let closeCounter = CloseCounter()
        selected.lease?.onClose { closeCounter.increment() }
        #endif
        check(UUID(uuidString: first["operationId"] as? String ?? "") != nil, "UUID exists before native create")
        check(first["fileIdx"] as? Int == 0 && first["fileMustInclude"] as? String == "/S01E02/i"
              && (first["episode"] as? [String: Int]) == ["season": 1, "episode": 2], "all explicit selectors preserved including zero")
        check((first["servers"] as? [String])?.count == 2 && first["fileIdxOrder"] == nil, "ordered servers in one create; no invented index domain")
        check(!(await cancelled(id)), "returned lease survives resolver session invalidation")
        selected.lease?.close(); selected.lease?.close()
        #if !NZB_OPERATION_BASELINE
        selected.lease?.onClose { closeCounter.increment() }
        check(closeCounter.count == 2, "close observers fire once and late registration fires immediately")
        #endif
        check(await eventually { await cancelled(id) }, "explicit close works after resolver session invalidation")
        let cancellations = try await snapshot()["cancels"] as! [String]
        check(cancellations.filter { $0 == id }.count == 1, "repeated close is idempotent")

        #if NZB_OPERATION_BASELINE
        let legacy = try await create(selection: .init(fileIdx: 7), native: false)
        let legacyBody = try await creates().last!
        check(legacy.lease == nil && legacyBody["operationId"] == nil && legacyBody["fileIdx"] == nil,
              "legacy payload and lifetime unchanged")
        #else
        let nativeOnly = try await create(selection: .init(fileIdx: 7))
        let nativeOnlyBody = try await creates().last!
        check(nativeOnly.lease != nil && UUID(uuidString: nativeOnlyBody["operationId"] as? String ?? "") != nil
              && nativeOnlyBody["fileIdx"] as? Int == 7,
              "current native-only endpoint always preserves operation ownership and selectors")
        nativeOnly.lease?.close()
        #endif

        let beforePending = try await creates().count
        let pending = Task { try await create("pending") }
        _ = await eventually { (try? await creates().count) == beforePending + 1 }
        let pendingID = try await creates().last!["operationId"] as? String ?? "baseline-pending"
        pending.cancel()
        do { _ = try await pending.value } catch {}
        check(await eventually { await cancelled(pendingID) }, "caller cancel retires unknown-key operation")

        let owner = Owner()
        let beforeOwnerPending = try await creates().count
        let ownedPending = Task { try await create("pending", owner: owner) }
        _ = await eventually { (try? await creates().count) == beforeOwnerPending + 1 }
        let ownedID = try await creates().last!["operationId"] as? String ?? "baseline-owned"
        owner.invalidate()
        let ownedResult = try? await ownedPending.value
        let ownedCancelled = await eventually { await cancelled(ownedID) }
        check(ownedResult == nil && ownedCancelled,
              "retired owner cannot publish a delayed key")

        let playbackOwner = Owner()
        let playing = try await create(owner: playbackOwner)
        let heldLaunchCopy = playing
        playbackOwner.invalidate()
        check(await eventually { await cancelled(playing.lease!.id) }, "owner retirement closes published lease despite retained reference")
        withExtendedLifetime(heldLaunchCopy) {}

        let current = try await create()
        let prepared = try await create()
        check(!(await cancelled(current.lease!.id)), "next-episode preparation does not retire current playback")
        prepared.lease?.close()
        let preparedCancelled = await eventually { await cancelled(prepared.lease!.id) }
        let currentStillLive = !(await cancelled(current.lease!.id))
        check(preparedCancelled && currentStillLive,
              "discarded prewarm closes only its own operation")

        let successor = try await create()
        // Exact two-value SwiftUI observer body is extracted by the runner.
        let replacement = PlaybackHooks()
        replacement.curDebridRef = .init(nativeUsenetLease: current.lease)
        let changed = replacement.replacementCallback()
        changed(current.lease, current.lease)
        check(!(await cancelled(current.lease!.id)), "same lease engine handoff does not retire playback")
        changed(current.lease, successor.lease)
        let replacedCancelled = await eventually { await cancelled(current.lease!.id) }
        let successorStillLive = !(await cancelled(successor.lease!.id))
        check(replacedCancelled && successorStillLive,
              "accepted differing lease closes old playback while launch copy survives")

        #if !NZB_OPERATION_BASELINE
        let eventOld = try await create()
        let eventNew = try await create()
        let unrelated = try await create()
        replacement.curDebridRef = .init(nativeUsenetLease: unrelated.lease)
        changed(eventOld.lease, eventNew.lease)
        let eventOldClosed = await eventually { await cancelled(eventOld.lease!.id) }
        let eventNewLive = !(await cancelled(eventNew.lease!.id))
        let unrelatedLive = !(await cancelled(unrelated.lease!.id))
        check(eventOldClosed && eventNewLive && unrelatedLive,
              "observer closes the event's old lease, not a later mutable view reference")
        changed(nil, eventNew.lease)
        check(!(await cancelled(eventNew.lease!.id)), "nil-to-lease observation preserves incoming operation")
        changed(eventNew.lease, nil)
        check(await eventually { await cancelled(eventNew.lease!.id) }, "lease-to-nil observation retires outgoing operation")
        unrelated.lease?.close()
        #endif

        let incoming = try await create()
        replacement.curDebridRef = .init(nativeUsenetLease: successor.lease)
        replacement.pendingAdvance = .init(debridRef: .init(nativeUsenetLease: incoming.lease))
        replacement.presentTerminalLoadFailure()
        replacement.leavePlayback()
        check(await eventually {
            let old = await cancelled(successor.lease!.id)
            let next = await cancelled(incoming.lease!.id)
            return old && next
        },
              "actual terminal and stop hooks retire pending and current idempotently")

        for scenario in ["failure", "mismatch", "malformed"] {
            do { _ = try await create(scenario); check(false, scenario + " refuses URL") }
            catch {
                #if !NZB_OPERATION_BASELINE
                if scenario == "mismatch" {
                    check(error as? UsenetNodeClient.ClientError == .selectionUnmatched,
                          "native selector mismatch is not diagnosed as unsupported archive")
                }
                #endif
                let failedID = try await creates().last!["operationId"] as? String ?? "baseline-failure"
                check(await eventually { await cancelled(failedID) }, scenario + " retires its UUID before retry")
            }
        }
        let retry = try await create()
        check(retry.lease?.id != id, "retry has a fresh operation ID")
        retry.lease?.close()

        func droppedLease() async throws -> String { try await create().lease!.id }
        let dropped = try await droppedLease()
        check(await eventually { await cancelled(dropped) }, "monitor does not retain discarded final reference")
        #if !NZB_OPERATION_BASELINE
        let admissionOwner = Owner()
        let admissionLease = try await create(owner: admissionOwner).lease!
        admissionOwner.invalidate()
        do {
            try await admissionLease.validateOwner()
            check(false, "consumer admission rejects retired owner without waiting for monitor")
        } catch {
            check(admissionLease.isClosed, "consumer admission rejects retired owner without waiting for monitor")
        }
        let invalidOwner = Owner(); invalidOwner.invalidate()
        let before = try await creates().count
        do { _ = try await create(owner: invalidOwner) } catch {}
        do { _ = try await create(selection: .init(fileIdx: -1)) } catch {}
        check(try await creates().count == before, "retired owner and invalid selector fail before create")
        let capture = CredentialScopeRegistry.shared.capture()
        let ownerCheck = UsenetLocalResolver.nativeOwnerCheck(capture: capture)
        let capturedValid = await ownerCheck()
        await MainActor.run { CoreBridge.shared.resolveJob = UUID() }
        let validAfterPrewarm = await ownerCheck()
        check(capturedValid && validAfterPrewarm, "actual owner predicate excludes prewarm resolve job")
        await MainActor.run { CoreBridge.shared.generation = UUID() }
        check(!(await ownerCheck()), "actual owner predicate rejects retired native installation")
        let nextCheck = UsenetLocalResolver.nativeOwnerCheck(capture: capture)
        CredentialScopeRegistry.shared.retire()
        check(!(await nextCheck()), "actual owner predicate rejects credential generation change")
        let freshCapture = CredentialScopeRegistry.shared.capture()
        let profileCheck = UsenetLocalResolver.nativeOwnerCheck(capture: freshCapture)
        await MainActor.run { ProfileStore.shared.activeID = UUID() }
        check(!(await profileCheck()), "actual owner predicate rejects profile change")
        await MainActor.run { StremioServer.usenetEndpoint = .init(base: base) }
        let routedServers = ["nntps://fixture:one@one.invalid:563/2"]
        let routed = try await UsenetLocalResolver.resolveRouted(
            nzbURLs: ["https://fixture.invalid/ready"], servers: routedServers,
            selection: .init(fileIdx: 3, episode: .init(season: 0, episode: 1)), ownerIsCurrent: { true })!
        let routedBody = try await creates().last!
        check(routed.nativeLease != nil && routedBody["fileIdx"] as? Int == 3
              && (routedBody["episode"] as? [String: Int]) == ["season": 0, "episode": 1],
              "actual local resolver forwards selection and retains native lease")
        routed.nativeLease?.close()
        #if !NZB_OPERATION_BASELINE
        let healthBefore = try await creates().count
        for enabled in [false, true] {
            RemoteConfig.segment.withLock { $0 = enabled }
            let gapped = try await UsenetLocalResolver.resolveRouted(
                nzbURLs: ["https://fixture.invalid/health-gap"], servers: routedServers, ownerIsCurrent: { true })
            let body = try await creates().last!
            check(gapped?.nativeLease != nil && (enabled ? body["segmentHealth"] as? Bool == true : body["segmentHealth"] == nil),
                  "actual local resolver retains playback and respects the selected-media warning switch (\(enabled))")
            gapped?.nativeLease?.close()
        }
        RemoteConfig.segment.withLock { $0 = false }
        check(try await creates().count == healthBefore + 2 && DiagnosticsLog.warnings.withLock { $0 }
                == ["usenet Selected media may be incomplete. Missing parts=1"],
              "one count-only warning for the opted-in create, with no retry")
        let mappedBefore = try await creates().count
        let mapped = try await UsenetLocalResolver.resolveRouted(
            nzbURLs: ["https://fixture.invalid/mapped"], servers: ["nntps://fixture:one@one.invalid:563/2"],
            selection: .init(fileIdx: 3, fileMustInclude: "/Naruto - 088/i", episode: .init(season: 2, episode: 53)),
            ownerIsCurrent: { true })!
        let mappedCreates = Array(try await creates().dropFirst(mappedBefore))
        check(mappedCreates.count == 2 && mappedCreates[0]["episode"] != nil
              && mappedCreates[1]["episode"] == nil && mappedCreates[1]["fileIdx"] == nil
              && mappedCreates[1]["fileMustInclude"] as? String == "/Naruto - 088/i" && mapped.nativeLease != nil,
              "strict episode mismatch retries once with only the add-on's file pattern")
        check(mappedCreates.allSatisfy { $0["preparationBudgetMs"] == nil }, "legacy create has no negotiated body fields")
        mapped.nativeLease?.close()
        let memorySuite = "test.late-ready.\(UUID().uuidString)"
        let memoryDefaults = UserDefaults(suiteName: memorySuite)!
        defer { memoryDefaults.removePersistentDomain(forName: memorySuite) }
        let lateMemory = UsenetReleaseMemory(defaults: memoryDefaults)
        let lateURLs = ["https://fixture.invalid/ready-memory"]
        for stallInValidation in [false, true] {
            let marker = CloseCounter()
            let before = try await creates().count
            do {
                _ = try await UsenetLocalResolver.resolveRouted(
                    nzbURLs: lateURLs, servers: routedServers,
                    onAttempt: { _, reason, _ in
                        guard reason == "ready" else { return }
                        marker.increment()
                        if !stallInValidation { Thread.sleep(forTimeInterval: 0.55) }
                    }, routeTimeout: 0.5, releaseMemory: lateMemory,
                    ownerIsCurrent: {
                        if stallInValidation && marker.count > 0 { try? await Task.sleep(for: .milliseconds(550)) }
                        return true
                    })
                check(false, "a late ready callback or owner validation cannot return a key")
            } catch UsenetLocalResolver.ResolveError.attemptsFailed(let reason, let complete) {
                check(reason == "network_-1001" && !complete, "expired ready cannot establish absence")
            } catch let timeout as URLError where timeout.code == .timedOut {
                check(stallInValidation, "the response expired at final validation")
            }
            let received = try await creates()
            let operation = received.last?["operationId"] as? String ?? ""
            let closed = await eventually { await cancelled(operation) }
            check(received.count == before + 1 && marker.count == 1 && closed &&
                  lateMemory.knownPostHashes(forNZBURLs: lateURLs) == [nil],
                  "late success closes the operation without remembering or handing off its post")
        }
        let timely = try await UsenetLocalResolver.resolveRouted(nzbURLs: lateURLs, servers: routedServers,
            releaseMemory: lateMemory, ownerIsCurrent: { true })
        check(timely != nil && lateMemory.knownPostHashes(forNZBURLs: lateURLs) == [String(repeating: "d", count: 64)],
              "a timely reply still teaches the release memory")
        timely?.nativeLease?.close()
        let expiredBefore = try await creates().count
        do {
            _ = try await UsenetLocalResolver.resolveRouted(
                nzbURLs: ["https://fixture.invalid/mapped"], servers: ["nntps://fixture:one@one.invalid:563/2"],
                selection: .init(fileIdx: 3, fileMustInclude: "/Naruto - 088/i", episode: .init(season: 2, episode: 53)),
                onAttempt: { _, reason, _ in
                    if reason.contains("retry") { Thread.sleep(forTimeInterval: 0.55) }
                }, routeTimeout: 0.5, ownerIsCurrent: { true })
            check(false, "an expired selector retry cannot open a stream")
        } catch UsenetLocalResolver.ResolveError.attemptsFailed(let reason, let complete) {
            check(reason == "network_-1001" && !complete && !UsenetLocalFailure.cloudCanRecover(reason),
                  "a route timeout cannot establish absence or grant cloud creation")
        }
        check(try await creates().count == expiredBefore + 1, "only the first legacy selector was submitted")
        let silentBefore = try await creates().count
        do {
            _ = try await UsenetLocalResolver.resolveRouted(
                nzbURLs: ["https://fixture.invalid/mapped"], servers: ["nntps://fixture:one@one.invalid:563/2"],
                selection: .init(episode: .init(season: 2, episode: 53)), ownerIsCurrent: { true })
            check(false, "without an add-on pattern an episode mismatch is not retried")
        } catch {
            check(try await creates().count - silentBefore == 1,
                  "without an add-on pattern an episode mismatch is not retried")
        }
        #endif
        let coordinator = CoordinatorFixture()
        let stream = FixtureStream(usenetURLs: ["https://fixture.invalid/ready"],
                                   usenetServers: ["nntps://fixture:one@one.invalid:563/2"],
                                   fileIdx: 0, fileMustInclude: "/special/i")
        let ref = await coordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 0, episode: 4))!
        let coordinatorBody = try await creates().last!
        check(ref.nativeUsenetLease != nil && coordinatorBody["fileIdx"] as? Int == 0
              && coordinatorBody["fileMustInclude"] as? String == "/special/i"
              && (coordinatorBody["episode"] as? [String: Int]) == ["season": 0, "episode": 4],
              "actual coordinator local create retains lease and selected episode")
        let separateConsumer = await coordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 0, episode: 4))!
        ref.nativeUsenetLease?.close()
        let firstConsumerClosed = await eventually { await cancelled(ref.nativeUsenetLease!.id) }
        let secondConsumerLive = !(await cancelled(separateConsumer.nativeUsenetLease!.id))
        check(firstConsumerClosed && secondConsumerLive && ref.nativeUsenetLease != separateConsumer.nativeUsenetLease,
              "same source resolved twice has independent consumer operations")
        separateConsumer.nativeUsenetLease?.close()
        let ownerAtRecovery = UsenetLocalResolver.captureNativeOwner()
        check(await ownerAtRecovery.permitsRecovery(from: separateConsumer.nativeUsenetLease),
              "closed operation still permits fresh same-owner recovery")
        CoreBridge.shared.generation = UUID()
        let successorOwner = UsenetLocalResolver.captureNativeOwner()
        check(!(await successorOwner.permitsRecovery(from: separateConsumer.nativeUsenetLease)),
              "retired previous authority cannot be retargeted to successor recovery")
        #if !NZB_WARM_CAPTURE_BASELINE
        let recoveryCoordinator = CoordinatorFixture(savedServers: [
            .init(name: "Fixture", host: "saved.invalid", port: 563, username: "fixture", password: "synthetic",
                  maxConnections: 2, useSSL: true)
        ])
        let recoveryOriginal = await recoveryCoordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 0, episode: 4))!
        recoveryOriginal.nativeUsenetLease?.close()
        let recovered = try await recoveryCoordinator.recoverUsenetPlayback(for: stream, previous: recoveryOriginal,
                                                                            episode: .init(season: 0, episode: 4))
        check(recovered?.usenetRoute == .savedNNTP && recovered?.nativeUsenetLease != recoveryOriginal.nativeUsenetLease,
              "actual recovery entry permits fresh saved route after same-owner close")
        recovered?.nativeUsenetLease?.close()
        CoreBridge.shared.generation = UUID()
        let beforeRetiredRecovery = try await creates().count
        let refusedRecovery = try? await recoveryCoordinator.recoverUsenetPlayback(for: stream, previous: recoveryOriginal,
                                                                                   episode: .init(season: 0, episode: 4))
        let afterRetiredRecovery = try await creates().count
        check(refusedRecovery == nil && beforeRetiredRecovery == afterRetiredRecovery,
              "actual recovery entry rejects retired old owner with zero new creates")

        let failureStream = FixtureStream(usenetURLs: ["https://fixture.invalid/failure"],
            usenetServers: stream.usenetServers, fileIdx: nil, fileMustInclude: nil)
        let failureGate = FixtureWarmGate()
        let failingCoordinator = CoordinatorFixture(failureGate: failureGate)
        let cloudBeforeRetirement = await FixtureCloudResolver.shared.calls
        let failing = Task { await failingCoordinator.resolvedPlaybackRef(for: failureStream) }
        _ = await eventually { await failureGate.entered }
        CoreBridge.shared.generation = UUID()
        await failureGate.release()
        let retiredFailureResult = await failing.value
        let cloudAfterRetirement = await FixtureCloudResolver.shared.calls
        check(retiredFailureResult == nil && cloudBeforeRetirement == cloudAfterRetirement,
              "actual final local error plus owner retirement makes zero cloud calls")
        let automatic = await CoordinatorFixture().resolvedPlaybackRef(for: failureStream)
        let automaticCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(automatic == nil && automaticCreate == false, "automatic local fallback must not submit an NZB")
        let automaticCached = await CoordinatorFixture().resolvedPlaybackRef(
            for: failureStream, confirmedUsenetURLs: Set(failureStream.usenetURLs))
        let automaticCachedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(automaticCached == nil && automaticCachedCreate == false, "cached label does not authorise an automatic NZB create")
        let beforeExplicit = await FixtureCloudResolver.shared.calls
        let ordinaryFallback = await CoordinatorFixture().resolvedPlaybackRef(
            for: failureStream, permitsUsenetFallbackCreate: true)
        let cloudAfterNormalFallback = await FixtureCloudResolver.shared.calls
        check(ordinaryFallback == nil && cloudAfterNormalFallback == beforeExplicit + 1,
              "an add-on-only refusal permits reuse checks without starting a job")
        let fallbackAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(fallbackAllowedCreate == false, "an add-on counts as local coverage even without saved providers")
        let unreadable = CoordinatorFixture(savedServers: nil)
        let noServers = FixtureStream(usenetURLs: ["https://fixture.invalid/unreadable"], usenetServers: [],
                                      fileIdx: nil, fileMustInclude: nil)
        _ = await unreadable.resolveExplicitUsenetPlayback(for: noServers)
        let unreadableCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(unreadableCreate == false, "an unreadable account is not permission to submit to the cloud")
        let plainLogin = UsenetProviderServer(name: "Old", host: "old.invalid", port: 119,
            username: "fixture", password: "synthetic", maxConnections: 2, useSSL: false)
        let blocked = CoordinatorFixture(savedServers: [plainLogin])
        let blockedOnly = FixtureStream(usenetURLs: ["https://fixture.invalid/plain"], usenetServers: [],
                                        fileIdx: nil, fileMustInclude: nil)
        let beforeBlocked = try await creates().count
        _ = await blocked.resolveExplicitUsenetPlayback(for: blockedOnly)
        let blockedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        let afterBlocked = try await creates().count
        check(afterBlocked == beforeBlocked && blockedCreate != true,
              "a blocked saved login sends no local credentials and grants no cloud create")
        let insecureHint = FixtureStream(usenetURLs: ["https://fixture.invalid/insecure-hint"],
            usenetServers: ["nntp://fixture:synthetic@old.invalid:119/2"], fileIdx: nil, fileMustInclude: nil)
        _ = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: insecureHint)
        let afterInsecure = try await creates().count
        let hintCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(afterInsecure == afterBlocked && hintCreate != true, "a rejected add-on cannot enable a new download")
        _ = await blocked.resolvedPlaybackRef(for: blockedOnly, confirmedUsenetURLs: Set(blockedOnly.usenetURLs))
        let blockedHintCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(blockedHintCreate == false, "an automatic cache hint cannot turn a paused login into cloud consent")
        _ = await blocked.resolveExplicitUsenetPlayback(for: blockedOnly, torBoxCachedUsenetURLs: Set(blockedOnly.usenetURLs))
        let blockedExplicitCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(blockedExplicitCreate == false, "a cached label does not prove ownership of an existing download")
        await FixtureCloudResolver.shared.setExistingJob(true)
        let reused = await blocked.resolvedPlaybackRef(for: blockedOnly)
        let reusedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        await FixtureCloudResolver.shared.setExistingJob(false)
        check(reused?.usenetRoute == .torBoxCloud && reusedCreate == false,
              "a paused login does not prevent reuse of a verified cloud job")
        let secureBackup = UsenetProviderServer(name: "Backup", host: "secure.invalid", port: 563,
            username: "fixture", password: "synthetic", maxConnections: 2, useSSL: true)
        let original = try JSONEncoder().encode(UsenetProviderServerList(servers: [secureBackup]))
        let row = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        check((row["servers"] as! [[String: Any]])[0]["automaticUse"] == nil,
              "default saved servers retain the original local format")
        for usage: Any in ["metered", "blocked", "backup", "unknown", false, NSNull()] {
            var document = row
            var items = row["servers"] as! [[String: Any]]
            items[0]["automaticUse"] = usage
            document["servers"] = items
            let read = UsenetProviderServerList.decode(try JSONSerialization.data(withJSONObject: document))
            guard let choice = usage as? String, ["metered", "blocked"].contains(choice) else {
                check(read == nil, "malformed local usage cannot grant unrestricted access")
                continue
            }
            let restricted = read!.enabledServers[0]
            var duplicate = secureBackup
            duplicate.id = UUID().uuidString
            let policy = [duplicate, restricted]
            let roundTrip = try JSONSerialization.jsonObject(with: JSONEncoder().encode(read!)) as! [String: Any]
            check((roundTrip["servers"] as! [[String: Any]])[0]["automaticUse"] as? String == choice,
                  "per-account restrictions survive a local save")
            check(UsenetProviderServerList.lookupURLs(policy).isEmpty && read!.firstEnabledCredentials == nil,
                  "a restricted provider grants no legacy credentials or lookup scope")
            let count = try await creates().count
            let coordinator = CoordinatorFixture(savedServers: policy)
            _ = await coordinator.resolveExplicitUsenetPlayback(for: blockedOnly)
            let after = try await creates().count
            let paid = await FixtureCloudResolver.shared.lastAllowCreate
            check(after == count && paid != true, "a partial saved group never goes to legacy create or paid fallback")
            var disabled = restricted
            disabled.enabled = false
            check(UsenetProviderServerList.lookupURLs([disabled, duplicate]) == [duplicate.nntpServerURL],
                  "a disabled restriction leaves the active set unchanged")
        }
        var missingOnly = secureBackup
        missingOnly.id = UUID().uuidString
        guard let backupRole = UsenetProviderServer.AutomaticUse(rawValue: "backup") else { fatalError("missing backup role") }
        missingOnly.usage = backupRole
        for accounts in [[missingOnly], [missingOnly, secureBackup]] {
            let count = try await creates().count
            let policy = CoordinatorFixture(savedServers: accounts)
            _ = await policy.resolveExplicitUsenetPlayback(for: blockedOnly)
            let after = try await creates().count
            let paid = await FixtureCloudResolver.shared.lastAllowCreate
            check(count == after && paid != true, "a missing-only account grants no legacy create or paid fallback")
        }
        let mixed = CoordinatorFixture(savedServers: [plainLogin, secureBackup])
        let backup = await mixed.resolvedPlaybackRef(for: blockedOnly)
        let sentToBackup = try await creates().last?["servers"] as? [String]
        check(backup?.usenetRoute == .savedNNTP && sentToBackup == [secureBackup.nntpServerURL],
              "an old plain login leaves the encrypted backup usable")
        backup?.nativeUsenetLease?.close()
        let ownProviders = CoordinatorFixture(savedServers: [
            .init(name: "Fixture", host: "saved.invalid", port: 563, username: "fixture", password: "synthetic",
                  maxConnections: 2, useSSL: true)
        ])
        let ownProvidersResult = await ownProviders.resolvedPlaybackRef(for: failureStream)
        let ownProvidersAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        check(ownProvidersResult == nil && ownProvidersAllowedCreate == false,
              "with own providers a failed local play never starts a new cloud download")
        let ownExplicit = await ownProviders.resolveExplicitUsenetPlayback(for: failureStream)
        if case .failed(let message) = ownExplicit {
            check(message == UsenetFailureMessage.forLocalReason("http_503_resource_limit")! + " "
                    + UsenetFailureMessage.torBoxNotTried,
                  "explicit failure explains the provider route's actual reason and that TorBox wasn't tried")
        } else { check(false, "explicit failure explains the provider route's actual reason and that TorBox wasn't tried") }

        // A cache hint permits only a reuse check while a local route is configured.
        let cachedNZB = "https://fixture.invalid/failure"
        let createsBeforeCachedTap = try await creates().count
        let cachedTap = await ownProviders.resolveExplicitUsenetPlayback(for: failureStream,
                                                                         torBoxCachedUsenetURLs: [cachedNZB])
        let cachedTapAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        let createsAfterCachedTap = try await creates().count
        if case .failed = cachedTap {
            check(cachedTapAllowedCreate == false && createsAfterCachedTap == createsBeforeCachedTap + 2,
                  "a cache miss retries the add-on and saved backup without cloud create")
        } else { check(false, "a cache hint cannot substitute for verified job ownership") }

        let firstHint = stream.usenetServers[0]
        let blockedHint = "nntps://fixture:synthetic@127.0.0.1:563/2"
        var paused = secureBackup
        paused.enabled = false
        var local = secureBackup
        local.host = "192.168.1.2"
        var oversized = secureBackup
        oversized.password = String(repeating: "x", count: 1025)
        var metered = secureBackup
        metered.usage = .metered
        for (id, hints, saved, outcome, mayCreate) in [
            ("metered-addon", [firstHint], [metered], "all-missing", false),
            ("metered-addon-gap", [firstHint], [metered], "segment-gap", false),
            ("no-local", [], [], "failure", true),
            ("disabled", [], [paused], "failure", true),
            ("invalid", ["invalid"], [], "failure", false),
            ("omitted", ["invalid", firstHint], [secureBackup], "segment-gap", false),
            ("private", [blockedHint], [], "provider-timeout", false),
            ("saved-private", [], [local, secureBackup], "all-missing", false),
            ("oversized", [], [oversized, secureBackup], "all-missing", false),
            ("oversized-hint", [oversized.nntpServerURL, firstHint], [secureBackup], "segment-gap", false),
            ("too-many", Array(repeating: firstHint, count: 17), [], "segment-gap", false),
            ("unknown", [firstHint], [], "echo", false),
            ("timeout", [firstHint], [], "bare-timeout", false),
            ("bad-status", [firstHint], [], "wrong-status", false),
            ("refused", [firstHint], [secureBackup], "pair-indexer-refused_segment-gap", false),
            ("typed-timeout", [firstHint], [], "provider-timeout", false),
            ("typed-plus-known", [firstHint], [secureBackup], "pair-provider-timeout_segment-gap", false),
            ("no-post", [firstHint], [], "unknown-post", false),
            ("contradiction", [firstHint], [], "conflict", false),
            ("different-posts", [firstHint], [secureBackup], "pair-other-post_all-missing", false),
            ("unknown-first", [firstHint], [secureBackup], "pair-echo_all-missing", false),
            ("denied-first", [firstHint], [secureBackup], "pair-denied_segment-gap", false),
            ("denied-last", [firstHint], [secureBackup], "pair-segment-gap_denied", false),
            ("valid", [firstHint, firstHint], [secureBackup, secureBackup], "pair-article-missing_segment-gap", true),
            ("all-missing", [firstHint], [secureBackup], "all-missing", true),
        ] as [(String, [String], [UsenetProviderServer], String, Bool)] {
            let row = FixtureStream(usenetURLs: ["https://fixture.invalid/coverage/\(id)/\(outcome)"],
                                    usenetServers: hints, fileIdx: nil, fileMustInclude: nil)
            let tested = CoordinatorFixture(savedServers: saved)
            let answer = await tested.resolveExplicitUsenetPlayback(for: row)
            let allowed = await FixtureCloudResolver.shared.lastAllowCreate
            let played: Bool
            if case .ready(let ref) = answer { played = ref.usenetRoute == .torBoxCloud } else { played = false }
            check(allowed == mayCreate && played == mayCreate, "original provider coverage: " + id)
            if id == "metered-addon" {
                let known = UsenetReleaseMemory.shared.knownPostHashes(forNZBURLs: row.usenetURLs)
                check(known == [nil], "a partial add-on failure cannot link a missing post to a restricted set")
            }
            if outcome.contains("all-missing"), id != "all-missing" {
                guard case .failed(let message) = answer,
                      let missing = UsenetFailureMessage.forLocalReason("http_502_" + UsenetNodeClient.missingOnEveryProviderCode)
                else { check(false, "incomplete evidence must report a failure: " + id); continue }
                check(!message.hasPrefix(missing), "partial evidence cannot report every provider as missing: " + id)
            }
        }
        let cachedRestricted = CoordinatorFixture(savedServers: [metered])
        let beforeRestricted = try await creates().count
        await FixtureCloudResolver.shared.setExistingJob(true)
        let existing = await cachedRestricted.resolvedPlaybackRef(for: blockedOnly)
        let reusePaid = await FixtureCloudResolver.shared.lastAllowCreate
        await FixtureCloudResolver.shared.setExistingJob(false)
        let afterRestricted = try await creates().count
        check(existing?.usenetRoute == .torBoxCloud && reusePaid == false && afterRestricted == beforeRestricted,
              "a metered saved account leaves verified cloud reuse available without a new job")
        for hints in [[firstHint], ["invalid"], [blockedHint], [firstHint, "invalid"]] {
            let row = FixtureStream(usenetURLs: ["https://fixture.invalid/coverage/cached/ready"],
                                    usenetServers: hints, fileIdx: nil, fileMustInclude: nil)
            let cacheMiss = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: row, torBoxCachedUsenetURLs: Set(row.usenetURLs))
            let allowed = await FixtureCloudResolver.shared.lastAllowCreate
            if case .ready(let ref) = cacheMiss {
                check(ref.usenetRoute == .addonNNTP && allowed == false, "add-on cache miss can retry locally only")
                ref.nativeUsenetLease?.close()
            } else { check(allowed == false && !hints.contains(firstHint), "refused hints cannot create a paid cache job") }
        }
        let peer = FixtureStream(usenetURLs: ["https://fixture.invalid/not-chosen/ready"],
                                 usenetServers: [firstHint], fileIdx: nil, fileMustInclude: nil)
        for (id, hints, explicit, mayPlay) in [("addon", [firstHint], true, true),
                                               ("blocked", [blockedHint], true, false),
                                               ("automatic", [firstHint], false, false),
                                               ("saved", [], true, true)] {
            let watch = CoordinatorFixture(savedServers: id == "saved" ? [secureBackup] : [])
            let row = FixtureStream(usenetURLs: ["https://fixture.invalid/watch/" + id + "/ready"],
                                    usenetServers: hints, fileIdx: nil, fileMustInclude: nil)
            let before = try await creates().count
            let cloudBefore = await FixtureCloudResolver.shared.calls
            let selected = await watch.resolveFirstPlayable(candidates: [peer, row], cachedHashes: [],
                cachedUsenetURLs: Set(peer.usenetURLs + row.usenetURLs), labeledBest: row,
                confirmedService: .torBox, permitsProviderCreate: explicit,
                tapOwner: UsenetLocalResolver.captureNativeOwner())
            let after = try await creates()
            let cloudAfter = await FixtureCloudResolver.shared.calls
            let allowed = await FixtureCloudResolver.shared.lastAllowCreate
            check(!selected.permitsFallback && after.count == before + (mayPlay ? 1 : 0)
                  && (mayPlay ? selected.winner?.stream == row && after.last?["nzbUrls"] as? [String] == row.usenetURLs
                              : selected.winner == nil)
                  && cloudAfter == cloudBefore + 1 && allowed == false,
                  "Watch retries only its explicitly selected local row after a cloud miss: " + id)
            selected.winner?.ref.nativeUsenetLease?.close()
        }
        // A queued request must stay with the viewer who pressed Watch, even
        // when the profile changes before the resolver gets its first turn.
        let tapOwner = UsenetLocalResolver.captureNativeOwner()
        let priorProfile = ProfileStore.shared.activeID
        let localBeforeSwitch = try await creates().count
        let cloudBeforeSwitch = await FixtureCloudResolver.shared.calls
        let pendingWatch = Task { @MainActor in
            await coordinator.resolveFirstPlayable(candidates: [peer], cachedHashes: [],
                cachedUsenetURLs: Set(peer.usenetURLs), labeledBest: peer,
                confirmedService: .torBox, permitsProviderCreate: true, tapOwner: tapOwner)
        }
        let pendingNZB = Task { @MainActor in
            await coordinator.resolveExplicitUsenetPlayback(for: peer, tapOwner: tapOwner)
        }
        ProfileStore.shared.activeID = UUID()
        CoreBridge.shared.generation = UUID()
        let retiredWatch = await pendingWatch.value
        let retiredNZB = await pendingNZB.value
        let localAfterSwitch = try await creates().count
        let cloudAfterSwitch = await FixtureCloudResolver.shared.calls
        check(retiredWatch.winner == nil && !retiredWatch.permitsFallback, "old Watch cannot resolve for the new viewer")
        if case .failed = retiredNZB { check(true, "old NZB request is retired") }
        else { check(false, "old NZB request is retired") }
        check(localAfterSwitch == localBeforeSwitch && cloudAfterSwitch == cloudBeforeSwitch,
              "queued requests make no local or cloud calls after a profile switch")
        ProfileStore.shared.activeID = priorProfile
        CoreBridge.shared.generation = UUID()
        let watchGate = FixtureWarmGate()
        await ProviderCircuitBreaker.shared.gateAdmission(watchGate)
        let beforeRetiredWatch = try await creates().count
        let retiringWatch = Task { await coordinator.resolveFirstPlayable(candidates: [peer, stream], cachedHashes: [],
            cachedUsenetURLs: Set(stream.usenetURLs), labeledBest: stream, confirmedService: .torBox,
            permitsProviderCreate: true) }
        let heldWatch = await eventually { await watchGate.entered }
        CoreBridge.shared.generation = UUID()
        await watchGate.release()
        let droppedWatch = await retiringWatch.value
        let afterRetiredWatch = try await creates().count
        check(heldWatch && droppedWatch.winner == nil && !droppedWatch.permitsFallback
              && beforeRetiredWatch == afterRetiredWatch, "a retired Watch miss cannot start a local retry")

        let backupOnly = await CoordinatorFixture(savedServers: [local, oversized, secureBackup]).resolvedPlaybackRef(
            for: FixtureStream(usenetURLs: ["https://fixture.invalid/backup/ready"], usenetServers: [],
                               fileIdx: nil, fileMustInclude: nil))
        let backupServers = try await creates().last?["servers"] as? [String]
        check(backupOnly?.usenetRoute == .savedNNTP && backupServers == [secureBackup.nntpServerURL],
              "a denied literal cannot displace or join a public backup")
        backupOnly?.nativeUsenetLease?.close()

        // TorBox failing a row it marked cached still leaves the viewer's own providers: one more try, local only.
        let markedReady = [stream.usenetURLs[0]]
        await FixtureCloudResolver.shared.setError(.providerError("fixture"))
        var unknownInstallation = stream
        unknownInstallation.installedServiceID = UUID()
        let cloudBeforeUnknown = await FixtureCloudResolver.shared.calls
        _ = await ownProviders.resolveExplicitUsenetPlayback(for: unknownInstallation,
                                                            torBoxCachedUsenetURLs: Set(markedReady))
        let cloudAfterUnknown = await FixtureCloudResolver.shared.calls
        check(cloudAfterUnknown == cloudBeforeUnknown, "an unknown installation cannot use a cached TorBox NZB marker")
        let cloudBeforeMarkedFailure = await FixtureCloudResolver.shared.calls
        let markedFailure = await ownProviders.resolveExplicitUsenetPlayback(for: stream, episode: .init(season: 0, episode: 4),
                                                                             torBoxCachedUsenetURLs: Set(markedReady))
        let cloudAfterMarkedFailure = await FixtureCloudResolver.shared.calls
        await FixtureCloudResolver.shared.setError(nil)
        if case .ready(let ref) = markedFailure {
            check(ref.usenetRoute != .torBoxCloud && ref.nativeUsenetLease != nil
                  && cloudAfterMarkedFailure == cloudBeforeMarkedFailure + 1,
                  "a TorBox failure on a marked row falls back to own providers without asking TorBox again")
            ref.nativeUsenetLease?.close()
        } else { check(false, "a TorBox failure on a marked row falls back to own providers without asking TorBox again") }
        // A stale marker: TorBox acknowledged a download that is still preparing. Own providers still play it.
        await FixtureCloudResolver.shared.setExistingJob(true)
        await FixtureCloudResolver.shared.setError(.notReady)
        let existingSteps = ProgressRecorder()
        let markedPreparing = await ownProviders.resolveExplicitUsenetPlayback(for: stream, episode: .init(season: 0, episode: 4),
            torBoxCachedUsenetURLs: Set(markedReady), onProgress: { existingSteps.append($0) })
        check(existingSteps.recorded == [.existingDownload, .usenet], "the existing job is checked before local recovery")
        await FixtureCloudResolver.shared.setError(nil)
        await FixtureCloudResolver.shared.setExistingJob(false)
        if case .ready(let ref) = markedPreparing {
            check(ref.usenetRoute != .torBoxCloud && ref.nativeUsenetLease != nil,
                  "a marked row TorBox is still preparing plays from own providers")
            ref.nativeUsenetLease?.close()
        } else { check(false, "a marked row TorBox is still preparing plays from own providers") }

        // A new attempt never shows an earlier attempt's reason: the first try records the add-on server's
        // reason, then a cloud-only attempt (no provider left to retry) fails on its own.
        let staleCoordinator = CoordinatorFixture()
        _ = await staleCoordinator.resolveExplicitUsenetPlayback(for: failureStream)
        let cloudOnlyStream = FixtureStream(usenetURLs: failureStream.usenetURLs, usenetServers: [],
                                            fileIdx: nil, fileMustInclude: nil)
        await FixtureCloudResolver.shared.setError(.providerError("fixture"))
        let staleCheck = await staleCoordinator.resolveExplicitUsenetPlayback(for: cloudOnlyStream,
                                                                              torBoxCachedUsenetURLs: [cachedNZB])
        await FixtureCloudResolver.shared.setError(nil)
        if case .failed(let message) = staleCheck {
            check(message != UsenetFailureMessage.forLocalReason("http_503_resource_limit")
                  && !message.contains(UsenetFailureMessage.forLocalReason("http_503_resource_limit")!),
                  "a new attempt clears the previous attempt's failure reason")
        } else { check(false, "a new attempt clears the previous attempt's failure reason") }

        // Own providers failing in a way TorBox can fix lets TorBox download this NZB once per account, even
        // after the resolver is rebuilt; later taps never start another download.
        let incompleteStream = FixtureStream(usenetURLs: ["https://fixture.invalid/segment-gap"],
                                          usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let fallbackSteps = ProgressRecorder()
        let firstFallback = await ownProviders.resolveExplicitUsenetPlayback(for: incompleteStream,
            onProgress: { fallbackSteps.append($0) })
        check(fallbackSteps.recorded == [.usenet, .checkingTorBox], "one local attempt followed by one TorBox check")
        let firstFallbackAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        if case .ready(let ref) = firstFallback {
            check(ref.usenetRoute == .torBoxCloud && firstFallbackAllowedCreate == true,
                  "a verified incomplete post lets TorBox download this NZB once")
        } else { check(false, "a verified incomplete post lets TorBox download this NZB once") }
        let rebuiltCoordinator = CoordinatorFixture(savedServers: ownProviders.savedServers)
        let repeatedFallback = await rebuiltCoordinator.resolveExplicitUsenetPlayback(for: incompleteStream)
        let repeatedAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        if case .failed(let message) = repeatedFallback {
            check(repeatedAllowedCreate == false
                  && message.hasPrefix(UsenetFailureMessage.forLocalReason("http_502_nzb_segment_gap")!),
                  "a failed local try never starts repeated TorBox downloads")
        } else { check(false, "a failed local try never starts repeated TorBox downloads") }

        // A failed or refused TorBox create never uses up that one download: the next tap may still start it,
        // and only once TorBox acknowledges a create does the next tap stop asking.
        let refusedCreateStream = FixtureStream(usenetURLs: ["https://fixture.invalid/refused-create/segment-gap"],
                                                usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        await FixtureCloudResolver.shared.setError(.providerError("fixture"))
        let refusedCreate = await ownProviders.resolveExplicitUsenetPlayback(for: refusedCreateStream)
        let refusedCreateAllowed = await FixtureCloudResolver.shared.lastAllowCreate
        await FixtureCloudResolver.shared.setError(nil)
        let retriedCreate = await CoordinatorFixture(savedServers: ownProviders.savedServers)
            .resolveExplicitUsenetPlayback(for: refusedCreateStream)
        let retriedCreateAllowed = await FixtureCloudResolver.shared.lastAllowCreate
        var refusedCreateFailed = false
        if case .failed = refusedCreate { refusedCreateFailed = true }
        var retriedCreatePlayed = false
        if case .ready(let ref) = retriedCreate { retriedCreatePlayed = ref.usenetRoute == .torBoxCloud }
        check(refusedCreateFailed && refusedCreateAllowed == true && retriedCreatePlayed && retriedCreateAllowed == true,
              "a refused TorBox create gives the one download back for the next tap")
        _ = await CoordinatorFixture(savedServers: ownProviders.savedServers)
            .resolveExplicitUsenetPlayback(for: refusedCreateStream)
        let spentCreateAllowed = await FixtureCloudResolver.shared.lastAllowCreate
        check(spentCreateAllowed == false, "an acknowledged TorBox create spends the one download")

        // An indexer refusal never starts a TorBox download (TorBox would fetch the same refused link), and the
        // message names the indexer, not TorBox.
        let refusedStream = FixtureStream(usenetURLs: ["https://fixture.invalid/indexer-refused"],
                                          usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let mixedScope = CoreBridge.shared.indexerRefusalScope(for: "tt-mixed")!
        var issued = refusedStream
        issued.indexerEvidence = UsenetIndexerRefusals.evidence(scope: mixedScope,
            provider: UsenetIndexerRefusals.provider(scope: mixedScope, id: "first"), link: issued.usenetURLs[0])
        let partlyBlocked = await mixed.resolveExplicitUsenetPlayback(for: issued, titleID: "tt-mixed")
        if case .failed(let message) = partlyBlocked {
            check(message == UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error_code_501")
                  && UsenetIndexerRefusals.shared.snapshot(for: mixedScope).penalizes(issued),
                  "the encrypted backup's indexer refusal stays actionable with a paused login")
        } else { check(false, "a mixed list must report the indexer refusal") }
        let refused = await ownProviders.resolveExplicitUsenetPlayback(for: refusedStream)
        let refusedAllowedCreate = await FixtureCloudResolver.shared.lastAllowCreate
        if case .failed(let message) = refused {
            check(refusedAllowedCreate == false
                  && message == UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error_code_501"),
                  "an indexer refusal never starts a TorBox download and says the indexer refused")
        } else { check(false, "an indexer refusal never starts a TorBox download and says the indexer refused") }

        let refusalRevision = UsenetIndexerRefusals.shared.revision
        _ = await ownProviders.resolveExplicitUsenetPlayback(for: refusedStream, titleID: "tt-mixed")
        _ = await ownProviders.resolveExplicitUsenetPlayback(for: issued, titleID: "tt-other")
        _ = await ownProviders.resolveExplicitUsenetPlayback(for: failureStream, titleID: "tt-fixture-resource")
        check(UsenetIndexerRefusals.shared.revision == refusalRevision,
              "an unsigned row, another title and an unrelated failure cannot demote an indexer")
        CoreBridge.shared.indexerRevision += 1
        _ = await ownProviders.resolveExplicitUsenetPlayback(for: issued, titleID: "tt-mixed")
        check(UsenetIndexerRefusals.shared.revision == refusalRevision,
              "a replaced indexer cannot inherit a refusal from a held tap")

        // Play-begin and outcome lines name the indexer host only.
        let diagnosticStream = FixtureStream(usenetURLs: ["https://fixture.invalid/api?t=get&id=9&apikey=fixture-secret"],
                                             usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let beginLine = UsenetPlaybackDiagnostics.routes(diagnosticStream)
        let outcomeLine = UsenetPlaybackDiagnostics.outcome(.failed("fixture"), stream: diagnosticStream, startedAt: 0)
        check(beginLine.contains("indexer=fixture.invalid") && outcomeLine.contains("indexer=fixture.invalid")
              && ![beginLine, outcomeLine].contains { $0.contains("apikey") || $0.contains("fixture-secret") || $0.contains("/api") },
              "play-begin and outcome lines name the indexer host and nothing else of the link")
        check(UsenetFailureMessage.forLocalReason("http_504_provider_timeout")?.contains("in time") == true
              && UsenetFailureMessage.forLocalReason("selection_unmatched")?.contains("episode") == true
              && UsenetFailureMessage.forLocalReason("http_502_provider_unavailable")?.contains("couldn't fetch") == true
              && UsenetFailureMessage.forLocalReason("cancelled") == nil,
              "failure messages map only the engine's fixed reason codes")

        // The engine's newer vocabulary is accepted when present; older bodies keep their meaning, and any
        // other body text is still dropped.
        for (scenario, expected) in [("indexer-refused", "http_502_nzb_indexer_error_code_501"),
                                     ("indexer-refused-legacy", "http_502_nzb_indexer_error"),
                                     ("indexer-bad-code", "http_502_nzb_indexer_error"),
                                     ("indexer-http", "http_502_nzb_indexer_http_429"),
                                     ("segment-gap", "http_502_nzb_segment_gap"),
                                     ("article-missing", "http_502_article_missing"),
                                     ("echo", "http_502")] {
            do { _ = try await create(scenario); check(false, "engine body \(scenario) is a failure") }
            catch {
                check(UsenetNodeClient.failureReason(error) == expected,
                      "engine body \(scenario) reports the fixed reason \(expected)")
            }
        }
        let refusal = UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error")
        check(refusal?.contains("indexer") == true && refusal?.contains("couldn't fetch") == false,
              "an indexer refusal is not blamed on the usenet providers")
        check(UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error_code_501")?.contains("limit") == true
              && UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_http_429")?.contains("limit") == true,
              "an indexer download limit says so")
        check(UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error_code_100")?.contains("API key") == true
              && UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_http_401")?.contains("API key") == true,
              "an indexer key problem says so")
        check(["http_502_nzb_indexer_error_code_300", "http_502_nzb_indexer_http_404"].allSatisfy {
                  let message = UsenetFailureMessage.forLocalReason($0)
                  return message?.contains("removed") == true && message?.contains("indexer") == true
              }, "an indexer's removed release says so")
        let incomplete = UsenetFailureMessage.forLocalReason("http_502_article_integrity_failed")
        check(incomplete?.contains("incomplete") == true && incomplete?.contains("couldn't fetch") == false,
              "an incomplete NZB says it is incomplete")
        check(["http_502_nzb_segment_gap", "http_502_nzb_duplicate_segment", "http_502_nzb_claim_mismatch",
               "http_502_yenc_crc", "http_502_archive_volume_gap", "http_502_article_missing"]
                .allSatisfy { UsenetFailureMessage.forLocalReason($0) == incomplete },
              "the engine's incomplete or damaged NZB sub-codes share the incomplete message")
        let timeout = UsenetFailureMessage.forLocalReason("http_504_provider_timeout")
        check(timeout != nil && timeout != incomplete && timeout != refusal, "a provider timeout keeps its own message")
        check(!UsenetLocalFailure.cloudCanRecover("http_504_provider_timeout")
              && UsenetLocalFailure.cloudCanRecover("http_502_nzb_segment_gap")
              && UsenetLocalFailure.cloudCanRecover("http_502_article_integrity_failed")
              && UsenetLocalFailure.cloudCanRecover("unsupported_archive")
              && !UsenetLocalFailure.cloudCanRecover("http_502_nzb_indexer_error_code_501")
              && !UsenetLocalFailure.cloudCanRecover("http_502_nzb_indexer_http_429")
              && !UsenetLocalFailure.cloudCanRecover("http_502_nzb_unreadable")
              && !UsenetLocalFailure.cloudCanRecover("http_503_resource_limit")
              && !UsenetLocalFailure.cloudCanRecover("selection_unmatched")
              && !UsenetLocalFailure.cloudCanRecover("cancelled"),
              "only failures TorBox can fix may start a TorBox download, never an indexer refusal")

        await FixtureCloudResolver.shared.setExistingJob(true)
        let localBeforeCloudRetry = try await creates().count
        let resumedCloud = await CoordinatorFixture().resolvedPlaybackRef(for: stream)
        let localAfterCloudRetry = try await creates().count
        check(resumedCloud?.usenetRoute == .torBoxCloud && localBeforeCloudRetry == localAfterCloudRetry,
              "actual cloud Retry does not restart earlier native routes")
        let cloudBeforeGate = await FixtureCloudResolver.shared.calls
        let gatedRetry = await CoordinatorFixture().resolvedPlaybackRef(for: stream, confirmedUsenetURLs: [])
        let cloudAfterGate = await FixtureCloudResolver.shared.calls
        check(gatedRetry?.usenetRoute == .torBoxCloud && cloudAfterGate == cloudBeforeGate + 1,
              "same owned cloud job resumes despite a stale negative cache snapshot")
        await FixtureCloudResolver.shared.setDelay(.seconds(5))
        let deadlineStarted = ContinuousClock.now
        let deadlineResult = await CoordinatorFixture().resolvedPlaybackRef(
            for: stream, usenetResolveTimeout: .milliseconds(10))
        check(deadlineResult == nil && deadlineStarted.duration(to: .now) < .seconds(1),
              "actual coordinator deadline cancels cloud polling within caller budget")
        // A viewer's TorBox wait is not cut off at the caller's budget: the TorBox leg gets the wait's own limit.
        await FixtureCloudResolver.shared.setDelay(.milliseconds(300))
        let outlastingWait = TorBoxUsenetWait(limit: .seconds(2), onUpdate: { _ in })
        let outlasted = await CoordinatorFixture().resolvedPlaybackRef(
            for: stream, usenetResolveTimeout: .milliseconds(10), usenetWait: outlastingWait)
        check(outlasted?.usenetRoute == .torBoxCloud,
              "a viewer's TorBox wait outlasts the caller's budget and plays the same job")
        await FixtureCloudResolver.shared.setDelay(nil)
        await FixtureCloudResolver.shared.setError(.notReady)
        let explicitPending = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: stream)
        if case .failed(let message) = explicitPending {
            check(message.contains("TorBox is still preparing") && !message.contains("Native playback supports"),
                  "actual explicit pending result explains same-job Retry instead of an archive failure")
        } else { check(false, "actual explicit pending result explains same-job Retry instead of an archive failure") }
        let autoHadWait = await FixtureCloudResolver.shared.lastHadWait
        check(autoHadWait == false, "a tap with no wait keeps TorBox's short bounded check")
        // A viewer waiting on TorBox: the wait reaches the cloud resolve, and its limit says TorBox carries on.
        let pendingUpdates = FixtureWaitUpdates()
        let pendingWait = TorBoxUsenetWait(onUpdate: { pendingUpdates.append($0) })
        let waitedPending = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: stream, wait: pendingWait)
        let pendingHadWait = await FixtureCloudResolver.shared.lastHadWait
        if case .failed(let message) = waitedPending {
            check(pendingHadWait == true && message == TorBoxUsenetWait.stillPreparingMessage
                  && pendingUpdates.snapshot() == [.stillPreparing(nil), .ended],
                  "a wait that reaches its limit says TorBox carries on preparing")
        } else { check(false, "a wait that reaches its limit says TorBox carries on preparing") }
        await FixtureCloudResolver.shared.setError(nil)
        // Back before or during the wait: no other route is tried and the message says the job carries on.
        let stoppedWait = TorBoxUsenetWait(onUpdate: { _ in })
        stoppedWait.token.stop()
        let cloudBeforeStop = await FixtureCloudResolver.shared.calls
        let localBeforeStop = try await creates().count
        let stopped = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: stream, wait: stoppedWait)
        let cloudAfterStop = await FixtureCloudResolver.shared.calls
        let localAfterStop = try await creates().count
        if case .failed(let message) = stopped {
            check(message == TorBoxUsenetWait.stoppedMessage && cloudAfterStop == cloudBeforeStop + 1
                  && localAfterStop == localBeforeStop,
                  "Back stops the wait, keeps the TorBox job and tries nothing else")
        } else { check(false, "Back stops the wait, keeps the TorBox job and tries nothing else") }
        // Back before TorBox holds a job: nothing was started there, so the message never says TorBox carries on.
        await FixtureCloudResolver.shared.setExistingJob(false)
        let earlyStop = TorBoxUsenetWait(onUpdate: { _ in })
        earlyStop.token.stop()
        let noJobStream = FixtureStream(usenetURLs: ["https://fixture.invalid/stopped-before-job"],
                                        usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let stoppedEarly = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: noJobStream, wait: earlyStop)
        if case .failed(let message) = stoppedEarly {
            check(message == TorBoxUsenetWait.stoppedBeforeJobMessage && !message.contains("TorBox"),
                  "Back before TorBox holds a job never says TorBox carries on")
        } else { check(false, "Back before TorBox holds a job never says TorBox carries on") }
        await FixtureCloudResolver.shared.setExistingJob(true)
        // A wait that ends ready plays the same job and calls ready once.
        let readyUpdates = FixtureWaitUpdates()
        let readyWait = TorBoxUsenetWait(onUpdate: { readyUpdates.append($0) })
        let waitedReady = await CoordinatorFixture().resolveExplicitUsenetPlayback(for: stream, wait: readyWait)
        if case .ready(let ref) = waitedReady {
            check(ref.usenetRoute == .torBoxCloud && readyUpdates.snapshot() == [.ready, .ended],
                  "a wait that ends ready plays and calls ready once")
        } else { check(false, "a wait that ends ready plays and calls ready once") }
        await FixtureCloudResolver.shared.setExistingJob(false)
        // The viewer's own providers play it: TorBox is never asked, and the coordinator ends the wait so no row
        // keeps showing it.
        let nativeUpdates = FixtureWaitUpdates()
        let nativeWait = TorBoxUsenetWait(onUpdate: { nativeUpdates.append($0) })
        let nativePlayed = await CoordinatorFixture().resolveExplicitUsenetPlayback(
            for: stream, episode: .init(season: 0, episode: 4), wait: nativeWait)
        if case .ready(let ref) = nativePlayed {
            ref.nativeUsenetLease?.close()
            check(ref.usenetRoute != .torBoxCloud && nativeUpdates.snapshot() == [.ended],
                  "a wait the viewer's own providers answer ends without TorBox")
        } else { check(false, "a wait the viewer's own providers answer ends without TorBox") }

        let fallbackWarmGate = FixtureWarmGate()
        let fallbackCoordinator = CoordinatorFixture(warmGate: fallbackWarmGate)
        let fallbackAuthority = UsenetLocalResolver.captureNativeOwner()
        let fallbackCapture = CredentialScopeRegistry.shared.capture()
        let fallbackRevision: UInt64 = 0
        let cloudBeforeWarm = await FixtureCloudResolver.shared.calls
        let fallbackWarm = Task { try? await fallbackCoordinator.resolveUsenet(nzbUrl: "https://fixture.invalid/failure",
            fileMustInclude: nil, fileIdx: nil, episode: nil, expectedCapture: fallbackCapture,
            expectedRevision: fallbackRevision, inheritedNativeOwner: fallbackAuthority) }
        _ = await eventually { await fallbackWarmGate.entered }
        let fallbackProfile = ProfileStore.shared.activeID
        ProfileStore.shared.activeID = UUID(); CoreBridge.shared.generation = UUID()
        ProfileStore.shared.activeID = fallbackProfile; CoreBridge.shared.generation = UUID()
        await fallbackWarmGate.release()
        let staleFallback = await fallbackWarm.value
        let cloudAfterWarm = await FixtureCloudResolver.shared.calls
        check(staleFallback == nil && cloudBeforeWarm == cloudAfterWarm,
              "actual cloud worker keeps inherited owner through suspended warm A-B-A")

        let breakerGate = FixtureWarmGate()
        await ProviderCircuitBreaker.shared.gateAdmission(breakerGate)
        let breakerAuthority = UsenetLocalResolver.captureNativeOwner()
        let breakerCapture = CredentialScopeRegistry.shared.capture()
        let breakerRevision: UInt64 = 0
        let cloudBeforeBreaker = await FixtureCloudResolver.shared.calls
        let breakerWait = Task { try? await CoordinatorFixture().resolveUsenet(nzbUrl: "https://fixture.invalid/failure",
            fileMustInclude: nil, fileIdx: nil, episode: nil, expectedCapture: breakerCapture,
            expectedRevision: breakerRevision, inheritedNativeOwner: breakerAuthority) }
        _ = await eventually { await breakerGate.entered }
        CoreBridge.shared.generation = UUID()
        await breakerGate.release()
        let staleAdmission = await breakerWait.value
        let cloudAfterBreaker = await FixtureCloudResolver.shared.calls
        check(staleAdmission == nil && cloudBeforeBreaker == cloudAfterBreaker,
              "actual cloud worker refuses retired owner after breaker suspension")

        let outputGate = FixtureWarmGate()
        await FixtureCloudResolver.shared.gateOutput(outputGate)
        let outputAuthority = UsenetLocalResolver.captureNativeOwner()
        let outputCapture = CredentialScopeRegistry.shared.capture()
        let outputRevision: UInt64 = 0
        let outputWait = Task { try? await CoordinatorFixture().resolveUsenet(nzbUrl: "https://fixture.invalid/failure",
            fileMustInclude: nil, fileIdx: nil, episode: nil, expectedCapture: outputCapture,
            expectedRevision: outputRevision, inheritedNativeOwner: outputAuthority) }
        _ = await eventually { await outputGate.entered }
        CoreBridge.shared.generation = UUID()
        await outputGate.release()
        check(await outputWait.value == nil, "actual cloud worker rejects result after original owner retires")
        check(FixtureProbeLines.shared.snapshot.contains { $0.contains("owner check failed check=native_playback_context") },
              "the cloud leg logs which owner check cancelled it")

        await FixtureCloudResolver.shared.setError(nil)
        let cloudOnlyGate = FixtureWarmGate()
        await ProviderCircuitBreaker.shared.gateAdmission(cloudOnlyGate)
        let cloudOnlyCapture = CredentialScopeRegistry.shared.capture()
        let cloudOnlyCalls = await FixtureCloudResolver.shared.calls
        let cloudOnlyWait = Task { try? await CoordinatorFixture().resolveUsenet(
            nzbUrl: "https://fixture.invalid/cloud-only", fileMustInclude: nil, fileIdx: nil, episode: nil,
            expectedCapture: cloudOnlyCapture, expectedRevision: 0, inheritedNativeOwner: nil
        ) }
        _ = await eventually { await cloudOnlyGate.entered }
        CredentialScopeRegistry.shared.retire()
        await cloudOnlyGate.release()
        let cloudOnlyResult = await cloudOnlyWait.value
        let cloudOnlyCallsAfter = await FixtureCloudResolver.shared.calls
        check(cloudOnlyResult == nil && cloudOnlyCallsAfter == cloudOnlyCalls,
              "actual cloud-only coordinator admission keeps original capture across breaker await")

        let cloudOutputGate = FixtureWarmGate()
        await FixtureCloudResolver.shared.gateOutput(cloudOutputGate)
        let cloudOutputCapture = CredentialScopeRegistry.shared.capture()
        let cloudOutputWait = Task { try? await CoordinatorFixture().resolveUsenet(
            nzbUrl: "https://fixture.invalid/cloud-only-output", fileMustInclude: nil, fileIdx: nil, episode: nil,
            expectedCapture: cloudOutputCapture, expectedRevision: 0, inheritedNativeOwner: nil
        ) }
        _ = await eventually { await cloudOutputGate.entered }
        CredentialScopeRegistry.shared.retire()
        await cloudOutputGate.release()
        check(await cloudOutputWait.value == nil,
              "actual cloud-only coordinator rejects result after original capture retires")
        #endif

        let warmGate = FixtureWarmGate()
        let warmingCoordinator = CoordinatorFixture(warmGate: warmGate)
        let beforeWarm = try await creates().count
        let warming = Task { await warmingCoordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 0, episode: 4)) }
        _ = await eventually { await warmGate.entered }
        let originalProfile = ProfileStore.shared.activeID
        ProfileStore.shared.activeID = UUID(); CoreBridge.shared.generation = UUID()
        ProfileStore.shared.activeID = originalProfile; CoreBridge.shared.generation = UUID()
        await warmGate.release()
        let staleWarmResult = await warming.value
        let createsAfterStaleWarm = try await creates().count
        check(staleWarmResult == nil && createsAfterStaleWarm == beforeWarm,
              "actual public entry rejects suspended-warm profile A-B-A with zero creates")

        let prewarmGate = FixtureWarmGate()
        let validCoordinator = CoordinatorFixture(warmGate: prewarmGate)
        let stillOwned = Task { await validCoordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 0, episode: 4)) }
        _ = await eventually { await prewarmGate.entered }
        CoreBridge.shared.resolveJob = UUID()
        await prewarmGate.release()
        let validWarmResult = await stillOwned.value
        check(validWarmResult != nil, "actual public entry keeps same-owner warm after resolve-job change")
        validWarmResult?.nativeUsenetLease?.close()

        // The account boundary closes every operation this process still holds, a stream being played and a
        // create still waiting alike, and its wait ends only once the engine took each cancel.
        let streaming = try await create()
        let beforeHeld = try await creates().count
        let held = Task { try await create("pending") }
        _ = await eventually { (try? await creates().count) == beforeHeld + 1 }
        let heldID = try await creates().last!["operationId"] as? String ?? "held"
        UsenetNodeClient.OperationLease.retireAll()
        await UsenetNodeClient.OperationLease.settleCancels()
        let streamingCancelled = await cancelled(streaming.lease!.id)
        let heldCancelled = await cancelled(heldID)
        check(streamingCancelled && heldCancelled && streaming.lease!.isClosed,
              "the account boundary closes every operation and waits until the engine took each cancel")
        held.cancel()
        _ = try? await held.value
        #endif
        print("RESULT \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
