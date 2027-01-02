import Foundation

private enum CredentialScopeRegistry {
    struct Capture: Equatable, Sendable { let generation: Int }
    @MainActor static var shared: Authority { Manager.shared.credentialAuthority }
}

private struct VortXAuthenticationReceipt: Equatable {
    let accountID: String
    let credential: CredentialScopeRegistry.Capture
}

@MainActor private final class Authority {
    var generation = 1
    func capture() -> CredentialScopeRegistry.Capture { .init(generation: generation) }
    func isCurrent(_ capture: CredentialScopeRegistry.Capture) -> Bool { capture == self.capture() }
}

/// Records the reason lines production writes. Only the category and message are kept, which is
/// also everything the production lines carry: no account, profile, title or credential values.
@MainActor private enum DiagnosticsLog {
    static var lines: [String] = []
    static func log(_ category: String, _ message: String) { lines.append(category + " " + message) }
    static var manualLines: [String] { lines.filter { (line: String) -> Bool in line.hasPrefix("sync manual result=") } }
}

private enum NativeForegroundSyncPolicy {
    /* PRODUCTION_PUSH_QUEUE */
}

/// Stands in for the upload worker's clock only: each sleep waits until the test wakes it.
@MainActor private enum FixtureSleep {
    private static var waiting: [CheckedContinuation<Void, Never>] = []
    static var sleepers: Int { waiting.count }
    static func sleep(nanoseconds: UInt64) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) -> Void in
            waiting.append(continuation)
        }
        try Task.checkCancellation()
    }
    static func wakeAll() {
        let woken = waiting
        waiting = []
        for sleeper in woken { sleeper.resume() }
    }
}

private enum UploadFailure { case upgradeRequired }

/// The script extracts the production action/operation control. This fixture only
/// supplies deterministic native, credential, and network results for those boundaries.
@MainActor private final class Manager {
    struct Account { let id: String }
    static var shared = Manager()
    let credentialAuthority = Authority()
    var account: Account? = Account(id: "fixture-only-account")
    var accountSignInAgainRequired = false
    var isSignedIn = true
    var dataKey: Data? = Data([1])
    var isApplyingRemote = false
    var pendingSyncCapture: CredentialScopeRegistry.Capture?
    var pendingNativeMutationPush: CredentialScopeRegistry.Capture?
    private func backupUploadReconnectRequired(for capture: CredentialScopeRegistry.Capture) -> Bool { false }
    var pendingAddonOrderIntent: String?
    private var activeSyncUp: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    private var activeSyncDown: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    private var syncCompletionWaiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    var waits: Int { syncCompletionWaiters.values.reduce(0) { $0 + $1.count } }
    var reads = 0
    var writes = 0
    var queuedWrites = 0
    var nextPull = ConflictResolutionOutcome.completed
    var uploadAccepted = true
    var probeResults: [AccountDataProbe] = []
    var activeUpload: UUID? { activeSyncUp?.id }
    var activeReceive: UUID? { activeSyncDown?.id }
    var beforeUpload: (() -> Void)?
    var duringUpload: (() -> Void)?
    var nativePushQueue = NativeForegroundSyncPolicy.PushQueue()
    var nativeDurablePushPending = false
    var accountFileRestoreBusy = false
    var pendingApply = false
    var dirtySettings: [String: Double] = [:]
    var nativePreferenceIntentStatus = "idle"
    var pendingLocalRosterPush: CredentialScopeRegistry.Capture?
    var nativeLegacyWatchlistPending = Set<String>()
    var nativeUnsupportedSettings: [String] = []
    func nativeSettingCanAdvance(_ key: String) -> Bool {
        !key.hasPrefix("stremiox.autoAddedLibrary.") && key != "stremiox.profiles" && key != "stremiox.profiles.modified"
    }
    func nativePreferenceIntentsNeedReplay() -> Bool { nativePreferenceIntentStatus == "pending" }
    func hasPendingAccountDocApply(for capture: CredentialScopeRegistry.Capture) -> Bool { pendingApply }

    func isCurrent(_ capture: CredentialScopeRegistry.Capture) -> Bool { capture == credentialAuthority.capture() }
    func withRemoteApplySuppressed(_ body: () -> Void) { body() }
    func requestSyncSoon() { queuedWrites += 1 }
    func nativeMutationDidCommit(credentialCapture capture: CredentialScopeRegistry.Capture) {
        precondition(isCurrent(capture))
        requestSyncSoon()
    }
    func accountHasSyncData(credentialCapture capture: CredentialScopeRegistry.Capture) async -> AccountDataProbe {
        precondition(isCurrent(capture))
        return probeResults.removeFirst()
    }

    @discardableResult func syncDown(force: Bool, credentialCapture capture: CredentialScopeRegistry.Capture,
        reportOutcome: ((ConflictResolutionOutcome) -> Void)? = nil) async -> Bool {
        var outcome = ConflictResolutionOutcome.failed
        defer { reportOutcome?(outcome) }
        guard force, isCurrent(capture), !Task.isCancelled else { return false }
        /* PRODUCTION_RECEIVE_SLOT */
        reads += 1
        outcome = nextPull
        return outcome == .completed
    }

    func syncUp(credentialCapture capture: CredentialScopeRegistry.Capture, reportQueued: (() -> Void)? = nil) async -> Bool {
        guard isCurrent(capture), !Task.isCancelled else { return false }
        beforeUpload?()
        /* PRODUCTION_UPLOAD_QUEUE */
        duringUpload?()
        writes += 1
        return uploadAccepted
    }

    @discardableResult func occupyUpload() -> UUID {
        let id = UUID(); activeSyncUp = (id, credentialAuthority.capture()); return id
    }
    func occupyReceive() -> UUID {
        let id = UUID(); activeSyncDown = (id, credentialAuthority.capture()); return id
    }
    func acknowledge(_ operationID: UUID, covering coveredGeneration: UInt64, deferQueue: Bool = false) {
        /* PRODUCTION_ACCEPTED_UPLOAD */
        if deferQueue { return }
        nativePushQueue.acknowledge(coveredGeneration, accepted: true)
        if !nativePushQueue.hasPendingPush { nativeDurablePushPending = false }
    }
    func releaseUpload(_ id: UUID) { finishSyncUp(id) }
    func releaseReceive(_ id: UUID) { finishSyncDown(id) }
    func recoverSeed(_ id: UUID, capture: CredentialScopeRegistry.Capture) async {
        await recoverInitialBackupWinner(operationID: id, capture: capture)
    }

    /* PRODUCTION_METHODS */
}

private typealias VortXSyncManager = Manager

@MainActor private final class CoreBridge {
    static let shared = CoreBridge()
    var nativeWriteAwaitingSync = false
}

/// The production upload worker, manual Sync now, upload queue and slot bookkeeping, run against a
/// scripted transport. FixtureSleep replaces only the worker's clock.
@MainActor private final class WorkerHost {
    typealias ConflictResolutionOutcome = Manager.ConflictResolutionOutcome
    let credentialAuthority = Authority()
    var isSignedIn = true
    var dataKey: Data? = Data([1])
    var isApplyingRemote = false
    var pendingAddonOrderIntent: String?
    var realtimeActive = true
    var backupUploadFailure: UploadFailure?
    var nativePushQueue = NativeForegroundSyncPolicy.PushQueue()
    var nativeDurablePushPending = false
    var accountFileRestoreBusy = false
    var pendingApply = false
    var dirtySettings: [String: Double] = [:]
    var nativePreferenceIntentStatus = "idle"
    var pendingLocalRosterPush: CredentialScopeRegistry.Capture?
    var nativeLegacyWatchlistPending = Set<String>()
    var nativeUnsupportedSettings: [String] = []
    func nativeSettingCanAdvance(_ key: String) -> Bool {
        !key.hasPrefix("stremiox.autoAddedLibrary.") && key != "stremiox.profiles" && key != "stremiox.profiles.modified"
    }
    func nativePreferenceIntentsNeedReplay() -> Bool { nativePreferenceIntentStatus == "pending" }
    func hasPendingAccountDocApply(for capture: CredentialScopeRegistry.Capture) -> Bool { pendingApply }
    private var pendingNativeMutationPush: CredentialScopeRegistry.Capture?
    var pendingSync: Task<Void, Never>?
    private var pendingSyncCapture: CredentialScopeRegistry.Capture?
    private var pendingSyncID: UUID?
    private var pendingSyncAwaitsProgressWindow = false
    private var activeSyncUp: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    private var activeSyncDown: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    private var syncCompletionWaiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var transportWaiters: [CheckedContinuation<Void, Never>] = []
    var waits: Int { syncCompletionWaiters.values.reduce(0) { (total: Int, waiters: [UUID: CheckedContinuation<Void, Never>]) -> Int in total + waiters.count } }
    /// How many of the next uploads wait for the test to answer them, like a slow server.
    enum Stage: CaseIterable { case checkpoint, merge, response, accepted }
    var holdAt = Stage.response
    var sentGenerations: [UInt64] = []

    private func pause(_ stage: Stage) async {
        guard stage == holdAt else { return }
        if holdUploads > 0 {
            holdUploads -= 1
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) -> Void in
                transportWaiters.append(continuation)
            }
        }
    }

    var holdUploads = 0
    var heldUploads: Int { transportWaiters.count }
    /// How many of the next uploads the server refuses, after any hold.
    var refuseUploads = 0
    var uploadsStarted = 0
    var uploads = 0

    func isCurrent(_ capture: CredentialScopeRegistry.Capture) -> Bool { capture == credentialAuthority.capture() }
    private func backupUploadReconnectRequired(for capture: CredentialScopeRegistry.Capture) -> Bool { false }
    func answerHeldUpload() { transportWaiters.removeFirst().resume() }

    func syncUp(credentialCapture suppliedCapture: CredentialScopeRegistry.Capture? = nil,
                reportQueued: (() -> Void)? = nil) async -> Bool {
        let capture = suppliedCapture ?? credentialAuthority.capture()
        guard isSignedIn, isCurrent(capture), !Task.isCancelled else { return false }
        /* PRODUCTION_UPLOAD_QUEUE */
        let operationID = UUID()
        activeSyncUp = (operationID, capture)
        defer { finishSyncUp(operationID) }
        acceptedSyncUp = nil
        let coveredGeneration = nativePushQueue.generation
        uploadsStarted += 1
        let capturedKey = dataKey
        await pause(.checkpoint)
        let snapshotGeneration = nativePushQueue.generation
        await pause(.merge)
        sentGenerations.append(snapshotGeneration)
        await pause(.response)
        guard isCurrent(capture), dataKey == capturedKey, !Task.isCancelled else { return false }
        if refuseUploads > 0 {
            refuseUploads -= 1
            return false
        }
        uploads += 1
        /* PRODUCTION_ACCEPTED_UPLOAD */
        await pause(.accepted)
        return true
    }

    func leave() async {
        realtimeActive = false
        preserveUnreportedWrites()
        await flushBackgroundSync(capture: credentialAuthority.capture(), dataKey: dataKey)
    }

    func finishApplying() {
        isApplyingRemote = false
        drainNativeMutationPush()
    }
    /* PRODUCTION_WORKER_METHODS */
}

@MainActor private final class TVBackup {
    private var decisionOwner: VortXAuthenticationReceipt?
    private var retryDecision: BackupDecision?
    private var pollGeneration = UUID()
    private var poller: Task<Void, Never>?
    private var showConflict = false
    private(set) var status: Status = .decision
    private(set) var newCodes = 0

    init(owner: VortXAuthenticationReceipt) { self.decisionOwner = owner }

    func choose(_ decision: BackupDecision) async {
        resolve(decision)
        await poller?.value
    }

    func tryAgain() async {
        retry()
        await poller?.value
    }

    private func start() { newCodes += 1 }

    /* PRODUCTION_TV_METHODS */
}

@main @MainActor private enum AppleSyncRecoveryTests {
    static var checks = 0
    static func expect(_ condition: Bool, _ name: String) {
        precondition(condition, name)
        checks += 1
    }
    static func waitForJoin(_ manager: Manager) async {
        for _ in 0..<100 where manager.waits == 0 { await Task.yield() }
        expect(manager.waits == 1, "exact current operation has one registered waiter")
    }
    static func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1_000 where !condition() { await Task.yield() }
    }
    static func isManualLine(_ line: String, _ outcome: String) -> Bool {
        let prefix = "sync manual result=\(outcome) waited="
        guard line.hasPrefix(prefix), let seconds = Double(line.dropFirst(prefix.count)) else { return false }
        return seconds >= 0
    }

    /// Settings > Sync now after the roster probe found no conflict.
    static func manualSyncChecks() async {
        // The owner's case: the automatic launch upload still holds the slot when Sync now is tapped.
        DiagnosticsLog.lines = []
        let busyUpload = Manager()
        let launchUpload = busyUpload.occupyUpload()
        let tap = Task { () async -> Manager.ConflictResolutionOutcome in await busyUpload.pushThisDeviceForSyncNow() }
        await settle { @MainActor () -> Bool in busyUpload.waits == 1 || busyUpload.queuedWrites > 0 }
        expect(busyUpload.waits == 1 && busyUpload.writes == 0 && busyUpload.queuedWrites == 0
               && DiagnosticsLog.manualLines.isEmpty,
               "Sync now waits for this account's upload in flight instead of reporting a failure")
        expect(DiagnosticsLog.lines == ["sync upload result=deferred reason=upload_in_flight"],
               "Sync now names the upload it waits behind in one deferred reason line")
        busyUpload.releaseUpload(launchUpload)
        let afterUpload = await tap.value
        expect(afterUpload == .completed && busyUpload.writes == 1 && busyUpload.reads == 0,
               "Sync now uploads once after the in-flight upload finishes")
        expect(DiagnosticsLog.manualLines.count == 1 && isManualLine(DiagnosticsLog.manualLines[0], "completed"),
               "each Sync now writes exactly one manual result line")

        DiagnosticsLog.lines = []
        for scenario in ["clean", "already queued", "late", "after", "dirty", "intent", "order", "import",
                         "durable", "earlier id", "pending apply", "unsupported", "failed", "different before tap",
                         "delayed worker", "late worker edit", "owner changed", "unsupported key", "watchlist", "roster",
                         "retained", "edited retained", "retained and eligible", "retained and roster"] {
            let server = Manager()
            let retained = "stremiox.autoAddedLibrary.native.account.synthetic.profile"
            if scenario.contains("retained") {
                server.nativeUnsupportedSettings = [retained]
                server.dirtySettings[retained] = 1
                if scenario == "retained and eligible" { server.dirtySettings["stremiox.autoSkip"] = 2 }
                if scenario == "retained and roster" { server.dirtySettings["stremiox.profiles.modified"] = 2 }
            }
            let delayed = ["delayed worker", "late worker edit", "owner changed"].contains(scenario)
            if scenario == "already queued" || delayed {
                server.pendingSyncCapture = server.credentialAuthority.capture()
                server.nativePushQueue.request()
                server.nativeDurablePushPending = true
            }
            let operation = server.occupyUpload()
            let generation = server.nativePushQueue.generation
            if scenario == "different before tap" {
                server.pendingSyncCapture = server.credentialAuthority.capture()
                server.nativePushQueue.request()
            }
            let tap = Task { @MainActor in
                await server.pushThisDeviceForSyncNow(reserveAddonUploadTime: scenario == "import")
            }
            await waitForJoin(server)
            if scenario == "late" { server.nativePushQueue.request() }
            if scenario != "failed" {
                server.acknowledge(scenario == "earlier id" ? UUID() : operation, covering: generation, deferQueue: delayed)
            }
            server.releaseUpload(operation)
            // Interleave after completion but before the waiting task gets the main actor.
            switch scenario {
            case "edited retained": server.dirtySettings[retained] = 2
            case "owner changed": server.pendingSyncCapture = nil
            case "unsupported key": server.nativeUnsupportedSettings = ["legacy"]
            case "watchlist": server.nativeLegacyWatchlistPending = ["profile"]
            case "roster": server.pendingLocalRosterPush = server.credentialAuthority.capture()
            case "after", "late worker edit": server.nativePushQueue.request()
            case "dirty": server.dirtySettings["subtitles"] = 2
            case "intent": server.nativePreferenceIntentStatus = "pending"
            case "unsupported": server.nativePreferenceIntentStatus = "unavailable"
            case "order": server.pendingAddonOrderIntent = "second"
            case "durable": server.nativeDurablePushPending = true
            case "pending apply": server.pendingApply = true
            default: break
            }
            let result = await tap.value
            let reuse = ["clean", "already queued", "delayed worker", "retained", "retained and roster"].contains(scenario)
            if scenario == "retained" {
                expect(server.dirtySettings[retained] == 1 && server.nativeUnsupportedSettings == [retained],
                       "an unchanged local entry remains intact and is never acknowledged as sent")
            }
            if scenario == "delayed worker" {
                expect(!server.nativePushQueue.hasPendingPush && !server.nativeDurablePushPending,
                       "manual waiter acknowledges the same accepted generation before its worker runs")
                server.nativePushQueue.request()
                server.nativePushQueue.acknowledge(generation, accepted: true)
                expect(server.nativePushQueue.hasPendingPush, "a delayed acknowledgement leaves a newer edit queued")
            }
            expect(result == .completed && server.writes == (reuse ? 0 : 1),
                   "only the verified upload the tap waited for can cover Sync now: \(scenario)")
            if reuse {
                let later = await server.pushThisDeviceForSyncNow()
                expect(later == .completed && server.writes == 1, "a later manual tap still makes its own upload")
            }
        }

        DiagnosticsLog.lines = []
        let busyReceive = Manager()
        let routineReceive = busyReceive.occupyReceive()
        let receiveTap = Task { () async -> Manager.ConflictResolutionOutcome in await busyReceive.pushThisDeviceForSyncNow() }
        await waitForJoin(busyReceive)
        expect(busyReceive.writes == 0, "Sync now does not collide with this account's receive")
        expect(DiagnosticsLog.lines == ["sync upload result=deferred reason=receive_in_flight"],
               "Sync now names the receive it waits behind in one deferred reason line")
        busyReceive.releaseReceive(routineReceive)
        let afterReceive = await receiveTap.value
        expect(afterReceive == .completed && busyReceive.writes == 1 && busyReceive.reads == 0,
               "Sync now uploads once after the in-flight receive finishes")

        DiagnosticsLog.lines = []
        let stuck = Manager()
        let stuckUpload = stuck.occupyUpload()
        let limited = await stuck.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        expect(limited == .pending && stuck.queuedWrites == 1 && stuck.writes == 0,
               "the wait limit leaves the request queued once and reports pending, never failed")
        expect(stuck.activeUpload == stuckUpload && stuck.waits == 0,
               "the wait limit removes only the waiter and never cancels the running upload")
        expect(DiagnosticsLog.manualLines.count == 1 && isManualLine(DiagnosticsLog.manualLines[0], "pending"),
               "a pending Sync now writes one manual result line")

        DiagnosticsLog.lines = []
        let lostRace = Manager()
        lostRace.beforeUpload = { () -> Void in lostRace.beforeUpload = nil; lostRace.occupyUpload() }
        let racing = Task { () async -> Manager.ConflictResolutionOutcome in await lostRace.pushThisDeviceForSyncNow() }
        await waitForJoin(lostRace)
        expect(lostRace.queuedWrites == 1 && lostRace.writes == 0, "losing the slot race queues once and keeps waiting")
        expect(DiagnosticsLog.lines == ["sync upload result=deferred reason=upload_in_flight"],
               "a lost slot race names its deferral once, not again for the wait that follows")
        lostRace.releaseUpload(lostRace.activeUpload!)
        let wonLater = await racing.value
        expect(wonLater == .completed && lostRace.writes == 1 && lostRace.queuedWrites == 1,
               "after a lost race Sync now completes its own upload")

        let lostAndStuck = Manager()
        lostAndStuck.beforeUpload = { () -> Void in lostAndStuck.beforeUpload = nil; lostAndStuck.occupyUpload() }
        let racedOut = await lostAndStuck.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        expect(racedOut == .pending && lostAndStuck.queuedWrites == 1 && lostAndStuck.writes == 0,
               "a lost race that outlasts the limit is pending and queued exactly once")

        let replaced = Manager()
        let oldUpload = replaced.occupyUpload()
        let oldTap = Task { () async -> Manager.ConflictResolutionOutcome in await replaced.pushThisDeviceForSyncNow() }
        await waitForJoin(replaced)
        replaced.credentialAuthority.generation += 1
        replaced.releaseUpload(oldUpload)
        let staleOutcome = await oldTap.value
        expect(staleOutcome == .failed && replaced.writes == 0 && replaced.queuedWrites == 0,
               "a credential change during the wait never uploads under the new credential")

        let rekeyed = Manager()
        let rekeyedUpload = rekeyed.occupyUpload()
        let rekeyedTap = Task { () async -> Manager.ConflictResolutionOutcome in await rekeyed.pushThisDeviceForSyncNow() }
        await waitForJoin(rekeyed)
        rekeyed.dataKey = Data([2])
        rekeyed.releaseUpload(rekeyedUpload)
        let rekeyedOutcome = await rekeyedTap.value
        expect(rekeyedOutcome == .failed && rekeyed.writes == 0, "a data key change during the wait never uploads")

        let leaving = Manager()
        let leftRunning = leaving.occupyUpload()
        let leavingTap = Task { () async -> Manager.ConflictResolutionOutcome in await leaving.pushThisDeviceForSyncNow() }
        await waitForJoin(leaving)
        leavingTap.cancel()
        let leftOutcome = await leavingTap.value
        expect(leftOutcome == .failed && leaving.waits == 0 && leaving.activeUpload == leftRunning && leaving.writes == 0,
               "cancelling the wait removes only its waiter and leaves the running upload alone")

        let failing = Manager()
        failing.uploadAccepted = false
        let refused = await failing.pushThisDeviceForSyncNow()
        expect(refused == .failed && failing.writes == 1 && failing.queuedWrites == 0,
               "an upload that is not accepted stays a failure")

        let acknowledged = Manager()
        acknowledged.nativePushQueue.request()
        acknowledged.nativeDurablePushPending = true
        let clean = await acknowledged.pushThisDeviceForSyncNow()
        expect(clean == .completed && !acknowledged.nativePushQueue.hasPendingPush && !acknowledged.nativeDurablePushPending,
               "an accepted Sync now acknowledges the generation it captured")

        let editedDuring = Manager()
        editedDuring.nativePushQueue.request()
        editedDuring.nativeDurablePushPending = true
        editedDuring.duringUpload = { () -> Void in editedDuring.nativePushQueue.request() }
        let partial = await editedDuring.pushThisDeviceForSyncNow()
        expect(partial == .completed && editedDuring.nativePushQueue.hasPendingPush && editedDuring.nativeDurablePushPending,
               "an edit made during the Sync now upload stays queued")
    }

    /// The in-flight refusal names its reason. Automatic callers still get false and a queued upload.
    static func diagnosticsChecks() async {
        DiagnosticsLog.lines = []
        let automaticUpload = Manager()
        automaticUpload.occupyUpload()
        let automaticRefused = await automaticUpload.syncUp(credentialCapture: automaticUpload.credentialAuthority.capture())
        expect(!automaticRefused && automaticUpload.queuedWrites == 1 && automaticUpload.writes == 0,
               "an automatic upload refused for an upload in flight still queues itself")
        expect(DiagnosticsLog.lines == ["sync upload result=deferred reason=upload_in_flight"],
               "the in-flight refusal writes one reason line for an upload")
        DiagnosticsLog.lines = []
        let automaticReceive = Manager()
        _ = automaticReceive.occupyReceive()
        _ = await automaticReceive.syncUp(credentialCapture: automaticReceive.credentialAuthority.capture())
        expect(DiagnosticsLog.lines == ["sync upload result=deferred reason=receive_in_flight"],
               "the in-flight refusal writes one reason line for a receive")
    }

    /// Both Connect and Refresh write an add-on revision, including an unchanged collection.
    /// A history read must never start on the upload of an earlier revision.
    static func ownerAddonChecks() async {
        let host = WorkerHost()
        let capture = host.credentialAuthority.capture()
        for attempt in 1...2 {
            host.nativeMutationDidCommit(credentialCapture: capture)
            let worker = host.pendingSync!
            await settle { FixtureSleep.sleepers == 1 }
            host.holdUploads = 1
            let importStep = Task { await host.confirmOwnerAddonUpload(credentialCapture: capture) }
            await settle { host.heldUploads == 1 }
            expect(host.heldUploads == 1 && host.uploads == attempt - 1 && host.nativeDurablePushPending,
                   "connect and refresh must wait for the new acknowledged revision")
            host.answerHeldUpload()
            let result = await importStep.value
            expect(result == .completed && host.uploads == attempt && !host.nativeDurablePushPending,
                   "history can proceed only after this upload is accepted")
            FixtureSleep.wakeAll()
            await worker.value
            expect(host.uploadsStarted == attempt, "the delayed background worker must not start a second merge")
        }
        // An earlier backup can finish within its limit yet leave almost no time for
        // the add-on revision. Only the second acknowledgement may authorise history.
        let overlap = WorkerHost()
        let viewer = overlap.credentialAuthority.capture()
        overlap.holdUploads = 2
        let preceding = Task { await overlap.syncUp(credentialCapture: viewer) }
        await settle { overlap.heldUploads == 1 }
        let following = Task {
            await overlap.confirmOwnerAddonUpload(credentialCapture: viewer, waitLimit: .milliseconds(900))
        }
        await settle { overlap.waits == 1 }
        expect(overlap.waits == 1, "the import waits for the existing backup")
        try? await Task.sleep(for: .milliseconds(550))
        overlap.answerHeldUpload()
        _ = await preceding.value
        await settle { overlap.heldUploads == 1 }
        expect(overlap.heldUploads == 1 && overlap.uploads == 1, "the previous backup cannot confirm the import")
        try? await Task.sleep(for: .milliseconds(550))
        overlap.answerHeldUpload()
        let confirmed = await following.value
        expect(confirmed == .completed && overlap.uploads == 2 && overlap.uploadsStarted == 2 &&
               !overlap.nativeDurablePushPending, "a busy account still gets time to back up the new add-ons")

        let leaving = WorkerHost()
        let login = leaving.credentialAuthority.capture()
        leaving.holdUploads = 1
        let inFlight = Task { await leaving.syncUp(credentialCapture: login) }
        await settle { leaving.heldUploads == 1 }
        let cancelled = Task { await leaving.confirmOwnerAddonUpload(credentialCapture: login) }
        await settle { leaving.waits == 1 }
        cancelled.cancel()
        let stopped = await cancelled.value
        expect(stopped == .failed && leaving.waits == 0 && leaving.heldUploads == 1 &&
               leaving.uploadsStarted == 1, "leaving while another backup runs retires only the import")
        leaving.answerHeldUpload()
        _ = await inFlight.value

        let refused = WorkerHost()
        refused.refuseUploads = 1
        let failed = await refused.confirmOwnerAddonUpload(credentialCapture: refused.credentialAuthority.capture())
        expect(failed == .failed && refused.uploads == 0, "a refused backup never authorises a history read")

        let stale = WorkerHost()
        let retired = stale.credentialAuthority.capture()
        stale.credentialAuthority.generation += 2
        let staleResult = await stale.confirmOwnerAddonUpload(credentialCapture: retired)
        expect(staleResult == .failed && stale.uploadsStarted == 0, "a stale import cannot upload a replacement account")
        let changed = WorkerHost()
        let original = changed.credentialAuthority.capture()
        changed.holdUploads = 1
        let replaced = Task { await changed.confirmOwnerAddonUpload(credentialCapture: original) }
        await settle { changed.heldUploads == 1 }
        changed.credentialAuthority.generation += 2
        changed.answerHeldUpload()
        let superseded = await replaced.value
        expect(superseded == .failed, "a credential change during the upload holds history")

        let busy = WorkerHost()
        let originalOwner = busy.credentialAuthority.capture()
        busy.holdUploads = 1
        let raced = Task { await busy.confirmOwnerAddonUpload(credentialCapture: originalOwner) }
        await settle { busy.heldUploads == 1 }
        busy.nativeMutationDidCommit(credentialCapture: originalOwner)
        let later = busy.pendingSync!
        await settle { FixtureSleep.sleepers == 1 }
        busy.answerHeldUpload()
        let pending = await raced.value
        expect(pending == .pending && busy.nativeDurablePushPending,
               "an accepted earlier generation cannot authorise a read through a newer edit")
        FixtureSleep.wakeAll()
        await later.value
        expect(busy.uploads == 2 && !busy.nativeDurablePushPending, "the later edit still syncs")

        let slow = WorkerHost()
        slow.holdUploads = 1
        let deadline = await slow.confirmOwnerAddonUpload(credentialCapture: slow.credentialAuthority.capture(),
                                                          waitLimit: .milliseconds(40))
        expect(deadline == .pending && slow.heldUploads == 1 && slow.nativeDurablePushPending,
               "the backup deadline stops the import, leaving a slow upload intact")
        let delayed = slow.pendingSync!
        slow.answerHeldUpload()
        await settle { FixtureSleep.sleepers == 1 && !slow.nativeDurablePushPending }
        FixtureSleep.wakeAll()
        await delayed.value
        expect(slow.uploads == 1, "a late upload is acknowledged only once")
    }

    /// The upload worker after a manual Sync now, and a replay of the owner's Mac log.
    static func leaveChecks() async {
        for stage in WorkerHost.Stage.allCases {
            for edit in 0...2 {
                let m = WorkerHost()
                let viewer = m.credentialAuthority.capture()
                m.holdAt = stage
                m.holdUploads = 1
                m.nativeMutationDidCommit(credentialCapture: viewer)
                let worker = m.pendingSync!
                await settle { FixtureSleep.sleepers == 1 }
                if edit == 1 { m.nativeMutationDidCommit(credentialCapture: viewer) }
                FixtureSleep.wakeAll()
                await settle { m.heldUploads == 1 }
                let initial = m.nativePushQueue.generation
                let leaving = Task { await m.leave() }
                await settle { m.waits == 1 }
                let second = Task { await m.leave() }
                await settle { m.waits == 2 }
                expect(m.waits == 2 && m.nativePushQueue.generation == initial && m.nativeDurablePushPending,
                       "two leases keep the pending save without inventing edits during \(stage)")
                if edit == 2 {
                    m.nativeMutationDidCommit(credentialCapture: viewer, progressOnly: true)
                    m.holdUploads = 1
                }
                m.answerHeldUpload()
                if edit == 2 {
                    await settle { m.heldUploads == 1 && m.waits == 1 }
                    expect(m.heldUploads == 1 && m.waits == 1 && m.nativeDurablePushPending,
                           "both leases stay through the new position upload during \(stage)")
                    m.answerHeldUpload()
                }
                await leaving.value
                await second.value
                await worker.value
                expect(m.uploadsStarted == (edit == 2 ? 2 : 1) && m.uploads == m.uploadsStarted
                    && m.sentGenerations.last == m.nativePushQueue.generation
                    && !m.nativeDurablePushPending && !m.nativePushQueue.hasPendingPush,
                       "only accepted current work satisfies the leases during \(stage), edit=\(edit)")
            }
        }

        let missed = WorkerHost()
        missed.holdUploads = 1
        missed.holdAt = .accepted
        missed.nativeMutationDidCommit(credentialCapture: missed.credentialAuthority.capture())
        let active = missed.pendingSync!
        await settle { FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await settle { missed.heldUploads == 1 }
        let exit = Task { await missed.leave() }
        await settle { missed.waits == 1 }
        missed.dirtySettings["language"] = 2
        missed.refuseUploads = 1
        missed.answerHeldUpload()
        await exit.value
        await active.value
        expect(missed.uploadsStarted == 2 && missed.nativePushQueue.hasPendingPush && missed.nativeDurablePushPending,
               "if the first receipt misses an outstanding setting, a failed second attempt stays queued")
        await missed.leave()
        expect(missed.uploadsStarted == 3 && !missed.nativeDurablePushPending, "the next exit can retry that edit")
        if let pending = missed.pendingSync {
            await settle { FixtureSleep.sleepers > 0 || missed.pendingSync == nil }
            FixtureSleep.wakeAll()
            await pending.value
        }

        let cold = WorkerHost()
        await cold.leave()
        expect(cold.uploadsStarted == 1 && cold.uploads == 1, "without an active upload the final export still runs")

        for change in ["success", "refusal", "interrupted", "viewer", "key", "return", "setting", "intent", "unreported"] {
            let m = WorkerHost()
            m.holdUploads = 1
            if change == "refusal" { m.refuseUploads = 1 }
            let direct = Task { await m.syncUp() }
            await settle { m.heldUploads == 1 }
            CoreBridge.shared.nativeWriteAwaitingSync = change == "unreported"
            let leaving = Task { await m.leave() }
            await settle { m.waits == 1 }
            CoreBridge.shared.nativeWriteAwaitingSync = false
            expect(m.waits == 1 && m.nativeDurablePushPending, "a direct upload also has a durable retry")
            switch change {
            case "interrupted": leaving.cancel()
            case "viewer": m.credentialAuthority.generation += 1
            case "key": m.dataKey = Data([9])
            case "return": m.realtimeActive = true
            case "setting": m.dirtySettings["language"] = 2
            case "intent": m.pendingAddonOrderIntent = "pending"
            default: break
            }
            if change == "interrupted" {
                await leaving.value
                expect(m.waits == 0 && m.nativeDurablePushPending, "expiration ends only this wait")
            }
            m.answerHeldUpload()
            _ = await direct.value
            await leaving.value
            let stopped = ["interrupted", "viewer", "key"].contains(change)
            let retry = ["refusal", "setting", "intent", "unreported"].contains(change)
            expect(m.uploadsStarted == (retry ? 2 : 1) && m.nativeDurablePushPending == stopped,
                   "a stale or interrupted lease cannot acknowledge the retry for \(change)")
            let worker = m.pendingSync
            if stopped { worker?.cancel() }
            await settle { FixtureSleep.sleepers > 0 || m.pendingSync == nil }
            FixtureSleep.wakeAll()
            await worker?.value
            expect(m.uploadsStarted == (retry ? 2 : 1), "no deferred duplicate after \(change)")
        }
    }

    static func workerChecks() async {
        // A local tick can land in the short interval that suppresses remote write echoes.
        // It still belongs to the playing episode and must not trigger a full sync mid-play.
        let changed = WorkerHost()
        changed.isApplyingRemote = true
        let oldCapture = changed.credentialAuthority.capture()
        changed.nativeMutationDidCommit(credentialCapture: oldCapture)
        changed.credentialAuthority.generation += 1
        let currentCapture = changed.credentialAuthority.capture()
        changed.nativePushQueue.holdForPlayback(owner: UUID())
        changed.nativeMutationDidCommit(credentialCapture: currentCapture, progressOnly: true)
        changed.nativeMutationDidCommit(credentialCapture: oldCapture)
        let latest = changed.nativePushQueue.generation
        changed.finishApplying()
        expect(!changed.nativePushQueue.hasUrgentPush && changed.nativePushQueue.generation == latest,
               "do not inherit a different account's urgency or count the tick again")
        await changed.pendingSync?.value
        expect(changed.uploadsStarted == 0 && changed.nativePushQueue.hasPendingPush,
               "only new viewer progress remains in the queue")
        let playing = WorkerHost()
        let viewer = playing.credentialAuthority.capture()
        playing.nativePushQueue.holdForPlayback(owner: UUID())
        playing.isApplyingRemote = true
        playing.nativeMutationDidCommit(credentialCapture: viewer, progressOnly: true)
        expect(playing.nativeDurablePushPending && playing.pendingSync == nil, "retain progress across a merge")
        playing.finishApplying()
        expect(!playing.nativePushQueue.hasUrgentPush, "a merge must not make a progress update urgent")
        await playing.pendingSync?.value
        expect(playing.uploadsStarted == 0 && playing.nativePushQueue.hasPendingPush, "playback still holds progress")
        let previous = playing.nativePushQueue.generation
        playing.nativeMutationDidCommit(credentialCapture: viewer, progressOnly: true)
        expect(playing.nativePushQueue.generation == previous + 1, "a commit registers one generation")
        await playing.pendingSync?.value
        playing.isApplyingRemote = true
        playing.nativeMutationDidCommit(credentialCapture: viewer)
        let urgent = playing.nativePushQueue.generation
        playing.finishApplying()
        expect(playing.nativePushQueue.hasUrgentPush && playing.nativePushQueue.generation == urgent,
               "wake a real edit once and keep its priority")
        let edit = playing.pendingSync!
        await settle { FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await edit.value
        expect(playing.uploads == 1 && !playing.nativeDurablePushPending, "a real edit uploads once")

        let covered = WorkerHost()
        covered.isApplyingRemote = true
        covered.nativeMutationDidCommit(credentialCapture: covered.credentialAuthority.capture(), progressOnly: true)
        covered.nativePushQueue.acknowledge(covered.nativePushQueue.generation, accepted: true)
        covered.nativeDurablePushPending = false
        covered.finishApplying()
        expect(covered.pendingSync == nil && !covered.nativePushQueue.hasPendingPush,
               "applying a pull must not repeat a covered position")

        let acknowledged = WorkerHost()
        acknowledged.nativeMutationDidCommit(credentialCapture: acknowledged.credentialAuthority.capture())
        let sleepingWorker = acknowledged.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        let manualFirst = await acknowledged.pushThisDeviceForSyncNow()
        expect(manualFirst == .completed && acknowledged.uploads == 1 && !acknowledged.nativePushQueue.hasPendingPush,
               "the manual upload acknowledges the queued generation")
        FixtureSleep.wakeAll()
        await sleepingWorker.value
        expect(acknowledged.uploads == 1 && !acknowledged.nativeDurablePushPending,
               "a worker that wakes after Sync now uploaded everything does not upload again")

        // Another upload acknowledged the queue while this worker slept, leaving only the durable flag set.
        let flagOnly = WorkerHost()
        flagOnly.nativeMutationDidCommit(credentialCapture: flagOnly.credentialAuthority.capture())
        let flagWorker = flagOnly.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        flagOnly.nativePushQueue.acknowledge(flagOnly.nativePushQueue.generation, accepted: true)
        expect(!flagOnly.nativePushQueue.hasPendingPush && flagOnly.nativeDurablePushPending,
               "only the durable flag is left set while the worker sleeps")
        FixtureSleep.wakeAll()
        await flagWorker.value
        expect(flagOnly.uploadsStarted == 0 && !flagOnly.nativeDurablePushPending,
               "a worker that wakes to nothing queued clears the durable flag without uploading")

        let colliding = WorkerHost()
        colliding.nativeMutationDidCommit(credentialCapture: colliding.credentialAuthority.capture())
        let waitingWorker = colliding.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        colliding.holdUploads = 1
        let manualSecond = Task { () async -> Manager.ConflictResolutionOutcome in await colliding.pushThisDeviceForSyncNow() }
        await settle { @MainActor () -> Bool in colliding.heldUploads == 1 }
        let generationDuringManual = colliding.nativePushQueue.generation
        FixtureSleep.wakeAll()
        await settle { @MainActor () -> Bool in colliding.waits == 1 }
        expect(colliding.waits == 1 && colliding.nativePushQueue.generation == generationDuringManual && colliding.uploadsStarted == 1,
               "a worker that finds this account's upload in flight waits for it instead of queueing again")
        colliding.answerHeldUpload()
        let secondOutcome = await manualSecond.value
        await waitingWorker.value
        expect(secondOutcome == .completed && colliding.uploads == 1 && !colliding.nativePushQueue.hasPendingPush,
               "the waiting worker finds nothing left to upload")

        // Replay of the owner's Mac log, with the server's 36.6 s answer and the tap 18 s into it
        // compressed into held uploads. The launch upload's own merge re-arms the queue mid flight.
        DiagnosticsLog.lines = []
        let incident = WorkerHost()
        let launch = incident.credentialAuthority.capture()
        incident.holdUploads = 2
        incident.nativeMutationDidCommit(credentialCapture: launch)
        let launchWorker = incident.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await settle { @MainActor () -> Bool in incident.heldUploads == 1 }
        incident.nativeMutationDidCommit(credentialCapture: launch)
        let syncNow = Task { () async -> Manager.ConflictResolutionOutcome in await incident.pushThisDeviceForSyncNow() }
        await settle { @MainActor () -> Bool in incident.waits == 1 }
        expect(incident.waits == 1 && incident.uploadsStarted == 1
               && DiagnosticsLog.lines == ["sync upload result=deferred reason=upload_in_flight"],
               "replay: Sync now during the slow launch upload keeps waiting with no failure and names the wait")
        incident.answerHeldUpload()
        await settle { @MainActor () -> Bool in incident.heldUploads == 1 && FixtureSleep.sleepers == 1 }
        expect(incident.uploads == 1 && incident.heldUploads == 1 && FixtureSleep.sleepers == 1,
               "replay: the launch upload is accepted, then Sync now uploads while the worker sleeps")
        FixtureSleep.wakeAll()
        await settle { @MainActor () -> Bool in incident.waits == 1 }
        incident.answerHeldUpload()
        let replayOutcome = await syncNow.value
        await launchWorker.value
        expect(replayOutcome == .completed && incident.uploads == 2 && incident.uploadsStarted == 2,
               "replay: the launch upload plus one Sync now upload, and no third upload")
        expect(!incident.nativePushQueue.hasPendingPush && !incident.nativeDurablePushPending,
               "replay: the generation is acknowledged once both uploads land")
        expect(DiagnosticsLog.manualLines.count == 1 && isManualLine(DiagnosticsLog.manualLines[0], "completed")
               && DiagnosticsLog.lines.filter({ (line: String) -> Bool in line.contains("result=deferred") })
                   == ["sync upload result=deferred reason=upload_in_flight"],
               "replay: one manual result line and one deferred line for its one wait")
    }

    /// Sync now's own upload meets a slow server: the Settings screen holds Back for the whole action.
    static func slowOwnUploadChecks() async {
        DiagnosticsLog.lines = []
        let slow = WorkerHost()
        slow.holdUploads = 1
        let tap = Task { () async -> Manager.ConflictResolutionOutcome in
            await slow.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        }
        await settle { @MainActor () -> Bool in slow.heldUploads == 1 }
        // Well past the limit; a Sync now still waiting on its own PUT has written no result line yet.
        try? await Task.sleep(for: .milliseconds(300))
        expect(DiagnosticsLog.manualLines.count == 1 && isManualLine(DiagnosticsLog.manualLines[0], "pending"),
               "Sync now stops waiting for its own slow upload at the limit and reports pending")
        let outcome = await tap.value
        expect(outcome == .pending && slow.heldUploads == 1 && slow.uploads == 0 && slow.uploadsStarted == 1,
               "the limit removes only the wait: the slow upload is still sending")
        expect(slow.nativePushQueue.hasPendingPush && slow.nativeDurablePushPending && slow.pendingSync != nil,
               "the request stays queued, durably, so its worker sends it after the slow upload")
        slow.answerHeldUpload()
        await settle { @MainActor () -> Bool in slow.uploads == 1 }
        expect(slow.uploads == 1 && slow.waits == 0, "the slow upload was never cancelled and lands")
        expect(!slow.nativePushQueue.hasPendingPush && !slow.nativeDurablePushPending,
               "the landed upload covers the request queued at the limit, which held no edit of its own")
        let worker = slow.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await worker.value
        expect(slow.uploads == 1 && slow.uploadsStarted == 1 && !slow.nativePushQueue.hasPendingPush
               && !slow.nativeDurablePushPending,
               "the queued worker wakes to nothing left and does not send the same data again")

        // An edit made after the limit is not in the slow upload: the worker still sends it.
        let edited = WorkerHost()
        edited.holdUploads = 1
        let editedTap = Task { () async -> Manager.ConflictResolutionOutcome in
            await edited.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        }
        await settle { @MainActor () -> Bool in edited.heldUploads == 1 }
        let editedOutcome = await editedTap.value
        edited.nativeMutationDidCommit(credentialCapture: edited.credentialAuthority.capture())
        edited.answerHeldUpload()
        await settle { @MainActor () -> Bool in edited.uploads == 1 }
        expect(editedOutcome == .pending && edited.nativePushQueue.hasPendingPush && edited.nativeDurablePushPending,
               "a slow upload that lands keeps an edit made after the limit pending")
        let editedWorker = edited.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await editedWorker.value
        expect(edited.uploads == 2 && !edited.nativePushQueue.hasPendingPush && !edited.nativeDurablePushPending,
               "the worker sends that edit once and nothing is left pending")

        // A slow upload the server refuses leaves the request queued: the worker sends it again.
        let refused = WorkerHost()
        refused.holdUploads = 1
        refused.refuseUploads = 1
        let refusedOutcome = await refused.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        refused.answerHeldUpload()
        await settle { @MainActor () -> Bool in refused.heldUploads == 0 && refused.waits == 0 }
        expect(refusedOutcome == .pending && refused.uploads == 0 && refused.nativePushQueue.hasPendingPush
               && refused.nativeDurablePushPending,
               "a refused slow upload leaves its request queued, durably")
        let refusedWorker = refused.pendingSync!
        await settle { @MainActor () -> Bool in FixtureSleep.sleepers == 1 }
        FixtureSleep.wakeAll()
        await refusedWorker.value
        expect(refused.uploads == 1 && refused.uploadsStarted == 2 && !refused.nativePushQueue.hasPendingPush
               && !refused.nativeDurablePushPending,
               "the worker sends the refused request once more and it lands")

        // A fast own upload is unchanged: completed, acknowledged, no second upload.
        let quick = WorkerHost()
        quick.nativePushQueue.request()
        quick.nativeDurablePushPending = true
        let quickOutcome = await quick.pushThisDeviceForSyncNow(waitLimit: .milliseconds(20))
        expect(quickOutcome == .completed && quick.uploads == 1 && !quick.nativePushQueue.hasPendingPush
               && !quick.nativeDurablePushPending && quick.pendingSync == nil,
               "an own upload that answers in time completes and acknowledges what it captured")

        // Leaving Settings while the own upload is slow: the wait ends, the upload does not.
        let leaving = WorkerHost()
        leaving.holdUploads = 1
        let leavingTap = Task { () async -> Manager.ConflictResolutionOutcome in await leaving.pushThisDeviceForSyncNow() }
        await settle { @MainActor () -> Bool in leaving.heldUploads == 1 }
        leavingTap.cancel()
        let leftOutcome = await leavingTap.value
        expect(leftOutcome == .failed && leaving.heldUploads == 1 && leaving.uploads == 0,
               "cancelling Sync now stops its wait and leaves its own upload sending")
        leaving.answerHeldUpload()
        await settle { @MainActor () -> Bool in leaving.uploads == 1 }
        expect(leaving.uploads == 1, "the upload Sync now left behind still lands")
    }
    static func main() async {
        let existingReceive = Manager()
        let receiveID = existingReceive.occupyReceive()
        let merge = Task { await existingReceive.mergeBoth() }
        await waitForJoin(existingReceive)
        expect(existingReceive.reads == 0 && existingReceive.writes == 0, "does not overlap the active restore")
        existingReceive.releaseReceive(receiveID)
        let merged = await merge.value
        expect(merged == .completed && existingReceive.reads == 1 && existingReceive.writes == 1,
               "a settled owner gets one explicit merge retry and upload")

        let currentUpload = Manager()
        let uploadID = currentUpload.occupyUpload()
        let adoption = Task { await currentUpload.useAccountData() }
        await waitForJoin(currentUpload)
        currentUpload.releaseUpload(uploadID)
        let applied = await adoption.value
        expect(applied == .completed && currentUpload.reads == 1 && currentUpload.writes == 0,
               "use account waits for the exact upload without writing a backup itself")

        let superseded = Manager()
        let oldID = superseded.occupyReceive()
        let old = Task { await superseded.mergeBoth() }
        await waitForJoin(superseded)
        superseded.credentialAuthority.generation += 1
        let replacement = superseded.occupyReceive()
        superseded.releaseReceive(oldID)
        let rejected = await old.value
        expect(rejected == .failed && superseded.reads == 0 && superseded.writes == 0 && superseded.activeReceive == replacement,
               "stale same-account operation cannot release or act on a replacement")

        let cancelled = Manager()
        let held = cancelled.occupyUpload()
        let dismissed = Task { await cancelled.useAccountData() }
        await waitForJoin(cancelled)
        dismissed.cancel()
        let discarded = await dismissed.value
        expect(discarded == .failed && cancelled.waits == 0 && cancelled.activeUpload == held,
               "dismissal removes only the waiter")

        let queued = Manager()
        queued.beforeUpload = { queued.occupyUpload() }
        let pending = await queued.mergeBoth()
        expect(pending == .pending && queued.reads == 1 && queued.queuedWrites == 1 && queued.writes == 0,
               "a completed pull plus queued upload stays pending")

        let failed = Manager()
        failed.nextPull = .failed
        let unmerged = await failed.mergeBoth()
        expect(unmerged == .failed && failed.writes == 0 && failed.queuedWrites == 0,
               "failed restore never triggers the merge upload")

        let seed = Manager()
        let capture = seed.credentialAuthority.capture()
        let rejectedSeed = seed.occupyUpload()
        await seed.recoverSeed(rejectedSeed, capture: capture)
        expect(seed.activeUpload == nil && seed.reads == 1 && seed.writes == 0,
               "create-only rejection releases its own slot before reading the winner")
        let currentSeed = seed.occupyUpload()
        await seed.recoverSeed(rejectedSeed, capture: capture)
        expect(seed.activeUpload == currentSeed && seed.reads == 1,
               "old rejection cannot release a different upload")

        let lostACK = Manager()
        lostACK.uploadAccepted = false
        lostACK.probeResults = [.empty, .hasData]
        let found = await lostACK.reconcileAfterSignIn()
        expect(found == .hasAccountData && lostACK.writes == 1,
               "fresh authenticated winner after a lost seed ACK presents a reviewable choice")
        let unavailable = Manager()
        unavailable.uploadAccepted = false
        unavailable.probeResults = [.empty, .unreachable]
        let unreachable = await unavailable.reconcileAfterSignIn()
        expect(unreachable == .unreachable && unavailable.writes == 1,
               "readback failure never repeats the create attempt")

        let television = Manager()
        Manager.shared = television
        let tvReceipt = VortXAuthenticationReceipt(accountID: "fixture-only-account",
                                                   credential: television.credentialAuthority.capture())
        let tvMerge = TVBackup(owner: tvReceipt)
        television.beforeUpload = { television.occupyUpload() }
        await tvMerge.choose(.merge)
        expect(tvMerge.status == .pending && television.writes == 0 && television.queuedWrites == 1,
               "TV does not announce a queued merge as backed up")
        television.beforeUpload = nil
        television.releaseUpload(television.activeUpload!)
        await tvMerge.tryAgain()
        expect(tvMerge.status == .backedUp && tvMerge.newCodes == 0 && television.writes == 1,
               "TV retries the original authenticated merge without requesting another code")

        let tvRestore = TVBackup(owner: tvReceipt)
        television.nextPull = .failed
        await tvRestore.choose(.useAccount)
        expect(tvRestore.status == .failed, "TV shows a failed account restore")
        let completedReads = television.reads
        television.credentialAuthority.generation += 1
        television.nextPull = .completed
        await tvRestore.tryAgain()
        expect(tvRestore.newCodes == 1 && television.reads == completedReads && television.writes == 1,
               "TV cannot retry a stale decision against the same account's replacement sign-in")
        await manualSyncChecks()
        await ownerAddonChecks()
        await workerChecks()
        await leaveChecks()
        await slowOwnUploadChecks()
        await diagnosticsChecks()
        print("Apple account recovery: \(checks) focused checks passed")
    }
}
