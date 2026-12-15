// RUN through scripts/test-move-seeding-status.sh. The script injects the real
// SyncSettingsView.syncNow implementation into the MainActor harness before compiling,
// together with the real AccountAuthenticationPresentation that owns its manual lease, and
// the move backup prompt's real backup action and note (MoveSeedingNagView).

import Foundation

@MainActor
final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    struct Capture: Equatable, Sendable { let generation: Int }
    var generation = 1
    func capture() -> Capture { Capture(generation: generation) }
    func isCurrent(_ capture: Capture) -> Bool { generation == capture.generation }
}

@MainActor
final class VortXSyncManager {
    static let shared = VortXSyncManager()

    enum RosterResult {
        case conflict
        case unreachable
        case noConflict
    }

    enum ConflictResolutionOutcome { case completed, pending, failed }
    struct Account { let id: String }

    var account: Account? = Account(id: "synthetic-account")
    var isSignedIn = true
    var backupUploadFailure: String?
    var hasCompletedFirstSync = false
    var pendingSettingsMessage: String?
    var synchronizationIsComplete = false
    var lastSyncAt: Date?
    var rosterResult: RosterResult = .noConflict
    var pushResult = ConflictResolutionOutcome.completed
    var restoreResult = true
    /// A completed push lands this device's first sync, as an accepted upload does.
    var pushCompletesFirstSync = false
    private(set) var pushCalls = 0
    private(set) var automaticPushCalls = 0

    func retryAccountRestore() async -> Bool {
        await Task.yield()
        return restoreResult
    }

    func rosterConflictWithAccount() async -> RosterResult {
        await Task.yield()
        return rosterResult
    }

    func pushThisDeviceForSyncNow() async -> ConflictResolutionOutcome {
        await Task.yield()
        pushCalls += 1
        if pushResult == .completed, pushCompletesFirstSync { hasCompletedFirstSync = true }
        return pushResult
    }

    /// The automatic Bool push, false for a queued upload too. Sync now must not use it.
    @discardableResult
    func pushThisDevice() async -> Bool {
        await Task.yield()
        automaticPushCalls += 1
        return pushResult == .completed
    }
}

@MainActor
final class ProfileStore {
    static let shared = ProfileStore()
    var needsPicker = false
}

@main
@MainActor
struct MoveSeedingStatusTests {
    private static var failures = 0

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if condition() {
            print("PASS: \(name)")
        } else {
            failures += 1
            print("FAIL: \(name)")
        }
    }

    /// Called right after syncNow(), which marks itself syncing before it returns. The wait for it to
    /// finish is bounded by time, not by a count of yields, so a busy machine that schedules the
    /// operation late cannot fail these checks.
    private static func settle(_ harness: SyncSettingsViewStatusHarness) async {
        check("SyncSettingsView.syncNow starts its operation", harness.syncing)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while harness.syncing, ContinuousClock.now < deadline {
            await Task.yield()
        }
        check("SyncSettingsView.syncNow finishes its operation", !harness.syncing)
    }

    private static func testBackedUpLineStates() {
        let backup = "Your data is backed up to your VortX account."
        let pending = "Some changes still need to sync."
        let waiting = "Waiting for the first sync to finish…"

        check(
            "complete sync shows the backup claim",
            MoveSeeding.backedUpLine(synchronizationIsComplete: true, pendingSettingsMessage: nil) == backup
        )
        check(
            "pending settings replace the backup claim",
            MoveSeeding.backedUpLine(synchronizationIsComplete: false, pendingSettingsMessage: pending) == pending
        )
        check(
            "pending settings win even over a contradictory complete flag",
            MoveSeeding.backedUpLine(synchronizationIsComplete: true, pendingSettingsMessage: pending) == pending
        )
        check(
            "no accepted sync uses the waiting fallback",
            MoveSeeding.backedUpLine(synchronizationIsComplete: false, pendingSettingsMessage: nil) == waiting
        )
        check(
            "an empty pending message still uses the waiting fallback",
            MoveSeeding.backedUpLine(synchronizationIsComplete: false, pendingSettingsMessage: "") == waiting
        )
        check("last-sync line stays truthful without an accepted timestamp", MoveSeeding.lastSyncLine(nil) == waiting)
        check("last-sync line reports a current accepted timestamp", MoveSeeding.lastSyncLine(Date()) == "Last synced just now")
    }

    private static func testRestorePresentation() {
        check("signed-out devices retain the sign-in reminder",
              MoveSeeding.presentation(isSignedIn: false, completedFirstSync: false, restoreState: .idle) == .nag)
        check("successful sign-in immediately shows account loading",
              MoveSeeding.presentation(isSignedIn: true, completedFirstSync: false, restoreState: .restoring) == .restoring)
        check("a remembered sync timestamp cannot hide active restoration",
              MoveSeeding.presentation(isSignedIn: true, completedFirstSync: true, restoreState: .restoring) == .restoring)
        check("failed restore shows retry without claiming backup",
              MoveSeeding.presentation(isSignedIn: true, completedFirstSync: false, restoreState: .failed) == .retry)
        check("confirmed empty account shows setup, not a restored backup",
              MoveSeeding.presentation(isSignedIn: true, completedFirstSync: false, restoreState: .ready) == .setup)
        check("accepted restored backup can complete the handoff",
              MoveSeeding.presentation(isSignedIn: true, completedFirstSync: true, restoreState: .ready) == .confirmation)
    }

    private static func testSyncNowStates() async {
        let restoreFailure = SyncSettingsViewStatusHarness()
        restoreFailure.sync.restoreResult = false
        restoreFailure.syncNow()
        await settle(restoreFailure)
        check("failed restore is not labelled an internet problem",
              restoreFailure.syncNote == "Couldn't load your account data yet. Your saved data has not been replaced. Try again.")
        check("failed restore never pushes an unvalidated snapshot", restoreFailure.sync.pushCalls == 0)
        let pushQueued = SyncSettingsViewStatusHarness()
        pushQueued.sync.rosterResult = .noConflict
        pushQueued.sync.pushResult = .pending
        pushQueued.syncNote = "Previous sync problem"
        pushQueued.syncNow()
        await settle(pushQueued)
        check(
            "a queued push says it is still waiting, not that it failed",
            pushQueued.syncNote == "Your changes are still waiting to sync. Try again shortly."
        )
        check("a queued push releases the manual lease", !pushQueued.authentication.blocksDismissal)

        let pushFailure = SyncSettingsViewStatusHarness()
        pushFailure.sync.rosterResult = .noConflict
        pushFailure.sync.pushResult = .failed
        pushFailure.syncNote = "Previous sync problem"
        pushFailure.syncNow()
        await settle(pushFailure)
        check(
            "a failed push keeps a visible failure",
            pushFailure.syncNote == "Couldn't sync your latest changes. They are still saved on this device. Try again."
        )
        check("a no-conflict push calls the manager once", pushFailure.sync.pushCalls == 1)
        check("Sync now never uses the automatic Bool push",
              pushFailure.sync.automaticPushCalls == 0 && pushQueued.sync.automaticPushCalls == 0)

        let networkFailure = SyncSettingsViewStatusHarness()
        networkFailure.sync.rosterResult = .unreachable
        networkFailure.syncNote = "Previous sync problem"
        networkFailure.syncNow()
        await settle(networkFailure)
        check(
            "an unreachable account keeps a visible failure",
            networkFailure.syncNote == "Could not reach VortX sync. Check your connection and try again."
        )
        check("an unreachable account does not push", networkFailure.sync.pushCalls == 0)

        let successfulPush = SyncSettingsViewStatusHarness()
        successfulPush.sync.rosterResult = .noConflict
        successfulPush.sync.pushResult = .completed
        successfulPush.syncNote = "Previous sync problem"
        successfulPush.syncNow()
        await settle(successfulPush)
        check("a successful no-conflict push clears the old failure", successfulPush.syncNote == nil)
    }

    private static func testMoveBackupPromptStates() async {
        let waiting = "Your changes are still waiting to sync. Try again shortly."

        let queued = MoveSeedingNagHarness()
        queued.sync.pushResult = .pending
        await queued.backUpThisDevice()
        check("a queued move backup says it is still waiting", queued.setupNote == waiting)
        check("a queued move backup is not a failure", !queued.setupFailed && !queued.dismissed)
        check("a queued move backup ends its progress", !queued.savingBackup)
        check("the move backup uses the manual push once",
              queued.sync.pushCalls == 1 && queued.sync.automaticPushCalls == 0)

        queued.sync.pushResult = .failed
        await queued.backUpThisDevice()
        check("a failed retry replaces the waiting note with the failure", queued.setupFailed && queued.setupNote == nil)

        let landed = MoveSeedingNagHarness()
        landed.sync.pushResult = .pending
        await landed.backUpThisDevice()
        landed.sync.pushResult = .completed
        landed.sync.pushCompletesFirstSync = true
        await landed.backUpThisDevice()
        check("a completed retry clears the waiting note and closes the prompt",
              landed.setupNote == nil && !landed.setupFailed && landed.dismissed)

        let restoreFailure = MoveSeedingNagHarness()
        restoreFailure.sync.restoreResult = false
        await restoreFailure.backUpThisDevice()
        check("a failed restore shows the failure, not the waiting note",
              restoreFailure.setupFailed && restoreFailure.setupNote == nil && restoreFailure.sync.pushCalls == 0)
    }

    static func main() async {
        testBackedUpLineStates()
        testRestorePresentation()
        await testSyncNowStates()
        await testMoveBackupPromptStates()
        if failures > 0 {
            print("\n\(failures) MoveSeeding status test(s) FAILED.")
            exit(1)
        }
        print("\nALL PASS")
    }
}
