import SwiftUI
import CryptoKit

/// The converter keeps the source details. Locally, UserDefaults stores the installed link and
/// Keychain holds the login or source URLs. The link grants access and may follow account add-ons.
/// An encrypted account restore may also contain the source credentials.
enum IPTVKind: String, Codable, Equatable {
    case m3u
    case xtream

    var label: String {
        switch self {
        case .m3u: return String(localized: "M3U playlist")
        case .xtream: return String(localized: "Xtream login")
        }
    }
}

/// Keep the converter slug as the stored ID and use a separate key for SwiftUI.
struct IPTVPlaylist: Codable, Identifiable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "IPTV playlist" }
    var debugDescription: String { description }

    let id: String            // the opaque worker slug (also the /c/<slug>/ path capability)
    var name: String
    let kind: IPTVKind
    let transportUrl: String  // the installed https://iptv.vortx.tv/c/<slug>/manifest.json
    let createdAt: Date
    var presentationID: Data { Data(SHA256.hash(data: Data(id.utf8))) }

    enum RemovalPhase: String { case requested, uninstalled, revoked }

    /// Local rollback authority for one response, independent of installed/synced metadata.
    /// Never include source details or the original account identifier in this receipt.
    struct Registration: Codable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
        var description: String { "IPTV registration" }
        var debugDescription: String { description }

        let id: UUID
        let slug: String
        private let ownerTag: Data

        init?(slug: String, owner: Data) {
            guard Self.validSlug(slug), !owner.isEmpty else { return nil }
            id = UUID()
            self.slug = slug
            ownerTag = Data(SHA256.hash(data: owner))
        }

        static func validSlug(_ slug: String) -> Bool {
            !slug.isEmpty && slug != "." && slug != ".."
                && slug.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.~".contains($0)) }
        }
        var valid: Bool { Self.validSlug(slug) && ownerTag.count == 32 }
        func belongs(to owner: Data) -> Bool {
            !owner.isEmpty && ownerTag == Data(SHA256.hash(data: owner))
        }
    }

    // A retry is local to this exact account, installation and playlist revision. Neither the
    // account nor the playlist capability belongs in the name or contents of the receipt.
    func removalKey(owner: Data) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard !owner.isEmpty, let bytes = try? encoder.encode(self) else { return nil }
        let digest = SHA256.hash(data: Data(SHA256.hash(data: owner)) + bytes)
        return "vortx.iptv.removal." + Data(digest).base64EncodedString()
    }
}

/// The credential-bearing fields for one playlist. Stored locally in Keychain. Optional throughout: an M3U
/// playlist has only `m3uURL` (+ optional `xmltvURL`); an Xtream login has host / user / pass (+ optional
/// `xmltvURL`). Retained after registration so a future refresh can re-register without re-prompting.
struct IPTVCredentials: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "IPTV credentials" }
    var debugDescription: String { description }

    var m3uURL: String?
    var xtreamHost: String?
    var xtreamUser: String?
    var xtreamPass: String?
    var xmltvURL: String?
}

@MainActor
final class IPTVPlaylistStore: ObservableObject {
    static let shared = IPTVPlaylistStore()

    /// The installed playlists, newest first. Persisted as a JSON array in UserDefaults.
    @Published private(set) var playlists: [IPTVPlaylist] = []

    private static let defaultsKey = "vortx.iptv.playlists"
    private static let removedKey = "vortx.iptv.removed"   // slug -> removal stamp (epoch ms), last-writer-wins
    private func credAccount(_ slug: String) -> String { "vortx.iptv.cred." + slug }

    private init() {
        load()
    }

    // MARK: Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([IPTVPlaylist].self, from: data) else {
            playlists = []
            return
        }
        playlists = decoded
    }

    /// Re-read the persisted playlists. The singleton loads them ONLY at init, so an account settings pull or
    /// a backup restore (which write `UserDefaults` directly, and whose dotted key does not fire `UserDefaults`
    /// KVO) leaves this object holding the pre-restore list. As with the other init-once stores that is also a
    /// write-back hazard, not just a stale view: `persistList()` re-encodes the WHOLE in-memory array, so adding or
    /// renaming one playlist after a restore would flush the stale array back over the restored one and drop
    /// every playlist the restore brought back. Re-reading first means a later write can only build on the
    /// restored list. A read never writes or nudges sync.
    func reloadFromDefaults() {
        load()
    }

    private func persistList() {
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // MARK: Registration recovery

    private static let registrationKey = "vortx.iptv.pending-registrations.v1"

    private func registrations(_ result: CredentialDurableReadResult) -> [IPTVPlaylist.Registration]? {
        switch result {
        case .missing: return []
        case .failure: return nil
        case .value(let raw):
            guard let rows = try? JSONDecoder().decode([IPTVPlaylist.Registration].self, from: Data(raw.utf8)),
                  rows.allSatisfy(\.valid), Set(rows.map(\.id)).count == rows.count,
                  Set(rows.map(\.slug)).count == rows.count else { return nil }
            return rows
        }
    }

    func pendingRegistrations(owner: Data) -> [IPTVPlaylist.Registration]? {
        guard !owner.isEmpty else { return nil }
        return registrations(receivedSettlementIO().credential(Self.registrationKey))?.filter { $0.belongs(to: owner) }
    }

    /// Compare the same observed journal on write. A stale retry cannot clear a newer response.
    private func changeRegistrations(isCurrent: () -> Bool,
                                     edit: (inout [IPTVPlaylist.Registration]) -> Bool) -> Bool {
        let io = receivedSettlementIO(), key = Self.registrationKey
        guard let before = io.confirmedRead(key, isCurrent),
              var rows = registrations(before.result), edit(&rows),
              let data = try? JSONEncoder().encode(rows) else { return false }
        let replacement = rows.isEmpty ? nil : String(decoding: data, as: UTF8.self)
        return io.compare(before, replacement, key, isCurrent) == .success && isCurrent()
            && registrations(io.credential(key)) == rows
    }

    /// A restore, tombstone or credential without a visible playlist can represent a prior use.
    func registrationSlotAvailable(_ slug: String) -> Bool {
        let io = receivedSettlementIO()
        guard IPTVPlaylist.Registration.validSlug(slug), io.synchronize(),
              !playlists.contains(where: { $0.id == slug }),
              io.credential(credAccount(slug)) == .missing else { return false }
        do {
            let stored = try io.list().map { try JSONDecoder().decode([IPTVPlaylist].self, from: $0) } ?? []
            return try stored == playlists && io.removed()[slug] == nil
        } catch { return false }
    }

    /// A response may arrive after a viewer switch or cancellation. Record only its captured
    /// owner here. No installation, revocation or credential write is allowed by staging alone.
    func stageRegistration(_ receipt: IPTVPlaylist.Registration) -> Bool {
        guard receipt.valid, registrationSlotAvailable(receipt.slug) else { return false }
        return changeRegistrations(isCurrent: { true }) { rows in
            guard !rows.contains(where: { $0.slug == receipt.slug || $0.id == receipt.id }) else { return false }
            rows.append(receipt)
            return true
        }
    }

    func finishRegistration(_ receipt: IPTVPlaylist.Registration, owner: Data, isCurrent: () -> Bool) -> Bool {
        guard receipt.belongs(to: owner) else { return false }
        return changeRegistrations(isCurrent: isCurrent) { rows in
            guard let index = rows.firstIndex(of: receipt) else { return false }
            rows.remove(at: index)
            return true
        }
    }

    /// Confirm both halves of the local install before retiring rollback authority. An uncertain
    /// or partial write keeps the receipt and a populated slot prevents a later destructive retry.
    func saveRegistration(_ receipt: IPTVPlaylist.Registration, playlist: IPTVPlaylist,
                          credentials: IPTVCredentials, owner: Data, isCurrent: () -> Bool) -> Bool {
        guard isCurrent(), receipt.belongs(to: owner), playlist.id == receipt.slug,
              playlist.transportUrl == "https://iptv.vortx.tv/c/\(receipt.slug)/manifest.json",
              AccountProviderSyncBlob.validDate(playlist.createdAt),
              CredentialPublicationOutbox.acquireBoundary() == .acquired else { return false }
        defer { CredentialPublicationOutbox.endBoundary() }
        let io = receivedSettlementIO(), slot = credAccount(receipt.slug)
        let previous = playlists, updated = [playlist] + previous
        do {
            let data = try JSONEncoder().encode(updated)
            let value = String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self)
            guard registrationSlotAvailable(receipt.slug), pendingRegistrations(owner: owner)?.contains(receipt) == true,
                  let observed = io.confirmedRead(slot, isCurrent), observed.result == .missing else { return false }
            let original = try io.list(), removed = try io.removed()
            guard try original.map({ try JSONDecoder().decode([IPTVPlaylist].self, from: $0) }) ?? [] == previous,
                  removed[receipt.slug] == nil, isCurrent(), playlists == previous,
                  io.compare(observed, value, slot, isCurrent) == .success,
                  io.confirmedRead(slot, isCurrent)?.result == .value(value),
                  try io.list() == original, try io.removed() == removed, isCurrent(), playlists == previous,
                  io.persist(data, removed, isCurrent), try io.list() == data, try io.removed() == removed,
                  io.confirmedRead(slot, isCurrent)?.result == .value(value), isCurrent(), playlists == previous,
                  finishRegistration(receipt, owner: owner, isCurrent: isCurrent) else { return false }
            playlists = updated
            return true
        } catch { return false }
    }

    func removalPhase(_ playlist: IPTVPlaylist, owner: Data) -> IPTVPlaylist.RemovalPhase? {
        guard let key = playlist.removalKey(owner: owner),
              case .value(let raw) = receivedSettlementIO().credential(key) else { return nil }
        return IPTVPlaylist.RemovalPhase(rawValue: raw)
    }

    /// Mark the native acknowledgement before contacting the converter. A request by itself
    /// never authorises a revoke. Keep the successful service reply until local storage settles.
    func markRemoval(_ phase: IPTVPlaylist.RemovalPhase, for playlist: IPTVPlaylist,
                     owner: Data, isCurrent: () -> Bool) -> Bool {
        let io = receivedSettlementIO()
        guard isCurrent(), playlists.filter({ $0.id == playlist.id }) == [playlist],
              let key = playlist.removalKey(owner: owner),
              let observation = io.confirmedRead(key, isCurrent) else { return false }
        switch (phase, observation.result) {
        case (.requested, .missing), (.requested, .value): break
        case (.uninstalled, .value(IPTVPlaylist.RemovalPhase.requested.rawValue)),
             (.revoked, .value(IPTVPlaylist.RemovalPhase.uninstalled.rawValue)): break
        default: return false
        }
        return io.compare(observation, phase.rawValue, key, isCurrent) == .success && isCurrent()
            && removalPhase(playlist, owner: owner) == phase
    }

    /// Settle one local removal only. A received sync union can contain unrelated pending
    /// tombstones, so it must not be applied as a side effect of the user's removal here.
    func finishRemoval(_ playlist: IPTVPlaylist, owner: Data, isCurrent: () -> Bool) -> Bool {
        guard isCurrent(), let key = playlist.removalKey(owner: owner),
              CredentialPublicationOutbox.acquireBoundary() == .acquired else { return false }
        defer { CredentialPublicationOutbox.endBoundary() }
        let io = receivedSettlementIO(), slot = credAccount(playlist.id)
        let before = playlists, remaining = before.filter { $0.id != playlist.id }
        guard before.filter({ $0.id == playlist.id }) == [playlist], Set(before.map(\.id)).count == before.count,
              AccountProviderSyncBlob.validDate(playlist.createdAt), io.synchronize(), isCurrent(),
              let receipt = io.confirmedRead(key, isCurrent), case .value(let phase) = receipt.result,
              phase == IPTVPlaylist.RemovalPhase.revoked.rawValue else { return false }
        do {
            guard let bytes = try io.list(), let credential = io.confirmedRead(slot, isCurrent) else { return false }
            let stored = try JSONDecoder().decode([IPTVPlaylist].self, from: bytes)
            let removed = try io.removed(), created = playlist.createdAt.timeIntervalSince1970 * 1000
            var expected = removed
            if stored == before {
                guard isCurrent(), playlists == before else { return false }
                if credential.result != .missing {
                    guard io.compare(credential, nil, slot, isCurrent) == .success else { return false }
                }
                expected[playlist.id] = max(removed[playlist.id] ?? 0, Date().timeIntervalSince1970 * 1000, created + 1)
                guard io.confirmedRead(slot, isCurrent)?.result == .missing, isCurrent(),
                      playlists == before, try io.list() == bytes, try io.removed() == removed,
                      io.persist(try JSONEncoder().encode(remaining), expected, isCurrent) else { return false }
            } else {
                // set() can succeed before synchronize() fails. A retry may publish that exact
                // settled deletion, but must never delete a re-added credential or a sibling.
                guard stored == remaining, let stamp = removed[playlist.id], stamp > created else { return false }
            }
            guard let result = try io.list(), try JSONDecoder().decode([IPTVPlaylist].self, from: result) == remaining,
                  try io.removed() == expected, io.confirmedRead(slot, isCurrent)?.result == .missing,
                  removalPhase(playlist, owner: owner) == .revoked, isCurrent(), playlists == before else { return false }
            playlists = remaining
            _ = io.compare(receipt, nil, key, isCurrent)
            return true
        } catch { return false }
    }

    // MARK: Removal tombstones (last-writer-wins across devices)

    /// Required by the union-merge in `applySyncBlob`: without a tombstone, a peer still holding a playlist the
    /// user removed here would re-add it on the next pull (a resurrection, the mirror image of the loss this
    /// blob exists to fix). Mirrors `MediaServerStore`'s removal map exactly.
    private static func loadRemoved() -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: removedKey) as? [String: Double]) ?? [:]
    }

    /// The stored credentials for a slug, or nil when absent.
    func credentials(for slug: String) -> IPTVCredentials? {
        guard let s = Keychain.string(credAccount(slug)), let data = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(IPTVCredentials.self, from: data)
    }

    /// True when a playlist with this transportUrl is already recorded (so the UI can avoid duplicates).
    func contains(transportUrl: String) -> Bool {
        playlists.contains { $0.transportUrl == transportUrl }
    }

    /// Validate known credential fields without decoding/re-encoding away unknown siblings,
    /// numeric spelling or member order. Ordinary export keeps its compatibility read policy.
    private func credentialJSONStringForSync(_ slug: String) -> String? {
        let original: String?
        #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
        if let fixture = settlementFixtureIO {
            if case .value(let value) = fixture.credential(credAccount(slug)) { original = value }
            else { original = nil }
        } else { original = Keychain.string(credAccount(slug)) }
        #else
        original = Keychain.string(credAccount(slug))
        #endif
        guard let original, let bytes = original.data(using: .utf8),
              (try? OwnerHistoryExactJSON.Object(bytes)) != nil,
              (try? JSONDecoder().decode(IPTVCredentials.self, from: bytes)) != nil else { return nil }
        return original
    }

    // MARK: Sync blob (the account-encrypted `apiKeys` channel)

    /// The JSON string mirrored on the account `apiKeys` channel under `vortx.iptv`, or nil when there is
    /// nothing to sync (no playlists AND no tombstones).
    ///
    /// WHY THE CREDENTIALS RIDE THE DOC. The playlist METADATA lives in `UserDefaults`, so it already rides the
    /// `doc.settings` blob and comes back after a reinstall. The credentials are Keychain-only, and the Keychain
    /// is deliberately excluded from `SettingsBackup` (it serializes the `UserDefaults` domain only), so they do
    /// NOT come back: the playlist reappears in Settings but the app can no longer re-register or refresh it
    /// against the worker, and there is no path back except re-entering the Xtream login by hand. Mirroring them
    /// here is the same, already-established answer this app gives for every other Keychain-only secret that has
    /// to follow the account: the debrid keys, the Trakt / SIMKL tokens, and the media-server tokens all ride
    /// this exact channel for this exact reason. The doc is end-to-end encrypted under the account's data key,
    /// so the credentials are no more exposed than those are.
    ///
    /// UNAFFECTED: the ACCOUNT token itself stays Keychain-only and out of every backup. It is the key that
    /// opens this document, so it can never live inside it, and nothing here changes that.
    func syncBlob() -> String? {
        #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
        let removed: [String: Double]
        if let fixture = settlementFixtureIO {
            guard let value = try? fixture.removed() else { return nil }; removed = value
        } else { removed = Self.loadRemoved() }
        #else
        let removed = Self.loadRemoved()
        #endif
        guard !playlists.isEmpty || !removed.isEmpty else { return nil }
        var listJSON: [[String: Any]] = []
        for p in playlists {
            var obj: [String: Any] = [
                "id": p.id,
                "name": p.name,
                "kind": p.kind.rawValue,
                "transportUrl": p.transportUrl,
                "createdAt": p.createdAt.timeIntervalSince1970 * 1000,
            ]
            // The credential JSON is carried as an opaque string, so a future field added to IPTVCredentials
            // rides along without a blob-schema change and an older client passes it through untouched.
            if let original = credentialJSONStringForSync(p.id) {
                obj["cred"] = original
            }
            listJSON.append(obj)
        }
        let blob: [String: Any] = ["v": 1, "playlists": listJSON, "removed": removed]
        guard let data = try? JSONSerialization.data(withJSONObject: blob),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    /// Apply a pulled sync blob: union-merge playlists by slug, honor removal tombstones (a `removed` stamp
    /// newer than a playlist's `createdAt` deletes it locally), and write a synced credential to the Keychain
    /// ONLY when the local slot is empty (the Keychain stays the source of truth; the doc is a best-effort
    /// mirror). NEVER deletes a locally-added playlist the remote simply lacks (the same asymmetric read-merge
    /// as the debrid / media-server guards). Persists inline WITHOUT nudging sync, so applying a peer's blob
    /// cannot echo straight back up as a fresh push.
    ///
    /// `doc.settings` also carries the playlist array (it is a `UserDefaults` key), and `syncDown` applies that
    /// first; this union then merges on top, so the two channels converge on the strictly better answer rather
    /// than fighting. `MediaServerStore` has the identical overlap by design.
    func applySyncBlob(_ json: String) {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let remote = (root["playlists"] as? [[String: Any]]) ?? []
        let remoteRemoved = (root["removed"] as? [String: Double]) ?? [:]

        // Merge remote removal tombstones into the local map (keep the newest stamp per slug).
        var localRemoved = Self.loadRemoved()
        for (slug, stamp) in remoteRemoved where stamp > (localRemoved[slug] ?? 0) { localRemoved[slug] = stamp }

        var bySlug: [String: IPTVPlaylist] = Dictionary(playlists.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var didChange = false

        for obj in remote {
            guard let slug = obj["id"] as? String, !slug.isEmpty,
                  let name = obj["name"] as? String,
                  let kindRaw = obj["kind"] as? String, let kind = IPTVKind(rawValue: kindRaw),
                  let transportUrl = obj["transportUrl"] as? String, !transportUrl.isEmpty else { continue }
            let createdAt = (obj["createdAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            // A removal newer than this playlist's add wins: drop it and do not resurrect.
            if let stamp = localRemoved[slug], stamp > createdAt.timeIntervalSince1970 * 1000 {
                if bySlug[slug] != nil {
                    bySlug[slug] = nil
                    Keychain.set(nil, for: credAccount(slug))
                    didChange = true
                }
                continue
            }
            // Credentials: adopt into the Keychain only when the local slot is empty (Keychain authoritative).
            // This is the leg that makes a reinstalled device's restored playlists live again.
            if credentials(for: slug) == nil, let cred = obj["cred"] as? String, !cred.isEmpty {
                Keychain.set(cred, for: credAccount(slug))
            }
            let record = IPTVPlaylist(id: slug, name: name, kind: kind, transportUrl: transportUrl, createdAt: createdAt)
            if bySlug[slug] != record { bySlug[slug] = record; didChange = true }
        }

        // Persist the merged tombstones regardless (a pure tombstone pull still needs to stick).
        UserDefaults.standard.set(localRemoved, forKey: Self.removedKey)
        guard didChange else { return }
        playlists = bySlug.values.sorted { $0.createdAt > $1.createdAt }   // newest-first, mirroring add()
        persistList()
    }
    // MARK: - Source-bound received-provider settlement

    enum SyncSettlementRefusal: String, Sendable { case superseded, busy, malformed, credentialUnavailable, persistenceUnverified, publicationUnverified }
    struct SyncSettlementReceipt: Sendable {
        private let digest: Data
        private let operationID: UUID
        fileprivate init(source: String, operationID: UUID) {
            digest = AccountProviderSyncBlob.digest(source); self.operationID = operationID
        }
        func matches(source: String, operationID: UUID) -> Bool {
            self.operationID == operationID && digest == AccountProviderSyncBlob.digest(source)
        }
    }
    enum SyncSettlement: Sendable { case settled(SyncSettlementReceipt), refused(SyncSettlementRefusal) }
    struct SyncSettlementIO {
        var credential: (String) -> CredentialDurableReadResult
        var confirmedRead: (String, () -> Bool) -> KeychainFailureClosedStore.ConfirmedRead?
        var compare: (KeychainFailureClosedStore.ConfirmedRead, String?, String, () -> Bool) -> CredentialMutationResult
        var list: () throws -> Data?
        var removed: () throws -> [String: Double]
        var synchronize: () -> Bool
        var persist: (Data, [String: Double], () -> Bool) -> Bool
    }
    #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
    private var settlementFixtureIO: SyncSettlementIO?
    init(settlementFixtureIO: SyncSettlementIO, playlists: [IPTVPlaylist] = []) {
        self.settlementFixtureIO = settlementFixtureIO; self.playlists = playlists
    }
    #endif
    private func receivedSettlementIO() -> SyncSettlementIO {
        #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
        if let settlementFixtureIO { return settlementFixtureIO }
        #endif
        return .init(credential: { Keychain.confirmedString($0) },
            confirmedRead: { Keychain.confirmedRead($0, isCurrentOwner: $1) },
            compare: { Keychain.compareAndSetConfirmed($0, with: $1, for: $2, isCurrentOwner: $3) },
            list: { try AccountProviderSyncBlob.defaultsData(UserDefaults.standard.object(forKey: Self.defaultsKey)) },
            removed: { try AccountProviderSyncBlob.defaultsRemoved(UserDefaults.standard.object(forKey: Self.removedKey)) },
            synchronize: { UserDefaults.standard.synchronize() },
            persist: { bytes, removed, owns in
                guard owns() else { return false }
                UserDefaults.standard.set(removed, forKey: Self.removedKey)
                guard owns() else { return false }
                UserDefaults.standard.set(bytes, forKey: Self.defaultsKey)
                return owns() && UserDefaults.standard.synchronize()
            })
    }
    /// No network or Task is created. A settled receipt covers a checked local merge, not remote
    /// playlist reachability. Existing nonempty readable credentials remain locally authoritative.
    func applySyncBlobSettled(_ json: String, operationID: UUID,
                              isCurrent: @escaping () -> Bool) -> SyncSettlement {
        let owns: () -> Bool = { !Task.isCancelled && isCurrent() }
        guard owns() else { return .refused(.superseded) }
        guard CredentialPublicationOutbox.acquireBoundary() == .acquired else { return .refused(.busy) }
        defer { CredentialPublicationOutbox.endBoundary() }
        let io = receivedSettlementIO()
        var failureStage = SyncSettlementRefusal.malformed
        do {
            let root = try AccountProviderSyncBlob.root(json)
            let remote = try AccountProviderSyncBlob.rows(root, "playlists")
            let remoteRemoved = try AccountProviderSyncBlob.removed(root)
            failureStage = .persistenceUnverified
            guard owns(), io.synchronize(), owns() else { return .refused(.persistenceUnverified) }
            let originalData = try io.list(), originalRemoved = try io.removed()
            let original = try originalData.map { try JSONDecoder().decode([IPTVPlaylist].self, from: $0) } ?? []
            guard original == playlists, Set(original.map(\.id)).count == original.count,
                  original.allSatisfy({ AccountProviderSyncBlob.validDate($0.createdAt) }) else { return .refused(.persistenceUnverified) }
            var removed = originalRemoved
            for (id, stamp) in remoteRemoved where stamp > (removed[id] ?? 0) { removed[id] = stamp }
            var records = Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0) })
            // Each slot keeps its original actual read capability throughout planning. Coalesce a
            // delete followed by a newer remote re-add to one final CAS against that same read;
            // never fabricate a missing-state capability after a merely planned deletion.
            var actions: [String: (KeychainFailureClosedStore.ConfirmedRead, String?)] = [:]
            var actionOrder: [String] = []
            var observations: [String: KeychainFailureClosedStore.ConfirmedRead] = [:]
            var credentials: [String: CredentialDurableReadResult] = [:]
            // A tombstone-only source must retire older local records too. A newer local
            // re-add wins; no absent remote row is interpreted as deletion.
            for record in original {
                if let stamp = removed[record.id], stamp > record.createdAt.timeIntervalSince1970 * 1000 {
                    let slot = credAccount(record.id)
                    guard let observation = io.confirmedRead(slot, owns) else { return .refused(.credentialUnavailable) }
                    observations[slot] = observation
                    let prior = observation.result
                    if prior != .missing { actions[slot] = (observation, nil); actionOrder.append(slot) }
                    credentials[slot] = .missing; records.removeValue(forKey: record.id)
                }
            }
            var seen: Set<String> = []
            failureStage = .malformed
            for row in remote {
                let id = try AccountProviderSyncBlob.string(row, "id")
                guard !id.isEmpty, id.utf8.count <= 4096, !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      seen.insert(id).inserted, let kind = IPTVKind(rawValue: try AccountProviderSyncBlob.string(row, "kind")) else { return .refused(.malformed) }
                let name = try AccountProviderSyncBlob.string(row, "name")
                let url = try AccountProviderSyncBlob.string(row, "transportUrl")
                guard !url.isEmpty else { return .refused(.malformed) }
                let date = try AccountProviderSyncBlob.date(row, "createdAt")
                let incoming = try AccountProviderSyncBlob.optionalString(row, "cred")
                if let incoming, !incoming.isEmpty {
                    _ = try OwnerHistoryExactJSON.Object(Data(incoming.utf8))
                    _ = try JSONDecoder().decode(IPTVCredentials.self, from: Data(incoming.utf8))
                }
                let slot = credAccount(id)
                guard owns() else { return .refused(.superseded) }
                if let stamp = removed[id], stamp > date.timeIntervalSince1970 * 1000 { continue }
                let keepNewerLocal = records[id].map { $0.createdAt > date } ?? false
                if observations[slot] == nil {
                    guard let observation = io.confirmedRead(slot, owns) else { return .refused(.credentialUnavailable) }
                    observations[slot] = observation
                }
                guard let observation = observations[slot] else { return .refused(.credentialUnavailable) }
                let prior = credentials[slot] ?? observation.result
                let local = try AccountProviderSyncBlob.value(prior)
                if let local, !local.isEmpty {
                    // A malformed nonempty slot is unknown, not permission to replace it.
                    guard (try? OwnerHistoryExactJSON.Object(Data(local.utf8))) != nil,
                          (try? JSONDecoder().decode(IPTVCredentials.self, from: Data(local.utf8))) != nil else { return .refused(.credentialUnavailable) }
                }
                if keepNewerLocal { credentials[slot] = prior; continue }
                if (local ?? "").isEmpty, let incoming, !incoming.isEmpty {
                    if actions[slot] == nil { actionOrder.append(slot) }
                    actions[slot] = (observation, incoming); credentials[slot] = .value(incoming)
                } else { credentials[slot] = prior }
                records[id] = IPTVPlaylist(id: id, name: name, kind: kind, transportUrl: url, createdAt: date)
            }
            for slot in actionOrder {
                guard let (expected, value) = actions[slot] else { return .refused(.credentialUnavailable) }
                guard owns() else { return .refused(.superseded) }
                guard io.compare(expected, value, slot, owns) == .success,
                      AccountProviderSyncBlob.sameCredential((io.confirmedRead(slot, owns)?.result ?? .failure), value.map(CredentialDurableReadResult.value) ?? .missing) else { return .refused(.credentialUnavailable) }
            }
            for (slot, expected) in credentials {
                guard AccountProviderSyncBlob.sameCredential((io.confirmedRead(slot, owns)?.result ?? .failure), expected) else { return .refused(.credentialUnavailable) }
            }
            let next = records.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
            guard owns(), try io.list() == originalData, try io.removed() == originalRemoved else { return .refused(.persistenceUnverified) }
            failureStage = .persistenceUnverified
            let bytes = try JSONEncoder().encode(next)
            guard io.persist(bytes, removed, owns), owns(), try io.list() == bytes, try io.removed() == removed else { return .refused(.persistenceUnverified) }
            playlists = next
            guard owns(), playlists == next else { return .refused(.publicationUnverified) }
            for (slot, expected) in credentials {
                guard AccountProviderSyncBlob.sameCredential((io.confirmedRead(slot, owns)?.result ?? .failure), expected) else { return .refused(.credentialUnavailable) }
            }
            guard owns(), try io.list() == bytes, try io.removed() == removed else { return .refused(.persistenceUnverified) }
            return .settled(.init(source: json, operationID: operationID))
        } catch { return .refused(owns() ? failureStage : .superseded) }
    }

}
