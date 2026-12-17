import SwiftUI
import CryptoKit

/// Keep each authenticated account's private metadata and credentials separate.
/// The former unowned defaults and Keychain entries stay untouched. Seeing them
/// on disk never proves ownership, even after a cold start or backup restore.

// MARK: - Value types

/// The non-secret, syncable metadata for one connected media server. `id` is the stable server identity used
/// for the Keychain token account, the source group id, and the sync merge key. The token itself is NOT here.
struct MediaServerRecord: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String              // user-facing display name ("Living Room Plex")
    let kind: MediaServerKind
    var urls: [String]            // ordered connection candidates (Plex returns several; JF/Emby have one)
    var userId: String            // Jellyfin/Emby user id (Plex: account id or empty)
    var machineId: String?        // Plex machineIdentifier / Jellyfin-Emby server id, for identity/dedup
    var addedAt: Date
    var needsReauth: Bool         // set when a provider reports expired credentials; surfaced as a settings badge, never blocking

    init(id: UUID = UUID(), name: String, kind: MediaServerKind, urls: [String], userId: String,
         machineId: String? = nil, addedAt: Date = Date(), needsReauth: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.urls = urls
        self.userId = userId
        self.machineId = machineId
        self.addedAt = addedAt
        self.needsReauth = needsReauth
    }
}

/// `MediaServerKind` is a plain String enum in the groundwork; make it Codable here (via the raw value) so the
/// record persists and syncs without touching the resolver file. An empty conformance is enough for a
/// raw-value enum: the synthesized `Codable` round-trips through the rawValue string.
extension MediaServerKind: Codable {}

// MARK: - Store

/// The user's connected media servers. The observable list and every read-modify-write transaction share
/// the main actor with their UI and sync-apply callers. Stateless credential/defaults readers remain
/// nonisolated so auth workers and encrypted sync serialization never need a UI-executor hop.
@MainActor
final class MediaServerStore: ObservableObject {
    private static var installed: MediaServerStore?
    static var shared: MediaServerStore {
        let registry = CredentialScopeRegistry.shared
        let capture = registry.capture()
        let admitted = registry.isMigrationEligible(capture)
        if let installed, installed.owner == capture, installed.admitted == admitted { return installed }
        installed?.forgetWatchGrants()
        let next = MediaServerStore(owner: capture, admitted: admitted)
        installed = next
        return next
    }

    private nonisolated let owner: CredentialScopeRegistry.Capture
    private nonisolated let admitted: Bool
    nonisolated var isCurrent: Bool { admitted && CredentialScopeRegistry.shared.isMigrationEligible(owner) }

    @Published private var rows: [MediaServerRecord] = []
    private(set) var servers: [MediaServerRecord] {
        get { isCurrent ? rows : [] }
        set { rows = newValue }
    }
    private nonisolated static let deviceIdKey = "vortx.mediaserver.deviceId"
    private nonisolated static let plexClientKey = "vortx.mediaserver.plexClientId"
    private nonisolated var prefix: String { "vortx.mediaServers.scoped.\(owner.namespace)." }
    nonisolated var listKey: String { prefix + "list" }
    private nonisolated var removedKey: String { prefix + "removed" }
    private nonisolated var syncLoginsKey: String { prefix + "syncLogins" }
    private nonisolated var plexAccountTokenAccount: String { prefix + "plexAccount.token" }

    /// Length-prefixed bytes distinguish a missing machine id from an empty one
    /// and pin the whole ordered origin list, including base paths and ports.
    nonisolated static func tokenAccount(_ record: MediaServerRecord, namespace: String) -> String {
        var material = Data()
        let fields = [namespace, record.id.uuidString, record.kind.rawValue, record.userId,
                      record.machineId == nil ? "absent" : "present", record.machineId ?? ""] + record.urls
        for field in fields {
            material.append(contentsOf: "\(field.utf8.count):".utf8)
            material.append(contentsOf: field.utf8)
        }
        let identity = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        return "vortx.mediaserver.bound.\(identity).token"
    }

    private nonisolated func tokenAccount(_ record: MediaServerRecord) -> String {
        Self.tokenAccount(record, namespace: owner.namespace)
    }

    // Device consent is separate from the portable server list and the sync-logins preference.
    private var watchPrefix: String { "vortx.device.jellyfin.watch.\(owner.namespace)." }

    func watchKey(_ record: MediaServerRecord, profile: UUID) -> String? {
        guard record.kind == .jellyfin, !record.needsReauth, !record.userId.isEmpty,
              let address = record.urls.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              URL(string: address)?.scheme?.lowercased() == "https",
              servers.contains(record) else { return nil }
        let scope = Self.tokenAccount(record, namespace: owner.namespace + ":" + profile.uuidString)
        return watchPrefix + record.id.uuidString + "." + scope
    }

    private func forgetWatchGrants(_ id: UUID? = nil) {
        #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
        if settlementFixtureIO != nil { return }
        #endif
        let prefix = watchPrefix + (id.map { $0.uuidString + "." } ?? "")
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }

    private init(owner: CredentialScopeRegistry.Capture, admitted: Bool) {
        self.owner = owner
        self.admitted = admitted
        if isCurrent { rows = loadRecords() }
        reloadCoordinator()
    }

    // MARK: Stable install identifiers (device id + Plex client id)

    /// A stable per-install id used as the Jellyfin/Emby `DeviceId` and the Plex `X-Plex-Client-Identifier`.
    /// Persisted so a Plex token (which is anchored to the client identifier) survives relaunches.
    nonisolated static var deviceId: String {
        if let s = UserDefaults.standard.string(forKey: deviceIdKey), !s.isEmpty { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: deviceIdKey)
        return s
    }

    /// The Plex client identifier. Kept distinct from `deviceId` so it can be rotated independently if a Plex
    /// token is ever revoked, and because it anchors the account token across discovery re-runs.
    nonisolated static var plexClientIdentifier: String {
        if let s = UserDefaults.standard.string(forKey: plexClientKey), !s.isEmpty { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: plexClientKey)
        return s
    }

    // MARK: Sync-logins toggle

    /// Whether server tokens ride the account sync channel (default ON). When OFF, the sync blob carries the
    /// server metadata but not its token, so a peer device shows the server as `needsReauth` and re-links.
    nonisolated var syncLogins: Bool {
        get { isCurrent && (UserDefaults.standard.object(forKey: syncLoginsKey) as? Bool ?? true) }
        set { guard isCurrent else { return }; UserDefaults.standard.set(newValue, forKey: syncLoginsKey); nudgeSync() }
    }

    // Artwork affects Home only. Changing it must not retire a playing file or sync to other devices.
    @Published private(set) var homePosterRevision = UUID()
    var showHomePosters: Bool {
        get { isCurrent && (UserDefaults.standard.object(forKey: prefix + "homePosters") as? Bool ?? true) }
        set {
            guard isCurrent, newValue != showHomePosters else { return }
            UserDefaults.standard.set(newValue, forKey: prefix + "homePosters")
            homePosterRevision = UUID()
        }
    }

    // MARK: Token access (Keychain)

    /// The access token for a server, or nil when absent (a synced-without-token server, or one that needs
    /// re-auth). Keychain-only, never UserDefaults.
    func token(for id: UUID) -> String? {
        guard let record = servers.first(where: { $0.id == id }) else { return nil }
        return token(for: record)
    }

    private nonisolated func token(for record: MediaServerRecord) -> String? {
        guard isCurrent, !record.needsReauth,
              case .value(let value) = Keychain.confirmedString(tokenAccount(record)), isCurrent else { return nil }
        return value
    }

    // MARK: Mutations

    /// Record a freshly-connected server: stash its token in the Keychain, clear any old removal tombstone for
    /// this id, prepend the metadata, persist, rebuild the coordinator, and nudge sync. Idempotent by id.
    @discardableResult
    func add(_ record: MediaServerRecord, token: String, plexAccountToken: String? = nil) -> Bool {
        guard isCurrent, !record.needsReauth, !token.isEmpty,
              CredentialPublicationOutbox.acquireBoundary() == .acquired else { return false }
        defer { CredentialPublicationOutbox.endBoundary() }
        guard isCurrent, Keychain.set(token, for: tokenAccount(record)) == .success,
              self.token(for: record)?.utf8.elementsEqual(token.utf8) == true else { return false }
        if let plexAccountToken, !plexAccountToken.isEmpty {
            guard Keychain.set(plexAccountToken, for: plexAccountTokenAccount) == .success,
                  case .value(let stored) = Keychain.confirmedString(plexAccountTokenAccount),
                  stored.utf8.elementsEqual(plexAccountToken.utf8), isCurrent else { return false }
        }
        if record.kind == .jellyfin { forgetWatchGrants(record.id) }
        clearRemovedTombstone(record.id)
        var next = servers.filter { $0.id != record.id }
        next.insert(record, at: 0)
        servers = next
        save()
        return isCurrent && loadRecords() == next
    }

    /// Forget a server locally: drop its Keychain token, remove the metadata, stamp a removal tombstone (so a
    /// peer device drops it too), persist, rebuild the coordinator, nudge sync.
    func remove(id: UUID) {
        guard let record = servers.first(where: { $0.id == id }),
              Keychain.set(nil, for: tokenAccount(record)) == .success, isCurrent else { return }
        if record.kind == .jellyfin { forgetWatchGrants(id) }
        servers.removeAll { $0.id == id }
        stampRemovedTombstone(id)
        save()
    }

    /// Mark a server as needing re-auth (a provider 401). Surfaced as a settings badge and a source-group
    /// notice; never blocks the other servers. No-op if already flagged or unknown.
    func markNeedsReauth(id: UUID) {
        guard let idx = servers.firstIndex(where: { $0.id == id }), !servers[idx].needsReauth else { return }
        if servers[idx].kind == .jellyfin { forgetWatchGrants(id) }
        servers[idx].needsReauth = true
        save(rotateGrants: false)
    }

    /// Rename a server (display name), persist, nudge sync.
    func rename(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = servers.firstIndex(where: { $0.id == id }), servers[idx].name != trimmed else { return }
        servers[idx].name = trimmed
        save()
    }

    // MARK: Coordinator configs

    /// Build the resolver configs for the coordinator from the currently-connected servers that hold a token.
    /// A server with no local token (synced-without-token / needs re-auth) is skipped so it never fires a
    /// doomed request. One config per usable connection URL is NOT built here (the provider owns URL
    /// ordering); the primary URL is passed and the provider tries it.
    func configs() -> [MediaServerConfig] {
        servers.compactMap { record in
            guard !record.needsReauth, let tok = token(for: record.id), !tok.isEmpty, let base = record.urls.first else { return nil }
            return MediaServerConfig(kind: record.kind, baseURL: base, apiKey: tok, userId: record.userId,
                                     id: record.id, displayName: record.name, urls: record.urls)
        }
    }

    /// Rebuild the coordinator's providers from the current servers. Hops to the main actor because the
    /// coordinator is `@MainActor` (mirrors `DebridKeys.setKey` -> `DebridCoordinator.reload`).
    private var coordinatorReloadGeneration = UUID()
    private(set) var grantRevision = UUID()
    private var coordinatorReloadTask: Task<Void, Never>?
    private func reloadCoordinator(rotateGrants: Bool = true) {
        if rotateGrants { grantRevision = UUID() }
        let built = configs(), generation = UUID()
        coordinatorReloadGeneration = generation
        coordinatorReloadTask = Task { @MainActor [weak self] in
            guard let self, self.isCurrent, self.coordinatorReloadGeneration == generation else { return }
            MediaServerCoordinator.shared.reload(configs: built)
        }
    }

    // MARK: Persistence

    /// Generic settings cannot supply credentials or replace private server
    /// partitions. Re-read only this established account's persisted records.
    func reloadFromDefaults() {
        guard isCurrent else { return }
        let saved = loadRecords()
        guard servers != saved else { return }
        for old in servers where !saved.contains(old) { forgetWatchGrants(old.id) }
        servers = saved
        reloadCoordinator()
    }

    private func save(rotateGrants: Bool = true) {
        guard isCurrent else { return }
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: self.listKey)
        }
        reloadCoordinator(rotateGrants: rotateGrants)
        nudgeSync()
    }

    /// Nudge the E2E sync without making the nonisolated persisted-settings setter a UI dependency.
    /// This task carries no mutable list or credentials into the main-actor request.
    private nonisolated func nudgeSync() {
        Task { @MainActor in if self.isCurrent { VortXSyncManager.shared.requestSyncSoon() } }
    }

    private nonisolated func loadRecords() -> [MediaServerRecord] {
        guard let data = UserDefaults.standard.data(forKey: listKey),
              let decoded = try? JSONDecoder().decode([MediaServerRecord].self, from: data) else { return [] }
        return decoded
    }

    // MARK: Removal tombstones (last-writer-wins across devices)

    private nonisolated func loadRemoved() -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: removedKey) as? [String: Double]) ?? [:]
    }
    private func stampRemovedTombstone(_ id: UUID) {
        var map = loadRemoved()
        map[id.uuidString] = Date().timeIntervalSince1970 * 1000
        UserDefaults.standard.set(map, forKey: self.removedKey)
    }
    private func clearRemovedTombstone(_ id: UUID) {
        var map = loadRemoved()
        guard map[id.uuidString] != nil else { return }
        map.removeValue(forKey: id.uuidString)
        UserDefaults.standard.set(map, forKey: self.removedKey)
    }

    // MARK: Sync blob (section 9 of the plan)

    /// The JSON string mirrored on the account `apiKeys` channel under `vortx.mediaServers`, or nil when there
    /// is nothing to sync (no servers AND no tombstones). Reads from UserDefaults + Keychain directly (both
    /// thread-safe) so it is safe to call from the sync push path off the main actor without racing @Published.
    /// The token is included per server ONLY when the sync-logins toggle is ON.
    nonisolated func syncBlob() -> String? {
        guard isCurrent else { return nil }
        let records = loadRecords()
        let removed = loadRemoved()
        guard !records.isEmpty || !removed.isEmpty else { return nil }
        let includeTokens = syncLogins
        var serversJSON: [[String: Any]] = []
        for r in records {
            var obj: [String: Any] = [
                "id": r.id.uuidString,
                "kind": r.kind.rawValue,
                "name": r.name,
                "urls": r.urls,
                "userId": r.userId,
                "addedAt": r.addedAt.timeIntervalSince1970 * 1000,
            ]
            if let m = r.machineId { obj["machineId"] = m }
            if includeTokens, let tok = token(for: r), !tok.isEmpty { obj["token"] = tok }
            serversJSON.append(obj)
        }
        let blob: [String: Any] = ["v": 1, "servers": serversJSON, "removed": removed]
        guard let data = try? JSONSerialization.data(withJSONObject: blob),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return isCurrent ? s : nil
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
    /// Explicit effects for the actual algorithm's disposable fixture. Production always constructs
    /// the real Keychain/defaults/coordinator adapter; the alternate initializer is test-flag-only.
    struct SyncSettlementIO {
        var credential: (String) -> CredentialDurableReadResult
        var confirmedRead: (String, () -> Bool) -> KeychainFailureClosedStore.ConfirmedRead?
        var compare: (KeychainFailureClosedStore.ConfirmedRead, String?, String, () -> Bool) -> CredentialMutationResult
        var list: () throws -> Data?
        var removed: () throws -> [String: Double]
        var synchronize: () -> Bool
        var persist: (Data, [String: Double], () -> Bool) -> Bool
        var coordinator: ([MediaServerConfig]) -> Bool
    }
    #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
    private var settlementFixtureIO: SyncSettlementIO?
    init(settlementFixtureIO: SyncSettlementIO, servers: [MediaServerRecord] = []) {
        self.owner = CredentialScopeRegistry.shared.capture()
        self.admitted = CredentialScopeRegistry.shared.isMigrationEligible(owner)
        self.settlementFixtureIO = settlementFixtureIO; self.rows = servers
    }
    func fixtureQueueLegacyCoordinatorReload() { reloadCoordinator() }
    func fixtureDrainLegacyCoordinatorReload() async { await coordinatorReloadTask?.value }
    #endif
    private func receivedSettlementIO() -> SyncSettlementIO {
        #if ACCOUNT_PROVIDER_SETTLEMENT_TESTING
        if let settlementFixtureIO { return settlementFixtureIO }
        #endif
        return .init(credential: { Keychain.confirmedString($0) },
            confirmedRead: { Keychain.confirmedRead($0, isCurrentOwner: $1) },
            compare: { Keychain.compareAndSetConfirmed($0, with: $1, for: $2, isCurrentOwner: $3) },
            list: { try AccountProviderSyncBlob.defaultsData(UserDefaults.standard.object(forKey: self.listKey)) },
            removed: { try AccountProviderSyncBlob.defaultsRemoved(UserDefaults.standard.object(forKey: self.removedKey)) },
            synchronize: { UserDefaults.standard.synchronize() },
            persist: { bytes, removed, owns in
                guard owns() else { return false }
                UserDefaults.standard.set(removed, forKey: self.removedKey)
                guard owns() else { return false }
                UserDefaults.standard.set(bytes, forKey: self.listKey)
                return owns() && UserDefaults.standard.synchronize()
            }, coordinator: { configs in
                MediaServerCoordinator.shared.reload(configs: configs)
                return MediaServerCoordinator.shared.matchesInstalledConfiguration(configs)
            })
    }
    /// Synchronous MainActor apply, genuinely finished before return. The caller retains the original
    /// receive UUID and checks account/key/epoch/cancellation in isCurrent before every effect. The
    /// publication boundary prevents owner rebinding inside secure/defaults callbacks; it never waits.
    func applySyncBlobSettled(_ json: String, operationID: UUID,
                              isCurrent: @escaping () -> Bool) -> SyncSettlement {
        let owns: () -> Bool = { !Task.isCancelled && self.isCurrent && isCurrent() }
        guard owns() else { return .refused(.superseded) }
        guard CredentialPublicationOutbox.acquireBoundary() == .acquired else { return .refused(.busy) }
        defer { CredentialPublicationOutbox.endBoundary() }
        let io = receivedSettlementIO()
        var failureStage = SyncSettlementRefusal.malformed
        do {
            let root = try AccountProviderSyncBlob.root(json)
            let remote = try AccountProviderSyncBlob.rows(root, "servers")
            let remoteRemoved = try AccountProviderSyncBlob.removed(root)
            failureStage = .persistenceUnverified
            guard owns(), io.synchronize(), owns() else { return .refused(.persistenceUnverified) }
            let originalData = try io.list(), originalRemoved = try io.removed()
            let original = try originalData.map { try JSONDecoder().decode([MediaServerRecord].self, from: $0) } ?? []
            guard original == servers, Set(original.map(\.id)).count == original.count,
                  original.allSatisfy({ AccountProviderSyncBlob.validDate($0.addedAt) }) else { return .refused(.persistenceUnverified) }
            var removed = originalRemoved
            for (id, stamp) in remoteRemoved where stamp > (removed[id] ?? 0) { removed[id] = stamp }
            let effectiveRemoved = removed.reduce(into: [UUID: Double]()) { result, entry in
                if let id = UUID(uuidString: entry.key), entry.value > (result[id] ?? -Double.infinity) { result[id] = entry.value }
            }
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
                if let stamp = effectiveRemoved[record.id], stamp > record.addedAt.timeIntervalSince1970 * 1000 {
                    let slot = tokenAccount(record)
                    guard let observation = io.confirmedRead(slot, owns) else { return .refused(.credentialUnavailable) }
                    observations[slot] = observation
                    let prior = observation.result
                    if prior != .missing { actions[slot] = (observation, nil); actionOrder.append(slot) }
                    credentials[slot] = .missing; records.removeValue(forKey: record.id)
                }
            }
            var seen: Set<UUID> = []
            failureStage = .malformed
            for row in remote {
                let idText = try AccountProviderSyncBlob.string(row, "id")
                guard let id = UUID(uuidString: idText), seen.insert(id).inserted,
                      let kind = MediaServerKind(rawValue: try AccountProviderSyncBlob.string(row, "kind")),
                      let urlsRaw = row["urls"] else { return .refused(.malformed) }
                let urls = try JSONDecoder().decode([String].self, from: urlsRaw)
                let name = try AccountProviderSyncBlob.string(row, "name")
                let date = try AccountProviderSyncBlob.date(row, "addedAt")
                let user = try AccountProviderSyncBlob.string(row, "userId", default: "")
                let machine = try AccountProviderSyncBlob.optionalString(row, "machineId")
                let incomingToken = try AccountProviderSyncBlob.optionalString(row, "token")
                var incoming = MediaServerRecord(id: id, name: name, kind: kind, urls: urls, userId: user,
                                                 machineId: machine, addedAt: date)
                let slot = tokenAccount(incoming)
                guard owns() else { return .refused(.superseded) }
                if let stamp = effectiveRemoved[id], stamp > date.timeIntervalSince1970 * 1000 { continue }
                if let local = records[id], local.addedAt > date { continue }
                if observations[slot] == nil {
                    guard let observation = io.confirmedRead(slot, owns) else { return .refused(.credentialUnavailable) }
                    observations[slot] = observation
                }
                guard let observation = observations[slot] else { return .refused(.credentialUnavailable) }
                let prior = credentials[slot] ?? observation.result
                var accepted = try AccountProviderSyncBlob.value(prior)
                // A metadata-only restore can gain its first verified login. Only
                // preserve an earlier denial for a credential we already held.
                let hadCredential = !(accepted ?? "").isEmpty
                if !hadCredential, let incomingToken, !incomingToken.isEmpty {
                    if actions[slot] == nil { actionOrder.append(slot) }
                    actions[slot] = (observation, incomingToken); accepted = incomingToken
                    credentials[slot] = .value(incomingToken)
                } else { credentials[slot] = prior }
                incoming.needsReauth = (accepted ?? "").isEmpty ||
                    (hadCredential && records[id]?.needsReauth == true && records[id].map(tokenAccount) == slot)
                records[id] = incoming
            }
            // Parsing/planning finished before the first credential mutation. A lost local compare
            // refuses instead of overwriting; completed earlier effects are not rolled back blindly.
            for slot in actionOrder {
                guard let (expected, value) = actions[slot] else { return .refused(.credentialUnavailable) }
                guard owns() else { return .refused(.superseded) }
                guard io.compare(expected, value, slot, owns) == .success,
                      AccountProviderSyncBlob.sameCredential((io.confirmedRead(slot, owns)?.result ?? .failure), value.map(CredentialDurableReadResult.value) ?? .missing)
                else { return .refused(.credentialUnavailable) }
            }
            let next = records.values.sorted { $0.addedAt == $1.addedAt ? $0.id.uuidString < $1.id.uuidString : $0.addedAt > $1.addedAt }
            var configs: [MediaServerConfig] = []
            for record in next {
                let slot = tokenAccount(record), actual = (io.confirmedRead(tokenAccount(record), owns)?.result ?? .failure)
                guard actual != .failure else { return .refused(.credentialUnavailable) }
                if let expected = credentials[slot], !AccountProviderSyncBlob.sameCredential(actual, expected) { return .refused(.credentialUnavailable) }
                credentials[slot] = actual
                if !record.needsReauth, let token = try AccountProviderSyncBlob.value(actual), !token.isEmpty, let base = record.urls.first {
                    configs.append(.init(kind: record.kind, baseURL: base, apiKey: token, userId: record.userId,
                        id: record.id, displayName: record.name, urls: record.urls))
                }
            }
            guard owns(), try io.list() == originalData, try io.removed() == originalRemoved else { return .refused(.persistenceUnverified) }
            failureStage = .persistenceUnverified
            let bytes = try JSONEncoder().encode(next)
            guard io.persist(bytes, removed, owns), owns(), try io.list() == bytes, try io.removed() == removed else { return .refused(.persistenceUnverified) }
            for old in servers where old.kind == .jellyfin {
                let slot = tokenAccount(old)
                if actions[slot] != nil || !next.contains(where: { !$0.needsReauth && tokenAccount($0) == slot }) {
                    forgetWatchGrants(old.id)
                }
            }
            if !actions.isEmpty || next != servers { grantRevision = UUID() }
            coordinatorReloadGeneration = UUID() // Retire older queued coordinator projections.
            servers = next
            guard owns(), servers == next, io.coordinator(configs), owns() else { return .refused(.publicationUnverified) }
            for (slot, expected) in credentials {
                guard AccountProviderSyncBlob.sameCredential((io.confirmedRead(slot, owns)?.result ?? .failure), expected) else { return .refused(.credentialUnavailable) }
            }
            guard owns(), try io.list() == bytes, try io.removed() == removed, servers == next else { return .refused(.persistenceUnverified) }
            return .settled(.init(source: json, operationID: operationID))
        } catch { return .refused(owns() ? failureStage : .superseded) }
    }

}
