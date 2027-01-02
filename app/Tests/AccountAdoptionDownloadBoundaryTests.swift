// Standalone strict-concurrency fixture for the download boundary of an account adoption. Run through
// scripts/test-download-account-boundary.sh, which extracts the production `adopt` method byte for byte into
// the marked extension below and compiles it with the real boundary policy. Everything else the method
// touches is an inert stand-in: no Keychain, network, engine, download or saved app data.
//
// The adopting account's session is saved and the device's credential owner is bound to it in one step.
// From then on the device belongs to that account on disk, and the next launch applies it as the owner of
// the downloads. What is proven here, against the production method:
//   1. the download boundary names the adopting account in that same step, so a later guard that returns
//      early (a newer sign-in operation, or an owner that cannot be established) never leaves the previous
//      account's transfers starting or running in this process;
//   2. an adoption that completes names the adopting account once, before it publishes the signed-in state;
//   3. an adoption whose session was not saved leaves the previous account's downloads as they are;
//   4. ahead of the save, as with the playback memory, the downloads from before the update that the boundary
//      for the adopting account will end are recorded as owned by nobody known, so a process that stops after
//      the save and before that boundary leaves the next launch, which reads the adopting account, none of them.

import Foundation

enum CredentialScope: Equatable, Sendable {
    case signedOutDevice
    case account(UUID)

    init?(canonicalRemoteAccountID raw: String) {
        guard let id = UUID(uuidString: raw) else { return nil }
        self = .account(id)
    }
}

enum CredentialScopeRegistry {
    struct Capture: Equatable, Sendable {
        let scope: CredentialScope
        let generation: UInt64
    }
}

enum CredentialMutationResult: Equatable, Sendable { case success, failure }

struct VortXAuthenticationReceipt: Equatable, Sendable {
    let accountID: String
    let credential: CredentialScopeRegistry.Capture
}

struct Account: Equatable, Sendable {
    let id: String
    let email: String
    let username: String
    let twoFactorEnabled: Bool
}

enum AccountRestoreState: Equatable { case idle, restoring }

/// The order in which the adoption saved, bound, named the download owner and published.
@MainActor enum Ledger { static var events: [String] = [] }

@MainActor enum DevicePlaybackMemory {
    static func purgeForAdoption(adoptingAccountID: String) { Ledger.events.append("memory purge") }
    static func claim(accountID: String?) { Ledger.events.append("memory claim") }
}

@MainActor final class SourceIndexLifecycleScope {
    static let shared = SourceIndexLifecycleScope()
    func sessionWillMutate() {}
}

@MainActor final class RecommendationFeedback {
    static let shared = RecommendationFeedback()
    func reconcile(retaining: Set<UUID>) {
        precondition(retaining.isEmpty)
        Ledger.events.append("viewer data retired")
    }
}

/// The download manager's boundary, reduced to the owner it names. What that owner may run is the real
/// policy's answer.
@MainActor final class DownloadManager {
    static let shared = DownloadManager()
    var boundaryOwner: DownloadAccountBoundary.Owner?
    /// The owner whose boundary the step before the save prepared.
    var preparedOwner: DownloadAccountBoundary.Owner?
    func prepareAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {
        preparedOwner = owner
        Ledger.events.append("download prepare")
    }
    func applyAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {
        boundaryOwner = owner
        Ledger.events.append("download boundary")
    }
}

/// The session manager's state and collaborators that `adopt` reads, as inert stand-ins.
@MainActor final class AdoptionFixture {
    struct AuthOperationCapture: Equatable, Sendable {
        let generation: UInt64
        let credential: CredentialScopeRegistry.Capture
    }

    private var scope: CredentialScope
    private var generation: UInt64 = 1
    var authOperationGeneration: UInt64 = 1
    var token: String?
    var dataKey: Data?
    var account: Account?
    var isSignedIn: Bool { didSet { if isSignedIn { Ledger.events.append("signed in published") } } }
    var accountReconnectFailureCapture: CredentialScopeRegistry.Capture?
    var accountRestoreState = AccountRestoreState.idle
    /// The account whose session the save wrote, nil until one is written.
    private(set) var savedAccountID: String?

    /// Knobs for the step after the save.
    var saveResult = CredentialMutationResult.success
    var establishesOwner = true
    var newerOperationDuringSave = false

    init(signedIn previous: Account) {
        scope = CredentialScope(canonicalRemoteAccountID: previous.id) ?? .signedOutDevice
        account = previous
        token = "token-\(previous.username)"
        dataKey = Data([1])
        isSignedIn = true
    }

    var boundScope: CredentialScope { scope }

    private func capture() -> CredentialScopeRegistry.Capture { .init(scope: scope, generation: generation) }

    func currentCredentialOwnerIntent() -> AuthOperationCapture {
        AuthOperationCapture(generation: authOperationGeneration, credential: capture())
    }

    func isCurrent(_ operation: AuthOperationCapture) -> Bool {
        operation.generation == authOperationGeneration && operation.credential == capture()
    }

    func isCurrent(_ credential: CredentialScopeRegistry.Capture) -> Bool { credential == capture() }

    func requiresSameAccountReauthentication(for credential: CredentialScopeRegistry.Capture) -> Bool { false }

    /// One attempt, as the production retry loop makes it: the save runs while the owner boundary is held,
    /// and only a saved session binds the new owner.
    func acquireCredentialOwner(
        scope newScope: CredentialScope,
        operation: String,
        fence: AuthOperationCapture,
        certifying: @escaping @MainActor () -> CredentialMutationResult = { .success }
    ) async -> CredentialScopeRegistry.Capture? {
        guard isCurrent(fence), certifying() == .success else { return nil }
        scope = newScope
        generation &+= 1
        Ledger.events.append("owner bound")
        return capture()
    }

    func persist(token: String, account: Account, dataKey: Data) -> CredentialMutationResult {
        guard saveResult == .success else { return .failure }
        savedAccountID = account.id
        Ledger.events.append("session saved")
        // A newer sign-in operation begins while this one saves.
        if newerOperationDuringSave { authOperationGeneration &+= 1 }
        return .success
    }

    @discardableResult
    func establishCredentialOwner(_ capture: CredentialScopeRegistry.Capture) -> Bool { establishesOwner }

    func reloadLastSyncStamp() {}
    func stopRealtime() {}
    func startRealtime() {}
    func restoreAccountDocIfNeeded(credentialCapture: CredentialScopeRegistry.Capture? = nil) async -> Bool { true }
    func hydrateEngineFromOwnedAddons(credentialCapture: CredentialScopeRegistry.Capture) async {}
}

extension AdoptionFixture {
    private enum UploadRejection {
        @MainActor static func clearReminder() { Ledger.events.append("reminder cleared") }
    }
    private func withRemoteApplySuppressed(_ body: () -> Void) {
        Ledger.events.append("suppressed")
        body()
        Ledger.events.append("restored")
    }

    /* PRODUCTION_ADOPT */
}

@main
@MainActor
enum AccountAdoptionDownloadBoundaryTests {
    static func main() async {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                failed += 1
                print("FAIL  \(message)")
            }
        }

        let accountA = Account(id: "11111111-1111-4111-8111-111111111111", email: "a@example.invalid", username: "a",
                               twoFactorEnabled: false)
        let accountB = "22222222-2222-4222-8222-222222222222"
        let incoming: [String: Any] = ["id": accountB, "email": "b@example.invalid", "username": "b"]
        // A transfer account A queued and still has running on this device.
        let transferOfA = DownloadAccountBoundary.Item(id: UUID(), ownerAccountID: accountA.id, isFinished: false,
                                                       isActive: true, holdsAddress: true)
        func mayRunTransferOfA() -> Bool {
            DownloadAccountBoundary.mayTransfer(transferOfA, under: DownloadManager.shared.boundaryOwner)
        }
        func adoptB(_ configure: @MainActor (AdoptionFixture) -> Void) async -> (adopted: Bool, fixture: AdoptionFixture) {
            Ledger.events = []
            DownloadManager.shared.boundaryOwner = .account(accountA.id)
            DownloadManager.shared.preparedOwner = nil
            let fixture = AdoptionFixture(signedIn: accountA)
            configure(fixture)
            let adopted = await fixture.adopt(token: "token-b", account: incoming, dataKey: Data([2]))
            return (adopted, fixture)
        }
        func order(_ first: String, before second: String) -> Bool {
            guard let a = Ledger.events.firstIndex(of: first), let b = Ledger.events.firstIndex(of: second) else { return false }
            return a < b
        }
        DownloadManager.shared.boundaryOwner = .account(accountA.id)
        expect(mayRunTransferOfA(), "the fixture starts with account A owning the device and running its transfer")

        // 1. The session of B is saved and the owner bound, then a later guard returns early.
        let ownerNotEstablished: @MainActor (AdoptionFixture) -> Void = { fixture in fixture.establishesOwner = false }
        let newerOperation: @MainActor (AdoptionFixture) -> Void = { fixture in fixture.newerOperationDuringSave = true }
        let earlyReturns: [(name: String, configure: @MainActor (AdoptionFixture) -> Void)] = [
            ("an owner that cannot be established", ownerNotEstablished),
            ("a newer sign-in operation", newerOperation),
        ]
        for (name, configure) in earlyReturns {
            let result = await adoptB(configure)
            expect(!result.adopted && result.fixture.savedAccountID == accountB
                    && result.fixture.boundScope == CredentialScope(canonicalRemoteAccountID: accountB),
                   "\(name): B's session is saved and B owns the device, though the adoption returns early")
            expect(DownloadManager.shared.boundaryOwner == .account(accountB),
                   "\(name): the downloads name B as their owner in the step that saved B")
            expect(!mayRunTransferOfA(),
                   "\(name): A's transfer may no longer start, resume or run in this process")
            expect(order("owner bound", before: "download boundary") && !Ledger.events.contains("signed in published"),
                   "\(name): the download owner follows the save and nothing is published")
            expect(DownloadManager.shared.preparedOwner == .account(accountB) && order("download prepare", before: "session saved"),
                   "\(name): the downloads were prepared for B ahead of the save")
        }

        // 2. The adoption completes.
        let unchanged: @MainActor (AdoptionFixture) -> Void = { _ in }
        let completed = await adoptB(unchanged)
        expect(completed.adopted && DownloadManager.shared.boundaryOwner == .account(accountB) && !mayRunTransferOfA(),
               "a completed adoption names B as the owner of the downloads and A's transfer may not run")
        expect(Ledger.events.filter { $0 == "download boundary" }.count == 1
                && order("session saved", before: "download boundary")
                && order("download boundary", before: "signed in published"),
               "it names B once, after the save and before it publishes the signed-in state")
        expect(Ledger.events.filter { $0 == "download prepare" }.count == 1 && DownloadManager.shared.preparedOwner == .account(accountB)
                && order("memory purge", before: "download prepare") && order("download prepare", before: "session saved"),
               "it prepares the downloads for B once, with the playback memory, ahead of the save")

        expect(order("signed in published", before: "reminder cleared")
                && order("suppressed", before: "reminder cleared") && order("reminder cleared", before: "restored"),
               "only the adopted session clears the old reminder, without scheduling a write")

        // 3. The session was not saved: nothing changed owner.
        let saveFails: @MainActor (AdoptionFixture) -> Void = { fixture in fixture.saveResult = .failure }
        let unsaved = await adoptB(saveFails)
        expect(!Ledger.events.contains("reminder cleared"), "a failed save retains the previous answer")
        expect(!unsaved.adopted && unsaved.fixture.savedAccountID == nil
                && unsaved.fixture.boundScope == CredentialScope(canonicalRemoteAccountID: accountA.id),
               "an adoption whose save failed leaves A owning the device")
        expect(DownloadManager.shared.boundaryOwner == .account(accountA.id) && mayRunTransferOfA()
                && !Ledger.events.contains("download boundary"),
               "and leaves A's downloads as they are")
        // The step before the save cannot know the save will fail. Like the playback memory, the downloads
        // from before the update it recorded as owned by nobody known stay so: privacy over keeping them.
        expect(DownloadManager.shared.preparedOwner == .account(accountB) && Ledger.events.contains("download prepare"),
               "the downloads were prepared for B before the save was tried")

        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
