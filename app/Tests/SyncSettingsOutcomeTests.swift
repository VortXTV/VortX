import Foundation

// Inert collaborators exercise the extracted production syncNow method. No app,
// account transport, credential store, or device runtime is instantiated.
@MainActor final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    var generation = 1
    struct Capture: Equatable, Sendable { let generation: Int }
    func capture() -> Capture { Capture(generation: generation) }
    func isCurrent(_ value: Capture) -> Bool { generation == value.generation }
}
enum Conflict { case conflict, unreachable, noConflict }
enum ManualPushOutcome { case completed, pending, failed }
@MainActor final class TestSync {
    struct Account { let id: String }
    var account: Account? = Account(id: "synthetic-account-A")
    var isSignedIn = true
    var restored = true
    var conflict = Conflict.noConflict
    var outcome = ManualPushOutcome.completed
    var manualPushes = 0
    var automaticPushes = 0
    var backupUploadFailure: String?
    var synchronizationIsComplete = true
    var pauseAt: Int?
    var reached = 0
    var continuation: CheckedContinuation<Void, Never>?
    func pause(_ stage: Int) async {
        reached = stage
        if pauseAt == stage { await withCheckedContinuation { continuation = $0 } }
    }
    func retryAccountRestore() async -> Bool { await pause(1); return restored }
    func rosterConflictWithAccount() async -> Conflict { await pause(2); return conflict }
    func pushThisDeviceForSyncNow() async -> ManualPushOutcome { await pause(3); manualPushes += 1; return outcome }
    /// The automatic Bool push: false for both a queued and a failed upload. Sync now must not use it.
    func pushThisDevice() async -> Bool { await pause(3); automaticPushes += 1; return outcome == .completed }
}
@MainActor final class TestView {
    let sync = TestSync()
    let authentication = AccountAuthenticationPresentation()
    var password = "", totp = "", recoveryCodeInput = ""
    var syncing = false
    var syncNote: String?
    var showConflict = false
    func begin() { syncNow() }
    func receivedScopeChange() {
        /* PRODUCTION_SCOPE_RESET */
    }
    func receivedNewStamp(_ stamp: Date?) {
        /* PRODUCTION_STAMP_RECOVERY */
    }
    /* PRODUCTION_SYNC_NOW */
}
@main enum Checks {
    @MainActor static var count = 0
    @MainActor static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        guard condition() else { fatalError(label) }
        count += 1
    }
    @MainActor static func settle() async { for _ in 0..<100 { await Task.yield() } }
    @MainActor static func run() async {
        let waiting = TestView(); waiting.syncNote = "earlier failure"; waiting.sync.outcome = .pending
        waiting.begin(); await settle()
        check(waiting.syncNote == "Your changes are still waiting to sync. Try again shortly.",
              "a queued Sync now says it is still waiting, not that it failed")
        check(!waiting.syncing && !waiting.authentication.blocksDismissal, "a queued Sync now finishes its manual lease")
        let successful = TestView(); successful.syncNote = "earlier failure"
        successful.begin(); await settle()
        check(successful.syncNote == nil && !successful.syncing, "successful manual receipt retires failure")
        // The owner's case: Sync now waits behind a slow automatic upload, then completes.
        let slow = TestView(); slow.sync.pauseAt = 3
        slow.begin(); await settle()
        check(slow.syncing && slow.syncNote == nil && slow.authentication.blocksDismissal,
              "while Sync now waits it keeps Syncing, shows no note and holds the screen")
        slow.sync.continuation?.resume(); slow.sync.continuation = nil
        await settle()
        check(slow.syncNote == nil && !slow.syncing && !slow.authentication.blocksDismissal,
              "Sync now that completes after waiting shows no note")
        let restore = TestView(); restore.sync.restored = false
        restore.begin(); await settle()
        check(restore.syncNote?.contains("Couldn't load") == true, "restore failure survives historical success")
        check(!restore.syncing && restore.sync.reached == 1, "restore failure cannot upload")
        let unreachable = TestView(); unreachable.sync.conflict = .unreachable
        unreachable.begin(); await settle()
        check(unreachable.syncNote?.contains("Could not reach") == true, "reachability failure survives historical success")
        check(!unreachable.syncing && unreachable.sync.reached == 2, "unreachable roster cannot upload")
        let conflict = TestView(); conflict.sync.conflict = .conflict
        conflict.begin(); await settle()
        check(conflict.showConflict && !conflict.syncing && conflict.sync.reached == 2, "conflict needs explicit resolution")
        let transport = TestView(); transport.sync.outcome = .failed
        transport.sync.backupUploadFailure = "live failure"
        transport.begin(); await settle()
        check(transport.syncNote == nil && transport.sync.backupUploadFailure != nil, "transport failure is not copied into a stale note")
        let local = TestView(); local.sync.outcome = .failed
        local.begin(); await settle()
        check(local.syncNote == "Couldn't sync your latest changes. They are still saved on this device. Try again.",
              "local unacknowledged failure remains visible")
        for stage in 1...3 {
            let replaced = TestView(); replaced.sync.pauseAt = stage
            replaced.sync.restored = true; replaced.sync.conflict = .noConflict
            replaced.sync.outcome = .failed
            replaced.begin(); await settle()
            check(replaced.sync.continuation != nil, "reached awaited stage")
            CredentialScopeRegistry.shared.generation += 1
            replaced.receivedScopeChange()
            check(!replaced.authentication.blocksDismissal, "scope notification retires the exact manual sync hold")
            replaced.sync.continuation?.resume(); replaced.sync.continuation = nil
            await settle()
            check(replaced.syncNote == nil && !replaced.syncing && !replaced.showConflict,
                  "old account completion cannot repaint replacement session")
            check(replaced.sync.reached == stage, "old account cannot continue into another await")
        }
        let expired = TestView(); expired.begin()
        CredentialScopeRegistry.shared.generation += 1
        expired.receivedScopeChange()
        await settle()
        check(expired.sync.reached == 0 && !expired.syncing, "account replacement before task start is fenced")
        let stamp = TestView(); stamp.syncNote = "current failure"
        stamp.receivedNewStamp(nil)
        check(stamp.syncNote != nil, "nil stamp cannot hide failure")
        stamp.sync.synchronizationIsComplete = false
        stamp.receivedNewStamp(Date())
        check(stamp.syncNote != nil, "incomplete durable outcome cannot hide failure")
        stamp.sync.synchronizationIsComplete = true
        stamp.receivedNewStamp(Date())
        check(stamp.syncNote == nil, "new complete receipt can retire local failure")
        for view in [waiting, successful, slow, transport, local] {
            check(view.sync.automaticPushes == 0 && view.sync.manualPushes == 1, "Sync now uses the manual outcome push once")
        }
        print("SyncSettingsOutcomeTests: \(count) checks passed; no authoritative writes")
    }
    static func main() async { await run() }
}
