import CryptoKit
import Foundation

/// One device slot per authenticated account and primary profile. No add-on, share, backup or
/// account-sync document receives the server, path, login, app password or approved folder.
@MainActor
struct NextcloudTVAccess {
    struct Item: Codable {
        let id: UUID
        let server: String
        let loginName: String
        let appPassword: String
        let uid: String
    }

    // A fresh approved session can coexist with another owner screen. Share only the
    // in-process revisions for this slot, without retaining a grant after both screens close.
    struct Vacancy: Equatable {
        fileprivate var local = UUID()
        fileprivate var remote = UUID()
    }
    private final class Gate {
        var revision = Vacancy()
        var revoking = false
    }
    private static let gates = NSMapTable<NSString, Gate>.strongToWeakObjects()
    private let gate: Gate
    private let slot: String
    private let owns: () -> Bool
    typealias Read = (String, () -> Bool) -> KeychainFailureClosedStore.ConfirmedRead?
    typealias Replace = (KeychainFailureClosedStore.ConfirmedRead, String?, String, () -> Bool) -> CredentialMutationResult
    private let read: Read
    private let replace: Replace
    enum Failure: Error { case unavailable }

    init(account: UUID, profile: UUID, owns: @escaping () -> Bool,
         read: @escaping Read = Keychain.confirmedRead, replace: @escaping Replace = Keychain.compareAndSetConfirmed) {
        let scope = Data((account.uuidString + "|" + profile.uuidString).utf8)
        slot = "vortx.nextcloud.tv.v1." + Data(SHA256.hash(data: scope)).base64EncodedString()
        gate = Self.gates.object(forKey: slot as NSString) ?? Gate()
        Self.gates.setObject(gate, forKey: slot as NSString)
        self.owns = owns
        self.read = read
        self.replace = replace
    }

    private func snapshot() throws -> (KeychainFailureClosedStore.ConfirmedRead, Item?) {
        guard owns(), let confirmed = read(slot, owns), owns() else { throw Failure.unavailable }
        switch confirmed.result {
        case .failure: throw Failure.unavailable
        case .missing: return (confirmed, nil)
        case .value(let value):
            guard value.utf8.count <= 16_384,
                  let item = try? JSONDecoder().decode(Item.self, from: Data(value.utf8)) else { throw Failure.unavailable }
            return (confirmed, item)
        }
    }

    func saved() throws -> Item? { try snapshot().1 }

    func vacancy() throws -> Vacancy {
        guard !gate.revoking, try saved() == nil else { throw Failure.unavailable }
        return gate.revision
    }

    /// Once the request leaves, no screen can retain the same app password. A replacement
    /// before dispatch wins, even when it was subsequently forgotten and the slot is empty.
    func revoke(_ expected: Vacancy, operation: @MainActor () async throws -> Bool) async throws -> Bool {
        guard try vacancy() == expected else { throw Failure.unavailable }
        gate.revoking = true
        defer {
            gate.revision.remote = UUID()
            gate.revoking = false
        }
        let confirmed = try await operation()
        guard gate.revision == expected, try saved() == nil else { throw Failure.unavailable }
        return confirmed
    }

    /// The ID changes on every approval, even if a server returns the same password. The
    /// backend's witnessed write also refuses a simultaneous change to the observed slot.
    func change(_ expected: UUID?, to item: Item?, approval: Vacancy? = nil) throws {
        guard !gate.revoking, item == nil || approval?.remote == gate.revision.remote else {
            throw Failure.unavailable
        }
        let (observed, current) = try snapshot()
        guard current?.id == expected, (expected == nil) != (item == nil) else { throw Failure.unavailable }
        let value = try item.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        gate.revision.local = UUID()
        guard owns(), replace(observed, value, slot, owns) == .success, owns() else { throw Failure.unavailable }
    }
}
