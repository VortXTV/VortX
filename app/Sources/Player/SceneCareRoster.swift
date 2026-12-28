import CryptoKit
import Foundation

/// Derive the local slots from the acknowledged roster, including inactive viewers. A deleted
/// profile, newly applied restriction or replacement account must not regain an older edit
/// merely by switching back to the same profile identifier.
struct SceneCareRoster: Equatable {
    private(set) var stamps: [UUID: String] = [:]

    let owner: UUID
    let deleted: Set<UUID>

    /// The decoder may see an acknowledged restriction before the main actor projects it.
    static func unrestricted(_ record: VortxJSON, id: String, owner: Bool) -> Bool {
        guard record["id"] == .string(id), record["owner"] == .bool(owner), record["deleted"] == .bool(false),
              let parental = record["parental"], parental["kids"] == .bool(false),
              parental["maturityCeiling"] == nil || parental["maturityCeiling"] == .null,
              record["pin"] == nil || record["pin"] == .null,
              record["locked"] == nil || record["locked"] == .bool(false),
              parental["pin"] == nil || parental["pin"] == .null,
              parental["locked"] == nil || parental["locked"] == .bool(false) else { return false }
        return true
    }

    init?(ids: Set<UUID>, state: VortxJSON, namespace: String, ownerProfileID: String) {
        guard !namespace.isEmpty, let owner = UUID(uuidString: ownerProfileID), owner.uuidString == ownerProfileID,
              ids.contains(owner), case .object(let records) = state["roster"]?["profiles"],
              let primary = records[ownerProfileID], primary["id"] == .string(ownerProfileID),
              primary["owner"] == .bool(true), primary["deleted"] == .bool(false) else { return nil }
        if let sync = state["nativeSync"] {
            guard sync["scope"] == .string(namespace), sync["ownerProfileId"] == .string(ownerProfileID) else { return nil }
            if let slots = sync["accountSlots"] {
                guard case .object = slots else { return nil }
            }
        }
        self.owner = owner
        deleted = Set(records.compactMap { key, record in
            guard record["deleted"] == .bool(true), record["owner"] == .bool(false), record["id"] == .string(key),
                  let id = UUID(uuidString: key), id.uuidString == key, id != owner else { return nil }
            return id
        })

        func parts(_ id: UUID) -> (kind: String, fields: [String])? {
            let key = id.uuidString
            guard let record = records[key], Self.unrestricted(record, id: key, owner: id == owner),
                  let binding = try? VortxNativeProfiles.expectedBinding(state: state, profileID: id),
                  record["account"] == binding.account,
                  let kind = binding.account["kind"]?.stringValue,
                  let revision = binding.revision.projectedUInt64 else { return nil }
            if let slot = state["nativeSync"]?["accountSlots"]?[key], slot["activeBinding"] == nil { return nil }
            switch kind {
            case "local_only", "own": break
            case "shared" where id != owner && binding.account["value"] == .string(ownerProfileID): break
            default: return nil
            }
            let value = binding.account["value"]?.stringValue ?? ""
            guard (record["account"]?["value"]?.stringValue ?? "").utf8.elementsEqual(value.utf8) else { return nil }
            return (kind, [key, kind, value, String(revision), binding.transactionID ?? ""])
        }

        let primaryParts = parts(owner)
        for id in ids {
            guard let member = parts(id) else { continue }
            var fields = [namespace, ownerProfileID] + member.fields
            // Both shared and legacy local-only profiles resolve the primary credential.
            if id != owner, member.kind != "own" {
                guard let primaryParts else { continue }
                fields += primaryParts.fields
            }
            let key = fields.map { String($0.utf8.count) + ":" + $0 }.joined()
            stamps[id] = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        }
    }

    func stamp(for profile: UUID, deleted: Set<String>) -> String? {
        deleted.contains(profile.uuidString) || deleted.contains(owner.uuidString) ? nil : stamps[profile]
    }

    @MainActor func prune(defaults: UserDefaults = .standard) {
        SceneCareStore.reconcile(retaining: Set(stamps.keys), defaults: defaults)
        for (id, stamp) in stamps {
            SceneCareStore(profile: id, stamp: stamp, defaults: defaults).discardReplacedBinding()
        }
    }
}
