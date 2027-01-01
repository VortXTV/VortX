import Foundation
import CryptoKit
import Darwin
import os

/// An on-demand choice can only narrow the current registry to one installation.
/// Never accept a transport from navigation or substitute another installation.
enum VortxOnDemandProvider {
    static func select(_ choice: VortxJSON, request: VortxResourceRequest, stream: VortxResourceRequest?,
                       live: VortxJSON?, registry: [VortxResourceAddon]) -> VortxResourceAddon? {
        guard live == nil, case .string(let token) = choice, token.utf8.count == 64,
              request.resource == .meta, request.type == "movie" || request.type == "series",
              !request.id.isEmpty, request.extra.isEmpty else { return nil }
        if let stream {
            guard stream.resource == .stream, stream.type == request.type,
                  !stream.id.isEmpty, stream.extra.isEmpty else { return nil }
        }
        let matches = registry.filter {
            SHA256.hash(data: Data($0.transportUrl.utf8)).map { String(format: "%02x", $0) }.joined() == token
        }
        guard matches.count == 1, let selected = matches.first else { return nil }
        return selected
    }

    static func unclaimed(_ id: String, saved: VortxJSON?, playback: VortxJSON?) -> Bool {
        guard saved == nil, let playback, let current = playback["continueWatching"]?.array,
              case .object(let resume) = playback["resumeById"], case .object(let watched) = playback["watchedVideoIdsByTitle"],
              resume[id] == nil, watched[id] == nil else { return false }
        return current.allSatisfy { row in
            guard let title = row["metaId"]?.stringValue else { return false }
            return title != id && row["videoId"] != .string(id)
        }
    }
}

/// Detail membership is independent of the Library screen's type/sort/watched filters. Build this value
/// once from the complete acknowledged projection, then overlay metadata without scanning history again.
struct VortxLibraryMembership: Sendable {
    struct EpisodePosition: Sendable {
        let videoId: String
        let timeOffsetMs: Double
        let durationMs: Double
        var progress: Double { durationMs > 0 ? min(max(timeOffsetMs / durationMs, 0), 1) : 0 }
    }
    private struct Title: Hashable, Sendable { let id: String; let type: String }
    private let savedByID: [String: VortxJSON]
    private let positions: [Title: EpisodePosition]

    init(_ projected: [VortxJSON] = [], playback: VortxJSON? = nil) {
        var saved: [String: VortxJSON] = [:]
        for row in projected {
            guard row["previouslyWatched"] != .bool(true), case .string(let id) = row["_id"],
                  saved[id] == nil else { continue }
            saved[id] = row
        }
        savedByID = saved

        // A started but unsaved series has a resume position, never saved membership.
        // Keep the engine's first selected unit, independent of the visible Library filter.
        var current: [Title: EpisodePosition] = [:]
        for row in playback?["continueWatching"]?.array ?? [] {
            guard case .string(let id)? = row["metaId"], !id.isEmpty,
                  case .string(let type)? = row["type"], !type.isEmpty,
                  case .string(let video)? = row["videoId"], !video.isEmpty,
                  playback?["resumeById"]?[video] != .null,
                  let offset = row["offsetMs"]?.projectedUInt64, offset > 0,
                  let duration = row["durationMs"]?.projectedUInt64 else { continue }
            let title = Title(id: id, type: type)
            if current[title] == nil {
                current[title] = EpisodePosition(videoId: video, timeOffsetMs: Double(offset), durationMs: Double(duration))
            }
        }
        positions = current
    }

    func item(for id: String) -> VortxJSON? { savedByID[id] }
    func episodePosition(id: String, type: String) -> EpisodePosition? { positions[Title(id: id, type: type)] }
}

/// One recursive transaction boundary for both the facade and its FIFO admission helper.
/// Checked Sendable: both stored locks are immutable imported synchronization primitives;
/// every mutable owner/depth/queue value lives in the unfair lock's checked Sendable State.
final class VortxNativeFacadeLock: NSLocking, Sendable {
    private struct State: Sendable {
        var owner: UInt64?
        var depth = 0
        var pending: [@Sendable () -> Void] = []
    }
    private let underlying = NSRecursiveLock()
    private let storage = OSAllocatedUnfairLock(initialState: State())

    func lock() {
        underlying.lock()
        let thread = UInt64(pthread_mach_thread_np(pthread_self()))
        storage.withLock { state in
            precondition(state.owner == nil || state.owner == thread)
            state.owner = thread; state.depth += 1
        }
    }
    func unlock() {
        let thread = UInt64(pthread_mach_thread_np(pthread_self()))
        let ready = storage.withLock { state -> [@Sendable () -> Void] in
            precondition(state.owner == thread && state.depth > 0)
            state.depth -= 1
            guard state.depth == 0 else { return [] }
            state.owner = nil
            var ready: [@Sendable () -> Void] = []
            swap(&ready, &state.pending)
            return ready
        }
        underlying.unlock()
        // Swap retains the entire batch before releasing F. Neither queue reset nor an
        // element's final capture destruction can call external code while F is held.
        withExtendedLifetime(ready) {
            for delivery in ready { delivery() }
        }
    }
    func withLock<Result>(_ operation: () throws -> Result) rethrows -> Result {
        lock(); defer { unlock() }
        return try operation()
    }
    func afterOutermostUnlock(_ delivery: @escaping @Sendable () -> Void) {
        withLock { storage.withLock { $0.pending.append(delivery) } }
    }
}

/// Original Bridge installation/request stamps checked in the same Facade transaction
/// as metadata insertion. Retiring either stamp never calls the Facade under this lock.
final class VortxNativeMetadataAdmissionFence: Sendable {
    struct Stamp: Sendable {
        let installation: UUID
        let request: UUID
    }
    private struct State: Sendable {
        var installation = UUID()
        var request = UUID()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func captureInstallation() -> UUID { state.withLock { $0.installation } }
    func retireInstallation() { state.withLock { $0.installation = UUID() } }
    func replaceRequest(_ request: UUID) { state.withLock { $0.request = request } }
    fileprivate func withCurrent<Result: Sendable>(_ stamp: Stamp,
        _ operation: @Sendable () -> Result) -> Result? {
        state.withLock { state in
            guard state.installation == stamp.installation, state.request == stamp.request else { return nil }
            // Only local metadata insertion runs here. Cancellation and callbacks
            // are staged until the outer Facade transaction has released both locks.
            return operation()
        }
    }
}

/// Compatibility entry point for CoreBridge's existing Load/Unload wire. It never initializes or
/// calls Stremio. Unsupported actions return false and record a non-sensitive diagnostic code.
/// Account migration/key acquisition remain explicit prerequisites to constructing the session.
final class VortxNativeCoreFacade: @unchecked Sendable {
    /// Immutable presentation input captured by the ORIGINAL publishing transaction.
    /// `fields` retains control markers; `values` never includes their private carriers.
    struct ChangeReceipt: Sendable {
        let sourceID: UUID
        let fields: [String]
        let values: [String: VortxJSON]
        let sequence: UInt64
        let accountGeneration: UUID
        let profileGeneration: UUID
        let registryGeneration: UUID
        let profileID: String
        /// Selection lifetime, preserved across range/page tasks for that same selection.
        let resources: [String: UUID]
        /// Last task that ACTUALLY published each retained resource value, not latest scheduled.
        let resourceValues: [String: UUID]
        fileprivate init(sourceID: UUID, fields: [String], values: [String: VortxJSON], sequence: UInt64,
                         accountGeneration: UUID, profileGeneration: UUID, registryGeneration: UUID,
                         profileID: String, resources: [String: UUID], resourceValues: [String: UUID]) {
            self.sourceID = sourceID; self.fields = fields; self.values = values; self.sequence = sequence
            self.accountGeneration = accountGeneration; self.profileGeneration = profileGeneration
            self.registryGeneration = registryGeneration; self.profileID = profileID
            self.resources = resources; self.resourceValues = resourceValues
        }
    }
    /// Data-free receipt for one actually changed, acknowledged native host-preference carrier.
    /// It deliberately carries no field values or serialized profile/account content.
    struct HostChangeReceipt: Equatable, Sendable {
        let sourceID: UUID
        let sequence: UInt64
        let accountGeneration: UUID
        let profileGeneration: UUID
        let registryGeneration: UUID
        let profileID: String
        fileprivate init(_ change: ChangeReceipt) {
            sourceID = change.sourceID; sequence = change.sequence
            accountGeneration = change.accountGeneration; profileGeneration = change.profileGeneration
            registryGeneration = change.registryGeneration; profileID = change.profileID
        }
    }
    /// Original callback origin, captured before delivery or any executor hop.
    /// The source reference is historical identity, not fresh admission authority.
    struct SourceEvent: Sendable {
        enum Kind: Sendable {
            case changed(legacyFields: [String], receipt: ChangeReceipt?)
            case hostCarrierChanged(HostChangeReceipt)
            case mutationAccepted
            case progressAccepted
            case progressSaveNoticeChanged
        }
        let producer: VortxNativeCoreFacade
        let sourceID: UUID
        let kind: Kind
        fileprivate init(producer: VortxNativeCoreFacade, kind: Kind) {
            self.producer = producer
            self.sourceID = producer.sourceID
            self.kind = kind
        }
    }

    let sourceID = UUID()
    private static let presentationFields: Set<String> = ["ctx", "addon_management", "board", "search", "discover",
        "library", "meta_details", "local_search", "continue_watching_preview"]
    private var changeSequence: UInt64 = 0
    private var latestChangeSequence: [String: UInt64] = [:]
    private var resourceSelections: [String: UUID] = [:]
    private var resourceValueTasks: [String: UUID] = [:]
    struct RegistryBinding: Equatable, Sendable { let scope: VortxAccountScope; let profileID: String; let generation: UUID }
    struct WatchlistBinding: Equatable, Sendable {
        let scope: VortxAccountScope
        let profileID: String
        let accountGeneration: UUID
        let profileGeneration: UUID
    }
    private let session: VortxNativeSession
    private var registry: [VortxResourceAddon]
    private var registryGeneration = UUID()
    private var registrySnapshot: [VortxResourceAddon] { lock.withLock { registry } }
    // Dispatch admission is one synchronous transaction, including nested begin/enqueue helpers.
    // This prevents a profile change/rebind from slipping between a UI identity read and enqueue.
    private let lock: VortxNativeFacadeLock
    private let mutationFIFO: VortxNativeFIFOAdmission
    private var values: [String: VortxJSON] = [:]
    // Acknowledged together with values by the original Session/FIFO publication. Never
    // reconstructed from native_host_preferences's disposable presentation dictionary.
    private var rawHostRegisters: [String: [String: VortxRawHostRegister]] = [:]
    private var rawHostDocumentData: Data? = nil
    // Replaced with acknowledged state under lock, never with a filtered Library screen response.
    private var metadataLibraryMembership = VortxLibraryMembership()
    private var externalMetadataReceipts: [Data: (Data, UUID)] = [:]
    private var externalMetadataObservation = UUID()
    private var selections: [String: VortxJSON] = [:]
    private var generations: [String: UUID] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var closed = false
    // A commit may have reached disk before readback failed. Keep the last acknowledged
    // projections readable, but only a new authenticated session may certify more writes.
    private var checkpointSubtitleRetirement: CredentialPublicationOutbox.SubtitleRetirement?
    private var checkpointReopenRequired = false {
        willSet {
            if newValue && !checkpointReopenRequired {
                checkpointSubtitleRetirement = retireSubtitleOwnerAfterSynchronousChangeLocked()
            }
        }
    }
    // Installed only by private init, before exposure. Builders are pure local value capture;
    // the returned delivery, never the client callback, is invoked after the outermost F.
    private var sourceChangedDelivery: (@Sendable ([String], ChangeReceipt?) -> (@Sendable () -> Void)?)?
    private var sourceHostChangeDelivery: (@Sendable (HostChangeReceipt) -> (@Sendable () -> Void)?)?
    private var sourceProgressNoticeDelivery: (@Sendable () -> (@Sendable () -> Void)?)?
    private var sourceAcceptedDelivery: (@Sendable (Bool) -> (@Sendable () -> Void)?)?
    private let ownedChange: (@Sendable (ChangeReceipt) -> Void)?
    private let changed: @Sendable ([String]) -> Void
    private let mutationAccepted: @Sendable () -> Void
    /// Playback progress alone; nil keeps reporting it through `mutationAccepted`.
    private let progressAccepted: (@Sendable () -> Void)?
    private var failure: String?
    private var resourceRegistryValid = true
    // Full engine materialization: includes protected and profile-disabled members. Resource/UI
    // visibility is separate, and no host comparison of membership clocks is authoritative.
    private var addonInventories: [String: [VortxJSON]] = [:]
    /// Ephemeral acknowledgement of one submitted add-on operation. Kernel-normalized manifests
    /// cannot be compared with their wire input to confirm an update. Keep both privately, bound
    /// to the exact accepted owner/profile/registry and the latest attempted operation instead.
    private struct AddonConfirmation {
        let operation: UUID
        let account: UUID
        let profile: String
        let owner: String
        let registry: UUID
        let url: String
        let submittedManifest: VortxJSON
        let acceptedDescriptor: VortxJSON
    }
    private var addonOperation = UUID()
    private var addonConfirmation: AddonConfirmation?
    private var addonRemoval: (operation: UUID, account: UUID, profile: String, previous: UUID, registry: UUID, url: String)?
    /// FIFO tasks are unstructured, so cancellation belongs to the original import operation.
    /// The latch linearizes cancellation with the final checkpoint, not merely queue admission.
    private final class ImportCommitAuthority: VortxMutationAuthority, @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private let source: any VortxMutationAuthority
        init(source: any VortxMutationAuthority) { self.source = source }
        func cancel() { lock.withLock { cancelled = true } }
        func withActive(_ operation: () throws -> Void) throws {
            try source.withActive {
                try lock.withLock {
                    guard !cancelled else { throw VortxNativeError.superseded }
                    try operation()
                }
            }
        }
    }
    private var pendingProfileTransitions = 0
    // The same-owner merge_native_sync subset of pendingProfileTransitions. A merge fences profile
    // mutations like any transition, but it is not a new owner: metadata navigation stays admitted
    // because its projection is already fenced by account, profile and registry generation.
    private var pendingSyncMerges = 0
    #if os(tvOS)
    // A single waiter for the Home screen. It carries no artwork, playback data
    // or write authority. A newer observation supersedes the same pending refresh.
    private var topShelfAfterSync: (@MainActor @Sendable () -> Void)?
    // A committed merge may have changed a PIN or Kids flag without changing
    // the owner. Wait until ProfileStore has projected that exact revision.
    private var pendingShelfProjection: UUID?
    #endif
    private var pendingOwnerTransitions: Int { pendingProfileTransitions - pendingSyncMerges }
    private var accountEpoch = UUID()
    private var watchlistProfileGeneration = UUID()
    struct NativeSubtitleOwnerProof: Equatable, Sendable {
        let bridge: CoreBridge.NativeSubtitleOwnerProof
        let profileGeneration: UUID
        fileprivate init(bridge: CoreBridge.NativeSubtitleOwnerProof, profileGeneration: UUID) {
            self.bridge = bridge; self.profileGeneration = profileGeneration
        }
    }
    /// Caller holds B. This joins the original Bridge installation to the actual acknowledged
    /// profile generation under F, then registers using only scalar condition bookkeeping.
    func captureNativeSubtitleOwner(_ original: CoreBridge.NativeSubtitleOwnerProof)
        -> CredentialPublicationOutbox.SubtitleMountOwner? {
        lock.withLock {
            guard !closed, !checkpointReopenRequired, pendingProfileTransitions == 0,
                  original.sourceID == sourceID, original.accountGeneration == accountEpoch,
                  values["native_state"]?["activeProfileId"] == .string(original.profileID.uuidString),
                  session.scope.account == original.credential.namespace else { return nil }
            return CredentialPublicationOutbox.registerSubtitleOwner(.init(bridge: original,
                profileGeneration: watchlistProfileGeneration))
        }
    }
    /// Caller owns F; records retirement synchronously before any owner field changes.
    /// Only scalar stamps enter the coordinator. Native work and its wakeups never need F.
    private func retireSubtitleOwnerAfterSynchronousChangeLocked() -> CredentialPublicationOutbox.SubtitleRetirement {
        let retirement = CredentialPublicationOutbox.beginSubtitleRetirement(domain: sourceID)
        lock.afterOutermostUnlock {
            CredentialPublicationOutbox.drainSubtitleRenderers(retirement)
            Task {
                await CredentialPublicationOutbox.waitForSubtitleRetirement(retirement)
                CredentialPublicationOutbox.finishSubtitleRetirement(retirement)
            }
        }
        return retirement
    }
    private var sourceArchive: Data?
    private var ownerHistoryActive = false
    private var ownerHistoryACKGeneration = UUID()
    var hasOwnerHistorySession: Bool { lock.withLock { ownerHistoryActive && !closed } }
    struct EditionProgress: Sendable {
        let id: String
        let acknowledged: @Sendable (VortxJSON?, VortxJSON?) -> Void
    }

    private struct HeldOwnerProgress {
        let sample: ProgressAdmission?
        let raw: String
        let binding: WatchlistBinding
        let edition: EditionProgress?
    }
    private var heldOwnerProgress: HeldOwnerProgress?
    // A local write may be waiting behind the same account merge that is about to upload.
    private var pendingLocalWrites = 0
    var pendingLocalWrite: Bool { lock.withLock { heldOwnerProgress != nil || pendingLocalWrites > 0 } }
    private var lastOwnerProgressCommit: TimeInterval?
    var authenticatedSourceArchive: Data? { lock.withLock { sourceArchive } }
    func migrationDraft(isCurrent: @escaping @Sendable () -> Bool = { true },
        checkpoint: (@Sendable () async throws -> Void)? = nil) async throws -> Data? {
        try await session.migrationDraft(isCurrent: isCurrent, checkpoint: checkpoint)
    }
    func retainMigrationProgress(_ archive: Data, expected: Data?, authority: any VortxMutationAuthority) async throws {
        try await session.retainMigrationProgress(archive, expected: expected, authority: authority)
    }
    var accountGeneration: UUID { lock.withLock { accountEpoch } }
    /// Queued host/sync edits are busy work, not a new owner. Only acknowledged identity changes
    /// retire this fence; FIFO admission will recheck it after any preceding profile transaction.
    var watchlistBinding: WatchlistBinding? {
        lock.withLock {
            guard !closed, let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
            return .init(scope: session.scope, profileID: profile, accountGeneration: accountEpoch,
                         profileGeneration: watchlistProfileGeneration)
        }
    }
    func captureSourceFence() -> @Sendable () -> Bool {
        guard let captured = profileSnapshot() else { return { false } }
        let archive = authenticatedSourceArchive
        return { [weak self] in
            guard let current = self?.profileSnapshot() else { return false }
            return current.generation == captured.generation && current.pending == captured.pending && self?.authenticatedSourceArchive == archive
        }
    }
    private func accountIdentity(_ state: VortxJSON?) -> VortxJSON {
        var bindings: [String: VortxJSON] = [:]
        if case .object(let profiles) = state?["roster"]?["profiles"] {
            for (id, profile) in profiles {
                bindings[id] = state?["nativeSync"]?["accountSlots"]?[id]?["activeBinding"]
                    ?? .object(["account": profile["account"] ?? .null, "revision": .integer(0), "transactionId": .null])
            }
        }
        return .object(bindings)
    }
    private var playback: VortxJSON?
    private var libraryRequest: VortxJSON?
    /// Disposable composed native Library view paired with the acknowledged state below.
    /// Raw owner-history sources/checkpoints never enter this UI cache.
    private var ownerHistoryLibrary: OwnerHistorySessionPublication.Presentation?
    var lastFailure: String? { lock.withLock { failure } }
    var isAvailable: Bool { lock.withLock { !closed && !checkpointReopenRequired } }
    var requiresCheckpointReopen: Bool { lock.withLock { !closed && checkpointReopenRequired } }
    func episodePosition(id: String, type: String, expected: WatchlistBinding) -> VortxLibraryMembership.EpisodePosition? {
        lock.withLock {
            guard !checkpointReopenRequired, pendingOwnerTransitions == 0, watchlistBinding == expected else { return nil }
            return metadataLibraryMembership.episodePosition(id: id, type: type)
        }
    }
    func cachedResumeSeconds(id: String, expected: WatchlistBinding) -> Double? {
        guard let value = playbackSnapshot(expected: expected)?["resumeById"]?[id] else { return nil }
        if value == .null { return 0 }
        guard let offset = try? value["offsetMs"]?.decode(UInt64.self) else { return nil }
        return Double(offset) / 1000
    }
    func resumeSeconds(id: String, expected: WatchlistBinding,
                       edition: VortxNativeSession.ServerEdition? = nil) async throws -> Double {
        func requireResumeOwner() throws {
            try lock.withLock {
                guard !checkpointReopenRequired else { throw VortxNativeError.checkpointUncertain }
                guard pendingOwnerTransitions == 0, watchlistBinding == expected else { throw VortxNativeError.superseded }
            }
        }
        try requireResumeOwner()
        // The session answers nothing until a running merge commits. The acknowledged list already
        // has every saved position of this viewer, so opening a title never waits for a sync.
        if edition == nil, lock.withLock({ pendingSyncMerges > 0 }),
           case .object(let points) = playbackSnapshot(expected: expected)?["resumeById"] {
            guard let offset = try? points[id]?["offsetMs"]?.decode(UInt64.self) else { return 0 }
            return Double(offset) / 1000
        }
        let seconds = try await session.resumeSeconds(id: id, profileID: expected.profileID, edition: edition)
        try requireResumeOwner()
        return seconds
    }
    func dispatchForProfile(_ action: VortxJSON, profileID: String, expectedAccountGeneration: UUID,
                            edition: EditionProgress? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0, values["native_state"]?["activeProfileId"] == .string(profileID),
              let type = string(action["type"]), Self.watchIntents.contains(type),
              let bytes = try? JSONEncoder().encode(action) else { return fail("stale_profile_intent") }
        return enqueueMutation(type: type, raw: String(decoding: bytes, as: UTF8.self),
                               edition: type == "report_progress" ? edition : nil)
    }
    private static let watchIntents: Set<String> = ["report_progress", "mark_watched", "reset_watched", "remove_from_continue_watching"]
    func dispatchCaptured(data: Data, field: String?, expectedAccountGeneration: UUID) -> Bool {
        lock.withLock {
            guard !closed, accountEpoch == expectedAccountGeneration else { return false }
            return dispatch(data: data, field: field)
        }
    }
    /// Device-only exclusions. The registry is the only source of installations and
    /// eligibility. A saved choice can narrow that set but can never add a provider.
    struct SearchChoice: Equatable, Sendable {
        fileprivate let slot: String
        fileprivate let registry: UUID
        fileprivate let revision: UUID
        fileprivate let excluded: Set<String>
        let explicitOnly: Bool

        func allows(_ type: String) -> Bool { !excluded.contains(type.lowercased()) }
    }
    private var searchRevision = UUID()
    private var editingSearch = false
    private struct SearchAudience {
        let hidden: Set<String>
        let current: @Sendable () -> Bool
    }
    private var searchAudience: SearchAudience?

    // Build once per acknowledged registry and local revision. Suggestions and settings
    // may ask for every row in a single frame.
    private var searchChoices: [Data: SearchChoice]?

    func installedSearchChoice(for transport: String) -> SearchChoice? {
        lock.withLock {
            guard !closed, !editingSearch, resourceRegistryValid, pendingOwnerTransitions == 0,
                  let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
            if searchChoices == nil {
                let installations = Dictionary(grouping: registry) { addonMemberKey($0.transportUrl) }
                var next: [Data: SearchChoice] = [:]
                for (identity, matches) in installations {
                    guard let key = identity, !key.contains("\0"), matches.count == 1, let addon = matches.first,
                          let host = URLComponents(string: addon.transportUrl)?.host?.lowercased()
                            .trimmingCharacters(in: CharacterSet(charactersIn: ".")), !host.isEmpty else { continue }
                    let bytes = Data((session.scope.account + "\0" + profile + "\0" + key).utf8)
                    let slot = "vortx.local.addonSearch.v1." + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    let kinds: Set<String> = ["movie", "series"]
                    let excluded: Set<String>
                    if let saved = UserDefaults.standard.object(forKey: slot) {
                        let names = saved as? [String]
                        excluded = names.map { $0.allSatisfy(kinds.contains) ? Set($0) : kinds } ?? kinds
                    } else { excluded = [] }
                    // A noncanonical BingeCat installation still cannot join a broad query.
                    next[Data(addon.transportUrl.utf8)] = SearchChoice(slot: slot, registry: registryGeneration,
                        revision: searchRevision, excluded: excluded,
                        explicitOnly: host == "bingecat.com" || host.hasSuffix(".bingecat.com"))
                }
                searchChoices = next
            }
            return searchChoices?[Data(transport.utf8)]
        }
    }

    func setInstalledSearch(_ enabled: Bool, type: String, for transport: String, replacing choice: SearchChoice) -> Bool {
        var excluded = choice.excluded
        if enabled { excluded.remove(type) } else { excluded.insert(type) }
        let names = excluded.sorted()
        let admitted = lock.withLock {
            guard ["movie", "series"].contains(type), pendingProfileTransitions == 0, !checkpointReopenRequired,
                  installedSearchChoice(for: transport) == choice, let ticket = begin("search") else { return false }
            editingSearch = true
            searchChoices = nil
            searchRevision = UUID()
            selections["search"] = nil
            searchAudience = nil
            publish(["search": .object(["selected": .null, "catalogs": .array([])])], field: "search", ticket: ticket)
            return true
        }
        guard admitted else { return false }
        // Defaults notifications may re-enter the host. Retire outstanding requests
        // first and do not hold the facade lock across the write or its observers.
        UserDefaults.standard.set(names, forKey: choice.slot)
        return lock.withLock {
            editingSearch = false
            guard let saved = installedSearchChoice(for: transport), saved.registry == choice.registry,
                  saved.slot == choice.slot else { return false }
            return UserDefaults.standard.stringArray(forKey: choice.slot) == names
        }
    }

    /// Recheck before each worker leaves its queue. A new query, viewer, binding or
    /// preference retires every pending leg, even when the transport ignores cancellation.
    private func catalogAdmission(_ field: String) -> VortxNativeSession.CatalogAccess {
        guard field == "search" else { return .init() }
        var exclusions: [String: Set<String>] = [:]
        for addon in registry {
            if let choice = installedSearchChoice(for: addon.transportUrl), !choice.excluded.isEmpty {
                exclusions[addon.id] = choice.excluded
            }
        }
        let selection = resourceSelections[field], revision = searchRevision, generation = registryGeneration
        let owner = searchAudience?.current
        return .init(exclusions: exclusions, permitted: { [weak self] in
            guard let self, owner?() != false else { return false }
            return self.lock.withLock {
                !self.closed && !self.editingSearch && self.resourceRegistryValid && self.pendingOwnerTransitions == 0
                    && self.registryGeneration == generation && self.searchRevision == revision
                    && selection != nil && self.resourceSelections[field] == selection
            }
        })
    }

    struct SearchPageOption: Equatable, Identifiable, Sendable {
        let index: Int
        let generation: String
        let title: String
        let retry: Bool

        var id: Int { index }
    }

    /// Only offer the next page of an already requested source in this exact search.
    func searchPageOptions(query: String, through end: Int) -> [SearchPageOption] {
        lock.withLock {
            guard !closed, resourceRegistryValid, pendingOwnerTransitions == 0, !query.isEmpty,
                  let selection = selections["search"], values["search"]?["selected"] == selection,
                  selection["extra"] == .array([.array([.string("search"), .string(query)])]),
                  let rows = values["search"]?["catalogs"]?.array,
                  !rows.contains(where: { $0.array?.contains { $0["content"]?["type"] == .string("Loading") } == true })
            else { return [] }
            return rows.indices.compactMap { index -> SearchPageOption? in
                guard index <= end, let pages = rows[index].array, let page = pages.last,
                      let generation = string(page["pageGeneration"]),
                      let (_, next) = catalogPagePlan(pages, field: "search", index: index) else { return nil }
                let catalog = string(catalogDefinition(next.1, addon: next.0)?["name"]) ?? next.1.type
                let provider = string(next.0.manifest?["name"])
                let title = [provider, catalog].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                return SearchPageOption(index: index, generation: generation, title: title,
                                        retry: page["content"]?["type"] == .string("Err"))
            }
        }
    }

    /// Query the existing board plan without dispatching or changing its cursor.
    func canLoadHomeWatchPage(index: Int, generation: String) -> Bool {
        lock.withLock {
            guard !closed, resourceRegistryValid, pendingOwnerTransitions == 0,
                  let rows = values["board"]?["catalogs"]?.array, rows.indices.contains(index),
                  let pages = rows[index].array, pages.last?["pageGeneration"] == .string(generation)
            else { return false }
            return nextCatalogPage(pages) != nil
        }
    }

    enum CatalogPageAdmission: Equatable {
        case started(itemCount: Int, pageCount: Int)
        case busy, exhausted, rejected
    }
    /// Atomically distinguish a started page from an exhausted no-op. A Boolean dispatch result
    /// cannot tell the UI whether it should retain its latch, retry after settlement, or stop.
    func dispatchCatalogPage(field: String, index: Int, expectedGeneration: String? = nil) -> CatalogPageAdmission {
        lock.withLock {
            guard !closed, resourceRegistryValid, ["board", "search"].contains(field),
                  let rows = values[field]?["catalogs"]?.array, rows.indices.contains(index) else { return .rejected }
            if let expectedGeneration, rows[index].array?.last?["pageGeneration"] != .string(expectedGeneration) {
                return .rejected
            }
            guard pendingOwnerTransitions == 0,
                  !rows.contains(where: { $0.array?.contains { $0["content"]?["type"] == .string("Loading") } == true }) else { return .busy }
            guard let (pages, _) = catalogPagePlan(rows[index].array ?? [], field: field, index: index) else { return .exhausted }
            let action: VortxJSON = .object(["action": .string("CatalogsWithExtra"), "args": .object([
                "action": .string("LoadNextPage"), "args": .integer(Int64(index))])])
            guard let data = try? JSONEncoder().encode(action), dispatch(data: data, field: field) else { return .rejected }
            let itemCount = pages.reduce(0) { $0 + ($1["content"]?["content"]?.array?.count ?? 0) }
            return .started(itemCount: itemCount, pageCount: pages.count)
        }
    }

    static func create(session: VortxNativeSession, registry: [VortxResourceAddon],
                       mutationAccepted: @escaping @Sendable () -> Void = {},
                       progressAccepted: (@Sendable () -> Void)? = nil,
                       sourceEvent: (@Sendable (SourceEvent) -> Void)? = nil,
                       ownedChange: (@Sendable (ChangeReceipt) -> Void)? = nil,
                       changed: @escaping @Sendable ([String]) -> Void) async throws -> VortxNativeCoreFacade {
        guard Set(registry.map(\.id)).count == registry.count else { throw VortxNativeError.invalidResponse }
        let facade = VortxNativeCoreFacade(session: session, registry: registry, mutationAccepted: mutationAccepted,
                                           progressAccepted: progressAccepted, sourceEvent: sourceEvent,
                                           ownedChange: ownedChange, changed: changed)
        let addonSnapshot = try await session.librarySnapshot()
        let state = addonSnapshot.state
        facade.addonInventories = addonSnapshot.inventories
        facade.ownerHistoryLibrary = addonSnapshot.ownerHistoryLibrary
        facade.playback = addonSnapshot.playback
        facade.values = try facade.stateFields(state)
        let host = try await session.hostPreferencesPublication()
        facade.values["native_host_preferences"] = host.presentation
        facade.rawHostRegisters = host.rawRegisters
        facade.rawHostDocumentData = host.rawDocument
        facade.values["native_own_overlay_pending"] = try await session.pendingOwnAccountOverlays()
        facade.sourceArchive = try await session.authenticatedSourceArchive()
        facade.ownerHistoryActive = await session.usesOwnerHistory()
        return facade
    }
    private init(session: VortxNativeSession, registry: [VortxResourceAddon], mutationAccepted: @escaping @Sendable () -> Void,
                 progressAccepted: (@Sendable () -> Void)?, sourceEvent: (@Sendable (SourceEvent) -> Void)?,
                 ownedChange: (@Sendable (ChangeReceipt) -> Void)?,
                 changed: @escaping @Sendable ([String]) -> Void) {
        let lock = VortxNativeFacadeLock()
        self.lock = lock; self.mutationFIFO = VortxNativeFIFOAdmission(lock: lock)
        self.session = session; self.registry = registry; self.changed = changed; self.mutationAccepted = mutationAccepted
        self.progressAccepted = progressAccepted; self.ownedChange = ownedChange
        if let sourceEvent {
            sourceChangedDelivery = { [weak self] fields, receipt in
                guard let self else { return nil }
                let event = SourceEvent(producer: self, kind: .changed(legacyFields: fields, receipt: receipt))
                return { sourceEvent(event) }
            }
            sourceHostChangeDelivery = { [weak self] receipt in
                guard let self else { return nil }
                let event = SourceEvent(producer: self, kind: .hostCarrierChanged(receipt))
                return { sourceEvent(event) }
            }
            sourceProgressNoticeDelivery = { [weak self] in
                guard let self else { return nil }
                let event = SourceEvent(producer: self, kind: .progressSaveNoticeChanged)
                return { sourceEvent(event) }
            }
            sourceAcceptedDelivery = { [weak self] progressOnly in
                guard let self else { return nil }
                let event = SourceEvent(producer: self, kind: progressOnly ? .progressAccepted : .mutationAccepted)
                return { sourceEvent(event) }
            }
        }
    }
    /// F is held by the publishing transaction. Host reads set recordingChanges=false;
    /// they never create a source callback or mark a retained value as freshly produced.
    private func makeChangeReceipt(_ fields: [String], recordingChanges: Bool = true) -> ChangeReceipt? {
        guard !closed, let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
        changeSequence += 1
        let fields = Array(Set(fields)).sorted()
        if recordingChanges { for field in fields { latestChangeSequence[field] = changeSequence } }
        return .init(sourceID: sourceID, fields: fields,
            values: values.filter { Self.presentationFields.contains($0.key) }, sequence: changeSequence,
            accountGeneration: accountEpoch, profileGeneration: watchlistProfileGeneration,
            registryGeneration: registryGeneration, profileID: profile,
            resources: resourceSelections, resourceValues: resourceValueTasks)
    }
    /// Delivery ONLY. Never read current values or mint a receipt here: FIFO ACK stages its
    /// already captured receipt at the original callback point after pending-profile release.
    private func stageChanged(_ legacyFields: [String], receipt: ChangeReceipt?) {
        guard receipt != nil || !legacyFields.isEmpty else { return }
        lock.withLock {
            let legacy = changed, owned = ownedChange
            let source = sourceChangedDelivery?(legacyFields, receipt)
            let hostReceipt = receipt.flatMap { change in
                legacyFields.contains("native_host_preferences") && change.fields.contains("native_host_preferences")
                    ? HostChangeReceipt(change) : nil
            }
            let hostSource = hostReceipt.flatMap { sourceHostChangeDelivery?($0) }
            lock.afterOutermostUnlock {
                source?()
                hostSource?()
                if let receipt { owned?(receipt) }
                if !legacyFields.isEmpty { legacy(legacyFields) }
            }
        }
    }
    /// Stage at the existing ACK callback point, after changed delivery has returned.
    /// Do not add availability filtering: legacy ACK counts survive synchronous close/reentry.
    private func stageAccepted(progressOnly: Bool, legacy: @escaping @Sendable () -> Void) {
        lock.withLock {
            let source = sourceAcceptedDelivery?(progressOnly)
            lock.afterOutermostUnlock {
                source?()
                legacy()
            }
        }
    }
    /// Original HOST initiation snapshot, not a callback upgrade or resource/write admission.
    /// Last acknowledged cache remains readable during queued work/checkpoint uncertainty.
    func captureHostChange(fields: [String]) -> ChangeReceipt? {
        lock.withLock { makeChangeReceipt(fields, recordingChanges: false) }
    }
    /// Recheck immediately before the owning sink commits. Original Bridge installation,
    /// credential and Session authority remain separate; no Session lease is acquired under F.
    func acceptsHostChange(_ receipt: HostChangeReceipt) -> Bool {
        lock.withLock {
            guard !closed, receipt.sourceID == sourceID, receipt.sequence > 0,
                  receipt.sequence <= changeSequence,
                  (latestChangeSequence["native_host_preferences"] ?? 0) <= receipt.sequence,
                  receipt.accountGeneration == accountEpoch,
                  receipt.profileGeneration == watchlistProfileGeneration,
                  receipt.registryGeneration == registryGeneration,
                  values["native_state"]?["activeProfileId"] == .string(receipt.profileID) else { return false }
            return true
        }
    }
    func acceptsChange(_ receipt: ChangeReceipt, field: String? = nil, settlingResource: Bool = false) -> Bool {
        lock.withLock {
            guard !closed, receipt.sourceID == sourceID, receipt.sequence > 0,
                  receipt.sequence <= changeSequence, receipt.accountGeneration == accountEpoch,
                  receipt.profileGeneration == watchlistProfileGeneration,
                  receipt.registryGeneration == registryGeneration,
                  values["native_state"]?["activeProfileId"] == .string(receipt.profileID) else { return false }
            guard let field else { return !settlingResource }
            guard Self.presentationFields.contains(field), values[field] != nil, receipt.values[field] != nil,
                  (latestChangeSequence[field] ?? 0) <= receipt.sequence,
                  receipt.resources[field] == resourceSelections[field] else { return false }
            if settlingResource {
                guard let producer = receipt.resourceValues[field], producer == generations[field] else { return false }
            }
            return true
        }
    }
    func ownsSession(_ candidate: VortxNativeSession) -> Bool { session === candidate }
    func stateData(_ field: String) -> Data? {
        // VortxJSON is a copy-on-write value. Encoding a large board under this shared lock
        // stalls main-thread profile/binding reads even when the encoder runs off-main.
        guard let value = lock.withLock({ closed ? nil : values[field] }) else { return nil }
        return try? JSONEncoder().encode(value)
    }
    /// Owned, copy-on-write playback value for an exact accepted account/profile generation.
    /// This is deliberately not a generic state getter: a body-time history read must not
    /// serialize the whole projection, nor cross a queued transition or profile/account ABA.
    func playbackSnapshot(expected: WatchlistBinding) -> VortxJSON? {
        lock.withLock {
            guard !closed, !checkpointReopenRequired, pendingOwnerTransitions == 0, expected.scope == session.scope,
                  expected.accountGeneration == accountEpoch,
                  expected.profileGeneration == watchlistProfileGeneration,
                  values["native_state"]?["activeProfileId"] == .string(expected.profileID) else { return nil }
            return values["native_playback"]
        }
    }
    /// Keep the visible progress, per-episode clocks and local artwork at one revision.
    /// Never give the file worker libraries belonging to other profiles.
    struct HistoryFileSnapshot: Sendable, Equatable {
        let playback: VortxJSON
        let library: VortxJSON
        let usesRetainedAccount: Bool
    }
    func historyFileSnapshot(expected: WatchlistBinding) -> HistoryFileSnapshot? {
        lock.withLock {
            guard !closed, !checkpointReopenRequired, pendingOwnerTransitions == 0, expected.scope == session.scope,
                  expected.accountGeneration == accountEpoch,
                  expected.profileGeneration == watchlistProfileGeneration,
                  let state = values["native_state"], state["activeProfileId"] == .string(expected.profileID),
                  let playback = values["native_playback"], case .object(let libraries) = state["libraries"] else { return nil }
            return HistoryFileSnapshot(playback: playback, library: libraries[expected.profileID] ?? .object([:]),
                                       usesRetainedAccount: ownerHistoryActive)
        }
    }
    func profileSnapshot() -> (state: VortxJSON, host: VortxJSON, pending: VortxJSON, generation: UUID)? {
        lock.withLock {
            guard !closed, let state = values["native_state"], let host = values["native_host_preferences"] else { return nil }
            return (state, host, values["native_own_overlay_pending"] ?? .object([:]), accountEpoch)
        }
    }
    @discardableResult
    func close() -> CredentialPublicationOutbox.SubtitleRetirement {
        let subtitleRetirement = CredentialPublicationOutbox.beginSubtitleRetirement(domain: sourceID)
        lock.lock(); closed = true; mutationFIFO.close(); let old = Array(tasks.values); tasks.removeAll(); generations.removeAll(); resourceSelections.removeAll(); resourceValueTasks.removeAll(); latestChangeSequence.removeAll(); values.removeAll(); metadataLibraryMembership = VortxLibraryMembership(); ownerHistoryLibrary = nil; addonInventories.removeAll(); addonConfirmation = nil; addonOperation = UUID(); lock.unlock()
        CredentialPublicationOutbox.drainSubtitleRenderers(subtitleRetirement)
        session.revoke()
        old.forEach { $0.cancel() }
        Task {
            await CredentialPublicationOutbox.waitForSubtitleRetirement(subtitleRetirement)
            CredentialPublicationOutbox.finishSubtitleRetirement(subtitleRetirement)
            await session.close()
        }
        return subtitleRetirement
    }
    func shutdown() async {
        if lock.withLock({ ownerHistoryActive }) {
            await withCheckedContinuation { continuation in flushPendingProgress { continuation.resume() } }
        }
        let retirement = close()
        await CredentialPublicationOutbox.waitForSubtitleRetirement(retirement)
        await session.close()
    }
    var registryBinding: RegistryBinding? {
        lock.withLock {
            guard !closed, pendingProfileTransitions == 0, let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
            return RegistryBinding(scope: session.scope, profileID: profile, generation: registryGeneration)
        }
    }
    /// Who is watching, from the last acknowledged local state. A merge of the same owner is busy
    /// work, not a new viewer: playback, Home and watch history go on while it runs. A profile or
    /// account transition withdraws this. Profile, account and add-on edits need `registryBinding`.
    var viewerBinding: RegistryBinding? {
        lock.withLock {
            guard !closed, pendingOwnerTransitions == 0,
                  let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
            return RegistryBinding(scope: session.scope, profileID: profile, generation: registryGeneration)
        }
    }
    /// Accepted navigation may survive ordinary queued sync work, but never an unavailable
    /// session or an acknowledged owner/resource replacement. No writes use this receipt.
    struct AcceptedNavigationReceipt: Equatable, Sendable {
        let owner: WatchlistBinding
        let registry: RegistryBinding
    }
    func captureAcceptedNavigation(expected: WatchlistBinding) -> AcceptedNavigationReceipt? {
        lock.withLock {
            guard isAvailable, resourceRegistryValid,
                  let owner = watchlistBinding, owner == expected else { return nil }
            return .init(owner: owner, registry: .init(scope: session.scope, profileID: owner.profileID,
                generation: registryGeneration))
        }
    }
    func websiteAddonStatus(for viewer: AcceptedNavigationReceipt) async -> VortxNativeWebsiteAddonEdits.Status? {
        guard !Task.isCancelled, acceptedNavigationIsCurrent(viewer) else { return nil }
        let status = try? await session.websiteAddonStatus(profileID: viewer.owner.profileID)
        return !Task.isCancelled && acceptedNavigationIsCurrent(viewer) ? status : nil
    }

    func acceptedNavigationIsCurrent(_ receipt: AcceptedNavigationReceipt) -> Bool {
        lock.withLock {
            guard isAvailable, resourceRegistryValid, let owner = watchlistBinding else { return false }
            let registry = RegistryBinding(scope: session.scope, profileID: owner.profileID, generation: registryGeneration)
            return owner == receipt.owner && registry == receipt.registry
        }
    }

    /// Only the positions of declared resources leave this read. A change of
    /// account, profile or installed registry retires the caller's receipt.
    func lookupInstalledSources(request: VortxResourceRequest, stream: VortxResourceRequest,
                                expected: AcceptedNavigationReceipt) -> VortxProviderLegPolicy.SourceLookup? {
        let installed = lock.withLock { () -> [VortxResourceAddon]? in
            guard acceptedNavigationIsCurrent(expected), pendingOwnerTransitions == 0,
                  (1...128).contains(registry.count) else { return nil }
            return registry
        }
        guard let installed else { return nil }
        let plan = VortxProviderLegPolicy.SourceLookup(request: request, stream: stream, addons: installed)
        return acceptedNavigationIsCurrent(expected) ? plan : nil
    }

    /// One admitted metadata selection, not a terminal/ready or persistence receipt.
    /// Its ticket is the existing resource-producing-task identity. An owner/registry
    /// ABA, different facade, explicit Unload/Load, rebind or close retires it.
    struct MetadataSelectionReceipt: Equatable, Sendable {
        let navigation: AcceptedNavigationReceipt
        fileprivate let facade: ObjectIdentifier
        fileprivate let ticket: UUID
        let selection: VortxJSON?
    }

    /// Only navigation of the metadata RESOURCE is allowed here. This receipt
    /// cannot authorize a native mutation, watched edit, token/auth or checkpoint.
    /// Check and insertion are in the SAME F transaction; the composed lock drains
    /// changed callbacks only after this method's outermost unlock. Call without B.
    func dispatchMetadata(_ action: VortxJSON, expected: AcceptedNavigationReceipt,
                          focusedLookup: VortxProviderLegPolicy.SourceLookup? = nil) -> MetadataSelectionReceipt? {
        lock.lock(); defer { lock.unlock() }
        guard acceptedNavigationIsCurrent(expected) else { return nil }
        guard pendingOwnerTransitions == 0 else {
            failure = "profile_transition_pending"
            VXProbe.log("engine", "meta_details refused: owner transition pending ownerTransitions=\(pendingOwnerTransitions) syncMerges=\(pendingSyncMerges)")
            return nil
        }
        let name = string(action["action"])
        guard name == "Unload"
            || (name == "Load" && string(action["args"]?["model"]) == "MetaDetails") else { return nil }
        guard let data = try? JSONEncoder().encode(action),
              dispatchLocked(data: data, field: "meta_details", focusedLookup: focusedLookup),
              acceptedNavigationIsCurrent(expected), let ticket = generations["meta_details"] else { return nil }
        return .init(navigation: expected, facade: ObjectIdentifier(self), ticket: ticket,
                     selection: values["meta_details"]?["selected"])
    }

    func dispatchMetadata(_ action: VortxJSON, expected: AcceptedNavigationReceipt,
        admissionFence: VortxNativeMetadataAdmissionFence,
        original: VortxNativeMetadataAdmissionFence.Stamp,
        focusedLookup: VortxProviderLegPolicy.SourceLookup? = nil) -> MetadataSelectionReceipt? {
        lock.lock(); defer { lock.unlock() }
        // F -> witness, never F -> Bridge/request locks. Recursive inner unlocks
        // cannot drain; the witness releases before this outer F drains callouts.
        return admissionFence.withCurrent(original) {
            dispatchMetadata(action, expected: expected, focusedLookup: focusedLookup)
        } ?? nil
    }

    /// Current-task check, not merely a matching title. In particular a same-title
    /// episode replacement has another ticket even if its selected metaPath matches.
    func metadataSelectionIsCurrent(_ receipt: MetadataSelectionReceipt) -> Bool {
        lock.withLock {
            receipt.facade == ObjectIdentifier(self)
                && acceptedNavigationIsCurrent(receipt.navigation)
                && generations["meta_details"] == receipt.ticket
                && values["meta_details"]?["selected"] == receipt.selection
        }
    }

    /// Join only ORIGINAL receipt values and their actual producing-task ticket.
    /// Settlement requires a metadata marker; retained library overlays do not settle a phase.
    /// A library caller must separately validate its original library marker/field sequence,
    /// then recheck this original selection at the sink. Neither path captures a newer task.
    func metadataSelection(for change: ChangeReceipt, expected: AcceptedNavigationReceipt,
                           settlingResource: Bool = true) -> MetadataSelectionReceipt? {
        lock.withLock {
            guard !settlingResource || change.fields.contains("meta_details"),
                  acceptsChange(change, field: "meta_details", settlingResource: settlingResource),
                  acceptedNavigationIsCurrent(expected),
                  let ticket = change.resourceValues["meta_details"],
                  let value = change.values["meta_details"] else { return nil }
            let selection = MetadataSelectionReceipt(navigation: expected,
                facade: ObjectIdentifier(self), ticket: ticket, selection: value["selected"])
            return metadataSelectionIsCurrent(selection) ? selection : nil
        }
    }

    func onDemandMovieUnclaimed(_ id: String, expected receipt: MetadataSelectionReceipt) -> Bool {
        lock.withLock {
            guard !checkpointReopenRequired, !ownerHistoryActive, pendingOwnerTransitions == 0,
                  metadataSelectionIsCurrent(receipt), receipt.selection?["onDemandProvider"]?.stringValue != nil,
                  receipt.selection?["metaPath"]?["type"] == .string("movie"),
                  receipt.selection?["metaPath"]?["id"] == .string(id),
                  receipt.selection?["streamPath"]?["id"] == .string(id) else { return false }
            return VortxOnDemandProvider.unclaimed(id, saved: metadataLibraryMembership.item(for: id), playback: playback)
        }
    }

    /// Copy the immutable checked-Sendable value, not a UI model or Foundation Any
    /// graph. Consumer decoding is outside F; this API never admits a callback upgrade.
    /// A missing field is not an explicit null/unloaded receipt.
    func metadataSnapshot(expected receipt: MetadataSelectionReceipt) -> VortxJSON? {
        lock.withLock {
            guard metadataSelectionIsCurrent(receipt) else { return nil }
            return values["meta_details"]
        }
    }

    /// Carry the original metadata producer through transport and atomic slot replacement.
    /// Concurrent successful retries merge into the latest frame without replacing siblings.
    func retryStream(slot: Int, expected: MetadataSelectionReceipt,
                     admissionFence: VortxNativeMetadataAdmissionFence, original: VortxNativeMetadataAdmissionFence.Stamp,
                     permitted: @escaping @Sendable () -> Bool,
                     current: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let plan = lock.withLock { () -> VortxResourceProjection.StreamRetry? in
            guard metadataSelectionIsCurrent(expected), pendingOwnerTransitions == 0,
                  let frame = values["meta_details"] else { return nil }
            return .init(frame: frame, slot: slot, registry: registry)
        }
        guard let plan, !Task.isCancelled, await current() else { return false }
        let allowed: @Sendable () -> Bool = { [weak self] in
            guard permitted(), admissionFence.withCurrent(original, { true }) == true, let self else { return false }
            return self.lock.withLock {
                self.pendingOwnerTransitions == 0 && self.metadataSelectionIsCurrent(expected)
            }
        }
        guard let row = try? await session.retryStream(plan, profileID: expected.navigation.owner.profileID,
                                                       permitted: allowed),
              !Task.isCancelled, await current(), permitted() else { return false }
        return lock.withLock {
            guard !Task.isCancelled, pendingOwnerTransitions == 0, metadataSelectionIsCurrent(expected),
                  let frame = values["meta_details"], let next = plan.merging(row, into: frame) else { return false }
            return admissionFence.withCurrent(original) {
                self.publish(["meta_details": next], field: "meta_details", ticket: expected.ticket)
                return true
            } ?? false
        }
    }

    /// Linearize ONLY the already-prepared immutable presentation frame store
    /// with the ORIGINAL source sequence/producing task. The trusted nonescaping
    /// store performs a single eager plain reference swap; it sends nothing and
    /// releases no last old payload reference while F is held. Source owner and
    /// Bridge/M/proposal checks happen BEFORE entering here, never under F.
    ///
    /// Current first-party callers enter after actor admission, not from inside
    /// an existing F transaction. No F callbacks are staged by this read/store
    /// method. The changed/event notifications and subject fanout stay outside F.
    @MainActor
    func storeOriginalMetadataPresentationFrame(_ change: ChangeReceipt,
        selection: MetadataSelectionReceipt, libraryOverlay: Bool,
        storePreparedFrame: @MainActor () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard change.sourceID == sourceID,
              metadataSelectionIsCurrent(selection),
              let joined = metadataSelection(for: change, expected: selection.navigation,
                  settlingResource: !libraryOverlay),
              joined == selection else { return false }
        if libraryOverlay {
            guard change.fields.contains("library"),
                  acceptsChange(change, field: "library"),
                  acceptsChange(change, field: "meta_details", settlingResource: false) else { return false }
        } else {
            guard change.fields.contains("meta_details"),
                  acceptsChange(change, field: "meta_details", settlingResource: true) else { return false }
        }
        // SEALED CALL GRAPH REQUIREMENT: the only callee is the02b plain store,
        // whose new/old frame boxes and all sidecars were prepared outside F.
        storePreparedFrame()
        return true
    }

    /// Explicit HOST effects (a spinner/clear or independent selected-task
    /// contribution) carry their admitted selection, not a manufactured source
    /// receipt. Native bytes may have advanced within that SAME task; a different
    /// producing selection, registry, profile or source may not own this store.
    @MainActor
    func storeOriginalMetadataHostFrame(selection: MetadataSelectionReceipt,
        storePreparedFrame: @MainActor () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard metadataSelectionIsCurrent(selection) else { return false }
        storePreparedFrame() // exact same sealed plain-frame-only call graph
        return true
    }

    /// Capture the CURRENT original task for a HOST refresh, under the caller's
    /// original navigation receipt. Never use this to upgrade an admitted callback:
    /// changed callbacks must carry their producing receipt from Facade publication.
    func captureMetadataSelection(expected: AcceptedNavigationReceipt) -> MetadataSelectionReceipt? {
        lock.withLock {
            guard acceptedNavigationIsCurrent(expected), let ticket = generations["meta_details"] else { return nil }
            return .init(navigation: expected, facade: ObjectIdentifier(self), ticket: ticket,
                         selection: values["meta_details"]?["selected"])
        }
    }

    /// One atomic, active-profile resource inventory. Ordinary queued progress/sync work is not a
    /// new owner; acknowledged registry/profile/account changes (including ABA) retire this receipt.
    func captureEpisodeSourceRegistry() -> (data: Data, isCurrent: @Sendable () -> Bool)? {
        lock.withLock {
            guard !closed, resourceRegistryValid, let profile = string(values["native_state"]?["activeProfileId"]) else { return nil }
            let generation = registryGeneration, account = accountEpoch, selection = watchlistProfileGeneration
            let descriptors = registry.map { VortxJSON.object(["transportUrl": .string($0.transportUrl), "manifest": $0.manifest ?? .object([:])]) }
            guard let data = try? JSONEncoder().encode(VortxJSON.array(descriptors)) else { return nil }
            return (data, { [weak self] in
                guard let self else { return false }
                return self.lock.withLock {
                    !self.closed && self.resourceRegistryValid && self.registryGeneration == generation
                        && self.accountEpoch == account && self.watchlistProfileGeneration == selection
                        && self.string(self.values["native_state"]?["activeProfileId"]) == profile
                }
            })
        }
    }
    /// Caller-confirmed registry replacement is bound to the accepted account/profile generation.
    /// New loads stay rejected during replacement; all previous resource publications are revoked.
    func rebindRegistry(_ replacement: [VortxResourceAddon], expected: RegistryBinding) async throws {
        let admission = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard Set(replacement.map(\.id)).count == replacement.count, registryBinding == expected else { return (false, nil) }
            // A watched-card admission may already have passed its lock check and be waiting to
            // enter the session actor. Wait for that exact FIFO member before invalidating the
            // resource host; otherwise a rebind can land between the facade check and dispatch.
            let predecessor = tasks["native_state"]
            addonConfirmation = nil; addonOperation = UUID()
            invalidateResourcePublications(); return (true, predecessor)
        }
        guard admission.0 else { throw VortxNativeError.superseded }
        await admission.1?.value
        await session.invalidateResources()
        let addonSnapshot = try await session.addonSnapshot()
        let accepted = try lock.withLock { () throws -> Bool in
            guard !closed, expected.scope == session.scope, expected.generation == registryGeneration,
                  values["native_state"]?["activeProfileId"] == .string(expected.profileID), values["native_state"] == addonSnapshot.state else { return false }
            let management = try addonManagementProjection(state: addonSnapshot.state, inventories: addonSnapshot.inventories)
            addonInventories = addonSnapshot.inventories
            registry = replacement; resourceRegistryValid = true; registryGeneration = UUID()
            values["ctx"] = .object(["profile": .object(["addons": .array(replacement.map {
                .object(["transportUrl": .string($0.transportUrl), "manifest": $0.manifest ?? .object([:])])
            })])])
            values["addon_management"] = management
            stageChanged(["ctx", "addon_management"], receipt: makeChangeReceipt(["ctx", "addon_management"]))
            return true
        }
        guard accepted else { throw VortxNativeError.superseded }
    }
    /// Called under lock. Keep the durable-state publication, discard only prior resource ownership.
    private func invalidateResourcePublications() {
        externalMetadataReceipts.removeAll()
        addonInventories = [:]
        resourceRegistryValid = false
        searchChoices = nil
        searchAudience = nil
        for (field, task) in tasks where field != "native_state" { task.cancel() }
        generations = generations.filter { $0.key == "native_state" }
        resourceSelections.removeAll(); resourceValueTasks.removeAll()
        values = values.filter { ["native_state", "library"].contains($0.key) }; selections = [:]
    }
    private func resourceIdentity(_ state: VortxJSON?) -> VortxJSON {
        let active = string(state?["activeProfileId"]) ?? ""
        let profile = state?["roster"]?["profiles"]?[active]
        return .object(["active": .string(active), "binding": profile?["addons"] ?? .null,
                        "account": accountIdentity(state),
                        "settings": profile?["settings"] ?? .null, "parental": profile?["parental"] ?? .null,
                        "addons": state?["nativeSync"]?["addons"] ?? .null])
    }
    private func fail(_ code: String) -> Bool { lock.lock(); failure = code; lock.unlock(); return false }
    /// Called under the facade lock in the same critical section that releases the transition.
    #if os(tvOS)
    var topShelfProjection: UUID? { lock.withLock { pendingShelfProjection } }
    /// A merge is queued or running, or its result has not reached the profile store yet.
    var topShelfSyncPending: Bool { lock.withLock { pendingSyncMerges > 0 || pendingShelfProjection != nil } }

    func didApplyShelfProjection(_ revision: UUID?) {
        lock.withLock {
            guard let revision, revision == pendingShelfProjection else { return }
            pendingShelfProjection = nil
            deliverShelfRefreshIfReady()
        }
    }

    // Called while the facade lock is held. Always re-enter through the main
    // queue so no writer or profile-store code runs under the lock.
    private func deliverShelfRefreshIfReady() {
        guard pendingSyncMerges == 0, pendingShelfProjection == nil,
              let refresh = topShelfAfterSync else { return }
        topShelfAfterSync = nil
        DispatchQueue.main.async(execute: refresh)
    }

    func whenTopShelfSyncSettles(profileID: UUID, account: UUID,
                                 refresh: @escaping @MainActor @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard !closed, !checkpointReopenRequired, pendingOwnerTransitions == 0,
                  pendingSyncMerges > 0 || pendingShelfProjection != nil, accountEpoch == account,
                  values["native_state"]?["activeProfileId"] == .string(profileID.uuidString) else { return false }
            topShelfAfterSync = refresh
            return true
        }
    }
    #endif

    private func releaseSyncMerge(_ syncMerge: Bool) {
        guard syncMerge else { return }
        pendingSyncMerges -= 1
        #if os(tvOS)
        deliverShelfRefreshIfReady()
        #endif
        VXProbe.log("engine", "sync merge released pendingTransitions=\(pendingProfileTransitions) syncMerges=\(pendingSyncMerges)")
    }
    private func string(_ value: VortxJSON?) -> String? { if case .string(let text) = value { return text }; return nil }
    private func path(_ value: VortxJSON?) throws -> VortxResourceRequest {
        guard let value else { throw VortxNativeError.invalidResponse }; return try value.decode(VortxResourceRequest.self)
    }
    private func begin(_ field: String, replacingSelection: Bool = true) -> UUID? {
        lock.lock(); defer { lock.unlock() }; guard !closed else { return nil }
        if replacingSelection || resourceSelections[field] == nil { resourceSelections[field] = UUID() }
        let ticket = UUID()
        let previous = tasks.removeValue(forKey: field)
        generations[field] = ticket; failure = nil
        if let previous { lock.afterOutermostUnlock { previous.cancel() } }
        return ticket
    }
    private func publish(_ fields: [String: VortxJSON], field: String, ticket: UUID) {
        lock.lock()
        guard !closed, generations[field] == ticket else { lock.unlock(); return }
        var changedFields: [String] = []
        var ownedFields: [String] = []
        fields.forEach {
            let projected = $0.key == "meta_details" ? metaWithPlayback($0.value, library: metadataLibraryMembership) : $0.value
            let changed = values[$0.key] != projected
            if changed { changedFields.append($0.key) }
            // The first accepted value of a NEW task must reach owned consumers even if
            // its bytes equal the prior task's value. Legacy value suppression is unchanged.
            if changed || resourceValueTasks[$0.key] != ticket { ownedFields.append($0.key) }
            values[$0.key] = projected
            resourceValueTasks[$0.key] = ticket
            if $0.key == "meta_details" { observeExternalMetadata(projected) }
        }
        stageChanged(changedFields.sorted(), receipt: ownedFields.isEmpty ? nil : makeChangeReceipt(ownedFields))
        lock.unlock()
    }
    private func enqueue(_ field: String, initial: VortxJSON? = nil, replacingSelection: Bool = true,
                         operation: @escaping @Sendable () async throws -> [String: VortxJSON]) -> Bool {
        enqueue(field, initial: initial, replacingSelection: replacingSelection) { _ in try await operation() }
    }
    private func enqueue(_ field: String, initial: VortxJSON? = nil, replacingSelection: Bool = true,
                         operation: @escaping @Sendable (@escaping @Sendable (VortxJSON) -> Void) async throws -> [String: VortxJSON]) -> Bool {
        guard let ticket = begin(field, replacingSelection: replacingSelection) else { return false }
        if let initial { publish([field: initial], field: field, ticket: ticket) }
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await operation { [weak self] value in
                    self?.publish([field: value], field: field, ticket: ticket)
                }
                try Task.checkCancellation(); self?.publish(result, field: field, ticket: ticket)
            }
            catch {
                guard let self else { return }
                let accepted = self.lock.withLock { () -> Bool in
                    guard self.generations[field] == ticket && !self.closed else { return false }
                    self.failure = "native_operation_failed"; return true
                }
                guard accepted else { return }
                let category = error is CancellationError ? "cancelled" : error is VortxNativeError ? VortxNativeError.diagnosticCode(error) : "transport_failed"
                let route = ["board", "search", "discover", "meta_details", "subtitles"].contains(field) ? field : "other"
                // Static categories only; provider URLs, headers, request paths and raw errors may
                // contain private account material and must never enter the diagnostic log.
                NSLog("[VortXNative] resource=%@ result=failed category=%@", route, category)
                var failure: [String: VortxJSON] = ["nativeError": .string("native_operation_failed"), "nativeErrorCategory": .string(category)]
                if field == "search" {
                    // Only the failed ticket may identify its query. Keep accepted peer pages
                    // available when a later catalogue fails outside the per-page error path.
                    guard let snapshot = self.lock.withLock({ () -> (VortxJSON, VortxJSON)? in
                        guard self.generations[field] == ticket, !self.closed, let selection = self.selections[field],
                              self.values[field]?["selected"] == selection else { return nil }
                        return (selection, self.values[field]?["catalogs"] ?? .array([]))
                    }) else { return }
                    failure["selected"] = snapshot.0
                    failure["catalogs"] = snapshot.1
                }
                self.publish([field: .object(failure)], field: field, ticket: ticket)
            }
        }
        lock.lock()
        if closed || generations[field] != ticket {
            lock.afterOutermostUnlock { task.cancel() }
        } else { tasks[field] = task }
        lock.unlock(); return true
    }
    /// One production publication decision, shared with bounded source-closure tests.
    /// `previous` and `previousRaw` are the originals saved before cache replacement;
    /// `acknowledged`/`acknowledgedRaw` belong to that same FIFO member's Session ACK.
    static func acknowledgedChangedFields(previous: [String: VortxJSON], acknowledged: [String: VortxJSON],
        previousRaw: [String: [String: VortxRawHostRegister]],
        acknowledgedRaw: [String: [String: VortxRawHostRegister]]) -> Set<String> {
        var changed = Set(acknowledged.compactMap { previous[$0.key] != $0.value ? $0.key : nil })
        if !sameAcknowledgedRawHostRegisters(previousRaw, acknowledgedRaw) { changed.insert("native_host_preferences") }
        return changed
    }

    /// Compare immutable evidence prepared by the original Session before publication.
    /// No decoding/canonicalization runs under F. Byte identity is a valid shortcut;
    /// semantic equality otherwise requires BOTH successful canonical caches. Missing
    /// caches never turn two different raw registers into an equal observation.
    static func sameAcknowledgedRawHostRegisters(
        _ previous: [String: [String: VortxRawHostRegister]],
        _ acknowledged: [String: [String: VortxRawHostRegister]]) -> Bool {
        guard Set(previous.keys) == Set(acknowledged.keys) else { return false }
        for (profile, fields) in previous {
            guard let current = acknowledged[profile], Set(fields.keys) == Set(current.keys) else { return false }
            for (field, register) in fields {
                guard VortxRawHostRegister.same(register, current[field]) else { return false }
            }
        }
        return true
    }

    private func enqueueMutation(type: String, raw: String, legacyMaterial: Data? = nil,
                                 actions: [String]? = nil, hostRemote: VortxJSON? = nil,
                                 hostEdits: [VortxNativeHostPreferences.Edit] = [],
                                 hostFieldCAS: VortxHostFieldCAS? = nil,
                                 checkpointValidator: (any VortxProspectiveCheckpointValidator)? = nil,
                                 legacyWatchlists: [UUID: [VortxNativeWatchlist.Entry]] = [:],
                                 admission: (@Sendable () throws -> Bool)? = nil,
                                 websiteEvents: [VortxJSON] = [], websiteAddonEvents: [VortxJSON] = [], websiteBaseline: VortxNativeProfileEditHost.Baselines = [:],
                                 sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil,
                                 fifoMember: VortxNativeFIFOAdmission.Member? = nil, forceProfileTransition: Bool = false,
                                 forceSubtitleOwnerTransition: Bool = false,
                                 flushing: HeldOwnerProgress? = nil, edition: EditionProgress? = nil,
                                 ownerOperation: (@Sendable () async throws -> Void)? = nil,
                                 completion: (@Sendable (Result<VortxJSON, Error>) -> Void)? = nil,
                                 hostRemoteRaw: Data? = nil) -> Bool {
        let waiting = type == "merge_native_sync" ? DispatchTime.now().uptimeNanoseconds : 0
        lock.lock(); defer { lock.unlock() }; guard !closed else { return false }
        let acquired = waiting == 0 ? 0 : DispatchTime.now().uptimeNanoseconds
        guard !checkpointReopenRequired else { return fail("checkpoint_uncertain_reopen_required") }
        if flushing == nil, !admitProgress(type: type, raw: raw), completion == nil { return true }
        let sample = flushing == nil ? lastProgressAdmission : flushing?.sample
        if type == "report_progress", let held = heldOwnerProgress {
            let old = try? JSONDecoder().decode(VortxJSON.self, from: Data(held.raw.utf8))
            let next = try? JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8))
            if old?["metaId"] != next?["metaId"] || old?["videoId"] != next?["videoId"] {
                guard flushHeldOwnerProgress() else { return false }
            }
        }
        if ownerHistoryActive, type == "report_progress", flushing == nil,
           completion == nil, fifoMember == nil, sourceAuthority == nil,
           let binding = watchlistBinding, let last = lastOwnerProgressCommit,
           ProcessInfo.processInfo.systemUptime - last < VortxNativeSession.progressCommitInterval {
            heldOwnerProgress = HeldOwnerProgress(sample: sample, raw: raw, binding: binding, edition: edition)
            return true // retained intent only; no native mutation/publication/ACK
        }
        if type != "report_progress", !flushHeldOwnerProgress() { return false }
        let queueMember: VortxNativeFIFOAdmission.Member
        let mutationAuthority: (any VortxMutationAuthority)?
        do {
            if let fifoMember {
                mutationAuthority = try mutationFIFO.capturedAuthority(for: fifoMember)
                queueMember = fifoMember
            } else { queueMember = try mutationFIFO.admit(); mutationAuthority = sourceAuthority }
        } catch {
            if let sample { recordProgressRejection(sample.binding, sample: sample, error: error) }
            return fail("native_fifo_unavailable")
        }
        if type == "report_progress" { heldOwnerProgress = nil }
        let predecessor = tasks["native_state"]
        let localWrite = !["get_state", "merge_native_sync", "bind_sync_scope"].contains(type)
        if localWrite { pendingLocalWrites += 1 }
        let ticket = UUID(); generations["native_state"] = ticket
        let profileTransition = forceProfileTransition || ["switch_profile", "delete_profile", "merge_native_sync", "patch_profile", "rebind_profile_account"].contains(type)
        let syncMerge = profileTransition && type == "merge_native_sync"
        // Separate from pendingProfileTransitions: add/bind and typed owner-route work
        // can replace accepted ownership without changing the selected profile.
        let subtitleOwnerTransition = profileTransition || forceSubtitleOwnerTransition
            || ["add_profile", "bind_sync_scope"].contains(type) || ownerOperation != nil
            || legacyMaterial != nil || hostRemote != nil
            || !websiteEvents.isEmpty || !websiteAddonEvents.isEmpty
        let subtitleRetirement = subtitleOwnerTransition
            ? CredentialPublicationOutbox.beginSubtitleRetirement(domain: sourceID) : nil
        if profileTransition { pendingProfileTransitions += 1 }
        if syncMerge {
            pendingSyncMerges += 1
            VXProbe.log("engine", "sync merge enqueued pendingTransitions=\(pendingProfileTransitions) syncMerges=\(pendingSyncMerges) lockWaitMs=\((acquired - waiting) / 1_000_000)")
        }
        let queued = syncMerge ? DispatchTime.now().uptimeNanoseconds : 0
        // These name no profile, so the kernel applies them to whoever is active when they run. The
        // merge ahead may have removed that profile: keep the viewer they were made for.
        let watcher = pendingSyncMerges > 0 && Self.watchIntents.contains(type) ? watchlistBinding : nil
        // State intents are FIFO, never latest-wins: dropping one would lose progress/profile edits.
        tasks["native_state"] = Task { [weak self] in
            await predecessor?.value
            if let subtitleRetirement {
                await CredentialPublicationOutbox.waitForSubtitleRetirement(subtitleRetirement)
            }
            defer {
                if let subtitleRetirement {
                    CredentialPublicationOutbox.finishSubtitleRetirement(subtitleRetirement)
                }
            }
            defer { queueMember.finish() }
            guard let self else { completion?(.failure(VortxNativeError.closed)); return }
            defer { if localWrite { self.lock.withLock { self.pendingLocalWrites -= 1 } } }
            var transitionReleased = false
            defer { if profileTransition && !transitionReleased { self.lock.withLock { self.pendingProfileTransitions -= 1; self.releaseSyncMerge(syncMerge) } } }
            var durableCommitted = false
            do {
                try Task.checkCancellation()
                try queueMember.begin()
                if fifoMember != nil { try mutationAuthority?.withActive {} }
                // Resource-backed gestures may wait behind an add-on/profile mutation.  Their
                // metadata was accepted for an earlier registry generation, so revalidate at
                // the FIFO boundary rather than treating the pre-enqueue check as durable.
                guard try admission?() ?? true, watcher == nil || self.watchlistBinding == watcher else {
                    _ = self.fail("stale_native_mutation")
                    completion?(.failure(VortxNativeError.superseded))
                    return
                }
                let priorPoint = edition.flatMap { callback in
                    self.lock.withLock { self.playback?["resumeById"]?[callback.id] }
                }
                let admitted = syncMerge ? DispatchTime.now().uptimeNanoseconds : 0
                if let ownerOperation { try await ownerOperation() }
                else {
                    _ = try await session.dispatch(actions ?? [raw], now: UInt64(Date().timeIntervalSince1970), legacyMaterial: legacyMaterial,
                        hostRemote: hostRemote, hostEdits: hostEdits, legacyWatchlists: legacyWatchlists,
                        websiteEvents: websiteEvents, websiteAddonEvents: websiteAddonEvents, websiteBaseline: websiteBaseline,
                        sourceAuthority: mutationAuthority, authenticatedSourceArchive: authenticatedSourceArchive,
                        hostFieldCAS: hostFieldCAS, checkpointValidator: checkpointValidator,
                        fifoAuthority: queueMember.runningAuthority, hostRemoteRaw: hostRemoteRaw,
                        reportAccountMergeFailure: type == "merge_native_sync" || hostRemoteRaw != nil || hostRemote != nil)
                }
                durableCommitted = true
                if syncMerge {
                    let committed = DispatchTime.now().uptimeNanoseconds
                    VXProbe.log("engine", "sync merge execution queueMs=\((admitted - queued) / 1_000_000) dispatchMs=\((committed - admitted) / 1_000_000)")
                }
                let addonSnapshot = try await session.librarySnapshot()
                let state = addonSnapshot.state
                let playback = addonSnapshot.playback
                let hostPublication = try await session.hostPreferencesPublication()
                let host = hostPublication.presentation
                let website = try await session.websiteEditOutcome()
                let ownPending = try await session.pendingOwnAccountOverlays()
                let sourceArchive = try await session.authenticatedSourceArchive()
                let websiteChanged = (!websiteEvents.isEmpty || !websiteAddonEvents.isEmpty) && self.lock.withLock {
                    self.values["native_state"]?["nativeSync"] != state["nativeSync"] ||
                        self.values["native_host_preferences"] != host || self.values["native_website_edits"] != website
                }
                let resourceChanged = self.lock.withLock { self.resourceIdentity(self.values["native_state"]) != self.resourceIdentity(state) }
                // Only the native registry query determines installed membership/order. It also
                // resolves own/share-primary before new-profile resource loads can be admitted.
                let replacement = resourceChanged ? try? await session.resourceRegistry() : nil
                if resourceChanged { await session.invalidateResources() }
                let publication = try self.lock.withLock { () -> (fields: [String: VortxJSON], changed: [String], receipt: ChangeReceipt?)? in
                    guard !self.closed else { return nil }
                    // Compare against the acknowledged cache before a resource identity change
                    // clears it. Progress and unchanged sync reads must not synthesize ctx events.
                    let previousValues = self.values
                    let previousRawHostRegisters = self.rawHostRegisters
                    let previousPlayback = self.playback, previousOwnerLibrary = self.ownerHistoryLibrary
                    let previousAddonInventories = self.addonInventories
                    let identityChanged = self.resourceIdentity(previousValues["native_state"]) != self.resourceIdentity(state)
                    let accountChanged = self.accountIdentity(self.values["native_state"]) != self.accountIdentity(state)
                    if accountChanged { self.accountEpoch = UUID() }
                    if accountChanged || self.values["native_state"]?["activeProfileId"] != state["activeProfileId"] {
                        self.watchlistProfileGeneration = UUID()
                    }
                    self.failure = nil
                    if ownerOperation != nil { self.ownerHistoryActive = true }
                    if self.ownerHistoryActive { self.ownerHistoryACKGeneration = UUID() }
                    if self.ownerHistoryActive, type == "report_progress" {
                        self.lastOwnerProgressCommit = ProcessInfo.processInfo.systemUptime
                    }
                    self.playback = playback
                    self.sourceArchive = sourceArchive
                    if identityChanged {
                        self.invalidateResourcePublications(); self.registryGeneration = UUID()
                        if let replacement { self.registry = replacement; self.resourceRegistryValid = true }
                        else { self.failure = "registry_unavailable" }
                    }
                    self.addonInventories = addonSnapshot.inventories
                    self.ownerHistoryLibrary = addonSnapshot.ownerHistoryLibrary
                    var fields: [String: VortxJSON]
                    do { fields = try self.stateFields(state) }
                    catch {
                        // A failed projection must keep the prior complete cached Library packet.
                        // Never pair new composed source rows with the previous accepted state.
                        self.playback = previousPlayback; self.ownerHistoryLibrary = previousOwnerLibrary
                        self.addonInventories = previousAddonInventories
                        throw error
                    }
                    fields["native_host_preferences"] = host
                    self.rawHostRegisters = hostPublication.rawRegisters
                    self.rawHostDocumentData = hostPublication.rawDocument
                    fields["native_website_edits"] = website
                    fields["native_own_overlay_pending"] = ownPending
                    var changedFields = Self.acknowledgedChangedFields(previous: previousValues, acknowledged: fields,
                        previousRaw: previousRawHostRegisters, acknowledgedRaw: hostPublication.rawRegisters)
                    // Two profiles may have identical add-on descriptors but different resource
                    // ownership. Their identity transition still requires one fenced ctx event.
                    if identityChanged { changedFields.insert("ctx") }
                    fields.forEach { self.values[$0.key] = $0.value }
                    #if os(tvOS)
                    if syncMerge { self.pendingShelfProjection = UUID() }
                    #endif
                    let changed = changedFields.sorted()
                    return (fields, changed, changed.isEmpty ? nil : self.makeChangeReceipt(changed))
                }
                // FIFO intents each publish their acknowledged state before the next task executes.
                // A later get_state must not hide the profile transition's accepted state.
                if profileTransition { self.lock.withLock { self.pendingProfileTransitions -= 1; self.releaseSyncMerge(syncMerge) }; transitionReleased = true }
                if let publication { self.stageChanged(publication.changed, receipt: publication.receipt) }
                guard publication != nil, let document = state["nativeSync"] else { throw VortxNativeError.closed }
                if let edition { edition.acknowledged(priorPoint, playback["resumeById"]?[edition.id]) }
                if ["report_progress", "mark_watched", "reset_watched"].contains(type) {
                    let count = playback["continueWatching"]?.array?.count ?? 0
                    let saved = publication?.fields["library"]?["catalog"]?.array?.count ?? 0
                    NSLog("[VortXNative] mutation=%@ result=acknowledged continueWatching=%ld savedLibrary=%ld", type, count, saved)
                }
                if let sample { self.clearRecoveredPosition(sample) }
                if type == "report_progress", hostEdits.isEmpty, !websiteChanged, let progressAccepted = self.progressAccepted {
                    self.stageAccepted(progressOnly: true, legacy: progressAccepted)
                } else if localWrite || !hostEdits.isEmpty || websiteChanged {
                    self.stageAccepted(progressOnly: false, legacy: self.mutationAccepted)
                }
                completion?(.success(document))
            } catch VortxNativeError.checkpointUncertain {
                if ownerOperation != nil {
                    let owns = await session.usesOwnerHistory()
                    self.lock.withLock { self.ownerHistoryActive = owns }
                }
                let uncertainSubtitleRetirement = self.lock.withLock {
                    self.checkpointReopenRequired = true; self.mutationFIFO.markUncertain()
                    return self.checkpointSubtitleRetirement
                }
                if let uncertainSubtitleRetirement {
                    await CredentialPublicationOutbox.waitForSubtitleRetirement(uncertainSubtitleRetirement)
                }
                if let sample { self.recordProgressRejection(sample.binding, sample: sample, error: VortxNativeError.checkpointUncertain) }
                _ = self.fail("checkpoint_uncertain_reopen_required"); completion?(.failure(VortxNativeError.checkpointUncertain))
            } catch {
                if ownerOperation != nil || self.lock.withLock({ self.ownerHistoryActive }) {
                    let status = await session.ownerHistoryRouteStatus()
                    let uncertainSubtitleRetirement = self.lock.withLock { () -> CredentialPublicationOutbox.SubtitleRetirement? in
                        self.ownerHistoryActive = status.ownsHistory
                        if status.requiresAuthenticatedReopen {
                            self.checkpointReopenRequired = true
                            self.mutationFIFO.markUncertain()
                            return self.checkpointSubtitleRetirement
                        }
                        return nil
                    }
                    if let uncertainSubtitleRetirement {
                        await CredentialPublicationOutbox.waitForSubtitleRetirement(uncertainSubtitleRetirement)
                    }
                    if status.requiresAuthenticatedReopen {
                        if let sample { self.recordProgressRejection(sample.binding, sample: sample, error: VortxNativeError.checkpointUncertain) }
                        _ = self.fail("checkpoint_uncertain_reopen_required")
                        completion?(.failure(VortxNativeError.checkpointUncertain))
                        return
                    }
                }
                if durableCommitted {
                    // The acknowledged snapshot exists, but its required projection failed. Do
                    // not relabel the previous/empty history as the successful new profile state.
                    let closeSubtitleRetirement = self.close()
                    await CredentialPublicationOutbox.waitForSubtitleRetirement(closeSubtitleRetirement)
                    _ = self.fail("native_projection_unavailable_reopen_required")
                } else {
                    if let sample { self.recordProgressRejection(sample.binding, sample: sample, error: error) }
                    _ = self.fail("native_mutation_failed")
                }
                completion?(.failure(error))
            }
        }
        return true
    }
    /// One playback tick reaches the engine through two lanes on Apple (the player's TimeChanged and the
    /// account save) as two identical report_progress mutations, and each mutation rewrites the whole sealed
    /// checkpoint. The second is dropped: same active profile and title (a movie's videoId equal to its metaId
    /// counts as none), within 3 s and 1.5 s of position of the last admitted report. Any other mutation, a
    /// different title or episode, or a real move still goes through. Caller holds `lock`.
    private struct ProgressAdmission: Sendable {
        let id = UUID()
        let binding: WatchlistBinding, metaId: String, videoId: String?, positionMs: UInt64, at: TimeInterval
    }
    struct ProgressSaveNotice: Sendable {
        let id = UUID()
        let requiresReopen: Bool
    }
    private var progressIssue: (binding: WatchlistBinding, sample: ProgressAdmission?, notice: ProgressSaveNotice)?
    var progressSaveNotice: ProgressSaveNotice? {
        lock.withLock {
            guard let issue = progressIssue, issue.binding == watchlistBinding else { return nil }
            return issue.notice
        }
    }
    private func recordProgressRejection(_ binding: WatchlistBinding, sample: ProgressAdmission?, error: Error) {
        lock.withLock {
            guard watchlistBinding == binding else { return }
            // Never re-submit the rejected action. Only its own duplicate guard may be released.
            if let sample, lastProgressAdmission?.id == sample.id { lastProgressAdmission = nil }
            guard !(error is CancellationError), (error as? VortxNativeError) != .superseded,
                  (error as? VortxNativeError) != .closed else { return }
            let reopen = checkpointReopenRequired
            if let issue = progressIssue, issue.binding == binding, issue.notice.requiresReopen == reopen,
               issue.sample?.metaId == sample?.metaId, issue.sample?.videoId == sample?.videoId { return }
            progressIssue = (binding, sample, ProgressSaveNotice(requiresReopen: reopen))
            stageProgressNotice()
        }
    }
    private func clearRecoveredPosition(_ sample: ProgressAdmission) {
        lock.withLock {
            guard let issue = progressIssue, !issue.notice.requiresReopen,
                  issue.binding == sample.binding, let failed = issue.sample,
                  failed.metaId == sample.metaId, failed.videoId == sample.videoId else { return }
            progressIssue = nil
            stageProgressNotice()
        }
    }
    /// Only changes to the warning reach the UI. They never pass through an acknowledgement callback.
    private func stageProgressNotice() {
        guard let deliver = sourceProgressNoticeDelivery?() else { return }
        lock.afterOutermostUnlock(deliver)
    }
    private var lastProgressAdmission: ProgressAdmission?
    private static let progressDuplicateWindow: TimeInterval = 3
    private static let progressDuplicateDistanceMs: UInt64 = 1_500
    private func admitProgress(type: String, raw: String) -> Bool {
        guard type == "report_progress",
              let action = try? JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8)),
              let metaId = string(action["metaId"]), let binding = watchlistBinding,
              let position = try? action["positionMs"]?.decode(UInt64.self) else {
            lastProgressAdmission = nil
            return true
        }
        let videoId = string(action["videoId"]).flatMap { $0 == metaId ? nil : $0 }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastProgressAdmission, last.binding == binding, last.metaId == metaId, last.videoId == videoId,
           now - last.at < Self.progressDuplicateWindow,
           (position > last.positionMs ? position - last.positionMs : last.positionMs - position) <= Self.progressDuplicateDistanceMs {
            return false
        }
        lastProgressAdmission = ProgressAdmission(binding: binding, metaId: metaId, videoId: videoId, positionMs: position, at: now)
        return true
    }
    /// Caller owns the existing Facade lock. Install on the SAME native_state FIFO before
    /// the following profile/control intent. Rejected/cancelled work never gets an ACK.
    private func flushHeldOwnerProgress() -> Bool {
        guard let held = heldOwnerProgress else { return true }
        heldOwnerProgress = nil
        let accepted = enqueueMutation(type: "report_progress", raw: held.raw,
            admission: { [weak self] in
                guard let self else { return false }
                return self.lock.withLock { self.watchlistBinding == held.binding }
            }, flushing: held, edition: held.edition)
        if !accepted { heldOwnerProgress = held }
        return accepted
    }
    /// Make progress the session held back durable now (player pause or close, app background or quit). It
    /// queues behind every mutation already admitted, and the next progress report is also written at once,
    /// so a save still on its way from the player is not held back either.
    func flushPendingProgress(completion: (@Sendable () -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !checkpointReopenRequired else { completion?(); return }
        guard flushHeldOwnerProgress() else { completion?(); return }
        lastOwnerProgressCommit = nil
        let binding = watchlistBinding
        guard let queueMember = try? mutationFIFO.admit() else { completion?(); return }
        let predecessor = tasks["native_state"]
        tasks["native_state"] = Task { [weak self] in
            await predecessor?.value
            defer { queueMember.finish() }
            guard let self else { completion?(); return }
            do {
                try Task.checkCancellation()
                try queueMember.begin()
                try await self.session.flushPendingProgress()
            }
            catch VortxNativeError.checkpointUncertain {
                let uncertainSubtitleRetirement = self.lock.withLock {
                    self.checkpointReopenRequired = true; self.mutationFIFO.markUncertain()
                    return self.checkpointSubtitleRetirement
                }
                if let uncertainSubtitleRetirement {
                    await CredentialPublicationOutbox.waitForSubtitleRetirement(uncertainSubtitleRetirement)
                }
                if let binding { self.recordProgressRejection(binding, sample: nil, error: VortxNativeError.checkpointUncertain) }
                _ = self.fail("checkpoint_uncertain_reopen_required")
            } catch {
                if let binding { self.recordProgressRejection(binding, sample: nil, error: error) }
                _ = self.fail("native_progress_flush_failed")
            }
            completion?()
        }
    }
    /// Resource-backed public actions need a durable result, unlike synchronous UI wires whose
    /// Bool only reports admission.  In particular, a registry may change while this intent is
    /// waiting behind another state mutation; report that rejection to the card caller.
    private func enqueueWatchedMutation(type: String, actions: [String], admission: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            let admitted = enqueueMutation(type: type, raw: "", actions: actions, admission: admission, completion: { result in
                switch result {
                case .success: continuation.resume(returning: true)
                case .failure: continuation.resume(returning: false)
                }
            })
            if !admitted { continuation.resume(returning: false) }
        }
    }
    /// A remote watch must still match the reviewed local point at FIFO admission.
    /// Reuse the cancellable import authority through the durable checkpoint as well.
    func applyServerWatch(_ action: VortxJSON, expected: WatchlistBinding,
                          source: any VortxMutationAuthority,
                          matches: @escaping @Sendable (VortxJSON) -> Bool) async -> Bool {
        guard case .string(let type) = action["type"], type == "mark_watched" || type == "reset_watched" else { return false }
        return await applyWatchImport(action, type: type, expected: expected, source: source, matches: matches)
    }

    /// Only the two projections built from validated entries may cross this boundary.
    /// Supply the profile from the initiating view's binding even when the file came from another device.
    func applyHistoryFile(_ document: VortxJSON, expected: WatchlistBinding,
                          source: any VortxMutationAuthority,
                          checkpointValidator: (any VortxProspectiveCheckpointValidator)?,
                          matches: @escaping @Sendable (VortxJSON) -> Bool) async -> Bool {
        guard case .object(let log) = document["log"], !log.isEmpty, log.count <= 50_000,
              case .object(let contexts) = document["contexts"], contexts.keys == log.keys,
              log.values.allSatisfy({ row in
                  guard case .object(let fields) = row else { return false }
                  return fields.count == 4 && fields["resume_ms"] != nil && fields["resume_at"] != nil
                      && fields["watched_at"] != nil && fields["times_watched"] != nil
              }) else { return false }
        let type = "merge_watch_document"
        let action: VortxJSON = .object(["type": .string(type), "profileId": .string(expected.profileID),
                                         "log": .object(log), "contexts": .object(contexts)])
        return await applyWatchImport(action, type: type, expected: expected, source: source,
                                      checkpointValidator: checkpointValidator, matches: matches)
    }

    private func applyWatchImport(_ action: VortxJSON, type: String, expected: WatchlistBinding,
                                  source: any VortxMutationAuthority,
                                  checkpointValidator: (any VortxProspectiveCheckpointValidator)? = nil,
                                  matches: @escaping @Sendable (VortxJSON) -> Bool) async -> Bool {
        guard !Task.isCancelled, let bytes = try? JSONEncoder().encode(action) else { return false }
        let authority = ImportCommitAuthority(source: source)
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                let accepted = enqueueMutation(type: type, raw: String(decoding: bytes, as: UTF8.self),
                                                checkpointValidator: checkpointValidator, admission: { [weak self] in
                    guard let self, self.watchlistBinding == expected,
                          let state = self.playbackSnapshot(expected: expected) else { return false }
                    try authority.withActive {}
                    return matches(state)
                }, sourceAuthority: authority, completion: { result in
                    switch result {
                    case .success: continuation.resume(returning: true)
                    case .failure: continuation.resume(returning: false)
                    }
                })
                if !accepted { continuation.resume(returning: false) }
            }
        }, onCancel: { authority.cancel() })
    }

    /// Merge the fresh authenticated remote carrier and export only the accepted CRDT document.
    /// This shares the exact FIFO with profile/progress intents; a stale read cannot overwrite a
    /// concurrent local change, and a failed merge/checkpoint never becomes an outgoing snapshot.
    func mergeSyncDocument(_ remote: VortxJSON?, legacyMaterial: Data? = nil) async throws -> VortxJSON {
        let action = remote.map { VortxJSON.object(["type": .string("merge_native_sync"), "document": $0]) }
            ?? .object(["type": .string("get_state")])
        let raw = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            if !enqueueMutation(type: remote == nil ? "get_state" : "merge_native_sync", raw: raw, legacyMaterial: legacyMaterial,
                                completion: { continuation.resume(with: $0) }) {
                continuation.resume(throwing: VortxNativeError.closed)
            }
        }
    }
    /// One durable transaction contains both private-kernel state and public host preferences.
    /// Its returned carrier is read only after the same FIFO's merge/checkpoint acknowledgement.
    struct HostAccountReceipt: Sendable {
        let presentation: VortxJSON
        let rawHost: Data
    }
    func mergeAccountDocument(_ remote: VortxJSON?, hostRemote: VortxJSON?, legacyMaterial: Data?,
                              hostEdits: [VortxNativeHostPreferences.Edit] = [], websiteEvents: [VortxJSON] = [], websiteAddonEvents: [VortxJSON] = [],
                              legacyWatchlists: [UUID: [VortxNativeWatchlist.Entry]] = [:],
                              websiteBaseline: VortxNativeProfileEditHost.Baselines = [:],
                              sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil) async throws -> VortxJSON {
        try await mergeAccountDocumentReceipt(remote, hostRemote: hostRemote, legacyMaterial: legacyMaterial,
            hostEdits: hostEdits, websiteEvents: websiteEvents, websiteAddonEvents: websiteAddonEvents,
            legacyWatchlists: legacyWatchlists, websiteBaseline: websiteBaseline, sourceAuthority: sourceAuthority,
            authenticatedSourceArchive: authenticatedSourceArchive).presentation
    }
    func mergeAccountDocumentReceipt(_ remote: VortxJSON?, hostRemote: VortxJSON?, legacyMaterial: Data?,
                              hostEdits: [VortxNativeHostPreferences.Edit] = [], websiteEvents: [VortxJSON] = [], websiteAddonEvents: [VortxJSON] = [],
                              legacyWatchlists: [UUID: [VortxNativeWatchlist.Entry]] = [:],
                              websiteBaseline: VortxNativeProfileEditHost.Baselines = [:],
                              sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil, hostRemoteRaw: Data? = nil) async throws -> HostAccountReceipt {
        let started = DispatchTime.now().uptimeNanoseconds
        let action = remote.map { VortxJSON.object(["type": .string("merge_native_sync"), "document": $0]) }
            ?? .object(["type": .string("get_state")])
        let raw = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
        let encoded = DispatchTime.now().uptimeNanoseconds
        return try await withCheckedThrowingContinuation { continuation in
            defer {
                let enqueued = DispatchTime.now().uptimeNanoseconds
                VXProbe.log("engine", "sync merge preparation encodeMs=\((encoded - started) / 1_000_000) enqueueMs=\((enqueued - encoded) / 1_000_000) main=\(Thread.isMainThread ? 1 : 0)")
            }
            if !enqueueMutation(type: remote == nil ? "get_state" : "merge_native_sync", raw: raw, legacyMaterial: legacyMaterial,
                                hostRemote: hostRemote, hostEdits: hostEdits, legacyWatchlists: legacyWatchlists, websiteEvents: websiteEvents, websiteAddonEvents: websiteAddonEvents, websiteBaseline: websiteBaseline,
                                sourceAuthority: sourceAuthority, authenticatedSourceArchive: authenticatedSourceArchive, completion: { [weak self] result in
                switch result {
                case .success(let native):
                    guard let self else { continuation.resume(throwing: VortxNativeError.closed); return }
                    guard let receipt = self.lock.withLock({ () -> HostAccountReceipt? in
                        guard let host = self.values["native_host_preferences"], let rawHost = self.rawHostDocumentData else { return nil }
                        let website = self.values["native_website_edits"] ?? .object([:])
                        return .init(presentation: .object(["nativeSync": native, "nativeHostPreferences": host,
                            "profileEditResults": website]), rawHost: rawHost)
                    }) else { continuation.resume(throwing: VortxNativeError.closed); return }
                    continuation.resume(returning: receipt)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }, hostRemoteRaw: hostRemoteRaw) { continuation.resume(throwing: VortxNativeError.closed) }
        }
    }
    func mutateProfiles(_ actions: [VortxJSON], hostEdits: [VortxNativeHostPreferences.Edit], expectedProfileID: String, expectedAccountGeneration: UUID,
                        preferenceAdmission: (@Sendable (VortxJSON, VortxJSON) -> Bool)? = nil,
                        sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); defer { lock.unlock() }
            guard !closed, accountEpoch == expectedAccountGeneration, pendingProfileTransitions == 0, values["native_state"]?["activeProfileId"] == .string(expectedProfileID),
                  actions.allSatisfy({ ["add_profile", "patch_profile", "delete_profile", "switch_profile", "rebind_profile_account"].contains(string($0["type"]) ?? "") }) else { continuation.resume(throwing: VortxNativeError.superseded); return }
            do {
                let raw = try actions.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
                let admission: (@Sendable () throws -> Bool)?
                if let preferenceAdmission {
                    admission = { [weak self] in
                        guard let self else { return false }
                        let context = self.lock.withLock { () -> (VortxJSON, VortxJSON)? in
                            guard !self.closed, self.accountEpoch == expectedAccountGeneration,
                                  let state = self.values["native_state"], state["activeProfileId"] == .string(expectedProfileID),
                                  let host = self.values["native_host_preferences"] else { return nil }
                            return (state, host)
                        }
                        guard let context else { return false }
                        // The acknowledged FIFO snapshot is immutable. Evaluate the composed
                        // Bridge/credential fence outside this lock to avoid lock-order inversion.
                        return preferenceAdmission(context.0, context.1)
                    }
                } else { admission = nil }
                if !enqueueMutation(type: "patch_profile", raw: "", actions: raw, hostEdits: hostEdits,
                                    admission: admission,
                                    sourceAuthority: sourceAuthority, authenticatedSourceArchive: authenticatedSourceArchive,
                                    completion: { result in continuation.resume(with: result.map { _ in () }) }) {
                    continuation.resume(throwing: VortxNativeError.closed)
                }
            } catch { continuation.resume(throwing: error) }
        }
    }
    func setWatchlist(_ entry: VortxNativeWatchlist.Entry, present: Bool, expected: WatchlistBinding) async throws -> Bool {
        guard let profile = UUID(uuidString: expected.profileID) else { throw VortxNativeError.invalidSnapshot }
        let field = try VortxNativeWatchlist.field(id: entry.id, type: entry.type)
        let value: VortxJSON = present ? try VortxNativeWatchlist.value(entry) : .null
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); defer { lock.unlock() }
            guard watchlistBinding == expected else { continuation.resume(throwing: VortxNativeError.superseded); return }
            if !enqueueMutation(type: "edit_watchlist", raw: "", actions: [],
                hostEdits: [.init(profileID: expected.profileID, fields: [field: value])], admission: { [weak self] in
                    guard let self else { return false }
                    return try self.lock.withLock {
                        guard self.watchlistBinding == expected, let host = self.values["native_host_preferences"] else { return false }
                        let entries = try VortxNativeWatchlist.entries(host: host, profileID: profile)
                        if present, !entries.contains(where: { $0.id == entry.id && $0.type == entry.type }), entries.count >= VortxNativeWatchlist.displayCap {
                            throw VortxNativeWatchlist.Failure.capacity
                        }
                        return true
                    }
                }, completion: { [weak self] result in
                    do {
                        _ = try result.get()
                        guard let self else { throw VortxNativeError.closed }
                        let membership = try self.lock.withLock {
                            guard self.watchlistBinding == expected, let host = self.values["native_host_preferences"] else { throw VortxNativeError.superseded }
                            return try VortxNativeWatchlist.entries(host: host, profileID: profile).contains { $0.id == entry.id && $0.type == entry.type }
                        }
                        continuation.resume(returning: membership)
                    } catch { continuation.resume(throwing: error) }
                }) { continuation.resume(throwing: VortxNativeError.closed) }
        }
    }
    /// One `forYou.` profile field (interests or a smart collection). Same fence as `setWatchlist`:
    /// the edit lands only for the profile and account generation it was captured on, and the
    /// continuation resumes after the durable commit, not on admission.
    func setForYouField(_ field: String, value: VortxJSON, expected: WatchlistBinding) async throws {
        try VortxNativeHostPreferences.validateForYouField(field, value: value)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); defer { lock.unlock() }
            guard watchlistBinding == expected else { continuation.resume(throwing: VortxNativeError.superseded); return }
            if !enqueueMutation(type: "edit_for_you", raw: "", actions: [],
                hostEdits: [.init(profileID: expected.profileID, fields: [field: value])], admission: { [weak self] in
                    guard let self else { return false }
                    return self.lock.withLock { self.watchlistBinding == expected }
                }, completion: { result in continuation.resume(with: result.map { _ in () }) }) {
                continuation.resume(throwing: VortxNativeError.closed)
            }
        }
    }
    /// The UI cache may still be showing a previous inventory after the registry advances.
    func addonOrderIsCurrent(_ urls: [String], registry expected: RegistryBinding) -> Bool {
        lock.withLock {
            guard !checkpointReopenRequired, resourceRegistryValid, registryBinding == expected,
                  let state = values["native_state"], let owner = addonOwner(for: state) else { return false }
            return installedAddonURLs(state: state, owner: owner) == urls
        }
    }

    /// Inspect every live profile's unfiltered membership under one admitted generation.
    /// The caller gets a verdict, never another profile's descriptors or account details.
    func playlistInventoriesMatch(generation: UUID, _ accepts: (String) -> Bool) -> Bool {
        lock.withLock {
            guard !checkpointReopenRequired, resourceRegistryValid,
                  let registry = registryBinding, registry.generation == generation,
                  registry.profileID == registry.scope.ownerProfileID,
                  let state = values["native_state"], case .object(let roster) = state["roster"]?["profiles"],
                  addonOwner(for: state) == registry.profileID else { return false }
            let active = roster.filter { $0.value["deleted"] != .bool(true) }
            guard active[registry.profileID] != nil, Set(active.keys) == Set(addonInventories.keys) else { return false }
            for (id, profile) in active {
                guard profile["addons"] == .string("own") || profile["addons"] == .string("share_primary"),
                      let urls = installedAddonURLs(state: state, owner: id),
                      urls.allSatisfy(accepts) else { return false }
            }
            return true
        }
    }

    /// A synchronous UI admission receipt, not a durable-write acknowledgement. The native FIFO
    /// owns persistence and rejects stale profile gestures before resolving their effective bucket.
    func reorderAddonURLs(_ urls: [String], profileID: String, expectedGeneration: UUID? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, pendingProfileTransitions == 0,
              values["native_state"]?["activeProfileId"] == .string(profileID),
              let binding = values["native_state"]?["roster"]?["profiles"]?[profileID]?["addons"],
              [.string("own"), .string("share_primary")].contains(binding),
              urls.allSatisfy({ !$0.isEmpty }), Set(urls).count == urls.count else { return fail("stale_or_invalid_addon_order") }
        let bucket = binding == .string("share_primary") ? session.scope.ownerProfileID : profileID
        let action: VortxJSON = .object(["type": .string("reorder_addons"), "profileId": .string(bucket), "transportUrls": .array(urls.map(VortxJSON.string))])
        guard let data = try? JSONEncoder().encode(action) else { return false }
        let raw = String(decoding: data, as: UTF8.self)
        // Both a card and the full order editor may only submit their own bucket.
        // Shared profiles save personal ranking overrides in ProfileStore.
        let generation = expectedGeneration ?? registryGeneration
        guard bucket == profileID, resourceRegistryValid, registryGeneration == generation,
              values["native_state"]?["roster"]?["profiles"]?[profileID]?["parental"]?["kids"] != .bool(true) else {
            return fail("stale_or_invalid_addon_order")
        }
        return enqueueMutation(type: "reorder_addons", raw: raw, admission: { [weak self] in
            guard let self else { return false }
            return self.lock.withLock {
                !self.closed && self.resourceRegistryValid && self.registryGeneration == generation
                    && self.values["native_state"]?["activeProfileId"] == .string(profileID)
                    && self.values["native_state"].flatMap(self.addonOwner) == profileID
            }
        })
    }
    /// Deliberate authenticated owner import. Keep every existing live member and its position,
    /// append new imported identities in source order, and commit the complete batch before success.
    /// Only this Facade's own durable add-on completion constructs this stage receipt.
    /// It authorizes deliberate post-own-ACK capture, never recovery from a rejected source.
    struct OwnerAddonImportReceipt: Sendable {
        fileprivate let facade: ObjectIdentifier
        fileprivate let binding: WatchlistBinding
        fileprivate let registry: RegistryBinding
        fileprivate let state: VortxJSON
        fileprivate init(facade: ObjectIdentifier, binding: WatchlistBinding, registry: RegistryBinding, state: VortxJSON) {
            self.facade = facade; self.binding = binding; self.registry = registry; self.state = state
        }
    }
    @discardableResult func importOwnerAddons(_ imported: [VortxJSON], expectedProfileID: String, expectedAccountGeneration: UUID,
                           sourceAuthority: any VortxMutationAuthority) async throws -> OwnerAddonImportReceipt {
        let operationAuthority = ImportCommitAuthority(source: sourceAuthority)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OwnerAddonImportReceipt, Error>) in
                lock.lock(); defer { lock.unlock() }
                let owner = session.scope.ownerProfileID
                guard !closed, accountEpoch == expectedAccountGeneration, pendingProfileTransitions == 0,
                      values["native_state"]?["activeProfileId"] == .string(expectedProfileID),
                      let state = values["native_state"], let current = installedAddonURLs(state: state, owner: owner) else {
                    continuation.resume(throwing: VortxNativeError.superseded); return
                }
                let capturedRegistry = registryGeneration
                do {
                    var order = current, identities = Set(current.compactMap(addonMemberKey)), seen = Set<String>()
                    var actions: [VortxJSON] = []
                    for addon in imported {
                        guard let descriptor = addonDescriptor(addon), let identity = addonMemberKey(descriptor.url), seen.insert(identity).inserted else {
                            throw VortxNativeError.invalidResponse
                        }
                        actions.append(.object(["type": .string("install_addon"), "profileId": .string(owner), "addon": addon]))
                        if identities.insert(identity).inserted { order.append(descriptor.url) }
                    }
                    if order != current {
                        actions.append(.object(["type": .string("reorder_addons"), "profileId": .string(owner), "transportUrls": .array(order.map(VortxJSON.string))]))
                    }
                    if actions.isEmpty { actions = [.object(["type": .string("get_state")])] }
                    let raw = try actions.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
                    guard enqueueMutation(type: "import_owner_addons", raw: "", actions: raw, admission: { [weak self] in
                        guard let self else { return false }
                        return self.lock.withLock {
                            !self.closed && self.accountEpoch == expectedAccountGeneration && self.pendingProfileTransitions == 0
                                && self.registryGeneration == capturedRegistry
                                && self.values["native_state"]?["activeProfileId"] == .string(expectedProfileID)
                        }
                    }, sourceAuthority: operationAuthority, completion: { [weak self] result in
                        do {
                            _ = try result.get()
                            guard let self else { throw VortxNativeError.closed }
                            let receipt = try self.lock.withLock { () throws -> OwnerAddonImportReceipt in
                                guard !self.closed, self.accountEpoch == expectedAccountGeneration,
                                      let binding = self.watchlistBinding, let registry = self.registryBinding,
                                      binding.profileID == expectedProfileID,
                                      let state = self.values["native_state"] else { throw VortxNativeError.superseded }
                                return OwnerAddonImportReceipt(facade: ObjectIdentifier(self),
                                    binding: binding, registry: registry, state: state)
                            }
                            continuation.resume(returning: receipt)
                        } catch { continuation.resume(throwing: error) }
                    }) else {
                        throw VortxNativeError.closed
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }, onCancel: { operationAuthority.cancel() })
    }
    /// Recheck a confirmed batch after earlier queued history work and retain cancellation
    /// through the same checkpoint as the existing per-episode mutation.
    struct WatchedReview: Sendable {
        private let operation: ImportCommitAuthority
        var source: any VortxMutationAuthority { operation }
        let matches: @Sendable () -> Bool

        init(source: any VortxMutationAuthority, matches: @escaping @Sendable () -> Bool) {
            operation = ImportCommitAuthority(source: source)
            self.matches = matches
        }

        func cancel() { operation.cancel() }
    }

    /// Apply a complete, already-resolved episode inventory in one kernel transaction.  Series
    /// actions deliberately contain only opaque IDs supplied by the current metadata response:
    /// a title-level mark would incorrectly claim future or unavailable episodes are watched.
    func setWatchedVideos(metaID: String, videoIDs: [String], name: String, type: String, poster: String?, watched: Bool,
                          profileID: String, expectedAccountGeneration: UUID,
                          reviewed: WatchedReview? = nil, completion: (@Sendable (Result<VortxJSON, Error>) -> Void)? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard accountEpoch == expectedAccountGeneration else { return fail("stale_watched_account") }
        let members = Set(videoIDs.filter { !$0.isEmpty })
        // Preserve the reviewed episode order. Lexical order puts episode 10 before 2.
        guard reviewed == nil || (watched && members.count == videoIDs.count) else {
            return fail("invalid_watched_inventory")
        }
        let uniqueIDs = reviewed == nil ? members.sorted() : videoIDs
        guard !closed, pendingOwnerTransitions == 0,
              values["native_state"]?["activeProfileId"] == .string(profileID), !uniqueIDs.isEmpty,
              let inventory = acceptedMetadataInventory(metaID: metaID, type: type),
              Set(uniqueIDs).isSubset(of: Set(inventory)) else {
            return fail("stale_or_empty_watched_inventory")
        }
        let generation = registryGeneration
        do {
            let actions = try uniqueIDs.map { videoID -> String in
                let action: VortxJSON = .object([
                    "type": .string(watched ? "mark_watched" : "reset_watched"),
                    "metaId": .string(metaID), "videoId": .string(videoID), "name": .string(name),
                    "metadata": .object(["type": .string(type), "poster": poster.map(VortxJSON.string) ?? .null]),
                ])
                return String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
            }
            return enqueueMutation(type: watched ? "mark_watched" : "reset_watched", raw: "", actions: actions,
                                   admission: { [weak self] in
                guard let self, reviewed?.matches() != false else { return false }
                try reviewed?.source.withActive {}
                return self.lock.withLock {
                    guard !self.closed, self.accountEpoch == expectedAccountGeneration,
                          self.resourceRegistryValid, self.registryGeneration == generation,
                          self.values["native_state"]?["activeProfileId"] == .string(profileID),
                          let current = self.acceptedMetadataInventory(metaID: metaID, type: type) else { return false }
                    return Set(uniqueIDs).isSubset(of: Set(current))
                }
            }, sourceAuthority: reviewed?.source, completion: completion)
        } catch { return fail("invalid_watched_inventory") }
    }
    /// Shares the exact metadata/registry fences with bulk watched intents, but reports durable
    /// rejection to a manual episode caller instead of treating FIFO admission as success.
    func setWatchedVideosAcknowledged(metaID: String, videoIDs: [String], name: String, type: String, poster: String?, watched: Bool,
                                      profileID: String, expectedAccountGeneration: UUID, reviewed: WatchedReview? = nil) async throws {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let admitted = setWatchedVideos(metaID: metaID, videoIDs: videoIDs, name: name, type: type, poster: poster,
                    watched: watched, profileID: profileID, expectedAccountGeneration: expectedAccountGeneration,
                    reviewed: reviewed,
                    completion: { continuation.resume(with: $0.map { _ in () }) })
                if !admitted {
                    continuation.resume(throwing: requiresCheckpointReopen ? VortxNativeError.checkpointUncertain : VortxNativeError.superseded)
                }
            }
        }, onCancel: { reviewed?.cancel() })
    }
    /// Card actions may not have a resident detail page. Resolve their exact metadata through the
    /// native resource host without publishing into the navigation slot, then recheck the captured
    /// profile and registry generation before one atomic episode transaction is admitted.
    func resolveAndSetWatchedVideos(metaID: String, type: String, name: String, poster: String?, watched: Bool,
                                    profileID: String, expectedAccountGeneration: UUID, season: Int? = nil) async -> Bool {
        let captured: (UUID, [VortxResourceAddon])? = lock.withLock {
            guard !closed, accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0, resourceRegistryValid,
                  values["native_state"]?["activeProfileId"] == .string(profileID) else { return nil }
            return (registryGeneration, registry)
        }
        guard let captured else { return fail("stale_watched_resolution") }
        // libraryMetadata owns a unique resource-host slot.  In particular, this must not use
        // loadMeta: that owns the visible meta_details slot and would cancel/clobber navigation.
        guard let meta = try? await session.libraryMetadata(id: metaID, type: type, profileID: profileID, addons: captured.1) else {
            return fail("watched_metadata_unavailable")
        }
        let ids = (meta["videos"]?.array ?? []).filter { season == nil || (try? $0["season"]?.decode(Int.self)) == season }.compactMap { string($0["id"]) }
        guard !ids.isEmpty else { return fail("watched_metadata_unavailable") }
        let actions: [String]? = lock.withLock {
            guard !closed, accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0, registryGeneration == captured.0,
                  values["native_state"]?["activeProfileId"] == .string(profileID) else {
                _ = fail("stale_watched_resolution"); return nil
            }
            do {
                return try Array(Set(ids)).sorted().map { videoID in
                    let action: VortxJSON = .object(["type": .string(watched ? "mark_watched" : "reset_watched"), "metaId": .string(metaID), "videoId": .string(videoID), "name": .string(name), "metadata": .object(["type": .string(type), "poster": poster.map(VortxJSON.string) ?? .null])])
                    return String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
                }
            } catch { _ = fail("invalid_watched_inventory"); return nil }
        }
        guard let actions else { return false }
        return await enqueueWatchedMutation(type: watched ? "mark_watched" : "reset_watched", actions: actions,
                                            admission: { [weak self] in
            guard let self else { return false }
            return self.lock.withLock {
                !self.closed && self.accountEpoch == expectedAccountGeneration
                    && self.resourceRegistryValid
                    && self.registryGeneration == captured.0
                    && self.values["native_state"]?["activeProfileId"] == .string(profileID)
            }
        })
    }
    /// Metadata comes only from the accepted native registry. The return value acknowledges the
    /// durable FIFO add, not merely HTTP success or UI dispatch. Legacy recovery may only confirm
    /// existing native membership; it cannot manufacture a new save over a native removal.
    func addCatalogItem(id: String, type: String, profileID: String, allowInsert: Bool, expectedAccountGeneration: UUID) async throws -> Bool {
        let captured = try lock.withLock { () -> (UUID, [VortxResourceAddon], Bool) in
            guard !closed, accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0, resourceRegistryValid,
                  values["native_state"]?["activeProfileId"] == .string(profileID) else { throw VortxNativeError.superseded }
            let saved = values["native_state"]?["libraries"]?[profileID]?["items"]?.array?.contains {
                $0["kind"] == .string("standard") && $0["id"] == .string(id) && $0["type"] == .string(type)
            } == true
            return (registryGeneration, registry, saved)
        }
        if captured.2 { return true }
        guard allowInsert else { return false }
        let meta = try await session.libraryMetadata(id: id, type: type, profileID: profileID, addons: captured.1)
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); defer { lock.unlock() }
            guard !closed, accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0, resourceRegistryValid, registryGeneration == captured.0,
                  values["native_state"]?["activeProfileId"] == .string(profileID) else {
                continuation.resume(throwing: VortxNativeError.superseded); return
            }
            var fields: [String: VortxJSON] = ["kind": .string("standard"), "id": .string(id), "type": .string(type),
                                               "name": meta["name"]!, "poster": meta["poster"] ?? .null]
            if let genres = LibraryGenreFacts.wire(LibraryGenreFacts.acceptedMetadata(meta, id: id, type: type)) {
                fields["genres"] = genres
            }
            let item = VortxJSON.object(fields)
            let action: VortxJSON = .object(["type": .string("add_library_item"), "profileId": .string(profileID), "item": item])
            do {
                let raw = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
                guard enqueueMutation(type: "add_library_item", raw: raw, completion: { result in continuation.resume(with: result.map { _ in true }) }) else {
                    continuation.resume(throwing: VortxNativeError.closed); return
                }
            } catch { continuation.resume(throwing: error) }
        }
    }
    /// A manual library gesture is complete only after its checkpoint and accepted projection.
    /// Bind the intent at both enqueue and execution so a queued profile switch cannot redirect it.
    func setLibraryMembership(id: String, type: String, name: String, poster: String?, genres: [String]? = nil, present: Bool,
                              profileID: String, expectedAccountGeneration: UUID) async throws {
        guard !id.isEmpty, !type.isEmpty, !name.isEmpty else { throw VortxNativeError.invalidResponse }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); defer { lock.unlock() }
            guard !closed else { continuation.resume(throwing: VortxNativeError.closed); return }
            guard !checkpointReopenRequired else { continuation.resume(throwing: VortxNativeError.checkpointUncertain); return }
            guard accountEpoch == expectedAccountGeneration, pendingOwnerTransitions == 0,
                  values["native_state"]?["activeProfileId"] == .string(profileID) else {
                continuation.resume(throwing: VortxNativeError.superseded); return
            }
            let profileGeneration = watchlistProfileGeneration
            var item: [String: VortxJSON] = ["kind": .string("standard"), "id": .string(id), "type": .string(type),
                                            "name": .string(name), "poster": poster.map(VortxJSON.string) ?? .null]
            if let facts = LibraryGenreFacts.wire(genres) { item["genres"] = facts }
            let action: VortxJSON = present
                ? .object(["type": .string("add_library_item"), "profileId": .string(profileID),
                           "item": .object(item)])
                : .object(["type": .string("remove_library_item"), "profileId": .string(profileID),
                           "key": .string(type + ":" + id)])
            do {
                let raw = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
                let accepted = enqueueMutation(type: present ? "add_library_item" : "remove_library_item", raw: raw,
                    admission: { [weak self] in
                        guard let self else { return false }
                        return self.lock.withLock {
                            !self.closed && !self.checkpointReopenRequired && self.accountEpoch == expectedAccountGeneration
                                && self.watchlistProfileGeneration == profileGeneration
                                && self.values["native_state"]?["activeProfileId"] == .string(profileID)
                        }
                    }, completion: { continuation.resume(with: $0.map { _ in () }) })
                if !accepted { continuation.resume(throwing: VortxNativeError.closed) }
            } catch { continuation.resume(throwing: error) }
        }
    }
    /// Profile admission waits for durable state FIFO work, never unrelated provider responses.
    func settleNativeMutations() async {
        let pending = lock.withLock { tasks["native_state"] }
        await pending?.value
    }
    /// Testing/integration receipt: waits for currently admitted operations, never launches UI/media.
    func settled() async {
        let pending = lock.withLock { Array(tasks.values) }
        for task in pending { await task.value }
    }

    func dispatchSearch(data: Data, registry expected: RegistryBinding, hidden: Set<String>,
                        owner: @escaping @Sendable () -> Bool) -> Bool {
        guard owner() else { return false }
        return lock.withLock {
            guard viewerBinding == expected else { return false }
            return dispatchLocked(data: data, field: "search", audience: .init(hidden: hidden, current: owner))
        }
    }
    func dispatch(data: Data, field: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return dispatchLocked(data: data, field: field, focusedLookup: nil)
    }

    private func dispatchLocked(data: Data, field: String?, focusedLookup: VortxProviderLegPolicy.SourceLookup? = nil,
                                audience: SearchAudience? = nil) -> Bool {
        guard !closed else { return false }
        guard let action = try? JSONDecoder().decode(VortxJSON.self, from: data),
              let name = string(action["action"]) else { return fail("invalid_action") }
        let field = field ?? "ctx"
        if name == "Unload", ["board", "search", "discover", "meta_details", "subtitles", "player"].contains(field) {
            guard let ticket = begin(field) else { return false }
            _ = lock.withLock { selections.removeValue(forKey: field) }
            if field == "search" { self.searchAudience = nil }
            publish([field: .object(["selected": .null, "catalogs": .array([]), "metaItems": .array([]), "streams": .array([]), "metaStreams": .array([])])], field: field, ticket: ticket)
            return true
        }
        // Explicit native action admission. No authentication/session-token operation is translated.
        if name == "Vortx", let native = action["args"], let type = string(native["type"]),
           Self.nativeActions.contains(type), let encoded = try? JSONEncoder().encode(native) {
            let raw = String(decoding: encoded, as: UTF8.self)
            return enqueueMutation(type: type, raw: raw)
        }
        // UI translations below refer to the currently published profile/selection. While a queued
        // transition is unsettled, do not infer whether a gesture belongs to the old or new profile.
        // A same-owner sync merge keeps both. Projections bind the acknowledged owner and registry
        // generation, and add-on edits check for a settled registry themselves.
        if lock.withLock({ pendingOwnerTransitions > 0 }) {
            return fail("profile_transition_pending")
        }
        if name == "Ctx", string(action["args"]?["action"]) == "LibraryItemMarkAsWatched",
           let id = string(action["args"]?["args"]?["id"]), case .bool(let watched) = action["args"]?["args"]?["is_watched"] {
            var intent: [String: VortxJSON] = ["type": .string(watched ? "mark_watched" : "reset_watched"), "metaId": .string(id)]
            if let video = action["args"]?["args"]?["videoId"] ?? action["args"]?["args"]?["video_id"] {
                guard string(video) != nil else { return fail("invalid_episode_identity") }; intent["videoId"] = video
            }
            let native: VortxJSON = .object(["action": .string("Vortx"), "args": .object(intent)])
            guard let bytes = try? JSONEncoder().encode(native) else { return false }; return dispatch(data: bytes, field: "native_state")
        }
        if name == "Ctx", let subaction = string(action["args"]?["action"]),
           ["InstallAddon", "InstallAddonLocal", "ReplaceAddon", "ReplaceAddonLocal", "UninstallAddon", "UninstallAddonLocal"].contains(subaction) {
            return dispatchAddonMutation(subaction: subaction, args: action["args"]?["args"],
                                         expectedRegistry: action["args"]?["expectedRegistry"])
        }
        if name == "Ctx", let subaction = string(action["args"]?["action"]), ["AddToLibrary", "RemoveFromLibrary"].contains(subaction) {
            let state = lock.withLock { values["native_state"] }
            guard let profile = string(state?["activeProfileId"]) else { return fail("missing_profile") }
            var native: [String: VortxJSON] = ["profileId": .string(profile)]
            if subaction == "AddToLibrary" {
                guard let meta = action["args"]?["args"], let id = string(meta["id"]), let type = string(meta["type"]), let title = string(meta["name"]) else { return fail("invalid_library_meta") }
                native["type"] = .string("add_library_item")
                var item: [String: VortxJSON] = ["kind": .string("standard"), "id": .string(id), "type": .string(type),
                                               "name": .string(title), "poster": meta["poster"] ?? .null]
                if let facts = LibraryGenreFacts.wire(LibraryGenreFacts.acceptedMetadata(meta, id: id, type: type)) {
                    item["genres"] = facts
                }
                native["item"] = .object(item)
            } else {
                guard let id = string(action["args"]?["args"]) else { return fail("invalid_library_id") }
                let matches = state?["libraries"]?[profile]?["items"]?.array?.filter { $0["id"] == .string(id) && $0["kind"] == .string("standard") } ?? []
                // A watched-only Library title is removed under its own watch type (the engine records it).
                let watchedType = matches.isEmpty ? VortxNativePreviouslyWatched.type(of: id, playback: lock.withLock { playback }) : nil
                guard let type = matches.count == 1 ? string(matches[0]["type"]) : watchedType else { return fail("ambiguous_library_id") }
                native["type"] = .string("remove_library_item"); native["key"] = .string(type + ":" + id)
            }
            guard let bytes = try? JSONEncoder().encode(VortxJSON.object(["action": .string("Vortx"), "args": .object(native)])) else { return false }
            return dispatch(data: bytes, field: "native_state")
        }
        if name == "MetaDetails", let subaction = string(action["args"]?["action"]), ["MarkAsWatched", "MarkVideoAsWatched"].contains(subaction) {
            let detail = lock.withLock { values["meta_details"] }
            guard let metaID = string(detail?["selected"]?["metaPath"]?["id"]) else { return fail("missing_meta_selection") }
            let arguments = action["args"]?["args"]
            let watched: VortxJSON? = subaction == "MarkAsWatched" ? arguments : arguments?.array?.last
            guard case .bool(let marked) = watched else { return fail("invalid_watched_intent") }
            var native: [String: VortxJSON] = ["type": .string(marked ? "mark_watched" : "reset_watched"), "metaId": .string(metaID)]
            if subaction == "MarkVideoAsWatched" {
                guard let video = string(arguments?.array?.first?["id"]) else { return fail("invalid_episode_identity") }; native["videoId"] = .string(video)
            }
            guard let bytes = try? JSONEncoder().encode(VortxJSON.object(native)) else { return false }
            return enqueueMutation(type: marked ? "mark_watched" : "reset_watched", raw: String(decoding: bytes, as: UTF8.self))
        }
        let model = string(action["args"]?["model"])
        if ["board", "search", "discover", "meta_details", "subtitles"].contains(field),
           !lock.withLock({ resourceRegistryValid }) { return fail("registry_rebind_required") }
        if name == "Load", model == "Player", field == "player", let selected = action["args"]?["args"],
           let meta = try? path(selected["metaRequest"]?["path"]), let stream = try? path(selected["streamRequest"]?["path"]),
           meta.resource == .meta, stream.resource == .stream, meta.type == stream.type,
           selected["stream"] != nil, lock.withLock({ resourceRegistryValid }) {
            guard let ticket = begin(field) else { return false }
            lock.withLock { selections[field] = selected }
            publish([field: .object(["selected": selected])], field: field, ticket: ticket)
            return true
        }
        if name == "Player", string(action["args"]?["action"]) == "TimeChanged", field == "player" {
            let selected = lock.withLock { selections["player"] }
            guard let metaID = string(selected?["metaRequest"]?["path"]?["id"]),
                  let videoID = string(selected?["streamRequest"]?["path"]?["id"]),
                  let time = try? action["args"]?["args"]?["time"]?.decode(UInt64.self),
                  let duration = try? action["args"]?["args"]?["duration"]?.decode(UInt64.self), duration > 0 else { return fail("invalid_player_progress") }
            guard let mediaType = selected?["metaRequest"]?["path"]?["type"] else { return fail("invalid_player_type") }
            let readyMeta = values["meta_details"]?["metaItems"]?.array?.compactMap { $0["content"]?["content"] }.first { $0["id"] == .string(metaID) }
            let native: VortxJSON = .object(["type": .string("report_progress"), "metaId": .string(metaID), "videoId": .string(videoID),
                                           "name": readyMeta?["name"] ?? .string(metaID), "positionMs": .unsigned(time), "durationMs": .unsigned(duration),
                                           "metadata": .object(["type": mediaType, "poster": readyMeta?["poster"] ?? .null])])
            guard let bytes = try? JSONEncoder().encode(native) else { return false }
            return enqueueMutation(type: "report_progress", raw: String(decoding: bytes, as: UTF8.self))
        }
        if name == "Load", model == "CatalogsWithExtra", ["board", "search"].contains(field) {
            let selection = action["args"]?["args"] ?? .object([:])
            let extra = (try? selection["extra"]?.decode([[String]].self)) ?? []
            guard extra.contains(where: { $0.first == "search" }) == (field == "search"),
                  field != "search" || !editingSearch, let ticket = begin(field) else { return false }
            if field == "search" { searchAudience = audience }
            selections[field] = selection
            let loading = catalogRequests(extra: extra, type: string(selection["type"])).compactMap { try? loadingEntry($0.0, $0.1) }
            publish([field: .object(["selected": selection, "catalogs": .array(loading.map { .array([$0]) })])], field: field, ticket: ticket)
            return true
        }
        if name == "CatalogsWithExtra", string(action["args"]?["action"]) == "LoadRange", ["board", "search"].contains(field) {
            let selection = lock.withLock { selections[field] }
            guard let selection, let screen = VortxNativeSession.CatalogScreen(rawValue: field) else { return fail("missing_selection") }
            let extra = (try? selection["extra"]?.decode([[String]].self)) ?? []
            let catalogs = catalogRequests(extra: extra, type: string(selection["type"]))
            let start = (try? action["args"]?["args"]?["start"]?.decode(Int.self)) ?? 0
            let end = (try? action["args"]?["args"]?["end"]?.decode(Int.self)) ?? catalogs.count
            guard start >= 0, end >= start else { return fail("invalid_range") }
            let previous = values[field]
            guard let profile = string(values["native_state"]?["activeProfileId"]) else { return fail("missing_profile") }
            let access = catalogAdmission(field)
            return enqueue(field, replacingSelection: false) { [self] publish in
                [field: try await session.loadCatalogs(screen, catalogs: catalogs, selection: selection,
                    range: start...end, previous: previous, expectedProfileID: profile, access: access, onUpdate: publish)]
            }
        }
        if name == "CatalogsWithExtra", string(action["args"]?["action"]) == "LoadNextPage", ["board", "search"].contains(field) {
            guard let index = try? action["args"]?["args"]?.decode(Int.self), index >= 0,
                  let rows = values[field]?["catalogs"]?.array, index < rows.count,
                  let screen = VortxNativeSession.CatalogScreen(rawValue: field) else { return fail("invalid_catalog_page") }
            // A page must not replace the range's screen ticket while other initial rows are
            // still loading. CoreBridge queues that intent and retries it once the range settles.
            guard !rows.contains(where: { $0.array?.contains { $0["content"]?["type"] == .string("Loading") } == true })
            else { return fail("catalog_range_loading") }
            guard let (pages, next) = catalogPagePlan(rows[index].array ?? [], field: field, index: index) else { return true }
            guard let loading = try? loadingEntry(next.0, next.1) else { return fail("invalid_catalog_page") }
            var pendingRows = rows
            pendingRows[index] = .array(pages + [loading])
            let pending: VortxJSON = .object(["selected": values[field]?["selected"] ?? .null, "catalogs": .array(pendingRows)])
            let access = catalogAdmission(field)
            return enqueue(field, initial: pending, replacingSelection: false) { [self] in
                [field: try await session.loadCatalog(screen, request: next.1, addons: [next.0], append: true, access: access)]
            }
        }
        if name == "Load", model == "MetaDetails", field == "meta_details" {
            guard let request = try? path(action["args"]?["args"]?["metaPath"]) else { return fail("invalid_meta_path") }
            let streamValue = action["args"]?["args"]?["streamPath"]
            let stream = streamValue == nil || streamValue == .null ? nil : try? path(streamValue)
            if streamValue != nil && streamValue != .null && stream == nil { return fail("invalid_stream_path") }
            let liveProvider = action["args"]?["args"]?["liveProvider"]
            let onDemandProvider = action["args"]?["args"]?["onDemandProvider"]
            let addons: [VortxResourceAddon]
            if let onDemandProvider {
                guard let source = VortxOnDemandProvider.select(onDemandProvider, request: request,
                    stream: stream, live: liveProvider, registry: registrySnapshot) else { return fail("invalid_on_demand_source") }
                addons = [source]
            } else if let liveProvider {
                // A Live selection only narrows this acknowledged registry. It cannot supply a URL
                // or silently turn a removed, malformed or ambiguous station into an open search.
                guard case .string(let token) = liveProvider, token.utf8.count == 64,
                      ["tv", "channel", "channels", "linear", "iptv", "live"].contains(request.type.lowercased()),
                      stream?.type == request.type, stream?.id == request.id else { return fail("invalid_live_station") }
                addons = registrySnapshot.filter { addon in
                    SHA256.hash(data: Data(addon.transportUrl.utf8)).map { String(format: "%02x", $0) }.joined() == token
                }
                guard addons.count == 1 else { return fail("invalid_live_station") }
            } else { addons = registrySnapshot }
            guard let loading = try? VortxResourceProjection.DetailRows(request: request, stream: stream, addons: addons).value
            else { return fail("invalid_meta_path") }
            guard let profile = string(values["native_state"]?["activeProfileId"]) else { return fail("missing_profile") }
            // Dispatch owns the lock: capture the preceding value and acknowledged owner together.
            // A queued sync is not a new owner; committed identity changes retire these generations
            // and the enqueue publication ticket, including profile/account/registry A -> B -> A.
            let previous = values[field], account = accountEpoch
            let profileGeneration = watchlistProfileGeneration, capturedRegistry = registryGeneration
            let project: @Sendable (VortxJSON) -> VortxJSON = { [weak self] incoming in
                guard let self else { return incoming }
                return self.lock.withLock {
                    let current = !self.closed && self.resourceRegistryValid
                        && self.accountEpoch == account && self.watchlistProfileGeneration == profileGeneration
                        && self.registryGeneration == capturedRegistry
                        && self.values["native_state"]?["activeProfileId"] == .string(profile)
                    let sameProvider = previous?["selected"]?["liveProvider"] == liveProvider
                        && previous?["selected"]?["onDemandProvider"] == onDemandProvider
                    let projected = VortxMetaLoadingProjection.retainingReadyMetadata(previous: previous,
                        incoming: incoming, ownerIsCurrent: current && sameProvider)
                    guard liveProvider != nil || onDemandProvider != nil, case .object(var frame) = projected,
                          case .object(var selected) = frame["selected"] else { return projected }
                    if let liveProvider { selected["liveProvider"] = liveProvider }
                    if let onDemandProvider { selected["onDemandProvider"] = onDemandProvider }
                    frame["selected"] = .object(selected)
                    return .object(frame)
                }
            }
            return enqueue(field, initial: project(loading)) { [self] publish in
                _ = try await session.loadMeta(request: request, stream: stream, addons: addons,
                    focusedLookup: focusedLookup, expectedProfileID: profile, onUpdate: { value in publish(project(value)) })
                return [:] // The final provider already published the settled frame.
            }
        }
        if name == "Load", model == "CatalogWithFilters", field == "discover" {
            let supplied = action["args"]?["args"]?["request"]
            if let generation = action["args"]?["args"]?["pageGeneration"] {
                guard values[field]?["catalog"]?.array?.last?["pageGeneration"] == generation,
                      supplied != nil, supplied == values[field]?["retryRequest"] else { return false }
            }
            let requests = catalogRequests(extra: [], type: nil)
            let chosen: (VortxResourceAddon, VortxResourceRequest)?
            if let supplied, let request = try? path(supplied["path"]), !request.extra.contains(where: { $0.first == "search" }),
               let addon = registrySnapshot.first(where: { .string($0.transportUrl) == supplied["base"] }), validCatalogRequest(request, addon: addon) { chosen = (addon, request) }
            else if supplied == nil { chosen = requests.first } else { return fail("invalid_catalog_request") }
            guard let chosen else {
                guard let ticket = begin(field) else { return false }
                publish([field: .object(["catalog": .array([]), "selectable": .object([
                    "types": .array([]), "catalogs": .array([]), "extra": .array([]), "next_page": .null])])], field: field, ticket: ticket)
                return true
            }
            let previous = values[field]?["catalog"]?.array ?? []
            let retryPage = supplied != nil && supplied == values[field]?["retryRequest"]
                && chosen.1.extra.contains { $0.first == "skip" }
                && previous.first?["request"] != supplied
            if !retryPage && chosen.1.extra.contains(where: { $0.first == "skip" }) { return false }
            return enqueueDiscover(chosen: chosen, requests: requests, append: retryPage)
        }
        if name == "CatalogWithFilters", string(action["args"]?["action"]) == "LoadNextPage", field == "discover" {
            guard let pages = values[field]?["catalog"]?.array else { return fail("missing_selection") }
            if let generation = action["args"]?["pageGeneration"], pages.last?["pageGeneration"] != generation {
                return false
            }
            guard let next = nextCatalogPage(pages) else { return true }
            return enqueueDiscover(chosen: next, requests: catalogRequests(extra: [], type: nil), append: true)
        }
        if name == "Load", model == "LibraryWithFilters", field == "library" {
            let request = action["args"]?["args"]?["request"]
            guard let state = values["native_state"], let value = libraryProjection(state: state, request: request) else {
                return fail("unsupported_library_filter")
            }
            // An equal read must leave the original host receipt current. The bridge decodes
            // that receipt off-main, and an equal replacement emits no legacy field callback.
            libraryRequest = request
            if values[field] == value { failure = nil; return true }
            guard let ticket = begin(field) else { return fail("unsupported_library_filter") }
            publish([field: value], field: field, ticket: ticket); return true
        }
        if name == "Load", model == "LocalSearch", field == "local_search" {
            guard let ticket = begin(field) else { return false }
            publish([field: .object(["searchResults": .array([])])], field: field, ticket: ticket); return true
        }
        if name == "Search", field == "local_search" {
            guard let query = string(action["args"]?["searchQuery"]),
                  let maxResults = try? action["args"]?["maxResults"]?.decode(Int.self), (1...100).contains(maxResults),
                  let state = values["native_state"], let projection = localSearchProjection(state: state, query: query, maxResults: maxResults),
                  let ticket = begin(field) else { return fail("invalid_local_search_request") }
            publish([field: projection], field: field, ticket: ticket); return true
        }
        if name == "Load", model == "Subtitles", field == "subtitles", let request = try? path(action["args"]?["args"]) {
            let addons = registrySnapshot
            return enqueue(field) { [self] in [field: try await session.loadSubtitles(request: request, addons: addons)] }
        }
        return fail("unsupported_action")
    }
    private static let nativeActions: Set<String> = ["add_profile", "switch_profile", "delete_profile", "set_parental", "set_ranking_prefs", "report_progress", "mark_watched", "reset_watched", "remove_from_continue_watching", "merge_watch_state", "merge_watch_document", "link_resume_identity", "get_state", "bind_sync_scope", "merge_native_sync", "patch_profile", "rebind_profile_account", "install_addon", "remove_addon", "reorder_addons", "add_library_item", "remove_library_item"]
    private func addonOwner(for state: VortxJSON) -> String? {
        guard let active = string(state["activeProfileId"]),
              let binding = state["roster"]?["profiles"]?[active]?["addons"],
              [.string("own"), .string("share_primary")].contains(binding) else { return nil }
        return binding == .string("share_primary") ? session.scope.ownerProfileID : active
    }
    /// CoreBridge verifies the fetched response before it reaches this adapter.  Revalidate the
    /// immutable transport identity and the manifest's required human/API identity here as well,
    /// because a raw Ctx action can otherwise bypass that async installer boundary.
    private func addonDescriptor(_ value: VortxJSON?) -> (url: String, addon: VortxJSON)? {
        guard let url = string(value?["transportUrl"]), addonMemberKey(url) != nil,
              let manifest = value?["manifest"], case .object = manifest,
              let id = string(manifest["id"]), !id.isEmpty, let name = string(manifest["name"]), !name.isEmpty else { return nil }
        return (url, .object(["transportUrl": .string(url), "manifest": manifest]))
    }
    /// Kernel membership keys fold only URL scheme and host. The descriptor keeps the original
    /// transport URL, including path and presentation casing, for actions and resource hosting.
    private func addonMemberKey(_ url: String) -> String? {
        VortxNativeWebsiteAddonEdits.memberKey(url)
    }
    /// The input comparison ties this caller to the acknowledged operation; it does not compare
    /// unsupported wire fields with the canonical manifest or reproduce the kernel normalizer.
    func confirmsInstalledAddon(_ identity: String, submittedManifest: VortxJSON) -> Bool {
        lock.withLock {
            guard !closed, pendingProfileTransitions == 0, resourceRegistryValid,
                  let receipt = addonConfirmation, receipt.operation == addonOperation,
                  receipt.account == accountEpoch, receipt.registry == registryGeneration,
                  receipt.url == identity, receipt.submittedManifest == submittedManifest,
                  let state = values["native_state"], string(state["activeProfileId"]) == receipt.profile,
                  addonOwner(for: state) == receipt.owner,
                  addonInventories[receipt.owner]?.contains(receipt.acceptedDescriptor) == true else { return false }
            return true
        }
    }
    /// Only a committed removal can authorise the converter to release an IPTV playlist.
    /// A missing URL alone can also mean a profile change or a failed registry refresh.
    func confirmsRemovedAddon(_ url: String, from previous: UUID) -> Bool {
        lock.withLock {
            guard !closed, !checkpointReopenRequired, resourceRegistryValid, pendingProfileTransitions == 0,
                  let receipt = addonRemoval, receipt.operation == addonOperation, receipt.account == accountEpoch,
                  receipt.previous == previous, receipt.registry == registryGeneration, receipt.url == url,
                  let state = values["native_state"], state["activeProfileId"] == .string(receipt.profile),
                  addonOwner(for: state) == receipt.profile, let key = addonMemberKey(url),
                  let current = installedAddonURLs(state: state, owner: receipt.profile) else { return false }
            return !current.contains { addonMemberKey($0) == key }
        }
    }
    private func dispatchAddonMutation(subaction: String, args: VortxJSON?, expectedRegistry: VortxJSON? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // A rejected or superseding call cannot borrow the previous operation's acknowledgement.
        addonConfirmation = nil; addonOperation = UUID()
        addonRemoval = nil
        let operation = addonOperation, account = accountEpoch, viewer = watchlistProfileGeneration
        guard !closed, pendingProfileTransitions == 0,
              expectedRegistry == nil || expectedRegistry == .string(registryGeneration.uuidString),
              let state = values["native_state"], let owner = addonOwner(for: state),
              let profile = string(state["activeProfileId"]), profile == owner,
              let record = state["roster"]?["profiles"]?[profile],
              record["deleted"] != .bool(true), record["parental"]?["kids"] != .bool(true) else {
            return fail("stale_or_invalid_addon_owner")
        }
        guard let current = installedAddonURLs(state: state, owner: owner) else { return fail("invalid_native_addon_inventory") }
        // A queued removal must not catch a replacement at the same URL. Independent new
        // installs can still follow each other without invalidating the next one in a batch.
        let generation = registryGeneration
        let newInstall = subaction == "InstallAddon" || subaction == "InstallAddonLocal"
        let admission: @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.lock.withLock {
                guard !self.closed, self.accountEpoch == account, self.watchlistProfileGeneration == viewer,
                      newInstall || self.registryGeneration == generation,
                      let live = self.values["native_state"], live["activeProfileId"] == .string(profile),
                      self.addonOwner(for: live) == owner,
                      let active = live["roster"]?["profiles"]?[profile] else { return false }
                return active["deleted"] != .bool(true) && active["parental"]?["kids"] != .bool(true)
            }
        }
        func editable(_ url: String, reviewed: VortxJSON?) -> Bool {
            guard let row = addonInventories[owner]?.first(where: { string($0["transportUrl"]) == url }),
                  row["manifest"] == reviewed?["manifest"] else { return false }
            return row["flags"]?["protected"] != .bool(true)
        }
        func raw(_ action: VortxJSON) throws -> String { String(decoding: try JSONEncoder().encode(action), as: UTF8.self) }
        func enqueueInstall(type: String, actions: [String], descriptor: (url: String, addon: VortxJSON)) -> Bool {
            enqueueMutation(type: type, raw: "", actions: actions, admission: admission, completion: { [weak self] result in
                guard case .success = result, let self else { return }
                self.lock.withLock {
                    guard !self.closed, self.pendingProfileTransitions == 0,
                          self.addonOperation == operation, self.accountEpoch == account,
                          self.string(self.values["native_state"]?["activeProfileId"]) == profile,
                          self.values["native_state"].flatMap(self.addonOwner) == owner,
                          let accepted = self.addonInventories[owner]?.first(where: { self.string($0["transportUrl"]) == descriptor.url }),
                          let submitted = descriptor.addon["manifest"] else { return }
                    self.addonConfirmation = .init(operation: operation, account: account, profile: profile, owner: owner,
                                                  registry: self.registryGeneration, url: descriptor.url,
                                                  submittedManifest: submitted, acceptedDescriptor: accepted)
                }
            })
        }
        do {
            switch subaction {
            case "InstallAddon", "InstallAddonLocal":
                guard let descriptor = addonDescriptor(args), let identity = addonMemberKey(descriptor.url),
                      !current.contains(where: { addonMemberKey($0) == identity }) else {
                    return fail("invalid_or_duplicate_addon")
                }
                return enqueueInstall(type: "install_addon", actions: [try raw(.object([
                    "type": .string("install_addon"), "profileId": .string(owner), "addon": descriptor.addon,
                ]))], descriptor: descriptor)
            case "UninstallAddon", "UninstallAddonLocal":
                guard let descriptor = addonDescriptor(args), editable(descriptor.url, reviewed: args) else {
                    return fail("unknown_addon_identity")
                }
                return enqueueMutation(type: "remove_addon", raw: try raw(.object([
                    "type": .string("remove_addon"), "profileId": .string(owner), "transportUrl": .string(descriptor.url),
                ])), admission: admission, completion: { [weak self] result in
                    guard case .success = result, let self else { return }
                    self.lock.withLock {
                        guard self.addonOperation == operation, self.accountEpoch == account,
                              self.watchlistProfileGeneration == viewer, self.registryGeneration != generation else { return }
                        self.addonRemoval = (operation, account, profile, generation, self.registryGeneration, descriptor.url)
                    }
                })
            case "ReplaceAddon", "ReplaceAddonLocal":
                // Validate both immutable identities before queuing any removal.  `dispatch` runs
                // the whole list against one throwaway runtime, so an install/reorder failure leaves
                // the old membership, order and visible registry untouched.
                guard let old = addonDescriptor(args?["old"]), editable(old.url, reviewed: args?["old"]), let new = addonDescriptor(args?["new"]),
                      let oldIdentity = addonMemberKey(old.url), let newIdentity = addonMemberKey(new.url),
                      let oldIndex = current.firstIndex(where: { addonMemberKey($0) == oldIdentity }),
                      (oldIdentity == newIdentity || !current.contains(where: { addonMemberKey($0) == newIdentity })) else {
                    return fail("invalid_addon_replacement")
                }
                var order = current; order[oldIndex] = new.url
                let install = VortxJSON.object(["type": .string("install_addon"), "profileId": .string(owner), "addon": new.addon])
                let remove = VortxJSON.object(["type": .string("remove_addon"), "profileId": .string(owner), "transportUrl": .string(old.url)])
                let reorder = VortxJSON.object(["type": .string("reorder_addons"), "profileId": .string(owner), "transportUrls": .array(order.map(VortxJSON.string))])
                // Case-only scheme/host changes address one kernel membership key. Remove that
                // key before installing its replacement; install-then-remove would tombstone the
                // newly written record and make the following canonical reorder fail.
                let actions = oldIdentity == newIdentity ? [remove, install, reorder] : [install, remove, reorder]
                return enqueueInstall(type: "replace_addon", actions: try actions.map(raw), descriptor: new)
            default: return fail("unsupported_addon_mutation")
            }
        } catch { return fail("invalid_addon_mutation") }
    }
    /// Resource registry omits profile-disabled add-ons. Kernel reorder requires every live
    /// owner-bucket identity exactly once, so mutation order comes from the unfiltered CRDT map.
    private func installedAddonURLs(state: VortxJSON, owner: String) -> [String]? {
        guard state == values["native_state"], let rows = addonInventories[owner] else { return nil }
        let urls = rows.compactMap { string($0["transportUrl"]) }
        guard urls.count == rows.count, Set(urls.compactMap(addonMemberKey)).count == rows.count else { return nil }
        return urls
    }
    private func acceptedMetadataInventory(metaID: String, type: String) -> [String]? {
        guard let detail = values["meta_details"], detail["selected"]?["metaPath"]?["id"] == .string(metaID),
              detail["selected"]?["metaPath"]?["type"] == .string(type) else { return nil }
        let ready = detail["metaItems"]?.array?.compactMap { $0["content"]?["content"] }.first {
            $0["id"] == .string(metaID) && $0["type"] == .string(type)
        }
        guard let ready else { return nil }
        let inventory = ready["videos"]?.array?.compactMap { string($0["id"]) }.filter { !$0.isEmpty } ?? []
        return inventory.isEmpty ? nil : inventory
    }
    private func catalogDefinition(_ request: VortxResourceRequest, addon: VortxResourceAddon) -> VortxJSON? {
        addon.manifest?["catalogs"]?.array?.first { $0["id"] == .string(request.id) && $0["type"] == .string(request.type) }
    }
    /// Match the settings manifest decoder before admitting a search extra. An omitted
    /// resource list is a supported legacy shape. An explicit list can only narrow it.
    private func offersSearch(_ catalog: VortxJSON, addon: VortxResourceAddon) -> Bool {
        guard let type = string(catalog["type"]), !type.isEmpty, string(catalog["id"])?.isEmpty == false else { return false }
        func includesType(_ types: VortxJSON?) -> Bool {
            // A persisted catalogue can encode omitted type and resource lists as [].
            // Still require the exact catalogue's Search extra and respect nonempty limits.
            guard let types else { return true }
            guard let entries = types.array else { return false }
            return entries.isEmpty || (entries.allSatisfy { $0.stringValue != nil } && entries.contains(.string(type)))
        }
        if let types = addon.manifest?["types"], types != .null, !includesType(types) { return false }
        if let resources = addon.manifest?["resources"], resources != .null, resources.array?.isEmpty != true {
            guard resources.array?.contains(where: {
                $0 == .string("catalog") || ($0["name"] == .string("catalog") && includesType($0["types"]))
            }) == true else { return false }
        }
        for name in ["extraRequired", "extraSupported"] {
            if let raw = catalog[name], raw.array?.allSatisfy({ $0.stringValue?.isEmpty == false }) != true { return false }
        }
        guard let extras = (catalog["extra"] ?? .array([])).array else { return false }
        var names = Set<String>()
        for definition in extras {
            guard let name = string(definition["name"]), !name.isEmpty, names.insert(name).inserted else { return false }
            if let value = definition["isRequired"], value != .null {
                guard case .bool = value else { return false }
            }
            if let options = definition["options"], options != .null,
               options.array?.allSatisfy({ $0.stringValue != nil }) != true { return false }
        }
        return true
    }

    private func federatedSearchChoice(_ addon: VortxResourceAddon) -> SearchChoice? {
        guard searchAudience?.hidden.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)) != true,
              let choice = installedSearchChoice(for: addon.transportUrl), !choice.explicitOnly else { return nil }
        return choice
    }

    private func validCatalogRequest(_ request: VortxResourceRequest, addon: VortxResourceAddon) -> Bool {
        guard request.resource == .catalog, let definition = catalogDefinition(request, addon: addon) else { return false }
        if request.extra.contains(where: { $0.first == "search" }) {
            guard let choice = federatedSearchChoice(addon),
                  choice.allows(request.type), offersSearch(definition, addon: addon) else { return false }
        }
        return validCatalogExtras(request.extra, definition: definition)
    }
    private func validCatalogExtras(_ values: [[String]], definition: VortxJSON) -> Bool {
        guard values.allSatisfy({ $0.count == 2 }), Set(values.map { $0[0] }).count == values.count else { return false }
        let extras = definition["extra"]?.array ?? []
        let required = definition["extraRequired"]?.array ?? []
        var supported = Set(extras.compactMap { string($0["name"]) } + (definition["extraSupported"]?.array ?? []).compactMap { string($0) })
        // Some legacy manifests declare Search only as a requirement. Never infer a filter or offset.
        if required.contains(.string("search")) { supported.insert("search") }
        guard values.allSatisfy({ supported.contains($0[0]) }),
              required.allSatisfy({ name in values.contains { .string($0[0]) == name } }),
              extras.filter({ $0["isRequired"] == .bool(true) }).allSatisfy({ definition in values.contains { .string($0[0]) == definition["name"] } }) else { return false }
        for extra in values {
            if extra[0] == "search", extra[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            if extra[0] == "skip", UInt64(extra[1]) == nil { return false }
            if let options = extras.first(where: { $0["name"] == .string(extra[0]) })?["options"]?.array,
               !options.contains(.string(extra[1])) { return false }
        }
        return true
    }
    private func catalogRequest(_ addon: VortxResourceAddon, _ request: VortxResourceRequest) -> VortxJSON {
        .object(["base": .string(addon.transportUrl), "path": (try? VortxResourceProjection.path(request)) ?? .null])
    }
    /// Failures retry exactly the planned request. An initial failure has no preceding
    /// offset, so revalidate its row against the current selection and installed registry.
    private func catalogPagePlan(_ pages: [VortxJSON], field: String, index: Int)
        -> ([VortxJSON], (VortxResourceAddon, VortxResourceRequest))? {
        guard let last = pages.last else { return nil }
        guard last["content"]?["type"] == .string("Err") else {
            return nextCatalogPage(pages).map { (pages, $0) }
        }
        let preceding = Array(pages.dropLast())
        let next: (VortxResourceAddon, VortxResourceRequest)
        if preceding.isEmpty {
            guard let selection = selections[field], values[field]?["selected"] == selection else { return nil }
            let extras = (try? selection["extra"]?.decode([[String]].self)) ?? []
            let plan = catalogRequests(extra: extras, type: string(selection["type"]))
            guard plan.indices.contains(index), validCatalogRequest(plan[index].1, addon: plan[index].0) else { return nil }
            next = plan[index]
        } else {
            guard let request = nextCatalogPage(preceding) else { return nil }
            next = request
        }
        guard last["request"] == catalogRequest(next.0, next.1) else { return nil }
        return (preceding, next)
    }

    private func nextCatalogPage(_ pages: [VortxJSON]) -> (VortxResourceAddon, VortxResourceRequest)? {
        guard let last = pages.last, last["content"]?["type"] == .string("Ready"),
              let items = last["content"]?["content"]?.array, !items.isEmpty,
              let request = try? path(last["request"]?["path"]),
              let addon = registrySnapshot.first(where: { .string($0.transportUrl) == last["request"]?["base"] }),
              let definition = catalogDefinition(request, addon: addon),
              (definition["extra"]?.array ?? []).contains(where: { $0["name"] == .string("skip") }) || (definition["extraSupported"]?.array ?? []).contains(.string("skip")) else { return nil }
        let offset = request.extra.first(where: { $0.first == "skip" }).flatMap { UInt64($0[1]) } ?? 0
        let sourceCount = last["content"]?["sourceCount"]?.projectedUInt64 ?? UInt64(items.count)
        let (next, overflow) = offset.addingReportingOverflow(sourceCount)
        guard !overflow else { return nil }
        let result = VortxResourceRequest(resource: .catalog, type: request.type, id: request.id,
                                         extra: request.extra.filter { $0.first != "skip" } + [["skip", String(next)]])
        return validCatalogRequest(result, addon: addon) ? (addon, result) : nil
    }
    private func discoverProjection(pages: [VortxJSON], chosen: (VortxResourceAddon, VortxResourceRequest),
                                    requests: [(VortxResourceAddon, VortxResourceRequest)]) -> VortxJSON {
        var seenTypes = Set<String>()
        let types = requests.compactMap { item -> VortxJSON? in
            guard seenTypes.insert(item.1.type).inserted else { return nil }
            return .object(["type": .string(item.1.type), "selected": .bool(item.1.type == chosen.1.type), "request": catalogRequest(item.0, item.1)])
        }
        let catalogs = requests.filter { $0.1.type == chosen.1.type }.map { item -> VortxJSON in
            .object(["catalog": catalogDefinition(item.1, addon: item.0)?["name"] ?? .string(item.1.id),
                     "selected": .bool(item.0.id == chosen.0.id && item.1.id == chosen.1.id), "request": catalogRequest(item.0, item.1)])
        }
        let extras = (catalogDefinition(chosen.1, addon: chosen.0)?["extra"]?.array ?? []).compactMap { definition -> VortxJSON? in
            guard let name = string(definition["name"]), !["skip", "search"].contains(name),
                  let options = definition["options"]?.array else { return nil }
            let candidates: [VortxJSON] = (definition["isRequired"] == .bool(true) ? [] : [.null]) + options
            let selected = chosen.1.extra.first { $0.first == name }.map { VortxJSON.string($0[1]) } ?? .null
            let choices = candidates.map { value -> VortxJSON in
                var extra = chosen.1.extra.filter { $0.first != name && $0.first != "skip" }
                if let value = string(value) { extra.append([name, value]) }
                let request = VortxResourceRequest(resource: .catalog, type: chosen.1.type, id: chosen.1.id, extra: extra)
                return .object(["value": value, "selected": .bool(value == selected), "request": catalogRequest(chosen.0, request)])
            }
            return .object(["name": .string(name), "options": .array(choices)])
        }
        let next = nextCatalogPage(pages).map { VortxJSON.object(["request": catalogRequest($0.0, $0.1)]) } ?? .null
        let retry = pages.first(where: { $0["content"]?["type"] == .string("Err") })?["request"] ?? .null
        return .object(["catalog": .array(pages), "retryRequest": retry,
                        "selectable": .object(["types": .array(types), "catalogs": .array(catalogs), "extra": .array(extras), "next_page": next])])
    }
    /// Keep Discover decodable through a failed first page. Its selectable controls and exact
    /// failed request (including genre/skip) remain available to retry, under enqueue's ticket fence.
    private func enqueueDiscover(chosen: (VortxResourceAddon, VortxResourceRequest),
                                 requests: [(VortxResourceAddon, VortxResourceRequest)], append: Bool) -> Bool {
        guard let loading = try? loadingEntry(chosen.0, chosen.1) else { return fail("invalid_catalog_request") }
        let previous = values["discover"]?["catalog"]?.array ?? []
        let sameSelection = previous.first?["request"] == catalogRequest(chosen.0, chosen.1)
        let retained = append || sameSelection ? previous.filter { $0["content"]?["type"] == .string("Ready") } : []
        let initial = discoverProjection(pages: retained + [loading], chosen: chosen, requests: requests)
        return enqueue("discover", initial: initial, replacingSelection: !append) { [self] in
            let pages: [VortxJSON]
            do {
                let board = try await session.loadCatalog(.discover, request: chosen.1, addons: [chosen.0], append: append)
                let received = board["catalogs"]?.array?.flatMap { $0.array ?? [] } ?? []
                // A transport can return an Err group without throwing. Retain last good content
                // for a refresh failure just as for a thrown failure; success replaces it normally.
                pages = !append && received.contains(where: { $0["content"]?["type"] == .string("Err") })
                    ? retained + received : received
            } catch {
                try Task.checkCancellation()
                if case VortxNativeError.superseded = error { throw error }
                let failed = try VortxResourceProjection.entry(.failed(addonId: chosen.0.id,
                    failure: .from(error)), request: chosen.1, registry: [chosen.0])
                pages = retained + [failed]
            }
            return ["discover": discoverProjection(pages: pages, chosen: chosen, requests: requests)]
        }
    }
    private func loadingEntry(_ addon: VortxResourceAddon, _ request: VortxResourceRequest) throws -> VortxJSON {
        .object(["request": .object(["base": .string(addon.transportUrl), "path": try VortxResourceProjection.path(request)]), "content": .object(["type": .string("Loading")])])
    }
    private func catalogRequests(extra: [[String]], type: String?) -> [(VortxResourceAddon, VortxResourceRequest)] {
        let searching = extra.contains { $0.first == "search" }
        return registrySnapshot.flatMap { addon -> [(VortxResourceAddon, VortxResourceRequest)] in
            let choice = searching ? federatedSearchChoice(addon) : nil
            guard !searching || choice != nil else { return [] }
            return (addon.manifest?["catalogs"]?.array ?? []).compactMap { catalog in
                guard let id = string(catalog["id"]), let kind = string(catalog["type"]), type == nil || type == kind else { return nil }
                guard choice?.allows(kind) != false, !searching || offersSearch(catalog, addon: addon),
                      validCatalogExtras(extra, definition: catalog) else { return nil }
                return (addon, VortxResourceRequest(resource: .catalog, type: kind, id: id, extra: extra))
            }
        }
    }
    /// The Library: every saved title, then every title watched or started, most recent
    /// first. A watched title leaves only when the viewer removed it from the Library after its last
    /// watch; watching it again brings it back.
    private func projectedLibraryItems(_ state: VortxJSON, formatter: ISO8601DateFormatter = ISO8601DateFormatter()) throws -> [VortxJSON] {
        guard let active = string(state["activeProfileId"]), let library = state["libraries"]?[active] else { throw VortxNativeError.invalidSnapshot }
        if let view = ownerHistoryLibrary {
            guard view.profileID == active, view.scope == string(state["nativeSync"]?["scope"]),
                  view.ownerProfileID == string(state["nativeSync"]?["ownerProfileId"]) else { throw VortxNativeError.superseded }
        }
        // Preserve the selected-unit, first-match semantics even if an input repeats a title.
        // One index replaces a full Continue Watching scan for every saved/history row.
        var resumeByID: [String: VortxJSON] = [:]
        var resumeByTypedID: [String: VortxJSON] = [:]
        for row in playback?["continueWatching"]?.array ?? [] {
            if case .string(let id)? = row["metaId"], resumeByID[id] == nil { resumeByID[id] = row }
            if ownerHistoryLibrary != nil, let id = string(row["metaId"]), let type = string(row["type"]) {
                let key = type + "\u{1f}" + id
                if resumeByTypedID[key] == nil { resumeByTypedID[key] = row }
            }
        }
        let items = ownerHistoryLibrary?.items ?? library["items"]?.array ?? []
        let saved = items.filter { $0["kind"] == .string("standard") }.compactMap { item -> VortxJSON? in
            guard let id = string(item["id"]), let type = string(item["type"]) else { return nil }
            let resume = ownerHistoryLibrary == nil ? resumeByID[id] : resumeByTypedID[type + "\u{1f}" + id]
            return libraryRow(id: id, type: type, name: item["name"] ?? .string(id), poster: item["poster"] ?? .null, genres: item["genres"], resume: resume, formatter: formatter)
        }
        let savedIDs = Set(saved.compactMap { string($0["_id"]) })
        if let ownerHistoryLibrary {
            // Native composition already applies source provenance, exact unit identity, holds and
            // native membership tombstones. Re-deriving this set from playback would lose that proof.
            return saved + ownerHistoryLibrary.watchedOnlyLibrary.compactMap { row in
                guard let id = string(row["metaId"]), let type = string(row["type"]) else { return nil }
                return libraryRow(id: id, type: type, name: row["name"] ?? .string(id), poster: row["poster"] ?? .null,
                    previouslyWatched: true, resume: resumeByTypedID[type + "\u{1f}" + id], formatter: formatter)
            }
        }
        let records = state["nativeSync"]?["libraries"]?[active]?["records"]
        return saved + VortxNativePreviouslyWatched.titles(playback: playback, excluding: savedIDs) { type, id in
            records?[type + ":" + id]?["removedAt"]?.projectedUInt64
        }.map { libraryRow(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, previouslyWatched: true, resume: resumeByID[$0.id], formatter: formatter) }
    }
    /// `previouslyWatched` marks a watched-only row: listed in the Library, but not saved membership, so Detail
    /// still offers Add to Library and a removal never edits a Trakt/SIMKL watchlist.
    private func libraryRow(id: String, type: String, name: VortxJSON, poster: VortxJSON, genres: VortxJSON? = nil, previouslyWatched: Bool = false,
                            resume: VortxJSON?, formatter: ISO8601DateFormatter) -> VortxJSON {
        // Exact native selected-unit projection, never max(old episode offsets). A saved
        // membership without watch evidence stays unwatched and out of Continue Watching.
        let offset = resume?["offsetMs"] ?? .integer(0)
        let duration = resume?["durationMs"] ?? .integer(0)
        let watched = playback?["watchedTitles"]?[id] ?? .integer(0)
        var row: [String: VortxJSON] = ["_id": .string(id), "type": .string(type), "name": name, "poster": poster,
                        "state": .object(["timeOffset": offset, "duration": duration,
                                          "video_id": resume?["videoId"] ?? .null, "lastWatched": isoTimestamp(resume?["updatedAt"], formatter: formatter),
                                          "flaggedWatched": watched, "timesWatched": watched])]
        if previouslyWatched { row["previouslyWatched"] = .bool(true) }
        if let facts = LibraryGenreFacts.wire(LibraryGenreFacts.projected(genres)) { row["genres"] = facts }
        return .object(row)
    }
    private func libraryProjection(state: VortxJSON, request: VortxJSON?, projected: [VortxJSON]? = nil) -> VortxJSON? {
        let requestedType: String?
        switch request?["type"] {
        case nil, .some(.null): requestedType = nil
        case .some(.string(let type)) where !type.isEmpty: requestedType = type
        default: return nil
        }
        let sort: String
        switch request?["sort"] {
        case nil: sort = "lastwatched"
        case .some(.string(let value)): sort = value
        default: return nil
        }
        guard ["lastwatched", "name", "namereverse", "timeswatched", "watched", "notwatched"].contains(sort),
              request?["page"] == nil || request?["page"] == .integer(1),
              let all = projected ?? (try? projectedLibraryItems(state)) else { return nil }
        var availableTypes = Array(Set(all.compactMap { string($0["type"]) })).sorted()
        if let requestedType, !availableTypes.contains(requestedType) { availableTypes.append(requestedType); availableTypes.sort() }
        var rows = all.enumerated().map { (index: $0.offset, row: $0.element) }
        if let requestedType { rows.removeAll { string($0.row["type"]) != requestedType } }
        func watched(_ row: VortxJSON) -> Bool { row["state"]?["flaggedWatched"]?.projectedUInt64 ?? 0 > 0 }
        func count(_ row: VortxJSON) -> UInt64 { row["state"]?["timesWatched"]?.projectedUInt64 ?? 0 }
        switch sort {
        case "name": rows.sort { let left = string($0.row["name"]) ?? ""; let right = string($1.row["name"]) ?? ""; return left == right ? $0.index < $1.index : left.localizedCaseInsensitiveCompare(right) == .orderedAscending }
        case "namereverse": rows.sort { let left = string($0.row["name"]) ?? ""; let right = string($1.row["name"]) ?? ""; return left == right ? $0.index < $1.index : left.localizedCaseInsensitiveCompare(right) == .orderedDescending }
        case "timeswatched": rows.sort { count($0.row) == count($1.row) ? $0.index < $1.index : count($0.row) > count($1.row) }
        case "watched": rows.removeAll { !watched($0.row) }
        case "notwatched": rows.removeAll { watched($0.row) }
        default: break // Preserve the kernel's current native order for most-recent.
        }
        func option(_ type: String?, selected: Bool) -> VortxJSON {
            .object(["type": type.map(VortxJSON.string) ?? .null, "selected": .bool(selected),
                     "request": .object(["type": type.map(VortxJSON.string) ?? .null, "sort": .string(sort), "page": .integer(1)])])
        }
        let types = [option(nil, selected: requestedType == nil)] + availableTypes.map { option($0, selected: requestedType == $0) }
        let sorts = ["lastwatched", "name", "namereverse", "timeswatched", "watched", "notwatched"].map {
            VortxJSON.object(["sort": .string($0), "selected": .bool($0 == sort),
                              "request": .object(["type": requestedType.map(VortxJSON.string) ?? .null, "sort": .string($0), "page": .integer(1)])])
        }
        return .object(["catalog": .array(rows.map(\.row)), "selectable": .object(["types": .array(types), "sorts": .array(sorts)])])
    }
    private func localSearchProjection(state: VortxJSON, query: String, maxResults: Int) -> VortxJSON? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2, let rows = try? projectedLibraryItems(state) else { return nil }
        let matches = rows.filter { row in
            (string(row["name"]) ?? "").localizedCaseInsensitiveContains(needle) ||
            (string(row["_id"]) ?? "").localizedCaseInsensitiveContains(needle)
        }.prefix(maxResults).compactMap { row -> VortxJSON? in
            guard let id = string(row["_id"]), let name = string(row["name"]), let type = string(row["type"]) else { return nil }
            return .object(["id": .string(id), "name": .string(name), "type": .string(type), "poster": row["poster"] ?? .null, "releaseInfo": .null])
        }
        return .object(["searchResults": .array(Array(matches))])
    }
    /// Read-only management membership from the same acknowledged kernel inventory. Disabled
    /// descriptors remain editable without admitting resource work. Inputs belong to the same
    /// initial snapshot or locked accepted-state transaction, not a newer Session lookup.
    private func addonManagementProjection(state: VortxJSON, inventories: [String: [VortxJSON]]) throws -> VortxJSON {
        guard let owner = addonOwner(for: state), let rows = inventories[owner] else {
            throw VortxNativeError.invalidSnapshot
        }
        return .object(["profile": .object(["addons": .array(rows)])])
    }
    private func stateFields(_ state: VortxJSON) throws -> [String: VortxJSON] {
        // The formatter is local to this complete pass: no mutable formatter crosses threads.
        let formatter = ISO8601DateFormatter()
        let projected = try projectedLibraryItems(state, formatter: formatter)
        let membership = VortxLibraryMembership(projected, playback: playback)
        let descriptors = (lock.withLock { resourceRegistryValid ? registry : [] }).map { addon in VortxJSON.object(["transportUrl": .string(addon.transportUrl), "manifest": addon.manifest ?? .object([:])]) }
        var fields: [String: VortxJSON] = ["native_state": state, "ctx": .object(["profile": .object(["addons": .array(descriptors)])]),
                "addon_management": try lock.withLock { try addonManagementProjection(state: state, inventories: addonInventories) },
                "native_playback": playback ?? .null,
                "continue_watching_preview": .object(["items": .array((playback?["continueWatching"]?.array ?? []).compactMap { playbackRow($0, formatter: formatter) })]),
                "native_history": .object(["items": .array((playback?["history"]?.array ?? []).compactMap { playbackRow($0, formatter: formatter) })]),
                "library": libraryProjection(state: state, request: libraryRequest, projected: projected) ?? .object(["catalog": .array(projected), "selectable": .object(["types": .array([]), "sorts": .array([])])])]
        if let detail = values["meta_details"] { fields["meta_details"] = metaWithPlayback(detail, library: membership) }
        // Only create-before-exposure and the locked acknowledged-state transaction call this method.
        // Install the same full projection used by the metadata in this transaction.
        metadataLibraryMembership = membership
        return fields
    }
    private func metaWithPlayback(_ detail: VortxJSON, library: VortxLibraryMembership) -> VortxJSON {
        guard case .object(var fields) = detail, let id = string(detail["selected"]?["metaPath"]?["id"]) else { return detail }
        // Saved membership only: a watched-only Library row must leave Detail offering Add to Library.
        fields["libraryItem"] = library.item(for: id) ?? .null
        fields["watchedVideoIds"] = playback?["watchedVideoIdsByTitle"]?[id] ?? .array([])
        return .object(fields)
    }
    private func isoTimestamp(_ value: VortxJSON?, formatter: ISO8601DateFormatter) -> VortxJSON {
        guard let seconds = value?.projectedUInt64, seconds <= 253_402_300_799 else { return .null }
        return .string(formatter.string(from: Date(timeIntervalSince1970: Double(seconds))))
    }
    private func playbackRow(_ row: VortxJSON, formatter: ISO8601DateFormatter) -> VortxJSON? {
        guard let id = string(row["metaId"]), let type = string(row["type"]), !type.isEmpty,
              let offset = row["offsetMs"]?.projectedUInt64, let duration = row["durationMs"]?.projectedUInt64,
              let count = row["timesWatched"]?.projectedUInt64, case .bool(let watched) = row["watched"] else { return nil }
        return .object(["_id": .string(id), "type": .string(type), "name": row["name"] ?? .string(id), "poster": row["poster"] ?? .null,
                        "state": .object(["timeOffset": .unsigned(offset), "duration": .unsigned(duration),
                                          "video_id": row["videoId"] ?? .null, "lastWatched": isoTimestamp(row["updatedAt"], formatter: formatter),
                                          "flaggedWatched": .integer(watched ? 1 : 0), "timesWatched": .unsigned(count)])])
    }
}

// MARK: - Original read capability to own running FIFO member
extension VortxNativeCoreFacade {
    typealias OriginalReadCapability = VortxNativeFIFOAdmission.ReadCapability

    // Only explicitly prepared titles, bounded to 32 receipts. These are not service states.
    private func externalMetadataFingerprint(_ raw: VortxJSON) -> (value: VortxJSON, bytes: Data)? {
        guard case .string(let id) = raw["id"], !id.isEmpty,
              raw["type"] == .string("series"), let videos = raw["videos"]?.array,
              !videos.isEmpty, videos.count <= 20_000 else { return nil }
        let value = VortxJSON.object(["id": .string(id), "type": .string("series"), "videos": .array(videos.map {
            .object(["id": $0["id"] ?? .null, "season": $0["season"] ?? .null, "episode": $0["episode"] ?? .null])
        })])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(value), bytes.count <= 1_048_576 else { return nil }
        return (value, bytes)
    }
    private func observeExternalMetadata(_ detail: VortxJSON) {
        guard let id = string(detail["selected"]?["metaPath"]?["id"]),
              detail["selected"]?["metaPath"]?["type"] == .string("series"),
              let rows = detail["metaItems"]?.array, !rows.isEmpty,
              rows.allSatisfy({ [.string("Ready"), .string("Err")].contains($0["content"]?["type"] ?? .null) }) else { return }
        externalMetadataObservation = UUID()
        guard let captured = externalMetadataReceipts[Data(("series|" + id).utf8)] else { return }
        let ready = rows.filter { $0["content"]?["type"] == .string("Ready") }
            .compactMap { $0["content"]?["content"] }
        // A conflicting accepted response cannot silently reinterpret an already offered unit.
        // No ready response, wrong title, or any differing provider inventory retires the receipt.
        if ready.isEmpty || ready.contains(where: { externalMetadataFingerprint($0)?.bytes != captured.0 }) {
            externalMetadataReceipts.removeValue(forKey: Data(("series|" + id).utf8))
        }
    }
    func captureExternalCWRead(expected: WatchlistBinding, registry expectedRegistry: RegistryBinding,
                               sourceAuthority: any VortxMutationAuthority) throws -> VortxNativeExternalCW.Read {
        let original = try captureNativeMutationRead(expected: expected, registry: expectedRegistry, sourceAuthority: sourceAuthority)
        var capturedAddons: [VortxResourceAddon] = []
        try original.withActive { capturedAddons = registry }
        let addons = capturedAddons
        return .init(original: original, metadataCurrent: { [weak self] held in
            guard let self else { return false }
            return self.lock.withLock { held.allSatisfy {
                self.externalMetadataReceipts[Data(($0.type + "|" + $0.id).utf8)]?.1 == $0.receipt
            } }
        }, prepare: { [weak self, session] id in
            guard let self else { throw VortxNativeError.closed }
            try Task.checkCancellation()
            var observation: UUID?
            try original.withActive { observation = self.externalMetadataObservation }
            // Existing independent resource-host slot: no visible detail load or synthetic ID.
            let raw = try await session.libraryMetadata(id: id, type: "series", profileID: expected.profileID, addons: addons)
            try Task.checkCancellation()
            var accepted: VortxNativeExternalCW.Metadata?
            try original.withActive {
                guard observation == self.externalMetadataObservation else { throw VortxNativeError.superseded }
                guard case .string(let actualID) = raw["id"], actualID.utf8.elementsEqual(id.utf8),
                      let fingerprint = self.externalMetadataFingerprint(raw),
                      let rows = fingerprint.value["videos"]?.array else { throw VortxNativeError.invalidResponse }
                func coordinate(_ raw: VortxJSON?) throws -> Int? {
                    guard let raw, raw != .null else { return nil }; return try raw.decode(Int.self)
                }
                let videos: [VortxNativeExternalCW.Metadata.Video] = try rows.map { row in
                    guard case .string(let unit) = row["id"], !unit.isEmpty, unit.utf8.count <= 512 else {
                        throw VortxNativeError.invalidResponse
                    }
                    return .init(id: unit, season: try coordinate(row["season"]), episode: try coordinate(row["episode"]))
                }
                let key = Data(("series|" + id).utf8)
                if self.externalMetadataReceipts[key]?.0 != fingerprint.bytes {
                    self.externalMetadataReceipts[key] = (fingerprint.bytes, UUID())
                    self.externalMetadataObservation = UUID()
                }
                while self.externalMetadataReceipts.count > 32 {
                    guard let victim = self.externalMetadataReceipts.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }).first(where: { $0 != key }) else { break }
                    self.externalMetadataReceipts.removeValue(forKey: victim)
                }
                guard let receipt = self.externalMetadataReceipts[key]?.1 else { throw VortxNativeError.superseded }
                accepted = .init(id: id, type: "series", videos: videos, receipt: receipt)
            }
            guard let accepted else { throw VortxNativeError.invalidResponse }
            return accepted
        }, resolve: { [session] candidates in
            try await session.externalCWEligibility(candidates, profileID: expected.profileID, original: original)
        })
    }


    /// Call before provider awaits, without holding the Facade lock. Original source authority
    /// owns credential/account/install/cancellation checks; no credential bytes are copied here.
    func captureNativeMutationRead(expected: WatchlistBinding, registry expectedRegistry: RegistryBinding,
                                   sourceAuthority: any VortxMutationAuthority) throws -> OriginalReadCapability {
        let originalSession = ObjectIdentifier(session)
        return try mutationFIFO.capture(source: sourceAuthority) { [weak self] in
            guard let self, !self.closed, !self.checkpointReopenRequired,
                  ObjectIdentifier(self.session) == originalSession, self.resourceRegistryValid,
                  self.heldOwnerProgress == nil,
                  expected.scope == self.session.scope, expectedRegistry.scope == expected.scope,
                  expectedRegistry.profileID == expected.profileID,
                  expected.accountGeneration == self.accountEpoch,
                  expected.profileGeneration == self.watchlistProfileGeneration,
                  expectedRegistry.generation == self.registryGeneration,
                  self.values["native_state"]?["activeProfileId"] == .string(expected.profileID) else {
                throw VortxNativeError.superseded
            }
            // Deliberately no pendingProfileTransitions/latest-enqueued-generation test here:
            // later FIFO intents cannot revoke this earlier member. Actual ACK identity can.
        }
    }

    /// Generic current-Session adapter, not an owner-history import or a source-to-action
    /// converter. The supplied actions still pass the real Session candidate/checkpoint path.
    /// Owner-history requires a separate typed Session method and raw publication integration.
    func dispatchCapturedNativeActions(_ actions: [String], read: OriginalReadCapability,
                                       checkpointValidator: any VortxProspectiveCheckpointValidator) async throws -> VortxJSON {
        guard !actions.isEmpty else { throw VortxNativeError.invalidSnapshot }
        let types = try actions.map { raw -> String in
            let action = try JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8))
            guard case .string(let type) = action["type"] else { throw VortxNativeError.invalidSnapshot }
            return type
        }
        let transitionTypes: Set<String> = ["switch_profile", "delete_profile", "merge_native_sync", "patch_profile", "rebind_profile_account"]
        let transition = types.contains { transitionTypes.contains($0) }
        let type = types.allSatisfy { $0 == "get_state" } ? "get_state" : "captured_native_mutation"
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VortxJSON, Error>) in
                do {
                    // Source -> Facade lock. Consume and install the task in the SAME critical
                    // section; competing dispatch cannot slip between validation and insertion.
                    try mutationFIFO.admit(read) { member in
                        guard enqueueMutation(type: type, raw: "", actions: actions,
                            checkpointValidator: checkpointValidator,
                            fifoMember: member, forceProfileTransition: transition,
                            // Captured raw types have no enforced non-owner subset. Drain
                            // without rejecting valid reducer operations or widening the
                            // original profile-pending classifier. Direct progress and
                            // resource paths do not pass through this adapter.
                            forceSubtitleOwnerTransition: true,
                            completion: { continuation.resume(with: $0) }) else {
                            member.finish()
                            continuation.resume(throwing: VortxNativeError.closed)
                            return
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }, onCancel: { read.cancel() })
    }
}

// MARK: - Typed owner source import and authenticated raw peer checkpoint
extension VortxNativeCoreFacade {
    /// Called only after the retained login gesture's own add-on ACK. Original credential
    /// selection/token/gesture authority stays external; receipt binds ONLY its own native ACK.
    func captureOwnerHistoryLoginRead(receipt: OwnerAddonImportReceipt, verifiedUID: String,
        sourceAuthority: any VortxMutationAuthority) async throws -> VortxNativeSession.OwnerHistoryAcknowledgedRead {
        let stage = ImportCommitAuthority(source: sourceAuthority)
        let original = try mutationFIFO.capture(source: stage) { [weak self] in
            guard let self, !self.closed, !self.checkpointReopenRequired,
                  self.heldOwnerProgress == nil,
                  receipt.facade == ObjectIdentifier(self),
                  self.watchlistBinding == receipt.binding, self.registryBinding == receipt.registry,
                  self.values["native_state"] == receipt.state else { throw VortxNativeError.superseded }
        }
        do {
            guard let profile = UUID(uuidString: receipt.binding.profileID) else { throw VortxNativeError.invalidSnapshot }
            return try await session.captureOwnerHistoryAcknowledgedRead(
                target: .init(profileID: profile, verifiedUID: verifiedUID), read: original)
        } catch { original.cancel(); throw error }
    }
    func importOwnerHistory(_ prepared: OwnerHistoryLoginPreparation) async throws -> Bool {
        let read = prepared.acknowledged.originalRead
        let pending: Bool
        switch prepared.outcome { case .pending: pending = true; case .prepared: pending = false }
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                do {
                    try mutationFIFO.admit(read) { member in
                        guard enqueueMutation(type: "import_owner_history", raw: "", actions: [],
                            fifoMember: member, ownerOperation: { [session] in
                                let result = try await session.applyOwnerHistoryLogin(prepared)
                                guard (result.receipt == nil) == pending else { throw VortxNativeError.invalidResponse }
                            }, completion: { result in continuation.resume(with: result.map { _ in !pending }) }) else {
                            member.finish(); continuation.resume(throwing: VortxNativeError.closed); return
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }, onCancel: { read.cancel() })
    }
    func captureOwnerHistoryCheckpointRead(expected: WatchlistBinding, registry: RegistryBinding,
        sourceAuthority: any VortxMutationAuthority) async throws -> VortxNativeSession.OwnerHistoryCheckpointRead {
        let read = try captureNativeMutationRead(expected: expected, registry: registry, sourceAuthority: sourceAuthority)
        do { return try await session.captureOwnerHistoryCheckpointRead(read: read) }
        catch { read.cancel(); throw error }
    }
    struct OwnerHistoryPeerCommit: Sendable {
        let publication: OwnerHistorySessionPublication
        let binding: WatchlistBinding
        let registry: RegistryBinding
        fileprivate let facade: ObjectIdentifier
        fileprivate let generation: UUID
    }
    private final class OwnerHistoryPeerResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: OwnerHistorySessionPublication?
        func set(_ value: OwnerHistorySessionPublication) { lock.withLock { stored = value } }
        var value: OwnerHistorySessionPublication? { lock.withLock { stored } }
    }
    func isCurrentOwnerHistoryPeerCommit(_ receipt: OwnerHistoryPeerCommit) -> Bool {
        lock.withLock {
            !closed && receipt.facade == ObjectIdentifier(self)
                && receipt.generation == ownerHistoryACKGeneration
                && receipt.binding == watchlistBinding && receipt.registry == registryBinding
        }
    }
    func mergeOwnerHistoryPeer(_ prepared: OwnerHistoryPeerPreparation,
        hostEdits: [VortxNativeHostPreferences.Edit] = []) async throws -> OwnerHistoryPeerCommit {
        let read = prepared.acknowledged.originalRead
        let accepted = OwnerHistoryPeerResult()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OwnerHistoryPeerCommit, Error>) in
                do {
                    try mutationFIFO.admit(read) { member in
                        guard enqueueMutation(type: "merge_native_sync", raw: "", actions: [],
                            fifoMember: member, forceProfileTransition: true, ownerOperation: { [session] in
                                accepted.set(try await session.mergeOwnerHistoryPeer(prepared, hostEdits: hostEdits))
                            }, completion: { [weak self] result in
                                do {
                                    _ = try result.get()
                                    guard let self, let publication = accepted.value else { throw VortxNativeError.closed }
                                    let receipt = try self.lock.withLock { () throws -> OwnerHistoryPeerCommit in
                                        guard !self.closed, let binding = self.watchlistBinding,
                                              let registry = self.registryBinding else { throw VortxNativeError.superseded }
                                        return .init(publication: publication, binding: binding, registry: registry,
                                            facade: ObjectIdentifier(self), generation: self.ownerHistoryACKGeneration)
                                    }
                                    continuation.resume(returning: receipt)
                                } catch { continuation.resume(throwing: error) }
                            }) else {
                            member.finish(); continuation.resume(throwing: VortxNativeError.closed); return
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }, onCancel: { read.cancel() })
    }
    func ownerHistoryCompleteAccount(read: OriginalReadCapability, writeV2: Bool) async throws -> Data {
        try await session.ownerHistoryCompleteAccount(read: read, writeV2: writeV2)
    }
}

// MARK: - One captured safe host-profile field
extension VortxNativeCoreFacade {
    typealias HostFieldAdmission = @Sendable ([String: VortxJSON]) throws -> Void
    struct CapturedHostProfileSnapshot: Sendable {
        let registers: [String: VortxJSON]
        let rawRegisters: [String: VortxRawHostRegister]
        let registry: [VortxResourceAddon]
    }
    private func capturedHostBindingMatches(_ expected: WatchlistBinding, registry expectedRegistry: RegistryBinding?) -> Bool {
        guard !closed, !checkpointReopenRequired, pendingProfileTransitions == 0,
              watchlistBinding == expected else { return false }
        // Existing import/curation callers still require their exact registry. Catalog-only
        // playlists acquire no add-on authority and require only the original profile binding.
        if let expectedRegistry { return registryBinding == expectedRegistry && resourceRegistryValid }
        return true
    }
    /// Called under the facade lock. Missing publication is UNKNOWN, not an empty profile.
    /// Registry rebind intentionally retires this carrier until a real get_state ACK restores it.
    private func capturedHostProfileFields(_ expected: WatchlistBinding) throws -> [String: VortxJSON] {
        guard let carrier = values["native_host_preferences"],
              let document = try? carrier.decode(VortxNativeHostPreferences.Document.self),
              document.schemaVersion == 1, document.scope == expected.scope.account,
              document.ownerProfileId == expected.scope.ownerProfileID,
              case .object(let profiles) = carrier["profiles"] else { throw VortxNativeError.invalidSnapshot }
        // Only an absent profile INSIDE an acknowledged, well-shaped carrier is empty.
        guard let profile = profiles[expected.profileID] else { return [:] }
        guard case .object(let fields) = profile["fields"] else { throw VortxNativeError.invalidSnapshot }
        return fields // Typed compatibility presentation; raw evidence is published separately.
    }
    func capturedHostProfileSnapshot(expected: WatchlistBinding, registry expectedRegistry: RegistryBinding) -> CapturedHostProfileSnapshot? {
        lock.withLock {
            guard capturedHostBindingMatches(expected, registry: expectedRegistry),
                  let fields = try? capturedHostProfileFields(expected) else { return nil }
            return .init(registers: fields, rawRegisters: rawHostRegisters[expected.profileID] ?? [:], registry: registry)
        }
    }
    private final class CapturedHostFieldAuthority: VortxMutationAuthority, @unchecked Sendable {
        private let facade: VortxNativeCoreFacade
        private let expected: WatchlistBinding
        private let registry: RegistryBinding?
        private let edit: VortxNativeHostFieldEdit
        private let source: any VortxMutationAuthority
        private let admission: HostFieldAdmission?
        init(facade: VortxNativeCoreFacade, expected: WatchlistBinding, registry: RegistryBinding?,
             edit: VortxNativeHostFieldEdit, source: any VortxMutationAuthority, admission: HostFieldAdmission?) {
            self.facade = facade; self.expected = expected; self.registry = registry; self.edit = edit; self.source = source
            self.admission = admission
        }
        func withActive(_ operation: () throws -> Void) throws {
            // Lock order: export observation -> provider store -> session lease -> publication lease
            // -> Bridge -> original gesture lifetime -> facade -> operation latch -> validate/store.
            // No worker read of MainActor ProfileStore and no broad CoreBridge Sendable conformance.
            try source.withActive {
                try facade.lock.withLock {
                    try facade.validateCapturedHostEdit(edit, expected: expected, registry: registry, admission: admission)
                    try operation()
                }
            }
        }
    }
    private func validateCapturedHostEdit(_ edit: VortxNativeHostFieldEdit, expected: WatchlistBinding,
                                          registry expectedRegistry: RegistryBinding?, admission: HostFieldAdmission?) throws {
        guard capturedHostBindingMatches(expected, registry: expectedRegistry) else { throw VortxNativeError.superseded }
        let fields: [String: VortxJSON]
        if edit.raw != nil {
            // Session prepared/validated this immutable raw carrier before publication.
            // Final raw admission checks the acknowledged header and original cache only;
            // no full Document decoder or raw canonicalizer runs under this authority.
            guard expectedRegistry != nil, rawHostDocumentData != nil else { throw VortxNativeError.invalidSnapshot }
            fields = try capturedPlaylistProfileFields(expected)
        } else {
            fields = try expectedRegistry == nil
                ? capturedPlaylistProfileFields(expected) : capturedHostProfileFields(expected)
        }
        // The dedicated playlist admission bounds the complete observed registers before
        // their first recursive raw comparison. Preserve the older curation route's order.
        if expectedRegistry == nil { try admission?(fields) }
        let matches = edit.raw.map { $0.baselineMatches(rawHostRegisters[expected.profileID]?[edit.field]) }
            ?? edit.baselineMatches(fields[edit.field])
        guard matches else { throw VortxNativeHostFieldMutationError.staleRegister }
        if expectedRegistry != nil { try admission?(fields) }
    }
    /// Unlike a profile patch, this changes no kernel-owned setting, account binding or add-on.
    /// The exact raw register CAS is checked at enqueue, FIFO admission, inside the session's
    /// candidate BEFORE edit, and under the final owner/cancellation authority before checkpoint.
    func setCapturedHostProfileField(_ edit: VortxNativeHostFieldEdit, expected: WatchlistBinding,
                                     registry expectedRegistry: RegistryBinding, sourceAuthority: any VortxMutationAuthority,
                                     checkpointValidator: any VortxProspectiveCheckpointValidator,
                                     admission: HostFieldAdmission? = nil) async throws -> VortxJSON {
        try await commitCapturedHostProfileField(edit, expected: expected, registry: expectedRegistry,
            sourceAuthority: sourceAuthority, checkpointValidator: checkpointValidator, admission: admission).presentation
    }

    /// The raw receipt is frozen inside the SAME FIFO completion lock as its typed
    /// acknowledgement. Never read the latest matching value after awaiting completion.
    func setCapturedRawHostProfileField(_ edit: VortxNativeHostFieldEdit, expected: WatchlistBinding,
                                        registry: RegistryBinding, sourceAuthority: any VortxMutationAuthority,
                                        checkpointValidator: any VortxProspectiveCheckpointValidator,
                                        admission: HostFieldAdmission? = nil) async throws -> VortxRawHostRegister {
        guard edit.raw != nil, edit.field.hasPrefix("xperience.import.") else { throw VortxNativeError.invalidSnapshot }
        let receipt = try await commitCapturedHostProfileField(edit, expected: expected, registry: registry,
            sourceAuthority: sourceAuthority, checkpointValidator: checkpointValidator, admission: admission)
        guard let raw = receipt.raw else { throw VortxNativeError.invalidSnapshot }; return raw
    }

    /// The acknowledged Session carrier has already crossed its typed checkpoint validation.
    /// Currentness needs its exact header/profile shape, not a full decode of every profile and
    /// register on the caller's actor. Keep the older curation reader's validation unchanged.
    private func capturedPlaylistProfileFields(_ expected: WatchlistBinding) throws -> [String: VortxJSON] {
        guard let carrier = values["native_host_preferences"],
              carrier["schemaVersion"] == .integer(1) || carrier["schemaVersion"] == .unsigned(1),
              carrier["scope"] == .string(expected.scope.account),
              carrier["ownerProfileId"] == .string(expected.scope.ownerProfileID),
              case .object(let profiles) = carrier["profiles"] else { throw VortxNativeError.invalidSnapshot }
        guard let profile = profiles[expected.profileID] else { return [:] }
        guard case .object(let fields) = profile["fields"] else { throw VortxNativeError.invalidSnapshot }
        return fields
    }
    func capturedPlaylistBindingIsCurrent(expected: WatchlistBinding) -> Bool {
        lock.withLock {
            capturedHostBindingMatches(expected, registry: nil)
                && (try? capturedPlaylistProfileFields(expected)) != nil
        }
    }

    /// No resource-registry authority is acquired by reading catalog-only saved playlists.
    /// A missing acknowledged host carrier remains unknown, not an empty editable profile.
    func capturedPlaylistRegisters(expected: WatchlistBinding) -> [String: VortxJSON]? {
        lock.withLock {
            guard capturedHostBindingMatches(expected, registry: nil),
                  let fields = try? capturedPlaylistProfileFields(expected) else { return nil }
            return fields.filter { $0.key.hasPrefix(VortxNativePlaylist.prefix) }
        }
    }

    /// The registry-free mutation route is restricted to the typed playlist family. Its raw
    /// register admission is repeated at enqueue, FIFO admission and final commit authority.
    func setCapturedPlaylistField(_ edit: VortxNativeHostFieldEdit, expected: WatchlistBinding,
                                 sourceAuthority: any VortxMutationAuthority,
                                 checkpointValidator: any VortxProspectiveCheckpointValidator) async throws -> VortxJSON {
        try await commitCapturedHostProfileField(edit, expected: expected, registry: nil,
            sourceAuthority: sourceAuthority, checkpointValidator: checkpointValidator,
            admission: { fields in try VortxNativePlaylist.validateMutation(edit, fields: fields) }).presentation
    }

    private struct CapturedHostFieldReceipt: Sendable {
        let presentation: VortxJSON
        let raw: VortxRawHostRegister?
    }
    private func commitCapturedHostProfileField(_ edit: VortxNativeHostFieldEdit, expected: WatchlistBinding,
                                     registry expectedRegistry: RegistryBinding?, sourceAuthority: any VortxMutationAuthority,
                                     checkpointValidator: any VortxProspectiveCheckpointValidator,
                                     admission: HostFieldAdmission?) async throws -> CapturedHostFieldReceipt {
        guard !edit.field.isEmpty else { throw VortxNativeError.invalidSnapshot }
        let owner = CapturedHostFieldAuthority(facade: self, expected: expected, registry: expectedRegistry, edit: edit, source: sourceAuthority, admission: admission)
        let operation = VortxNativeHostFieldCommitLatch(source: owner)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CapturedHostFieldReceipt, Error>) in
                do {
                    lock.lock(); defer { lock.unlock() }
                    try validateCapturedHostEdit(edit, expected: expected, registry: expectedRegistry, admission: admission)
                    guard enqueueMutation(type: "edit_captured_host_field", raw: "", actions: [],
                        hostEdits: [.init(profileID: expected.profileID, fields: [edit.field: edit.value],
                            rawFields: edit.raw.map { [edit.field: $0.value] } ?? [:])],
                        hostFieldCAS: .init(profileID: expected.profileID, field: edit.field, register: edit.expectedRegister, raw: edit.raw),
                        checkpointValidator: checkpointValidator,
                        admission: { [weak self] in
                            guard let self, !operation.isCancelled else { throw VortxNativeHostFieldMutationError.cancelled }
                            return try self.lock.withLock {
                                try self.validateCapturedHostEdit(edit, expected: expected, registry: expectedRegistry, admission: admission); return true
                            }
                        }, sourceAuthority: operation, completion: { [weak self] result in
                            do {
                                _ = try result.get()
                                guard let self else { throw VortxNativeError.closed }
                                let register = try self.lock.withLock { () throws -> CapturedHostFieldReceipt in
                                    guard self.capturedHostBindingMatches(expected, registry: expectedRegistry),
                                          let accepted = self.values["native_host_preferences"]?["profiles"]?[expected.profileID]?["fields"]?[edit.field],
                                          VortxNativeHostFieldEvidence.json(accepted["value"], edit.value) else { throw VortxNativeError.superseded }
                                    if let raw = edit.raw {
                                        guard self.rawHostRegisters[expected.profileID]?[edit.field]?.canonicalValue == raw.canonicalValue else {
                                            throw VortxNativeError.superseded
                                        }
                                    }
                                    return .init(presentation: accepted, raw: self.rawHostRegisters[expected.profileID]?[edit.field])
                                }
                                continuation.resume(returning: register)
                            } catch { continuation.resume(throwing: error) }
                        }) else { throw VortxNativeError.closed }
                } catch { continuation.resume(throwing: error) }
            }
        }, onCancel: { operation.cancel() })
    }
}
