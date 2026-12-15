import Foundation
import Combine
// Only platform storage/identity seams are stubbed. Store, validation and parser are real.
enum CredentialMutationResult: Equatable { case success, failure }
enum CredentialDurableReadResult { case value(String), missing, failure }
@MainActor enum Keychain {
    static var values: [String: String] = [:]
    static var failReads = false
    static var failWrites = false
    static func confirmedString(_ account: String) -> CredentialDurableReadResult {
        if failReads { return .failure }
        return values[account].map { .value($0) } ?? .missing
    }
    static func set(_ value: String?, for account: String) -> CredentialMutationResult {
        guard !failWrites else { return .failure }
        values[account] = value; return .success
    }
}
enum CredentialScope: Equatable, Sendable {
    case signedOutDevice, account(UUID)
    var storageNamespace: String {
        switch self {
        case .signedOutDevice: "test"
        case .account(let id): id.uuidString
        }
    }
}
@MainActor final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    var generation: UInt64 = 0
    var owner = CredentialScope.signedOutDevice
    struct Capture: Equatable, Sendable {
        let scope: CredentialScope
        let generation: UInt64
        var namespace: String { scope.storageNamespace }
    }
    func capture() -> Capture { .init(scope: owner, generation: generation) }
    func isCurrent(_ capture: Capture) -> Bool { capture.generation == generation && capture.scope == owner }
}
@MainActor final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    @Published var activeID: UUID?
    @Published var profiles = [UserProfile(id: UserProfile.ownerID)]
    @Published var needsPicker = false
    @Published var pin: UUID?
    var active: UserProfile? { profiles.first { $0.id == activeID } }
    struct PickerPresentation { let pinChallenge: UUID? }
    func pickerPresentation() -> PickerPresentation { PickerPresentation(pinChallenge: pin) }
}
struct UserProfile {
    static let ownerID = UUID()
    let id: UUID
    var isKids = false
}
@MainActor final class VortXSyncManager: ObservableObject {
    static let shared = VortXSyncManager()
    struct Account { let id: String }
    enum RestoreState { case idle, restoring, failed }
    @Published var account: Account?
    @Published var isSignedIn = false
    @Published var accountRestoreState = RestoreState.idle
}

/// The client logs one line per search or test; the checks read them back to prove no key or URL is logged.
enum DiagnosticsLog {
    private static let recorded = RecordedLines()
    static func log(_ tag: String, _ message: String) { recorded.append("[\(tag)] \(message)") }
    static var lines: [String] { recorded.all }
}
final class RecordedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ line: String) { lock.lock(); items.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
