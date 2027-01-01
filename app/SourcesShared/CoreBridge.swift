import Foundation
import CoreFoundation
import Combine
import CryptoKit
import os
#if os(macOS)
import AppKit
#endif


/// Search text changes before the debounced request. Carry both query and generation through
/// worker decoding and main-thread publication so even A -> B -> A rejects a queued old A result.
final class CoreSearchPublicationFence: @unchecked Sendable {
    private let lock = NSLock()
    private var query = ""
    private var generation = UUID()
    func prepare(_ value: String) -> (token: UUID, changed: Bool) {
        lock.withLock {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let changed = value != query
            if changed { query = value; generation = UUID() }
            return (generation, changed)
        }
    }
    func capture(query value: String?) -> UUID? {
        lock.withLock { value == query && query.count >= 2 ? generation : nil }
    }
    func accepts(_ token: UUID) -> Bool { lock.withLock { generation == token } }
    func invalidate() { lock.withLock { generation = UUID() } }
    var activeQuery: String? { lock.withLock { query.count >= 2 ? query : nil } }
    var typed: (String, UUID)? { lock.withLock { query.isEmpty ? nil : (query, generation) } }
}

/// A queued board snapshot can predate a page request. Only the appended terminal page may
/// settle that request; an older Ready snapshot must not mark the row exhausted.
struct CoreBoardPageRequest {
    let itemCount: Int
    let pageCount: Int
    var previousGeneration: String? = nil
    func acceptsSettlement(pageCount observedPageCount: Int, isLoading: Bool, generation: String? = nil) -> Bool {
        observedPageCount > pageCount && !isLoading && (previousGeneration == nil || generation != previousGeneration)
    }
}

/// A partial, already admitted result for one metadata selection. A provider reply
/// replaces its slot, leaving the other providers' immutable stream arrays shared.
struct NativeStreamDecodeReuse: Sendable {
    private let raw: [VortxJSON]
    private let groups: [CoreStreamGroup]

    private init?(value: VortxJSON, details: CoreMetaDetails) {
        guard let raw = value["streams"]?.array, raw.count == details.streams.count,
              raw.contains(where: { $0["content"]?["type"] == .string("Loading") })
                || value["metaItems"]?.array?.contains(where: { $0["content"]?["type"] == .string("Loading") }) == true,
              details.streams.contains(where: { $0.content?.ready?.isEmpty == false }) else { return nil }
        self.raw = raw
        groups = details.streams
    }

    private func unchanged(_ entry: VortxJSON, at slot: Int) -> [CoreStream]? {
        guard entry["content"]?["type"] == .string("Ready"),
              let rows = entry["content"]?["content"]?.array, !rows.isEmpty,
              let old = raw[slot]["content"]?["content"]?.array, old.count == rows.count,
              let decoded = groups[slot].content?.ready, decoded.count == rows.count else { return nil }
        // Compare only live, nonempty buffers. A copy-on-write replacement, even
        // one with the same URL and length but new headers, must be decoded again.
        let shared = rows.withUnsafeBufferPointer { current in
            old.withUnsafeBufferPointer { previous in current.baseAddress == previous.baseAddress }
        }
        return shared ? decoded : nil
    }

    static func decode(_ value: VortxJSON, reusing previous: Self?) throws -> (CoreMetaDetails?, Self?) {
        var packet = value
        var reused: [Int: [CoreStream]] = [:]
        if let previous, case .object(var root) = value, var entries = root["streams"]?.array,
           entries.count == previous.raw.count {
            for slot in entries.indices {
                guard let streams = previous.unchanged(entries[slot], at: slot),
                      case .object(var entry) = entries[slot], case .object(var content) = entry["content"] else { continue }
                // Decode every request and all other fields from the current receipt.
                // Restore only the known Ready payload before returning the frame.
                content["content"] = .array([])
                entry["content"] = .object(content)
                entries[slot] = .object(entry)
                reused[slot] = streams
            }
            if !reused.isEmpty {
                root["streams"] = .array(entries)
                packet = .object(root)
            }
        }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(packet)
        try Task.checkCancellation()
        guard let details = try JSONDecoder().decode(CoreMetaDetails?.self, from: data) else { return (nil, nil) }
        try Task.checkCancellation()
        guard !reused.isEmpty else { return (details, Self(value: value, details: details)) }
        var streams = details.streams
        for (slot, rows) in reused {
            streams[slot] = CoreStreamGroup(request: streams[slot].request, content: .ready(rows))
        }
        let merged = CoreMetaDetails(selected: details.selected, metaItems: details.metaItems, streams: streams,
            metaStreams: details.metaStreams, libraryItem: details.libraryItem, watchedVideoIds: details.watchedVideoIds)
        return (merged, Self(value: value, details: merged))
    }
}

/// Bridges the native Rust VortX engine (VortxEngine.xcframework) to Swift.
///
/// The engine owns catalogs, library, Continue-Watching, meta and streams, the same way the official
/// app does. We dispatch JSON actions into it, read JSON state out, and it calls us back (on a Rust
/// worker thread) whenever model fields change, so the UI can re-pull exactly what changed.
final class CoreBridge: ObservableObject {
    @MainActor static let shared = CoreBridge()
    /// In the gated engine every active profile has a native bucket. An unbound session is
    /// unavailable, never permission to read the previous account's global overlay caches.
    var usesNativeProfileState: Bool {
        true
    }
    private let nativeFacadeLock = NSLock()
    private var nativeSubtitleDomain: UUID { nativePlaybackReadLifetime.subtitleDomain }
    /// Only actual writer admission constructs this scalar proof, while B is held.
    /// Facade capture joins its private profile generation under F before registration.
    struct NativeSubtitleOwnerProof: Equatable, Sendable {
        let domain: UUID
        let installation: UUID
        let credential: CredentialScopeRegistry.Capture
        let sourceID: UUID
        let profileID: UUID
        let accountGeneration: UUID
        let originalApplicationEpoch: UUID
        fileprivate init(domain: UUID, installation: UUID, credential: CredentialScopeRegistry.Capture,
                         sourceID: UUID, profileID: UUID, accountGeneration: UUID,
                         originalApplicationEpoch: UUID) {
            self.domain = domain; self.installation = installation; self.credential = credential
            self.sourceID = sourceID; self.profileID = profileID; self.accountGeneration = accountGeneration
            self.originalApplicationEpoch = originalApplicationEpoch
        }
    }
    @MainActor
    func captureNativeSubtitleOwner(_ original: PlaybackMutationTarget,
                                    originalApplicationEpoch: UUID) -> CredentialPublicationOutbox.SubtitleMountOwner? {
        nativeFacadeLock.withLock {
            guard case .native(let requested?) = original,
                  LegacyWatchOwnership.applicationEpochIsCurrent(originalApplicationEpoch),
                  currentNativePlaybackBinding() == requested,
                  let facade = nativeFacadeStorage, let account = requested.accountGeneration else { return nil }
            return facade.captureNativeSubtitleOwner(.init(domain: nativeSubtitleDomain,
                installation: requested.sessionGeneration, credential: requested.credential,
                sourceID: facade.sourceID, profileID: requested.profileID, accountGeneration: account,
                originalApplicationEpoch: originalApplicationEpoch))
        }
    }
    private let nativePlaybackReadLifetime = NativePlaybackReadLifetime()
    private let nativeMetadataAdmissionFence = VortxNativeMetadataAdmissionFence()
    private let nativeCallbackLifetime = NativeCallbackLifetime()
    @MainActor private var nativeSourceMailbox: NativeSourceMailbox?
    @MainActor private var ownedMetadataSelection: VortxNativeCoreFacade.MetadataSelectionReceipt? {
        didSet { ownedStreamReuse = nil }
    }
    @MainActor private var ownedStreamReuse: NativeStreamDecodeReuse?
    @MainActor private lazy var nativeCallbackReceiver = NativeCallbackReceiver(core: self)
    @MainActor private lazy var metadataDecodeReceiver = NativeMetadataDecodeReceiver(core: self)
    @MainActor private var ownedMetadataHostIdentity = UUID()
    @MainActor private var ownedMetadataIntent: NativeMetadataIntent?
    @MainActor private var ownedMetadataDecode = UUID()
    @MainActor private var ownedMetadataTask: Task<Void, Never>?
    @MainActor private var ownedMetadataOverlayDecode = UUID()
    @MainActor private var ownedMetadataOverlayTask: Task<Void, Never>?
    /// One recovery per cause for a host request (refusal retry and identity-change replay), plus the
    /// refusal retry still owed until native mutation settlement or an admission by any path.
    @MainActor private var ownedMetadataRedispatch = MetadataRedispatchBudget()
    private var nativeFacadeStorage: VortxNativeCoreFacade?
    private var nativeCredentialCapture: CredentialScopeRegistry.Capture?
    private var nativeInstallGeneration = UUID()
    // Callback delivery belongs to the facade installation, not a profile operation. Profile
    // switches rotate nativeInstallGeneration to retire old playback/edit targets while the
    // same facade keeps fetching and publishing the newly selected profile's resources.
    private var nativeCallbackGeneration = UUID()
    private var nativeProfileBaseline: [UserProfile] = []
    private var nativeAccountEditRequests: [UUID: (CredentialScopeRegistry.Capture, VortxNativeProfiles.AccountRebindRequest)] = [:]
    private var nativePublishedCredentialSlot: String?
    private var nativePublishedAccountGeneration: UUID?
    // ProfileStore publishes before the account generation is admitted. The same history can
    // arrive during that gap and never change again. Wake only Home after publication.
    @MainActor let homeProfilePublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    @MainActor let homeHistoryPublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    private var nativeFacade: VortxNativeCoreFacade? { nativeFacadeLock.withLock { nativeFacadeStorage } }
    #if os(macOS)
    @MainActor
    private var quitProgressObserver: NSObjectProtocol?
    #endif
    /// Which add-ons the current viewer reads from. A running merge of the same owner keeps it.
    var nativeRegistryBinding: VortxNativeCoreFacade.RegistryBinding? { nativeFacade?.viewerBinding }
    var hasNativeSession: Bool { nativeFacade?.isAvailable == true }

    @MainActor private var hiddenProgressNotice: UUID?
    @MainActor var progressSaveNotice: VortxNativeCoreFacade.ProgressSaveNotice? {
        guard let notice = nativeFacade?.progressSaveNotice, notice.id != hiddenProgressNotice else { return nil }
        return notice
    }
    @MainActor func hideProgressSaveNotice(_ id: UUID) {
        guard progressSaveNotice?.id == id else { return }
        hiddenProgressNotice = id
        objectWillChange.send()
    }
    var nativeCheckpointRequiresReopen: Bool { nativeFacade?.requiresCheckpointReopen == true }
    @MainActor
    func hasCertifiedNativeSession(capture: CredentialScopeRegistry.Capture, profileID: UUID?) -> Bool {
        nativeFacadeLock.withLock {
            guard let binding = currentNativePlaybackBinding() else { return false }
            return binding.credential == capture && binding.profileID == profileID
        }
    }
    @MainActor
    func settleResidentNativeSession(capture: CredentialScopeRegistry.Capture) async {
        guard CredentialScopeRegistry.shared.isCurrent(capture),
              let facade = nativeFacadeLock.withLock({ nativeCredentialCapture == capture ? nativeFacadeStorage : nil }),
              facade.isAvailable else { return }
        await facade.settleNativeMutations()
        guard CredentialScopeRegistry.shared.isCurrent(capture),
              nativeFacadeLock.withLock({ nativeFacadeStorage === facade && nativeCredentialCapture == capture }) else { return }
        // The facade FIFO can settle before the user operation's MainActor continuation publishes
        // its roster epoch. Certify that accepted snapshot now, not the temporarily stale projection.
        try? refreshNativeProfiles()
    }
    struct NativeResourceRestoreReceipt {
        let credential: CredentialScopeRegistry.Capture
        let profileID: UUID
        let intent: NativeForegroundSyncPolicy.ResourceIntent
    }
    private struct NativeResourceIntentScope: Equatable, Sendable {
        let credential: CredentialScopeRegistry.Capture
        let profileID: UUID?
    }
    private struct LibraryLoadIdentity: Equatable {
        let credential: CredentialScopeRegistry.Capture
        let profileID: UUID?
        let installation: UUID
    }
    private var nativeSearchRequestScope: NativeResourceIntentScope?
    @MainActor
    func captureNativeResourceRestore(capture: CredentialScopeRegistry.Capture,
                                      profileID: UUID?) -> NativeResourceRestoreReceipt? {
        guard CredentialScopeRegistry.shared.isCurrent(capture), ProfileStore.shared.activeID == profileID, let profileID else { return nil }
        let scope = NativeResourceIntentScope(credential: capture, profileID: profileID)
        let searchScope = nativeFacadeLock.withLock { nativeSearchRequestScope }
        let metadata = metaLoadTargetLock.withLock { (nativeMetaRequestAction, nativeMetaRequestGeneration, nativeMetaRequestScope) }
        return .init(credential: capture, profileID: profileID,
                     intent: .init(searchQuery: searchLoaded && searchScope == scope ? searchPublication.activeQuery : nil,
                                   metadataAction: metadata.2 == scope ? metadata.0 : nil, metadataGeneration: metadata.1))
    }
    func nativePlaybackSnapshot() -> VortxJSON? {
        guard let binding = nativeFacadeLock.withLock({ currentNativeViewerBinding() }),
              let (facade, profile) = nativeViewerBinding(.native(binding)),
              let expected = facade.watchlistBinding,
              expected.profileID == profile.uuidString,
              expected.accountGeneration == binding.accountGeneration else { return nil }
        // Keep the captured install/credential owner until the typed value is accepted. The
        // facade also checks its profile generation, so A -> B -> A cannot revive this read.
        return nativeFacadeLock.withLock {
            guard nativeFacadeStorage === facade, currentNativeViewerBinding() == binding else { return nil }
            return facade.playbackSnapshot(expected: expected)
        }
    }
    /// For profile, account and add-on edits: nil while any merge or profile change is running.
    func captureNativePlaybackTarget() -> PlaybackMutationTarget {
        nativeFacadeLock.withLock { .native(currentNativePlaybackBinding()) }
    }
    /// Who is watching. Playback, Home and watch history use this one: it is read from the local
    /// acknowledged state, so a running merge of the same owner neither empties nor retires it.
    func captureNativeViewerTarget() -> PlaybackMutationTarget {
        nativeFacadeLock.withLock { .native(currentNativeViewerBinding()) }
    }
    /// Retire inside B BEFORE any install/published-account/source replacement.
    /// Worker reads release this short scalar lock before touching F or mirrors.
    fileprivate final class NativePlaybackReadLifetime: Sendable {
        let subtitleDomain = UUID()
        private let state = OSAllocatedUnfairLock(initialState: UUID())
        func capture() -> UUID { state.withLock { $0 } }
        func accepts(_ original: UUID) -> Bool { state.withLock { $0 == original } }
        func retire() -> CredentialPublicationOutbox.SubtitleRetirement {
            let retirement = CredentialPublicationOutbox.beginSubtitleRetirement(domain: subtitleDomain)
            state.withLock { $0 = UUID() }
            return retirement
        }
        /// Called only after the original outer B transaction has unlocked.
        func completeRetirement(_ retirement: CredentialPublicationOutbox.SubtitleRetirement) {
            CredentialPublicationOutbox.drainSubtitleRenderers(retirement)
            Task {
                await CredentialPublicationOutbox.waitForSubtitleRetirement(retirement)
                CredentialPublicationOutbox.finishSubtitleRetirement(retirement)
            }
        }
    }
    /// A read predicate only, never FIFO/mutation/checkpoint/metadata authority.
    /// No CoreBridge reference, actor object or current singleton is retained.
    struct NativePlaybackReadCapability: Sendable {
        let binding: PlaybackMutationOwnershipPolicy.NativeBinding
        let publishedAccount: UUID
        let facadeBinding: VortxNativeCoreFacade.WatchlistBinding
        let publicationEpoch: UInt64
        let sourceID: UUID
        fileprivate let facade: VortxNativeCoreFacade
        fileprivate let originalInstallationIsCurrent: @Sendable () -> Bool
        fileprivate let originalEpochIsCurrent: @Sendable () -> Bool
        fileprivate init(binding: PlaybackMutationOwnershipPolicy.NativeBinding, publishedAccount: UUID,
            facadeBinding: VortxNativeCoreFacade.WatchlistBinding, publicationEpoch: UInt64,
            sourceID: UUID, facade: VortxNativeCoreFacade,
            originalInstallationIsCurrent: @escaping @Sendable () -> Bool,
            originalEpochIsCurrent: @escaping @Sendable () -> Bool) {
            self.binding = binding; self.publishedAccount = publishedAccount
            self.facadeBinding = facadeBinding; self.publicationEpoch = publicationEpoch
            self.sourceID = sourceID; self.facade = facade
            self.originalInstallationIsCurrent = originalInstallationIsCurrent
            self.originalEpochIsCurrent = originalEpochIsCurrent
        }
        func owns(_ original: PlaybackMutationTarget?) -> Bool {
            original == PlaybackMutationTarget.native(binding)
        }
        func isCurrent(registryGeneration: UUID) -> Bool {
            isCurrent() && facade.viewerBinding?.generation == registryGeneration
        }
        func isCurrent() -> Bool {
            guard originalInstallationIsCurrent(), originalEpochIsCurrent(),
                  CredentialScopeRegistry.shared.isCurrent(binding.credential),
                  binding.accountGeneration == publishedAccount,
                  facadeBinding.accountGeneration == publishedAccount,
                  facadeBinding.profileID == binding.profileID.uuidString,
                  facadeBinding.scope.account == binding.credential.namespace,
                  let selection = ProfileSelectionRead.snapshot(),
                  selection.activeID == binding.profileID,
                  selection.activeProfile?.id == binding.profileID,
                  facade.sourceID == sourceID, facade.isAvailable,
                  facade.viewerBinding?.profileID == facadeBinding.profileID,
                  facade.watchlistBinding == facadeBinding else { return false }
            // Never hold the lifetime/epoch mutex across F or a profile read.
            // Recheck the ORIGINAL witnesses, not a newly acquired owner.
            return originalInstallationIsCurrent() && originalEpochIsCurrent()
                && CredentialScopeRegistry.shared.isCurrent(binding.credential)
                && ProfileSelectionRead.snapshot() == selection
                && facade.watchlistBinding == facadeBinding
                && facade.viewerBinding?.profileID == facadeBinding.profileID
        }
    }
    /// Only an explicit initiating owner entry calls this BEFORE its worker hop.
    /// B -> scalar/F reads only. No callback, publisher, I/O or await under B.
    @MainActor
    func captureNativePlaybackReadCapability(_ target: PlaybackMutationTarget) -> NativePlaybackReadCapability? {
        let epoch = capturePublicationToken().epoch, epochState = publicationEpochState
        let callbacks = nativeCallbackLifetime
        return nativeFacadeLock.withLock {
            guard case .native(let binding?) = target,
                  currentNativeViewerBinding() == binding,
                  let facade = nativeFacadeStorage,
                  nativeCredentialCapture == binding.credential,
                  let published = nativePublishedAccountGeneration,
                  binding.accountGeneration == published,
                  let facadeBinding = facade.watchlistBinding,
                  facadeBinding.accountGeneration == published,
                  facadeBinding.profileID == binding.profileID.uuidString else { return nil }
            let lifetime = nativePlaybackReadLifetime, stamp = lifetime.capture()
            let callbackInstallation = nativeCallbackGeneration, source = facade.sourceID
            guard callbacks.accepts(callbackInstallation, credential: binding.credential, sourceID: source) else { return nil }
            let capability = NativePlaybackReadCapability(binding: binding, publishedAccount: published,
                facadeBinding: facadeBinding, publicationEpoch: epoch, sourceID: source, facade: facade,
                originalInstallationIsCurrent: {
                    lifetime.accepts(stamp)
                        && callbacks.accepts(callbackInstallation, credential: binding.credential, sourceID: source)
                }, originalEpochIsCurrent: { epochState.withLock { $0 == epoch } })
            return capability.isCurrent() ? capability : nil
        }
    }

    func nativePlaybackTargetIsCurrent(_ target: PlaybackMutationTarget) -> Bool { nativePlaybackBinding(target) != nil }
    func nativeViewerTargetIsCurrent(_ target: PlaybackMutationTarget) -> Bool { nativeViewerBinding(target) != nil }
    /// Manual UI gestures acknowledge persistence, not merely admission to the native FIFO.
    @MainActor
    func setNativeLibraryMembership(id: String, type: String, name: String, poster: String?, genres: [String]? = nil, present: Bool,
                                    target: PlaybackMutationTarget) async throws {
        guard let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration else { throw VortxNativeError.superseded }
        let detail = (metaDetails?.meta).flatMap { $0.id == id && $0.type == type ? $0 : nil }
        let preview = boardRows.flatMap(\.items).first { $0.id == id && $0.type == type }
        let facts = LibraryGenreFacts.normalized(genres)
            ?? LibraryGenreFacts.normalized(detail?.genres)
            ?? LibraryGenreFacts.normalized(preview?.genres)
        try await facade.setLibraryMembership(id: id, type: type, name: name, poster: poster, genres: facts, present: present,
                                              profileID: profile.uuidString, expectedAccountGeneration: epoch)
        guard nativeViewerBinding(target)?.0 === facade else { throw VortxNativeError.superseded }
        // Mirror both directions only after the native checkpoint acknowledged persistence,
        // and while the exact owner/profile still owns this gesture. The coordinator keeps
        // its owner-profile, provider-session and opt-in gates; a failed/stale write sends nothing.
        let meta = PlaybackMeta(libraryId: id, videoId: id, type: type, name: name,
                                poster: poster, season: nil, episode: nil)
        if present { ScrobbleCoordinator.shared.addedToLibrary(meta) }
        else { ScrobbleCoordinator.shared.removedFromLibrary(meta) }
    }
    @MainActor
    func markNativeVideoWatched(_ video: CoreVideo, _ isWatched: Bool,
                                expected: LibraryWatchedMutationPolicy.DetailTarget, target: PlaybackMutationTarget) async throws {
        guard let resident = metaDetails?.meta,
              LibraryWatchedMutationPolicy.residentMatches(expected, residentID: resident.id, residentType: resident.type),
              resident.videos?.contains(where: { $0.id == video.id }) == true,
              let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration else { throw VortxNativeError.superseded }
        try await facade.setWatchedVideosAcknowledged(metaID: resident.id, videoIDs: [video.id], name: resident.name,
            type: resident.type, poster: resident.poster, watched: isWatched, profileID: profile.uuidString,
            expectedAccountGeneration: epoch)
        guard nativeViewerBinding(target)?.0 === facade else { throw VortxNativeError.superseded }
    }
    /// A review carries the original accepted episode list, history revision and viewer
    /// across the alert. The caller never supplies a replacement ID list on confirmation.
    @MainActor
    func reviewEpisodeWatchPrefix(_ anchor: CoreVideo, title: String,
                                  viewer: EpisodeWatchViewer) async throws -> EpisodeWatchReview {
        guard viewer.isCurrent(core: self), !playerActive,
              let details = metaDetails, details.watchedVideoIds != nil,
              let meta = details.meta, meta.id == title, meta.type == "series",
              meta.behaviorHints?.hasScheduledVideos != true,
              let reader = captureNativePlaybackReadCapability(viewer.target),
              let revision = historyFileSnapshot(for: reader),
              let intent = ownedMetadataIntent, let selection = ownedMetadataSelection,
              nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection),
              let original = reader.facade.captureHostChange(fields: ["meta_details"]),
              reader.facade.metadataSelection(for: original, expected: intent.owner.navigation) == selection,
              details.selected?.liveProvider == nil, details.selected?.onDemandProvider == nil,
              let provider = details.selectedEpisodeProvider,
              let items = original.values["meta_details"]?["metaItems"]?.array,
              let inventory = EpisodeWatchPrefix.inventory(items, title: title, provider: provider) else {
            throw VortxNativeError.superseded
        }
        let videos = details.appleCWLaunchEpisodes(for: title)
        let worker = Task.detached(priority: .userInitiated) {
            try EpisodeWatchPrefix.review(title: title, through: anchor, videos: videos,
                inventory: inventory, playback: revision.playback, library: revision.library, now: Date())
        }
        let plan = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                         onCancel: { worker.cancel() })
        try Task.checkCancellation()
        let valid: @Sendable () -> Bool = {
            reader.isCurrent() && reader.facade.metadataSelectionIsCurrent(selection)
                && reader.facade.acceptsChange(original, field: "meta_details", settlingResource: true)
        }
        guard let plan, viewer.isCurrent(core: self), valid(), metaDetails?.selectedEpisodeProvider == provider else {
            throw VortxNativeError.superseded
        }
        let player = playerActiveSnapshotState
        let authority = ServerWatchAuthority {
            guard !player.withLock({ $0 }), !ProfileStore.activeIsKids(),
                  LegacyWatchOwnership.applicationEpochIsCurrent(viewer.epoch),
                  let selected = ProfileSelectionRead.snapshot(), selected.activeID == reader.binding.profileID,
                  selected.activeProfile?.id == reader.binding.profileID else { return false }
            return reader.originalInstallationIsCurrent() && reader.originalEpochIsCurrent()
                && CredentialScopeRegistry.shared.isCurrent(reader.binding.credential)
        }
        let reviewed = VortxNativeCoreFacade.WatchedReview(source: authority) {
            // Run after earlier queued actions, outside the facade lock. Even a hidden
            // reset or a new playhead that has not repainted the rail retires the count.
            valid() && reader.facade.historyFileSnapshot(expected: reader.facadeBinding) == revision
        }
        return EpisodeWatchReview(plan: plan, viewer: viewer, title: title) { [weak self] in
            try Task.checkCancellation()
            guard let self, !plan.ids.isEmpty, viewer.isCurrent(core: self), valid(),
                  self.nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection),
                  self.metaDetails?.selectedEpisodeProvider == provider,
                  self.metaDetails?.appleCWLaunchEpisodes(for: title) == videos,
                  let (facade, profile) = self.nativeViewerBinding(viewer.target),
                  facade === reader.facade else { throw VortxNativeError.superseded }
            try await facade.setWatchedVideosAcknowledged(metaID: title, videoIDs: plan.ids, name: meta.name,
                type: meta.type, poster: meta.poster, watched: true, profileID: profile.uuidString,
                expectedAccountGeneration: reader.publishedAccount, reviewed: reviewed)
            guard viewer.isCurrent(core: self) else { throw VortxNativeError.superseded }
        }
    }

    struct NativeProfileActionAdmission {
        let credential: CredentialScopeRegistry.Capture
        let profileID: UUID?
        let target: PlaybackMutationTarget
    }
    @MainActor
    func captureNativeProfileActionAdmission() -> NativeProfileActionAdmission {
        .init(credential: CredentialScopeRegistry.shared.capture(), profileID: ProfileStore.shared.activeID,
              target: captureNativePlaybackTarget())
    }
    /// A cached roster can appear before cold-start restoration finishes. Wait under the original
    /// owner/profile fence, then capture a real acknowledged target. Never upgrade a stale live target.
    @MainActor
    func prepareNativeProfileActionTarget(_ admission: NativeProfileActionAdmission) async -> PlaybackMutationTarget? {
        await NativeProfileActionPreparation.target(isCurrent: {
            CredentialScopeRegistry.shared.isCurrent(admission.credential)
                && ProfileStore.shared.activeID == admission.profileID
        }, capture: {
            if case .native(let binding?) = admission.target {
                return self.nativePlaybackTargetIsCurrent(.native(binding)) ? admission.target : nil
            }
            let target = self.captureNativePlaybackTarget()
            return self.nativePlaybackTargetIsCurrent(target) ? target : nil
        }, prepare: {
            // A tap during a merge waits for it. A viewer that is gone is never replaced.
            if case .native(_?) = admission.target,
               !self.nativeViewerTargetIsCurrent(admission.target) { return }
            if let facade = self.nativeFacade, facade.isAvailable {
                // An admitted profile transaction owns the FIFO; do not replace its session.
                await facade.settleNativeMutations()
            } else {
                _ = await VortXSyncManager.shared.restoreNativeCheckpoint(credentialCapture: admission.credential, userInitiated: true)
            }
        })
    }
    @MainActor
    var nativeProfileRecoveryMessage: String {
        if !VortXSyncManager.shared.isSignedIn { return "Sign in to your VortX account to open or save profiles." }
        if !hasNativeSession { return "Couldn't load your profiles. Your saved data is safe. Tap again to retry, or open Account settings." }
        return "The profile changed while loading. Tap again to try once more."
    }
    @MainActor
    func reportNativeProfileFailure(_ operation: String, error: Error? = nil) {
        let reason = nativeFacadeLock.withLock { () -> String in
            guard let profile = ProfileStore.shared.activeID else { return "no_active_profile" }
            guard let capture = nativeCredentialCapture else { return "session_not_installed" }
            guard CredentialScopeRegistry.shared.isCurrent(capture) else { return "credential_changed" }
            guard let facade = nativeFacadeStorage, facade.isAvailable else { return "session_unavailable" }
            guard let nativeID = facade.registryBinding?.profileID else { return "profile_transition_pending" }
            guard nativeID == profile.uuidString else {
                return UUID(uuidString: nativeID) == profile ? "profile_id_case_mismatch" : "profile_binding_mismatch"
            }
            guard nativePublishedAccountGeneration == facade.accountGeneration else { return "profile_not_published" }
            return "native_dispatch_rejected"
        }
        // Static categories only: no names, UUIDs, credential slots, account IDs or raw errors.
        DiagnosticsLog.log("profiles", "operation=\(operation) result=rejected reason=\(reason) error=\(VortxNativeError.diagnosticCode(error)) checkpoint=\(VortXSyncManager.shared.nativeCheckpointStatus)")
    }
    /// Called only under nativeFacadeLock. The viewer while no merge or profile change is running.
    private func currentNativePlaybackBinding() -> PlaybackMutationOwnershipPolicy.NativeBinding? {
        guard let binding = currentNativeViewerBinding(),
              nativeFacadeStorage?.registryBinding?.profileID == binding.profileID.uuidString else { return nil }
        return binding
    }
    /// Called only under nativeFacadeLock; never substitute a new session into a captured target.
    private func currentNativeViewerBinding() -> PlaybackMutationOwnershipPolicy.NativeBinding? {
        guard let selection = ProfileSelectionRead.snapshot(), let profile = selection.activeProfile?.id,
              selection.activeID == profile, let capture = nativeCredentialCapture,
              CredentialScopeRegistry.shared.isCurrent(capture), let facade = nativeFacadeStorage,
              facade.isAvailable, facade.viewerBinding?.profileID == profile.uuidString else { return nil }
        let epoch = facade.accountGeneration
        guard nativePublishedAccountGeneration == epoch else { return nil }
        return .init(profileID: profile, credential: capture, sessionGeneration: nativeInstallGeneration, accountGeneration: epoch)
    }
    #if os(tvOS)
    var hasUnappliedTopShelfProfile: Bool { nativeFacade?.topShelfProjection != nil }
    var hasPendingTopShelfSync: Bool { nativeFacade?.topShelfSyncPending == true }

    /// A profile can be accepted before the detached history sample reaches Home.
    /// Read the acknowledged preview for the original target. An empty preview is a real removal.
    @MainActor func acknowledgedShelfItems(for target: PlaybackMutationTarget) -> [CoreCWItem]? {
        let field = "continue_watching_preview"
        guard let (facade, profile) = nativePlaybackBinding(target), facade.topShelfProjection == nil,
              let receipt = facade.captureHostChange(fields: [field]),
              receipt.profileID == profile.uuidString,
              let preview = Self.nativeLegacyDecode(CoreCWPreview.self, value: receipt.values[field]),
              facade.acceptsChange(receipt, field: field), facade.topShelfProjection == nil,
              nativePlaybackBinding(target)?.0 === facade else { return nil }
        return preview.items.excludingUnboundLive(LiveStationPrivacy.membership, always: true)
    }

    /// If the merge committed but publication failed, clear immediately. The
    /// next successful projection can still satisfy the queued refresh.
    @MainActor private func protectTopShelfAfterMerge(_ facade: VortxNativeCoreFacade) {
        guard nativeFacade === facade, facade.topShelfProjection != nil else { return }
        TopShelfSnapshotWriter.publishCurrent()
    }

    /// Only schedules a fresh, gated publication. Never grants reads or mutations
    /// while the normal native playback binding is unavailable during a merge.
    func deferTopShelfRefresh(profileID: UUID, matching target: PlaybackMutationTarget?,
                              refresh: @escaping @MainActor @Sendable () -> Void) -> Bool {
        nativeFacadeLock.withLock {
            guard let selection = ProfileSelectionRead.snapshot(),
                  selection.activeID == profileID, selection.activeProfile?.id == profileID,
                  let capture = nativeCredentialCapture, CredentialScopeRegistry.shared.isCurrent(capture),
                  let facade = nativeFacadeStorage, let account = nativePublishedAccountGeneration else { return false }
            if let target {
                let binding = PlaybackMutationOwnershipPolicy.NativeBinding(
                    profileID: profileID, credential: capture,
                    sessionGeneration: nativeInstallGeneration, accountGeneration: account)
                guard PlaybackMutationOwnershipPolicy.allowsNative(target, binding: binding) else { return false }
            }
            return facade.whenTopShelfSyncSettles(profileID: profileID, account: account, refresh: refresh)
        }
    }
    #endif

    private func nativeViewerBinding(_ target: PlaybackMutationTarget) -> (VortxNativeCoreFacade, UUID)? {
        return nativeFacadeLock.withLock {
            guard let binding = currentNativeViewerBinding(),
                  PlaybackMutationOwnershipPolicy.allowsNative(target, binding: binding), let facade = nativeFacadeStorage else { return nil }
            return (facade, binding.profileID)
        }
    }
    private func nativePlaybackBinding(_ target: PlaybackMutationTarget) -> (VortxNativeCoreFacade, UUID)? {
        return nativeFacadeLock.withLock {
            guard let binding = currentNativePlaybackBinding(),
                  PlaybackMutationOwnershipPolicy.allowsNative(target, binding: binding), let facade = nativeFacadeStorage else { return nil }
            return (facade, binding.profileID)
        }
    }
    @MainActor func detailEpisodePosition(id: String, type: String) -> VortxLibraryMembership.EpisodePosition? {
        if usesNativeProfileState {
            guard let reader = captureNativeWatchlistTarget(),
                  let value = reader.facade.episodePosition(id: id, type: type, expected: reader.binding),
                  nativeWatchlistTargetIsCurrent(reader) else { return nil }
            return value
        }
        if !ProfileStore.shared.activeUsesEngineHistory {
            guard let entry = ProfileStore.shared.watch[id], let video = entry.videoId else { return nil }
            return .init(videoId: video, timeOffsetMs: Double(entry.timeOffsetMs), durationMs: Double(entry.durationMs))
        }
        guard let item = metaDetails?.libraryItem, item.id == id, let video = item.state.videoId else { return nil }
        return .init(videoId: video, timeOffsetMs: item.state.timeOffset, durationMs: item.state.duration)
    }
    @MainActor private func cachedNativeResumeSeconds(for meta: PlaybackMeta) -> Double? {
        let id = meta.usesSeriesLifecycle ? meta.videoId : meta.libraryId
        guard let reader = captureNativeWatchlistTarget(),
              let value = reader.facade.cachedResumeSeconds(id: id, expected: reader.binding),
              nativeWatchlistTargetIsCurrent(reader),
              nativeViewerBinding(.native(reader.owner))?.0 === reader.facade else { return nil }
        return value
    }
    @MainActor
    func nativeResumeSeconds(for meta: PlaybackMeta, target: PlaybackMutationTarget,
                             edition: VortxNativeSession.ServerEdition?) async -> Double? {
        let id = meta.usesSeriesLifecycle ? meta.videoId : meta.libraryId
        guard let reader = captureNativeWatchlistTarget(), nativeViewerBinding(target)?.0 === reader.facade,
              let value = try? await reader.facade.resumeSeconds(id: id, expected: reader.binding, edition: edition),
              nativeWatchlistTargetIsCurrent(reader), nativeViewerBinding(target)?.0 === reader.facade else { return nil }
        return value
    }
    @MainActor
    func nativeResumeSeconds(for meta: PlaybackMeta, target: PlaybackMutationTarget) async -> Double {
        await nativeResumeSeconds(for: meta, target: target, edition: nil) ?? 0
    }
    func reportNativeProgress(for meta: PlaybackMeta, positionSeconds: Double, durationSeconds: Double,
                              target: PlaybackMutationTarget, edition: VortxNativeCoreFacade.EditionProgress? = nil) {
        guard let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration else {
            DiagnosticsLog.log("native-playback", "operation=report_progress result=rejected reason=owner_or_profile_unavailable"); return
        }
        guard positionSeconds.isFinite, durationSeconds.isFinite, positionSeconds >= 0, durationSeconds > 0,
              positionSeconds * 1000 < Double(UInt64.max), durationSeconds * 1000 < Double(UInt64.max) else {
            DiagnosticsLog.log("native-playback", "operation=report_progress result=rejected reason=invalid_time"); return
        }
        let isEpisodic = EpisodePlaybackIdentity.isEpisodicContext(type: meta.type, season: meta.season,
                                                                 episode: meta.episode, videoID: meta.videoId)
        let identity = NativeForegroundSyncPolicy.progressIdentity(isEpisodic: isEpisodic,
                                                                   libraryID: meta.libraryId, videoID: meta.videoId)
        guard identity != .reject else {
            DiagnosticsLog.log("native-playback", "operation=report_progress result=rejected reason=episode_identity_unavailable"); return
        }
        var action: [String: VortxJSON] = ["type": .string("report_progress"), "metaId": .string(meta.libraryId),
                                          "name": .string(meta.name), "positionMs": .unsigned(UInt64(positionSeconds * 1000)),
                                          "durationMs": .unsigned(UInt64(durationSeconds * 1000)),
                                          "metadata": .object(["type": .string(meta.type), "poster": meta.poster.map(VortxJSON.string) ?? .null])]
        if case .episode(let videoID) = identity { action["videoId"] = .string(videoID) }
        let accepted = facade.dispatchForProfile(.object(action), profileID: profile.uuidString, expectedAccountGeneration: epoch, edition: edition)
        DiagnosticsLog.log("native-playback", "operation=report_progress admitted=\(accepted) positionMs=\(UInt64(positionSeconds * 1000)) durationMs=\(UInt64(durationSeconds * 1000)) episode=\(isEpisodic)")
    }
    private func nativeWatchedIntent(id: String, videoID: String? = nil, name: String, type: String,
                                     poster: String?, watched: Bool, target: PlaybackMutationTarget? = nil) {
        let target = target ?? .capture(core: self)
        guard let (facade, profile) = nativeViewerBinding(target), case .native(let binding?) = target, let epoch = binding.accountGeneration else {
            DiagnosticsLog.log("native-playback", "operation=watched_intent result=rejected reason=owner_or_profile_unavailable"); return
        }
        var action: [String: VortxJSON] = ["type": .string(watched ? "mark_watched" : "reset_watched"), "metaId": .string(id),
                                          "name": .string(name), "metadata": .object(["type": .string(type), "poster": poster.map(VortxJSON.string) ?? .null])]
        if let videoID { action["videoId"] = .string(videoID) }
        let accepted = facade.dispatchForProfile(.object(action), profileID: profile.uuidString, expectedAccountGeneration: epoch)
        DiagnosticsLog.log("native-playback", "operation=watched_intent admitted=\(accepted) watched=\(watched) episode=\(videoID != nil)")
    }
    private struct ServerWatchAuthority: VortxMutationAuthority {
        let current: @Sendable () -> Bool
        func withActive(_ operation: () throws -> Void) throws {
            guard current() else { throw VortxNativeError.superseded }
            try operation()
        }
    }

    @MainActor
    func historyFileSnapshot(for reader: NativePlaybackReadCapability) -> VortxNativeCoreFacade.HistoryFileSnapshot? {
        guard reader.isCurrent(), !ProfileStore.activeIsKids(),
              let snapshot = reader.facade.historyFileSnapshot(expected: reader.facadeBinding),
              reader.isCurrent(), !ProfileStore.activeIsKids() else { return nil }
        return snapshot
    }

    private static func prepareHistoryImport(
        _ history: PortableWatchHistory, from revision: VortxNativeCoreFacade.HistoryFileSnapshot
    ) async throws -> (PortableWatchHistory.ImportPlan, VortxJSON?) {
        try await Task.detached(priority: .userInitiated) {
            let snapshot = try PortableWatchHistory.Snapshot(playback: JSONEncoder().encode(revision.playback),
                                                            library: JSONEncoder().encode(revision.library))
            let plan = try snapshot.plan(history)
            let document = plan.count == 0 ? nil : try JSONDecoder().decode(VortxJSON.self, from: plan.document())
            return (plan, document)
        }.value
    }

    /// An unchanged file needs no account fetch. A session with an authenticated
    /// account base already checks the entire updated backup during local commit.
    @MainActor
    func importWatchHistory(_ history: PortableWatchHistory, for reader: NativePlaybackReadCapability) async throws
        -> (imported: Int, unchanged: Int) {
        typealias Failure = PortableWatchHistory.Failure
        guard let initial = historyFileSnapshot(for: reader) else { throw Failure.unavailable }
        let first = try await Self.prepareHistoryImport(history, from: initial)
        try Task.checkCancellation()
        guard reader.isCurrent(), !ProfileStore.activeIsKids() else { throw Failure.unavailable }
        if first.0.count == 0 { return (0, first.0.unchanged) }
        let validator: XperiencePreparedExport?
        if case .account = reader.binding.credential.scope, !initial.usesRetainedAccount {
            validator = try await VortXSyncManager.shared.prepareXperienceExportBudget(
                capture: reader.binding.credential,
                sourceIsCurrent: { reader.isCurrent() && !ProfileStore.activeIsKids() })
        } else {
            validator = nil
        }
        try Task.checkCancellation()
        guard let revision = historyFileSnapshot(for: reader),
              revision.usesRetainedAccount == initial.usesRetainedAccount else { throw Failure.unavailable }
        let (plan, document) = revision == initial ? first : try await Self.prepareHistoryImport(history, from: revision)
        try Task.checkCancellation()
        guard reader.isCurrent(), !ProfileStore.activeIsKids() else { throw Failure.unavailable }
        guard let document else { return (0, plan.unchanged) }
        // Check only independent lifetime witnesses inside the final checkpoint authority.
        let source = ServerWatchAuthority {
            guard let selection = ProfileSelectionRead.snapshot(),
                  selection.activeID == reader.binding.profileID,
                  selection.activeProfile?.id == reader.binding.profileID else { return false }
            return !ProfileStore.activeIsKids() && reader.originalInstallationIsCurrent()
                && reader.originalEpochIsCurrent() && CredentialScopeRegistry.shared.isCurrent(reader.binding.credential)
        }
        let saved = await reader.facade.applyHistoryFile(document, expected: reader.facadeBinding, source: source,
                                                         checkpointValidator: validator) { _ in
            reader.isCurrent() && !ProfileStore.activeIsKids()
                && reader.facade.historyFileSnapshot(expected: reader.facadeBinding) == revision
        }
        guard saved, reader.isCurrent(), !ProfileStore.activeIsKids() else { throw Failure.saveUnconfirmed }
        return (plan.count, plan.unchanged)
    }

    @MainActor
    func applyJellyfinWatch(_ meta: PlaybackMeta, watched: Bool, target: PlaybackMutationTarget,
                            reviewed: JellyfinWatchMark, current: @escaping @Sendable () -> Bool) async -> Bool {
        guard current(), let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let expected = facade.watchlistBinding,
              expected.profileID == profile.uuidString, expected.accountGeneration == binding.accountGeneration,
              let reader = captureNativePlaybackReadCapability(target) else { return false }
        // This import uses no tracker or manual playback callbacks.
        var action: [String: VortxJSON] = ["type": .string(watched ? "mark_watched" : "reset_watched"),
            "metaId": .string(meta.libraryId), "name": .string(meta.name),
            "metadata": .object(["type": .string(meta.type), "poster": meta.poster.map(VortxJSON.string) ?? .null])]
        if meta.type == "series" { action["videoId"] = .string(meta.videoId) }
        let source = ServerWatchAuthority {
            guard let selected = ProfileSelectionRead.snapshot(), selected.activeID == profile,
                  selected.activeProfile?.id == profile, selected.activeProfile?.isOwner == true else { return false }
            return current() && !ProfileStore.activeIsKids() && reader.originalInstallationIsCurrent()
                && reader.originalEpochIsCurrent() && CredentialScopeRegistry.shared.isCurrent(binding.credential)
        }
        return await facade.applyServerWatch(.object(action), expected: expected, source: source) { state in
            reader.isCurrent() && JellyfinWatchHistory.read(state, title: meta.libraryId, video: meta.videoId, type: meta.type) == reviewed
        }
    }

    /// Native series bulk operations are constrained to the exact episode inventory in the
    /// currently accepted metadata response.  IDs are opaque provider identities: never derive
    /// them from season/episode numbers or use a title-level marker that would claim unseen future
    /// episodes.  The facade sends this list as one checkpointed kernel transaction.
    private func nativeWatchedInventoryIntent(id: String, videoIDs: [String], name: String, type: String,
                                              poster: String?, watched: Bool, target: PlaybackMutationTarget? = nil) {
        let target = target ?? .capture(core: self)
        guard let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration else { return }
        _ = facade.setWatchedVideos(metaID: id, videoIDs: videoIDs, name: name, type: type, poster: poster,
                                    watched: watched, profileID: profile.uuidString, expectedAccountGeneration: epoch)
    }
    private func resolveNativeWatchedInventory(id: String, name: String, type: String, poster: String?, watched: Bool,
                                               season: Int? = nil, target: PlaybackMutationTarget? = nil) {
        let target = target ?? .capture(core: self)
        guard let (facade, profile) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration else { return }
        Task { [weak facade] in
            _ = await facade?.resolveAndSetWatchedVideos(metaID: id, type: type, name: name, poster: poster,
                                                          watched: watched, profileID: profile.uuidString,
                                                          expectedAccountGeneration: epoch, season: season)
        }
    }
    @MainActor private func nativeDismissContinueWatching(id: String, target: PlaybackMutationTarget? = nil) {
        let target = target ?? .capture(core: self)
        guard let (facade, profile) = nativeViewerBinding(target), case .native(let binding?) = target, let epoch = binding.accountGeneration else { return }
        if facade.dispatchForProfile(.object(["type": .string("remove_from_continue_watching"), "metaId": .string(id)]),
                                     profileID: profile.uuidString, expectedAccountGeneration: epoch) {
            LastStreamStore.forget([id], profileID: profile)
        }
    }

    /// A settled, unlocked adult on the current account. Read the acknowledged record in
    /// place so a view never encodes the account or trusts a partial presentation profile.
    @MainActor func isUnrestrictedActiveAdult(_ target: PlaybackMutationTarget) -> Bool {
        let profiles = ProfileStore.shared
        guard !enginePublicationBlocked, !profiles.needsPicker, !ProfileStore.activeIsKids(),
              let profile = profiles.active, case .native(let binding?) = target,
              case .account = binding.credential.scope, profile.id == binding.profileID,
              profiles.nativePreferenceProjectionMatches(target),
              let (facade, _) = nativeViewerBinding(target), let registry = facade.viewerBinding,
              registry.profileID == profile.id.uuidString, registry.scope.account == binding.credential.namespace,
              let snapshot = facade.profileSnapshot(), snapshot.generation == binding.accountGeneration,
              snapshot.host["scope"] == .string(registry.scope.account),
              snapshot.host["ownerProfileId"] == .string(registry.scope.ownerProfileID),
              UnrestrictedProfileAccess.allows(profile, state: snapshot.state, host: snapshot.host)
        else { return false }
        return nativeViewerBinding(target)?.0 === facade && facade.viewerBinding == registry
    }

    /// This admits a challenge, never an edit. Check the live, acknowledged owner
    /// record, including restrictions that are absent from the display profile.
    @MainActor func canChallengeLiveOwner(_ target: PlaybackMutationTarget) -> Bool {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        guard !enginePublicationBlocked, !profiles.needsPicker, !ProfileStore.activeIsKids(),
              profiles.nativeProfileError == nil, profiles.pickerPresentation().pinChallenge == nil,
              sync.isSignedIn, sync.accountRestoreState == .ready, !sync.accountSignInAgainRequired,
              let profile = profiles.active, case .native(let binding?) = target,
              case .account(let id) = binding.credential.scope, profile.id == binding.profileID,
              sync.account?.id == id.uuidString.lowercased(),
              profiles.nativePreferenceProjectionMatches(target),
              let (facade, _) = nativePlaybackBinding(target), let registry = facade.registryBinding,
              registry.profileID == profile.id.uuidString, registry.scope.account == binding.credential.namespace,
              let snapshot = facade.profileSnapshot(), snapshot.generation == binding.accountGeneration,
              snapshot.host["scope"] == .string(registry.scope.account),
              snapshot.host["ownerProfileId"] == .string(registry.scope.ownerProfileID),
              UnrestrictedProfileAccess.permitsLivePINChallenge(profile, state: snapshot.state, host: snapshot.host)
        else { return false }
        return nativePlaybackBinding(target)?.0 === facade && facade.registryBinding == registry
    }

    /// Account ownership alone does not prove add-on ownership. A secondary with an independent
    /// account can still use Main's installations, which this shortcut must never reorder.
    @MainActor func nativeAddonOrderGeneration(for profile: UserProfile, requirePublishedOrder: Bool = true) -> UUID? {
        let id = profile.id.uuidString
        guard !enginePublicationBlocked, !profile.isKids, let facade = nativeFacade,
              let registry = facade.registryBinding, registry.profileID == id,
              profile.isOwner == (registry.scope.ownerProfileID == id),
              let state = facade.profileSnapshot()?.state, state["activeProfileId"] == .string(id),
              let record = state["roster"]?["profiles"]?[id], record["owner"] == .bool(profile.isOwner),
              record["deleted"] != .bool(true), record["parental"]?["kids"] == .bool(false),
              let account = try? VortxNativeProfiles.expectedBinding(state: state, profileID: profile.id).account,
              record["account"] == account, case .string(let kind) = account["kind"],
              case .string(let grant) = record["addons"] else { return nil }
        switch (profile.isOwner, profile.usesOwnAccount, kind, grant) {
        case (true, false, "local_only", "own"), (true, false, "local_only", "share_primary"),
             (false, true, "own", "own"), (false, false, "local_only", "share_primary"):
            break
        case (false, false, "shared", "share_primary") where account["value"] == .string(registry.scope.ownerProfileID):
            break
        default: return nil
        }
        // A new installation may follow another in the same import before its UI publication.
        // Replacements and removals always need the original, fully published membership.
        if !requirePublishedOrder { return registry.generation }
        return facade.addonOrderIsCurrent(addonsForManagement.map(\.transportUrl), registry: registry) ? registry.generation : nil
    }

    struct NativeAddonEditTarget {
        let viewer: NativeNavigationTarget
        let generation: UUID

        // Only the Main IPTV sheet supplies this check. A retained editor or an
        // installation submitted while unlocked must observe a later lock.
        var liveSettingsApproval: (@MainActor () -> Bool)?
        var liveRemovalCompletion: (@MainActor () -> Bool)?
        @MainActor var permitsLiveSettings: Bool {
            liveSettingsApproval?() ?? !LiveStationPrivacy.settingsLocked
        }
    }

    @MainActor func captureNativeAddonEditTarget(requirePublishedOrder: Bool = true) -> NativeAddonEditTarget? {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, !profiles.activeSharesMainAddons, let profile = profiles.active,
              profile.id == profiles.activeID, let viewer = captureNativeNavigationTarget(),
              let generation = nativeAddonOrderGeneration(for: profile, requirePublishedOrder: requirePublishedOrder)
        else { return nil }
        return .init(viewer: viewer, generation: generation)
    }

    @MainActor func nativeAddonEditorIsCurrent(_ target: NativeAddonEditTarget) -> Bool {
        nativeNavigationTargetIsCurrent(target.viewer) && captureNativeAddonEditTarget(requirePublishedOrder: false) != nil
    }

    @MainActor func nativeAddonEditTargetIsCurrent(_ target: NativeAddonEditTarget) -> Bool {
        nativeNavigationTargetIsCurrent(target.viewer) && captureNativeAddonEditTarget()?.generation == target.generation
    }

    @MainActor func nativePlaylistRemovalOwner(_ target: NativeAddonEditTarget) -> Data? {
        guard ProfileStore.shared.active?.isOwner == true, nativeAddonEditorIsCurrent(target),
              let registry = nativeFacade?.registryBinding, registry.profileID == registry.scope.ownerProfileID,
              !registry.scope.account.isEmpty else { return nil }
        return registry.scope.authenticatedData
    }

    @MainActor func nativePlaylistInventoriesMatch(_ target: NativeAddonEditTarget,
                                                   _ accepts: (String) -> Bool) -> Bool {
        guard nativePlaylistRemovalOwner(target) != nil, nativeAddonEditTargetIsCurrent(target),
              let facade = nativeFacadeLock.withLock({ () -> VortxNativeCoreFacade? in
                  guard let capture = nativeCredentialCapture, CredentialScopeRegistry.shared.isCurrent(capture) else { return nil }
                  return nativeFacadeStorage
              }) else { return false }
        return facade.playlistInventoriesMatch(generation: target.generation, accepts)
    }

    @MainActor func nativePlaylistCleanupIsReady(_ target: NativeAddonEditTarget) async -> Bool {
        guard let facade = nativeFacade, nativeAddonEditTargetIsCurrent(target) else { return false }
        await facade.settleNativeMutations()
        return nativeFacade === facade && nativeAddonEditTargetIsCurrent(target)
    }

    @MainActor private func dispatchNativeRemoval(_ descriptor: CoreDescriptor, target: NativeAddonEditTarget) -> Bool {
        guard !descriptor.isProtected, nativeAddonEditTargetIsCurrent(target),
              !LiveStationPrivacy.isLive(descriptor) || target.permitsLiveSettings,
              let raw = rawAddonsByUrl[descriptor.transportUrl] else { return false }
        return dispatchCtx(["action": addonMutationAction("UninstallAddon", local: "UninstallAddonLocal"),
                            "args": raw, "expectedRegistry": target.generation.uuidString])
    }

    @MainActor func nativeAddonRemovalIsCurrent(_ url: String, target: NativeAddonEditTarget) -> Bool {
        nativeAddonEditorIsCurrent(target) && nativeFacade?.confirmsRemovedAddon(url, from: target.generation) == true
    }

    @MainActor func uninstallAddonConfirmed(_ descriptor: CoreDescriptor, target: NativeAddonEditTarget) async -> Bool {
        let mutationToken = capturePublicationToken()
        guard !Task.isCancelled, addonMutationStillAllowed(mutationToken), let facade = nativeFacade,
              dispatchNativeRemoval(descriptor, target: target) else { return false }
        await facade.settleNativeMutations()
        return addonMutationStillAllowed(mutationToken) && nativeAddonRemovalIsCurrent(descriptor.transportUrl, target: target)
    }

    @MainActor @discardableResult
    func reorderAddonsForActiveProfile(_ urls: [String], profileID: UUID, expectedGeneration: UUID? = nil) -> Bool {
        guard ProfileStore.shared.activeID == profileID, !enginePublicationBlocked,
              let facade = nativeFacadeLock.withLock({ () -> VortxNativeCoreFacade? in
                  guard let capture = nativeCredentialCapture, CredentialScopeRegistry.shared.isCurrent(capture) else { return nil }
                  return nativeFacadeStorage
              }) else { return false }
        return facade.reorderAddonURLs(urls, profileID: profileID.uuidString, expectedGeneration: expectedGeneration)
    }

    @MainActor
    func mergeNativeSyncDocument(_ remote: VortxJSON?, capture: CredentialScopeRegistry.Capture, legacyMaterial: Data) async throws -> VortxJSON {
        guard CredentialScopeRegistry.shared.isCurrent(capture), !enginePublicationBlocked,
              let facade = nativeFacadeLock.withLock({ nativeCredentialCapture == capture ? nativeFacadeStorage : nil }) else { throw VortxNativeError.closed }
        #if os(tvOS)
        defer { protectTopShelfAfterMerge(facade) }
        #endif
        let document = try await facade.mergeSyncDocument(remote, legacyMaterial: legacyMaterial)
        guard CredentialScopeRegistry.shared.isCurrent(capture), !enginePublicationBlocked,
              nativeFacadeLock.withLock({ nativeFacadeStorage === facade && nativeCredentialCapture == capture }) else { throw VortxNativeError.superseded }
        #if os(tvOS)
        if remote != nil { try refreshNativeProfiles() }
        #endif
        return document
    }
    @MainActor
    func mergeNativeAccountDocument(_ remote: VortxJSON?, hostRemote: VortxJSON?, capture: CredentialScopeRegistry.Capture,
                                    legacyMaterial: Data?, hostEdits: [VortxNativeHostPreferences.Edit] = [], websiteEvents: [VortxJSON] = [], websiteAddonEvents: [VortxJSON] = [],
                                    legacyWatchlists: [UUID: [VortxNativeWatchlist.Entry]] = [:],
                                    sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil) async throws -> VortxJSON {
        try await mergeNativeAccountDocumentReceipt(remote, hostRemote: hostRemote, capture: capture,
            legacyMaterial: legacyMaterial, hostEdits: hostEdits, websiteEvents: websiteEvents, websiteAddonEvents: websiteAddonEvents,
            legacyWatchlists: legacyWatchlists, sourceAuthority: sourceAuthority,
            authenticatedSourceArchive: authenticatedSourceArchive).presentation
    }
    @MainActor
    func mergeNativeAccountDocumentReceipt(_ remote: VortxJSON?, hostRemote: VortxJSON?, capture: CredentialScopeRegistry.Capture,
                                    legacyMaterial: Data?, hostEdits: [VortxNativeHostPreferences.Edit] = [], websiteEvents: [VortxJSON] = [], websiteAddonEvents: [VortxJSON] = [],
                                    legacyWatchlists: [UUID: [VortxNativeWatchlist.Entry]] = [:],
                                    sourceAuthority: (any VortxMutationAuthority)? = nil, authenticatedSourceArchive: Data? = nil,
                                    hostRemoteRaw: Data? = nil, publicationSource: (any VortxMutationAuthority)? = nil) async throws -> VortxNativeCoreFacade.HostAccountReceipt {
        let started = DispatchTime.now().uptimeNanoseconds
        try publicationSource?.withActive {}
        guard CredentialScopeRegistry.shared.isCurrent(capture), !enginePublicationBlocked,
              let facade = nativeFacadeLock.withLock({ nativeCredentialCapture == capture ? nativeFacadeStorage : nil }) else { throw VortxNativeError.closed }
        let baseline: VortxNativeProfileEditHost.Baselines
        do { baseline = try VortxNativeProfileEditHost.baselines(nativeProfileBaseline) }
        catch {
            DiagnosticsLog.log("sync", "operation=native_account_merge result=failed stage=profile_baseline reason=\(VortxNativeError.diagnosticCode(error))")
            throw error
        }
        #if os(tvOS)
        defer { protectTopShelfAfterMerge(facade) }
        #endif
        let cloudCommit = publicationSource.map { VortxNativeHostFieldCommitLatch(source: sourceAuthority ?? $0) }
        let commitSource: (any VortxMutationAuthority)? = cloudCommit.map { $0 as any VortxMutationAuthority } ?? sourceAuthority
        let prepared = DispatchTime.now().uptimeNanoseconds
        let document = try await withTaskCancellationHandler {
            try await facade.mergeAccountDocumentReceipt(remote, hostRemote: hostRemote, legacyMaterial: legacyMaterial,
                hostEdits: hostEdits, websiteEvents: websiteEvents, websiteAddonEvents: websiteAddonEvents, legacyWatchlists: legacyWatchlists, websiteBaseline: baseline,
                sourceAuthority: commitSource, authenticatedSourceArchive: authenticatedSourceArchive, hostRemoteRaw: hostRemoteRaw)
        } onCancel: { cloudCommit?.cancel() }
        let committed = DispatchTime.now().uptimeNanoseconds
        try publicationSource?.withActive {}
        guard CredentialScopeRegistry.shared.isCurrent(capture), !enginePublicationBlocked,
              nativeFacadeLock.withLock({ nativeFacadeStorage === facade && nativeCredentialCapture == capture }) else { throw VortxNativeError.superseded }
        do { try refreshNativeProfiles() }
        catch {
            DiagnosticsLog.log("sync", "operation=native_account_merge result=failed stage=profile_projection reason=\(VortxNativeError.diagnosticCode(error))")
            throw error
        }
        let projected = DispatchTime.now().uptimeNanoseconds
        DiagnosticsLog.log("sync", "operation=native_account_merge stage=timing baselineMs=\((prepared - started) / 1_000_000) facadeMs=\((committed - prepared) / 1_000_000) projectionMs=\((projected - committed) / 1_000_000)")
        return document
    }
    @MainActor
    private func refreshNativeProfiles(reloadCredentials: Bool = true,
                                       acknowledgingBadge receipt: (previous: NativeBadgeRecord, change: SourceBadgePatch)? = nil) throws {
        guard let facade = nativeFacade else { throw VortxNativeError.closed }
        #if os(tvOS)
        // Read this before the snapshot. A newer commit between the two
        // reads keeps its own fence until its projection runs.
        let shelfProjection = facade.topShelfProjection
        #endif
        guard let snapshot = facade.profileSnapshot() else { throw VortxNativeError.closed }
        if let capture = nativeFacadeLock.withLock({ nativeCredentialCapture }), let binding = facade.watchlistBinding {
            let sourceFence = facade.captureSourceFence()
            try VortXSyncManager.shared.publishNativeWatchedPending(facade.authenticatedSourceArchive,
                scope: binding.scope, capture: capture, isCurrentSource: {
                    sourceFence() && facade.watchlistBinding == binding
                })
        }
        let state = snapshot.state
        let profiles = try VortxNativeProfiles.project(state: state, host: snapshot.host, baseline: nativeProfileBaseline)
        guard case .string(let active) = state["activeProfileId"], let activeID = UUID(uuidString: active) else { throw VortxNativeError.invalidSnapshot }
        let projection: PlaybackMutationTarget = try nativeFacadeLock.withLock {
            guard nativeFacadeStorage === facade, let capture = nativeCredentialCapture,
                  CredentialScopeRegistry.shared.isCurrent(capture) else { throw VortxNativeError.superseded }
            return .native(.init(profileID: activeID, credential: capture, sessionGeneration: nativeInstallGeneration, accountGeneration: snapshot.generation))
        }
        ProfileStore.shared.applyNativeProfiles(profiles, activeID: activeID, projectionTarget: projection)
        NotificationCenter.default.post(name: LibraryAutoAdd.watchlistChangedNote, object: nil)
        let slot = ProfileStore.shared.activeKeychainAccount
        let shouldReloadCredentials = nativePublishedCredentialSlot != slot && reloadCredentials
        if nativePublishedCredentialSlot != slot {
            nativePublishedCredentialSlot = slot
        }
        if let capture = nativeCredentialCapture {
            try VortXSyncManager.shared.publishNativeOwnOverlayPending(snapshot.pending, capture: capture)
            let missing = profiles.filter { profile in
                guard !profile.isOwner, profile.usesOwnAccount, nativeAccountMode(profileID: profile.id) == "own" else { return false }
                guard let key = nativeCredentialSlot(profileID: profile.id), case .value(let token) = Keychain.confirmedString(key) else { return true }
                return token.isEmpty
            }.map(\.id)
            VortXSyncManager.shared.updateNativeOwnAccountAvailability(missing: missing, profiles: profiles, capture: capture)
        }
        let subtitleRetirement = nativeFacadeLock.withLock { () -> CredentialPublicationOutbox.SubtitleRetirement? in
            var retirement: CredentialPublicationOutbox.SubtitleRetirement?
            if nativePublishedAccountGeneration != snapshot.generation {
                retirement = nativePlaybackReadLifetime.retire()
                nativeMetadataAdmissionFence.retireInstallation()
            }
            nativePublishedAccountGeneration = snapshot.generation
            return retirement
        }
        if let subtitleRetirement { nativePlaybackReadLifetime.completeRetirement(subtitleRetirement) }
        // A profile read is admissible only after its native account generation is published.
        NativeBadgeProjection.shared.publish(state: state, target: projection, acknowledging: receipt)
        // Use the slot already resolved for this acknowledged projection. A pending own-account
        // profile has no settled viewer yet and cannot borrow its previous labels.
        RecommendationFeedback.shared.reconcile(retaining: Set(profiles.map(\.id)))
        ContentAdvisoryMemory.reconcile(retaining: Set(profiles.map(\.id)), target: projection)
        let feedbackBinding = try? VortxNativeProfiles.expectedBinding(state: state, profileID: activeID)
        let parental = state["roster"]?["profiles"]?[active]?["parental"]
        let ceiling = parental?["maturityCeiling"]
        let activeRecord = state["roster"]?["profiles"]?[active]
        if parental?["kids"] == .bool(false), ceiling == nil || ceiling == .null,
           activeRecord?["pin"] == nil || activeRecord?["pin"] == .null,
           activeRecord?["locked"] == nil || activeRecord?["locked"] == .bool(false),
           parental?["pin"] == nil || parental?["pin"] == .null,
           parental?["locked"] == nil || parental?["locked"] == .bool(false),
           let feedbackBinding, case .string(let kind)? = feedbackBinding.account["kind"], kind != "pending_own" {
            let parts = [kind, feedbackBinding.account["value"]?.stringValue ?? "", feedbackBinding.transactionID ?? "", slot]
            RecommendationFeedback.shared.install(target: projection,
                binding: parts.map { String($0.utf8.count) + ":" + $0 }.joined())
        } else {
            RecommendationFeedback.shared.retire()
        }
        SceneCareAccess.reconcile(retaining: Set(profiles.map(\.id)), state: state, target: projection)
        SourcePatternStore.shared.refresh()
        if shouldReloadCredentials {
            VortxNativeCredentialSelectionRelay.shared.publish {
                projection.stillOwnsCurrentContext(core: self)
                    && ProfileStore.shared.activeKeychainAccount == slot
            }
        }
        #if os(tvOS)
        facade.didApplyShelfProjection(shelfProjection)
        // The queued waiter may not get another main-queue turn before suspension.
        if projection.stillOwnsCurrentContext(core: self) {
            TopShelfSnapshotWriter.refreshPendingPublication()
        }
        #endif
        // A roster edit can replace the account or installation while leaving
        // the selected Library byte-for-byte identical. Re-read the acknowledged
        // snapshot, never transfer the old rows to a new owner.
        if library != nil, !currentSearchLibrary, let (libraryReceipt, origin) = retainedLibraryRead() {
            receiveNativeLegacyHostSeed(libraryReceipt, origin: origin)
        }
        homeProfilePublished.send(projection)
        refreshLocalMatches()
    }
    @MainActor
    func saveNativeSourceBadges(_ change: SourceBadgePatch, expected: NativeBadgeRecord, target: PlaybackMutationTarget,
                                current: @escaping @Sendable () -> Bool) async throws {
        guard current(), let (facade, _) = nativePlaybackBinding(target), case .native(let binding?) = target,
              let epoch = binding.accountGeneration, binding.profileID.uuidString == expected.id,
              let action = expected.action(change) else {
            throw VortxNativeError.superseded
        }
        let authority = NativeProfilePreferenceAuthority(core: self, facade: facade,
            credential: binding.credential, installation: binding.sessionGeneration)
        try await facade.mutateProfiles([action], hostEdits: [], expectedProfileID: expected.id,
                                       expectedAccountGeneration: epoch, preferenceAdmission: { state, _ in
            current() && authority.isCurrent() && NativeBadgeRecord(state: state, id: expected.id) == expected
        })
        guard nativePlaybackBinding(target)?.0 === facade else { throw VortxNativeError.superseded }
        try refreshNativeProfiles(acknowledgingBadge: (expected, change))
    }
    @MainActor
    func saveNativeProfile(_ profile: UserProfile, creating: Bool, target: PlaybackMutationTarget,
                           preferenceAdmission: (@Sendable (VortxJSON, VortxJSON) -> Bool)? = nil) async throws {
        guard let (facade, _) = nativePlaybackBinding(target), case .native(let binding?) = target,
              let epoch = binding.accountGeneration,
              let owner = facade.registryBinding?.scope.ownerProfileID else { throw VortxNativeError.closed }
        let previous = ProfileStore.shared.profiles.first { $0.id == profile.id }
        guard creating == (previous == nil) else { throw VortxNativeError.invalidSnapshot }
        var rebind: VortxNativeProfiles.AccountRebindRequest?
        if creating || previous?.usesOwnAccount != profile.usesOwnAccount {
            if let pending = nativeAccountEditRequests[profile.id], pending.0 == binding.credential,
               (pending.1.target == .shared) == !profile.usesOwnAccount { rebind = pending.1 }
            else {
                let desired: VortxNativeProfiles.AccountRebindTarget = profile.usesOwnAccount ? .pendingOwn : .shared
                if creating {
                    rebind = try .initial(scope: binding.credential.namespace, ownerProfileID: owner, transactionID: UUID().uuidString.lowercased(), target: desired)
                } else {
                    guard let data = facade.stateData("native_state") else { throw VortxNativeError.closed }
                    let expected = try VortxNativeProfiles.expectedBinding(state: JSONDecoder().decode(VortxJSON.self, from: data), profileID: profile.id)
                    rebind = try .init(scope: binding.credential.namespace, ownerProfileID: owner, transactionID: UUID().uuidString.lowercased(), expected: expected, target: desired)
                }
                nativeAccountEditRequests[profile.id] = (binding.credential, rebind!)
            }
        }
        let mutation = try VortxNativeProfiles.mutation(profile, previous: previous, ownerID: owner, rebind: rebind)
        let fencedPreferenceAdmission: (@Sendable (VortxJSON, VortxJSON) -> Bool)?
        if let preferenceAdmission {
            let authority = NativeProfilePreferenceAuthority(core: self, facade: facade,
                credential: binding.credential, installation: binding.sessionGeneration)
            fencedPreferenceAdmission = { state, host in authority.isCurrent() && preferenceAdmission(state, host) }
        } else { fencedPreferenceAdmission = nil }
        try await facade.mutateProfiles(mutation.0, hostEdits: [mutation.1], expectedProfileID: binding.profileID.uuidString,
                                        expectedAccountGeneration: epoch, preferenceAdmission: fencedPreferenceAdmission)
        guard CredentialScopeRegistry.shared.isCurrent(binding.credential), ProfileStore.shared.activeID == binding.profileID,
              nativeFacadeLock.withLock({ nativeFacadeStorage === facade && nativeInstallGeneration == binding.sessionGeneration }) else { throw VortxNativeError.superseded }
        try refreshNativeProfiles()
        nativeAccountEditRequests.removeValue(forKey: profile.id)
    }
    /// Worker-safe only because every referenced Bridge field is protected by nativeFacadeLock.
    /// Do not make CoreBridge broadly Sendable or read MainActor ProfileStore from this receipt.
    private final class NativeProfilePreferenceAuthority: @unchecked Sendable {
        private weak var core: CoreBridge?
        private let facade: VortxNativeCoreFacade
        private let credential: CredentialScopeRegistry.Capture
        private let installation: UUID
        init(core: CoreBridge, facade: VortxNativeCoreFacade, credential: CredentialScopeRegistry.Capture, installation: UUID) {
            self.core = core; self.facade = facade; self.credential = credential; self.installation = installation
        }
        func isCurrent() -> Bool {
            guard let core, CredentialScopeRegistry.shared.isCurrent(credential) else { return false }
            return core.nativeFacadeLock.withLock {
                core.nativeFacadeStorage === facade && core.nativeCredentialCapture == credential && core.nativeInstallGeneration == installation
            }
        }
    }
    @MainActor func refreshNativeProfileEditBinding(_ profileID: UUID) { nativeAccountEditRequests.removeValue(forKey: profileID) }

    /// The facade publishes a rebind epoch and pending sidecar before the next FIFO intent starts.
    /// A source preparation must not depend on a later MainActor callback to retire its authority.
    func captureNativeSourceFence() -> @Sendable () -> Bool {
        guard let facade = nativeFacade else { return { true } }
        return facade.captureSourceFence()
    }
    @MainActor func captureNativeEpisodeSourceRegistry() -> (data: Data, isCurrent: @MainActor () -> Bool)? {
        guard let target = captureNativeWatchlistTarget(),
              let registry = target.facade.captureEpisodeSourceRegistry(),
              nativeWatchlistTargetIsCurrent(target), registry.isCurrent() else { return nil }
        return (registry.data, { [weak self] in
            guard let self else { return false }
            return self.nativeWatchlistTargetIsCurrent(target) && registry.isCurrent()
        })
    }
    @MainActor func nativeWatchlist() throws -> [VortxNativeWatchlist.Entry] {
        guard let facade = nativeFacade, let snapshot = facade.profileSnapshot(),
              case .string(let id) = snapshot.state["activeProfileId"], let profile = UUID(uuidString: id),
              ProfileStore.shared.activeID == profile else { throw VortxNativeError.closed }
        return try VortxNativeWatchlist.entries(host: snapshot.host, profileID: profile)
    }
    struct NativeWatchlistTarget: Sendable {
        fileprivate let owner: PlaybackMutationOwnershipPolicy.NativeBinding
        fileprivate let binding: VortxNativeCoreFacade.WatchlistBinding
        fileprivate let facade: VortxNativeCoreFacade
    }
    struct NativeWatchlistActionAdmission {
        fileprivate let credential: CredentialScopeRegistry.Capture
        fileprivate let profileID: UUID?
        fileprivate let target: NativeWatchlistTarget?
        fileprivate let sessionGeneration: UUID?
    }
    private func captureNativeWatchlistTarget() -> NativeWatchlistTarget? {
        nativeFacadeLock.withLock {
            guard let selection = ProfileSelectionRead.snapshot(), let profile = selection.activeProfile?.id,
                  selection.activeID == profile, let capture = nativeCredentialCapture,
                  CredentialScopeRegistry.shared.isCurrent(capture), let facade = nativeFacadeStorage,
                  let binding = facade.watchlistBinding, UUID(uuidString: binding.profileID) == profile,
                  nativePublishedAccountGeneration == binding.accountGeneration else { return nil }
            return .init(owner: .init(profileID: profile, credential: capture, sessionGeneration: nativeInstallGeneration,
                accountGeneration: binding.accountGeneration), binding: binding, facade: facade)
        }
    }
    func nativeWatchlistTargetIsCurrent(_ target: NativeWatchlistTarget) -> Bool {
        guard let current = captureNativeWatchlistTarget() else { return false }
        return current.facade === target.facade && current.binding == target.binding &&
            PlaybackMutationOwnershipPolicy.allowsNative(.native(target.owner), binding: current.owner)
    }
    /// Navigation records a displayed identity, not a durable mutation. Ordinary FIFO sync may be
    /// busy while a frame arrives; acknowledged owner/profile epochs still fence that receipt.
    struct NativeNavigationTarget: Sendable {
        fileprivate let owner: NativeWatchlistTarget
    }
    func captureNativeNavigationTarget() -> NativeNavigationTarget? {
        captureNativeWatchlistTarget().map { .init(owner: $0) }
    }
    func nativeNavigationTargetIsCurrent(_ target: NativeNavigationTarget) -> Bool {
        nativeWatchlistTargetIsCurrent(target.owner)
    }
    #if os(tvOS)
    /// A queued merge hides the normal playback binding. Wait only on the displayed
    /// viewer's installed session, then require the caller to recheck full adult access.
    @MainActor func settleSyncSignInViewer(_ target: NativeNavigationTarget) async -> Bool {
        guard !Task.isCancelled, nativeNavigationTargetIsCurrent(target) else { return false }
        await target.owner.facade.settleNativeMutations()
        return !Task.isCancelled && nativeNavigationTargetIsCurrent(target)
    }
    #endif
    private struct NativeMetadataDispatchAdmission {
        let navigation: NativeNavigationTarget
        let receipt: VortxNativeCoreFacade.AcceptedNavigationReceipt
        let installation: UUID
    }
    private func captureNativeMetadataDispatchAdmission() -> NativeMetadataDispatchAdmission? {
        let installation = nativeMetadataAdmissionFence.captureInstallation()
        guard let navigation = captureNativeNavigationTarget(),
              nativeWatchlistTargetIsCurrent(navigation.owner),
              let receipt = navigation.owner.facade.captureAcceptedNavigation(expected: navigation.owner.binding),
              nativeWatchlistTargetIsCurrent(navigation.owner) else { return nil }
        return .init(navigation: navigation, receipt: receipt, installation: installation)
    }
    private func nativeMetadataDispatchAdmissionIsCurrent(_ admission: NativeMetadataDispatchAdmission) -> Bool {
        nativeWatchlistTargetIsCurrent(admission.navigation.owner)
            && admission.navigation.owner.facade.acceptedNavigationIsCurrent(admission.receipt)
    }
    /// Read-only presentation ownership. Do not use this weaker busy-queue fence for a mutation
    /// or pending playback admission: those still require PlaybackMutationTarget.
    struct NativeAcceptedNavigationTarget: Sendable {
        fileprivate let navigation: NativeNavigationTarget
        fileprivate let receipt: VortxNativeCoreFacade.AcceptedNavigationReceipt
    }
    @MainActor func captureNativeAcceptedNavigationTarget() -> NativeAcceptedNavigationTarget? {
        // Capture outside the non-recursive bridge lock, then recheck under that lock before
        // the facade atomically captures its acknowledged owner and resource registry.
        guard let navigation = captureNativeNavigationTarget() else { return nil }
        return nativeFacadeLock.withLock {
            guard acceptedNavigationOwnerIsCurrent(navigation),
                  let receipt = navigation.owner.facade.captureAcceptedNavigation(expected: navigation.owner.binding) else { return nil }
            return .init(navigation: navigation, receipt: receipt)
        }
    }
    @MainActor func nativeAcceptedNavigationTargetIsCurrent(_ target: NativeAcceptedNavigationTarget) -> Bool {
        nativeFacadeLock.withLock {
            acceptedNavigationOwnerIsCurrent(target.navigation)
                && target.navigation.owner.facade.acceptedNavigationIsCurrent(target.receipt)
        }
    }
    @MainActor func lookupInstalledSources(_ target: FocusedSourceLookup.Target,
                                           navigation: NativeAcceptedNavigationTarget) -> VortxProviderLegPolicy.SourceLookup? {
        guard nativeAcceptedNavigationTargetIsCurrent(navigation) else { return nil }
        return navigation.navigation.owner.facade.lookupInstalledSources(request: target.request,
            stream: target.stream, expected: navigation.receipt)
    }
    @MainActor func websiteAddonStatus(for profileID: UUID, target: NativeAcceptedNavigationTarget) async
        -> VortxNativeWebsiteAddonEdits.Status? {
        guard !Task.isCancelled, target.receipt.owner.profileID == profileID.uuidString,
              nativeAcceptedNavigationTargetIsCurrent(target) else { return nil }
        let status = await target.navigation.owner.facade.websiteAddonStatus(for: target.receipt)
        guard !Task.isCancelled, nativeAcceptedNavigationTargetIsCurrent(target) else { return nil }
        return status
    }
    /// Called only under nativeFacadeLock; never recapture or substitute a current facade here.
    @MainActor private func acceptedNavigationOwnerIsCurrent(_ navigation: NativeNavigationTarget) -> Bool {
        let captured = navigation.owner
        return nativeFacadeStorage === captured.facade
            && nativeCredentialCapture == captured.owner.credential
            && CredentialScopeRegistry.shared.isCurrent(captured.owner.credential)
            && nativeInstallGeneration == captured.owner.sessionGeneration
            && ProfileStore.shared.activeID == captured.owner.profileID
            && nativePublishedAccountGeneration == captured.binding.accountGeneration
            && captured.owner.accountGeneration == captured.binding.accountGeneration
    }
    @MainActor func captureNativeWatchlistActionAdmission() -> NativeWatchlistActionAdmission {
        let target = captureNativeWatchlistTarget()
        let generation = nativeFacadeLock.withLock { nativeFacadeStorage == nil ? nil : nativeInstallGeneration }
        return .init(credential: CredentialScopeRegistry.shared.capture(), profileID: ProfileStore.shared.activeID,
                     target: target, sessionGeneration: generation)
    }
    /// Whether an admission captured for a profile action still names this device's credential scope, profile and
    /// native session, and the same watchlist binding when it captured one.
    @MainActor func nativeWatchlistActionAdmissionIsCurrent(_ admission: NativeWatchlistActionAdmission) -> Bool {
        guard CredentialScopeRegistry.shared.isCurrent(admission.credential), ProfileStore.shared.activeID == admission.profileID,
              admission.sessionGeneration == nil
                || nativeFacadeLock.withLock({ nativeInstallGeneration == admission.sessionGeneration }) else { return false }
        if let target = admission.target { return nativeWatchlistTargetIsCurrent(target) }
        return true
    }
    @MainActor func prepareNativeWatchlistActionTarget(_ admission: NativeWatchlistActionAdmission) async -> NativeWatchlistTarget? {
        await NativeProfileActionPreparation.target(isCurrent: {
            CredentialScopeRegistry.shared.isCurrent(admission.credential) && ProfileStore.shared.activeID == admission.profileID &&
                (admission.sessionGeneration == nil || self.nativeFacadeLock.withLock { self.nativeInstallGeneration == admission.sessionGeneration })
        }, capture: {
            if let target = admission.target { return self.nativeWatchlistTargetIsCurrent(target) ? target : nil }
            return self.captureNativeWatchlistTarget()
        }, prepare: {
            guard admission.target == nil else { return }
            if let facade = self.nativeFacade, facade.isAvailable { await facade.settled() }
            else { _ = await VortXSyncManager.shared.restoreNativeCheckpoint(credentialCapture: admission.credential) }
        })
    }
    @MainActor func setNativeWatchlist(_ entry: VortxNativeWatchlist.Entry, present: Bool, target: NativeWatchlistTarget) async throws -> Bool {
        try Task.checkCancellation()
        guard nativeWatchlistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        let membership = try await target.facade.setWatchlist(entry, present: present, expected: target.binding)
        guard nativeWatchlistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        NotificationCenter.default.post(name: LibraryAutoAdd.watchlistChangedNote, object: nil)
        return membership
    }
    @MainActor func setNativeWatchlist(_ entry: VortxNativeWatchlist.Entry, present: Bool, target: PlaybackMutationTarget) async throws -> Bool {
        guard let watchlist = captureNativeWatchlistTarget(),
              PlaybackMutationOwnershipPolicy.allowsNative(target, binding: watchlist.owner) else { throw VortxNativeError.superseded }
        return try await setNativeWatchlist(entry, present: present, target: watchlist)
    }
    /// The active profile's For You interests and smart collections. Throws `closed` until the
    /// signed-in account's native state is readable for the profile this device shows.
    @MainActor func nativeForYou() throws -> (profileID: UUID, interests: ForYouInterests?, collections: [SmartCollection]) {
        guard let facade = nativeFacade, let snapshot = facade.profileSnapshot(),
              case .string(let id) = snapshot.state["activeProfileId"], let profile = UUID(uuidString: id),
              ProfileStore.shared.activeID == profile else { throw VortxNativeError.closed }
        let read = ForYouSync.read(host: snapshot.host, profileID: profile)
        return (profile, read.interests, read.collections)
    }
    /// Durable write of one `forYou.` field under the watchlist's profile/account fence.
    @MainActor func setNativeForYouField(_ field: String, value: VortxJSON, target: NativeWatchlistTarget) async throws {
        try Task.checkCancellation()
        guard nativeWatchlistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        try await target.facade.setForYouField(field, value: value, expected: target.binding)
        guard nativeWatchlistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        NotificationCenter.default.post(name: ForYouStore.changedNote, object: nil)
    }

    /// Never fall back to an unrelated legacy profile token once a native binding exists.
    func nativeCredentialSlot(profileID: UUID) -> String? {
        nativeFacadeLock.withLock {
            guard let capture = nativeCredentialCapture, CredentialScopeRegistry.shared.isCurrent(capture),
                  let state = nativeFacadeStorage?.profileSnapshot()?.state,
                  let expected = try? VortxNativeProfiles.expectedBinding(state: state, profileID: profileID) else { return nil }
            if expected.document["account"]?["kind"] == .string("local_only") || expected.document["account"]?["kind"] == .string("shared") {
                guard let owner = nativeFacadeStorage?.registryBinding?.scope.ownerProfileID, let ownerID = UUID(uuidString: owner) else { return nil }
                return try? VortxNativeAccountCredentials.selectedOwnerSlot(scope: capture.namespace, ownerProfileID: ownerID, read: Self.readNativeCredential)
            }
            return try? VortxNativeAccountCredentials.selectedSlot(scope: capture.namespace, profileID: profileID, binding: expected.document)
        }
    }
    func nativeAccountMode(profileID: UUID) -> String? {
        guard let state = nativeFacade?.profileSnapshot()?.state,
              case .string(let kind) = state["roster"]?["profiles"]?[profileID.uuidString]?["account"]?["kind"] else { return nil }
        return kind
    }
    @MainActor struct NativeAccountLoginTarget {
        let profile: UserProfile
        let binding: PlaybackMutationOwnershipPolicy.NativeBinding
        let expected: VortxNativeProfiles.ExpectedAccountBinding
        let transactionID: String
        let ownerProfileID: UUID
        let expectedOwnerSelection: String?
        let importOwnerAddons: Bool
        let addonRegistryGeneration: UUID
        fileprivate let facade: VortxNativeCoreFacade
    }
    @MainActor func captureNativeAccountLogin(importOwnerAddons: Bool = false) throws -> NativeAccountLoginTarget? {
        guard let profile = ProfileStore.shared.active else { throw VortxNativeError.closed }
        guard let binding = nativeFacadeLock.withLock({ currentNativePlaybackBinding() }), let facade = nativeFacade,
              let data = facade.stateData("native_state"), let registryBinding = facade.registryBinding,
              let ownerID = UUID(uuidString: registryBinding.scope.ownerProfileID) else { throw VortxNativeError.closed }
        return try .init(profile: profile, binding: binding,
            expected: VortxNativeProfiles.expectedBinding(state: JSONDecoder().decode(VortxJSON.self, from: data), profileID: profile.id),
            transactionID: UUID().uuidString.lowercased(), ownerProfileID: ownerID,
            expectedOwnerSelection: profile.isOwner || !profile.usesOwnAccount
                ? Self.readNativeCredential(VortxNativeAccountCredentials.ownerSelectionKey(scope: binding.credential.namespace, ownerProfileID: ownerID)) : nil,
            importOwnerAddons: importOwnerAddons, addonRegistryGeneration: registryBinding.generation, facade: facade)
    }
    @MainActor func authenticateNativeOwnAccount(token: String, target: NativeAccountLoginTarget) async throws {
        if target.profile.isOwner || !target.profile.usesOwnAccount {
            try await authenticateNativeOwnerAccount(token: token, target: target)
            return
        }
        guard let (facade, _) = nativePlaybackBinding(.native(target.binding)), facade === target.facade,
              let owner = ProfileStore.shared.profiles.first(where: \.isOwner), owner.id != target.profile.id,
              let initial = facade.profileSnapshot() else { throw VortxNativeError.superseded }
        let capture = target.binding.credential, accountEpoch = facade.accountGeneration
        let sourceFence = facade.captureSourceFence()
        let generation = VortxNativeOwnAccountProducer.capture(slot: ProfileStore.shared.keychainAccount(for: target.profile))
        let authority = VortxNativeOwnAccountProducer.Authority(generations: [generation], validate: {
            CredentialScopeRegistry.shared.isCurrent(capture) && sourceFence() && facade.isAvailable && facade.accountGeneration == accountEpoch
                && facade.profileSnapshot()?.pending == initial.pending
        })
        let uid = try await LinkAuthService.authenticatedIdentity(authKey: token).uid
        try authority.withActive {}
        let pendingOverlay = try VortxNativeOwnAccountProducer.pendingOverlay(profileID: target.profile.id, verifiedUID: uid, state: initial.state, pending: initial.pending)
        let consumedOverlay = pendingOverlay ?? Data("{}".utf8)
        let source = try await VortxNativeOwnAccountProducer.fetch(profileID: target.profile.id, authKey: token, authority: authority,
            profileOverlay: consumedOverlay, framing: pendingOverlay == nil ? .independentNetworkOnly : .authenticatedOverlay, verify: { _ in uid })
        guard nativePlaybackBinding(.native(target.binding))?.0 === facade else { throw VortxNativeError.superseded }
        let scope = VortxAccountScope(account: capture.namespace, ownerProfileID: owner.id.uuidString)
        let recoveryCheckpoint: @Sendable () async throws -> Void = { @MainActor [weak self] in
            guard let self, self.nativePlaybackBinding(.native(target.binding))?.0 === facade,
                  ProfileStore.shared.activeID == target.profile.id else { throw VortxNativeError.superseded }
        }
        let recovery = VortxNativeWatchedArchive.RecoveryWorker(scope: scope,
            isCurrent: { (try? authority.withActive {}) != nil }, checkpoint: recoveryCheckpoint)
        let savedDraft = try await facade.migrationDraft(isCurrent: { (try? authority.withActive {}) != nil },
            checkpoint: recoveryCheckpoint)
        let pendingBase = try await recovery.retaining(VortxNativeOwnAccountProducer.archive([]),
            prior: facade.authenticatedSourceArchive)
        let initialArchive = try await recovery.retaining(pendingBase, prior: savedDraft)
        let progress = VortxNativeWatchedArchive.DraftPublisher(expected: savedDraft) { archive, expected in
            try await facade.retainMigrationProgress(archive, expected: expected, authority: authority)
        }
        let previousArchive = try await VortxNativeWatchedArchive.retryHistorical(initialArchive, scope: scope,
            isCurrent: { (try? authority.withActive {}) != nil }, fetch: { try await VortxLegacyWatchedMetadataTransport.fetch($0) },
            persist: { try await progress.publish($0) }, checkpoint: recoveryCheckpoint)
        let receiptStream = try await recovery.stream(archive: previousArchive!, persist: { try await progress.publish($0) })
        let watchedLookup = try await recovery.evidenceLookup(previousArchive)
        try authority.withActive {}
        let watched = try await VortxLegacyWatchedMigration.prepare(accountID: capture.namespace, ownerProfileID: owner.id,
            document: consumedOverlay, profileIDs: [owner.id], ownAccountSources: [source],
            archivedEvidenceLookup: watchedLookup,
            receiptSink: { try await receiptStream.append($0, pending: $1) },
            isCurrent: { (try? authority.withActive {}) != nil }, fetch: { try await VortxLegacyWatchedMetadataTransport.fetch($0) })
        let watchedJournal = try await receiptStream.finish()
        try authority.withActive {}
        if !watched.unresolved.isEmpty {
            let pendingArchive = try await recovery.retaining(VortxNativeOwnAccountProducer.archive([]), prior: watchedJournal)
            _ = try await mergeNativeAccountDocument(nil, hostRemote: nil, capture: capture, legacyMaterial: nil,
                sourceAuthority: authority, authenticatedSourceArchive: pendingArchive)
            throw VortxNativeWatchedArchive.Failure.pending
        }
        let material = try VortxLegacyBootstrapMaterial.encode(document: consumedOverlay, roster: [owner, target.profile],
            ownerProfileID: owner.id, rosterModifiedSeconds: nil, ownAccountSources: [source],
            accountID: capture.namespace, watchedEvidence: watched.rows)
        let own = try VortxNativeProfiles.ownTarget(material: JSONDecoder().decode(VortxJSON.self, from: material), profileID: target.profile.id)
        let request = try VortxNativeProfiles.AccountRebindRequest(scope: capture.namespace, ownerProfileID: owner.id.uuidString,
            transactionID: target.transactionID, expected: target.expected, target: .own(own))
        // The immutable candidate is inactive until this exact transaction wins native CAS.
        try Self.stageNativeCredential(token: token, source: source, transactionID: target.transactionID, capture: capture, authority: authority)
        var remaining: [String: VortxJSON]?
        if pendingOverlay != nil, case .object(var pending) = initial.pending {
            pending.removeValue(forKey: target.profile.id.uuidString); remaining = pending
        }
        let archive = try await recovery.retaining(VortxNativeOwnAccountProducer.archive([source], pendingOverlays: remaining),
            prior: watchedJournal)
        try await facade.mutateProfiles([VortxNativeProfiles.rebindAction(profileID: target.profile.id, request: request)], hostEdits: [],
            expectedProfileID: target.profile.id.uuidString, expectedAccountGeneration: accountEpoch, sourceAuthority: authority, authenticatedSourceArchive: archive)
        guard CredentialScopeRegistry.shared.isCurrent(capture), nativeFacade === facade,
              ProfileStore.shared.activeID == target.profile.id else { throw VortxNativeError.superseded }
        VortxNativeOwnAccountProducer.invalidateContext()
        try refreshNativeProfiles(reloadCredentials: false)
        VortXSyncManager.shared.nativeOwnAccountReconnected(target.profile.id, capture: capture)
        refreshAddons(capturedPublicationToken: capturePublicationToken()); loadBoard(); loadLibrary()
    }
    @MainActor private func authenticateNativeOwnerAccount(token: String, target: NativeAccountLoginTarget) async throws {
        guard let (facade, _) = nativePlaybackBinding(.native(target.binding)), facade === target.facade,
              facade.registryBinding?.scope.ownerProfileID == target.ownerProfileID.uuidString else { throw VortxNativeError.superseded }
        let capture = target.binding.credential, epoch = facade.accountGeneration
        let sourceFence = facade.captureSourceFence(), selectedProfileID = target.profile.id.uuidString
        let registryGeneration = target.addonRegistryGeneration
        let generation = VortxNativeOwnAccountProducer.capture(slot: ProfileStore.shared.keychainAccount(for: target.profile))
        let authority = VortxNativeOwnAccountProducer.Authority(generations: [generation], validate: {
            CredentialScopeRegistry.shared.isCurrent(capture) && facade.isAvailable && facade.accountGeneration == epoch
                && sourceFence() && facade.profileSnapshot()?.state["activeProfileId"] == .string(selectedProfileID)
                && facade.registryBinding?.generation == registryGeneration
        })
        let uid = try await LinkAuthService.authenticatedIdentity(authKey: token).uid
        guard nativePlaybackBinding(.native(target.binding))?.0 === facade else { throw VortxNativeError.superseded }
        let imported: [VortxJSON]?
        if target.importOwnerAddons {
            guard let owner = ProfileStore.shared.profiles.first(where: { $0.id == target.ownerProfileID && $0.isOwner }) else { throw VortxNativeError.superseded }
            imported = try await VortxNativeOwnerAddonImport.fetch(authKey: token, verifiedUID: uid, owner: owner, authority: authority)
        } else { imported = nil }
        guard nativePlaybackBinding(.native(target.binding))?.0 === facade else { throw VortxNativeError.superseded }
        let selectedSlot = try VortxNativeAccountCredentials.connectOwner(token: token, scope: capture.namespace,
            ownerProfileID: target.ownerProfileID, verifiedUID: uid, revision: target.transactionID,
            expectedSelection: target.expectedOwnerSelection, authority: authority, read: Self.readNativeCredential,
            write: { key, value in Keychain.set(value, for: key) == .success },
            restoreSelection: { key, value in Keychain.set(value, for: key) == .success },
            selectionAttempted: { VortxNativeOwnAccountProducer.invalidateContext() })
        if let imported {
            do {
                // Secure selection retires the fetch lease. Authorize the native transaction against
                // the exact newly selected credential plus the unchanged captured native/profile state.
                let importGeneration = VortxNativeOwnAccountProducer.capture(slot: selectedSlot)
                let selectorKey = try VortxNativeAccountCredentials.ownerSelectionKey(scope: capture.namespace, ownerProfileID: target.ownerProfileID)
                guard let selection = try Self.readNativeCredential(selectorKey) else { throw VortxNativeOwnerAddonImport.Incomplete() }
                let importAuthority = VortxNativeOwnAccountProducer.Authority(generations: [importGeneration], validate: {
                    CredentialScopeRegistry.shared.isCurrent(capture) && facade.isAvailable && facade.accountGeneration == epoch && sourceFence()
                        && facade.profileSnapshot()?.state["activeProfileId"] == .string(selectedProfileID)
                        && facade.registryBinding?.generation == registryGeneration
                        && (try? Self.readNativeCredential(selectorKey)) == selection
                        && (try? Self.readNativeCredential(selectedSlot)) == token
                })
                let ownAddonACK = try await facade.importOwnerAddons(imported, expectedProfileID: selectedProfileID,
                    expectedAccountGeneration: epoch, sourceAuthority: importAuthority)
                guard nativePlaybackBinding(.native(target.binding))?.0 === facade else { throw VortxNativeError.superseded }
                if VortxNativeSession.ownerHistoryRoutingEnabled {
                    var stage = "capture"
                    do {
                        // A deliberate post-OWN-ACK stage. The old read/fetch lease was
                        // retired by secure selection and the accepted add-on mutation.
                        // Receipt + exact retained login selection/token authorize only
                        // this new capture; foreign/rejected transitions cannot get one.
                        // Retain the credential generation from BEFORE our add-on ACK.
                        // A foreign credential A->B->A cannot be blessed by this stage.
                        let postOwnACK = VortxNativeOwnAccountProducer.Authority(generations: [importGeneration], validate: {
                            CredentialScopeRegistry.shared.isCurrent(capture) && facade.isAvailable
                                && facade.accountGeneration == epoch
                                && facade.profileSnapshot()?.state["activeProfileId"] == .string(selectedProfileID)
                                && (try? Self.readNativeCredential(selectorKey)) == selection
                                && (try? Self.readNativeCredential(selectedSlot)) == token
                        })
                        if !facade.hasOwnerHistorySession {
                            // Even a refresh of identical add-ons advances their revision. The first
                            // history import needs that revision in the backup. Its upload also runs
                            // a native merge, so it must finish BEFORE taking the single FIFO read.
                            stage = "backup"
                            try postOwnACK.withActive {}
                            guard ProfileStore.shared.activeKeychainAccount == selectedSlot else {
                                throw VortxNativeError.superseded
                            }
                            // Record our own secure selection before the merge refreshes profiles.
                            // A credential reload relay here would retire the login that just selected it.
                            try refreshNativeProfiles(reloadCredentials: false)
                            try postOwnACK.withActive {}
                            let backup = await VortXSyncManager.shared.confirmOwnerAddonUpload(credentialCapture: capture)
                            try postOwnACK.withActive {}
                            guard nativePlaybackBinding(.native(target.binding))?.0 === facade else {
                                throw VortxNativeError.superseded
                            }
                            guard backup == .completed else {
                                let reason = backup == .pending ? "pending" : "failed"
                                DiagnosticsLog.log("stremio-import", "history=held stage=backup reason=\(reason)")
                                throw OwnerHistoryLoginPreparation.Incomplete(reason: .backupUnconfirmed)
                            }
                            stage = "capture"
                        }
                        let acknowledged = try await facade.captureOwnerHistoryLoginRead(receipt: ownAddonACK,
                            verifiedUID: uid, sourceAuthority: postOwnACK)
                        stage = "export"
                        let account = try await VortXSyncManager.shared.prepareOwnerHistoryAccountExport(
                            capture: capture, acknowledged: acknowledged)
                        stage = "prepare"
                        let prepared = try await OwnerHistoryLoginPreparation.prepare(acknowledged: acknowledged,
                            account: account, authKey: token)
                        DiagnosticsLog.log("stremio-import", OwnerHistoryLoginPreparation.diagnosticSummary(prepared.outcome))
                        stage = "commit"
                        guard try await facade.importOwnerHistory(prepared) else {
                            DiagnosticsLog.log("stremio-import", "history=held stage=commit reason=pending_metadata")
                            throw OwnerHistoryLoginPreparation.Incomplete(reason: .pendingMetadata)
                        }
                        guard nativePlaybackBinding(.native(target.binding))?.0 === facade else {
                            throw VortxNativeError.superseded
                        }
                        DiagnosticsLog.log("stremio-import", "history=imported")
                    } catch let incomplete as OwnerHistoryLoginPreparation.Incomplete { throw incomplete }
                    catch {
                        DiagnosticsLog.log("stremio-import", "history=unavailable stage=\(stage) reason=\(OwnerHistoryLoginPreparation.diagnosticReason(error))")
                        throw OwnerHistoryLoginPreparation.Incomplete(reason: .importUnavailable)
                    }
                }
            } catch let incomplete as OwnerHistoryLoginPreparation.Incomplete { throw incomplete }
            catch {
                DiagnosticsLog.log("stremio-import", "addons=unavailable reason=\(OwnerHistoryLoginPreparation.diagnosticReason(error))")
                throw VortxNativeOwnerAddonImport.Incomplete()
            }
        }
        try refreshNativeProfiles(reloadCredentials: false)
    }
    private static func readNativeCredential(_ key: String) throws -> String? {
        switch Keychain.confirmedString(key) {
        case .value(let value): return value
        case .missing: return nil
        case .failure: throw VortxNativeError.unavailable
        }
    }
    static func stageNativeCredential(token: String, source: VortxLegacyBootstrapMaterial.OwnAccountSource, transactionID: String?,
                                      capture: CredentialScopeRegistry.Capture, authority: any VortxMutationAuthority) throws {
        try VortxNativeAccountCredentials.stage(token: token, scope: capture.namespace, profileID: source.profileID,
            uid: source.verifiedStreamingUID, transactionID: transactionID, authority: authority,
            read: { key in
                switch Keychain.confirmedString(key) {
                case .value(let value): return value
                case .missing: return nil
                case .failure: throw VortxNativeError.unavailable
                }
            }, write: { key, value in Keychain.set(value, for: key) == .success })
    }
    @MainActor
    func deleteNativeProfile(_ id: UUID, target: PlaybackMutationTarget) async throws {
        guard let (facade, _) = nativePlaybackBinding(target), case .native(let binding?) = target,
              let epoch = binding.accountGeneration,
              facade.registryBinding?.scope.ownerProfileID != id.uuidString else { throw VortxNativeError.closed }
        try await facade.mutateProfiles([.object(["type": .string("delete_profile"), "id": .string(id.uuidString)])], hostEdits: [], expectedProfileID: binding.profileID.uuidString, expectedAccountGeneration: epoch)
        guard CredentialScopeRegistry.shared.isCurrent(binding.credential), nativeFacade === facade else { throw VortxNativeError.superseded }
        let subtitleRetirement = nativeFacadeLock.withLock {
            let retirement = nativePlaybackReadLifetime.retire()
            nativeMetadataAdmissionFence.retireInstallation()
            nativeInstallGeneration = UUID()
            return retirement
        }
        nativePlaybackReadLifetime.completeRetirement(subtitleRetirement)
        try refreshNativeProfiles()
        loadBoard(); loadLibrary()
    }
    @MainActor
    func switchNativeProfile(_ id: UUID, target: PlaybackMutationTarget) async throws {
        guard let (facade, _) = nativePlaybackBinding(target), case .native(let binding?) = target,
              let epoch = binding.accountGeneration else { throw VortxNativeError.closed }
        // Preference changes have their own authenticated intent admission before this boundary.
        // Opening a profile must never mint preference clocks from the outgoing flat projection.
        let action: VortxJSON = .object(["type": .string("switch_profile"), "id": .string(id.uuidString)])
        try await facade.mutateProfiles([action], hostEdits: [], expectedProfileID: binding.profileID.uuidString, expectedAccountGeneration: epoch)
        guard CredentialScopeRegistry.shared.isCurrent(binding.credential),
              nativeFacadeLock.withLock({ nativeFacadeStorage === facade && nativeInstallGeneration == binding.sessionGeneration }) else { throw VortxNativeError.superseded }
        let subtitleRetirement = nativeFacadeLock.withLock {
            let retirement = nativePlaybackReadLifetime.retire()
            nativeMetadataAdmissionFence.retireInstallation()
            nativeInstallGeneration = UUID()
            return retirement
        }
        nativePlaybackReadLifetime.completeRetirement(subtitleRetirement)
        guard let beforeClear = invalidatePublicationEpoch(), originalMetadataClearAuthorityIsCurrent(beforeClear),
              let cleared = clearNativePublishedState(authority: beforeClear),
              let expectedAccount = cleared.owner.binding?.accountGeneration else { throw VortxNativeError.superseded }
        try refreshNativeProfiles()
        guard let clear = advanceOriginalMetadataClearPublishedAccount(cleared, expected: expectedAccount)
            else { throw VortxNativeError.superseded }
        refreshAddons(capturedPublicationToken: capturePublicationToken())
        guard originalMetadataClearAuthorityIsCurrent(clear) else { throw VortxNativeError.superseded }
        rebuildContinueWatching(capturedPublicationToken: capturePublicationToken())
        guard originalMetadataClearAuthorityIsCurrent(clear) else { throw VortxNativeError.superseded }
        loadBoard()
        guard originalMetadataClearAuthorityIsCurrent(clear) else { throw VortxNativeError.superseded }
        loadLibrary()
        // This guards the METADATA boundary and following caller effects. It is
        // not a claim that every unrelated profile/roster write inside the
        // existing refreshNativeProfiles implementation has become guarded.
    }

    @MainActor
    func rebindNativeRegistry(_ registry: [VortxResourceAddon], expected: VortxNativeCoreFacade.RegistryBinding) async throws {
        guard !enginePublicationBlocked, let facade = nativeFacade else { throw VortxNativeError.closed }
        try await facade.rebindRegistry(registry, expected: expected)
        guard !enginePublicationBlocked else { throw VortxNativeError.superseded }
        loadBoard()
    }

    /// Called only after authenticated scope migration and secure-key acquisition succeed. There is
    /// deliberately no empty-account fallback and no user-facing engine selector.
    @MainActor
    func installNativeSession(_ session: VortxNativeSession, registry: [VortxResourceAddon],
                              capture: CredentialScopeRegistry.Capture, hostProfiles: [UserProfile] = [],
                              initialProfileID: UUID? = nil,
                              initialProfileSource: (any VortxMutationAuthority)? = nil,
                              installationSource: (any VortxMutationAuthority)? = nil) async throws {
        try installationSource?.withActive {}
        let subtitleRetirement = CredentialPublicationOutbox.beginSubtitleRetirement(domain: nativeSubtitleDomain)
        defer { CredentialPublicationOutbox.finishSubtitleRetirement(subtitleRetirement) }
        await CredentialPublicationOutbox.waitForSubtitleRetirement(subtitleRetirement)
        try Task.checkCancellation()
        try installationSource?.withActive {}
        _ = ProfileStore.shared
        activateNativePresentationBoundary()
        try installationSource?.withActive {}
        let installGeneration = UUID()
        let installSubtitleRetirement = nativeFacadeLock.withLock {
            let retirement = nativePlaybackReadLifetime.retire()
            nativeMetadataAdmissionFence.retireInstallation()
            nativeInstallGeneration = installGeneration
            nativeCallbackGeneration = installGeneration
            nativeCallbackLifetime.prepare(installGeneration)
            return retirement
        }
        nativePlaybackReadLifetime.completeRetirement(installSubtitleRetirement)
        // Dedicated owner-boundary signal. Playlist stores refresh their captured target or retire it;
        // delivery must not retarget an old request to whichever profile is current later.
        nativePlaylistChangeRevision &+= 1
        NotificationCenter.default.post(name: Self.xperienceContextChangedNote, object: nil)
        guard CredentialScopeRegistry.shared.isCurrent(capture), session.scope.account == capture.namespace else {
            session.revoke(); throw VortxNativeError.invalidSnapshot
        }
        try installationSource?.withActive {}
        let callback = makeNativeSourceCallback(installation: installGeneration, credential: capture)
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: registry,
            progressAccepted: {}, sourceEvent: callback, changed: { _ in })
        var result: (Bool, VortxNativeCoreFacade?, CredentialPublicationOutbox.SubtitleRetirement?) = (false, nil, nil)
        do {
            try installationSource?.withActive {}
            if let requested = initialProfileID {
                guard let saved = facade.watchlistBinding else { throw VortxNativeError.unavailable }
                if saved.profileID != requested.uuidString {
                    guard let initialProfileSource else { throw VortxNativeError.unavailable }
                    try initialProfileSource.withActive {}
                    guard CredentialScopeRegistry.shared.isCurrent(capture),
                          nativeFacadeLock.withLock({ nativeInstallGeneration == installGeneration }) else {
                        throw VortxNativeError.superseded
                    }
                    let action: VortxJSON = .object(["type": .string("switch_profile"), "id": .string(requested.uuidString)])
                    // Only the real FIFO checkpoint/ACK changes selection. Its prepublication
                    // callbacks cannot update the visible Bridge (guards above).
                    try await facade.mutateProfiles([action], hostEdits: [], expectedProfileID: saved.profileID,
                        expectedAccountGeneration: saved.accountGeneration, sourceAuthority: initialProfileSource)
                    try initialProfileSource.withActive {}
                    try installationSource?.withActive {}
                    guard facade.watchlistBinding?.profileID == requested.uuidString,
                          facade.registryBinding?.profileID == requested.uuidString else {
                        throw VortxNativeError.superseded
                    }
                }
            }
            func bindFacade() -> (Bool, VortxNativeCoreFacade?, CredentialPublicationOutbox.SubtitleRetirement?) {
                nativeFacadeLock.withLock {
                    guard CredentialScopeRegistry.shared.isCurrent(capture), nativeInstallGeneration == installGeneration else { return (false, nil, nil) }
                    let retirement = nativePlaybackReadLifetime.retire()
                    nativeMetadataAdmissionFence.retireInstallation()
                    let old = nativeFacadeStorage; nativeFacadeStorage = facade; nativeCredentialCapture = capture
                    nativeCallbackLifetime.bind(installGeneration, credential: capture, sourceID: facade.sourceID)
                    return (true, old, retirement)
                }
            }
            // Cloud validity encloses the actual synchronous bind. Nil preserves local/offline
            // installation, and initialProfileSource still authorizes only a real profile switch.
            if let installationSource {
                try installationSource.withActive { result = bindFacade() }
            } else { result = bindFacade() }
            guard result.0 else { throw VortxNativeError.superseded }
            if let retirement = result.2 {
                result.2 = nil
                nativePlaybackReadLifetime.completeRetirement(retirement)
            }
            let origin = nativeInstalledSourceOrigin(producer: facade,
                installation: installGeneration, credential: capture)
            let displaced = result.1
            result.1 = nil
            displaced?.close()
            try installationSource?.withActive {}
            guard let installOrigin = origin, nativeCallbackOriginIsCurrent(installOrigin) else {
                throw VortxNativeError.superseded
            }
            nativeAccountEditRequests.removeAll()
            nativePublishedCredentialSlot = nil
            let publishedSubtitleRetirement = nativeFacadeLock.withLock { () -> CredentialPublicationOutbox.SubtitleRetirement? in
                var retirement: CredentialPublicationOutbox.SubtitleRetirement?
                if nativePublishedAccountGeneration != nil {
                    retirement = nativePlaybackReadLifetime.retire()
                    nativeMetadataAdmissionFence.retireInstallation()
                }
                nativePublishedAccountGeneration = nil
                return retirement
            }
            if let publishedSubtitleRetirement { nativePlaybackReadLifetime.completeRetirement(publishedSubtitleRetirement) }
            try installationSource?.withActive {}
            guard nativeCallbackOriginIsCurrent(installOrigin) else { throw VortxNativeError.superseded }
            nativeProfileBaseline = hostProfiles
            try refreshNativeProfiles()
            try installationSource?.withActive {}
            // Native ctx is descriptor-only: never synthesize a Stremio login/token receipt.
            guard seedNativeInstalledSource(installOrigin) else { throw VortxNativeError.superseded }
            try installationSource?.withActive {}
            guard nativeCallbackOriginIsCurrent(installOrigin) else { throw VortxNativeError.superseded }
            loadBoard()
            try installationSource?.withActive {}
            guard nativeCallbackOriginIsCurrent(installOrigin) else { throw VortxNativeError.superseded }
            loadLibrary()
            try installationSource?.withActive {}
            guard nativeCallbackOriginIsCurrent(installOrigin) else { throw VortxNativeError.superseded }
            nativePlaylistChangeRevision &+= 1
        } catch {
            if result.0 {
                if let retirement = result.2 { nativePlaybackReadLifetime.completeRetirement(retirement) }
                result.1?.close()
                retireFailedNativeInstallation(facade, installation: installGeneration, capture: capture)
            } else { facade.close() }
            throw error
        }
    }

    /// A failed publication owns only the facade it just bound. Retire that exact installation
    /// before any cancellation callback, and never enter the account-wide session revoke path.
    @MainActor private func retireFailedNativeInstallation(_ facade: VortxNativeCoreFacade,
        installation: UUID, capture: CredentialScopeRegistry.Capture) {
        let retirement = nativeFacadeLock.withLock { () -> CredentialPublicationOutbox.SubtitleRetirement? in
            guard nativeFacadeStorage === facade, nativeInstallGeneration == installation,
                  nativeCredentialCapture == capture else { return nil }
            let retirement = nativePlaybackReadLifetime.retire()
            nativeMetadataAdmissionFence.retireInstallation()
            nativeInstallGeneration = UUID(); nativeCallbackGeneration = UUID()
            nativeCallbackLifetime.retire()
            nativeFacadeStorage = nil; nativeCredentialCapture = nil; nativePublishedAccountGeneration = nil
            return retirement
        }
        guard let retirement else { return }
        nativeAccountEditRequests.removeAll()
        nativePublishedCredentialSlot = nil
        nativeProfileBaseline = []
        let clear = invalidatePublicationEpoch()
        facade.close()
        nativePlaybackReadLifetime.completeRetirement(retirement)
        guard let clear, let completed = clearNativePublishedState(authority: clear),
              originalMetadataClearAuthorityIsCurrent(completed) else { return }
        nativePlaylistChangeRevision &+= 1
        guard originalMetadataClearAuthorityIsCurrent(completed) else { return }
        NotificationCenter.default.post(name: Self.xperienceContextChangedNote, object: nil)
    }
    @MainActor
    func closeNativeSession() async {
        let old = nativeFacadeLock.withLock { nativeFacadeStorage }
        let retirement = revokeNativeSession()
        await CredentialPublicationOutbox.waitForSubtitleRetirement(retirement.subtitle)
        CredentialPublicationOutbox.finishSubtitleRetirement(retirement.subtitle)
        await old?.shutdown()
    }
    @MainActor @discardableResult
    private func revokeNativeSession() -> NativeMetadataBoundaryRetirement {
        let subtitleRetirement = CredentialPublicationOutbox.beginSubtitleRetirement(domain: nativeSubtitleDomain)
        // Capture the desired stored profile on its MainActor owner. Unlike UI
        // clear, the later async bootstrap requires a settled matching mirror.
        let originalProfileID = ProfileStore.shared.activeID
        let originalRequest = metaLoadTargetLock.withLock { nativeMetaRequestGeneration }
        let retiredBridge = nativeFacadeLock.withLock {
            let retirement = nativePlaybackReadLifetime.retire()
            nativeMetadataAdmissionFence.retireInstallation()
            nativeInstallGeneration = UUID(); nativeCallbackGeneration = UUID()
            nativeCallbackLifetime.retire() // checked intake mirror; under B BEFORE source release
            let old = nativeFacadeStorage
            nativeFacadeStorage = nil; nativeCredentialCapture = nil; nativePublishedAccountGeneration = nil
            return (old, retirement)
        }
        nativePlaybackReadLifetime.completeRetirement(retiredBridge.1)
        // Invalidate views holding the retired account/profile target before any async cleanup.
        nativePlaylistChangeRevision &+= 1
        let old = retiredBridge.0
        nativeAccountEditRequests.removeAll(); nativePublishedCredentialSlot = nil
        let cancelEpoch = detachPublicationEpochStorage()
        let cancelLegacy = detachLegacyMetadataPublicationWork()
        let lifecycle = NativeMetadataLifecycleAuthority(owner: captureNativeMetadataClearOwner(),
                                                         profileID: originalProfileID)
        let clear = captureOriginalMetadataClearAuthority(expectedMetadataRequest: originalRequest)
        let retirementIdentity = clear?.identity ?? metadataPresentation.beginClear()
        let cancelEffects = detachNativeMetadataClearEffects(preservingClear: retirementIdentity)
        // Capture finished before ANY cancellation/close/global revoke callback.
        // This mandatory note is not conditional on original UI-clear success.
        defer { NotificationCenter.default.post(name: Self.xperienceContextChangedNote, object: nil) }
        VortxNativeSession.revokeAllForOwnerBoundary()
        cancelEpoch(); cancelLegacy(); cancelEffects()
        old?.close() // ORIGINAL source only; no late storage/sequence/task reset
        let completedClear = clear.flatMap { original -> NativeMetadataClearAuthority? in
            guard originalMetadataClearAuthorityIsCurrent(original) else { return nil }
            return clearNativePublishedState(authority: original)
        }
        return .init(lifecycle: lifecycle, clear: completedClear, subtitle: subtitleRetirement)
    }
    @MainActor private struct NativeMetadataClearOwner {
        let credential: CredentialScopeRegistry.Capture
        let publicationEpoch: UInt64
        let installation: UUID
        let callbacks: UUID
        let facade: VortxNativeCoreFacade?
        let installedCredential: CredentialScopeRegistry.Capture?
        let publishedAccount: UUID?
        let binding: VortxNativeCoreFacade.WatchlistBinding?
    }
    @MainActor private struct NativeMetadataClearAuthority {
        let identity: UUID
        let owner: NativeMetadataClearOwner
        let request: UUID
        let proposals: NativeMetadataPresentationProposal
    }
    /// Source reconstruction is NOT UI-clear permission. A legitimate pending
    /// metadata request between close/install must not veto its own bootstrap.
    @MainActor private struct NativeMetadataLifecycleAuthority {
        let owner: NativeMetadataClearOwner
        let profileID: UUID?
    }
    @MainActor private struct NativeMetadataBoundaryRetirement {
        let lifecycle: NativeMetadataLifecycleAuthority
        let clear: NativeMetadataClearAuthority?
        let subtitle: CredentialPublicationOutbox.SubtitleRetirement
    }
    @MainActor private func captureNativeMetadataClearOwner() -> NativeMetadataClearOwner {
        let credential = CredentialScopeRegistry.shared.capture(), epoch = capturePublicationToken().epoch
        return nativeFacadeLock.withLock {
            .init(credential: credential, publicationEpoch: epoch,
                installation: nativeInstallGeneration, callbacks: nativeCallbackGeneration,
                facade: nativeFacadeStorage, installedCredential: nativeCredentialCapture,
                publishedAccount: nativePublishedAccountGeneration, binding: nativeFacadeStorage?.watchlistBinding)
        }
    }
    @MainActor private func nativeMetadataClearOwnerIsCurrent(_ original: NativeMetadataClearOwner) -> Bool {
        guard CredentialScopeRegistry.shared.isCurrent(original.credential),
              capturePublicationToken().epoch == original.publicationEpoch else { return false }
        return nativeFacadeLock.withLock {
            nativeInstallGeneration == original.installation && nativeCallbackGeneration == original.callbacks
                && nativeFacadeStorage === original.facade && nativeCredentialCapture == original.installedCredential
                && nativePublishedAccountGeneration == original.publishedAccount
                && original.facade?.watchlistBinding == original.binding
        }
    }
    /// A cold read must never retire a session installed while it was awaiting disk.
    /// A trip to another profile and back also invalidates the original request.
    @MainActor func captureColdRestoreOwner() -> (@MainActor () -> Bool)? {
        let owner = captureNativeMetadataClearOwner()
        guard owner.facade == nil, let epoch = LegacyWatchOwnership.captureApplicationEpoch() else { return nil }
        return { [weak self] in
            LegacyWatchOwnership.applicationEpochIsCurrent(epoch) && self?.nativeMetadataClearOwnerIsCurrent(owner) == true
        }
    }
    /// Call before ANY old.close/cancel/first publisher. A caller that already
    /// has this value must carry it, never recapture after a callout/queue hop.
    @MainActor private func captureOriginalMetadataClearAuthority(
        expectedMetadataRequest: UUID? = nil
    ) -> NativeMetadataClearAuthority? {
        let owner = captureNativeMetadataClearOwner()
        let request = metaLoadTargetLock.withLock { nativeMetaRequestGeneration }
        guard expectedMetadataRequest == nil || expectedMetadataRequest == request,
              nativeMetadataClearOwnerIsCurrent(owner),
              metaLoadTargetLock.withLock({ nativeMetaRequestGeneration == request }) else { return nil }
        let identity = metadataPresentation.beginClear()
        return .init(identity: identity, owner: owner, request: request,
                     proposals: captureNativeMetadataPresentationProposal())
    }
    @MainActor private func originalMetadataClearAuthorityIsCurrent(_ original: NativeMetadataClearAuthority) -> Bool {
        metadataPresentation.ownsClear(original.identity)
            && nativeMetadataClearOwnerIsCurrent(original.owner)
            && metaLoadTargetLock.withLock { nativeMetaRequestGeneration == original.request }
    }
    @MainActor private func originalMetadataLifecycleIsCurrent(_ original: NativeMetadataLifecycleAuthority) -> Bool {
        guard nativeMetadataClearOwnerIsCurrent(original.owner),
              let selection = ProfileSelectionRead.snapshot(), selection.activeID == original.profileID else { return false }
        return true // deliberately NO M/request/proposal/clearIdentity comparison
    }
    /// Only the known ACK projection may change publishedAccount in this tail.
    /// expected is read from the ORIGINAL accepted binding BEFORE refresh's first
    /// publisher, never from whichever profile/account exists after it returns.
    @MainActor private func advanceOriginalMetadataClearPublishedAccount(
        _ original: NativeMetadataClearAuthority, expected: UUID
    ) -> NativeMetadataClearAuthority? {
        let held = original.owner
        let owner = NativeMetadataClearOwner(credential: held.credential,
            publicationEpoch: held.publicationEpoch, installation: held.installation,
            callbacks: held.callbacks, facade: held.facade, installedCredential: held.installedCredential,
            publishedAccount: expected, binding: held.binding)
        let advanced = NativeMetadataClearAuthority(identity: original.identity, owner: owner,
            request: original.request, proposals: original.proposals)
        return originalMetadataClearAuthorityIsCurrent(advanced) ? advanced : nil
    }
    /// Deterministic plain transition, NOT recapture: only the matching original
    /// request is cleared, then the SAME authority carries its known successor UUID.
    @MainActor private func retireOriginalMetadataRequest(_ original: NativeMetadataClearAuthority)
        -> NativeMetadataClearAuthority? {
        guard originalMetadataClearAuthorityIsCurrent(original) else { return nil }
        let next = UUID()
        let retired = metaLoadTargetLock.withLock {
            guard nativeMetaRequestGeneration == original.request else { return false }
            requestedMetaLoadTarget = nil; nativeMetaRequestAction = nil
            nativeMetaRequestGeneration = next
            nativeMetadataAdmissionFence.replaceRequest(next)
            return true
        }
        guard retired else { return nil }
        return .init(identity: original.identity, owner: original.owner, request: next,
                     proposals: original.proposals) // original scope intentionally retained
    }
    @MainActor private func detachLegacyMetadataPublicationWork() -> @MainActor () -> Void {
        let oldBoard = boardRebuildWork, oldMetadata = metaDetailsWork
        boardRebuildWork = nil; metaDetailsWork = nil
        return { oldBoard?.cancel(); oldMetadata?.cancel() } // ORIGINAL handles only
    }
    @MainActor @discardableResult
    private func commitOriginalMetadataClear(_ clear: NativeMetadataClearAuthority,
                                              bumpStreams: Bool) -> Bool {
        let owns: @MainActor @Sendable () -> Bool = { self.originalMetadataClearAuthorityIsCurrent(clear) }
        guard commitOwnedMetadataClear(bumpStreams: bumpStreams, preservingClear: clear.identity,
            expectedProposal: clear.proposals.metadata, isCurrent: owns,
            finalAdmission: .localOriginal) else { return false }
        return owns()
    }
    @MainActor @discardableResult
    private func clearNativePublishedState(authority original: NativeMetadataClearAuthority,
        beforeNotifications: @MainActor () -> Void = {}) -> NativeMetadataClearAuthority? {
        guard let clear = retireOriginalMetadataRequest(original) else { return nil }
        let owns = { self.originalMetadataClearAuthorityIsCurrent(clear) }
        let cancelLegacy = detachLegacyMetadataPublicationWork()
        // REQUIRED MAIN JOIN: pure retirement/detachment of ORIGINAL typed/decode/
        // direct tasks,CW/refind/load arms,NZB/watched state; no callback here.
        let cancelEffects = detachNativeMetadataClearEffects(preservingClear: clear.identity)
        // Existing nonmetadata plain resets finish BEFORE the first callout.
        discoverPublishedFingerprint = nil; resetDiscoverPagination()
        libraryLoadInFlight = nil
        searchLoaded = false; searchUnloadIssued = false
        rawAddonsByUrl = [:]; manifestPreviewCache = [:]
        AddonPairingClient.retireViewer()
        boardCatalogTotal = 0; boardPageInFlight = false; boardRowPageInFlight = [:]; boardRowExhausted = []
        homeCatalogueIndex = nil; homeCatalogueOwner = nil; homeCatalogueWindowActive = false
        deferredBoardRowPages = [:]; deferredBoardRangeDepth = nil
        beforeNotifications() // synchronous,nonescaping; only original detached handles
        cancelLegacy(); cancelEffects()
        guard owns() else { return nil }
        // Legacy nonmetadata slots intentionally retain their existing semantics.
        // Check after EACH setter/callout, not just after the pending-M clear.
        continueWatching = []; guard owns() else { return nil }
        stationViewer = nil
        searchBoardReader = nil
        searchLibrary = nil
        stationInventory = []
        boardRows = []; guard owns() else { return nil }
        library = nil; guard owns() else { return nil }
        discover = nil; guard owns() else { return nil }
        searchPageOptions = []
        stationSearch = nil
        retireTitleSearch()
        searchResults = []; guard owns() else { return nil }
        searchSuggestions = []; guard owns() else { return nil }
        searchIsLoading = false; guard owns() else { return nil }
        managedAddons = []; guard owns() else { return nil }
        addons = []; guard owns() else { return nil }
        AddonMetaGate.publish(false); guard owns() else { return nil }
        // Metadata comes after legacy notifications. A nested new metadata turn
        // retires clearIdentity and/or original proposals, so no old nil can land.
        guard commitOriginalMetadataClear(clear, bumpStreams: true) else { return nil }
        changedFields = ["native_state", "ctx", "library", "continue_watching_preview", "board", "search", "discover", "meta_details"]
        revision &+= 1
        return owns() ? clear : nil // carry the KNOWN post-retirement request; no recapture
    }

    /// Bumped on every `RuntimeEvent::NewState`; SwiftUI observes this to refresh. `changedFields`
    /// holds the field names that changed since the last bump (e.g. ["board", "ctx"]).
    @MainActor @Published private(set) var revision = 0
    /// Change-driven pulse for profile playlist carriers only; never a player/frame revision.
    @MainActor @Published private(set) var nativePlaylistChangeRevision: UInt64 = 0
    @MainActor private(set) var changedFields: Set<String> = []

    /// Decoded screen state, refreshed on the main queue as the engine emits field changes.
    @Published private(set) var continueWatching: [CoreCWItem] = []
    @Published private(set) var boardRows: [CoreBoardRow] = []
    // Retain the authorised native inventory separately from provider-free Home rows.
    // Only the Live projection and its Main PIN editor read channel membership.
    private var stationInventory: [CoreBoardRow] = []
    @MainActor private var stationViewer: LiveStationAccess?
    #if os(tvOS)
    @MainActor private var shelfCatalogBoard: NativeShelfCatalogBoard?
    #endif
    @MainActor private lazy var metadataPresentation =
        MetadataPresentation(objectWillChange: self.objectWillChange)
    @MainActor var metaDetails: CoreMetaDetails? { metadataPresentation.metaDetails }
    @MainActor var hasReadyStreamRows: Bool {
        guard let details = metaDetails else { return false }
        return details.streams.contains { $0.content?.ready?.isEmpty == false }
            || details.metaStreams?.contains { $0.content?.ready?.isEmpty == false } == true
    }
    /// A scheduling hint for committed ordinary groups. Indexers and other contributors
    /// still participate in the full settlement check when the model rebuilds.
    @MainActor var ordinaryStreamsComplete: Bool {
        guard let groups = metaDetails?.streams, !groups.isEmpty else { return false }
        return groups.allSatisfy { $0.content?.isLoading == false }
    }
    private let metaLoadTargetLock = NSLock()
    private var requestedMetaLoadTarget: MetaLoadTarget?
    private var nativeMetaRequestAction: Data?
    private var nativeMetaRequestGeneration = UUID()
    private var nativeMetaRequestScope: NativeResourceIntentScope?
    /// Synchronous request identity; do not mistake the coalesced previous payload for current ownership.
    var currentMetaLoadTarget: MetaLoadTarget? {
        metaLoadTargetLock.withLock { requestedMetaLoadTarget }
    }
    /// Request-owned terminal refresh receipt. Unlike a global meta event count, this can only be populated
    /// by the exact two-phase Apple CW refresh that invalidated the resident meta and then settled its own
    /// Load generation. This is a request-completion receipt, not a full-series completeness proof.
    /// Main-queue writes only.
    @MainActor private(set) var appleCWMetaRefreshReceipt: AppleCWMetaRefreshReceipt?
    /// The exact settled payload paired with `appleCWMetaRefreshReceipt`. Players consume this snapshot,
    /// not a later global `metaDetails` re-emit that might belong to another source/progress event.
    @MainActor private(set) var appleCWMetaRefreshDetails: CoreMetaDetails?
    /// Monotonic epoch of the READY-STREAM SET for the loaded meta. Bumps ONLY when the coalesced
    /// `meta_details` republish actually changed the loaded meta id or the per-group ready-stream
    /// signature (or on an explicit load/unload that cleared it), never on a library/progress-only
    /// republish and never on the raw `revision` storm. `SourceListModel` keys its O(1) rebuild
    /// signature on this instead of hashing every stream, so a source-search burst costs the source
    /// list nothing until streams really changed. Main-queue writes only.
    @MainActor var streamsEpoch: Int { metadataPresentation.streamsEpoch }
    @Published private(set) var discover: CoreDiscover?
    @Published private(set) var library: CoreLibrary?
    @MainActor private var libraryLoadInFlight: (owner: LibraryLoadIdentity, started: ContinuousClock.Instant)?
    /// The last account-owned history payload that was actually accepted for the currently settled
    /// engine binding. `changedFields` is only the newest engine event and can be overwritten by a
    /// board/meta receipt before Home first appears; this durable, owner-tagged receipt is the
    /// recommendation admission proof. Main-queue writes only.
    @MainActor
    private(set) var lastAcceptedHistoryReceipt: BecauseYouWatchedHistoryPolicy.Snapshot?
    @MainActor
    private var acceptedHistoryReceiptRevision = 0
    private struct LocalHistoryHydrationContext: Equatable {
        let profileID: UUID
        let keychainAccount: String
        let authGeneration: UInt64
        let credentialCapture: CredentialScopeRegistry.Capture
        let publicationToken: PublicationToken
    }
    private struct LocalHistoryHydrationReceipt: Equatable {
        let context: LocalHistoryHydrationContext
        let publicationToken: PublicationToken
    }
    /// A signed-out engine can still expose the owner's local library. Keep that authority separate from
    /// the remote Stremio binding: nil engine UID is valid only after this exact credential/profile capture
    /// and, for imported-away profiles, the confirmed local recovery path.
    private struct LocalHistoryAuthority: Equatable {
        let profileID: UUID
        let keychainAccount: String
        let authGeneration: UInt64
        let credentialCapture: CredentialScopeRegistry.Capture
        let publicationToken: PublicationToken
        let owner: BecauseYouWatchedHistoryPolicy.Owner
    }
    /// Immutable recommendation inputs accepted from the exact current owner.  Account-local history
    /// is admitted only from the decrypted VortX document snapshot; resident engine arrays are not used
    /// to construct this value after an owner transition.
    struct LocalRecommendationHistory {
        let library: [CoreCWItem]
        let continueWatching: [CoreCWItem]
        let receipt: BecauseYouWatchedHistoryPolicy.Snapshot
    }
    private struct LocalRecommendationHistoryState {
        let snapshot: LocalRecommendationHistory
        let context: LocalHistoryHydrationContext?
        let credentialCapture: CredentialScopeRegistry.Capture
        let publicationToken: PublicationToken
    }
    @MainActor
    private var localHistoryAuthority: LocalHistoryAuthority?
    /// Imported-away recovery is intentionally fail-closed until signed-out engine state has been confirmed,
    /// the local library has been loaded, and account-owned add-ons/library hydration has completed.
    @MainActor
    private var localHistoryRecoveryInFlight = false
    @MainActor
    private var localHistoryHydrationContext: LocalHistoryHydrationContext?
    @MainActor
    private var localHistoryHydrationReceipt: LocalHistoryHydrationReceipt?
    @MainActor
    private var localRecommendationHistoryState: LocalRecommendationHistoryState?
    /// A signed-out device is a valid explicit local owner on first launch, but must not inherit the
    /// previous VortX account's resident arrays after account -> guest.  Persist this non-secret boundary
    /// so a relaunch cannot turn the old account's on-disk state into guest recommendations.
    private static let localHistoryDeviceReceiptPendingKey = "stremiox.localHistory.deviceReceiptPending.v1"
    private var localHistoryDeviceReceiptPending: Bool {
        BecauseYouWatchedGuestProvenancePolicy.exclusionReceipt(
            from: UserDefaults.standard.object(forKey: Self.localHistoryDeviceReceiptPendingKey)
        ) != false
    }

    /// The sync boundary calls this before notifying observers, including before `shared` is created.
    /// Never clear an account exclusion just because the registry starts signed out after a failed restore.
    static func excludeAccountHistoryFromGuestRecommendations() {
        UserDefaults.standard.set(true, forKey: localHistoryDeviceReceiptPendingKey)
    }
    private var lastObservedCredentialScope: CredentialScope?
    private struct ImportedAwayColdLocalRecoveryContext: Equatable {
        let hydration: LocalHistoryHydrationContext
        let credentialFingerprint: String
    }
    @MainActor
    private var localHistoryAuthorityGeneration: UInt64 = 0
    @Published private(set) var searchResults: [CoreMeta] = []
    @Published private(set) var searchIsLoading = false
    @Published private(set) var searchSuggestions: [CoreSearchSuggestion] = []
    @Published private(set) var addons: [CoreDescriptor] = []
    /// Add-ons controls need installed membership, including disabled rows. Resource/catalog
    /// consumers retain the filtered `addons` list. Both come from one original native receipt.
    // Plain storage: the existing final `addons`/revision notification drives the controls.
    // Another @Published willSet here could reenter a clear, then store a retired roster.
    private var managedAddons: [CoreDescriptor] = []
    var addonsForManagement: [CoreDescriptor] { usesNativeProfileState ? managedAddons : addons }

    /// Raw addon descriptors keyed by transportUrl, kept so we can round-trip a full Descriptor back
    /// to the engine for UninstallAddon (which takes the whole descriptor, not just a URL).
    private var rawAddonsByUrl: [String: [String: Any]] = [:]

    /// Short-lived cache of a manifest preview so QR preview -> confirmed install uses the same guarded
    /// response instead of fetching a mutable/remote URL twice. The cache is consume-once and bounded.
    private var manifestPreviewCache: [String: (presentationID: UUID, manifest: [String: Any], canonicalURL: String, fetchedAt: Date)] = [:]
    private static let manifestCacheTTL: TimeInterval = 60
    private static let manifestCacheCap = 64
    private static let accountTransitionMessage = String(localized: "Your account is switching or signing out. Try again in a moment.")
    private static let profileUnavailableMessage = String(localized: "Your profile data is unavailable right now. Try opening your profile again. If this continues, export diagnostic logs from the profile picker.")
    private var started = false
    /// Coalesces the Home-board rebuild. The engine emits a BURST of `board` events during launch and while a
    /// catalog page lands (one per catalog settling), and each event used to trigger a full `buildBoardRows()`
    /// JSON decode + a `boardRows` republish + a hero reseed, which was a real main-thread stall on open. This
    /// timer collapses a burst into a single trailing rebuild ~80 ms after the last event, so the board still
    /// updates but only once per burst. Touched only on the main actor.
    @MainActor private var boardRebuildWork: DispatchWorkItem?
    private static let boardRebuildDebounce: TimeInterval = 0.08
    /// One current-context repair timer.  Auth/profile boundaries cancel it; settlement or an
    /// explicitly signed-out context arms a fresh one with that context's publication token.
    @MainActor
    private var sessionRepairWork: Task<Void, Never>?
    @MainActor
    private var sessionRepairGeneration = 0
    /// Raw catalog count from the engine board. Hidden, disabled, empty, and failed rows are filtered
    /// out of `boardRows`, so their visible count cannot decide whether vertical pagination is finished.
    private var boardCatalogTotal = 0
    /// Coalesces the `meta_details` re-decode+publish. Source search for a high-source title emits a BURST
    /// of `meta_details` events as stream batches land (GoT: ~11 re-emits of the same 1757-row payload as it
    /// grows), and each used to run a full off-main decode + a main-thread republish, invalidating every
    /// view subscribed to CoreBridge (including the presented player). This timer collapses a burst into one
    /// trailing decode ~90 ms after the last emit, and the decode then DIFFS against the stored value so an
    /// identical re-emit republishes nothing. An episode switch still lands within one debounce window (well
    /// inside the in-player 20s / 250ms poll), so next-episode / binge is unaffected. Touched only on main.
    @MainActor private var metaDetailsWork: DispatchWorkItem?
    private static let metaDetailsDebounce: TimeInterval = 0.09
    private struct AppleCWMetaRefreshRequest {
        enum Phase {
            case awaitingInvalidation
            case awaitingLoadSettlement
        }

        let generation: Int
        let type: String
        let libraryID: String
        let streamType: String?
        let streamID: String
        let navigationOnly: Bool
        var phase: Phase
    }
    @MainActor private var appleCWMetaRefreshGeneration = 0
    @MainActor private var appleCWMetaRefreshRequest: AppleCWMetaRefreshRequest?
    private struct PendingEpisodeWatched {
        let identity = UUID()
        let meta: PlaybackMeta
        let target: PlaybackMutationTarget
        let expiresAt: Date
    }
    /// A direct-resume metadata refresh temporarily unloads the model that accepts episode watched marks.
    /// Retain the exact mutation until that model is ready, without ever marking the entire series.
    @MainActor private var pendingEpisodeWatched: [String: PendingEpisodeWatched] = [:]
    /// `rebuildContinueWatching` decodes on whichever engine worker delivered the event, then publishes on main.
    /// Fence those asynchronous publications so a slower, older snapshot cannot overwrite a newer rebuild.
    private let continueWatchingRebuildLock = NSLock()
    private var continueWatchingRebuildGeneration = 0

    /// Re-find sources ("Re-find sources" control). A plain re-Load of the same meta is an engine
    /// eq_update no-op with ZERO add-on HTTP, so the only way to make expired sources get replaced is
    /// Unload -> (await the nil meta_details receipt) -> Load. This is the MINIMAL twin of the Apple CW
    /// authoritative refresh: it carries NO completion receipt and NO Continue-Watching bookkeeping, and
    /// its `streamID` is OPTIONAL so a MOVIE (no episode stream path) re-finds too. One-shot: once the
    /// nil receipt re-dispatches the exact Load, the request clears and the ordinary republish takes over.
    private struct RefindRequest {
        let generation: Int
        let type: String
        let id: String
        let streamType: String?
        let streamID: String?
        let liveProvider: String?
        var awaitingInvalidation: Bool
    }
    @MainActor private var refindGeneration = 0
    @MainActor private var refindRequest: RefindRequest?
    // Direct Newznab results are deliberately separate from engine state: they contain short-lived NZB
    // enclosure links and must never be serialized into an add-on, diagnostic, or sync payload.
    private struct NZBIndexerResultKey: Hashable, Sendable {
        let owner: String; let profileID: UUID; let revision: Int; let titleID: String; let streamID: String?
        var refusalScope: Data {
            UsenetIndexerRefusals.scope(owner: owner, profile: profileID, revision: revision, title: titleID)
        }
    }
    @MainActor private var nzbIndexerResults: [NZBIndexerResultKey: [CoreStreamSourceGroup]] = [:]
    @MainActor private var nzbIndexerTasks: [NZBIndexerResultKey: Task<Void, Never>] = [:]
    @MainActor private var nzbIndexerTerminal: Set<NZBIndexerResultKey> = []
    /// Render getters consult this in-memory snapshot only; no Keychain access occurs while SwiftUI builds.
    @MainActor private var activeNZBIndexerKey: NZBIndexerResultKey?
    @MainActor private var activeNZBIndexerCount = 0
    @MainActor private var nzbIndexerGeneration = 0
    @MainActor private var nzbRecoveryBatch: NZBRecoveryBatch?
    @MainActor private(set) lazy var sourceRetries = SourceRetryQueue()
    /// True while we're seeding the engine from the old app's authKey and waiting for the user fetch.
    @MainActor
    private var awaitingAuthMigration = false
    /// Set while a profile account switch is in flight: the uid we're leaving (nil = was signed out).
    @MainActor
    private var switchInFlight = false
    @MainActor
    private var switchFromUID: String?
    /// One-shot authority for an explicit user-requested Stremio import. Background settlement must not
    /// overwrite a mirror-off VortX projection with PullAddonsFromAPI.
    @MainActor
    private var explicitAddonImportPending = false
    /// Authentication is asynchronous. This token-to-engine binding is cleared before every
    /// profile auth and created only after an authenticated token identity agrees with engine ctx,
    /// so profile selection cannot mislabel the old engine context as the selected account.
    private struct PendingAccountBinding {
        let profileID: UUID
        let keychainAccount: String
        let credentialFingerprint: String
        let generation: UInt64
        var verifiedUID: String?
    }
    @MainActor
    private var pendingAccountBinding: PendingAccountBinding?
    @MainActor
    private var settledAccountBinding: PlaybackMutationOwnershipPolicy.SettledAccountBinding?
    @MainActor
    private var authBindingGeneration: UInt64 = 0
    @MainActor
    private var accountBindingVerificationTask: Task<Void, Never>?
    @MainActor
    private var rejectedAccountBindingGeneration: UInt64?
    /// Same-slot sign-in replaces the Keychain credential while `isSignedIn` stays true. The account
    /// boundary notification is non-secret and this monotonic latch makes the rebind exactly-once even
    /// when a UI observer also refreshes Home in the same turn.
    private var credentialBoundaryObserver: NSObjectProtocol?
    @MainActor private var credentialScopeObserver: NSObjectProtocol?
    private var lastCredentialBoundaryGeneration: UInt64 = 0
    /// Rust delivers NewState on its own worker.  Auth/profile state belongs to main, so workers must
    /// never read it directly.  They capture this lock-backed, immutable epoch and main validates it
    /// immediately before a decoded snapshot is published or used for a deferred engine mutation.
    private struct PublicationToken: Equatable, Sendable { let epoch: UInt64 }
    private let publicationEpochState = OSAllocatedUnfairLock(initialState: UInt64(0))
    /// Explicit logout carries a unique identity into both its bounded poll and its later ctx receipt.
    /// A rapid reconnect or a newer logout retires the old request, closing the Bool ABA race.
    private struct SignedOutRepairRequest: Equatable, Sendable {
        let generation: UInt64
        let publicationToken: PublicationToken
        /// Imported-away recovery has its own fenced path, but still needs the logout
        /// publication gate until the engine positively acknowledges signed-out state.
        let rearmSessionRepair: Bool
    }
    @MainActor
    private var signedOutRepairGeneration: UInt64 = 0
    // One checked value store serves owner mutations and the synchronous native progress guard.
    // It has no observers, callbacks or duplicate mirror whose writeback could lag a reentrant owner.
    private let signedOutRepairRequestState = OSAllocatedUnfairLock<SignedOutRepairRequest?>(initialState: nil)
    @MainActor
    private var signedOutRepairRequest: SignedOutRepairRequest? {
        get { signedOutRepairRequestState.withLock { $0 } }
        set { signedOutRepairRequestState.withLock { $0 = newValue } }
    }
    /// Set only by the token-matched signed-out ctx path.  Imported-away recovery uses this
    /// receipt rather than treating an unrelated request retirement as a completed logout.
    @MainActor
    private var confirmedSignedOutRepairRequest: SignedOutRepairRequest?
    /// Imported-away logout runs through awaits, so it retains the exact profile/token identity
    /// that authorized it rather than re-reading the active profile after suspension.
    private struct ImportedAwayBootstrapContext {
        let profileID: UUID
        let keychainAccount: String
        let credentialFingerprint: String
        let authGeneration: UInt64
        let publicationToken: PublicationToken
        let importedAway: Bool
    }
    private struct ImportedAwayLocalRecoveryContext {
        let profileID: UUID
        let keychainAccount: String
        let authGeneration: UInt64
        let credentialCapture: CredentialScopeRegistry.Capture
        let publicationToken: PublicationToken
        let signedOutRequest: SignedOutRepairRequest
    }

    // MARK: Player-active gating (playback lag fix)
    //
    // A high-source title (e.g. GoT S2E1: 1757 streams across 17 groups) makes source search re-emit
    // `meta_details` a dozen-plus times as batches land, and a single ~20s progress save re-emits both
    // `library` and `meta_details`. The library branch decoded the whole 1757-stream payload on the
    // worker thread only to update the In-Library button. During playback the detail page is covered
    // (Mac leaves it mounted at opacity 0), so that decode is pure waste and starved the main thread,
    // which is what stalled the mpv Metal surface. `playerActive` (a depth counter so a trailer-over-
    // detail then a real player, or a teardown straddle, can't clear it early) lets the library branch
    // skip that In-Library re-decode while a player is up. It does NOT gate the primary meta_details
    // republish: in-player episode switching / binge auto-advance load a NEW meta and poll
    // streamGroups(forStreamId:), which reads the stored metaDetails, so that republish must keep
    // landing. Toggled from PlayerScreen (iOS/Mac) and TVPlayerView (tvOS) on appear/disappear.
    @Published private(set) var playerActive = false
    private var playerActiveDepth = 0
    private var playerProgressFlushPending = false
    /// The Rust event callback must not read the SwiftUI-published `playerActive` directly. Keep a
    /// lock-backed copy that is updated in the same main-queue transition and can be safely captured
    /// once for a complete worker-thread library receipt.
    private let playerActiveSnapshotState = OSAllocatedUnfairLock(initialState: false)


    // The facade queues the acceptance before releasing the pending write. The main
    // actor delivers each batch synchronously, so check the facade before the mailbox.
    @MainActor var nativeWriteAwaitingSync: Bool {
        nativeFacade?.pendingLocalWrite == true || nativeSourceMailbox?.hasPendingWrite == true
    }

    /// The native session writes playback position ticks at most every 30 s. Write a held-back position now:
    /// on pause, when the player closes, and when the app goes to the background or quits. `waitUpTo` blocks
    /// for at most that long, for quitting, where nothing runs after the notification returns.
    @MainActor
    func flushNativeProgress(waitUpTo timeout: TimeInterval? = nil) {
        guard let facade = nativeFacade else { return }
        guard let timeout else { facade.flushPendingProgress(); return }
        let done = DispatchSemaphore(value: 0)
        facade.flushPendingProgress { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Increment/decrement the player-active depth on the MAIN actor and publish `playerActive`.
    /// Balanced calls from each player host's onAppear (+1) and onDisappear (-1); the depth counter
    /// keeps it true across a nested trailer→player mount and a teardown straddle.

    /// The Keychain slot holding the ACTIVE profile's session key (shared profiles use the primary
    /// slot, own-account profiles their own). Resolved per read so a profile switch re-points it.
    @MainActor
    private var activeTokenAccount: String { ProfileStore.shared.activeKeychainAccount }

    /// Wave 4: this device has imported its Stremio-owned library into the VortX account AND is not opted into
    /// two-way Stremio sync, so the engine must run purely LOCAL: never seed / re-auth the Stremio token, never
    /// pull from api.strem.io. BOTH bootstrapAuth and scheduleSessionRepair gate on this so neither re-establishes
    /// a Stremio session behind the migration (the logout / re-login ping-pong that would defeat the import).
    /// Computed from the Keychain token + the per-account import flag + the opt-in. After the post-import Logout
    /// the (now server-dead) token is cleared, so there is no token and this reads false: the device is then
    /// simply signed out of Stremio and takes the signed-out recovery path.
    @MainActor
    private var importedAwayFromStremio: Bool {
        guard let token = Keychain.string(activeTokenAccount), !token.isEmpty else { return false }
        return ProfileSync.libraryImportedFromStremio(authKey: token) && !ProfileSync.alsoSyncToStremio
    }

    private init() {} // main activates its actor receiver before start/install exposure

    /// Hydrate the engine from persisted storage and start the event loop. Idempotent.
    @MainActor
    func start() {
        // App environment injection happens after start(). Finish the same synchronous profile/defaults
        // projection before a native bootstrap task can attempt to capture a worker selection.
        _ = ProfileStore.shared
        activateNativePresentationBoundary()
        guard !started else { return }
        started = true
        // The usenet anime retry reads the resident title's episode numbers through this provider.
        Task { @MainActor in
            UsenetNodeClient.Selection.residentEpisodeNumbers = {
                (CoreBridge.shared.metaDetails?.meta?.videos ?? []).map { ($0.season, $0.episode) }
            }
        }
        #if os(macOS)
        // Quitting does not background the Mac app first: write held-back playback progress on the way out.
        let receiver = nativeCallbackReceiver
        quitProgressObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { receiver.flushOnQuit() } }
        #endif
        // A compiled native lane cannot initialize Stremio, even when migration is not yet bound.
        Task {
            await RemoteConfig.shared.bootstrap()
            await VortXSyncManager.shared.hydrateEngineFromOwnedAddons()
        }
        return
    }

    /// Pull state the engine populated at construction (e.g. `continue_watching_preview` from the
    /// hydrated library), it emits no `NewState`, so capture it once after init; events keep it fresh.

    /// Refresh the installed-addons list (and the raw descriptors for uninstall) from ctx.profile.
    ///
    /// TOMBSTONE ENFORCEMENT (the load-bearing removal-sticks guard): `refreshAddons` is the SINGLE
    /// point where the engine's ctx add-on set is published, and it fires on EVERY ctx change, including
    /// after the live Stremio import path (`PullAddonsFromAPI` / `switchAccount` / `refreshFromAPI`),
    /// which re-installs the whole Stremio add-on collection into the engine ctx, a tombstoned add-on
    /// among them. The `syncDown` tombstone loop only runs on a strictly-newer account `.doc` pull, so a
    /// Stremio import re-adds a dashboard-deleted add-on into the LIVE engine with no sync-doc pull to
    /// catch it (the "keeps showing installed / reappeared in Stremio" bug). We close that here: any ctx
    /// add-on that is in the durable removal set (`AddonTombstones`, which already folded in the web
    /// dashboard's `doc.webAddonRemovals` + `doc.vortx.deletedAddons` on syncDown) and is NOT
    /// official/protected is uninstalled from the engine and dropped from the published set, so a
    /// dashboard deletion is honored the instant the engine re-surfaces it, on every ctx path, not only
    /// on sync-down. A genuine fresh RE-install later still works: `installAddon` (the single hardened
    /// installer every UI routes through) calls `AddonTombstones.forget` BEFORE dispatching InstallAddon
    /// (#205), so the URL has already left the set when this function sees the new ctx and the add-on is
    /// NOT suppressed here. The same holds for an explicit Stremio reconnect (`signedInWithLegacyAuthKey`
    /// clears the removal set before the account import).
    @MainActor
    private func refreshAddons() {
        refreshAddons(capturedPublicationToken: capturePublicationToken())
    }

    @MainActor
    private func refreshAddons(capturedPublicationToken publicationToken: PublicationToken) {
        if usesNativeProfileState {
            // Explicit HOST refresh after profile/account preparation. Keep one original source,
            // installation, credential, epoch and immutable Facade receipt through the worker;
            // never pair a current unfiltered inventory with an older callback's filtered ctx.
            guard publicationStillCurrent(publicationToken),
                  let captured = nativeFacadeLock.withLock({ () -> (VortxNativeCoreFacade, UUID, CredentialScopeRegistry.Capture)? in
                      guard let producer = nativeFacadeStorage, let credential = nativeCredentialCapture else { return nil }
                      return (producer, nativeCallbackGeneration, credential)
                  }) else { return }
            let origin = NativeCallbackOrigin(producer: captured.0, installation: captured.1,
                credential: captured.2, publication: publicationToken, playerWasActive: playerActiveSnapshot())
            guard nativeCallbackOriginIsCurrent(origin),
                  let receipt = captured.0.captureHostChange(fields: ["ctx", "addon_management"]),
                  nativeCallbackOriginIsCurrent(origin) else { return }
            receiveNativeLegacyHostSeed(receipt, origin: origin)
            return
        }
        // Typed and raw descriptors must describe ONE engine receipt. Reading ctx twice can pair an old
        // visible roster with a new raw map during a pull/install. A decode failure is not an empty roster.
        guard let snapshot = stateData("ctx"),
              let context = try? Self.decoder.decode(CoreCtx.self, from: snapshot) else {
            VXProbe.log("engine", "add-on roster decode failed; retaining last valid snapshot")
            return
        }
        let typed = context.profile.addons
        // A synced order can arrive before OR after the final add-on hydrate. Keep the full-range intent
        // alive across both sequences: if an explicit order already exists when ctx grows, widen only when
        // the new raw manifest count exceeds the range already requested. This is a LoadRange, not a full
        // board Load; stremio-core has already replanned the board on ProfileChanged.
        if !CatalogPrefsStore.order().isEmpty {
            let installedCatalogTotal = typed.reduce(0) { $0 + $1.manifest.catalogs.count }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.publicationStillCurrent(publicationToken) else { return }
                self.ensureCatalogOrderRangeLoaded(installedCatalogTotal: installedCatalogTotal)
            }
        }
        var raw: [String: [String: Any]] = [:]
        if let object = try? JSONSerialization.jsonObject(with: snapshot) as? [String: Any],
           let profile = object["profile"] as? [String: Any],
           let addons = profile["addons"] as? [[String: Any]] {
            for addon in addons { if let url = addon["transportUrl"] as? String { raw[url] = addon } }
        }
        // Enforce durable removal tombstones at the publish point. PROTECTED stubs (Cinemeta, Local Files)
        // are NEVER tombstoned (a logout resets the engine to exactly those, and the UI has no Remove for
        // them), so this can only ever remove an add-on the user explicitly deleted: a user-installed
        // add-on OR a REMOVABLE official one (YouTube, WatchHub, Public Domain, OpenSubtitles are
        // official=true, protected=false and the engine re-seeds them on every reset, #137).
        DispatchQueue.main.async { [weak self] in
            guard let self, self.publicationStillCurrent(publicationToken) else { return }
            AddonMetaGate.publish(typed.contains { $0.providesTMDBMeta })
            self.addons = typed
            self.rawAddonsByUrl = raw
        }
    }

    /// Remove an installed addon. UninstallAddon takes a full Descriptor, so we send back the raw one
    /// the engine gave us (matched by transportUrl).
    ///
    /// `tombstone` (default true) records a DURABLE cross-device removal in `AddonTombstones` so the
    /// removal SYNCS: `vortxSummary` pushes the set into `doc.vortx.deletedAddons` and subtracts it from
    /// the `doc.vortx.addons` UNION, and `syncDown` re-applies it on peers (mirrors `deletedProfiles`).
    /// PROTECTED stubs (Cinemeta, Local Files) are NEVER tombstoned (a logout resets the engine to exactly
    /// those, so a tombstone there would wrongly suppress an essential default forever; the UI also offers
    /// no Remove for them). A REMOVABLE official add-on (YouTube, WatchHub, Public Domain, OpenSubtitles:
    /// official=true, protected=false) IS tombstoned, because the engine re-seeds OFFICIAL_ADDONS on every
    /// reset and would otherwise resurrect a user's deletion on the next launch (#137); a genuine re-add
    /// through the store clears it via `AddonTombstones.forget`. Change URL does not use this uninstall path:
    /// it atomically replaces the descriptor, then tombstones the old identity only after the new one is
    /// owner-fenced and confirmed, so peers cannot resurrect the obsolete URL.
    @MainActor
    func uninstallAddon(_ descriptor: CoreDescriptor, tombstone: Bool = true, presented: NativeAddonEditTarget? = nil) {
        let mutationToken = capturePublicationToken()
        // A logout, unresolved binding, or rejected credential still belongs to the previous
        // account. Do not create a durable deletion intent or inspect engine state while fenced.
        guard addonMutationStillAllowed(mutationToken) else { return }
        if usesNativeProfileState {
            // Native removal owns its tombstone in the kernel's profile bucket.  The legacy
            // tombstone carrier cannot certify an asynchronous native transaction, so do not
            // write or publish it on this path.
            guard let target = presented ?? captureNativeAddonEditTarget() else { return }
            _ = dispatchNativeRemoval(descriptor, target: target)
            return
        }
        // Record the durable removal FIRST, before touching rawAddonsByUrl. A synced add-on can be visible
        // in the published `addons` list yet be MISSING from `rawAddonsByUrl` (its raw engine descriptor
        // never landed, e.g. a roster the sync layer added without an engine InstallAddon). The old
        // `guard let raw ... else { return }` made Remove a SILENT NO-OP in that case, which is exactly the
        // owner-reported "pressing delete doesn't delete." Tombstoning + refreshAddons still suppresses it.
        if tombstone, !descriptor.isProtected {
            AddonTombstones.tombstone(descriptor.transportUrl)
            // Propagate the removal to your other devices PROMPTLY. The tombstone write arms the
            // UserDefaults-didChange auto-sync, but that push is DEBOUNCED and reschedules on every write,
            // so a steady trickle of unrelated UserDefaults writes (health probes, poster caches) can starve
            // it and delay the delete from syncing for minutes (owner-reported: pressed "Sync now" on the
            // phone, it did not delete; ~5 minutes later it did). Kick an immediate, non-debounced push so
            // the tombstone lands in doc.vortx.deletedAddons right away and peers pick it up on their next pull.
            let removedUrl = descriptor.transportUrl
            Task {
                let ok = await VortXSyncManager.shared.pushThisDevice()
                NSLog("[addon] removal of %@ pushed to sync immediately (ok=%@)", removedUrl, ok ? "yes" : "no")
            }
        }
        let raw = rawAddonsByUrl[descriptor.transportUrl]
        // The mirror-off local action mutates the local profile and persists its normal receipts without
        // writing AddonCollectionSet. Mirror-on retains the existing upstream behavior; signed-out edits
        // are local in either case. The Change-URL replacement itself no longer uses this two-step path.
        let pushDeletionToStremio = (MirrorSettings.mirrorAddons && isLoggedIn()) || !isLoggedIn()
        if let raw, !tombstone || pushDeletionToStremio || !MirrorSettings.mirrorAddons {
            dispatchCtx(["action": addonMutationAction("UninstallAddon", local: "UninstallAddonLocal"), "args": raw])
        } else {
            // Tombstone-only path (push OFF + live Stremio session, OR no raw descriptor to dispatch): we did
            // NOT dispatch an engine uninstall, so no ctx event will fire and refreshAddons will not re-run
            // on its own. Apply the same tombstone suppression to the CURRENTLY published set now so the
            // add-on disappears from the VortX view immediately, while the engine (and the user's Stremio
            // account) keep it. On the next real ctx event refreshAddons re-derives from the tombstone set
            // identically, so this is a pure local echo, not a divergent source of truth.
            refreshAddons()
            // Also rebuild the board now: no engine event fires on this path, and buildBoardRows filters
            // the removed add-on's rows via the tombstone set (#121), so the rebuild drops its Home rows
            // (and the catalog manager entries, which read `allCatalogs`) immediately.
            rebuildBoardRows()
        }
    }

    /// Normalize a pasted add-on URL using the shared query/fragment-safe canonical identity rule.
    func normalizedAddonURL(_ urlString: String) -> String? {
        canonicalAddonIdentity(urlString)
    }

    /// A refresh can only replace the installation that prompted the question.
    struct AddonUpdateReview {
        fileprivate let target: NativeAddonEditTarget
        fileprivate let identity: String
        fileprivate let descriptor: Data
    }

    @MainActor func captureAddonUpdateReview(_ identity: String) -> AddonUpdateReview? {
        guard let target = captureNativeAddonEditTarget(),
              let descriptor = installedAddonDescriptor(identity) else { return nil }
        return AddonUpdateReview(target: target, identity: identity, descriptor: descriptor)
    }

    @MainActor private func installedAddonDescriptor(_ identity: String) -> Data? {
        let matches = addonsForManagement.filter { $0.transportUrl == identity }
        guard matches.count == 1, let row = matches.first, !row.isProtected,
              row.manifest.behaviorHints?.configurationRequired != true,
              let raw = rawAddonsByUrl[identity], raw["transportUrl"] as? String == identity,
              raw["manifest"] is [String: Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)
    }

    @MainActor private func addonUpdateIsCurrent(_ review: AddonUpdateReview, identity: String) -> Bool {
        identity == review.identity && nativeAddonEditTargetIsCurrent(review.target) &&
            installedAddonDescriptor(identity) == review.descriptor
    }

    /// Legacy facade: nil means the engine has confirmed the add-on, while the typed path below carries
    /// already-installed/retryability information for QR acknowledgements.
    @MainActor
    func installAddon(urlString: String, updateReview: AddonUpdateReview? = nil,
                      replacingDescriptor: CoreDescriptor? = nil, presented: NativeAddonEditTarget? = nil) async -> String? {
        switch await installAddonConfirmed(urlString: urlString, updateReview: updateReview,
                                           replacingDescriptor: replacingDescriptor, presented: presented) {
        case .installed, .alreadyInstalled:
            return nil
        case .failed(_, let message):
            return message
        }
    }

    /// Single hardened installer used by QR. It does not report success at dispatch time: the engine roster
    /// must contain the expected descriptor first. A timeout is retryable and leaves the previous replacement
    /// intact when the new manifest never confirms. A replacement is rejected before dispatch if the old
    /// descriptor is protected/configuration-required or its distinct target already exists.
    @MainActor
    func installAddonConfirmed(urlString: String, updateReview: AddonUpdateReview? = nil,
                               replacingDescriptor: CoreDescriptor? = nil,
                               presented: NativeAddonEditTarget? = nil,
                               requireExactIdentity: Bool = false) async -> AddonInstallOutcome {
        let mutationToken = capturePublicationToken()
        let mutationCredential = CredentialScopeRegistry.shared.capture()
        guard !Task.isCancelled, addonPairingIsCurrent(), addonMutationStillAllowed(mutationToken) else {
            return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
        }
        let replacingExisting = updateReview != nil
        let editing = replacingExisting || replacingDescriptor != nil
        let target = updateReview?.target ?? presented ?? captureNativeAddonEditTarget(requirePublishedOrder: editing)
        if let presented, !nativeAddonEditorIsCurrent(presented) {
            return .failed(retryable: false, message: "Switch to the profile that manages these add-ons and try again.")
        }
        if usesNativeProfileState, target == nil {
            return .failed(retryable: true, message: "Switch to the profile that manages these add-ons and try again.")
        }
        // A /configure PAGE is not an installable manifest (it mints a per-user manifest only after sign-in +
        // debrid key). Normalizing it to /configure/manifest.json fetches a valid-shaped but DEAD default from
        // the add-on SDK router, so the install would "succeed" yet return no sources. Refuse it here at the
        // install boundary with configuration guidance; canonicalAddonIdentity is left unchanged (QR dedupe
        // shares it), this is an install-time gate only.
        if isAddonConfigurationPageURL(urlString) {
            return .failed(retryable: false, message: Self.addonNeedsConfigurationMessage)
        }
        guard let normalized = normalizedAddonURL(urlString), let url = URL(string: normalized) else {
            return .failed(retryable: false, message: "Enter a valid add-on URL (https://…/manifest.json).")
        }
        if let updateReview, replacingDescriptor != nil || !addonUpdateIsCurrent(updateReview, identity: normalized) {
            return .failed(retryable: false, message: "Your add-ons changed. Reopen Add-ons and try again.")
        }
        if addonsForManagement.contains(where: { $0.transportUrl == normalized }), !editing {
            return .alreadyInstalled
        }

        let manifest: [String: Any]
        let identity: String
        // An explicit refresh must fetch current provider truth, even when a recent preview
        // cached this URL before the provider changed its configuration or resources.
        if replacingExisting || replacingDescriptor != nil {
            manifestPreviewCache.removeValue(forKey: normalized)
        }
        if !requireExactIdentity, let cached = takeCachedManifest(normalized) {
            manifest = cached.manifest
            identity = cached.canonicalURL
        } else {
            let fetchResult = await AddonURLGuard.fetch(url)
            guard !Task.isCancelled, addonPairingIsCurrent(), addonMutationStillAllowed(mutationToken),
                  target.map({ nativeAddonEditorIsCurrent($0) }) ?? !usesNativeProfileState else {
                return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
            }
            switch fetchResult {
            case .failure(let rejection):
                return .failed(retryable: Self.isRetryable(rejection), message: rejection.message)
            case .success(let (data, finalURL)):
                // Keeping the address in the URL editor is also a refresh. Only an
                // explicit change of configuration may replace a different address.
                let refreshing = updateReview != nil ||
                    replacingDescriptor.flatMap { normalizedAddonURL($0.transportUrl) } == normalized
                if refreshing && finalURL.absoluteString != normalized {
                    return .failed(retryable: false, message: "This add-on returned a different address. Review it before installing.")
                }
                // Converter credentials belong to one registered playlist. A redirect must
                // never install a different add-on while the local record keeps the old URL.
                if requireExactIdentity && (normalized != urlString || finalURL.absoluteString != urlString) {
                    return .failed(retryable: false, message: "The playlist returned a different add-on address.")
                }
                // Secondary net: a manifest URL that 3xx-redirects to a /configure page, or returns an HTML
                // page instead of a JSON manifest, is the same dead-instance trap. Guide the user to configure
                // rather than installing a dead copy (or falling through to a generic parse error).
                if isAddonConfigurationPageURL(finalURL.absoluteString) || Self.looksLikeHTMLBody(data) {
                    return .failed(retryable: false, message: Self.addonNeedsConfigurationMessage)
                }
                guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      Self.hasNonEmptyIdentity(parsed) else {
                    return .failed(retryable: false, message: "That URL did not return a valid add-on manifest.")
                }
                manifest = parsed
                identity = normalizedAddonURL(finalURL.absoluteString) ?? normalized
            }
        }
        guard let identityURL = URL(string: identity) else {
            return .failed(retryable: false, message: "That URL did not return a valid add-on manifest.")
        }
        if ((manifest["behaviorHints"] as? [String: Any])?["configurationRequired"] as? Bool) == true {
            return .failed(retryable: false, message: Self.addonNeedsConfigurationMessage)
        }

        if let replacingDescriptor {
            guard !replacingDescriptor.isProtected,
                  replacingDescriptor.manifest.behaviorHints?.configurationRequired != true else {
                return .failed(retryable: false, message: "This add-on cannot be replaced.")
            }
            // `ReplaceAddonLocal` rejects a target already installed at another URL. Without this preflight,
            // awaitAddonInstalled could observe that pre-existing target and mistake the rejected action for
            // success, then tombstone the old descriptor.
            if replacingDescriptor.transportUrl != identity,
               rawAddonsByUrl[identity] != nil || addonsForManagement.contains(where: { $0.transportUrl == identity }) {
                return .failed(retryable: false, message: "That add-on URL is already installed.")
            }
        }

        // A redirect can land on an already-installed identity different from the submitted URL.
        let replacing = addonsForManagement.contains(where: { $0.transportUrl == identity })
        if let updateReview, !addonUpdateIsCurrent(updateReview, identity: identity) {
            return .failed(retryable: false, message: "Your add-ons changed. Reopen Add-ons and try again.")
        }
        if replacing, !editing { return .alreadyInstalled }
        let previousManifest: [String: Any]? = replacing
            ? (rawAddonsByUrl[identity]?["manifest"] as? [String: Any]) : nil

        // The descriptor is installed under the guarded final identity, never the unvalidated redirect source.
        let descriptor: [String: Any] = [
            "transportUrl": identityURL.absoluteString,
            "manifest": manifest,
            "flags": ["official": false, "protected": false],
        ]
        // Clear any prior removal tombstone BEFORE dispatching the install (#205): refreshAddons fires on
        // the ctx change InstallAddon produces, and it uninstalls any non-protected ctx add-on that is
        // still in the durable removal set. Forgetting only AFTER confirmation (the old order) meant the
        // freshly installed add-on was suppressed and uninstalled in that same ctx cycle, confirmation
        // could never succeed, the tombstone was never cleared, and every retry of a previously removed
        // URL failed with "Install did not confirm". An explicit user install is intent to have the
        // add-on, the same authority the Library add path uses to supersede LibraryTombstones. If the
        // install itself fails, the user can remove the add-on again, which re-tombstones it.
        var action: [String: Any]
        if let replacingDescriptor {
            guard let old = rawAddonsByUrl[replacingDescriptor.transportUrl] else {
                return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
            }
            action = ["action": addonMutationAction("ReplaceAddon", local: "ReplaceAddonLocal"),
                      "args": ["old": old, "new": descriptor]]
        } else {
            if usesNativeProfileState, replacing {
                // Existing native membership is updated by the kernel's atomic replacement,
                // which retains its slot and deletion receipts. Install rejects a duplicate URL.
                guard let old = rawAddonsByUrl[identity] else {
                    return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
                }
                action = ["action": "ReplaceAddonLocal", "args": ["old": old, "new": descriptor]]
            } else {
                action = ["action": addonMutationAction("InstallAddon", local: "InstallAddonLocal"),
                          "args": descriptor]
            }
        }
        if let target {
            guard editing ? nativeAddonEditTargetIsCurrent(target) : nativeAddonEditorIsCurrent(target) else {
                return .failed(retryable: true, message: "Your add-ons changed. Reopen Add-ons and try again.")
            }
            if editing { action["expectedRegistry"] = target.generation.uuidString }
        }
        let liveSource = LiveStationPrivacy.isLive(manifest, address: identity) ||
            replacingDescriptor.map(LiveStationPrivacy.isLive) == true ||
            addonsForManagement.contains { $0.transportUrl == identity && LiveStationPrivacy.isLive($0) }
        if liveSource, target?.permitsLiveSettings != true {
            return .failed(retryable: false, message: String(localized: "Live source changes are locked. Open Live TV settings in Main."))
        }
        let clearTombstoneBeforeDispatch: (() -> Void)? = {
            guard !self.usesNativeProfileState else { return }
            AddonTombstones.forget(identityURL.absoluteString)
        }
        guard !Task.isCancelled, addonPairingIsCurrent(), addonMutationStillAllowed(mutationToken),
              dispatchCtx(action, beforeDispatch: clearTombstoneBeforeDispatch) else {
            return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
        }

        let installConfirmed = await awaitAddonInstalled(identity, replacingManifest: previousManifest,
                                                         expectedManifest: manifest)
        guard addonPairingIsCurrent(), addonMutationStillAllowed(mutationToken),
              target.map({ nativeAddonEditorIsCurrent($0) }) ?? !usesNativeProfileState else {
            return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
        }
        guard installConfirmed else {
            return .failed(retryable: true, message: "Install did not confirm. Check your connection and try again.")
        }
        if let replacingDescriptor, replacingDescriptor.transportUrl != identityURL.absoluteString {
            // The native replacement committed the old identity's CRDT tombstone atomically with
            // the new descriptor and order.  Do not mutate the legacy carrier from a published
            // view that can lag or omit disabled membership.
            if usesNativeProfileState { return .installed }
            guard addonMutationStillAllowed(mutationToken) else {
                return .failed(retryable: true, message: addonMutationFailureMessage(mutationToken, credential: mutationCredential))
            }
            // Distinct URLs must prove the old descriptor disappeared. A pre-existing target alone cannot
            // acknowledge a rejected replace action; preserving old/order is safer than tombstoning data.
            guard rawAddonsByUrl[replacingDescriptor.transportUrl] == nil,
                  !addonsForManagement.contains(where: { $0.transportUrl == replacingDescriptor.transportUrl }) else {
                return .failed(retryable: true, message: "Replacement did not confirm. Your existing add-on was kept.")
            }
            VortXSyncManager.shared.replaceInAppAddonOrder(
                oldTransportURL: replacingDescriptor.transportUrl,
                newTransportURL: identityURL.absoluteString)
            AddonTombstones.tombstone(replacingDescriptor.transportUrl)
        }
        return .installed
    }

    /// Select the local core mutation whenever add-on mirroring is disabled. The local actions persist and
    /// refresh the profile, but never enqueue an authenticated AddonCollectionSet write.
    private func addonMutationAction(_ mirrored: String, local: String) -> String {
        MirrorSettings.mirrorAddons ? mirrored : local
    }

    struct AddonManifestPreview: Equatable {
        let normalizedURL: String
        let name: String
        let alreadyInstalled: Bool
    }

    @MainActor private var addonPairingEpoch = UUID()
    @MainActor private var pairingObservers = Set<AnyCancellable>()

    /// Retain the permission boundary while the sheet is shut. The picker can return to the
    /// same profile, and a roster publication can temporarily remove installation rights.
    @MainActor private func observeAddonPairingPermissions() {
        guard pairingObservers.isEmpty else { return }
        let profiles = ProfileStore.shared
        let retire = { [weak self] in
            guard let self else { return }
            self.addonPairingEpoch = UUID()
            self.manifestPreviewCache.removeAll()
            AddonPairingClient.retireViewer()
        }
        profiles.$activeID.removeDuplicates().dropFirst().sink { _ in retire() }.store(in: &pairingObservers)
        profiles.$pickedThisLaunch.dropFirst().sink { picked in
            if !picked { retire() }
        }.store(in: &pairingObservers)
        // Published sends the incoming roster while the previous viewer is still available.
        profiles.$profiles.dropFirst().sink { [weak profiles] roster in
            guard let profiles, let current = profiles.active,
                  let next = roster.first(where: { $0.id == current.id }), !next.isKids,
                  current.isOwner == next.isOwner, current.usesOwnAccount == next.usesOwnAccount,
                  profiles.pickedThisLaunch || roster.count == 1 else { retire(); return }
        }.store(in: &pairingObservers)
    }

    /// A replacement sheet can supersede a pending fallback without changing viewer or account.
    @MainActor
    private func addonPairingIsCurrent() -> Bool {
        guard let presentation = AddonPairingClient.previewPresentation else { return true }
        return AddonPairingClient.isCurrent(presentation, viewer: captureAddonPairingViewer())
    }

    @MainActor
    func captureAddonPairingViewer() -> AddonPairingReducer.Viewer? {
        observeAddonPairingPermissions()
        let publication = capturePublicationToken()
        guard let target = captureNativeAddonEditTarget(requirePublishedOrder: false),
              nativeNavigationTargetIsCurrent(target.viewer), addonMutationStillAllowed(publication) else { return nil }
        let viewer = target.viewer.owner
        return .init(profileID: viewer.owner.profileID, profileGeneration: viewer.binding.profileGeneration,
                     accountGeneration: viewer.binding.accountGeneration, installation: viewer.owner.sessionGeneration,
                     credentialGeneration: viewer.owner.credential.generation, publicationEpoch: publication.epoch,
                     permissionEpoch: addonPairingEpoch)
    }

    /// Typed preview used by the durable QR reducer. It caches a guarded, final-redirect identity for the
    /// following install, while the legacy optional facade below preserves existing callers' behavior.
    @MainActor
    func previewAddonManifestResult(urlString: String) async -> AddonPreviewOutcome {
        let presentation = AddonPairingClient.previewPresentation
        guard !Task.isCancelled, let viewer = captureAddonPairingViewer(),
              presentation.map({ AddonPairingClient.isCurrent($0, viewer: viewer) }) ?? true else {
            return .rejected(retryable: true, message: Self.accountTransitionMessage)
        }
        // Same install-boundary configuration-page guard as installAddonConfirmed, so a /configure link relayed
        // through QR previews as needs-configuration instead of resolving a dead default manifest.
        if isAddonConfigurationPageURL(urlString) {
            return .rejected(retryable: false, message: Self.addonNeedsConfigurationMessage)
        }
        guard let normalized = normalizedAddonURL(urlString), let url = URL(string: normalized) else {
            return .rejected(retryable: false, message: "Enter a valid add-on URL (https://…/manifest.json).")
        }
        let result = await AddonURLGuard.fetch(url)
        guard !Task.isCancelled, viewer == captureAddonPairingViewer(),
              presentation.map({ AddonPairingClient.isCurrent($0, viewer: viewer) }) ?? true else {
            return .rejected(retryable: true, message: Self.accountTransitionMessage)
        }
        switch result {
        case .failure(let rejection):
            return .rejected(retryable: Self.isRetryable(rejection), message: rejection.message)
        case .success(let (data, finalURL)):
            if isAddonConfigurationPageURL(finalURL.absoluteString) || Self.looksLikeHTMLBody(data) {
                return .rejected(retryable: false, message: Self.addonNeedsConfigurationMessage)
            }
            guard let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let name = manifest["name"] as? String, !name.isEmpty,
                  Self.hasNonEmptyIdentity(manifest) else {
                return .rejected(retryable: false, message: "That URL did not return a valid add-on manifest.")
            }
            let identity = normalizedAddonURL(finalURL.absoluteString) ?? normalized
            let alreadyInstalled = addons.contains { $0.transportUrl == normalized || $0.transportUrl == identity }
            if !alreadyInstalled, let presentation {
                storeCachedManifest(normalized, manifest: manifest, canonicalURL: identity, presentationID: presentation.id)
            }
            return alreadyInstalled ? .alreadyInstalled(name: name) : .ready(name: name)
        }
    }

    /// Existing optional preview facade; QR uses `previewAddonManifestResult` to preserve retryability.
    @MainActor
    func previewAddonManifest(urlString: String) async -> AddonManifestPreview? {
        switch await previewAddonManifestResult(urlString: urlString) {
        case let .ready(name):
            guard let normalized = normalizedAddonURL(urlString) else { return nil }
            return AddonManifestPreview(normalizedURL: normalized, name: name, alreadyInstalled: false)
        case let .alreadyInstalled(name):
            guard let normalized = normalizedAddonURL(urlString) else { return nil }
            return AddonManifestPreview(normalizedURL: normalized, name: name, alreadyInstalled: true)
        case .rejected:
            return nil
        }
    }

    private static func hasNonEmptyIdentity(_ manifest: [String: Any]) -> Bool {
        guard let id = manifest["id"] as? String, !id.isEmpty,
              let name = manifest["name"] as? String, !name.isEmpty else { return false }
        return true
    }

    /// Shown when a pasted link is a configuration page rather than an installable manifest. The user must
    /// finish setup on the add-on's own page and paste the personalized manifest link it then mints.
    static let addonNeedsConfigurationMessage = String(localized: "This add-on needs to be set up first. Open its configuration page in a browser, sign in and enter your debrid key, then copy the personalized add-on link it gives you (it ends in /manifest.json, not /configure) and paste that here.")

    /// True when a fetched body is an HTML document rather than a JSON manifest. A `/configure` page commonly
    /// serves HTML; a manifest URL that returns HTML is a landing/config page, not an add-on, so we treat it as
    /// needs-configuration instead of a generic parse failure. Checks only the leading non-whitespace bytes, so
    /// it is cheap and never misreads a real JSON manifest (which starts with `{`).
    private static func looksLikeHTMLBody(_ data: Data) -> Bool {
        let prefix = data.prefix(512)
        guard !prefix.isEmpty else { return false }
        var scalars = String(decoding: prefix, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if scalars.hasPrefix("\u{FEFF}") { scalars.removeFirst() }   // strip a leading BOM
        return scalars.hasPrefix("<!doctype html") || scalars.hasPrefix("<html")
    }

    @MainActor
    private func awaitAddonInstalled(_ identity: String,
                                     replacingManifest: [String: Any]?,
                                     expectedManifest: [String: Any]?,
                                     timeout: TimeInterval = 6) async -> Bool {
        if confirmedInstalled(identity, replacingManifest: replacingManifest, expectedManifest: expectedManifest) {
            return true
        }
        let stepNanos: UInt64 = 100_000_000
        let deadlineNanos = UInt64(timeout * 1_000_000_000)
        var elapsed: UInt64 = 0
        while elapsed < deadlineNanos, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: stepNanos)
            if confirmedInstalled(identity, replacingManifest: replacingManifest, expectedManifest: expectedManifest) {
                return true
            }
            elapsed += stepNanos
        }
        return confirmedInstalled(identity, replacingManifest: replacingManifest, expectedManifest: expectedManifest)
    }

    @MainActor
    private func confirmedInstalled(_ identity: String,
                                    replacingManifest: [String: Any]?,
                                    expectedManifest: [String: Any]?) -> Bool {
        guard addonsForManagement.contains(where: { $0.transportUrl == identity }) else { return false }
        if usesNativeProfileState {
            guard let expectedManifest,
                  let data = try? JSONSerialization.data(withJSONObject: expectedManifest),
                  let submitted = try? JSONDecoder().decode(VortxJSON.self, from: data) else { return false }
            return nativeFacade?.confirmsInstalledAddon(identity, submittedManifest: submitted) == true
        }
        guard replacingManifest != nil, let expectedManifest else { return true }
        guard let published = rawAddonsByUrl[identity]?["manifest"] as? [String: Any] else { return false }
        return NSDictionary(dictionary: published).isEqual(to: expectedManifest)
    }

    private static func isRetryable(_ rejection: AddonURLGuard.Rejection) -> Bool {
        switch rejection {
        case .unresolvable: return true
        case .invalidScheme, .privateAddress, .tooManyRedirects: return false
        }
    }

    @MainActor
    private func takeCachedManifest(_ normalizedURL: String) -> (manifest: [String: Any], canonicalURL: String)? {
        guard !Task.isCancelled, let presentation = AddonPairingClient.previewPresentation,
              AddonPairingClient.isCurrent(presentation, viewer: captureAddonPairingViewer()),
              manifestPreviewCache[normalizedURL]?.presentationID == presentation.id,
              let cached = manifestPreviewCache.removeValue(forKey: normalizedURL) else { return nil }
        guard Date().timeIntervalSince(cached.fetchedAt) < Self.manifestCacheTTL else { return nil }
        return (cached.manifest, cached.canonicalURL)
    }

    @MainActor
    func discardPairingPreviews(_ presentation: AddonPairingClient.Presentation) {
        manifestPreviewCache = manifestPreviewCache.filter { $0.value.presentationID != presentation.id }
    }

    @MainActor
    private func storeCachedManifest(_ normalizedURL: String, manifest: [String: Any], canonicalURL: String, presentationID: UUID) {
        let now = Date()
        manifestPreviewCache = manifestPreviewCache.filter {
            now.timeIntervalSince($0.value.fetchedAt) < Self.manifestCacheTTL
        }
        if manifestPreviewCache.count >= Self.manifestCacheCap,
           let oldest = manifestPreviewCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            manifestPreviewCache.removeValue(forKey: oldest)
        }
        manifestPreviewCache[normalizedURL] = (presentationID, manifest, canonicalURL, now)
    }

    /// True when the engine has NO stream-capable add-on installed (every title would report "no
    /// sources"). The account-owns-everything hydration targets exactly this condition. Extracted from
    /// `scheduleSessionRepair`'s inline test so launch / scenePhase / sync can share it.
    var hasNoStreamAddon: Bool { !addons.contains { $0.providesStreams } }

    /// True when the engine has no USER-INSTALLED stream add-on (only the official stubs, or none). This
    /// is the REAL "we lost the user's sources" signal: a Stremio logout / token-expiry reinstalls the
    /// OFFICIAL stream stubs (local / WatchHub / Public Domain), so `hasNoStreamAddon` is structurally
    /// FALSE after a logout even though every real title reports "no sources". The account-owns-everything
    /// restore triggers off THIS so a logout re-applies the user's owned add-ons instead of staying wiped.
    var hasNoUserStreamAddon: Bool {
        !addons.contains { $0.providesStreams && !($0.isOfficial || $0.isProtected) }
    }

    /// Await the engine's Stremio add-on pull settling before a caller snapshots the owned set. On sign-in
    /// the engine fires PullAddonsFromAPI asynchronously; snapshotting after a FIXED delay can capture the
    /// set MID-PULL (a slow / down add-on host lands late), which is the partial-import users reported. This
    /// polls until the engine holds at least one USER stream add-on (hasNoUserStreamAddon == false) or a
    /// bounded timeout elapses, so the snapshot only runs once the pull looks complete. The timeout is a
    /// safety net, not a happy path: snapshotOwnedFromEngine is itself never-zero guarded, so a genuinely
    /// empty account after timeout is a no-op rather than a partial write.
    @MainActor
    func awaitAddonsHydrated(timeout: TimeInterval = 12) async {
        let deadlineNanos = UInt64(timeout * 1_000_000_000)
        let stepNanos: UInt64 = 250_000_000   // 0.25s poll cadence
        var elapsed: UInt64 = 0
        while hasNoUserStreamAddon, elapsed < deadlineNanos {
            try? await Task.sleep(nanoseconds: stepNanos)
            elapsed += stepNanos
        }
    }

    /// The raw installed add-on descriptors the engine currently holds (the exact `{transportUrl,
    /// manifest, flags}` objects kept for round-tripping), so the sync layer can snapshot the full
    /// descriptor set into the VortX account doc for network-free re-hydration. Account/engine add-on
    /// set only; never a per-profile overlay.
    func rawAddonDescriptors() -> [[String: Any]] {
        Array(rawAddonsByUrl.values)
    }

    /// Same descriptors as `rawAddonDescriptors`, but in the engine's TRUE install order (the typed `addons`
    /// Vec order) instead of the nondeterministic dictionary order, so the sync layer can persist + round-trip
    /// the user's add-on PRIORITY: a reorder on one device reaches the others via doc.vortx.addons.
    func rawAddonDescriptorsOrdered() -> [[String: Any]] {
        addons.compactMap { rawAddonsByUrl[$0.transportUrl] }
    }

    /// Install the VortX account's owned add-ons back INTO the engine, but ONLY descriptors the engine
    /// lacks (idempotent). This is the load-bearing "account owns everything" capability: it lets a
    /// logged-out / degraded Stremio session show the account's add-ons + sources instead of zero.
    ///
    /// Uses the EXACT `InstallAddonLocal` descriptor shape `installAddon` sends (`{transportUrl, manifest,
    /// flags}`, camelCase), the engine mutates `ctx.profile.addons` LOCALLY with no api.strem.io call.
    /// A lowercase-key mismatch silently no-ops in the engine, so `VortXOwnedAddon.installDescriptor`
    /// keeps the keys aligned with `installAddon`. Targets the account/engine add-on set ONLY; it never
    /// touches a per-profile overlay and never `disabledAddons` (which stays a render-layer filter).
    @MainActor
    func hydrateAddonsFromAccount(_ owned: [VortXOwnedAddon]) {
        let mutationToken = capturePublicationToken()
        guard !owned.isEmpty, addonMutationStillAllowed(mutationToken) else { return }
        let installed = Set(addons.map(\.transportUrl)) .union(rawAddonsByUrl.keys)
        var installedCount = 0
        for addon in owned where !installed.contains(addon.transportUrl) {
            guard addonMutationStillAllowed(mutationToken) else { return }
            if dispatchCtx(["action": "InstallAddonLocal", "args": addon.installDescriptor]) {
                installedCount += 1
            }
        }
        if installedCount > 0 {
            NSLog("%@", "[CoreBridge] hydrated \(installedCount) account-owned add-on(s) into the engine (no Stremio session needed)")
        }
    }

    /// The native host presentation schema version.
    var schemaVersion: UInt32 {
        1 // Native host presentation schema, not the Stremio storage schema.
    }

    // MARK: Auth bootstrap / migration

    /// Get the engine into a logged-in state with library + addons populated.
    ///  - Engine already has a session (hydrated from its own storage on a later launch) → refresh.
    ///  - Else migrate the legacy authKey: fetch the real User (PullUserFromAPI builds profile.auth),
    ///    then, once the `ctx` event confirms we're logged in, pull addons + sync the library.
    @MainActor
    private func bootstrapAuth() {
        // Wave 4 (VortX owns the library + Continue Watching): once THIS Stremio account's library has been
        // imported into the VortX account doc, the engine runs on its purely-LOCAL library bucket (already
        // mirrored to doc.vortx.library + re-hydrated on cold devices), and the engine's Stremio session is
        // unloaded (see the importedAway branch below) so stremio-core stops auto-syncing to api.strem.io.
        // `importedAway` = migrated AND not opted into two-way sync.
        let stremioToken = Keychain.string(activeTokenAccount)
        let hasStremioToken = (stremioToken?.isEmpty == false)
        let importedAway = importedAwayFromStremio

        if isLoggedIn() {
            if importedAway {
                cancelAccountBindingVerification()
                guard let importedAwayContext = captureImportedAwayBootstrapContext() else { return }
                // Wave 4 (Finding 2): this account is migrated to VortX and NOT opted into two-way sync, yet the
                // engine still holds a live Stremio session from its own persisted storage. stremio-core
                // auto-persists library / progress mutations to api.strem.io whenever a session is loaded (the
                // same upstream-persist behavior the add-on delete paths guard against), so leaving it logged in
                // keeps writing to Stremio behind our back and the device is not actually independent. Unload the
                // engine session ONCE. Logout KILLS the Stremio session SERVER-SIDE (so the token is now dead)
                // and resets the engine to its empty default profile, so: gate it on the account doc being
                // reachable THIS launch; then clear the now-dead Keychain token (Fix A: reconnecting Stremio
                // later is a FRESH sign-in, never a reuse of this dead token); then DETERMINISTICALLY recover the
                // owner library at launch (Fix C: wait for the engine to process the Logout, load the empty
                // library, then hydrate owned add-ons + recover from doc.vortx) instead of waiting for the 14s
                // session repair. Next launch has no token, so isLoggedIn() is false and this runs at most once;
                // on an unreachable launch we keep the session and retry next launch (never an empty UI).
                Task { @MainActor in
                    guard self.importedAwayBootstrapStillCurrent(importedAwayContext) else { return }
                    if await VortXSyncManager.shared.accountDocReachable() {
                        guard self.importedAwayBootstrapStillCurrent(importedAwayContext) else { return }
                        NSLog("[CoreBridge] imported to VortX + opt-out: unloading the engine's Stremio session")
                        self.logOut(rearmSignedOutRepair: false) // imported-away owns deterministic local recovery below
                        // The logout receipt only proves the engine is signed out. Keep recommendation
                        // admission closed until the exact local library/add-on hydration below completes.
                        self.localHistoryRecoveryInFlight = true
                        // The Logout invalidated the Stremio token server-side, so the retained Keychain token is
                        // dead. Clear it: it is useless, and keeping it would keep scheduleSessionRepair trying to
                        // re-auth a dead session. "Connect Stremio" / alsoSyncToStremio is a fresh sign-in.
                        Keychain.set(nil, for: importedAwayContext.keychainAccount)
                        guard let signedOutRequest = self.signedOutRepairRequest else { return }
                        let localRecovery = self.captureImportedAwayLocalRecoveryContext(
                            profileID: importedAwayContext.profileID,
                            keychainAccount: importedAwayContext.keychainAccount,
                            signedOutRequest: signedOutRequest
                        )
                        guard let localRecovery else { return }
                        // Deterministic post-logout recovery waits for the exact signed-out ctx receipt,
                        // not merely a transitional `isLoggedIn == false` read.  A timeout is a fail-closed
                        // abort: never hydrate owner state into an engine that has not confirmed logout.
                        for _ in 0 ..< 30 {
                            guard self.importedAwayLocalRecoveryStillCurrent(localRecovery) else { return }
                            if self.importedAwayLocalRecoveryReady(localRecovery) { break }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            guard self.importedAwayLocalRecoveryStillCurrent(localRecovery) else { return }
                        }
                        guard self.importedAwayLocalRecoveryReady(localRecovery) else {
                            NSLog("[CoreBridge] imported-away local recovery aborted: signed-out ctx receipt timed out")
                            return
                        }
                        // The signed-out ctx receipt fences the Stremio session only.  Start the
                        // account-document hydration context after that boundary so its immutable
                        // source snapshot cannot be attributed to the pre-Logout owner.
                        guard let hydration = self.beginLocalHistoryHydration() else { return }
                        // Logout invalidated the launch timer with the old Stremio context.  The now
                        // confirmed signed-out local context gets one fresh, token-fenced repair opportunity.
                        self.scheduleSessionRepair()
                        await self.loadLibraryAndAwait()
                        guard self.importedAwayLocalRecoveryReady(localRecovery) else { return }
                        guard self.localHistoryHydrationStillCurrent(hydration) else { return }
                        await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(
                            credentialCapture: hydration.credentialCapture)
                        guard self.importedAwayLocalRecoveryReady(localRecovery) else { return }
                        self.loadBoard()
                    } else {
                        NSLog("[CoreBridge] deferring engine Stremio-session unload: VortX doc unreachable this launch")
                        guard self.importedAwayBootstrapStillCurrent(importedAwayContext) else { return }
                        self.loadBoard()
                    }
                }
                loadBoard()
                return
            }
            // Persisted engine ctx is only a candidate. Independently bind its active Keychain
            // credential to a user before allowing any owner-targeted replay.
            if hasStremioToken, let stremioToken {
                beginAccountBinding(for: stremioToken)
                loadBoard()
                return
            }
            // Not migrated yet (or opted into two-way sync): pull/sync from Stremio as before.
            refreshFromAPI()
            // VortX-first (account-owns-everything): hydrate the VortX account's owned add-ons into the engine
            // on EVERY launch, not only when degraded, so doc.vortx.addons is the source of truth and a still-
            // valid Stremio session reconciles ON TOP of it rather than the engine's Stremio-sourced storage
            // being the sole source. Idempotent + never-zero guarded inside the sync manager (installs only the
            // missing owned add-ons), so a healthy engine is a no-op and a failed/empty account pull does nothing.
            // Then run the one-time library import so the token-load can stop on the next launch (data-safe:
            // capture-then-record, never destroys; a no-op once the per-account flag is set).
            let vortxCredentialCapture = CredentialScopeRegistry.shared.capture()
            Task { @MainActor in
                await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(
                    credentialCapture: vortxCredentialCapture)
                if hasStremioToken, let stremioToken {
                    await VortXSyncManager.shared.importOwnerLibraryFromStremioOnce(stremioToken: stremioToken)
                }
                self.loadBoard()
            }
            loadBoard() // refresh the board now too; addons were already hydrated from the engine's own storage
            return       // scheduleSessionRepair() is now called once from start() for ALL paths
        }
        if importedAway {
            // The engine is already signed out, but the imported Stremio token remains in its slot. Do
            // not treat that retained token as local-history authority. Require the exact settled VortX
            // owner capture, keep admission closed while the owned document hydrates, and only then
            // re-publish the current library/CW through the owner-tagged receipt path.
            guard let coldRecovery = captureImportedAwayColdLocalRecoveryContext() else {
                NSLog("[CoreBridge] imported-away cold local recovery deferred: owner is not settled")
                loadBoard()
                return
            }
            NSLog("[CoreBridge] engine stays signed out of Stremio (imported local owner recovery)")
            Task { @MainActor in
                guard self.importedAwayColdLocalRecoveryStillCurrent(coldRecovery) else { return }
                await self.loadLibraryAndAwait()
                guard self.importedAwayColdLocalRecoveryStillCurrent(coldRecovery) else { return }
                await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(
                    credentialCapture: coldRecovery.hydration.credentialCapture)
                guard self.importedAwayColdLocalRecoveryStillCurrent(coldRecovery) else { return }
                guard self.importedAwayColdLocalRecoveryReady(coldRecovery) else {
                    self.loadBoard()
                    return
                }
                self.loadBoard()
            }
            // Still surface the default addons' catalogs (Cinemeta et al. ship in the engine's default
            // profile) so a signed-out Home remains browsable while personalized history is fenced.
            loadBoard()
            return
        }
        guard hasStremioToken, let stremioToken else {
            // A signed-out VortX account needs the same exact account-owned hydration proof as the
            // imported-away path; a guest signed-out device remains immediately usable from its local
            // engine state. A failed/empty account pull never certifies the resident library.
            if let hydration = beginLocalHistoryHydration() {
                Task { @MainActor in
                    guard self.localHistoryHydrationStillCurrent(hydration) else { return }
                    await self.loadLibraryAndAwait()
                    guard self.localHistoryHydrationStillCurrent(hydration) else { return }
                    await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(
                        credentialCapture: hydration.credentialCapture)
                    guard self.localHistoryHydrationStillCurrent(hydration) else { return }
                    self.loadBoard()
                }
            } else {
                Task { @MainActor in
                    await VortXSyncManager.shared.hydrateEngineFromOwnedAddons()
                    self.loadBoard()
                }
            }
            // Still surface the default addons' catalogs (Cinemeta et al. ship in the engine's default
            // profile) so a signed-out Home is a real, browsable landing screen.
            loadBoard()
            return
        }
        // Not yet imported (or opted into two-way sync): seed the engine from the Stremio token as before. The
        // ctx event completes the pull; the one-time import then runs on a subsequent launch's isLoggedIn() path.
        beginAccountBinding(for: stremioToken)
        awaitingAuthMigration = true
        NSLog("[CoreBridge] seeding engine from legacy authKey…")
        dispatchCtx(["action": "PullUserFromAPI", "args": ["token": stremioToken]])
    }

    /// Self-heal a stale or INCOMPLETE engine session. Two failure modes seen in the wild, both of
    /// which leave the UI "signed in" (the Keychain token persists immediately) while the engine's own
    /// state is wrong:
    ///  - a session the API no longer honors (an old account-slot bug) → library + Continue Watching
    ///    sit empty forever; and
    ///  - a force-close that lost the just-pulled add-ons before the engine's async storage write
    ///    flushed (the engine persists fire-and-forget) → the engine comes back with NO stream-capable
    ///    add-on, so every title reports "no sources" until a manual logout/login. This is the
    ///    user-reported "force close → lost all my addons but still shows logged in" bug.
    /// If, a while after launch, the stored token says we're signed in but the engine has no account
    /// data OR no stream add-on, re-establish the session from the token; the engine then pulls
    /// add-ons + the full library fresh. Runs once per launch and never fights an in-flight auth/switch.
    @MainActor
    private func scheduleSessionRepair() {
        let publicationToken = capturePublicationToken()
        let credentialCapture = CredentialScopeRegistry.shared.capture()
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.publicationStillCurrent(publicationToken),
                  CredentialScopeRegistry.shared.isCurrent(credentialCapture) else { return }
            self.sessionRepairWork?.cancel()
            self.sessionRepairGeneration &+= 1
            let repairGeneration = self.sessionRepairGeneration
            let work = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 14_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self,
                      repairGeneration == self.sessionRepairGeneration,
                      self.publicationStillCurrent(publicationToken),
                      CredentialScopeRegistry.shared.isCurrent(credentialCapture),
                      !self.switchInFlight,
                      !self.awaitingAuthMigration,
                      !self.enginePublicationBlocked else { return }
                self.sessionRepairWork = nil
                let cwItems = self.decode(CoreCWPreview.self, field: "continue_watching_preview")?.items ?? []
                let noAccountData = self.continueWatching.isEmpty && cwItems.isEmpty && (self.library?.catalog.isEmpty ?? true)
                let noStreamAddon = self.hasNoUserStreamAddon   // user-installed stream add-ons gone (logout-proof)
                guard noAccountData || noStreamAddon else { return }
                guard PlaybackMutationOwnershipPolicy.allowsRepairHydration(
                    engineSignedIn: self.isLoggedIn(), hasSettledBinding: self.settledActiveAccountBinding() != nil) else { return }
                let key = Keychain.string(self.activeTokenAccount)
                let hasStremioToken = (key?.isEmpty == false)
                // Account-owns-everything: hydrate the VortX account's owned add-ons + recover the owner
                // library FIRST, regardless of whether a Stremio token exists. Idempotent + never-zero
                // guarded inside the sync manager (a failed/empty account pull does nothing), so it can
                // never make things worse. This is what fixes "post-update: 0 sources / 0 add-ons" on a
                // genuinely-logged-out or degraded device.
                Task { @MainActor in
                    guard repairGeneration == self.sessionRepairGeneration,
                          self.publicationStillCurrent(publicationToken),
                          CredentialScopeRegistry.shared.isCurrent(credentialCapture) else { return }
                    // Legacy API spelling: await VortXSyncManager.shared.hydrateEngineFromOwnedAddons().
                    // This repair uses the captured owner namespace below.
                    await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(
                        credentialCapture: credentialCapture)
                    guard repairGeneration == self.sessionRepairGeneration,
                          self.publicationStillCurrent(publicationToken),
                          CredentialScopeRegistry.shared.isCurrent(credentialCapture) else { return }
                    // Re-establish a live Stremio session to reconcile on top of the hydrated floor ONLY when a
                    // usable token exists AND this device is NOT migrated-and-opted-out. Wave 4 (Finding 2): an
                    // importedAway device must NEVER re-auth Stremio here, or it would defeat the import with a
                    // logout / re-login ping-pong (and, since the post-import token is server-dead, thrash the UI).
                    // In that case (or when genuinely logged out), the VortX doc hydration above is the whole recovery.
                    // Never call switchAccount with an empty token.
                    if hasStremioToken, let key, !self.importedAwayFromStremio {
                        NSLog("%@", "[CoreBridge] degraded session (\(noStreamAddon ? "no stream add-on" : "no account data")) with a stored token; hydrated account add-ons, now re-authenticating to reconcile from Stremio")
                        self.switchAccount(token: key)
                    } else {
                        NSLog("[CoreBridge] degraded session with no Stremio token; recovered from the VortX account doc")
                        self.loadBoard()
                    }
                }
            }
            self.sessionRepairWork = work
        }
    }

    /// Refresh the library from api.strem.io and pull its add-on collection only when two-way mirroring
    /// is enabled or the current account settlement carries an explicit user import request.
    @MainActor
    private func refreshFromAPI(explicitAddonImport: Bool = false) {
        guard !enginePublicationBlocked else { return }
        let shouldPullAddons = !importedAwayFromStremio
            && (MirrorSettings.mirrorAddons || explicitAddonImport || explicitAddonImportPending)
        if shouldPullAddons {
            dispatchCtx(["action": "PullAddonsFromAPI"])
        }
        explicitAddonImportPending = false
        dispatchCtx(["action": "SyncLibraryWithAPI"])
    }

    /// Reconcile the engine's library copy with api.strem.io NOW. The tvOS player writes watch progress
    /// directly to the account API (StremioAccount.saveProgress), which the engine cannot see until its
    /// next library sync, and nothing scheduled one after playback, so the Home dashboard's Continue
    /// Watching card kept the pre-playback timestamp (and fed a stale resume) until a detail-page load
    /// happened to trigger a sync (the "have to long-press → Details to refresh the timestamp" report).
    /// Called by the player's exit path AFTER its final save has landed on the API, so the pull can
    /// never race the write it exists to fetch. The sync re-emits `continue_watching_preview`, which
    /// republishes the rail. No-op for overlay profiles (their history never touches the engine).
    @MainActor func syncLibraryNow() {
        guard ProfileStore.shared.activeUsesEngineHistory else { return }
        // Signed-out (and anonymous) engines have no authenticated session for SyncLibraryWithAPI to
        // pull from, so the dispatch was dead weight on every player exit. Skip it.
        guard isLoggedIn() else { return }
        dispatchCtx(["action": "SyncLibraryWithAPI"])
    }

    /// Refresh the published screens after an acknowledged native account import.
    @MainActor
    func signedInWithLegacyAuthKey() {
        // The native sign-in coordinator already committed the verified source and binding.
        // Never forward its token into the retired Stremio engine or erase native addon intent.
        loadBoard(); loadLibrary()
    }

    /// Refresh after the native coordinator has acknowledged the selected account binding.
    @MainActor
    func switchAccount(token: String, explicitAddonImport: Bool = false) {
        // Profile selection and account binding are separate acknowledged native transactions.
        loadBoard(); loadLibrary()
    }

    /// Refresh after credential disconnection; native coordinators own account/session transitions.
    @MainActor
    func logOut(rearmSignedOutRepair: Bool = true) {
        // Credential disconnection does not rebind or delete an acknowledged native account slot.
        loadBoard(); loadLibrary()
    }

    /// A matching signed-out `ctx` is the only receipt allowed to release the logout publication
    /// gate.  Polling `isLoggedIn()` is not enough: it can observe a transitional engine state
    /// while old board/library events are still queued behind it.
    @MainActor
    private func rearmSignedOutRepairWhenSafe(_ request: SignedOutRepairRequest,
                                              receiptPublicationToken: PublicationToken) {
        guard receiptPublicationToken == request.publicationToken,
              signedOutRepairRequestStillCurrent(request),
              !isLoggedIn(), currentUID() == nil else { return }
        guard signedOutRepairRequestStillCurrent(request) else { return }
        signedOutRepairRequest = nil
        confirmedSignedOutRepairRequest = request
        if request.rearmSessionRepair {
            scheduleSessionRepair()
        }
    }

    /// Clear the published per-account UI state (rails, library, details).
    @MainActor @discardableResult private func clearUserState() -> NativeMetadataClearAuthority? {
        guard let captured = captureOriginalMetadataClearAuthority(),
              let clear = retireOriginalMetadataRequest(captured) else { return nil }
        let cancelLegacy = detachLegacyMetadataPublicationWork()
        let cancelEffects = detachNativeMetadataClearEffects(preservingClear: clear.identity)
        // Plain matching sidecars retire NOW, not after a queued publisher.
        discoverPublishedFingerprint = nil
        localHistoryAuthority = nil; localHistoryHydrationContext = nil; localHistoryHydrationReceipt = nil
        localRecommendationHistoryState = nil; lastAcceptedHistoryReceipt = nil; acceptedHistoryReceiptRevision = 0
        // Original handles may be cancelled even if a queued clear later retires.
        cancelLegacy(); cancelEffects()
        guard originalMetadataClearAuthorityIsCurrent(clear) else { return nil }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let owns = { self.originalMetadataClearAuthorityIsCurrent(clear) }
            guard owns() else { return }
            self.continueWatching = []; guard owns() else { return }
            self.homeCatalogueIndex = nil; self.homeCatalogueOwner = nil; self.homeCatalogueWindowActive = false
            self.stationViewer = nil
            self.searchBoardReader = nil
            self.searchLibrary = nil
            self.stationInventory = []
            self.boardRows = []; guard owns() else { return }
            self.discover = nil; guard owns() else { return }
            self.library = nil; guard owns() else { return }
            _ = self.commitOriginalMetadataClear(clear, bumpStreams: false)
        }
        return clear
    }

    /// Load the Home board: every catalog of every installed addon, then fetch the first `rows`.
    /// (Targets the `board` field specifically, `search` is also a CatalogsWithExtra.)
    @MainActor
    func loadBoard(rows: Int = 30, forLive: Bool = false) {
        guard !enginePublicationBlocked else { return }
        let windowed = !forLive && usesHomeCatalogueWindow
        let installedCatalogTotal = windowed ? 0 : installedCatalogs(
            includeTombstoned: true,
            includeDisabled: true
        ).count
        let requestedRows = windowed || CatalogPrefsStore.order().isEmpty
            ? rows
            : HomeCatalogLoadPolicy.fullLoadDepth(
                current: rows,
                engineCatalogTotal: boardCatalogTotal,
                installedCatalogTotal: installedCatalogTotal
            )
        // A sparse range is not evidence that any contiguous prefix has been loaded.
        boardRowsLoaded = windowed ? 0 : requestedRows
        homeCatalogueIndex = nil
        homeCatalogueOwner = nil
        homeCatalogueWindowActive = windowed
        boardPageInFlight = false
        boardRowPageInFlight = [:]   // catalogs reload from page 1, so engine indices reset (#95)
        boardRowExhausted = []
        deferredBoardRowPages = [:]; deferredBoardRangeDepth = nil
        guard dispatch(action: ["action": "Load",
                                "args": ["model": "CatalogsWithExtra",
                                         "args": ["type": NSNull(), "extra": []]]],
                       field: "board") else { return }
        if windowed {
            // Load synchronously publishes request identities, with no title payloads yet.
            // Select from this exact plan, never from the previous viewer or an add-on count.
            guard let board = decode(CoreBoardState.self, field: "board") else { return }
            let index = HomeCatalogueIndex(board: board, planning: true, disabled: ProfileStore.activeDisabledAddons())
            let gated = HomeCatalogueStore.shared.owner == nil || HomeRailPreferences.shared.isHidden(.addonCatalogs)
            let request = gated ? nil : homeDemand(index).range
            // An empty tail settles the synthetic Load placeholders without reading a single
            // catalogue when all rows are hidden or inside unopened folders.
            dispatchHomeCatalogueRange(request ?? index.count...index.count)
            if boardPageInFlight {
                homeCatalogueIndex = index
                homeCatalogueOwner = HomeCatalogueStore.shared.planningOwner
            }
            return
        }
        boardPageInFlight = dispatch(action: ["action": "CatalogsWithExtra",
            "args": ["action": "LoadRange", "args": ["start": 0, "end": requestedRows]]], field: "board")
        if boardPageInFlight { homeCatalogueOwner = HomeCatalogueStore.shared.planningOwner }
    }

    /// How wide a board window (catalog-row count) has been requested so far; grows as the user scrolls
    /// the Home page to the bottom. The board paginates by ROWS (whole catalogs / rails), not by items.
    private var boardRowsLoaded = 30
    /// Set while a wider board load is dispatched, cleared when `board` re-emits, so a burst of last-row
    /// onAppear events can't fire duplicate loads (mirrors `discoverPageInFlight`).
    private var boardPageInFlight = false

    /// Per-row ITEM pagination for the Home board (#95: a Home catalog row was capped at its first page,
    /// e.g. MyTraktSync stuck at ~20 while it scrolls forever on official Stremio). The board only ever
    /// range-loaded whole ROWS; the engine's `CatalogsWithExtra.LoadNextPage(index)` appends the next page
    /// to ONE catalog, which we drive per row on horizontal scroll. Keyed by the engine catalog index
    /// (stable across LoadNextPage + board widening; carried on `CoreBoardRow.engineIndex`). Both maps are
    /// touched only on the main queue (mirrors `boardPageInFlight`).
    private var boardRowPageInFlight: [Int: CoreBoardPageRequest] = [:] // counts at dispatch, not at callback time
    private var boardRowExhausted: Set<Int> = []          // engine indices whose last settled load added nothing
    private var deferredBoardRowPages: [Int: String] = [:]
    private var deferredBoardRangeDepth: Int?

    /// True while the requested range has not covered the engine's raw catalog count. The visible
    /// `boardRows` count is intentionally irrelevant: hidden, disabled, empty, and failed rows are
    /// filtered out but still occupy engine board indices.
    @MainActor
    var boardHasNextPage: Bool {
        HomeCatalogLoadPolicy.hasNextPage(
            loaded: boardRowsLoaded,
            engineCatalogTotal: boardCatalogTotal
        )
    }

    /// Load the next page of Home catalogs (the vertical infinite scroll). Re-dispatches a wider LoadRange
    /// so more catalog rows hydrate; no-op at the end or while a page is already in flight. Without this
    /// Home was permanently capped at its first 30 catalogs.
    @MainActor
    func loadBoardNextPage(step: Int = 30) {
        guard boardHasNextPage, !boardPageInFlight, !usesHomeCatalogueWindow else { return }
        widenBoardRange(to: boardRowsLoaded + step)
    }

    private var homeCatalogueIndex: HomeCatalogueIndex? {
        didSet { homeReleaseBoard = nil }
    }
    private var homeReleaseBoard: NativeHomeReleaseBoard?

    /// A range request or an admitted plan does not prove who published the retained cards.
    @MainActor var currentHomeReleaseBoard: HomeReleaseBoard? {
        guard homeCatalogueAdmitted, let publication = homeReleaseBoard,
              let target = captureNativeAcceptedNavigationTarget(),
              target.navigation.owner.facade.sourceID == publication.sourceID,
              target.receipt.owner.accountGeneration == publication.accountGeneration,
              target.receipt.owner.profileID == publication.profileID,
              target.receipt.owner.profileGeneration == publication.profileGeneration,
              target.receipt.registry.generation == publication.registryGeneration else { return nil }
        return publication.board
    }
    private var homeCatalogueOwner: HomeCatalogueStore.Owner?
    private var homeCatalogueWindowActive = false

    @MainActor private var usesHomeCatalogueWindow: Bool {
        let store = HomeCatalogueStore.shared
        return store.planningOwner != nil && (store.owner == nil || store.layout.customisesCatalogues || !CatalogPrefsStore.hidden().isEmpty
            || HomeRailPreferences.shared.isHidden(.addonCatalogs))
    }

    @MainActor private func homeDemand(_ index: HomeCatalogueIndex) -> HomeCatalogueDemand {
        let store = HomeCatalogueStore.shared
        return index.demand(layout: store.layout, window: store.window,
                            hidden: CatalogPrefsStore.hidden(), order: CatalogPrefsStore.order())
    }

    @MainActor var homeCatalogueAdmitted: Bool {
        guard let owner = HomeCatalogueStore.shared.owner, owner == homeCatalogueOwner else { return false }
        return boardPageInFlight || homeCatalogueIndex != nil
    }

    @MainActor var homeCatalogueDemand: HomeCatalogueDemand? {
        guard let index = homeCatalogueIndex, homeCatalogueAdmitted, usesHomeCatalogueWindow else { return nil }
        return homeDemand(index)
    }

    @MainActor private func dispatchHomeCatalogueRange(_ range: ClosedRange<Int>) {
        boardPageInFlight = dispatch(action: ["action": "CatalogsWithExtra",
            "args": ["action": "LoadRange", "args": ["start": range.lowerBound, "end": range.upperBound]]],
            field: "board")
    }

    /// A page receipt is also the continuation for its next disjoint run. Never replace
    /// a loading range, a retry or a horizontal page, even on an intermediate publication.
    @MainActor func refreshHomeCatalogueDemand() {
        guard !enginePublicationBlocked, let index = homeCatalogueIndex, !index.loading,
              !boardPageInFlight, boardRowPageInFlight.isEmpty,
              let owner = homeCatalogueOwner, owner == HomeCatalogueStore.shared.owner else { return }
        if usesHomeCatalogueWindow {
            homeCatalogueWindowActive = true
            guard !HomeRailPreferences.shared.isHidden(.addonCatalogs),
                  let range = homeDemand(index).range else { return }
            dispatchHomeCatalogueRange(range)
        } else if homeCatalogueWindowActive {
            homeCatalogueWindowActive = false
            // Reset resumes the ordinary first window. The separate Live and saved legacy
            // order consumers still retain their explicit full-range behaviour.
            if CatalogPrefsStore.order().isEmpty { widenBoardRange(to: 30) }
            else { ensureCatalogOrderRangeLoaded(installedCatalogTotal: 0) }
        }
    }

    /// Every non-restart widening shares the row-page fence, including late order hydration
    /// and the Live tab. Keep an absolute maximum so coalesced requests cannot lose depth.
    @MainActor
    private func widenBoardRange(to needed: Int) {
        guard needed > boardRowsLoaded else { return }
        if !boardRowPageInFlight.isEmpty {
            deferredBoardRangeDepth = max(deferredBoardRangeDepth ?? 0, needed); return
        }
        boardPageInFlight = true
        boardRowsLoaded = needed
        dispatch(action: ["action": "CatalogsWithExtra",
                          "args": ["action": "LoadRange", "args": ["start": 0, "end": boardRowsLoaded]]],
                 field: "board")
    }

    /// A filtered Home row might have no remaining poster to carry its horizontal page trigger.
    @MainActor func canLoadHomeWatchPage(_ row: CoreBoardRow) -> Bool {
        guard let generation = row.pageGeneration, !row.pageFailed,
              !boardRowExhausted.contains(row.engineIndex), !enginePublicationBlocked else { return false }
        return nativeFacade?.canLoadHomeWatchPage(index: row.engineIndex, generation: generation) == true
    }

    /// Keep the settled page receipt when another row is busy. A refresh, owner change or
    /// replacement at the same ordinal invalidates a delayed appearance or retry.
    @MainActor
    func loadBoardRowNextPage(_ row: CoreBoardRow, retry: Bool = false) {
        guard row.pageFailed == retry, let generation = row.pageGeneration else { return }
        loadBoardRowNextPage(engineIndex: row.engineIndex, generation: generation)
    }

    @MainActor
    private func loadBoardRowNextPage(engineIndex: Int, generation: String) {
        guard !boardRowExhausted.contains(engineIndex), boardRowPageInFlight[engineIndex] == nil,
              boardRows.contains(where: { $0.engineIndex == engineIndex && $0.pageGeneration == generation }),
              let board = decode(CoreBoardState.self, field: "board"), board.catalogs.indices.contains(engineIndex),
              board.catalogs[engineIndex].last?.pageGeneration == generation else { return }
        if !boardRowPageInFlight.isEmpty || board.catalogs.joined().contains(where: { $0.content?.isLoading == true }) {
            deferredBoardRowPages[engineIndex] = generation
            return
        }
        guard let nativeFacade, !enginePublicationBlocked else { return }
        switch nativeFacade.dispatchCatalogPage(field: "board", index: engineIndex, expectedGeneration: generation) {
        case .started(let itemCount, let pageCount):
            boardRowPageInFlight[engineIndex] = CoreBoardPageRequest(itemCount: itemCount, pageCount: pageCount,
                                                                     previousGeneration: generation)
        case .busy: deferredBoardRowPages[engineIndex] = generation
        case .exhausted: boardRowExhausted.insert(engineIndex)
        case .rejected: break
        }
    }

    /// Settle exactly one appended page. Only successful pages without new titles exhaust a row.
    @MainActor
    private func reconcileBoardRowPagination(_ board: CoreBoardState?) {
        guard let board else { return }
        for (index, request) in boardRowPageInFlight {
            guard index < board.catalogs.count else { boardRowPageInFlight[index] = nil; continue }
            let pages = board.catalogs[index]
            guard request.acceptsSettlement(pageCount: pages.count,
                                            isLoading: pages.contains(where: { $0.content?.isLoading == true }),
                                            generation: pages.last?.pageGeneration) else { continue }
            let count = pages.compactMap { $0.content?.ready }.flatMap { $0 }.count
            boardRowPageInFlight[index] = nil
            if count <= request.itemCount {
                if case .err = pages.last?.content { continue }
                boardRowExhausted.insert(index)
            }
        }
        guard boardRowPageInFlight.isEmpty, !board.catalogs.joined().contains(where: { $0.content?.isLoading == true }) else { return }
        if let depth = deferredBoardRangeDepth {
            deferredBoardRangeDepth = nil
            if depth > boardRowsLoaded { widenBoardRange(to: depth); return }
        }
        for index in deferredBoardRowPages.keys.sorted() {
            guard let generation = deferredBoardRowPages.removeValue(forKey: index) else { continue }
            loadBoardRowNextPage(engineIndex: index, generation: generation)
            // Exhausted/rejected admissions emit no callback. Drain them now so a later
            // pageable row cannot remain queued forever behind an unsupported catalog.
            if !boardRowPageInFlight.isEmpty || deferredBoardRowPages[index] != nil { break }
        }
    }

    /// Apply a catalog presentation-order change to Home. The stored order only sorts populated rows after
    /// the engine board is decoded; it does not change engine indices. A catalog moved to the top can still
    /// sit at raw index 121, so hydrate the full raw range before rebuilding the visible order. This covers
    /// local moves/grouping and a synced or backup-restored order through `CatalogPreferences`.
    @MainActor
    func catalogOrderDidChange() {
        guard !CatalogPrefsStore.order().isEmpty else {
            rebuildBoardRows()
            return
        }
        let installedCatalogTotal = installedCatalogs(
            includeTombstoned: true,
            includeDisabled: true
        ).count
        ensureCatalogOrderRangeLoaded(installedCatalogTotal: installedCatalogTotal)
        rebuildBoardRows()
    }

    /// Widen, but never restart, the board model. Kept separate so a late ctx hydrate can finish an order
    /// restoration that ran against an interim add-on roster.
    @MainActor
    private func ensureCatalogOrderRangeLoaded(installedCatalogTotal: Int) {
        guard !usesHomeCatalogueWindow else { return }
        let needed = HomeCatalogLoadPolicy.fullLoadDepth(
            current: boardRowsLoaded,
            engineCatalogTotal: boardCatalogTotal,
            installedCatalogTotal: installedCatalogTotal
        )
        widenBoardRange(to: needed)
    }

    /// Ensure the Live tab can see EVERY installed add-on's live catalogs. The Live surface filters the
    /// Home board (`liveBoardRows`), but the board only range-loads its first window of rows and widens
    /// only as Home is scrolled. Add-ons order their tv / channel / live catalogs AFTER their movie and
    /// series catalogs, so a live catalog (e.g. MediaFusion's "Live TV") routinely falls outside the
    /// default 30-row window: the catalog never has its content range-loaded, `buildBoardRows` drops it
    /// (the `items.isEmpty` guard), and the Live tab reads "No Live TV add-ons installed" even though the
    /// add-on is installed and online. Widen the board to cover every catalog the installed add-ons
    /// provide so those rows hydrate wherever they sit. Idempotent: a no-op once the window covers them.
    /// (Engine-lane follow-up: a dedicated typed live-catalog load would avoid hydrating the whole Home
    /// board here, see [[vortx-engine-needs]] #7 IPTV + the source-registry.)
    @MainActor
    func ensureLiveCatalogsLoaded() {
        // RAW count (tombstoned AND per-profile disabled add-ons included): both kinds of catalog
        // still occupy engine board indices, so the widen bound must cover them or trailing live
        // catalogs that sit behind them would never range-load. Rendering is unaffected: the
        // disabled / tombstone filters still apply where rows are built and listed.
        let needed = installedCatalogs(includeTombstoned: true, includeDisabled: true).count
        if boardRows.isEmpty {
            loadBoard(rows: max(needed, 30), forLive: true)
            return
        }
        widenBoardRange(to: needed)
    }

    // MARK: Discover / Library

    /// Load Discover's default catalog (the engine picks the first selectable type).
    @MainActor
    func loadDiscover() {
        resetDiscoverPagination()
        dispatch(action: ["action": "Load", "args": ["model": "CatalogWithFilters", "args": NSNull()]],
                 field: "discover")
    }

    /// Switch Discover's type / catalog / genre, pass the chip's own `request` back verbatim.
    @MainActor
    func selectDiscover(_ request: CoreRequest) {
        guard let requestDict = Self.encodeToDict(request) else { return }
        resetDiscoverPagination()
        dispatch(action: ["action": "Load", "args": ["model": "CatalogWithFilters", "args": ["request": requestDict]]],
                 field: "discover")
    }

    /// Retry only the exact failed selection and offset shown by this button.
    @MainActor
    func retryDiscover(_ snapshot: CoreDiscover) {
        guard snapshot.hasFailedPage, let generation = snapshot.pageGeneration,
              discover?.pageGeneration == generation, let request = snapshot.retryRequest,
              let requestDict = Self.encodeToDict(request) else { return }
        dispatch(action: ["action": "Load", "args": ["model": "CatalogWithFilters",
                          "args": ["request": requestDict, "pageGeneration": generation]]], field: "discover")
    }

    /// The native projection derives the next request from raw page length and fresh typed
    /// identities. A missing cursor after a repeat or an error is already conclusive.
    @MainActor
    var discoverHasNextPage: Bool {
        guard let discover, !discover.isLoadingPage, !discover.hasFailedPage else { return false }
        return discover.selectable.nextPage != nil
    }
    private var discoverPageInFlight = false
    /// Share the last published receipt's immutable copy-on-write value. Encoding a dictionary
    /// can reorder keys between calls, so comparing encoded bytes misses genuine repeats.
    /// Clear this alongside Discover whenever the account or profile changes.
    private var discoverPublishedFingerprint: DiscoverFingerprint?

    /// A card can disappear and reappear after the user has selected a different feed.
    @MainActor
    @discardableResult
    func loadDiscoverNextPage(for snapshot: CoreDiscover) -> Bool {
        guard let generation = snapshot.pageGeneration, discover?.pageGeneration == generation,
              discoverHasNextPage, !discoverPageInFlight else { return false }
        discoverPageInFlight = true
        let started = dispatch(action: ["action": "CatalogWithFilters",
                                        "args": ["action": "LoadNextPage", "pageGeneration": generation]],
                               field: "discover")
        if !started { discoverPageInFlight = false }
        return started
    }

    @MainActor
    private func resetDiscoverPagination() {
        discoverPageInFlight = false
    }

    /// A switch clears our screen after the new owner has already been acknowledged.
    /// Capture before dispatch so a different sort, session or profile invalidates this
    /// receipt. A changed result will arrive normally through the engine callback.
    @MainActor
    private func retainedLibraryRead() -> (VortxNativeCoreFacade.ChangeReceipt, NativeCallbackOrigin)? {
        let target = captureNativeViewerTarget()
        guard case .native(let binding?) = target, let (producer, profile) = nativeViewerBinding(target),
              let origin = nativeInstalledSourceOrigin(producer: producer,
                  installation: nativeFacadeLock.withLock { nativeCallbackGeneration }, credential: binding.credential),
              let receipt = producer.captureHostChange(fields: ["library"]),
              receipt.profileID == profile.uuidString, receipt.accountGeneration == binding.accountGeneration,
              nativeViewerBinding(target)?.0 === producer,
              nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "library") else { return nil }
        return (receipt, origin)
    }

    /// Load the Library (all types, most-recent first). Auto-refreshes on library changes.
    @MainActor
    func loadLibrary() {
        let identity = LibraryLoadIdentity(credential: CredentialScopeRegistry.shared.capture(),
                                           profileID: ProfileStore.shared.activeID,
                                           installation: nativeFacadeLock.withLock { nativeCallbackGeneration })
        // An unchanged result can be silent. Coalesce the same navigation
        // burst only, so a missing receipt can never lock out a later retry.
        let now = ContinuousClock.now
        if let pending = libraryLoadInFlight, pending.owner == identity,
           now - pending.started < .milliseconds(350) { return }
        libraryLoadInFlight = (identity, now)
        let retained = library == nil ? retainedLibraryRead() : nil
        let started = dispatch(action: ["action": "Load",
                                        "args": ["model": "LibraryWithFilters",
                                                 "args": ["request": ["type": NSNull(), "sort": "lastwatched", "page": 1]]]],
                               field: "library")
        guard started else {
            if libraryLoadInFlight?.started == now { libraryLoadInFlight = nil }
            return
        }
        if library == nil, let (receipt, origin) = retained {
            receiveNativeLegacyHostSeed(receipt, origin: origin)
        }
    }

    /// Dispatch `loadLibrary()` and AWAIT the engine populating its `library` field (LibraryWithFilters), so a
    /// caller (the Wave 4 one-time Stremio import) can snapshot the FULL owner library rather than racing the
    /// load. Bounded poll; returns as soon as `library` is non-nil or the timeout elapses. Idempotent: if the
    /// library is already loaded this returns immediately without re-dispatching.
    @MainActor
    func loadLibraryAndAwait(timeout: TimeInterval = 6) async {
        guard !Task.isCancelled else { return }
        if library == nil { loadLibrary() }
        let deadlineNanos = UInt64(timeout * 1_000_000_000)
        let stepNanos: UInt64 = 200_000_000   // 0.2s poll cadence
        var elapsed: UInt64 = 0
        while library == nil, elapsed < deadlineNanos {
            do { try await Task.sleep(nanoseconds: stepNanos) } catch { return }
            elapsed += stepNanos
        }
    }

    /// Switch the Library's type / sort, pass the chip's own `request` back verbatim.
    @MainActor
    func selectLibrary(_ request: CoreLibraryRequest) {
        guard let requestDict = Self.encodeToDict(request) else { return }
        // A changed sort/type is an explicit refresh and must supersede the default request's latch.
        libraryLoadInFlight = nil
        dispatch(action: ["action": "Load", "args": ["model": "LibraryWithFilters", "args": ["request": requestDict]]],
                 field: "library")
    }

    /// The last catalog index this app asks the engine to actually fetch for a search, and the app's own
    /// record of it. The engine's `Load` PLANS one catalog per searchable add-on catalog with no upper
    /// bound, then `LoadRange` decides which of those get requested: `catalogs_update` fetches exactly the
    /// indices where `range.start <= index && index <= range.end` (INCLUSIVE at both ends, so `0...30` is
    /// 31 catalogs) and leaves every later index parked at a nil content, permanently. Nothing ever
    /// revisits them: a later re-plan (ProfileChanged) only reuses a catalog whose page already has a
    /// content, so a nil-content one is simply re-created nil.
    ///
    /// The cap is deliberate. Every requested catalog is one live add-on HTTP request per keystroke-settled
    /// query, so searching a large profile unbounded would fan out to dozens of add-ons at once; widening
    /// it is a product/cost decision, filed separately, NOT something to change while fixing a spinner.
    /// What must hold here is only that the app tells the truth about it: a catalog past this end will
    /// never be fetched, so it is settled-and-skipped, not in flight. Both the dispatch below and the
    /// loading derivation in the `search` field handler read this one constant, so they cannot drift.
    private static let searchLoadRangeEnd = 30

    /// The app's own record of whether a search is currently LOADED in the engine: set when `search`
    /// dispatches its `Load`, cleared when the clear path `Unload`s it. This is the app knowing what it
    /// itself dispatched (a `Load` it has not yet `Unload`ed), NOT a mirror of engine state, so re-issuing
    /// the query off it stays app-initiated and inside the CoreBridge invariant. Read on the engine worker
    /// thread in the `ctx` branch to decide whether a profile/addon change must re-fetch the re-planned
    /// search catalogs; a `Bool` is word-atomic on 64-bit, so the cross-thread read is benign (a stale
    /// read at worst skips one re-dispatch that the next ctx change catches, or fires one harmless no-op
    /// `LoadRange`), matching the file's `playerActive` convention.
    @MainActor
    private var searchLoaded = false
    @MainActor
    private var searchUnloadIssued = false
    @MainActor private var searchPageOptions: [VortxNativeCoreFacade.SearchPageOption] = []
    private let searchPublication = CoreSearchPublicationFence()
    @MainActor private var instantTitles: (token: UUID, items: [CoreMeta])?
    @MainActor private var stationSearch: (token: UUID, viewer: LiveStationAccess, items: [CoreMeta], revision: UUID, registry: UUID)?
    @MainActor private var searchLibrary: (owner: NativeLibraryOwner, revision: UUID)?
    @MainActor private var currentSearchLibrary: Bool {
        if let searchLibrary { return currentLibraryOwner() == searchLibrary.owner }
        return false
    }

    // The Library callback can precede account acknowledgement. Keep its original
    // viewer, then require a matching acknowledged viewer at read time. A provider
    // refresh cannot invalidate saved titles or assign them to a different viewer.
    struct NativeLibraryOwner: Equatable {
        let source, installation, account, selection: UUID
        let profile: String
        let credential: CredentialScopeRegistry.Capture
    }
    private func currentLibraryOwner() -> NativeLibraryOwner? {
        guard let target = captureNativeWatchlistTarget() else { return nil }
        return .init(source: target.facade.sourceID, installation: target.owner.sessionGeneration,
                     account: target.binding.accountGeneration, selection: target.binding.profileGeneration,
                     profile: target.binding.profileID, credential: target.owner.credential)
    }

    /// The compact rails collapse repeated IDs. An explicit refinement needs every
    /// accepted catalogue row, still scoped to the original search and viewer.
    struct TitleSearchRevision: Equatable {
        struct Owner: Equatable {
            let token, registry, settings: UUID
        }
        let owner: Owner
        let page, library: UUID?
    }

    @MainActor func titleSearchRevision(for query: String) -> TitleSearchRevision? {
        guard searchLoaded, !enginePublicationBlocked, SearchHistoryStore.currentViewer() != nil,
              let registry = nativeRegistryBinding?.generation,
              let token = searchPublication.capture(query: query.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        if let stationSearch {
            guard stationSearch.token == token, stationSearch.registry == registry,
                  stationSearch.viewer.isCurrentViewer else { return nil }
        }
        let saved = library != nil && currentSearchLibrary
        return .init(owner: .init(token: token, registry: registry, settings: installedSearchRevision),
                     page: stationSearch?.revision, library: saved ? searchLibrary?.revision : nil)
    }

    @MainActor func titleSearchInputs(for query: String, revision: TitleSearchRevision) -> ([CoreMeta], [CoreCWItem])? {
        guard titleSearchRevision(for: query) == revision else { return nil }
        let membership = LiveStationPrivacy.membership
        let cards = (stationSearch?.items ?? []).excludingUnboundLive(membership)
        let saved = revision.library == nil ? [] : (library?.catalog ?? []).excludingUnboundLive(membership, always: true)
        return (cards, saved)
    }

    private struct SearchQueryEnvelope: Decodable {
        struct Selection: Decodable { let extra: [[String]]? }
        let selected: Selection?
    }

    @Published private(set) var installedSearchRevision = UUID()

    @MainActor
    func installedSearchChoice(for transport: String) -> VortxNativeCoreFacade.SearchChoice? {
        let profiles = ProfileStore.shared
        guard !enginePublicationBlocked, !profiles.needsPicker, profiles.active?.isKids == false,
              !profiles.isAddonDisabledForActive(base: transport),
              let (facade, profile) = nativeViewerBinding(captureNativeViewerTarget()),
              profile == profiles.activeID else { return nil }
        return facade.installedSearchChoice(for: transport)
    }

    @MainActor
    func setInstalledSearch(_ enabled: Bool, type: String, for transport: String,
                            replacing choice: VortxNativeCoreFacade.SearchChoice) -> Bool {
        guard let facade = nativeFacade, installedSearchChoice(for: transport) == choice else { return false }
        let saved = facade.setInstalledSearch(enabled, type: type, for: transport, replacing: choice)
        // Do not replay the last text against a different set of recipients.
        nativeFacadeLock.withLock { nativeSearchRequestScope = nil }
        searchLoaded = false
        searchPageOptions = []
        _ = searchPublication.prepare("")
        stationSearch = nil
        retireTitleSearch()
        searchResults = []
        searchSuggestions = []
        searchIsLoading = false
        installedSearchRevision = UUID()
        return saved
    }

    /// Explicit single-provider searches also retain the original viewer and installation
    /// through delayed title resolution, pagination and response delivery.
    @MainActor
    func captureInstalledSearch(for transport: String) -> (@Sendable (String) -> Bool)? {
        guard let choice = installedSearchChoice(for: transport),
              let reader = captureNativePlaybackReadCapability(captureNativeViewerTarget()) else { return nil }
        let identity = ProfileAddonPreferencesPolicy.identity(transport)
        return { type in
            choice.allows(type) && reader.isCurrent() && !ProfileStore.activeIsKids()
                && !ProfileStore.activeDisabledAddons().contains(identity)
                && reader.facade.installedSearchChoice(for: transport) == choice
        }
    }

    @MainActor
    func captureCinemetaSearch() -> AddonClient.TitleSearchPermit? {
        let base = AddonClient.cinemeta + "/manifest.json"
        guard let permitted = captureInstalledSearch(for: base),
              let addon = addons.first(where: { $0.transportUrl == base }),
              addon.manifest.id == "com.linvo.cinemeta" else { return nil }
        let catalogs = addon.manifest.catalogs.filter { $0.id == "top" && $0.permitsSearch && addon.manifest.offers($0, forSearch: true) }
        return { type, query in
            permitted(type) && catalogs.contains { $0.type == type && $0.accepts(query: query, skip: nil) }
        }
    }

    @MainActor
    private func searchableHomeRows() -> [String: VortxNativeCoreFacade.SearchChoice] {
        let hiddenCatalogs = CatalogPrefsStore.hidden()
        var allowedRows: [String: VortxNativeCoreFacade.SearchChoice] = [:]
        if let nativeFacade, !ProfileStore.shared.needsPicker, let viewer = ProfileStore.shared.active {
            let hidden = Set(ProfileStore.shared.effectiveDisabledAddons(for: viewer))
            for addon in addons {
                guard !hidden.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)),
                      let choice = nativeFacade.installedSearchChoice(for: addon.transportUrl),
                      !choice.explicitOnly else { continue }
                for catalog in addon.manifest.catalogs where choice.allows(catalog.type) {
                    let key = Self.catalogKey(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                    if !hiddenCatalogs.contains(key) { allowedRows[key] = choice }
                }
            }
        }
        return allowedRows
    }

    /// A read during an ordinary sync merge may temporarily lack a playback binding.
    /// Retain the accepted viewer to wait, never to authorize the provider request itself.
    @MainActor private struct SearchReader {
        let target: NativeAcceptedNavigationTarget?
        let credential: CredentialScopeRegistry.Capture
        let profile: UUID
        let epoch: UUID
        let disabled: Set<String>
        let revision: UUID

        init?(_ core: CoreBridge) {
            guard !ProfileStore.shared.needsPicker, let profile = ProfileStore.shared.activeID else { return nil }
            self.profile = profile
            credential = CredentialScopeRegistry.shared.capture()
            epoch = LegacyWatchOwnership.session()
            target = core.captureNativeAcceptedNavigationTarget()
            disabled = ProfileStore.activeDisabledAddons()
            revision = core.installedSearchRevision
        }

        // Local matches recheck each publisher. They may appear before an add-on
        // registry is available and after a settings-only registry replacement.
        var sameViewer: Bool {
            !ProfileStore.shared.needsPicker && ProfileStore.shared.activeID == profile
                && CredentialScopeRegistry.shared.isCurrent(credential)
                && LegacyWatchOwnership.applicationEpochIsCurrent(epoch)
        }

        func isCurrent(in core: CoreBridge) -> Bool {
            guard let target, sameViewer, revision == core.installedSearchRevision,
                  ProfileStore.activeDisabledAddons() == disabled else { return false }
            return core.nativeAcceptedNavigationTargetIsCurrent(target)
        }
    }

    @MainActor private var pendingTitleSearch: Task<Void, Never>?
    @MainActor private var pendingLocalMatches: Task<Void, Never>?
    @MainActor private var searchReader: SearchReader?
    @MainActor private var searchBoardReader: NativeAcceptedNavigationTarget?
    @Published private var titleSearchRetry = false

    @MainActor func needsTitleSearchRetry(for query: String) -> Bool {
        titleSearchRetry && searchPublication.capture(query: query.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    @MainActor
    private func markInterruptedSearch(_ token: UUID) {
        guard searchPublication.accepts(token) else { return }
        searchLoaded = false
        searchPageOptions = []
        stationSearch = nil
        titleSearchRetry = searchPublication.activeQuery != nil
        searchIsLoading = false
        searchSuggestions = []
        if searchReader?.sameViewer == true, let (query, _) = searchPublication.typed {
            let items = localTitleMatches(query)
            instantTitles = items.isEmpty ? nil : (token, items)
            searchResults = items
        } else {
            instantTitles = nil
            searchResults = []
        }
    }

    /// Home or Library may arrive after the first letter, including after a profile switch.
    /// Coalesce the publications from one batch and only project this query's current reader.
    @MainActor private func refreshLocalMatches() {
        guard pendingLocalMatches == nil, let (query, token) = searchPublication.typed, let reader = searchReader else { return }
        pendingLocalMatches = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(75))
            guard !Task.isCancelled, let self else { return }
            self.pendingLocalMatches = nil
            guard self.searchPublication.accepts(token) else { return }
            guard reader.sameViewer,
                  query.count < 2 || self.searchReader?.isCurrent(in: self) == true else {
                self.markInterruptedSearch(token)
                return
            }
            let items = self.localTitleMatches(query)
            guard !items.isEmpty || self.instantTitles != nil else { return }
            self.instantTitles = items.isEmpty ? nil : (token, items)
            let providers = self.stationSearch.flatMap { $0.token == token ? $0.items : nil } ?? []
            self.searchResults = self.displayedTitleMatches(providers, token: token, membership: LiveStationPrivacy.membership)
        }
    }

    @MainActor private func retireTitleSearch() {
        pendingLocalMatches?.cancel()
        pendingLocalMatches = nil
        pendingTitleSearch?.cancel()
        pendingTitleSearch = nil
        instantTitles = nil
        searchReader = nil
        titleSearchRetry = false
    }

    /// Retire the engine's previous search at most once until a new title search Load is accepted.
    /// Query changes still retire the UI immediately; later keystrokes only replace the publication token.
    @MainActor private func unloadSearchIfNeeded() {
        guard !searchUnloadIssued,
              dispatch(action: ["action": "Unload"], field: "search") else { return }
        searchUnloadIssued = true
    }

    /// Respond before debounce using only already published, viewer-owned rows.
    /// Never broaden a provider's search permissions to populate the first letter.
    @MainActor
    private func localTitleMatches(_ query: String) -> [CoreMeta] {
        guard !query.isEmpty, !enginePublicationBlocked,
              !ProfileStore.shared.needsPicker, ProfileStore.shared.active?.isKids == false else { return [] }
        let membership = LiveStationPrivacy.membership
        var matches = LiveTitleMatches(query: query)
        if let searchBoardReader, nativeAcceptedNavigationTargetIsCurrent(searchBoardReader) {
            let allowed = searchableHomeRows()
            var remaining = 4096
            for row in boardRows where remaining > 0 {
                guard let choice = allowed[row.id] else { continue }
                let cards = row.items.prefix(remaining)
                remaining -= cards.count
                for item in cards where choice.allows(item.type) {
                    matches.include(item)
                }
            }
        }
        if let library, currentSearchLibrary {
            for item in Array(library.catalog.prefix(4096)).excludingUnboundLive(membership, always: true) {
                matches.includeSaved(item)
            }
        }
        return matches.items.visibleSearch(membership)
    }

    @MainActor
    private func displayedTitleMatches(_ items: [CoreMeta], token: UUID, membership: LiveStationMembership) -> [CoreMeta] {
        var cards = items
        if let instant = instantTitles, instant.token == token, searchReader?.sameViewer == true {
            cards.append(contentsOf: instant.items)
        }
        let visible = cards.visibleSearch(membership)
        guard let query = searchPublication.activeQuery else { return visible }
        return LiveTitleMatches.ranked(visible, for: query)
    }

    /// Call synchronously when the text changes, before starting a debounce. This retires the old
    /// query immediately; search(_:) still calls it for direct submissions and existing callers.
    @MainActor @discardableResult
    func prepareSearch(_ query: String) -> @MainActor () -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let prepared = searchPublication.prepare(trimmed)
        let reader = trimmed.isEmpty ? nil : SearchReader(self)
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, self.searchPublication.accepts(prepared.token), !ProfileStore.shared.needsPicker else { return false }
            if trimmed.isEmpty || (trimmed.count == 1 && reader?.sameViewer == true)
                || reader?.isCurrent(in: self) == true { return true }
            self.markInterruptedSearch(prepared.token)
            return false
        }
        guard prepared.changed || (!trimmed.isEmpty && searchReader?.isCurrent(in: self) != true) else { return current }
        retireTitleSearch()
        searchReader = reader
        searchLoaded = false
        searchPageOptions = []
        unloadSearchIfNeeded()
        let clear: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.searchPublication.accepts(prepared.token) else { return }
            self.stationSearch = nil
            let items = self.localTitleMatches(trimmed)
            self.instantTitles = items.isEmpty ? nil : (prepared.token, items)
            self.searchResults = items
            self.searchSuggestions = []
            self.searchIsLoading = trimmed.count >= 2
        }
        if Thread.isMainThread { clear() } else { DispatchQueue.main.async(execute: clear) }
        return current
    }

    /// Fetch the planned search catalogs the app actually wants: indices `0...searchLoadRangeEnd`,
    /// inclusive engine-side. Shared by the initial `search()` and the mid-search re-dispatch in the `ctx`
    /// branch so the two can never drift on the range. `catalogs_update` reuses any catalog that already
    /// has content untouched and only issues a fetch for the in-range indices still parked at a nil
    /// content, so a re-dispatch is idempotent: it fills the re-seeded holes without re-loading settled
    /// results.
    @MainActor
    private func loadSearchRange() {
        guard let query = searchPublication.activeQuery,
              let token = searchPublication.capture(query: query) else { return }
        guard searchReader?.isCurrent(in: self) == true,
              dispatch(action: ["action": "CatalogsWithExtra",
                          "args": ["action": "LoadRange",
                                    "args": ["start": 0, "end": Self.searchLoadRangeEnd]]],
                       field: "search") else {
            markInterruptedSearch(token)
            return
        }
    }

    @MainActor
    func searchPages(for query: String) -> [VortxNativeCoreFacade.SearchPageOption] {
        guard searchLoaded, !searchIsLoading, !enginePublicationBlocked, !searchPageOptions.isEmpty,
              searchPublication.activeQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return [] }
        let scope = NativeResourceIntentScope(credential: CredentialScopeRegistry.shared.capture(),
                                              profileID: ProfileStore.shared.activeID)
        guard nativeFacadeLock.withLock({ nativeSearchRequestScope == scope }) else { return [] }
        return searchPageOptions
    }

    @MainActor
    func loadSearchPage(_ option: VortxNativeCoreFacade.SearchPageOption, query: String) {
        guard searchPages(for: query).contains(option), let nativeFacade else { return }
        if case .started = nativeFacade.dispatchCatalogPage(field: "search", index: option.index,
                                                            expectedGeneration: option.generation) {
            searchPageOptions = []
        }
    }

    /// Search across the installed addons (engine `search` field = CatalogsWithExtra with a search
    /// extra). Results land in `searchResults`, flattened and de-duplicated into one grid.
    @MainActor
    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        nativeFacadeLock.withLock {
            nativeSearchRequestScope = .init(credential: CredentialScopeRegistry.shared.capture(), profileID: ProfileStore.shared.activeID)
        }
        prepareSearch(trimmed)
        let token = searchPublication.prepare(trimmed).token
        setSearchLoading(trimmed.count >= 2, token: token)
        guard trimmed.count >= 2 else {
            searchLoaded = false
            // Tell the ENGINE the search is over, not just the UI. Clearing `searchResults` alone left the
            // engine's CatalogsWithExtra holding the last query's full result set for the life of the
            // process, and because it re-announces `search` as changed on every LibraryChanged, that dead
            // result set was re-serialized and re-published on the next library tick: the results the user
            // just cleared reappeared in the grid, in the suggestion titles, and in the genre stats. Unload
            // drops both the selection and the pages engine-side, so the re-announce carries nothing.
            // Mirrors `unloadMeta` / `unloadEnginePlayer`; the `field` scopes it to this model alone.
            self.unloadSearchIfNeeded()
            // The first letter has no remote query. Keep the viewer's instant results.
            if trimmed.isEmpty { searchResults = [] }
            return
        }
        pendingTitleSearch?.cancel()
        pendingTitleSearch = nil
        titleSearchRetry = false
        guard let reader = SearchReader(self) else { markInterruptedSearch(token); return }
        searchReader = reader
        if nativeRegistryBinding != nil {
            startTitleSearch(trimmed, token: token, reader: reader)
            return
        }

        pendingTitleSearch = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.searchPublication.accepts(token) else { return }
                guard reader.isCurrent(in: self) else { break }
                if self.nativeRegistryBinding != nil {
                    self.pendingTitleSearch = nil
                    self.startTitleSearch(trimmed, token: token, reader: reader)
                    return
                }
            }
            guard !Task.isCancelled, let self, self.searchPublication.accepts(token) else { return }
            self.pendingTitleSearch = nil
            self.markInterruptedSearch(token)
        }
    }

    @MainActor
    private func startTitleSearch(_ trimmed: String, token: UUID, reader: SearchReader) {
        guard searchPublication.accepts(token), reader.isCurrent(in: self) else { markInterruptedSearch(token); return }
        searchLoaded = dispatch(action: ["action": "Load",
                                         "args": ["model": "CatalogsWithExtra",
                                                  "args": ["type": NSNull(), "extra": [["search", trimmed]]]]],
                                field: "search")
        if searchLoaded {
            searchUnloadIssued = false
            loadSearchRange()
        }
        else { markInterruptedSearch(token) }
    }

    /// An admitted Load may finish decoding after its LoadRange was refused.
    /// That stale loading frame must never replace the settled retry action.
    @MainActor
    private func acceptsTitleSample(_ token: UUID) -> Bool {
        guard searchLoaded, searchPublication.accepts(token) else { return false }
        guard searchReader?.isCurrent(in: self) == true else { markInterruptedSearch(token); return false }
        return true
    }

    @MainActor
    private func setSearchLoading(_ loading: Bool, token: UUID) {
        if Thread.isMainThread {
            if searchPublication.accepts(token) { searchIsLoading = loading }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.searchPublication.accepts(token) else { return }
                self.searchIsLoading = loading
            }
        }
    }

    /// Load Cinemeta's local-search index and ask it for autocomplete suggestions as the user types.
    @MainActor
    func loadSearchSuggestions() {
        dispatch(action: ["action": "Load", "args": ["model": "LocalSearch"]], field: "local_search")
    }

    @MainActor
    func suggestSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        // The admitted Library is already in the instant grid. Re-reading and
        // projecting the whole account on every keystroke would duplicate it.
        if library != nil, currentSearchLibrary { return }
        dispatch(action: ["action": "Search",
                          "args": ["searchQuery": trimmed, "maxResults": 10]],
                 field: "local_search")
    }

    private static func encodeToDict<T: Encodable>(_ value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return dict
    }

    // MARK: Meta details

    private func metaLoadAction(type: String, id: String,
                                streamType: String?, streamId: String?) -> [String: Any] {
        var args: [String: Any] = [
            "metaPath": ["resource": "meta", "type": type, "id": id, "extra": []],
            "guessStream": true,
        ]
        if let streamType, let streamId {
            args["streamPath"] = [
                "resource": "stream", "type": streamType, "id": streamId, "extra": []
            ]
        } else {
            args["streamPath"] = NSNull()
        }
        return ["action": "Load", "args": ["model": "MetaDetails", "args": args]]
    }

    /// Begin the Apple terminal-finality refresh with an explicit invalidation phase. A resident same-ID
    /// payload is cleared and unloaded first; only a later non-ready invalidation receipt is permitted to
    /// issue this request's exact Load. The returned generation is the only generation whose later terminal
    /// receipt can certify completion for this exact stream request; full-series/finality authority remains
    /// a separate policy decision.

    /// Re-find sources: force a FRESH add-on re-query for this exact title/episode so expired sources are
    /// replaced. Modeled on `beginAppleCWAuthoritativeMetaRefresh` but with an OPTIONAL `streamId` (so
    /// MOVIES re-find, not just episodes) and WITHOUT the Continue-Watching receipt bookkeeping. A plain
    /// re-Load of the same meta is an engine eq_update no-op (zero add-on HTTP), so this clears + Unloads
    /// the resident meta first and only re-dispatches the exact Load on the Unload's nil meta_details
    /// receipt (see the `refindRequest` arm in `scheduleMetaDetailsRepublish`). The source list empties and
    /// repaints to its loading state, then refills as the fresh sources land. Main-actor only (called from
    /// SwiftUI actions), mirroring `beginAppleCWAuthoritativeMetaRefresh`'s synchronous mutation style.

    /// Cancel a pending Apple terminal refresh when ordinary navigation or player teardown takes ownership
    /// of the shared meta slot. A stale polling Task may return harmlessly, but its bridge request must also
    /// be unable to dispatch a late Load into the newer target.

    /// Cancel only the request owned by one player generation. A view replacement can call this after its
    /// successor has already started a same-title refresh, so a mismatched generation must be a no-op and
    /// must not cancel the replacement's pending coalesced republish or exact Load.

    /// Scoped observations for detail recovery. Keeping these behind the bridge preserves the detail
    /// screens' one-read identity contract while still fencing terminal and canonical-ready state to
    /// the engine selection that owns it.
    @MainActor
    func detailMetaResolution(for requestedID: String) -> DetailMetaRecoveryPolicy.Resolution? {
        metaDetails?.metaResolution(for: requestedID)
    }

    /// An empty inline array is not an ordinary stream response. Wait for sibling metadata
    /// before replacing the selection so a late inline link or corrected ID always wins.
    static func emptyInlineMovieID(in details: CoreMetaDetails?) -> String? {
        guard let details, let selected = details.selected, selected.streamPath == nil,
              selected.liveProvider == nil, selected.onDemandProvider == nil,
              selected.metaPath.resource == "meta", selected.metaPath.type == "movie",
              details.streams.isEmpty, let inline = details.metaStreams, !inline.isEmpty else { return nil }
        let id = selected.metaPath.id
        guard !id.isEmpty, !id.hasPrefix("tt"), inline.allSatisfy({
            $0.request.path.resource == "stream" && $0.request.path.type == "movie"
                && $0.request.path.id == id && $0.content?.ready?.isEmpty == true
        }), let movie = details.appleCWTerminalFullMeta(for: id),
           movie.type == "movie", movie.behaviorHints?.hasScheduledVideos != true,
           (movie.videos?.count ?? 0) <= 1 else { return nil }
        // Signal the catalog title even when the last reply supplied a different video ID.
        // The page resolves the stream target from the winning metadata after rechecking ownership.
        return id
    }

    @MainActor func canLoadEmptyInlineMovie(_ id: String) -> Bool {
        guard Self.emptyInlineMovieID(in: metaDetails) == id, !hasNoStreamAddon,
              let intent = ownedMetadataIntent, intent.refresh == nil, let selection = ownedMetadataSelection,
              nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection),
              let value = intent.owner.facade.metadataSnapshot(expected: selection),
              value["selected"]?["metaPath"]?["id"] == .string(id), value["selected"]?["streamPath"] == .null,
              value["streams"] == .array([]), !VortxResourceProjection.hasStreamRows(value),
              value["metaStreams"]?.array?.isEmpty == false else { return false }
        return value["metaItems"]?.array?.allSatisfy { $0["content"]?["type"] != .string("Loading") } == true
    }

    @MainActor
    func canonicalReadyMetaTarget(for requestedID: String) -> (id: String, type: String)? {
        guard let details = metaDetails,
              details.selectedMetaID == requestedID,
              let readyMeta = details.meta,
              case .imdb(let imdb) = DetailMetaRecoveryPolicy.catalogIDShape(readyMeta.id) else {
            return nil
        }
        return (imdb, readyMeta.type)
    }

    /// Load a title's meta + streams. For a series episode, pass the episode's video id as the stream
    /// path so the engine fetches that episode's streams.


    /// Loaded streams grouped by their source addon (for the per-addon filter + source labels).
    ///
    /// TOMBSTONE SUBTRACTION (the streams half of the remove-add-on fix): `refreshAddons` enforces the
    /// durable removal set on the add-on LIST surface, but the streams a deleted add-on had already
    /// loaded into `meta_details` kept SERVING SOURCES here until the next stream load. Subtract any
    /// group whose transport base is tombstoned, mirroring the refreshAddons filter, so a deleted
    /// add-on's sources disappear from every open source list too.
    @MainActor
    func streamGroups() -> [CoreStreamSourceGroup] {
        guard let details = metaDetails else { return [] }
        return admittedStreamGroups(details, streamID: nil)
    }

    @MainActor private func admittedStreamGroups(_ details: CoreMetaDetails, streamID: String?) -> [CoreStreamSourceGroup] {
        guard details.selected?.onDemandProvider == nil else { return [] }
        let groups = assembleStreamGroups(details, streamId: streamID) + indexerGroups(for: details, streamID: streamID)
        guard LiveStationPrivacy.restrictsListings else { return groups }
        if let selected = details.selected, LiveTypes.contains(selected.metaPath.type) || selected.liveProvider != nil {
            guard let provider = selected.liveProvider, LiveTypes.contains(selected.metaPath.type),
                  LiveStationPrivacy.permitsLookup(type: selected.metaPath.type, id: selected.metaPath.id, provider: provider)
            else { return [] }
            return groups.filter { LiveGuideChannel.digest($0.id) == provider }
        }
        guard details.meta?.indicatesLive != true else { return [] }
        let membership = LiveStationPrivacy.membership
        if let metadata = details.meta, let base = details.selectedEpisodeProvider,
           !membership.permitsMetadata(metadata, from: base) { return [] }
        return groups.excludingUnboundLive(membership,
            id: streamID ?? details.selected?.streamPath?.id ?? details.selectedMetaID, titleID: details.selectedMetaID)
    }

    /// Management rows may be waiting for a just-replaced inventory to publish.
    @MainActor private func installedDebridGeneration() -> UUID? {
        guard let profile = ProfileStore.shared.activeID, !ProfileStore.shared.needsPicker,
              let facade = nativeFacade, let registry = facade.viewerBinding,
              registry.profileID == profile.uuidString,
              facade.addonOrderIsCurrent(addonsForManagement.map(\.transportUrl), registry: registry) else { return nil }
        return registry.generation
    }

    /// A playback record carries a digest, never its transport URL. Only an exact live
    /// installation in this account and profile may issue a replacement provider link.
    @MainActor func restoredDebridID(slot: String?, service: DebridService) -> UUID? {
        let credential = CredentialScopeRegistry.shared.capture()
        guard let profile = ProfileStore.shared.activeID, let generation = installedDebridGeneration() else {
            return InstalledDebridAccess.unresolved
        }
        for addon in addonsForManagement where addon.providesStreams || addon.providesMeta {
            let key = InstalledDebridAccess.slot(namespace: credential.namespace, profile: profile,
                                                 transport: addon.transportUrl)
            if slot == key {
                return installedDebridChoice(for: addon.transportUrl, generation: generation)?.id ?? InstalledDebridAccess.unresolved
            }
            // A legacy record has no source proof. Never use it to bypass an explicit restriction.
            if slot == nil, !InstalledDebridAccess.shared.permitsLegacy(key, service: service) {
                return InstalledDebridAccess.unresolved
            }
        }
        return slot == nil ? nil : InstalledDebridAccess.unresolved
    }

    @MainActor func installedDebridChoice(for transport: String) -> InstalledDebridAccess.Selection? {
        guard let generation = installedDebridGeneration() else { return nil }
        return installedDebridChoice(for: transport, generation: generation)
    }

    @MainActor private func installedDebridChoice(for transport: String, generation: UUID) -> InstalledDebridAccess.Selection? {
        let profiles = ProfileStore.shared
        let authority = CredentialScopeRegistry.shared.capture()
        let target = captureNativeViewerTarget()
        guard !profiles.needsPicker, let profile = profiles.activeID, !transport.isEmpty else { return nil }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !profiles.needsPicker, profiles.activeID == profile,
                  !profiles.isAddonDisabledForActive(base: transport),
                  CredentialScopeRegistry.shared.isCurrent(authority),
                  self.nativeViewerTargetIsCurrent(target),
                  self.nativeFacade?.viewerBinding?.generation == generation else { return false }
            return self.addonsForManagement.lazy.filter { $0.transportUrl.utf8.elementsEqual(transport.utf8) }
                .prefix(2).count == 1
        }
        guard current() else { return nil }
        let slot = InstalledDebridAccess.slot(namespace: authority.namespace, profile: profile, transport: transport)
        return InstalledDebridAccess.shared.bind(slot: slot, current: current)
    }

    /// Re-rank already-loaded sources when the account's order changes; never wait for an engine rehydrate.

    /// Shared assembly for both `streamGroups` overloads: walk the meta-embedded stream groups
    /// (`metaStreams`) FIRST, then the stream-resource responses, mirroring the engine's own
    /// `[meta_streams, streams]` concat. This is the #122 fix: add-ons that serve plain HTTP / HLS links
    /// usually embed them in the meta's videos instead of implementing a `stream` resource; the engine
    /// surfaces those under `metaStreams`, which this layer previously never read, so every such add-on
    /// showed zero sources. The disabled-add-on and tombstone guards apply identically to both surfaces.
    /// An add-on that answers via BOTH surfaces merges into ONE group (two same-id groups would collide in
    /// the list's ForEach identity), dropping only EXACT repeats (full Equatable match).
    @MainActor
    private func assembleStreamGroups(_ details: CoreMetaDetails, streamId: String?) -> [CoreStreamSourceGroup] {
        let names = addonNamesByBase()
        let disabledAddons = ProfileStore.activeDisabledAddons()   // per-profile add-on set, hoisted once
        let removed: Set<String> = [] // account/profile membership is already resolved by the kernel
        var groups: [CoreStreamSourceGroup] = []
        var indexByBase: [String: Int] = [:]
        lazy var serviceGeneration = installedDebridGeneration()
        for group in details.allStreamGroups {
            if let streamId, group.request.path.id != streamId { continue }
            guard !disabledAddons.contains(ProfileAddonPreferencesPolicy.identity(group.request.base)) else { continue }
            guard removed.isEmpty || !isTombstonedAddonBase(group.request.base, removed: removed) else { continue }
            guard var streams = group.content?.ready, !streams.isEmpty else { continue }
            if streams.contains(where: { $0.isTorrent || $0.isUsenet }) {
                let proof = serviceGeneration.flatMap {
                    installedDebridChoice(for: group.request.base, generation: $0)?.id
                } ?? InstalledDebridAccess.unresolved
                for i in streams.indices where streams[i].isTorrent || streams[i].isUsenet {
                    streams[i].installedServiceID = proof
                }
            }
            if let i = indexByBase[group.request.base] {
                groups[i] = groups[i].appendingDistinct(streams)
            } else {
                indexByBase[group.request.base] = groups.count
                groups.append(CoreStreamSourceGroup(id: group.request.base,
                                                    addon: names[group.request.base] ?? "Add-on",
                                                    streams: streams))
            }
        }
        return VortXSyncManager.orderedByApplied(groups, url: { $0.id })
    }

    /// Launch once from the metadata publication lifecycle, rather than from a source-list getter.
    /// The identity fences owner, configuration generation, title and episode so a late response can
    /// never bleed into a subsequent title or auto-next episode.

    @MainActor private func indexerGroups(for details: CoreMetaDetails, streamID: String?) -> [CoreStreamSourceGroup] {
        guard details.selected?.liveProvider == nil, details.selected?.onDemandProvider == nil,
              let key = activeNZBIndexerKey, key.owner == NZBIndexerStore.captureScope().identity,
              key.titleID == details.meta?.id,
              key.streamID == (streamID ?? details.selected?.streamPath?.id),
              key.profileID == (ProfileStore.shared.activeID ?? UserProfile.ownerID) else { return [] }
        return nzbIndexerResults[key] ?? []
    }

    /// The published, revisioned configuration already owns these rows. No Keychain read on rank.
    @MainActor func indexerRefusalScope(for titleID: String) -> Data? {
        guard !titleID.isEmpty, let key = activeNZBIndexerKey, key.titleID == titleID,
              nzbIndexerResults[key] != nil, key.owner == NZBIndexerStore.captureScope().identity,
              !ProfileStore.shared.needsPicker, ProfileStore.shared.activeID == key.profileID,
              let viewer = ProfileStore.shared.active, viewer.id == key.profileID, !viewer.isKids else { return nil }
        return key.refusalScope
    }

    /// Snapshot-only contribution to the ordinary settlement contract. This keeps an indexer-only
    /// episode pending until its configured searches have become terminal, rather than treating the
    /// absence of engine add-ons as a completed zero-source result.
    @MainActor private func nzbIndexerProgress(details: CoreMetaDetails, streamID: String?) -> (loaded: Int, total: Int) {
        guard let key = activeNZBIndexerKey,
              key.owner == NZBIndexerStore.captureScope().identity,
              key.titleID == details.meta?.id,
              key.streamID == (streamID ?? details.selected?.streamPath?.id),
              key.profileID == (ProfileStore.shared.activeID ?? UserProfile.ownerID),
              activeNZBIndexerCount > 0 else { return (0, 0) }
        return nzbIndexerTerminal.contains(key) ? (activeNZBIndexerCount, activeNZBIndexerCount) : (0, activeNZBIndexerCount)
    }


    /// Settings writes are synchronous and revisioned. Re-run the normal lifecycle for the resident
    /// title immediately, so an enabled/disabled indexer cannot leave old rows on screen.

    private static func nzbIndexerStream(_ release: NZBIndexerClient.Release, indexerName: String,
                                         scope: Data, provider: Data) -> CoreStream? {
        let object: [String: Any] = ["name": "📰 " + indexerName, "description": release.title,
                                     "nzbUrl": release.enclosureURL.absoluteString,
                                     "behaviorHints": ["filename": release.title]]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        guard var stream = try? JSONDecoder().decode(CoreStream.self, from: data) else { return nil }
        stream.indexerEvidence = UsenetIndexerRefusals.evidence(scope: scope, provider: provider,
                                                               link: release.enclosureURL.absoluteString)
        stream.indexerEvidence?.bytes = release.size.flatMap { $0 > 0 ? $0 : nil }
        return stream
    }

    /// True when a stream group's source add-on (keyed by its transport base URL, which is the
    /// descriptor's transportUrl) is in the durable removal tombstone set. Mirrors the refreshAddons
    /// enforcement (CoreBridge.refreshAddons): PROTECTED add-ons (Cinemeta, Local Files) are never
    /// subtracted, so a malformed web-authored removal of an essential default can hide nothing. A
    /// removable official add-on (YouTube, WatchHub, …) the user deleted IS subtracted, matching the list
    /// and board surfaces (#137).
    @MainActor
    private func isTombstonedAddonBase(_ base: String, removed: Set<String>) -> Bool {
        let key = AddonTombstones.normalize(base)
        guard removed.contains(key) else { return false }
        if let descriptor = addons.first(where: { AddonTombstones.normalize($0.transportUrl) == key }),
           descriptor.isProtected {
            return false
        }
        return true
    }

    /// Stream-addon load progress: `total` = add-ons queried for this title's streams, `loaded` = those
    /// that have finished (returned streams or errored). The engine creates one loadable per stream
    /// add-on up front (all `.loading`), so `total` is stable and the UI can show "Loaded X/Y add-ons"
    /// to tell users whether to keep waiting or whether loading has stalled.
    @MainActor func streamLoadProgress() -> (loaded: Int, total: Int) {
        guard let details = metaDetails else { return (0, 0) }
        // Count the meta-embedded groups too (they land Ready the moment the meta resolves), so a title
        // whose ONLY sources are embedded HTTP/HLS streams settles at loaded == total instead of hanging
        // the UI on the `total == 0` "still loading" state forever.
        let all = details.allStreamGroups
        var loaded = 0
        for group in all {
            switch group.content {
            case .some(.ready), .some(.err): loaded += 1
            default: break   // .loading or nil → not done yet
            }
        }
        let indexer = nzbIndexerProgress(details: details, streamID: nil)
        return (loaded + indexer.loaded, all.count + indexer.total)
    }

    /// Ready stream groups for a specific stream/episode id, matched on the stream request's own
    /// path id. An in-player episode switch uses this so it never grabs the previous episode's
    /// streams that are still loaded in `metaDetails` during the brief window before the new ones
    /// arrive, and so it can RANK across every add-on instead of taking whoever answered first.
    @MainActor
    func streamGroups(forStreamId streamId: String) -> [CoreStreamSourceGroup] {
        guard let details = metaDetails else { return [] }
        return admittedStreamGroups(details, streamID: streamId)
    }

    /// Stream-addon load progress for one stream/episode id (see `streamLoadProgress`).
    @MainActor func streamLoadProgress(forStreamId streamId: String) -> (loaded: Int, total: Int) {
        guard let details = metaDetails else { return (0, 0) }
        var loaded = 0, total = 0
        for group in details.allStreamGroups where group.request.path.id == streamId {
            total += 1
            switch group.content {
            case .some(.ready), .some(.err): loaded += 1
            default: break
            }
        }
        let indexer = nzbIndexerProgress(details: details, streamID: streamId)
        return (loaded + indexer.loaded, total + indexer.total)
    }

    /// Registration-aware raw contributor state for SourceListModel's complete-set receipt. `total == 0`
    /// alone is ambiguous: it is both the brief pre-registration window and the legitimate shape of an
    /// auxiliary-only install. Once the current meta selection is resident, an installed profile with no
    /// stream resource is known inactive; otherwise zero remains pending until registration or the deadline.
    /// A recorded Load for this exact episode that is neither admitted nor retrying, while the resident
    /// selection still names another episode, is `notDispatched`: waiting could only end empty.
    @MainActor
    func streamContributorSettlement(metaId: String, streamId: String?) -> SourceContributorSettlement {
        let progress = streamId.map { streamLoadProgress(forStreamId: $0) } ?? streamLoadProgress()
        let details = metaDetails
        let recorded = metaLoadTargetLock.withLock { (requestedMetaLoadTarget, nativeMetaRequestGeneration) }
        return SourceSettlementPolicy.rawStreamSettlement(
            loaded: progress.loaded, total: progress.total,
            metadataMatchesTitle: details.map { $0.selectedMetaID == metaId || $0.meta?.id == metaId } ?? false,
            providesStreams: addons.contains(where: \.providesStreams),
            pageStreamID: streamId,
            selectedStreamID: details?.selected?.streamPath?.id,
            pageLoadRequested: recorded.0 == MetaLoadTarget(metaID: metaId, streamID: streamId),
            loadInFlight: ownedMetadataLoadIsInFlight(request: recorded.1))
    }

    /// SourceListModel's one recovery for `.notDispatched`: re-issue the page's recorded episode Load through
    /// the same loadMeta primitive the page used. A no-op unless the state is still undispatched for exactly
    /// this metadata and stream id.
    @MainActor
    func reissueUndispatchedMetaLoad(metaId: String, streamId: String) {
        guard streamContributorSettlement(metaId: metaId, streamId: streamId) == .notDispatched,
              let data = metaLoadTargetLock.withLock({ nativeMetaRequestAction }),
              let action = try? JSONDecoder().decode(VortxJSON.self, from: data),
              let args = action["args"]?["args"], args["onDemandProvider"] == nil,
              case .string(let type)? = args["metaPath"]?["type"], args["metaPath"]?["id"] == .string(metaId),
              case .string(let streamType)? = args["streamPath"]?["type"],
              args["streamPath"]?["id"] == .string(streamId) else { return }
        VXProbe.log("engine", "reissue Load MetaDetails -> meta_details cause=undispatched")
        if let choice = args["liveProvider"] {
            guard case .string(let provider) = choice else { return }
            loadMeta(type: type, id: metaId, streamType: streamType, streamId: streamId, liveProvider: provider)
        } else {
            loadMeta(type: type, id: metaId, streamType: streamType, streamId: streamId)
        }
    }

    /// Per-add-on stream-resolution state for the loaded title, read from the RAW engine JSON so it
    /// can expose what `streamGroups()` (ready-only) silently drops: an add-on whose stream request
    /// ERRORED (a fetch failure, timeout, TLS/ATS block, or bad response) otherwise looks identical
    /// to one that simply returned an empty list, so a "no sources" page can never say WHY. This is
    /// the difference that explains "tvOS Lite finds links but iOS doesn't": if iOS gets `Err(Fetch …)`
    /// where Lite gets `Ready`, the network/transport is the culprit, not the add-on set. `EmptyContent`
    /// is reported as a non-error empty (the add-on genuinely had nothing for this title).
    struct StreamAddonState: Identifiable, Equatable {
        let base: String
        let name: String
        let ready: Int          // streams returned
        let loading: Bool       // still in flight
        let error: String?      // non-nil → the add-on's stream request FAILED (not just empty)
        var id: String { base }
    }

    /// Error payloads are not part of CoreLoadable.err or the source epoch. Keep only normalized
    /// presentation from the same admitted metadata buffer, never a separate live state read.
    private struct StreamAddonStatusRow: Equatable, Sendable {
        let request: CoreResourceRequest
        let ready: Int
        let loading: Bool
        let error: String?
    }
    private struct StreamAddonStatusProjection: Equatable, Sendable {
        let selected: CoreMetaSelection?
        let rows: [StreamAddonStatusRow]
    }
    // Status admission/payload/wakeup storage now lives only in MetadataPresentation.

    // The new same-file begin/accept forwarding implementations are in02.

    @MainActor
    func streamAddonStates(forStreamId streamId: String? = nil) -> [StreamAddonState] {
        guard let details = metaDetails, let projection = metadataPresentation.acceptedStatus,
              projection.selected == details.selected else { return [] }
        let names = addonNamesByBase()
        return projection.rows.compactMap { row in
            if let streamId, row.request.path.id != streamId { return nil }
            return StreamAddonState(base: row.request.base, name: names[row.request.base] ?? "Add-on",
                ready: row.ready, loading: row.loading, error: row.error)
        }
    }

    /// Pair raw tags from the captured receipt with its typed rows. Malformed Ready, Err and
    /// unknown tags all decode to .err but have different presentation and loading states.
    private static func streamAddonStatusProjection(value: VortxJSON, details: CoreMetaDetails?) throws -> StreamAddonStatusProjection? {
        guard let details else { return nil }
        guard let groups = value["streams"]?.array, groups.count == details.streams.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Inconsistent metadata status rows"))
        }
        var rows: [StreamAddonStatusRow] = []
        rows.reserveCapacity(groups.count)
        for (raw, decoded) in zip(groups, details.streams) {
            let content = raw["content"]
            let ready: Int, loading: Bool, error: String?
            switch content?["type"]?.stringValue {
            case "Ready":
                let count = decoded.content?.ready?.count
                ready = count ?? 0; loading = false
                error = count == nil ? "Unreadable add-on response" : nil
            case "Err":
                // Preserve the existing Foundation error normalization without bridging the
                // full cumulative response and all healthy providers' streams a second time.
                let payload = try content?["content"].map {
                    try JSONSerialization.jsonObject(with: JSONEncoder().encode($0), options: .fragmentsAllowed)
                }
                ready = 0; loading = false; error = Self.describeResourceError(payload)
            default:
                ready = 0; loading = true; error = nil
            }
            rows.append(.init(request: decoded.request, ready: ready, loading: loading, error: error))
        }
        return .init(selected: details.selected, rows: rows)
    }

    /// Flatten stremio-core's `ResourceError` / `EnvError` JSON into a short human string. Returns nil
    /// for `EmptyContent` (the add-on returned an empty list, not an error). Tagged-enum shapes:
    /// `{"type":"Fetch","content":"…"}`, `{"type":"Env","content":{"type":"Fetch","content":"…"}}`, or a bare string.
    private static func describeResourceError(_ content: Any?) -> String? {
        if let s = content as? String { return s }
        guard let d = content as? [String: Any] else { return "error" }
        if d["type"] == nil, let code = d["code"] as? String {
            // Native resource errors carry only controlled categories and optional HTTP status.
            // Never expose an arbitrary native error string or infer TLS/DNS from "network".
            if code == "empty_resource" { return nil } // Empty metadata is not a provider failure.
            let status = (d["status"] as? NSNumber).flatMap { value -> Int? in
                guard CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue == Double(value.intValue),
                      (100...599).contains(value.intValue) else { return nil }
                return value.intValue
            }
            return VortxResourceGroup.Failure(code: code, status: status).userMessage
        }
        let type = d["type"] as? String
        if type == "EmptyContent" { return nil }   // not an error: the add-on simply had nothing
        if let innerStr = d["content"] as? String { return [type, innerStr].compactMap { $0 }.joined(separator: ": ") }
        if let innerDict = d["content"] as? [String: Any] {
            let parts = [type, innerDict["type"] as? String, innerDict["content"] as? String]
            return parts.compactMap { $0 }.joined(separator: ": ")
        }
        return type ?? "error"
    }

    /// Cache of the addon transportUrl -> name map. Decoding the whole `ctx` JSON to build
    /// it ran on EVERY streamGroups() call, which the DetailView and player source panel hit
    /// per render. Built once, reused, and invalidated on the main actor whenever `ctx`
    /// changes (handleEvent). Main-actor only: addonNamesByBase is called from view code.
    private var addonNamesCache: [String: String]?
    @MainActor
    private func addonNamesByBase() -> [String: String] {
        if let cached = addonNamesCache { return cached }
        guard let ctx = decode(CoreCtx.self, field: "ctx") else { return [:] }
        var map: [String: String] = [:]
        for addon in ctx.profile.addons { map[addon.transportUrl] = addon.manifest.name }
        addonNamesCache = map   // only cache a real result; an empty decode retries next call
        return map
    }

    // MARK: Mark watched / unwatched (updates the library + syncs; markers refresh live)

    /// Mark the whole title (all episodes of a series, or a movie) watched/unwatched.
    @MainActor func markWatched(_ isWatched: Bool, expected: LibraryWatchedMutationPolicy.DetailTarget) {
        // Snapshot one resident detail identity before constructing actions. A stale menu closure may
        // outlive a detail replacement; never let it dispatch through whichever meta_details happens
        // to be resident now.
        guard let residentMeta = metaDetails?.meta,
              LibraryWatchedMutationPolicy.residentMatches(expected, residentID: residentMeta.id,
                                                           residentType: residentMeta.type) else { return }
        if usesNativeProfileState {
            if EpisodePlaybackIdentity.usesSeriesLifecycle(type: residentMeta.type) {
                let videoIDs = (residentMeta.videos ?? []).map(\.id).filter { !$0.isEmpty }
                guard !videoIDs.isEmpty else { return }
                nativeWatchedInventoryIntent(id: residentMeta.id, videoIDs: videoIDs, name: residentMeta.name,
                                             type: residentMeta.type, poster: residentMeta.poster, watched: isWatched)
                return
            }
            nativeWatchedIntent(id: residentMeta.id, name: residentMeta.name, type: residentMeta.type, poster: residentMeta.poster, watched: isWatched)
            return
        }
        switch LibraryWatchedMutationPolicy.route(usesEngineHistory: ProfileStore.shared.activeUsesEngineHistory) {
        case .profileOverlay:
            // Keep this local to the active overlay. Missing detail context must remain a no-op,
            // never a fallthrough write into the account library.
            let ids = (residentMeta.videos ?? []).map(\.id)
            ProfileStore.shared.setWatched(isWatched, metaId: residentMeta.id,
                                           videoIds: ids.isEmpty ? [residentMeta.id] : ids,
                                           name: residentMeta.name, type: residentMeta.type, poster: residentMeta.poster)
            return
        case .engineAccount:
            break
        }
        guard !logoutAccountMutationPending else { return }
        // `MarkAsWatched` changes only the library item's aggregate watched state. Episode ticks
        // come from the separate per-video watched bitfield, so BOTH directions must visit every
        // known video. The old true branch sent only the aggregate action, making a whole-series
        // mark look like a silent no-op on the detail page.
        let videos = (residentMeta.videos ?? []).map {
            LibraryWatchedMutationPolicy.Video(id: $0.id, season: $0.season, episode: $0.episode)
        }
        if !isWatched {
            pendingEpisodeWatched = pendingEpisodeWatched.filter { $0.value.meta.libraryId != expected.id }
        }
        var acceptedIntentIDs: [String] = []
        for action in LibraryWatchedMutationPolicy.wholeTitleActions(videos: videos, isWatched: isWatched) {
            switch action {
            case .video(let video, let watched):
                var payload: [String: Any] = ["id": video.id]
                if let season = video.season { payload["season"] = season }
                if let episode = video.episode { payload["episode"] = episode }
                if dispatchMetaDetails(["action": "MarkVideoAsWatched", "args": [payload, watched]]) {
                    acceptedIntentIDs.append(video.id)
                }
            case .title(let watched):
                if dispatchMetaDetails(["action": "MarkAsWatched", "args": watched]) {
                    acceptedIntentIDs.append(expected.id)
                }
            }
        }
        recordOwnerWatchedIntent(titleID: expected.id, videoIDs: acceptedIntentIDs, watched: isWatched)
    }

    /// Mark every episode of a season watched/unwatched.
    @MainActor func markSeasonWatched(_ season: Int, _ isWatched: Bool,
                           expected: LibraryWatchedMutationPolicy.DetailTarget) {
        guard let residentMeta = metaDetails?.meta,
              LibraryWatchedMutationPolicy.residentMatches(expected, residentID: residentMeta.id,
                                                           residentType: residentMeta.type),
              residentMeta.videos?.contains(where: { $0.season == season }) == true else { return }
        if usesNativeProfileState {
            let videoIDs = (residentMeta.videos ?? []).filter { $0.season == season }.map(\.id).filter { !$0.isEmpty }
            guard !videoIDs.isEmpty else { return }
            nativeWatchedInventoryIntent(id: residentMeta.id, videoIDs: videoIDs, name: residentMeta.name,
                                         type: residentMeta.type, poster: residentMeta.poster, watched: isWatched)
            return
        }
        if overlayMarkWatched(isWatched, videoIds: { meta in
            (meta.videos ?? []).filter { $0.season == season }.map(\.id)
        }) { return }
        guard !logoutAccountMutationPending else { return }
        if !isWatched {
            pendingEpisodeWatched = pendingEpisodeWatched.filter {
                $0.value.meta.libraryId != expected.id || $0.value.meta.season != season
            }
        }
        if dispatchMetaDetails(["action": "MarkSeasonAsWatched", "args": [season, isWatched]]) {
            recordOwnerWatchedIntent(titleID: expected.id,
                                     videoIDs: (residentMeta.videos ?? []).filter { $0.season == season }.map(\.id),
                                     watched: isWatched)
        }
    }

    /// Mark a single episode watched/unwatched. The engine's `Video` only needs `id`.
    @MainActor func markVideoWatched(_ video: CoreVideo, _ isWatched: Bool,
                          expected: LibraryWatchedMutationPolicy.DetailTarget) {
        guard let residentMeta = metaDetails?.meta,
              LibraryWatchedMutationPolicy.residentMatches(expected, residentID: residentMeta.id,
                                                           residentType: residentMeta.type),
              residentMeta.videos?.contains(where: { $0.id == video.id }) == true else { return }
        if usesNativeProfileState {
            nativeWatchedIntent(id: residentMeta.id, videoID: video.id, name: residentMeta.name, type: residentMeta.type, poster: residentMeta.poster, watched: isWatched)
            return
        }
        if overlayMarkWatched(isWatched, videoIds: { _ in [video.id] }) { return }
        guard !logoutAccountMutationPending else { return }
        if !isWatched {
            pendingEpisodeWatched.removeValue(forKey: "\(expected.id)|\(video.id)")
        }
        var payload: [String: Any] = ["id": video.id]
        if let season = video.season { payload["season"] = season }
        if let episode = video.episode { payload["episode"] = episode }
        if dispatchMetaDetails(["action": "MarkVideoAsWatched", "args": [payload, isWatched]]) {
            recordOwnerWatchedIntent(titleID: expected.id, videoIDs: [video.id], watched: isWatched)
        }
    }

    /// Route a detail-page watched toggle into the overlay when the active profile keeps
    /// its own history, so a non-owner profile can never touch the account's library.
    /// Returns false for engine profiles, which then dispatch as before.
    @MainActor private func overlayMarkWatched(_ isWatched: Bool, videoIds: (CoreMetaItem) -> [String]) -> Bool {
        guard !ProfileStore.shared.activeUsesEngineHistory else { return false }
        guard let meta = metaDetails?.meta else { return true }   // no detail context: drop, never mutate the account
        let ids = videoIds(meta)
        ProfileStore.shared.setWatched(isWatched, metaId: meta.id,
                                       videoIds: ids.isEmpty ? [meta.id] : ids,
                                       name: meta.name, type: meta.type, poster: meta.poster)
        return true
    }

    /// Persist only an accepted owner mutation. The resident-detail and playback-target fences at
    /// each caller prove the active profile/account still owns the action; this extra owner check
    /// prevents any delayed callback from writing a secondary profile's account carrier.
    @MainActor private func recordOwnerWatchedIntent(titleID: String, videoIDs: [String], watched: Bool) {
        guard ProfileStore.shared.active?.isOwner == true else { return }
        let changed = OwnerWatchedIntentStore.record(
            titleID: titleID, videoIDs: videoIDs.filter { !$0.isEmpty }, watched: watched)
        guard changed else { return }
        WatchedIndex.shared.ownerIntentsDidChange()
        VortXSyncManager.shared.requestSyncSoon()
    }

    /// Display info for an overlay watch entry when a toggle arrives by bare id (the
    /// Library tab and poster menus). Resolved from whatever state already holds the
    /// title; nil means nothing knows it and the toggle is dropped rather than creating
    /// a nameless Continue Watching card.
    @MainActor private func overlayDisplayInfo(forId id: String,
                                    fallbackPreview: LibraryWatchedMutationPolicy.MetaPreview? = nil) -> (name: String, type: String, poster: String?)? {
        if let meta = metaDetails?.meta, meta.id == id { return (meta.name, meta.type, meta.poster) }
        if let item = continueWatching.first(where: { $0.id == id }) { return (item.name, item.type, item.poster) }
        if let item = library?.catalog.first(where: { $0.id == id }) { return (item.name, item.type, item.poster) }
        // Fall back to the raw catalog preview (board/discover/search), so an overlay profile can
        // mark-watched a title straight from a discover row that isn't in any loaded detail/CW/library
        // state. Without this the toggle was a silent no-op there.
        if let raw = rawMetaPreview(forId: id),
           let name = raw["name"] as? String, let type = raw["type"] as? String {
            return (name, type, raw["poster"] as? String)
        }
        if let fallbackPreview,
           LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
               metaID: id, expectedType: fallbackPreview.type,
               previewID: fallbackPreview.id, previewType: fallbackPreview.type) {
            return (fallbackPreview.name, fallbackPreview.type, fallbackPreview.poster)
        }
        return nil
    }

    /// Id-only watched toggle into the overlay. Without an episode list the id itself is
    /// the marker (exactly how movies are tracked); unwatch clears everything recorded.
    @MainActor private func overlaySetWatchedById(_ id: String, _ isWatched: Bool,
                                       fallbackPreview: LibraryWatchedMutationPolicy.MetaPreview? = nil) {
        if isWatched {
            guard let info = overlayDisplayInfo(forId: id, fallbackPreview: fallbackPreview) else { return }
            ProfileStore.shared.setWatched(true, metaId: id, videoIds: [id],
                                           name: info.name, type: info.type, poster: info.poster)
        } else {
            let recorded = Array(ProfileStore.shared.watchedVideoIds(forMeta: id))
            guard !recorded.isEmpty else { return }
            ProfileStore.shared.setWatched(false, metaId: id, videoIds: recorded,
                                           name: "", type: "", poster: nil)
        }
    }

    /// Called by the player when a title is effectively watched (~end of playback) so the marker
    /// flips live instead of waiting for a library sync. CW launches and refreshes can temporarily
    /// unload meta_details; retain the exact episode mark until matching metadata becomes available.
    @MainActor func markPlaybackWatched(_ meta: PlaybackMeta, target: PlaybackMutationTarget? = nil, sessionToken: String,
                             allowEngineWrite: Bool = true) {
        let target = target ?? PlaybackMutationTarget.capture(core: self)
        guard target.stillOwnsCurrentContext(core: self) else {
            NSLog("[playback] dropped watched callback after profile/account ownership changed")
            return
        }
        if usesNativeProfileState {
            ScrobbleCoordinator.shared.watched(meta, sessionToken: sessionToken)
            guard allowEngineWrite else { return }
            nativeWatchedIntent(id: meta.libraryId, videoID: meta.usesSeriesLifecycle ? meta.videoId : nil,
                                name: meta.name, type: meta.type, poster: meta.poster, watched: true, target: target)
            return
        }
        if let profileID = target.overlayProfileID {
            ProfileStore.shared.markWatched(meta: meta, profileID: profileID)
            return
        }
        guard !logoutAccountMutationPending else { return }
        // Playback has already passed its profile/account target fence above, so this is an accepted
        // owner watch fact even if the engine meta-details action is intentionally deferred.
        recordOwnerWatchedIntent(titleID: meta.libraryId,
                                 videoIDs: [meta.usesSeriesLifecycle ? meta.videoId : meta.libraryId], watched: true)
        // External sync (Trakt/SIMKL): the definitive watch signal fans out from this shared chokepoint
        // (the 90% marker, the EOF path, and manual in-player marks all route here). Additive + fail-soft +
        // gated + once-latched inside the coordinator (owner profile only; a no-op with empty creds). It
        // never touches an engine libraryItem field, honoring the poison invariant.
        ScrobbleCoordinator.shared.watched(meta, sessionToken: sessionToken)
        // Scrobble and overlay-profile state above are keyed by the explicit PlaybackMeta and remain safe even
        // when an episodic engine re-point failed. Only the owner-engine dispatch depends on confirmed Player
        // attribution; callers close this leg rather than suppressing the correct external watched signal.
        guard allowEngineWrite else { return }
        let expected = LibraryWatchedMutationPolicy.DetailTarget(id: meta.libraryId, type: meta.type)
        let residentMatchesPlayback = LibraryWatchedMutationPolicy.residentMatches(
            expected, residentID: metaDetails?.meta?.id, residentType: metaDetails?.meta?.type)
        if meta.usesSeriesLifecycle {
            guard episodeWatchedMetadataMatches(meta) else {
                pendingEpisodeWatched = pendingEpisodeWatched.filter {
                    $0.value.expiresAt > Date() && $0.value.target.stillOwnsCurrentContext(core: self)
                }
                guard pendingEpisodeWatched.count < 32 else { return }
                pendingEpisodeWatched["\(meta.libraryId)|\(meta.videoId)"] = PendingEpisodeWatched(
                    meta: meta, target: target, expiresAt: Date().addingTimeInterval(300))
                VXProbe.log("playback", "episode watched mark deferred until exact metadata is ready")
                return
            }
            var payload: [String: Any] = ["id": meta.videoId]
            if let season = meta.season { payload["season"] = season }
            if let episode = meta.episode { payload["episode"] = episode }
            if dispatchMetaDetails(["action": "MarkVideoAsWatched", "args": [payload, true]]) {
                pendingEpisodeWatched.removeValue(forKey: "\(meta.libraryId)|\(meta.videoId)")
            }
        } else {
            // The MetaDetails action is id-less and would mutate whichever movie is resident after
            // navigation. The Ctx action below remains safely keyed by the captured library id.
            if residentMatchesPlayback {
                dispatchMetaDetails(["action": "MarkAsWatched", "args": true])
            } else {
                NSLog("[playback] dropped stale movie detail watched callback id=%@", meta.libraryId)
            }
            // Belt-and-suspenders: MarkAsWatched routes through the meta_details model, which is a silent
            // no-op if meta_details isn't currently loaded for this movie (CW direct-resume from Home, or
            // after the user navigated away mid-playback). Also mark the library item directly via Ctx (by
            // id, no meta_details dependency) so a finished movie reliably leaves Continue Watching.
            dispatchCtx(["action": "LibraryItemMarkAsWatched", "args": ["id": meta.libraryId, "is_watched": true]])
        }
    }

    /// Called only on main after a real metadata publication. Alias-aware navigation matching still
    /// requires the exact selected request and episode; an unrelated detail can never consume this queue.

    @MainActor private func episodeWatchedMetadataMatches(_ meta: PlaybackMeta) -> Bool {
        LibraryWatchedMutationPolicy.residentMatches(
            .init(id: meta.libraryId, type: meta.type),
            residentID: metaDetails?.meta?.id, residentType: metaDetails?.meta?.type)
        || metaDetails?.appleCWNavigationMeta(for: meta.libraryId, streamID: meta.videoId) != nil
    }

    /// Owner-only effective detail ticks. Kept out of CoreModels so model decoding has no mutable
    /// account-store dependency; an explicit remote false intent removes stale engine bits here.
    @MainActor func effectiveWatchedVideoIDs(for details: CoreMetaDetails) -> Set<String> {
        let engine = details.watchedIds
        guard ProfileStore.shared.active?.isOwner == true, let titleID = details.meta?.id else { return engine }
        return OwnerWatchedIntentStore.effectiveVideoIDs(forTitle: titleID, engine: engine,
            knownVideoIDs: Set(details.meta?.videos?.map(\.id) ?? []))
    }

    /// Resume position (seconds) from the engine's library item for `meta`, or nil if the engine has
    /// no entry. For a series, the saved offset only counts when the saved video matches the episode
    /// being opened; a mismatch answers 0. (timeOffset is stored in ms.)
    ///
    /// CONTRACT (the account-fallback fix): the engine's answer is trusted only when it is a REAL
    /// position greater than 5 seconds. Anything else (nil: no entry; 0 or near-0: "start fresh",
    /// including the series video_id-mismatch branch) sends the caller to the account fallback
    /// instead. The engine's library copy can lag the account: it hears TimeChanged on a throttle and
    /// a watched/unwatched toggle can leave its video_id stale, while this device's exit save already
    /// put the fresh position on the account, so a bare 0 here is not proof the viewer starts over.
    /// The fallback is episode-safe by construction: account.resumeOffset does its own video_id match
    /// and returns 0 for a different episode, so the wrong-episode resume that the old "trust the
    /// engine's 0" rule guarded against cannot come back through it.
    ///
    /// PLANNED ARBITER: a later change makes engineResumeSeconds the single decision point, returning
    /// nil to mean "consult the account fallback" and 0 to mean "genuinely start fresh". Once that
    /// lands, the caller reverts to trusting any non-nil answer.
    @MainActor func engineResumeSeconds(for meta: PlaybackMeta) -> Double? {
        if usesNativeProfileState { return cachedNativeResumeSeconds(for: meta) }
        // Overlay (non-owner) profile: the engine library item belongs to the owner account, so its saved
        // resume position is not this profile's. Decline here so the caller falls back to account.resumeOffset,
        // which reads the active overlay profile's own history. Mirrors the activeUsesEngineHistory guard used
        // throughout this file (markPlaybackWatched, removeFromLibrary, setLibraryItemWatched, finishedWatching).
        guard ProfileStore.shared.activeUsesEngineHistory else { return nil }
        guard let item = metaDetails?.libraryItem else { return vortxOwnedResumeSeconds(for: meta) }
        if EpisodePlaybackIdentity.savedResumeTargetsDifferentEpisode(
            usesSeriesLifecycle: meta.usesSeriesLifecycle,
            savedVideoID: item.state.videoId,
            requestedVideoID: meta.videoId
        ) {
            return vortxOwnedResumeSeconds(for: meta) ?? 0
        }
        // The by-id resolver carries the causal owner-cache comparison; use it even when this
        // title is currently loaded, so a detail-open stale positive cannot hide newer remote state.
        if let resolved = engineResumeSecondsByLibraryId(for: meta) { return resolved }
        // engine reports 0: only fall back to the VortX cache for the BARE re-add signature (timeOffset == 0 AND
        // duration == 0, a recovered item the engine could not be given an offset). A genuine finished / rewound
        // 0 keeps duration > 0 and is REAL, so trust it and never offer a stale resume for a just-finished title.
        if item.state.duration == 0 { return vortxOwnedResumeSeconds(for: meta) ?? 0 }
        return 0
    }

    /// Resume position (seconds) for `meta` read from the engine's LOCAL library bucket BY ID: the currently
    /// loaded meta_details item (matched on id), else the Continue-Watching preview, else the loaded library
    /// catalog. Unlike `engineResumeSeconds` (which reads whatever meta_details currently holds, trusting the
    /// caller to have loaded the right title), this matches on `meta.libraryId`, so it stays correct even when a
    /// DIFFERENT title is loaded, the Continue-Watching direct-resume race where meta_details has not landed yet
    /// and the caller fell through from `engineResumeSeconds`. This is the VortX-owned resume source: the local
    /// bucket is mirrored to doc.vortx.library and re-hydrated on cold devices, so it needs no Stremio session.
    /// Returns nil only when the engine has no entry for this title at all (the caller then decides 0 vs the
    /// opt-in Stremio read). A series entry whose saved episode differs returns 0 (start this episode fresh),
    /// mirroring `engineResumeSeconds`.
    @MainActor
    func engineResumeSecondsByLibraryId(for meta: PlaybackMeta) -> Double? {
        if usesNativeProfileState { return cachedNativeResumeSeconds(for: meta) }
        guard ProfileStore.shared.activeUsesEngineHistory else { return nil }   // overlay: not this profile's item
        // The engine's own library item for this id: the loaded meta, else the published CW, else the RAW preview
        // (which still includes finished movies / mid-series roll-forwards the published CW prunes), else the
        // loaded library catalog.
        var matched: CoreCWItem?
        if let loaded = metaDetails?.libraryItem, loaded.id == meta.libraryId { matched = loaded }
        else if let cw = continueWatching.first(where: { $0.id == meta.libraryId }) { matched = cw }
        else if let preview = decode(CoreCWPreview.self, field: "continue_watching_preview")?
            .items.first(where: { $0.id == meta.libraryId }) { matched = preview }
        else if let lib = library?.catalog.first(where: { $0.id == meta.libraryId }) { matched = lib }
        guard let item = matched else { return vortxOwnedResumeSeconds(for: meta) }   // engine has no entry: cache
        if EpisodePlaybackIdentity.savedResumeTargetsDifferentEpisode(
            usesSeriesLifecycle: meta.usesSeriesLifecycle,
            savedVideoID: item.state.videoId,
            requestedVideoID: meta.videoId
        ) {
            return vortxOwnedResumeSeconds(for: meta) ?? 0
        }
        let engine = max(0, item.state.timeOffset / 1000.0)
        // CROSS-DEVICE CONVERGENCE (owner resume defect): a warm device's engine bucket can hold a STALE
        // positive position older than a peer's playback sitting in the VortX cache. The cache now
        // preserves the row's real lastWatched clock, so when the cached clock is provably NEWER than the
        // engine row's own clock, the cached position wins — including an explicit remote finish-0
        // (t == 0), so a title finished on a peer converges here too. A clock-less engine row cannot prove
        // it is newer, so it is also overridden. Merely having a detail model loaded is not playback:
        // protect actual active playback, explicit local rewind/finish, and episode identity instead.
        if !playerActive, !LocalRewindLog.contains(meta.libraryId),
           let cached = OwnerResumeStore.entry(forId: meta.libraryId), cached.lw > 0 {
            let engineClock = OwnerLibraryPositionPolicy.lastWatchedMillis(item.state.lastWatched)
            // A missing engine clock cannot establish that its positive bucket is newer. Prefer the
            // causally stamped account position unless this is the loaded/live item or an explicitly
            // recorded local rewind/finish.
            if cached.lw > engineClock,
               !EpisodePlaybackIdentity.savedResumeTargetsDifferentEpisode(
                   usesSeriesLifecycle: meta.usesSeriesLifecycle,
                   savedVideoID: cached.v,
                   requestedVideoID: meta.videoId) {
                return max(0, cached.t)   // newer remote position (or explicit zero) beats the stale engine copy
            }
        }
        if engine > 0 { return flooredResumeSeconds(engine: engine, for: meta) }   // freshest local play wins
        // Engine reports 0: only fall back to the VortX cache for the BARE re-add signature (timeOffset == 0 AND
        // duration == 0). A genuine finished / rewound 0 keeps duration > 0 and is REAL, so trust it.
        if item.state.duration == 0 { return vortxOwnedResumeSeconds(for: meta) ?? 0 }
        return 0
    }

    /// The VortX-owned resume offset (seconds) for `meta.libraryId` held in the local owner-resume cache
    /// (`OwnerResumeStore`, populated from `doc.vortx.library` on cold recovery). Consulted ONLY when the
    /// engine's own library bucket has no positive offset for the title: a cold / reinstalled / post-import
    /// device re-adds owner titles at time 0 because stremio-core exposes no action to inject a saved offset,
    /// so this cache is what restores cross-device resume. Series: only when the cached episode matches. Returns
    /// nil (not 0) when there is no positive cached offset, so a genuine "start from 0" is never overridden.
    @MainActor private func vortxOwnedResumeSeconds(for meta: PlaybackMeta) -> Double? {
        guard ProfileStore.shared.activeUsesEngineHistory else { return nil }
        guard let entry = OwnerResumeStore.entry(forId: meta.libraryId), entry.t > 0 else { return nil }
        if EpisodePlaybackIdentity.savedResumeTargetsDifferentEpisode(
            usesSeriesLifecycle: meta.usesSeriesLifecycle,
            savedVideoID: entry.v,
            requestedVideoID: meta.videoId
        ) { return nil }
        return entry.t
    }

    /// Apply the Continue Watching FLOOR to a POSITIVE engine-held resume position.
    ///
    /// With a live Stremio session and "Mirror Continue Watching from Stremio" OFF, the engine's offset may have
    /// been authored by an official Stremio client, so a copy that sits BEHIND VortX's own saved position must
    /// not drag the resume point backwards. Returns the engine value untouched in every other case: mirror ON,
    /// no live Stremio session (the default and every VortX-only device), a locally-finished title, an overlay
    /// profile, or no cached VortX position that is actually ahead. `vortxOwnedResumeSeconds` does the owner
    /// gate and the episode-identity match, so a series never resumes another episode's position through here.
    @MainActor private func flooredResumeSeconds(engine: Double, for meta: PlaybackMeta) -> Double {
        guard !MirrorSettings.stremioMayReplaceContinueWatching(stremioSessionLive: isLoggedIn()),
              !LocalRewindLog.contains(meta.libraryId),
              let owned = vortxOwnedResumeSeconds(for: meta), owned > engine else { return engine }
        return owned
    }

    // MARK: Library / Continue Watching mutations (Ctx actions; CW + library refresh live via events)

    /// Remove a title from the library entirely (the engine sets `removed = true`). The Library tab's
    /// "Remove from Library", and on the legacy engine also the Continue Watching dismiss (Stremio auto-adds
    /// to the library on play, so dismissing there is a library removal). The engine re-emits
    /// `continue_watching_preview` + `library`, so both rails update on their own.
    @MainActor func removeFromLibrary(id: String) {
        if usesNativeProfileState {
            // Native profiles keep the saved Library, Continue Watching and watch history separate, so a
            // Library removal never dismisses Continue Watching (and the reverse, below).
            DiagnosticsLog.log("library", "action=remove_saved surface=menu")
            if library?.catalog.contains(where: { $0.id == id }) == true { dispatchCtx(["action": "RemoveFromLibrary", "args": id]) }
            return
        }
        guard ProfileStore.shared.activeUsesEngineHistory else {
            // Overlay profile: dismissing CW must touch only the profile's private history,
            // never the owner account's library. That path is already tombstone-safe via ProfileStore,
            // so it must NOT enter the account-scoped LibraryTombstones set.
            ProfileStore.shared.removeWatchEntry(metaId: id)
            return
        }
        guard !logoutAccountMutationPending else { return }
        // Record the durable cross-device removal BEFORE the dispatch, the library analogue of
        // uninstallAddon's AddonTombstones.tombstone: vortxSummary pushes the set into
        // doc.vortx.deletedLibrary and SUBTRACTS it from the doc.vortx.library UNION, and syncDown re-folds
        // it on peers, so a title removed here can never be resurrected by a peer's union hydrate or the
        // cold-device library recovery (the Continue-Watching resurrection fix).
        LibraryTombstones.tombstone(id)
        // A removal is authoritative immediately, unlike a possibly paged library response. Evict before the
        // engine's next library/CW event so its time-zero re-add path cannot synthesize the old episode/offset.
        OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(id)])
        dispatchCtx(["action": "RemoveFromLibrary", "args": id])
        // Propagate the removal to your other devices PROMPTLY. A bare background push can be lost if a
        // sideload UPDATE kills the process before the unextended background Task's 2-round-trip push
        // completes (the exact race that resurrected removed titles). Kick an immediate, non-debounced push
        // so the tombstone lands in doc.vortx.deletedLibrary right away, mirroring uninstallAddon.
        Task {
            let ok = await VortXSyncManager.shared.pushThisDevice()
            NSLog("[library] removal of %@ pushed to sync immediately (ok=%@)", id, ok ? "yes" : "no")
        }
    }

    /// Dismiss a title from Continue Watching only. Native profiles record a Continue Watching dismissal
    /// (a later resume or watch revives it) and never delete the saved Library entry. The legacy engine has
    /// no separate rail: its Continue Watching membership is library membership, so it keeps the removal.
    @MainActor func removeFromContinueWatching(id: String) {
        if usesNativeProfileState {
            DiagnosticsLog.log("library", "action=dismiss_continue_watching surface=menu")
            nativeDismissContinueWatching(id: id); return
        }
        guard !logoutAccountMutationPending else { return }
        LastStreamStore.forget([id], profileID: ProfileStore.shared.activeID)
        removeFromLibrary(id: id)
    }

    /// Clear the WHOLE Continue Watching rail durably (Settings > Advanced). Per title this is exactly the
    /// long-press "Remove from Continue Watching" path, so it inherits its cross-device durability: the
    /// OWNER branch tombstones every id (LibraryTombstones) BEFORE the engine dispatch so vortxSummary
    /// subtracts them from the doc.vortx.library union and peers fold the removals, and an overlay profile
    /// touches only its private history via ProfileStore. One immediate push at the end for the whole batch
    /// (not one per title, unlike the single-item path) so the tombstones land promptly without N round
    /// trips. Never "just delete locally": a bare local clear would be resurrected by the next union pull.
    @MainActor func clearContinueWatching() {
        if usesNativeProfileState {
            for item in continueWatching {
                nativeDismissContinueWatching(id: item.id)
            }
            return
        }
        guard ProfileStore.shared.activeUsesEngineHistory else {
            // Overlay profile: CW renders from the profile's private overlay; clear those entries only.
            LastStreamStore.forget(ProfileStore.shared.cwItems.map(\.id), profileID: ProfileStore.shared.activeID)
            for item in ProfileStore.shared.cwItems {
                ProfileStore.shared.removeWatchEntry(metaId: item.id)
            }
            return
        }
        guard !logoutAccountMutationPending else { return }
        let ids = continueWatching.map(\.id)
        guard !ids.isEmpty else { return }
        LastStreamStore.forget(ids, profileID: ProfileStore.shared.activeID)
        for id in ids {
            LibraryTombstones.tombstone(id)
            OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(id)])
            dispatchCtx(["action": "RemoveFromLibrary", "args": id])
        }
        // The engine re-emits continue_watching_preview + library, so the rail empties on its own.
        Task {
            let ok = await VortXSyncManager.shared.pushThisDevice()
            NSLog("[library] cleared Continue Watching (%d titles), pushed to sync (ok=%@)", ids.count, ok ? "yes" : "no")
        }
    }

    /// Mark a library item watched / unwatched by id. `LibraryItemMarkAsWatched` acts on the existing
    /// library entry (no `MetaItemPreview` needed), so it fits the Library tab, where items are library
    /// entries rather than full catalog previews. A no-op if the id isn't in the library.
    @MainActor func setLibraryItemWatched(id: String, _ isWatched: Bool) {
        if usesNativeProfileState {
            guard let item = library?.catalog.first(where: { $0.id == id }) else { return }
            if EpisodePlaybackIdentity.usesSeriesLifecycle(type: item.type) {
                resolveNativeWatchedInventory(id: id, name: item.name, type: item.type, poster: item.poster, watched: isWatched); return
            }
            nativeWatchedIntent(id: id, name: item.name, type: item.type, poster: item.poster, watched: isWatched); return
        }
        guard ProfileStore.shared.activeUsesEngineHistory else {
            overlaySetWatchedById(id, isWatched)   // overlay profile: private history only
            return
        }
        guard !logoutAccountMutationPending else { return }
        if !isWatched {
            pendingEpisodeWatched = pendingEpisodeWatched.filter { $0.value.meta.libraryId != id }
        }
        if dispatchCtx(["action": "LibraryItemMarkAsWatched", "args": ["id": id, "is_watched": isWatched]]) {
            recordOwnerWatchedIntent(titleID: id, videoIDs: [id], watched: isWatched)
        }
    }

    /// Drop finished titles from the Continue Watching list the engine hands us, BEFORE we publish it.
    ///
    /// The engine's `is_in_continue_watching()` is purely `time_offset > 0` with no completion check, so a
    /// title watched to the end, marked watched, or finished on another device and synced down keeps a
    /// non-zero offset and sits in the rail forever. `finishedWatching` (the runtime rewind) only fires from
    /// a local play-to-EOF, so it never catches the marked-watched or watched-elsewhere cases. Filtering
    /// here at the data layer is the single movie backstop that covers all of them for every surface (tvOS Home
    /// and iOS/Mac both render `continueWatching` directly). Series membership is owned by the engine/account
    /// or active overlay profile, so app-side progress never removes a series entry.
    static func pruneFinished(_ items: [CoreCWItem]) -> [CoreCWItem] {
        items.filter {
            EpisodePlaybackIdentity.usesSeriesLifecycle(type: $0.type) || !$0.isFinished
        }
    }

    /// Recompute + publish the owner Continue Watching rail as the engine's own `continue_watching_preview`
    /// UNIONED with owner-library titles the engine currently holds at time 0 whose saved resume offset is
    /// cached in `OwnerResumeStore`.
    ///
    /// A device migrated off Stremio (the default) or cold-installed against a VortX account re-adds its owner
    /// library through `AddToLibrary` at time 0 (stremio-core exposes no action to inject a saved offset), so
    /// the engine's `continue_watching_preview` (membership is purely `time_offset > 0`) comes back EMPTY and
    /// the Home rail hides (#149) even though every resume position is already synced into `OwnerResumeStore`.
    /// Those offsets were previously consulted ONLY at play time (`vortxOwnedResumeSeconds`), never surfaced
    /// into the rail. This paints them from the LOCAL cache immediately, before any per-title Cinemeta re-add
    /// or network round trip settles, which also fixes the #147 "CW slower / flashes then disappears" report.
    ///
    /// Owner-profile only: an overlay profile rides `profiles.cwItems` and ignores this published value, so for
    /// a non-owner profile this stays EXACTLY `pruneFinished(engine preview)` (unchanged behaviour). This
    /// direct owner refresh reads the owner's snapshot; native source callbacks use the separate immutable
    /// worker-decode path and do not enter this helper.
    @MainActor
    func rebuildContinueWatching() {
        rebuildContinueWatching(capturedPublicationToken: capturePublicationToken())
    }

    @MainActor
    private func rebuildContinueWatching(capturedPublicationToken publicationToken: PublicationToken) {
        rebuildContinueWatching(capturedPublicationToken: publicationToken, recordsHistoryReceipt: true)
    }

    @MainActor
    private func rebuildContinueWatching(capturedPublicationToken publicationToken: PublicationToken,
                                         recordsHistoryReceipt: Bool,
                                         capturedCredentialCapture: CredentialScopeRegistry.Capture? = nil) {
        let credentialCapture = capturedCredentialCapture ?? CredentialScopeRegistry.shared.capture()
        continueWatchingRebuildLock.lock()
        continueWatchingRebuildGeneration &+= 1
        let generation = continueWatchingRebuildGeneration
        continueWatchingRebuildLock.unlock()
        // "Mirror Continue Watching from Stremio": with a live Stremio session and the toggle OFF, a
        // Stremio-sourced position must not drag the RAIL backwards either, not just the account doc. Resolved
        // in this owner refresh and applied BEFORE
        // `pruneFinished`, because a title Stremio reports as finished would otherwise be pruned away before
        // the floor could restore VortX's own in-progress position.
        let decodedPreview = decode(CoreCWPreview.self, field: "continue_watching_preview")
        let preview = decodedPreview?.items ?? []
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.continueWatchingRebuildLock.lock()
            let isLatest = generation == self.continueWatchingRebuildGeneration
            self.continueWatchingRebuildLock.unlock()
            guard isLatest,
                  self.publicationStillCurrent(publicationToken),
                  CredentialScopeRegistry.shared.isCurrent(credentialCapture) else { return }
            // The kernel has already selected the live title/episode and applied its tombstones.
            // Legacy owner floors/history unions must not resurrect superseded native rows.
            self.continueWatching = preview.excludingUnboundLive(LiveStationPrivacy.membership)
            if recordsHistoryReceipt, decodedPreview != nil {
                self.recordAcceptedHistoryReceipt(
                    fields: ["continue_watching_preview"],
                    publicationToken: publicationToken,
                    credentialCapture: credentialCapture)
            }
        }
    }

    /// Record an owner-tagged history receipt only after the decoded publication is accepted on main.
    /// The remote binding/local-authority check is deliberately repeated here: an old worker completion
    /// can arrive after the publication epoch is still unchanged but before a newer auth/profile
    /// transition schedules its next work item.
    @MainActor
    private func recordAcceptedHistoryReceipt(
        fields: Set<String>,
        publicationToken: PublicationToken,
        credentialCapture suppliedCredentialCapture: CredentialScopeRegistry.Capture? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let historyFields = fields.intersection(BecauseYouWatchedHistoryPolicy.historyFields)
        let credentialCapture = suppliedCredentialCapture ?? CredentialScopeRegistry.shared.capture()
        guard !historyFields.isEmpty,
              publicationStillCurrent(publicationToken),
              CredentialScopeRegistry.shared.isCurrent(credentialCapture) else { return }
        let owner: BecauseYouWatchedHistoryPolicy.Owner
        if let binding = settledActiveAccountBinding() {
            owner = .init(profileID: binding.profileID, keychainAccount: binding.keychainAccount,
                          uid: binding.uid, generation: binding.generation)
        } else if let localOwner = settledLocalHistoryOwner(credentialCapture: credentialCapture) {
            owner = localOwner
        } else {
            return
        }
        acceptedHistoryReceiptRevision &+= 1
        lastAcceptedHistoryReceipt = .init(
            owner: owner,
            revision: acceptedHistoryReceiptRevision,
            changedFields: historyFields)
        // Initial signed-out device history is an explicit local-owner source.  It is never used after an
        // account -> guest boundary until a new device receipt is established; that boundary is persisted
        // above so an old resident account array cannot be relabelled as guest on relaunch.
        if case .signedOutDevice = credentialCapture.scope,
           !localHistoryDeviceReceiptPending {
            localRecommendationHistoryState = LocalRecommendationHistoryState(
                snapshot: LocalRecommendationHistory(
                    library: library?.catalog ?? [],
                    continueWatching: continueWatching,
                    receipt: lastAcceptedHistoryReceipt!),
                context: nil,
                credentialCapture: credentialCapture,
                publicationToken: publicationToken)
        }
    }

    /// FLOOR each engine Continue Watching item against the VortX-owned position cached in `OwnerResumeStore`.
    ///
    /// A pass-through when `mayReplace` (mirror ON, or no live Stremio session), which is the default path for
    /// every VortX-only / imported-away device, so this changes nothing for them. Owner-profile only; the caller
    /// gates. The decision itself is pure and lives in `MirrorSettings.resolveContinueWatching`.
    static func applyOwnedContinueWatchingFloor(_ items: [CoreCWItem], mayReplace: Bool) -> [CoreCWItem] {
        guard !mayReplace else { return items }
        return items.map { item in
            let owned = OwnerResumeStore.entry(forId: item.id)
            let enginePosition = MirrorSettings.CWPosition(t: item.state.timeOffset / 1000,
                                                          d: item.state.duration / 1000,
                                                          v: item.state.videoId)
            let resolved = MirrorSettings.resolveContinueWatching(
                engine: enginePosition,
                owned: owned.map { MirrorSettings.CWPosition(t: $0.t, d: $0.d, v: $0.v) },
                mayReplace: false,
                locallyRewound: LocalRewindLog.contains(item.id))
            // Unchanged position: hand back the ORIGINAL item so the engine's watched bookkeeping
            // (flaggedWatched / timesWatched, which `pruneFinished` reads) is preserved untouched. Compared
            // against the NORMALIZED engine position, not the raw fields: `CWPosition` folds an empty video id
            // to nil, so comparing raw would read "changed" for every item the engine spells with `""` and
            // would silently strip the watched counters off titles the floor never touched.
            guard resolved != enginePosition else { return item }
            // Floored: the VortX position won, so the title is in progress by VortX's own truth and must not
            // carry the engine's Stremio-sourced watched flags into `pruneFinished`.
            let state = CoreLibState(timeOffset: resolved.t * 1000, duration: resolved.d * 1000, videoId: resolved.v)
            return CoreCWItem(id: item.id, type: item.type, name: item.name, poster: item.poster, state: state,
                              removed: item.removed, temp: item.temp)
        }
    }

    /// Apply a newer peer observation before completion pruning and alias dedupe. Otherwise a warm
    /// device's stale preview wins the rail even though Play correctly uses the peer's newer episode.
    static func applyCausalOwnerContinueWatching(_ items: [CoreCWItem], playerActive: Bool) -> [CoreCWItem] {
        items.compactMap { item in
            guard let cached = OwnerResumeStore.entry(forId: item.id),
                  OwnerLibraryPositionPolicy.preferCachedPosition(
                    engineClock: OwnerLibraryPositionPolicy.lastWatchedMillis(item.state.lastWatched),
                    cachedClock: cached.lw, playerActive: playerActive,
                    locallyRewound: LocalRewindLog.contains(item.id)) else { return item }
            guard cached.t > 0 else { return nil }
            let state = CoreLibState(timeOffset: cached.t * 1000, duration: cached.d * 1000, videoId: cached.v)
            return CoreCWItem(id: item.id, type: item.type, name: item.name, poster: item.poster,
                              state: state, removed: item.removed, temp: item.temp)
        }
    }

    /// Merge the engine's live-offset preview with SYNTHESIZED entries for owner-library titles the engine
    /// holds at time 0 whose saved offset is cached in `OwnerResumeStore`. Engine items come FIRST (they are
    /// authoritative and already recency-sorted) and win any id present in both, so a title is never
    /// double-counted (the engine's live position also wins the resume read, `vortxOwnedResumeSeconds`).
    /// Synthesized items follow in library order (the library's default `lastwatched` sort, so still
    /// recency-leaning) and are pruned of finished titles. Pure + owner-only; the caller gates on
    /// `activeUsesEngineHistory`.
    static func unionOwnerContinueWatching(engine: [CoreCWItem], library: [CoreCWItem], history: [CoreCWItem] = []) -> [CoreCWItem] {
        var synthesized: [CoreCWItem] = []
        for item in library {
            // Real saved titles only: skip removed / temp markers, and skip anything the engine already
            // surfaces with a live offset. Deduplication happens below so aliases as well as exact ids collapse.
            guard !(item.removed ?? false), !(item.temp ?? false) else { continue }
            // Rewind is dispatched asynchronously. Do not resurrect the pre-finish cached offset
            // while waiting for the engine receipt and account cache to catch up.
            guard !LocalRewindLog.contains(item.id) else { continue }
            // Only titles with a positive CACHED offset are resumable; a finished/rewound title caches t == 0
            // (a finish that propagated) and is correctly excluded, so it never resurrects here.
            guard let entry = OwnerResumeStore.entry(forId: item.id), entry.t > 0 else { continue }
            // Overlay the cached offset (seconds -> ms) onto the library item's own display fields. Watched
            // counts are left at 0 (as the overlay-profile builder does): the title HAS a resume position, so
            // it should show unless its own progress is at/past the 0.9 finished ceiling, which pruneFinished
            // below still enforces. The resume video id falls back to the library item's when the cache has
            // none (a movie).
            let overlaid = CoreLibState(timeOffset: entry.t * 1000, duration: entry.d * 1000,
                                        videoId: entry.v ?? item.state.videoId)
            synthesized.append(CoreCWItem(id: item.id, type: item.type, name: item.name,
                                          poster: item.poster, state: overlaid))
        }
        // Engine order is already newest-first and remains authoritative when its clock is not exposed. The
        // played video id supplies the cross-provider alias bridge (for example tmdb display id plus tt…:S:E),
        // so poster rotations never split a title and unrelated same-name titles never meet.
        // History follows the real engine preview but precedes membership-derived synthetic rows.  It is
        // never added to `library`; it only makes a verified unsaved playback resumable on this device.
        return ContinueWatchingDedupe.fold(engine + pruneFinished(history) + pruneFinished(synthesized)) {
            .init(
                id: $0.id,
                type: $0.type,
                aliases: [$0.state.videoId].compactMap { $0 },
                hasValidProgress: $0.state.timeOffset.isFinite && $0.state.timeOffset > 0
                    && $0.state.duration.isFinite && $0.state.duration > 0,
                removed: $0.removed ?? false
            )
        }
    }

    /// Drop a finished movie, or honor an explicit owner/profile finish action, by rewinding its saved
    /// position to zero. Apple terminal series paths do not call this from inferred metadata because
    /// `CoreMetaDetails` has no completeness marker; engine/account state owns genuine final-series removal.
    /// `is_in_continue_watching()` is just `time_offset > 0`, so a movie at its end position would otherwise
    /// linger forever. Rewind keeps the library entry and its new-episode notifications, unlike full removal.
    @MainActor func finishedWatching(libraryId: String, target: PlaybackMutationTarget? = nil) {
        let target = target ?? PlaybackMutationTarget.capture(core: self)
        guard target.stillOwnsCurrentContext(core: self) else {
            NSLog("[playback] dropped finish callback after profile/account ownership changed")
            return
        }
        if usesNativeProfileState { nativeDismissContinueWatching(id: libraryId, target: target); return }
        if let profileID = target.overlayProfileID {
            ProfileStore.shared.finishedWatching(metaId: libraryId, profileID: profileID)
            return
        }
        guard !logoutAccountMutationPending else { return }
        // Stamp the LOCAL rewind before the dispatch. This is the app's single `RewindLibraryItem` site, and a
        // finish is indistinguishable by value from a Stremio rollback (t drops to 0), so the Continue Watching
        // FLOOR would otherwise refuse this device's own finish and pin the title in the rail whenever a Stremio
        // session is live and "Mirror Continue Watching from Stremio" is OFF. `vortxSummary` clears the stamp as
        // soon as the account doc carries the zero, which the immediate push below normally makes the next round.
        LocalRewindLog.stamp(libraryId)
        dispatchCtx(["action": "RewindLibraryItem", "args": libraryId])
        // A rewind is NOT a removal (the library entry stays), so no tombstone applies; but its pushed
        // t/d=0 must survive an imminent sideload-update process kill, or the title comes back with stale
        // pre-finish progress. Kick an immediate best-effort push so the rewound position lands in the
        // account doc right away instead of only on the next unextended background sync.
        Task { _ = await VortXSyncManager.shared.pushThisDevice() }
    }

    /// Whether the open detail page's title is saved to the library proper (present,
    /// not removed, not a temporary watched-marker entry). Drives the Library button.
    @MainActor var detailInLibrary: Bool {
        guard !enginePublicationBlocked, let item = metaDetails?.libraryItem else { return false }
        return item.removed != true && item.temp != true
    }

    /// Add the OPEN detail page's title to the library. Catalog adds round-trip a
    /// `MetaItemPreview` found in a catalog, but a detail page reached from the
    /// Library tab or Continue Watching is in no catalog, so this hands the engine
    /// its own full meta JSON instead (a superset of the preview it expects).
    @MainActor func addDetailToLibrary() {
        if usesNativeProfileState {
            guard let meta = detailMetaPreview() else { return }
            dispatchCtx(["action": "AddToLibrary", "args": meta]); return
        }
        switch LibraryWatchedMutationPolicy.route(usesEngineHistory: ProfileStore.shared.activeUsesEngineHistory) {
        case .profileOverlay:
            // Overlay profile: save to the profile's private overlay, never the account library.
            if let meta = metaDetails?.meta {
                ProfileStore.shared.addLibraryEntry(metaId: meta.id, name: meta.name,
                                                    type: meta.type, poster: meta.poster)
            }
            return
        case .engineAccount:
            break
        }
        guard !logoutAccountMutationPending else { return }
        // External sync (Trakt/SIMKL): mirror a detail-page library ADD only after the owner
        // account mutation gate accepts this operation.
        if let opened = metaDetails?.meta {
            ScrobbleCoordinator.shared.addedToLibrary(
                PlaybackMeta(libraryId: opened.id, videoId: opened.id, type: opened.type,
                             name: opened.name, poster: opened.poster, season: nil, episode: nil))
        }
        guard let meta = detailMetaPreview() else {
            NSLog("[CoreBridge] AddToLibrary found no usable detail meta")
            return
        }
        // An explicit add supersedes any prior removal tombstone for this id, so the freshly-added
        // title is not later suppressed by the recovery skip / union subtract and the next push stops
        // carrying the stale removal. Mirrors installAddon's AddonTombstones.forget on a fresh install.
        if let addedId = meta["id"] as? String {
            if LibraryTombstones.forget(addedId) {
                OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(addedId)], clearingFence: true)
            }
        }
        dispatchCtx(["action": "AddToLibrary", "args": meta])
        NSLog("[CoreBridge] AddToLibrary dispatched for %@", (meta["id"] as? String) ?? "?")
    }

    /// Return the exact ready engine meta for the open detail page when it is still resident. A
    /// `meta_details` event and the SwiftUI detail update are asynchronous, however, so that state
    /// can briefly be unavailable even while `metaDetails` has already rendered the title. The engine's
    /// `MetaItemPreview` accepts id/type/name (optional poster), therefore the decoded detail is a safe
    /// final fallback rather than making a deliberate Library button tap a silent no-op.
    @MainActor private func detailMetaPreview() -> [String: Any]? {
        let selectedID = metaDetails?.meta?.id
        var ready: [LibraryWatchedMutationPolicy.MetaPreview] = []
        if let data = stateData("meta_details"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let metaItems = object["metaItems"] as? [[String: Any]] {
            for entry in metaItems {
                guard let loadable = entry["content"] as? [String: Any],
                      loadable["type"] as? String == "Ready",
                      let meta = loadable["content"] as? [String: Any] else { continue }
                guard let id = meta["id"] as? String,
                      let type = meta["type"] as? String,
                      let name = meta["name"] as? String else { continue }
                ready.append(.init(id: id, type: type, name: name, poster: meta["poster"] as? String,
                                   genres: LibraryGenreFacts.acceptedMetadata(data: try? JSONSerialization.data(withJSONObject: meta), id: id, type: type)))
            }
        }
        let catalog = selectedID.flatMap(rawMetaPreview(forId:)).flatMap(Self.mutationPreview)
        let decoded = metaDetails?.meta.map {
            LibraryWatchedMutationPolicy.MetaPreview(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, genres: LibraryGenreFacts.normalized($0.genres))
        }
        return LibraryWatchedMutationPolicy.detailPreview(
            targetID: selectedID, targetType: metaDetails?.meta?.type, ready: ready, catalog: catalog, decoded: decoded
        )?.dictionary
    }

    private static func mutationPreview(_ raw: [String: Any]) -> LibraryWatchedMutationPolicy.MetaPreview? {
        guard let id = raw["id"] as? String,
              let type = raw["type"] as? String,
              let name = raw["name"] as? String else { return nil }
        return .init(id: id, type: type, name: name, poster: raw["poster"] as? String,
                     genres: LibraryGenreFacts.acceptedMetadata(data: try? JSONSerialization.data(withJSONObject: raw), id: id, type: type))
    }

    /// Remove the open detail-page title from the library, mirroring the removal to each connected external
    /// provider's watchlist FIRST. The shared chokepoint both detail surfaces (iOS + tvOS) call for their
    /// "remove from library" action, so the watchlist mirror stays out of `removeFromLibrary(id:)` itself
    /// (which is also the Continue-Watching dismiss, not a watchlist intent). Fail-soft + gated + a no-op
    /// with empty creds inside the coordinator.
    @MainActor func removeDetailFromLibrary() {
        guard let meta = metaDetails?.meta else { return }
        if ProfileStore.shared.activeUsesEngineHistory, logoutAccountMutationPending { return }
        ScrobbleCoordinator.shared.removedFromLibrary(
            PlaybackMeta(libraryId: meta.id, videoId: meta.id, type: meta.type,
                         name: meta.name, poster: meta.poster, season: nil, episode: nil))
        removeFromLibrary(id: meta.id)
    }

    /// Add a catalog item to the library. Round-trips the engine's own `MetaItemPreview` JSON (found by id
    /// in whichever catalog field holds it) so the shape is exactly what the engine expects back.
    @discardableResult
    @MainActor func addToLibrary(metaId: String, expectedType: String? = nil,
                      fallbackPreview: LibraryWatchedMutationPolicy.MetaPreview? = nil,
                      target: PlaybackMutationTarget? = nil) -> Bool {
        let target = target ?? PlaybackMutationTarget.capture(core: self)
        guard target.stillOwnsCurrentContext(core: self) else { return false }
        if usesNativeProfileState {
            let preview = rawMetaPreview(forId: metaId) ?? fallbackPreview?.dictionary
            guard let preview, LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
                metaID: metaId, expectedType: expectedType, previewID: preview["id"] as? String, previewType: preview["type"] as? String) else { return false }
            return dispatchCtx(["action": "AddToLibrary", "args": preview])
        }
        guard target.overlayProfileID == nil else {
            // Overlay profile: save to the profile's private overlay, never the account library.
            if let info = overlayDisplayInfo(forId: metaId, fallbackPreview: fallbackPreview) {
                ProfileStore.shared.addLibraryEntry(metaId: metaId, name: info.name,
                                                    type: info.type, poster: info.poster)
            }
            return false
        }
        guard !logoutAccountMutationPending else { return false }
        let preview = rawMetaPreview(forId: metaId) ?? fallbackPreview?.dictionary
        guard let preview,
              LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
                metaID: metaId, expectedType: expectedType,
                previewID: preview["id"] as? String, previewType: preview["type"] as? String) else { return false }
        if LibraryTombstones.forget(metaId) {   // only a real removed->present transition resets resume state
            OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(metaId)], clearingFence: true)
        }
        dispatchCtx(["action": "AddToLibrary", "args": preview])
        return true
    }

    /// A deliberate "Add to Library" from a catalog card's menu: the same add as `addToLibrary`, plus the
    /// Trakt/SIMKL watchlist mirror the detail page already does. Auto-add on play keeps calling
    /// `addToLibrary`, so playing a title never edits an external watchlist. A native profile saves through
    /// the acknowledged path, which mirrors only after the checkpoint persisted the add.
    @MainActor func addToLibraryFromMenu(_ card: LibraryWatchedMutationPolicy.MetaPreview) {
        let target = PlaybackMutationTarget.capture(core: self)
        if usesNativeProfileState {
            guard target.stillOwnsCurrentContext(core: self) else { return }
            let resident = rawMetaPreview(forId: card.id).flatMap(Self.mutationPreview) ?? card
            guard LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
                metaID: card.id, expectedType: card.type, previewID: resident.id, previewType: resident.type) else { return }
            Task { @MainActor in
                do {
                    try await self.setNativeLibraryMembership(id: resident.id, type: resident.type, name: resident.name,
                                                              poster: resident.poster, genres: resident.genres, present: true, target: target)
                } catch {
                    DiagnosticsLog.log("library", "action=add_saved surface=menu result=failed")
                }
            }
            return
        }
        guard addToLibrary(metaId: card.id, expectedType: card.type, fallbackPreview: card, target: target) else { return }
        ScrobbleCoordinator.shared.addedToLibrary(
            PlaybackMeta(libraryId: card.id, videoId: card.id, type: card.type,
                         name: card.name, poster: card.poster, season: nil, episode: nil))
    }

    /// A deliberate "Remove from Library" from a Library card's menu: removes the saved title and mirrors the
    /// removal to Trakt/SIMKL watchlists, like the detail page. Dismissing Continue Watching never comes
    /// through here, so it never edits a watchlist.
    @MainActor func removeFromLibraryFromMenu(_ card: LibraryWatchedMutationPolicy.MetaPreview) {
        if usesNativeProfileState {
            guard let saved = library?.catalog.first(where: { $0.id == card.id }) else { return }
            // Watched-only: never saved, so no watchlist was written for it. Record the removal only.
            if saved.previouslyWatched == true { removeFromLibrary(id: saved.id); return }
            let target = PlaybackMutationTarget.capture(core: self)
            DiagnosticsLog.log("library", "action=remove_saved surface=menu")
            Task { @MainActor in
                do {
                    try await self.setNativeLibraryMembership(id: saved.id, type: saved.type, name: saved.name,
                                                              poster: saved.poster, present: false, target: target)
                } catch {
                    DiagnosticsLog.log("library", "action=remove_saved surface=menu result=failed")
                }
            }
            return
        }
        if ProfileStore.shared.activeUsesEngineHistory {
            guard !logoutAccountMutationPending else { return }
            ScrobbleCoordinator.shared.removedFromLibrary(
                PlaybackMeta(libraryId: card.id, videoId: card.id, type: card.type,
                             name: card.name, poster: card.poster, season: nil, episode: nil))
        }
        removeFromLibrary(id: card.id)
    }

    /// Add a fully-formed meta object (e.g. a Cinemeta title resolved from a played magnet/link, #81) to
    /// the library, honouring the per-profile invariant. The dict must be a real catalog meta (a `tt…` /
    /// `tmdb…` id), never a synthetic magnet item, or it poisons official-client account sync.
    @MainActor func addRawMetaToLibrary(_ meta: [String: Any]) {
        guard let id = meta["id"] as? String, !id.isEmpty else { return }
        if usesNativeProfileState { dispatchCtx(["action": "AddToLibrary", "args": meta]); return }
        guard ProfileStore.shared.activeUsesEngineHistory else {
            // Overlay profile: save to the profile's private overlay, never the account library.
            ProfileStore.shared.addLibraryEntry(metaId: id,
                                                name: meta["name"] as? String ?? id,
                                                type: meta["type"] as? String ?? "movie",
                                                poster: meta["poster"] as? String)
            return
        }
        guard !logoutAccountMutationPending else { return }
        if LibraryTombstones.forget(id) {
            OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(id)], clearingFence: true)
        }
        dispatchCtx(["action": "AddToLibrary", "args": meta])
    }

    /// Add a real Cinemeta catalog title to the ACCOUNT (engine) library, used when a dashboard
    /// add-to-library targets the OWNER profile (whose library is the account itself, not a per-profile
    /// overlay), regardless of which profile is active locally. Resolves the full meta (the engine wants
    /// the full object, like addDetailToLibrary) and dispatches it. The id must be a real catalog id.
    ///
    /// Returns `true` only when the meta resolved and the AddToLibrary dispatch was made, so a caller that
    /// records "already added" state (e.g. `LibraryAutoAdd`) can gate on a confirmed add and retry a failed one
    /// on the next play. `@discardableResult` keeps fire-and-forget callers unchanged.
    @MainActor
    @discardableResult
    func addCatalogItemToAccount(id: String, type: String, stampIntent: Bool = true,
                                 target: PlaybackMutationTarget? = nil) async -> Bool {
        let target = target ?? PlaybackMutationTarget.capture(core: self)
        if usesNativeProfileState {
            guard let (facade, profile) = nativeViewerBinding(target),
                  LibraryWatchedMutationPolicy.isCanonicalCatalogID(id),
                  let safeType = LibraryWatchedMutationPolicy.normalizedCatalogType(type),
                  case .native(let binding?) = target, let epoch = binding.accountGeneration,
                  let accepted = try? await facade.addCatalogItem(id: id, type: safeType, profileID: profile.uuidString, allowInsert: stampIntent, expectedAccountGeneration: epoch),
                  nativeViewerBinding(target)?.0 === facade else { return false }
            return accepted
        }
        guard !logoutAccountMutationPending,
              target.stillOwnsAccountContext(core: self),
              let binding = settledActiveAccountBinding(),
              PlaybackMutationOwnershipPolicy.allowsResolverDispatch(target: target, binding: binding) else { return false }
        guard LibraryWatchedMutationPolicy.isCanonicalCatalogID(id),
              let safeType = LibraryWatchedMutationPolicy.normalizedCatalogType(type),
              let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(safeType)/\(id).json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = obj["meta"] as? [String: Any],
              LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
                metaID: id, expectedType: safeType,
                previewID: meta["id"] as? String, previewType: meta["type"] as? String),
              !logoutAccountMutationPending,
              PlaybackMutationOwnershipPolicy.bindingIsCurrent(binding, current: settledActiveAccountBinding()),
              target.stillOwnsAccountContext(core: self) else { return false }
        // An explicit user/dashboard add-to-library targeting the owner stamps the add so it supersedes a prior
        // removal on every device (stampIntent: true, the default). The cold-device library recovery passes
        // stampIntent: false: recovery is a machine re-add of account-owned titles, and stamping an addedAt
        // there could mint a machine timestamp that beats a real removal this device has not folded yet,
        // durably resurrecting a removed title.
        if stampIntent {
            if LibraryTombstones.forget(id) {
                OwnerResumeStore.evict(libraryIDs: [LibraryTombstones.normalize(id)], clearingFence: true)
            }
        }
        dispatchCtx(["action": "AddToLibrary", "args": meta])
        return true
    }

    /// VortX-owned cold recovery is deliberately separate from authenticated Stremio account
    /// mutation. It can operate only while the engine is positively signed out, so it can never
    /// redirect a document recovery into a resident Stremio session.
    @MainActor
    @discardableResult
    func addCatalogItemLocalOnly(id: String, type: String,
                                 credentialCapture: CredentialScopeRegistry.Capture) async -> Bool {
        if usesNativeProfileState { return false } // the authenticated native importer owns cold recovery
        guard !logoutAccountMutationPending, localOnlyRecoveryAllowed(credentialCapture) else { return false }
        guard LibraryWatchedMutationPolicy.isCanonicalCatalogID(id),
              let safeType = LibraryWatchedMutationPolicy.normalizedCatalogType(type),
              let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(safeType)/\(id).json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = obj["meta"] as? [String: Any],
              LibraryWatchedMutationPolicy.canDispatchCatalogAdd(metaID: id, expectedType: safeType,
                                                                  previewID: meta["id"] as? String,
                                                                  previewType: meta["type"] as? String),
              !logoutAccountMutationPending, localOnlyRecoveryAllowed(credentialCapture) else { return false }
        dispatchCtx(["action": "AddToLibrary", "args": meta])
        return true
    }

    @MainActor
    private func localOnlyRecoveryAllowed(_ credentialCapture: CredentialScopeRegistry.Capture) -> Bool {
        let profile = ProfileStore.shared.active
        return PlaybackMutationOwnershipPolicy.allowsLocalOnlyRecovery(
            engineSignedIn: isLoggedIn(), engineUID: currentUID(), switchInFlight: switchInFlight,
            hasPendingBinding: pendingAccountBinding != nil, authMigration: awaitingAuthMigration,
            activeProfileIsOwner: profile?.isOwner == true,
            activeUsesEngineHistory: profile?.usesEngineHistory == true,
            credentialCurrent: CredentialScopeRegistry.shared.isCurrent(credentialCapture))
    }

    /// Mark a catalog item watched / unwatched without opening its detail page first. `MetaItemMarkAsWatched`
    /// creates a temporary library item if one doesn't exist, which is exactly this discover use case.
    @MainActor func setCatalogWatched(metaId: String, _ isWatched: Bool,
                           fallbackPreview: LibraryWatchedMutationPolicy.MetaPreview? = nil) {
        if usesNativeProfileState {
            let preview = rawMetaPreview(forId: metaId) ?? fallbackPreview?.dictionary
            guard let preview, preview["id"] as? String == metaId, let type = preview["type"] as? String,
                  let name = preview["name"] as? String else { return }
            if EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) {
                resolveNativeWatchedInventory(id: metaId, name: name, type: type, poster: preview["poster"] as? String, watched: isWatched); return
            }
            nativeWatchedIntent(id: metaId, name: name, type: type, poster: preview["poster"] as? String, watched: isWatched); return
        }
        guard ProfileStore.shared.activeUsesEngineHistory else {
            overlaySetWatchedById(metaId, isWatched, fallbackPreview: fallbackPreview)   // overlay profile: private history only
            return
        }
        guard !logoutAccountMutationPending else { return }
        let preview = rawMetaPreview(forId: metaId) ?? fallbackPreview?.dictionary
        guard let preview,
              LibraryWatchedMutationPolicy.canDispatchCatalogAdd(
                metaID: metaId, expectedType: fallbackPreview?.type,
                previewID: preview["id"] as? String, previewType: preview["type"] as? String) else { return }
        if dispatchCtx(["action": "MetaItemMarkAsWatched", "args": ["meta_item": preview, "is_watched": isWatched]]) {
            recordOwnerWatchedIntent(titleID: metaId, videoIDs: [metaId], watched: isWatched)
        }
    }

    /// The raw `MetaItemPreview` JSON for a catalog item id, pulled verbatim from whichever catalog field
    /// currently holds it (board / discover / search). `MetaItemPreview` deserializes through a legacy
    /// shape, so we hand the engine back its own serialization rather than reconstruct it.
    @MainActor
    private func rawMetaPreview(forId metaId: String) -> [String: Any]? {
        for field in ["board", "discover", "search"] {
            guard let data = stateData(field),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            if let found = Self.findMetaPreview(in: object, id: metaId) { return found }
        }
        return nil
    }

    /// Depth-first search for a meta preview (`{id, type, name, …}`) with the given id inside an engine
    /// state object: catalog state nests previews under `content` arrays a few levels down.
    private static func findMetaPreview(in node: Any, id: String) -> [String: Any]? {
        if let dict = node as? [String: Any] {
            if dict["id"] as? String == id, dict["type"] is String, dict["name"] is String { return dict }
            for value in dict.values { if let found = findMetaPreview(in: value, id: id) { return found } }
        } else if let array = node as? [Any] {
            for value in array { if let found = findMetaPreview(in: value, id: id) { return found } }
        }
        return nil
    }

    // MARK: - Live playback progress (engine Player)

    /// Read only the current selection's immutable native value. A tap must not
    /// encode and reparse thousands of unrelated rows on the main actor.
    @MainActor private func playerBindingDetails() -> VortxJSON? {
        guard !enginePublicationBlocked, let selection = ownedMetadataSelection else { return nil }
        return nativeFacade?.metadataSnapshot(expected: selection)
    }

    /// Load the engine Player for the picked stream, so it records progress against the right library
    /// item. Built from the raw meta_details JSON (the engine wants back the exact Stream + the stream
    /// and meta requests it gave us). Best-effort: a shape mismatch is a silent no-op, never a crash.
    @discardableResult
    @MainActor
    func loadEnginePlayer(for stream: CoreStream, sourceGroupID: String? = nil) -> Bool {
        guard stream.archive == nil, let object = playerBindingDetails() else { return false }
        let metaItems = object["metaItems"]?.array ?? []
        let metaRequest = (metaItems.first { $0["content"]?["type"] == .string("Ready") } ?? metaItems.first)?["request"]
        let metaPath = metaRequest?["path"], metaType = metaPath?["type"]?.stringValue
        var rawStream: VortxJSON?, streamRequest: VortxJSON?
        var firstReadyStream: VortxJSON?, firstReadyRequest: VortxJSON?
        // A captured explicit origin is authority, not a label or a best-effort hint. Include meta-embedded
        // streams for that instance, but never fall back into a different configured transport.
        let ordinary = object["streams"]?.array ?? []
        let candidates = sourceGroupID == nil ? ordinary : (object["metaStreams"]?.array ?? []) + ordinary
        if let sourceGroupID {
            guard !sourceGroupID.isEmpty, candidates.contains(where: { $0["request"]?["base"] == .string(sourceGroupID) }) else {
                DiagnosticsLog.log("cw", "loadEnginePlayer no-op (selected source origin is no longer current)")
                return false
            }
        }
        func ordinaryRow(_ value: VortxJSON) -> Bool {
            guard case .object(let row) = value else { return false }
            return !CoreStream.declaresArchive(row)
        }
        for group in candidates {
            if let sourceGroupID, group["request"]?["base"] != .string(sourceGroupID) { continue }
            guard group["content"]?["type"] == .string("Ready"),
                  let streams = group["content"]?["content"]?.array else { continue }
            if sourceGroupID == nil, firstReadyStream == nil, let s = streams.first(where: ordinaryRow) {
                firstReadyStream = s
                firstReadyRequest = group["request"]
            }
            let requestPath = group["request"]?["path"]
            let requestVideoID = requestPath?["id"]?.stringValue ?? metaPath?["id"]?.stringValue ?? ""
            let requestType = requestPath?["type"]?.stringValue ?? metaType
            let isEpisode = EpisodePlaybackIdentity.isEpisodicContext(
                type: requestType, season: nil, episode: nil, videoID: requestVideoID
            )
            if let match = streams.first(where: { raw in
                // Reject unrelated candidates with cheap exact fields. Only a full decoded
                // equality check can confirm the clicked row, including its headers and hints.
                if let url = stream.url, raw["url"] != .string(url) { return false }
                if sourceGroupID != nil {
                    if let hash = stream.infoHash, raw["infoHash"] != .string(hash) { return false }
                    if let name = stream.name, raw["name"] != .string(name) { return false }
                    if let nzb = stream.nzbUrl, raw["nzbUrl"] != .string(nzb) { return false }
                    return ordinaryRow(raw) && (try? raw.decode(CoreStream.self)) == stream
                }
                return ordinaryRow(raw) && streamMatches(raw, stream, isEpisode: isEpisode)
            }) {
                rawStream = match; streamRequest = group["request"]; break
            }
        }
        // Fallback: if the EXACT stream wasn't matched (the played URL was proxied to 127.0.0.1, came from
        // the AVPlayer/DV path, or is a reconstructed object), still load the Player with ANY ready stream +
        // this meta's request. The library item + its time_offset key on the META, not the specific stream,
        // so Continue Watching + resume + progress track correctly regardless of which stream object we hand
        // the engine. Without this, a match miss silently skipped the Player load -> no library item -> CW
        // never updated and progress was lost (the "CW stopped working / progress not tracked" report).
        // A torrent is identified by the full (infoHash,fileIdx) pair. Falling back to an arbitrary ready
        // torrent after an exact miss can bind a different episode from the same season pack. Direct sources
        // keep the historical fallback because proxy/reconstruction can legitimately obscure their URL.
        // A3: that wrong-episode risk exists ONLY for an episodic title. A movie has a single video, so an
        // arbitrary ready torrent cannot be the "wrong episode"; skipping the fallback for a movie whose picked
        // source is a torrent-origin debrid link (isTorrent==true, plays via a direct RD URL) just left it with
        // no library item, so CW + progress stopped tracking after a suspend / re-resolve. Gate the skip on the
        // episodic context, not the source type, so a movie always binds while an episode keeps the guard.
        let titleIsEpisode = EpisodePlaybackIdentity.isEpisodicContext(
            type: metaType, season: nil, episode: nil, videoID: metaPath?["id"]?.stringValue ?? ""
        )
        if sourceGroupID == nil, rawStream == nil, !(titleIsEpisode && (stream.isTorrent || stream.isUsenet)) {
            rawStream = firstReadyStream
            streamRequest = firstReadyRequest
        }
        guard let rawStream, let streamRequest, let metaRequest else {
            DiagnosticsLog.log("cw", "loadEnginePlayer no-op (meta_details/stream/metaRequest missing); CW + progress will not track for this item")
            return false
        }
        let selected = VortxJSON.object(["stream": rawStream, "streamRequest": streamRequest,
                                         "metaRequest": metaRequest, "subtitlesPath": .null])
        guard let data = try? JSONEncoder().encode(selected),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return dispatch(action: ["action": "Load", "args": ["model": "Player", "args": payload]], field: "player")
    }

    /// Re-point the engine Player to a KNOWN episode id SYNCHRONOUSLY, without waiting for that episode's
    /// stream add-ons to re-answer into `meta_details`. The plain `loadEnginePlayer(for:)` scrapes the resident
    /// stream groups for the `streamRequest`, so during a binge auto-advance (the next episode's streams have
    /// not landed yet) it either grabs the PREVIOUS episode's request or no-ops on a slow add-on. The engine
    /// keys `TimeChanged`'s video_id off `selected.stream_request.path.id`, so a stale request means every
    /// progress tick and watched mark lands on the wrong episode (or un-advances the one MarkVideoAsWatched just
    /// moved). This overload CONSTRUCTS the stream request from `videoId` (+ the add-on `base` carried from the
    /// preload) and serialises the already-resolved `stream`, so the engine attributes to THIS episode from the
    /// first tick. Native attribution constructs the exact title request as well: unrelated detail/search
    /// work is allowed to replace the resident metadata slot while an isolated binge request is resolving.
    /// Returns true when the Player was dispatched; the caller uses that to set its progress-attribution gate.
    @discardableResult
    @MainActor
    func loadEnginePlayer(for stream: CoreStream, videoId: String, libraryId: String? = nil, base: String?,
                          resolvedURL: URL? = nil, mediaType: String = "series") -> Bool {
        guard stream.archive == nil else { return false }
        if mediaType == "movie", !AppleCWCard.isMovieVideo(videoId, season: nil, episode: nil) { return false }
        // An explicit native installation and title fully determine this episode's
        // requests. The resident detail slot may already belong to another title.
        let object = usesNativeProfileState && base != nil ? nil : playerBindingDetails()
        let metaItems = object?["metaItems"]?.array ?? []
        let metaRequestValue = (metaItems.first { $0["content"]?["type"] == .string("Ready") } ?? metaItems.first)?["request"]
        let residentMetaRequest = metaRequestValue.flatMap { request -> [String: Any]? in
            guard let data = try? JSONEncoder().encode(request) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let residentBase = object?["streams"]?.array?.lazy.compactMap { $0["request"]?["base"]?.stringValue }.first
        guard let binding = EpisodeEngineBindingRequest.build(libraryID: libraryId,
            native: usesNativeProfileState, sourceBase: base,
            residentMetaRequest: residentMetaRequest, residentSourceBase: residentBase,
            mediaType: mediaType, videoID: videoId) else {
            DiagnosticsLog.log("cw", "loadEnginePlayer(videoId:) no-op (exact title request unavailable); engine progress will not re-point")
            return false
        }
        let metaRequest = binding.metaRequest, effectiveBase = binding.sourceBase
        // A stream the engine cannot deserialise (e.g. a usenet/nzb source that only carried name+description,
        // no url / ytId / infoHash / sources / externalUrl) would be dropped engine-side while the caller still
        // opens the attribution gate for videoId (a FALSE re-point confirmation). Degrade to nil exactly like
        // the missing-base path: no-op here, the caller sets enginePlayerVideoId = nil, and the gated writers
        // skip the wrong-episode engine write until the resident-scrape poll re-points.
        // This overload constructs a series episode request. A raw torrent without fileIdx is ambiguous.
        // When native debrid already resolved it, bind the concrete direct URL that will play. Never turn a
        // provider-local file offset into a Stremio torrent selector. A direct stream may legitimately carry
        // infoHash provenance, so only `isTorrent` enters this guard.
        guard let bindingSource = EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: stream.isTorrent,
            fileIdx: stream.fileIdx,
            resolvedURL: resolvedURL?.absoluteString
        ) else {
            DiagnosticsLog.log("cw", "loadEnginePlayer(videoId:) no-op (episode torrent missing fileIdx and resolved URL); engine progress will not re-point")
            return false
        }
        let raw: [String: Any]
        switch bindingSource {
        case .original:
            raw = rawStreamDict(stream)
        case .resolvedDirectURL(let url):
            var direct: [String: Any] = ["url": url]
            if let name = stream.name { direct["name"] = name }
            if let description = stream.description { direct["description"] = description }
            raw = direct
        }
        let hasSource = raw["url"] != nil || raw["ytId"] != nil || raw["infoHash"] != nil
            || raw["sources"] != nil || raw["externalUrl"] != nil
        guard hasSource else {
            DiagnosticsLog.log("cw", "loadEnginePlayer(videoId:) no-op (stream has no source-bearing key); engine progress will not re-point")
            return false
        }
        // extra: [] matches the shape loadMeta dispatches for a stream path (the engine accepts an empty extra).
        let streamRequest: [String: Any] = [
            "base": effectiveBase,
            "path": ["resource": "stream", "type": mediaType, "id": videoId, "extra": []],
        ]
        let selected: [String: Any] = [
            "stream": raw,
            "streamRequest": streamRequest,
            "metaRequest": metaRequest,
            "subtitlesPath": NSNull(),
        ]
        return dispatch(action: ["action": "Load", "args": ["model": "Player", "args": selected]], field: "player")
    }

    /// Serialise a resolved `CoreStream` back to the engine's raw stream shape. `StreamSource` is untagged +
    /// flattened, so the source fields (url / ytId / infoHash / fileIdx / sources / externalUrl) sit at the top
    /// level exactly as they were decoded; re-emitting the same keys round-trips into the engine's `Stream`.
    /// The library item keys on the META, not the specific stream (see `loadEnginePlayer(for:)`), so this only
    /// needs to deserialise as a valid Stream, which any single source field satisfies.
    private func rawStreamDict(_ s: CoreStream) -> [String: Any] {
        var raw: [String: Any] = [:]
        if let url = s.url { raw["url"] = url }
        if let yt = s.ytId { raw["ytId"] = yt }
        if let hash = s.infoHash { raw["infoHash"] = hash }
        if let idx = s.fileIdx { raw["fileIdx"] = idx }
        if let sources = s.sources { raw["sources"] = sources }
        if let ext = s.externalUrl { raw["externalUrl"] = ext }
        if let name = s.name { raw["name"] = name }
        if let desc = s.description { raw["description"] = desc }
        if let nzb = s.nzbUrl { raw["nzbUrl"] = nzb }
        if let nzbs = s.nzbUrls { raw["nzbUrls"] = nzbs }
        if let servers = s.servers { raw["servers"] = servers }
        if let include = s.fileMustInclude { raw["fileMustInclude"] = include }
        return raw
    }

    /// Tear down the engine Player so a stale Player from a previous title cannot absorb the next title's
    /// TimeChanged ticks (downloads, paste-a-link, and direct CW resume play without loading their own
    /// Player). Call ONLY from a player cover's onClose, never a load path. Mirrors `unloadMeta`.
    @MainActor
    func unloadEnginePlayer() {
        dispatch(action: ["action": "Unload"], field: "player")
        // A10-i: reset the probe's player fields at this definitive teardown. They otherwise freeze at their
        // last live values, so the heartbeat kept reporting player=playing for minutes after playback ended.
        VXProbeState.shared.clearPlayer()
    }

    private func streamMatches(_ raw: VortxJSON, _ stream: CoreStream, isEpisode: Bool) -> Bool {
        if let url = stream.url { return raw["url"] == .string(url) }
        if let hash = stream.infoHash {
            guard let rawHash = raw["infoHash"]?.stringValue,
                  rawHash.caseInsensitiveCompare(hash) == .orderedSame else { return false }
            return EpisodePlaybackIdentity.torrentMatches(
                rawInfoHash: rawHash,
                rawFileIdx: try? raw["fileIdx"]?.decode(Int.self),
                selectedInfoHash: hash,
                selectedFileIdx: stream.fileIdx,
                isEpisode: isEpisode
            )
        }
        if stream.isUsenet {
            if let nzb = stream.nzbUrl, raw["nzbUrl"] != .string(nzb) { return false }
            if let nzbs = stream.nzbUrls, raw["nzbUrls"] != .array(nzbs.map(VortxJSON.string)) { return false }
            if let servers = stream.servers, raw["servers"] != .array(servers.map(VortxJSON.string)) { return false }
            if let include = stream.fileMustInclude {
                return raw["fileMustInclude"] == .string(include)
            }
            return true
        }
        if let yt = stream.ytId { return raw["ytId"] == .string(yt) }
        return false
    }

    /// Report the playback position to the engine Player (in ms), so Continue Watching reflects it live.
    func reportProgress(timeSeconds: Double, durationSeconds: Double,
                        target: PlaybackMutationTarget? = nil) {
        let target = target ?? PlaybackMutationTarget.capture(core: self)
        guard target.stillOwnsCurrentContext(core: self) else { return }
        // Overlay profiles never feed the engine Player: it would write their progress into the
        // ACCOUNT library bucket and sync it, which is exactly what profile separation prevents.
        guard target.overlayProfileID == nil else { return }
        guard !logoutAccountMutationPending else { return }
        guard durationSeconds.isFinite, timeSeconds.isFinite, durationSeconds > 0, timeSeconds >= 0,
              durationSeconds * 1000 < Double(Int.max), timeSeconds * 1000 < Double(Int.max) else { return }
        #if os(tvOS)
        let device = "tvOS"
        #else
        let device = "iOS"
        #endif
        let payload: [String: Any] = ["time": Int(timeSeconds * 1000),
                                      "duration": Int(durationSeconds * 1000),
                                      "device": device]
        // Every shipped target uses the native profile store. Do not revive the retired legacy
        // dispatch path from a delayed player callback or hop it onto a newly selected owner.
        guard usesNativeProfileState else { return }
        guard let (facade, _) = nativeViewerBinding(target),
              case .native(let binding?) = target, let epoch = binding.accountGeneration,
              let data = try? JSONSerialization.data(withJSONObject: ["action": "Player", "args": ["action": "TimeChanged", "args": payload]]) else { return }
        _ = facade.dispatchCaptured(data: data, field: "player", expectedAccountGeneration: epoch)
    }

    @discardableResult
    @MainActor
    private func dispatchMetaDetails(_ action: [String: Any]) -> Bool {
        dispatch(action: ["action": "MetaDetails", "args": action], field: "meta_details")
    }

    /// Is `ctx.profile.auth` present? (auth serializes as an object when signed in, null otherwise.)
    @MainActor func isLoggedIn() -> Bool {
        guard let data = stateData("ctx"),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = object["profile"] as? [String: Any] else { return false }
        return profile["auth"] is [String: Any]
    }

    /// The signed-in account's uid (`ctx.profile.auth.user._id`), nil when signed out or the ctx is
    /// unavailable. Used to detect when an account switch has actually landed. This is the SAME
    /// identity the engine stamps into its persisted library buckets (`LibraryBucket.uid` is
    /// `Profile::uid()`, the auth user id), so it is internal (not private): `WatchedIndex` gates
    /// its bucket-file reads on it (#111 review).
    @MainActor func currentUID() -> String? {
        guard let data = stateData("ctx"),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = object["profile"] as? [String: Any],
              let auth = profile["auth"] as? [String: Any],
              let user = auth["user"] as? [String: Any] else { return nil }
        return (user["_id"] as? String) ?? (user["email"] as? String)
    }

    /// The only authority ProfileStore may use to replay a remote owner-library mutation. A
    /// selected profile plus an engine uid is not enough because the engine can retain the uid
    /// from the profile that was active immediately before a switch.
    @MainActor
    func settledActiveAccountBinding() -> PlaybackMutationOwnershipPolicy.SettledAccountBinding? {
        guard !importedAwayFromStremio,
              pendingAccountBinding == nil,
              !switchInFlight,
              !awaitingAuthMigration,
              let binding = settledAccountBinding,
              let profile = ProfileStore.shared.active,
              profile.id == binding.profileID,
              profile.usesEngineHistory,
              ProfileStore.shared.activeKeychainAccount == binding.keychainAccount,
              let token = Keychain.string(binding.keychainAccount), !token.isEmpty,
              Self.credentialFingerprint(token) == binding.credentialFingerprint,
              currentUID() == binding.uid else { return nil }
        return binding
    }

    /// The explicit local-owner authority for engine history when no Stremio principal is loaded. A nil UID
    /// is meaningful here: the engine's signed-out on-disk library belongs to the selected owner profile,
    /// but it is never evidence that an unresolved remote account is safe to use.
    @MainActor
    func settledLocalHistoryOwner() -> BecauseYouWatchedHistoryPolicy.Owner? {
        settledLocalHistoryOwner(credentialCapture: nil)
    }

    /// Return the immutable, source-owned recommendation inputs only while their exact credential,
    /// profile, publication epoch, and hydration receipt are still current.  A board/meta event cannot
    /// replace this value, and an owner boundary retires it synchronously.
    @MainActor
    func acceptedLocalRecommendationHistory() -> LocalRecommendationHistory? {
        guard let history = localRecommendationHistoryState,
              CredentialScopeRegistry.shared.isCurrent(history.credentialCapture),
              publicationEpochMatches(history.publicationToken),
              !localHistoryRecoveryInFlight,
              !enginePublicationBlocked,
              localHistoryAuthority?.owner == history.snapshot.receipt.owner else { return nil }
        if let context = history.context {
            guard context.credentialCapture == history.credentialCapture,
                  localHistoryHydrationReceiptStillCurrent(context) else { return nil }
        } else {
            guard case .signedOutDevice = history.credentialCapture.scope,
                  !localHistoryDeviceReceiptPending else { return nil }
        }
        return history.snapshot
    }

    @MainActor
    private func settledLocalHistoryOwner(
        credentialCapture suppliedCredentialCapture: CredentialScopeRegistry.Capture? = nil
    ) -> BecauseYouWatchedHistoryPolicy.Owner? {
        let credentialCapture = suppliedCredentialCapture ?? CredentialScopeRegistry.shared.capture()
        let credentialSettled: Bool
        let deviceHistoryIsProven: Bool
        if case .signedOutDevice = credentialCapture.scope {
            credentialSettled = true
            deviceHistoryIsProven = !localHistoryDeviceReceiptPending
        } else {
            // An account namespace is not authority merely because a transition selected it. Require the
            // VortX session layer's authenticated-owner receipt before allowing local engine history.
            credentialSettled = CredentialScopeRegistry.shared.isMigrationEligible(credentialCapture)
            deviceHistoryIsProven = true   // source-owned account snapshots do not borrow guest history
        }
        let profile = ProfileStore.shared.active
        let tokenPresent = Keychain.string(ProfileStore.shared.activeKeychainAccount)?.isEmpty == false
        let accountHydrationReady: Bool
        if case .signedOutDevice = credentialCapture.scope {
            accountHydrationReady = true
        } else if let context = localHistoryHydrationContext,
                  context.credentialCapture == credentialCapture {
            accountHydrationReady = localHistoryHydrationReceiptStillCurrent(context)
        } else {
            accountHydrationReady = false
        }
        let importedAwayReady: Bool
        if importedAwayFromStremio {
            if let context = localHistoryHydrationContext,
               context.credentialCapture == credentialCapture,
               let token = Keychain.string(context.keychainAccount), !token.isEmpty {
                let cold = ImportedAwayColdLocalRecoveryContext(
                    hydration: context,
                    credentialFingerprint: Self.credentialFingerprint(token))
                importedAwayReady = importedAwayColdLocalRecoveryReady(cold)
            } else {
                importedAwayReady = false
            }
        } else {
            importedAwayReady = true
        }
        let eligible = profile?.isOwner == true
            && profile?.usesEngineHistory == true
            && ProfileStore.shared.activeKeychainAccount.isEmpty == false
            // A retained Stremio token is not local-history authority unless this exact profile is in
            // the imported-away recovery path. The previous `(!tokenPresent || importedAwayReady)` form
            // treated every ordinary token as eligible because `importedAwayReady` defaults true when
            // `importedAwayFromStremio` is false.
            && (!tokenPresent || (importedAwayFromStremio && importedAwayReady))
            && !isLoggedIn()
            && currentUID() == nil
            && !switchInFlight
            && pendingAccountBinding == nil
            && !awaitingAuthMigration
            && !enginePublicationBlocked
            && !localHistoryRecoveryInFlight
            && localOnlyRecoveryAllowed(credentialCapture)
            && credentialSettled
            && deviceHistoryIsProven
            && accountHydrationReady
            && importedAwayReady
            && CredentialScopeRegistry.shared.isCurrent(credentialCapture)

        guard eligible, let profile else {
            if localHistoryAuthority != nil {
                localHistoryAuthority = nil
                localRecommendationHistoryState = nil
                lastAcceptedHistoryReceipt = nil
                acceptedHistoryReceiptRevision = 0
            }
            return nil
        }

        let publicationToken = capturePublicationToken()
        let currentIdentity = LocalHistoryAuthority(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            authGeneration: authBindingGeneration,
            credentialCapture: credentialCapture,
            publicationToken: publicationToken,
            owner: .init(profileID: profile.id,
                         keychainAccount: ProfileStore.shared.activeKeychainAccount,
                         uid: nil,
                         generation: 0))
        if let existing = localHistoryAuthority,
           existing.profileID == currentIdentity.profileID,
           existing.keychainAccount == currentIdentity.keychainAccount,
           existing.authGeneration == currentIdentity.authGeneration,
           existing.credentialCapture == currentIdentity.credentialCapture,
           existing.publicationToken == currentIdentity.publicationToken {
            return existing.owner
        }

        localHistoryAuthorityGeneration &+= 1
        let owner = BecauseYouWatchedHistoryPolicy.Owner(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            uid: nil,
            generation: localHistoryAuthorityGeneration)
        // A different local capture/publication is a new owner boundary even when the profile and
        // Keychain slot are unchanged. Retire any receipt from the prior local/remote epoch synchronously.
        if lastAcceptedHistoryReceipt?.owner != owner {
            localRecommendationHistoryState = nil
            lastAcceptedHistoryReceipt = nil
            acceptedHistoryReceiptRevision = 0
        }
        localHistoryAuthority = .init(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            authGeneration: authBindingGeneration,
            credentialCapture: credentialCapture,
            publicationToken: publicationToken,
            owner: owner)
        return owner
    }

    private static func credentialFingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private func captureImportedAwayBootstrapContext() -> ImportedAwayBootstrapContext? {
        guard importedAwayFromStremio,
              let profile = ProfileStore.shared.active,
              profile.usesEngineHistory,
              let token = Keychain.string(ProfileStore.shared.activeKeychainAccount), !token.isEmpty else { return nil }
        return ImportedAwayBootstrapContext(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            credentialFingerprint: Self.credentialFingerprint(token),
            authGeneration: authBindingGeneration,
            publicationToken: capturePublicationToken(),
            importedAway: importedAwayFromStremio
        )
    }

    @MainActor
    private func importedAwayBootstrapStillCurrent(_ context: ImportedAwayBootstrapContext) -> Bool {
        guard let profile = ProfileStore.shared.active,
              profile.id == context.profileID,
              profile.usesEngineHistory,
              ProfileStore.shared.activeKeychainAccount == context.keychainAccount,
              authBindingGeneration == context.authGeneration,
              publicationEpochMatches(context.publicationToken),
              context.importedAway,
              importedAwayFromStremio,
              let token = Keychain.string(context.keychainAccount), !token.isEmpty,
              Self.credentialFingerprint(token) == context.credentialFingerprint else { return false }
        return true
    }

    @MainActor
    private func captureImportedAwayLocalRecoveryContext(profileID: UUID,
                                                         keychainAccount: String,
                                                         signedOutRequest: SignedOutRepairRequest) -> ImportedAwayLocalRecoveryContext? {
        guard let profile = ProfileStore.shared.active,
              profile.id == profileID,
              profile.usesEngineHistory,
              ProfileStore.shared.activeKeychainAccount == keychainAccount,
              Keychain.string(keychainAccount) == nil,
              !awaitingAuthMigration,
              !switchInFlight,
              pendingAccountBinding == nil,
              signedOutRepairRequestStillCurrent(signedOutRequest),
              !importedAwayFromStremio else { return nil }
        return ImportedAwayLocalRecoveryContext(
            profileID: profileID,
            keychainAccount: keychainAccount,
            authGeneration: authBindingGeneration,
            credentialCapture: CredentialScopeRegistry.shared.capture(),
            publicationToken: capturePublicationToken(),
            signedOutRequest: signedOutRequest
        )
    }

    @MainActor
    private func importedAwayLocalRecoveryStillCurrent(_ context: ImportedAwayLocalRecoveryContext) -> Bool {
        guard let profile = ProfileStore.shared.active,
              profile.id == context.profileID,
              profile.usesEngineHistory,
              ProfileStore.shared.activeKeychainAccount == context.keychainAccount,
              authBindingGeneration == context.authGeneration,
              CredentialScopeRegistry.shared.isCurrent(context.credentialCapture),
              publicationEpochMatches(context.publicationToken),
              Keychain.string(context.keychainAccount) == nil,
              !awaitingAuthMigration,
              !switchInFlight,
              pendingAccountBinding == nil,
              !importedAwayFromStremio else { return false }
        return true
    }

    @MainActor
    private func importedAwayLocalRecoveryReady(_ context: ImportedAwayLocalRecoveryContext) -> Bool {
        guard importedAwayLocalRecoveryStillCurrent(context),
              signedOutRepairRequest == nil,
              confirmedSignedOutRepairRequest == context.signedOutRequest,
              !isLoggedIn(), currentUID() == nil else { return false }
        return true
    }

    /// A VortX account namespace change is a history boundary even when the selected profile and
    /// Stremio slot stay the same.  The sync manager posts this after its owner registry changes;
    /// invalidate the engine publication epoch synchronously so a queued A decode cannot be accepted
    /// as B. Account-local history stays closed until the exact new account's hydrate completion receipt
    /// arrives.  This boundary deliberately does not reset the resident engine: a failed or empty account
    /// document must preserve the existing never-zero local state, while the recommendation accessor stays
    /// closed until a source-owned snapshot is accepted.
    @MainActor
    private func credentialScopeDidChange(
        _ capture: CredentialScopeRegistry.Capture,
        previousScope: CredentialScope?
    ) {
        guard CredentialScopeRegistry.shared.isCurrent(capture) else { return }
        guard let clear = invalidatePublicationEpoch(),
              originalMetadataClearAuthorityIsCurrent(clear) else { return }
        localHistoryHydrationContext = nil
        localHistoryHydrationReceipt = nil

        if case .signedOutDevice = capture.scope {
            let wasAccount = previousScope.map { scope in
                if case .account = scope { return true }
                return false
            } ?? false
            if wasAccount {
                Self.excludeAccountHistoryFromGuestRecommendations()
            }
        } else if case .account = capture.scope {
            Self.excludeAccountHistoryFromGuestRecommendations()
        }

        guard case .account = capture.scope,
              started,
              CredentialScopeRegistry.shared.isMigrationEligible(capture),
              !isLoggedIn(), currentUID() == nil else {
            localHistoryRecoveryInFlight = false
            return
        }

        localHistoryHydrationContext = beginLocalHistoryHydration()
        localHistoryRecoveryInFlight = localHistoryHydrationContext != nil
    }

    @MainActor
    private func captureLocalHistoryHydrationContext() -> LocalHistoryHydrationContext? {
        let credentialCapture = CredentialScopeRegistry.shared.capture()
        guard case .account = credentialCapture.scope,
              CredentialScopeRegistry.shared.isMigrationEligible(credentialCapture),
              !isLoggedIn(), currentUID() == nil,
              !switchInFlight,
              pendingAccountBinding == nil,
              !awaitingAuthMigration,
              let profile = ProfileStore.shared.active,
              profile.isOwner,
              profile.usesEngineHistory,
              !ProfileStore.shared.activeKeychainAccount.isEmpty,
              localOnlyRecoveryAllowed(credentialCapture) else { return nil }
        guard !enginePublicationBlocked else { return nil }
        return LocalHistoryHydrationContext(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            authGeneration: authBindingGeneration,
            credentialCapture: credentialCapture,
            publicationToken: capturePublicationToken())
    }

    @MainActor
    private func beginLocalHistoryHydration() -> LocalHistoryHydrationContext? {
        if let current = localHistoryHydrationContext,
           localHistoryHydrationStillCurrent(current) {
            localHistoryRecoveryInFlight = true
            localHistoryHydrationReceipt = nil
            return current
        }
        guard let context = captureLocalHistoryHydrationContext() else {
            return nil
        }
        localHistoryHydrationContext = context
        localHistoryHydrationReceipt = nil
        localHistoryRecoveryInFlight = true
        return context
    }

    @MainActor
    private func localHistoryHydrationStillCurrent(_ context: LocalHistoryHydrationContext) -> Bool {
        guard localHistoryHydrationContext == context,
              let profile = ProfileStore.shared.active,
              profile.id == context.profileID,
              profile.isOwner,
              profile.usesEngineHistory,
              ProfileStore.shared.activeKeychainAccount == context.keychainAccount,
              authBindingGeneration == context.authGeneration,
              CredentialScopeRegistry.shared.isCurrent(context.credentialCapture),
              publicationEpochMatches(context.publicationToken),
              !isLoggedIn(), currentUID() == nil,
              !switchInFlight,
              pendingAccountBinding == nil,
              !awaitingAuthMigration,
              !enginePublicationBlocked,
              localOnlyRecoveryAllowed(context.credentialCapture) else { return false }
        return true
    }

    @MainActor
    private func localHistoryHydrationReceiptStillCurrent(_ context: LocalHistoryHydrationContext) -> Bool {
        guard let receipt = localHistoryHydrationReceipt,
              receipt.context == context,
              localHistoryHydrationStillCurrent(context),
              publicationEpochMatches(receipt.publicationToken) else { return false }
        return true
    }

    /// Called by the VortX sync manager only after a real account document completed owned add-on/library
    /// hydration.  The callback carries the exact capture used for every awaited read and the immutable
    /// document-owned recommendation inputs, so a newer account cannot certify the prior account's resident
    /// engine state.  An empty array is a valid successful source snapshot; failed/empty pulls never call this.
    @MainActor
    func recordOwnedHistoryHydration(
        credentialCapture: CredentialScopeRegistry.Capture,
        library: [CoreCWItem],
        continueWatching: [CoreCWItem]
    ) {
        guard let context = localHistoryHydrationContext,
              context.credentialCapture == credentialCapture,
              localHistoryHydrationStillCurrent(context) else { return }
        localHistoryHydrationReceipt = LocalHistoryHydrationReceipt(
            context: context,
            publicationToken: capturePublicationToken())
        let wasInFlight = localHistoryRecoveryInFlight
        localHistoryRecoveryInFlight = false
        guard let owner = settledLocalHistoryOwner(credentialCapture: credentialCapture) else {
            localHistoryHydrationReceipt = nil
            localHistoryRecoveryInFlight = wasInFlight
            return
        }

        acceptedHistoryReceiptRevision &+= 1
        let receipt = BecauseYouWatchedHistoryPolicy.Snapshot(
            owner: owner,
            revision: acceptedHistoryReceiptRevision,
            changedFields: ["library", "continue_watching_preview"])
        lastAcceptedHistoryReceipt = receipt
        localRecommendationHistoryState = LocalRecommendationHistoryState(
            snapshot: LocalRecommendationHistory(
                library: library,
                continueWatching: continueWatching,
                receipt: receipt),
            context: context,
            credentialCapture: credentialCapture,
            publicationToken: capturePublicationToken())

        if started {
            rebuildContinueWatching(
                capturedPublicationToken: capturePublicationToken(),
                recordsHistoryReceipt: false,
                capturedCredentialCapture: credentialCapture)
        }
    }

    @MainActor
    private func captureImportedAwayColdLocalRecoveryContext() -> ImportedAwayColdLocalRecoveryContext? {
        guard importedAwayFromStremio,
              let context = beginLocalHistoryHydration(),
              let token = Keychain.string(context.keychainAccount), !token.isEmpty else { return nil }
        return ImportedAwayColdLocalRecoveryContext(
            hydration: context,
            credentialFingerprint: Self.credentialFingerprint(token))
    }

    @MainActor
    private func importedAwayColdLocalRecoveryStillCurrent(
        _ context: ImportedAwayColdLocalRecoveryContext
    ) -> Bool {
        guard localHistoryHydrationStillCurrent(context.hydration),
              importedAwayFromStremio,
              let token = Keychain.string(context.hydration.keychainAccount), !token.isEmpty,
              Self.credentialFingerprint(token) == context.credentialFingerprint else { return false }
        return true
    }

    @MainActor
    private func importedAwayColdLocalRecoveryReady(
        _ context: ImportedAwayColdLocalRecoveryContext
    ) -> Bool {
        guard importedAwayColdLocalRecoveryStillCurrent(context),
              !localHistoryRecoveryInFlight,
              localHistoryHydrationReceiptStillCurrent(context.hydration) else { return false }
        return true
    }

    /// Clear the old binding before dispatching authentication. A missing active engine profile
    /// fails closed rather than borrowing whichever account happened to be resident.
    @MainActor
    private func beginAccountBinding(for token: String) {
        guard let beforeCancel = captureOriginalMetadataClearAuthority() else { return }
        cancelAccountBindingVerification()
        guard originalMetadataClearAuthorityIsCurrent(beforeCancel) else { return }
        retireSignedOutRepairRequest()
        guard let clear = invalidatePublicationEpoch(),
              originalMetadataClearAuthorityIsCurrent(clear) else { return }
        settledAccountBinding = nil
        authBindingGeneration &+= 1
        rejectedAccountBindingGeneration = nil
        guard let profile = ProfileStore.shared.active, profile.usesEngineHistory, !token.isEmpty else {
            pendingAccountBinding = nil
            return
        }
        let pending = PendingAccountBinding(
            profileID: profile.id,
            keychainAccount: ProfileStore.shared.activeKeychainAccount,
            credentialFingerprint: Self.credentialFingerprint(token),
            generation: authBindingGeneration,
            verifiedUID: nil
        )
        pendingAccountBinding = pending
        accountBindingVerificationTask = Task { [weak self] in
            await self?.verifyAccountBinding(pending: pending, token: token, attempt: 0)
        }
    }

    @MainActor
    private func cancelAccountBindingVerification() {
        let original = accountBindingVerificationTask
        accountBindingVerificationTask = nil
        original?.cancel()
    }

    @MainActor
    private func invalidateAuthenticationGeneration() {
        guard let beforeCancel = captureOriginalMetadataClearAuthority() else { return }
        cancelAccountBindingVerification()
        guard originalMetadataClearAuthorityIsCurrent(beforeCancel) else { return }
        retireSignedOutRepairRequest()
        guard let clear = invalidatePublicationEpoch(),
              originalMetadataClearAuthorityIsCurrent(clear) else { return }
        // Any in-flight imported-away recovery belongs to the old profile/auth epoch. A later local
        // owner may become eligible only after its own recovery publication is observed.
        localHistoryRecoveryInFlight = false
        authBindingGeneration &+= 1
        pendingAccountBinding = nil
        settledAccountBinding = nil
        rejectedAccountBindingGeneration = nil
        // Logout is terminal for every in-flight auth mode.  Retire the legacy PullUser and
        // LoginWithToken gates synchronously so neither their delayed ctx nor 6-second backstop
        // can block signed-out local recovery.
        awaitingAuthMigration = false
        switchInFlight = false
        switchFromUID = nil
        explicitAddonImportPending = false
    }

    @MainActor
    private func retireSignedOutRepairRequest() {
        signedOutRepairGeneration &+= 1
        signedOutRepairRequest = nil
        confirmedSignedOutRepairRequest = nil
    }

    @MainActor private var enginePublicationBlocked: Bool {
        return nativeFacadeLock.withLock {
            guard nativeFacadeStorage?.isAvailable == true, let capture = nativeCredentialCapture else { return true }
            return !CredentialScopeRegistry.shared.isCurrent(capture)
        }
    }

    /// Unlike the broader publication gate, this applies specifically to engine writes.  Local
    /// overlay history remains available while a prior owner account is completing Logout.
    private var logoutAccountMutationPending: Bool {
        signedOutRepairRequestState.withLock { $0 != nil }
    }

    /// Presentation only: a missing native session is not proof of an account transition.
    /// The original owner/epoch still wins over unavailable storage after any installer await.
    @MainActor
    private func addonMutationFailureMessage(_ token: PublicationToken,
                                             credential: CredentialScopeRegistry.Capture) -> String {
        let native = nativeFacadeLock.withLock {
            (available: nativeFacadeStorage?.isAvailable == true,
             credentialCurrent: nativeCredentialCapture.map { CredentialScopeRegistry.shared.isCurrent($0) })
        }
        return Self.addonMutationFailureMessage(
            publicationCurrent: publicationEpochMatches(token),
            operationCredentialCurrent: CredentialScopeRegistry.shared.isCurrent(credential),
            installedCredentialCurrent: native.credentialCurrent,
            logoutPending: logoutAccountMutationPending,
            nativeAvailable: native.available)
    }

    /// Kept separate from mutation admission: changing a message never grants permission to dispatch.
    private static func addonMutationFailureMessage(publicationCurrent: Bool,
                                                    operationCredentialCurrent: Bool,
                                                    installedCredentialCurrent: Bool?,
                                                    logoutPending: Bool,
                                                    nativeAvailable: Bool) -> String {
        guard publicationCurrent, operationCredentialCurrent,
              installedCredentialCurrent != false, !logoutPending else { return accountTransitionMessage }
        guard nativeAvailable, installedCredentialCurrent != nil else { return profileUnavailableMessage }
        // Preserve the existing response for other dispatch/replacement refusals in this narrow change.
        return accountTransitionMessage
    }

    /// Add-on operations have local tombstone side effects, so they require the same immutable
    /// publication context as their eventual Ctx write, not only the central dispatch gate.
    @MainActor
    private func addonMutationStillAllowed(_ token: PublicationToken) -> Bool {
        PlaybackMutationOwnershipPolicy.allowsAddonMutationEffects(
            contextCurrent: publicationStillCurrent(token),
            logoutPending: logoutAccountMutationPending)
    }


    /// Main-only validation for a worker-captured publication.  The lock provides the epoch race
    /// fence; the main-owned binding check prevents an unresolved or rejected credential from
    /// publishing resident engine state even when no epoch has changed.
    @MainActor private func publicationStillCurrent(_ token: PublicationToken) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return publicationEpochMatches(token) && !enginePublicationBlocked
    }

    /// Control-plane receipts cannot use `publicationStillCurrent`: a matching signed-out ctx is
    /// what clears the logout publication gate.  This raw epoch comparison is intentionally kept
    /// separate and is only paired with an exact request identity below.

    @MainActor
    private func signedOutRepairRequestStillCurrent(_ request: SignedOutRepairRequest) -> Bool {
        signedOutRepairRequest == request && publicationEpochMatches(request.publicationToken)
    }

    /// Invalidate every captured engine snapshot at the profile/auth boundary.  Coalesced work is
    /// cancelled as a latency optimisation, but the epoch guard remains the correctness fence for a
    /// closure already executing when cancellation arrives.
    @MainActor private func detachPublicationEpochStorage() -> @MainActor () -> Void {
        searchPublication.invalidate()
        publicationEpochState.withLock { $0 &+= 1 }
        metadataPresentation.retireClearAuthority()
        metadataPresentation.retireStatusAdmission()
        // A new auth/profile/publication epoch cannot inherit the previous owner's history proof.
        // Clear synchronously on main so Home cannot render the old receipt during the transition.
        localHistoryAuthority = nil
        localHistoryRecoveryInFlight = false
        localHistoryHydrationContext = nil
        localHistoryHydrationReceipt = nil
        localRecommendationHistoryState = nil
        lastAcceptedHistoryReceipt = nil
        acceptedHistoryReceiptRevision = 0
        continueWatchingRebuildLock.lock()
        continueWatchingRebuildGeneration &+= 1
        continueWatchingRebuildLock.unlock()
        let originalRepair = sessionRepairWork
        sessionRepairWork = nil
        sessionRepairGeneration &+= 1
        return { originalRepair?.cancel() }
    }
    @MainActor @discardableResult
    private func invalidatePublicationEpoch() -> NativeMetadataClearAuthority? {
        let cancelEpoch = detachPublicationEpochStorage()
        let cancelLegacy = detachLegacyMetadataPublicationWork()
        guard let clear = captureOriginalMetadataClearAuthority() else {
            cancelEpoch(); cancelLegacy(); return nil
        }
        let cancelEffects = detachNativeMetadataClearEffects(preservingClear: clear.identity)
        cancelEpoch(); cancelLegacy(); cancelEffects()
        return clear // may already be retired; caller MUST validate before its tail
    }

    /// ProfileStore calls this in the same turn as selection. It invalidates any completion for
    /// the prior profile before a new account switch or a same-account revalidation can begin.
    @MainActor func activeProfileDidChange() {
        let previous = nativeFacade
        let retirement = revokeNativeSession()
        let continuation = NativeMetadataBootstrapContinuation(self)
        Task { @MainActor in await continuation.restore(previous: previous, original: retirement) }
        return
    }

    @MainActor
    private func verifyAccountBinding(pending: PendingAccountBinding, token: String, attempt: Int) async {
        do {
            let identity = try await LinkAuthService.authenticatedIdentity(authKey: token)
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, var current = self.pendingAccountBinding,
                      current.generation == pending.generation,
                      current.profileID == pending.profileID,
                      current.keychainAccount == pending.keychainAccount,
                      current.credentialFingerprint == pending.credentialFingerprint,
                      !self.importedAwayFromStremio,
                      let latestToken = Keychain.string(current.keychainAccount), !latestToken.isEmpty,
                      Self.credentialFingerprint(latestToken) == current.credentialFingerprint else { return }
                current.verifiedUID = identity.uid
                self.pendingAccountBinding = current
                if self.settleAccountBindingIfProven() {
                    self.finishSettledAccountBinding()
                } else if self.currentUID() != identity.uid {
                    // Authenticated B over restored engine A: the proof owns this exact generation,
                    // so replace A once without refreshing its library/add-ons first.
                    self.startVerifiedAccountSwitch(pending: pending, token: latestToken)
                }
            }
        } catch LinkAuthService.IdentityVerificationError.rejected {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingAccountBinding?.generation == pending.generation else { return }
                self.rejectedAccountBindingGeneration = pending.generation
                self.clearUserState()
            }
            NSLog("[CoreBridge] account identity verification rejected")
        } catch is CancellationError {
            return
        } catch {
            guard attempt < 2, !Task.isCancelled else {
                NSLog("[CoreBridge] account identity verification unavailable")
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 500_000_000)
            guard !Task.isCancelled else { return }
            await verifyAccountBinding(pending: pending, token: token, attempt: attempt + 1)
        }
    }

    @MainActor
    private func startVerifiedAccountSwitch(pending: PendingAccountBinding, token: String) {
        guard !switchInFlight,
              self.pendingAccountBinding?.generation == pending.generation,
              !importedAwayFromStremio else { return }
        switchInFlight = true
        switchFromUID = currentUID()
        guard let clear = clearUserState(), originalMetadataClearAuthorityIsCurrent(clear) else { return }
        dispatchCtx(["action": "Authenticate", "args": ["type": "LoginWithToken", "token": token]])
    }

    /// Require two independent facts: `getUser` authenticated with the captured token and the
    /// engine's current ctx uid. This supports both a restored session and same-UID reauth while
    /// rejecting selected B while the engine still contains A. The UI's six-second refresh is not
    /// evidence and cannot settle this binding.
    @discardableResult
    @MainActor
    private func settleAccountBindingIfProven() -> Bool {
        guard let pending = pendingAccountBinding,
              let verifiedUID = pending.verifiedUID,
              !importedAwayFromStremio,
              isLoggedIn(),
              let profile = ProfileStore.shared.active,
              let token = Keychain.string(pending.keychainAccount), !token.isEmpty else { return false }
        let proof = PlaybackMutationOwnershipPolicy.AuthenticatedAccountProof(
            profileID: pending.profileID, keychainAccount: pending.keychainAccount,
            credentialFingerprint: pending.credentialFingerprint, uid: verifiedUID,
            generation: pending.generation)
        guard let binding = PlaybackMutationOwnershipPolicy.settle(
            proof, activeProfileID: profile.id, activeUsesEngineHistory: profile.usesEngineHistory,
            activeKeychainAccount: ProfileStore.shared.activeKeychainAccount,
            activeCredentialFingerprint: Self.credentialFingerprint(token), engineUID: currentUID())
        else { return false }
        settledAccountBinding = binding
        pendingAccountBinding = nil
        // Pending-generation snapshots are intentionally blocked rather than discarded while this
        // ctx receipt proves the account.  Once proof clears the gate, advance the epoch so none of
        // those old-A / pending-B snapshots can become publishable under the newly settled B context.
        guard let clear = invalidatePublicationEpoch(),
              originalMetadataClearAuthorityIsCurrent(clear) else { return false }
        return true
    }

    @MainActor
    private func finishSettledAccountBinding() {
        let explicitAddonImport = explicitAddonImportPending
        let completingLegacyMigration = awaitingAuthMigration
        if completingLegacyMigration {
            // A PullUser ctx can race ahead of getUser proof.  Once that proof later agrees with
            // the same engine uid, finish the migration here instead of relying on another ctx
            // event that may never come.
            awaitingAuthMigration = false
            // Proof-first migration may have needed LoginWithToken to replace a restored engine
            // account.  The same proof+ctx settlement is now authoritative, so retire that
            // switch gate before binding-dependent replay and the rearmed repair inspect it.
            if switchInFlight {
                switchInFlight = false
                switchFromUID = nil
            }
            NSLog("[CoreBridge] authKey migration identity verified -> pulling addons + syncing library")
            refreshFromAPI(explicitAddonImport: explicitAddonImport)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.loadBoard() }
        } else if switchInFlight {
            switchInFlight = false
            switchFromUID = nil
            NSLog("[CoreBridge] account switch identity verified -> reloading")
            refreshFromAPI(explicitAddonImport: explicitAddonImport)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.loadBoard() }
        } else {
            refreshFromAPI(explicitAddonImport: explicitAddonImport)
        }
        // The successful settlement advanced publicationEpoch.  Replace the launch/pending repair
        // timer with exactly one timer bound to this now-valid account context.
        scheduleSessionRepair()
        ProfileStore.shared.replayPendingAccountLibraryAdds(core: self)
    }

    /// Dispatch an `Action::Ctx(...)` to the whole model (field = nil).
    @discardableResult
    @MainActor
    private func dispatchCtx(_ ctxAction: [String: Any], beforeDispatch: (() -> Void)? = nil) -> Bool {
        dispatch(action: ["action": "Ctx", "args": ctxAction], beforeDispatch: beforeDispatch)
    }

    // MARK: Dispatch

    /// Dispatch an action. `field` targets one model field (nil broadcasts to the whole model).
    /// `action` is the engine's `Action` JSON, e.g.
    /// `["action": "Load", "args": ["model": "CatalogsWithExtra", "args": ["type": NSNull(), "extra": []]]]`.
    @discardableResult
    @MainActor
    func dispatch(action: [String: Any], field: String? = nil, beforeDispatch: (() -> Void)? = nil) -> Bool {
        let topLevelAction = action["action"] as? String
        let contextAction = (action["args"] as? [String: Any])?["action"] as? String
        guard !PlaybackMutationOwnershipPolicy.blocksAccountMutationDuringSignedOutRepair(
            logoutPending: logoutAccountMutationPending,
            topLevelAction: topLevelAction,
            contextAction: contextAction) else {
            VXProbe.log("engine", "dropped account mutation pending signed-out receipt: \(Self.actionName(action))")
            return false
        }
        let payload: [String: Any] = ["field": field ?? NSNull(), "action": action]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return false }
        let isMetadataNavigation = field == "meta_details" &&
            (topLevelAction == "Unload" || (topLevelAction == "Load"
                && (action["args"] as? [String: Any])?["model"] as? String == "MetaDetails"))
        if isMetadataNavigation {
            return dispatchOwnedMetadataHostAction(action, beforeDispatch: beforeDispatch)
        }
        let globalRetirement = topLevelAction == "Unload" && field == nil
            ? prepareNativeGlobalMetadataRetirement() : nil
        globalRetirement?.cancelOriginalWork()
        if let globalRetirement,
           !ownedMetadataHostRequestIsCurrent(globalRetirement.host) { return false }
        beforeDispatch?()
        if let globalRetirement,
           !ownedMetadataHostRequestIsCurrent(globalRetirement.host) { return false }
        // [engine] narrate every dispatched action (its name + the field it targets) so the log shows
        // what we asked the engine to do. Gated + autoclosure: shipping builds build no string.
        VXProbe.log("engine", "dispatch \(Self.actionName(action))\(field.map { " -> \($0)" } ?? "")")
        _ = json // The shared validation above remains identical on both build lanes.
        guard let nativeFacade, !enginePublicationBlocked,
              let nativeAction = try? JSONSerialization.data(withJSONObject: action) else { return false }
        if field == "search", topLevelAction == "Load" {
            let profiles = ProfileStore.shared
            guard !profiles.needsPicker, let viewer = profiles.active,
                  let reader = captureNativePlaybackReadCapability(captureNativeViewerTarget()),
                  viewer.id == reader.binding.profileID,
                  reader.facade === nativeFacade, let registry = nativeFacade.viewerBinding,
                  registry.profileID == reader.binding.profileID.uuidString else { return false }
            let credential = reader.binding.credential, profile = reader.binding.profileID
            let installed = reader.originalInstallationIsCurrent, active = reader.originalEpochIsCurrent
            let hidden = Set(profiles.effectiveDisabledAddons(for: viewer))
            return nativeFacade.dispatchSearch(data: nativeAction, registry: registry, hidden: hidden) {
                installed() && active() && CredentialScopeRegistry.shared.isCurrent(credential)
                    && ProfileSelectionRead.snapshot()?.activeID == profile
                    && ProfileStore.activeDisabledAddons() == hidden
            }
        }
        let accepted = nativeFacade.dispatch(data: nativeAction, field: field)
        if !accepted { NSLog("[CoreBridge] native action rejected: %@", nativeFacade.lastFailure ?? "unbound") }
        return accepted
    }

    /// Compact human name for a dispatched action, for the [engine] probe. Reports the top-level
    /// action plus a nested model/sub-action where the engine nests them (Load->model,
    /// Ctx->inner action, CatalogsWithExtra->sub-action), so the log distinguishes the many
    /// same-named dispatches. Cheap string reads only; never touches the engine.
    private static func actionName(_ action: [String: Any]) -> String {
        let top = (action["action"] as? String) ?? "?"
        guard let args = action["args"] as? [String: Any] else { return top }
        if let model = args["model"] as? String { return "\(top) \(model)" }   // Load -> model
        if let inner = args["action"] as? String { return "\(top) \(inner)" }   // Ctx / model sub-action
        return top
    }

    // MARK: State

    /// Raw JSON bytes for a model field (e.g. "board", "continue_watching_preview"). Heavy fields
    /// (library, catalogs) serialize on the calling thread, prefer a background queue for those.
    @MainActor func stateData(_ field: String) -> Data? {
        guard !enginePublicationBlocked else { return nil }; return nativeFacade?.stateData(field)
    }

    /// Decode a model field into a Codable type.
    @MainActor func decode<T: Decodable>(_ type: T.Type, field: String) -> T? {
        guard let data = stateData(field) else { return nil }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            NSLog("%@", "[CoreBridge] decode \(field) failed: \(error)")
            return nil
        }
    }

    @MainActor static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        return decoder
    }()

    // MARK: Event callback (invoked from a Rust worker thread)

    /// The native callback lane never enters handleEvent(Data). Its original producer and
    /// immutable ChangeReceipt travel together; no helper below reads live stateData.
    private struct NativeLegacyWork: Sendable {
        let receipt: VortxNativeCoreFacade.ChangeReceipt
        let fields: Set<String>
        let discoverFingerprint: DiscoverFingerprint?
        let discoverPageInFlight: Bool
        let includesContinueWatching: Bool
    }
    private struct NativeLegacySearchSample: Sendable {
        let interrupted: Bool
        let isLoading: Bool
        let items: [CoreMeta]
    }
    private final class DiscoverFingerprint: Sendable {
        let source: VortxJSON
        init(_ source: VortxJSON) { self.source = source }
    }
    private struct NativeLegacyDiscoverSample: Sendable {
        let fingerprint: DiscoverFingerprint
        let value: CoreDiscover?

        func shouldPublish(over current: DiscoverFingerprint?, work: NativeLegacyWork, pageInFlight: Bool) -> Bool {
            if pageInFlight { return true }
            // Reuse the worker's comparison unless another publication intervened or paging
            // bypassed it. In particular, two concurrent decodes of the same change publish once.
            if !work.discoverPageInFlight, current === work.discoverFingerprint { return true }
            return fingerprint.source != current?.source
        }
    }
    private struct NativeLegacySample: Sendable {
        let context: CoreCtx?
        let managementContext: CoreCtx?
        let rawAddons: [String: VortxJSON]
        let discover: NativeLegacyDiscoverSample?
        let library: CoreLibrary?
        let search: NativeLegacySearchSample?
        let suggestions: [CoreSearchSuggestion]
        let continueWatching: CoreCWPreview?
    }
    private struct NativeLegacyBoardPreferences: Sendable {
        let disabled: Set<String>
        let hidden: Set<String>
        let order: CatalogOrderSnapshot
    }
    private struct NativeHomeReleaseBoard: Sendable {
        let sourceID, accountGeneration, profileGeneration, registryGeneration: UUID
        let profileID: String
        let board: HomeReleaseBoard

        init(_ receipt: VortxNativeCoreFacade.ChangeReceipt) {
            sourceID = receipt.sourceID
            accountGeneration = receipt.accountGeneration
            profileID = receipt.profileID
            profileGeneration = receipt.profileGeneration
            registryGeneration = receipt.registryGeneration
            board = HomeReleaseBoard(receipt.values["board"], registry: receipt.registryGeneration)
        }
    }

    private struct NativeLegacyBoardSample: Sendable {
        let releaseBoard: NativeHomeReleaseBoard
        let state: CoreBoardState?
        let index: HomeCatalogueIndex?
        let rows: [CoreBoardRow]
        #if os(tvOS)
        let shelf: NativeShelfCatalogBoard
        #endif
    }

    @MainActor
    private func nativeLegacyReceiptIsCurrent(_ receipt: VortxNativeCoreFacade.ChangeReceipt,
                                              origin: NativeCallbackOrigin, field: String) -> Bool {
        nativeCallbackOriginIsCurrent(origin)
            && receipt.sourceID == origin.producer.sourceID
            && origin.producer.acceptsChange(receipt, field: field)
    }

    /// Cheap query lookup from the original Sendable value. The actual search board parse,
    /// per-catalog loading walk and provider attribution remain in the detached worker.
    private static func nativeLegacySearchQuery(_ receipt: VortxNativeCoreFacade.ChangeReceipt) -> String? {
        for entry in receipt.values["search"]?["selected"]?["extra"]?.array ?? [] {
            guard let pair = entry.array, pair.count == 2, pair[0] == .string("search"),
                  case .string(let query) = pair[1] else { continue }
            return query
        }
        return nil
    }

    @MainActor
    private func receiveNativeLegacyEvent(_ event: VortxNativeCoreFacade.SourceEvent,
                                          origin: NativeCallbackOrigin) {
        guard nativeCallbackOriginIsCurrent(origin), event.producer === origin.producer,
              event.sourceID == origin.producer.sourceID,
              case .changed(let legacyFields, let receipt?) = event.kind,
              receipt.sourceID == event.sourceID else { return }
        admitNativeLegacyChange(legacyFields: legacyFields, receipt: receipt,
            origin: origin, recordsCoarseEvent: true)
        // A repeated LoadRange can advance the field's sequence with identical bytes.
        // Its previous in-flight decode is now stale. Admit the surviving receipt for
        // the active query, without manufacturing another coarse change event.
        if !legacyFields.contains("search"), receipt.fields.contains("search"),
           searchPublication.capture(query: Self.nativeLegacySearchQuery(receipt)) != nil {
            admitNativeLegacyChange(legacyFields: ["search"], receipt: receipt,
                origin: origin, recordsCoarseEvent: false)
        }
        // History can change without changing a filtered Library or the resume queue.
        // Wake the optional Home reader without widening the public presentation packet.
        guard receipt.fields.contains("native_history") || receipt.fields.contains("native_playback"),
              nativeCallbackOriginIsCurrent(origin), origin.producer.acceptsChange(receipt) else { return }
        let target = captureNativeViewerTarget()
        guard case .native(let binding?) = target, binding.profileID.uuidString == receipt.profileID,
              binding.accountGeneration == receipt.accountGeneration, binding.credential == origin.credential else { return }
        homeHistoryPublished.send(target)
    }

    /// An explicit HOST receipt is distinct from a source callback. Initial native
    /// installation supplies the original captured origin and receipt without making
    /// a fake SourceEvent or acquiring a newer source/metadata selection after a hop.
    @MainActor
    private func receiveNativeLegacyHostSeed(_ receipt: VortxNativeCoreFacade.ChangeReceipt,
                                              origin: NativeCallbackOrigin) {
        admitNativeLegacyChange(legacyFields: receipt.fields, receipt: receipt,
            origin: origin, recordsCoarseEvent: false)
    }

    @MainActor
    private func admitNativeLegacyChange(legacyFields: [String],
        receipt: VortxNativeCoreFacade.ChangeReceipt, origin: NativeCallbackOrigin,
        recordsCoarseEvent: Bool) {
        guard nativeCallbackOriginIsCurrent(origin),
              receipt.sourceID == origin.producer.sourceID else { return }
        // Owned metadata scheduling, direct routes, library overlays, watched clears and
        // refresh state machines have exactly one owner in the metadata pipeline.
        let fields = Set(legacyFields).subtracting(["meta_details"]).filter {
            nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: $0)
        }
        let fieldSet = Set(fields)
        let legacyMetadata = legacyFields.contains("meta_details")
            && nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "meta_details")
        guard !fieldSet.isEmpty else {
            if recordsCoarseEvent && legacyMetadata {
                recordNativeLegacyCoarseEvent(legacyFields: legacyFields, receipt: receipt,
                    origin: origin, admittedFields: [])
            }
            return
        }
        let searchToken = fieldSet.contains("search")
            ? searchPublication.capture(query: Self.nativeLegacySearchQuery(receipt)) : nil
        let rebuildCW = fieldSet.contains("continue_watching_preview")
            || (fieldSet.contains("library") && !origin.playerWasActive)
        var cwGeneration: Int?
        if rebuildCW {
            continueWatchingRebuildLock.lock()
            continueWatchingRebuildGeneration &+= 1
            cwGeneration = continueWatchingRebuildGeneration
            continueWatchingRebuildLock.unlock()
        }
        if fieldSet.contains("board") || fieldSet.contains("ctx") {
            scheduleNativeLegacyBoard(receipt: receipt, origin: origin)
        }
        if fieldSet.contains("ctx"),
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") {
            addonNamesCache = nil
            if searchLoaded { loadSearchRange() }
            refreshLocalMatches()
            replayOwnedMetadataAfterIdentityChange()
        }
        let work = NativeLegacyWork(receipt: receipt, fields: fieldSet,
            discoverFingerprint: discoverPublishedFingerprint,
            discoverPageInFlight: discoverPageInFlight, includesContinueWatching: rebuildCW)
        let capturedCWGeneration = cwGeneration
        let publish: @MainActor @Sendable (NativeLegacySample) -> Void = { [weak self] sample in
            self?.publishNativeLegacySample(sample, work: work, origin: origin,
                searchToken: searchToken, cwGeneration: capturedCWGeneration)
        }
        Task.detached(priority: .userInitiated) { @Sendable [work, publish] in
            let sample = Self.prepareNativeLegacySample(work)
            await publish(sample)
        }
        if recordsCoarseEvent {
            recordNativeLegacyCoarseEvent(legacyFields: legacyFields, receipt: receipt,
                origin: origin, admittedFields: fieldSet)
        }
    }

    /// One actual source event, including metadata-only legacy events, gets at most
    /// one coarse bump. An owned-only equal callback or explicit HOST seed is silent.
    @MainActor
    private func recordNativeLegacyCoarseEvent(legacyFields: [String],
        receipt: VortxNativeCoreFacade.ChangeReceipt, origin: NativeCallbackOrigin,
        admittedFields: Set<String>) {
        guard nativeCallbackOriginIsCurrent(origin) else { return }
        let fields = admittedFields.filter {
            nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: $0)
        }
        let legacyMetadata = legacyFields.contains("meta_details")
            && nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "meta_details")
        guard !fields.isEmpty || legacyMetadata else { return }
        changedFields = Set(legacyFields)
        let published = legacyMetadata || !Set(fields).intersection(["ctx", "board", "library", "search",
            "local_search", "continue_watching_preview"]).isEmpty
            || (fields.contains("discover") && receipt.values["discover"] != nil)
        if published { revision &+= 1 }
    }

    /// A fresh decoder per field avoids sharing CoreBridge.decoder between concurrent jobs.
    private static func nativeLegacyDecode<T: Decodable>(_ type: T.Type,
                                                         value: VortxJSON?) -> T? {
        guard let value else { return nil }
        do { return try value.decode(type) }
        catch {
            NSLog("%@", "[CoreBridge] native presentation decode failed; field omitted")
            return nil
        }
    }

    private static func prepareNativeLegacySample(_ work: NativeLegacyWork) -> NativeLegacySample {
        let values = work.receipt.values
        let context = work.fields.contains("ctx")
            ? nativeLegacyDecode(CoreCtx.self, value: values["ctx"]) : nil
        let managementContext = work.fields.contains("ctx")
            ? nativeLegacyDecode(CoreCtx.self, value: values["addon_management"]) : nil
        var rawAddons: [String: VortxJSON] = [:]
        if context != nil, managementContext != nil {
            for descriptor in values["addon_management"]?["profile"]?["addons"]?.array ?? [] {
                if let rawURL = descriptor["transportUrl"], case .string(let url) = rawURL { rawAddons[url] = descriptor }
            }
        }
        var discover: NativeLegacyDiscoverSample?
        if work.fields.contains("discover"), let value = values["discover"],
           work.discoverPageInFlight || value != work.discoverFingerprint?.source,
           let data = try? JSONEncoder().encode(value) {
            let decoded = try? JSONDecoder().decode(CoreDiscover.self, from: data)
            discover = .init(fingerprint: DiscoverFingerprint(value), value: decoded)
        }
        let library = work.fields.contains("library")
            ? nativeLegacyDecode(CoreLibrary.self, value: values["library"]) : nil
        var search: NativeLegacySearchSample?
        if work.fields.contains("search") {
            let board = nativeLegacyDecode(CoreSearchBoard.self, value: values["search"])
            let catalogs = board?.catalogs ?? []
            let interrupted = board == nil || values["search"]?["nativeError"] != nil
            let isLoading = !interrupted && board?.selected != nil && catalogs.indices.contains { index in
                let wasRequested = index <= searchLoadRangeEnd
                return catalogs[index].contains { page in
                    guard let content = page.content else { return wasRequested }
                    return content.isLoading
                }
            }
            var items: [CoreMeta] = []
            for page in catalogs.joined() {
                guard let ready = page.content?.ready else { continue }
                let provider = LiveGuideChannel.digest(page.request.base)
                let catalog = LiveGuideChannel.digest(CatalogLayoutKey.make(base: page.request.base,
                    type: page.request.path.type, id: page.request.path.id))
                for row in ready {
                    guard var item = row.card else { continue }
                    item.listingProvider = provider
                    item.listingCatalog = catalog
                    items.append(item)
                }
            }
            if board?.selected != nil {
                let pages = catalogs.joined()
                let ready = pages.filter { $0.content?.ready != nil }.count
                let failed = pages.filter { if case .err? = $0.content { return true }; return false }.count
                VXProbe.log("search", "planned=\(catalogs.count) ready=\(ready) failed=\(failed) titles=\(items.count) loading=\(isLoading)")
            }
            search = .init(interrupted: interrupted, isLoading: isLoading, items: items)
        }
        let local = work.fields.contains("local_search")
            ? nativeLegacyDecode(CoreLocalSearchState.self, value: values["local_search"]) : nil
        let preview = work.includesContinueWatching
            ? nativeLegacyDecode(CoreCWPreview.self, value: values["continue_watching_preview"]) : nil
        return .init(context: context, managementContext: managementContext, rawAddons: rawAddons, discover: discover,
            library: library, search: search, suggestions: local?.searchResults ?? [],
            continueWatching: preview)
    }

    @MainActor
    private func publishNativeLegacySample(_ sample: NativeLegacySample, work: NativeLegacyWork,
                                           origin: NativeCallbackOrigin, searchToken: UUID?,
                                           cwGeneration: Int?) {
        let receipt = work.receipt
        guard nativeCallbackOriginIsCurrent(origin) else { return }
        if work.fields.contains("ctx"), let context = sample.context,
           let managementContext = sample.managementContext,
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx"),
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "addon_management") {
            publishNativeLegacyContext(context, managementContext: managementContext, rawAddons: sample.rawAddons,
                receipt: receipt, origin: origin)
        }
        if let next = sample.discover,
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "discover"),
           next.shouldPublish(over: discoverPublishedFingerprint, work: work, pageInFlight: discoverPageInFlight) {
            discoverPublishedFingerprint = next.fingerprint
            discover = next.value?.excludingUnboundLive(LiveStationPrivacy.membership)
            if nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "discover"),
               next.value?.isLoadingPage != true { discoverPageInFlight = false }
            if nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "discover"),
               let value = next.value, value.items.isEmpty,
               !value.selectable.types.contains(where: { $0.selected }),
               let first = value.selectable.types.first {
                selectDiscover(first.request)
            }
        }
        publishNativeLegacyHistory(library: sample.library, continueWatching: sample.continueWatching,
            fields: work.fields, receipt: receipt, origin: origin, cwGeneration: cwGeneration)
        if let search = sample.search, let searchToken,
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "search"),
           acceptsTitleSample(searchToken) {
            if !search.isLoading, let query = searchPublication.activeQuery, let nativeFacade {
                searchPageOptions = nativeFacade.searchPageOptions(query: query, through: Self.searchLoadRangeEnd)
            } else {
                searchPageOptions = []
            }
            titleSearchRetry = search.interrupted
            searchIsLoading = search.isLoading
            if nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "search"),
               acceptsTitleSample(searchToken),
               !search.isLoading || !search.items.isEmpty {
                stationSearch = (searchToken, LiveStationAccess(), search.items, UUID(), receipt.registryGeneration)
                searchResults = displayedTitleMatches(search.items, token: searchToken, membership: LiveStationPrivacy.membership)
            }
        }
        if work.fields.contains("local_search"),
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "local_search") {
            searchSuggestions = sample.suggestions.excludingUnboundLive(LiveStationPrivacy.membership)
        }
    }

    @MainActor
    private func publishNativeLegacyContext(_ context: CoreCtx, managementContext: CoreCtx,
        rawAddons: [String: VortxJSON], receipt: VortxNativeCoreFacade.ChangeReceipt,
        origin: NativeCallbackOrigin) {
        let owns = {
            self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx")
                && self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "addon_management")
        }
        guard owns() else { return }
        let typed = context.profile.addons
        if !CatalogPrefsStore.order().isEmpty {
            ensureCatalogOrderRangeLoaded(installedCatalogTotal:
                typed.reduce(0) { $0 + $1.manifest.catalogs.count })
            guard owns() else { return }
        }
        // Any is constructed only in actor-local legacy storage; no JSON parse runs here.
        var raw: [String: [String: Any]] = [:]
        for (url, value) in rawAddons {
            if let descriptor = Self.nativeLegacyFoundationValue(value) as? [String: Any] {
                raw[url] = descriptor
            }
        }
        guard owns() else { return }
        AddonMetaGate.publish(typed.contains { $0.providesTMDBMeta })
        guard owns() else { return }
        rawAddonsByUrl = raw
        guard owns() else { return }
        managedAddons = managementContext.profile.addons
        guard owns() else { return }
        refreshLocalMatches()
        addons = typed // no old-context state-write tail follows this synchronous setter
    }

    /// Real shared publication seam for source callbacks and explicit HOST seed workers.
    /// It carries the original Facade receipt through both setters and actual history proof.
    @MainActor
    private func publishNativeLegacyHistory(library value: CoreLibrary?, continueWatching preview: CoreCWPreview?,
        fields: Set<String>, receipt: VortxNativeCoreFacade.ChangeReceipt,
        origin: NativeCallbackOrigin, cwGeneration: Int?) {
        if fields.contains("library"),
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "library"),
           CredentialScopeRegistry.shared.isCurrent(origin.credential) {
            if let inFlight = libraryLoadInFlight?.owner,
               inFlight.credential == origin.credential,
               inFlight.profileID?.uuidString == receipt.profileID,
               inFlight.installation == origin.installation {
                libraryLoadInFlight = nil
            }
            searchLibrary = nil
            library = value?.excludingUnboundLive(LiveStationPrivacy.membership)
            VXProbe.log("library", "published decoded=\(value != nil) items=\(value?.catalog.count ?? 0)")
            if value != nil,
               nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "library"),
               CredentialScopeRegistry.shared.isCurrent(origin.credential) {
                let owner = NativeLibraryOwner(source: receipt.sourceID,
                    installation: nativeFacadeLock.withLock { nativeInstallGeneration },
                    account: receipt.accountGeneration, selection: receipt.profileGeneration,
                    profile: receipt.profileID, credential: origin.credential)
                searchLibrary = (owner, UUID())
                refreshLocalMatches()
                recordAcceptedHistoryReceipt(fields: ["library"],
                    publicationToken: origin.publication, credentialCapture: origin.credential)
            }
        }
        if let cwGeneration,
           (fields.contains("continue_watching_preview")
                || (fields.contains("library") && !origin.playerWasActive)),
           nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "continue_watching_preview"),
           CredentialScopeRegistry.shared.isCurrent(origin.credential) {
            continueWatchingRebuildLock.lock()
            let isLatest = cwGeneration == continueWatchingRebuildGeneration
            continueWatchingRebuildLock.unlock()
            if isLatest {
                continueWatching = preview?.items.excludingUnboundLive(LiveStationPrivacy.membership) ?? []
                continueWatchingRebuildLock.lock()
                let stillLatest = cwGeneration == continueWatchingRebuildGeneration
                continueWatchingRebuildLock.unlock()
                if preview != nil, stillLatest,
                   nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "continue_watching_preview"),
                   CredentialScopeRegistry.shared.isCurrent(origin.credential) {
                    recordAcceptedHistoryReceipt(fields: ["continue_watching_preview"],
                        publicationToken: origin.publication, credentialCapture: origin.credential)
                    #if os(tvOS)
                    TopShelfSnapshotWriter.refreshPendingPublication()
                    #endif
                }
            }
        }
    }

    @MainActor
    private static func nativeLegacyFoundationValue(_ value: VortxJSON) -> Any {
        switch value {
        case .object(let fields): return fields.mapValues { nativeLegacyFoundationValue($0) }
        case .array(let values): return values.map { nativeLegacyFoundationValue($0) }
        case .string(let value): return value
        case .integer(let value): return value
        case .unsigned(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .null: return NSNull()
        }
    }

    @MainActor
    private func scheduleNativeLegacyBoard(receipt: VortxNativeCoreFacade.ChangeReceipt,
                                            origin: NativeCallbackOrigin) {
        guard nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
              nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
        let originalWork = boardRebuildWork
        boardRebuildWork = nil
        originalWork?.cancel()
        guard nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
              nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
        let preferences = NativeLegacyBoardPreferences(disabled: ProfileStore.activeDisabledAddons(),
            hidden: CatalogPrefsStore.hidden(), order: CatalogOrderSnapshot(CatalogPrefsStore.order()))
        let publish: @MainActor @Sendable (NativeLegacyBoardSample) -> Void = { [weak self] sample in
            guard let self,
                  self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
                  self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
            self.reconcileBoardRowPagination(sample.state)
            guard self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
                  self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
            self.boardCatalogTotal = sample.state?.catalogs.count ?? 0
            self.homeCatalogueIndex = sample.index
            self.homeCatalogueOwner = HomeCatalogueStore.shared.planningOwner
            #if os(tvOS)
            // The synchronous publisher first announces the old board. Never pair it with the new grant.
            self.shelfCatalogBoard = nil
            #endif
            self.stationViewer = LiveStationAccess()
            self.searchBoardReader = self.captureNativeAcceptedNavigationTarget()
            self.refreshLocalMatches()
            self.stationInventory = sample.rows
            self.boardRows = sample.rows.excludingUnboundLive(LiveStationPrivacy.membership)
            guard self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
                  self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
            self.refreshLiveProtection(boardRefresh: true)
            guard self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
                  self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
            self.homeReleaseBoard = sample.releaseBoard
            #if os(tvOS)
            if self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "addon_management") {
                self.shelfCatalogBoard = sample.shelf
            }
            #endif
            self.boardPageInFlight = false
            self.refreshHomeCatalogueDemand()
            if !CatalogPrefsStore.order().isEmpty {
                self.ensureCatalogOrderRangeLoaded(installedCatalogTotal: 0)
                guard self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
                      self.nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
            }
        }
        let work = DispatchWorkItem {
            Task.detached(priority: .userInitiated) {
                let sample = Self.prepareNativeLegacyBoard(receipt: receipt, preferences: preferences)
                await publish(sample)
            }
        }
        guard nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "board"),
              nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: "ctx") else { return }
        boardRebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.boardRebuildDebounce, execute: work)
    }

    private static func prepareNativeLegacyBoard(receipt: VortxNativeCoreFacade.ChangeReceipt,
                                                  preferences: NativeLegacyBoardPreferences) -> NativeLegacyBoardSample {
        let board = nativeLegacyDecode(CoreBoardState.self, value: receipt.values["board"])
        let context = nativeLegacyDecode(CoreCtx.self, value: receipt.values["ctx"])
        var titles: [String: String] = [:]
        for addon in context?.profile.addons ?? [] {
            for catalog in addon.manifest.catalogs {
                let key = catalogKey(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                titles[key] = displayCatalogTitle(name: catalog.name ?? catalog.id, type: catalog.type)
            }
        }
        let ghostBases = tombstonedBases(in: context?.profile.addons ?? [])
        var rows: [CoreBoardRow] = []
        for (engineIndex, catalog) in (board?.catalogs ?? []).enumerated() {
            guard let request = catalog.first?.request,
                  !preferences.disabled.contains(ProfileAddonPreferencesPolicy.identity(request.base)),
                  !ghostBases.contains(AddonTombstones.normalize(request.base)) else { continue }
            let items = catalog.compactMap { $0.content?.ready }.flatMap { $0 }
            if items.isEmpty {
                guard case .err = catalog.last?.content, catalog.last?.pageGeneration != nil else { continue }
            }
            let key = catalogKey(base: request.base, type: request.path.type, id: request.path.id)
            guard !preferences.hidden.contains(key) else { continue }
            var row = CoreBoardRow(id: key, title: titles[key] ?? request.path.id,
                                   type: request.path.type, items: items, engineIndex: engineIndex)
            row.pageGeneration = catalog.last?.pageGeneration
            row.pageIncomplete = catalog.contains { $0.content?.ready == nil }
            if case .err = catalog.last?.content { row.pageFailed = true }
            rows.append(row)
        }
        let ordered = rows.enumerated().sorted { lhs, rhs in
            let left = preferences.order.rank(lhs.element.id), right = preferences.order.rank(rhs.element.id)
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
        let index = board.map { HomeCatalogueIndex(board: $0, disabled: preferences.disabled) }
        #if os(tvOS)
        return .init(releaseBoard: .init(receipt), state: board, index: index, rows: ordered, shelf: NativeShelfCatalogBoard(receipt: receipt, board: board))
        #else
        return .init(releaseBoard: .init(receipt), state: board, index: index, rows: ordered)
        #endif
    }


    // MARK: meta_details coalesce + diff

    /// Coalesce a burst of `meta_details` emits into ONE trailing decode+diff. Called from the worker
    /// thread on every emit; it hops to the main actor (where the debounce state lives), cancels any
    /// pending work, and schedules a single decode ~90 ms after the last emit. The decode runs off-main;
    /// it republishes `metaDetails` ONLY when something the UI or `streamGroups(forStreamId:)` actually
    /// needs has changed (the loaded meta id, the ready-stream set, or the library/watched bits), so an
    /// identical re-emit of the same 1757-row payload during source search republishes nothing. An
    /// episode switch or a fresh Load changes the meta id / stream set, so its republish always lands
    /// within one debounce window, keeping in-player next-episode / binge auto-advance intact.


    private static func appleCWMetaRefreshIsSettled(_ details: CoreMetaDetails?,
                                                    libraryID: String, streamID: String) -> Bool {
        details?.appleCWTerminalFullMeta(for: libraryID, streamID: streamID) != nil
    }

    /// Compare the complete decoded projection, not only its preferred Ready item.
    /// Decoder-equivalent byte counts and unordered watched membership remain quiet;
    /// provider/request/retained/loading/library changes cannot hide behind one ID.
    private static func metaDetailsNeedsRepublish(current: CoreMetaDetails?, next: CoreMetaDetails?) -> Bool {
        current != next
    }

    /// A library event carries library/watch facts, not authority to replace a newer provider or
    /// source payload. Missing/malformed/unloaded metadata cannot clear a resident detail. Compare
    /// the entire library value (including resume and display fields), retaining watched-set semantics.
    private static func libraryMetaDetailsUpdate(current: CoreMetaDetails?, next: CoreMetaDetails?) -> CoreMetaDetails? {
        guard let current, let next, let selection = current.selected,
              selection == next.selected,
              current.libraryItem != next.libraryItem || current.watchedIds != next.watchedIds else { return nil }
        return CoreMetaDetails(selected: current.selected, metaItems: current.metaItems,
            streams: current.streams, metaStreams: current.metaStreams,
            libraryItem: next.libraryItem, watchedVideoIds: next.watchedVideoIds)
    }

    /// True when a republish changed something the SOURCE LIST derives from: presence, the loaded
    /// meta id, or the per-group ready-stream signature. Library/watched/progress-only republishes
    /// return false, so `streamsEpoch` (the source-list rebuild key) never bumps on a ~20s progress
    /// save while the stream set is unchanged.
    private static func metaDetailsStreamsChanged(current: CoreMetaDetails?, next: CoreMetaDetails?) -> Bool {
        guard let current, let next else { return (current != nil) != (next != nil) }
        if current.selected != next.selected { return true }
        if current.meta?.id != next.meta?.id { return true }
        // Both surfaces, matching metaDetailsNeedsRepublish: a metaStreams arrival must bump streamsEpoch.
        return !streamSetsEqual(current.allStreamGroups, next.allStreamGroups)
    }

    /// Compare the decoded source values, including their provider and request identity. Equal counts
    /// do not mean equal sources: a refreshed URL, proxy header or torrent file selector must replace
    /// the resident value even when the provider still returns exactly one row. Full CoreStream
    /// equality also covers fields deliberately omitted from its display id. Compare in memory only;
    /// configured URLs and headers must never become a logged or persisted signature.
    private static func streamSetsEqual(_ current: [CoreStreamGroup], _ next: [CoreStreamGroup]) -> Bool {
        guard current.count == next.count else { return false }
        for (old, new) in zip(current, next) {
            guard old.request.base == new.request.base,
                  old.request.path.resource == new.request.path.resource,
                  old.request.path.type == new.request.path.type,
                  old.request.path.id == new.request.path.id else { return false }
            switch (old.content, new.content) {
            case let (.ready(oldStreams)?, .ready(newStreams)?):
                guard oldStreams == newStreams else { return false }
            case (.loading?, .loading?), (.err?, .err?), (.none, .none):
                break
            default:
                return false
            }
        }
        return true
    }

    // MARK: Board assembly

    /// Coalesce a burst of `board` / `ctx` emits into ONE board rebuild. Called from the worker thread on every
    /// such emit; it hops to the main actor (where the debounce state lives), cancels any pending rebuild, and
    /// schedules a single trailing one ~80 ms after the last emit. The rebuild's heavy JSON decode
    /// (`buildBoardRows`) runs off the main thread; only the `boardRows` assignment lands on main. Net effect:
    /// the launch/page-land storm that used to fire N full decodes + N republishes now fires exactly one.


    /// Build titled board rows: merge each catalog's ready pages into one item list and resolve a
    /// human title from the installed-addon manifests. Rows with no loaded items are skipped, so they
    /// appear as their content arrives (no empty placeholders).
    @MainActor
    private func buildBoardRows() -> [CoreBoardRow] {
        guard let board = decode(CoreBoardState.self, field: "board") else { return [] }
        return buildBoardRows(board)
    }
    @MainActor
    private func buildBoardRows(_ board: CoreBoardState) -> [CoreBoardRow] {
        let titles = catalogTitleMap()
        let disabledAddons = ProfileStore.activeDisabledAddons()   // per-profile add-on set, hoisted once
        let hiddenCatalogs = CatalogPrefsStore.hidden()
        let savedOrder = CatalogOrderSnapshot(CatalogPrefsStore.order())
        // Removed-but-engine-retained add-ons (see `tombstonedBases`): their rows must not render on
        // Home, matching the catalog manager filter, or a removed add-on's rows would ghost with no
        // manager entry left to hide them (#121).
        let ghostBases = Self.tombstonedBases(in: decode(CoreCtx.self, field: "ctx")?.profile.addons ?? [])
        var rows: [CoreBoardRow] = []
        for (engineIndex, catalog) in board.catalogs.enumerated() {
            guard let request = catalog.first?.request else { continue }
            guard !disabledAddons.contains(ProfileAddonPreferencesPolicy.identity(request.base)) else { continue }
            guard !ghostBases.contains(AddonTombstones.normalize(request.base)) else { continue }
            let items = catalog.compactMap { $0.content?.ready }.flatMap { $0 }
            if items.isEmpty {
                guard case .err = catalog.last?.content, catalog.last?.pageGeneration != nil else { continue }
            }
            let key = Self.catalogKey(base: request.base, type: request.path.type, id: request.path.id)
            if hiddenCatalogs.contains(key) { continue }   // user hid this catalog row (catalog manager)
            var row = CoreBoardRow(id: key, title: titles[key] ?? request.path.id,
                                   type: request.path.type, items: items, engineIndex: engineIndex)
            row.pageGeneration = catalog.last?.pageGeneration
            row.pageIncomplete = catalog.contains { $0.content?.ready == nil }
            if case .err = catalog.last?.content { row.pageFailed = true }
            rows.append(row)
        }
        // Apply the user's catalog order; unlisted catalogs keep the engine's relative order after the listed ones.
        return rows.enumerated().sorted { a, b in
            let ra = savedOrder.rank(a.element.id), rb = savedOrder.rank(b.element.id)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// One catalog an installed add-on provides, for the catalog manager editor.
    struct CatalogInfo: Identifiable {
        let key: String
        let title: String
        let addonName: String
        let type: String
        var id: String { key }
    }

    /// Every catalog the installed add-ons provide (deduped by key), titled the same way the board is.
    /// Excludes the catalogs of REMOVED add-ons the engine still holds (see `tombstonedBases`), so the
    /// catalog manager never lists a ghost entry for an add-on the user uninstalled (#121).
    @MainActor
    var allCatalogs: [CatalogInfo] {
        let restricted = LiveStationPrivacy.restrictsListings || LiveStationPrivacy.settingsLocked
        return installedCatalogs(includeTombstoned: false, includeDisabled: false)
            .excludingUnboundLive(restricted, type: \.type)
    }

    /// Normalized transport URLs of engine-ctx add-ons the user REMOVED (durable `AddonTombstones`)
    /// that are still present in the engine collection. In the pull-only default (mirror OFF with a
    /// live Stremio session) `uninstallAddon`/`refreshAddons` intentionally leave the engine collection
    /// (and the user's Stremio account) intact and only suppress the add-on from the published `addons`
    /// list, so every other ctx-derived read surface (the Home board rows, the catalog manager list)
    /// must subtract this set too, or a removed add-on's catalogs ghost forever (#121). Read-side only:
    /// stored hide/order prefs for a ghost key stay intact, so a genuine reinstall gets the user's old
    /// catalog prefs back. PROTECTED stubs (Cinemeta, Local Files) are never suppressed; a removable
    /// official add-on the user deleted IS, mirroring `refreshAddons` (#137).
    private static func tombstonedBases(in addons: [CoreDescriptor]) -> Set<String> {
        return [] // native installed membership already applies its own account/profile tombstones
    }

    /// The enumeration behind `allCatalogs`. `includeTombstoned: true` keeps the catalogs of removed
    /// add-ons the engine still holds, and `includeDisabled: true` keeps the catalogs of add-ons the
    /// active profile disabled: `ensureLiveCatalogsLoaded` needs that RAW count because both kinds of
    /// catalog still occupy engine board indices, so widening the board by a filtered count could
    /// leave trailing live catalogs outside the range-loaded window.
    @MainActor
    private func installedCatalogs(includeTombstoned: Bool, includeDisabled: Bool) -> [CatalogInfo] {
        guard let ctx = decode(CoreCtx.self, field: "ctx") else { return [] }
        var out: [CatalogInfo] = []
        var seen = Set<String>()
        let disabledAddons: Set<String> = includeDisabled ? [] : ProfileStore.activeDisabledAddons()   // per-profile add-on set, hoisted once
        let ghostBases: Set<String> = includeTombstoned ? [] : Self.tombstonedBases(in: ctx.profile.addons)
        for addon in ctx.profile.addons {
            guard !disabledAddons.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)) else { continue }
            guard !ghostBases.contains(AddonTombstones.normalize(addon.transportUrl)) else { continue }
            for catalog in addon.manifest.catalogs where includeDisabled || catalog.permitsHome {
                let key = Self.catalogKey(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                guard seen.insert(key).inserted else { continue }
                out.append(CatalogInfo(key: key,
                                       title: Self.displayCatalogTitle(name: catalog.name ?? catalog.id, type: catalog.type),
                                       addonName: addon.manifest.name, type: catalog.type))
            }
        }
        return out
    }

    /// Rebuild the board (e.g. after a catalog-preference change) and republish on the main queue.
    @MainActor
    func rebuildBoardRows() {
        let publicationToken = capturePublicationToken()
        let rows = buildBoardRows()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.publicationStillCurrent(publicationToken) else { return }
            self.stationViewer = LiveStationAccess()
            self.searchBoardReader = self.captureNativeAcceptedNavigationTarget()
            self.refreshLocalMatches()
            self.stationInventory = rows
            self.boardRows = rows.excludingUnboundLive(LiveStationPrivacy.membership)
            guard self.publicationStillCurrent(publicationToken) else { return }
            self.refreshLiveProtection(boardRefresh: true)
            self.refreshHomeCatalogueDemand()
        }
    }

    /// Raw membership is needed to detect duplicate stations across protected groups.
    /// UI, guide and playback must resolve selections through LiveStationAccess.
    @MainActor
    var liveBoardRows: [CoreBoardRow] {
        guard stationViewer?.isCurrentViewer == true else { return [] }
        return stationInventory.filter { LiveTypes.contains($0.type) }
    }

    /// The ordinary, lock-filtered board may briefly outlive its original viewer.
    @MainActor var liveOnDemandRows: [CoreBoardRow] {
        guard stationViewer?.isCurrentViewer == true else { return [] }
        return boardRows
    }

    /// Invalidate already-published, unbound content synchronously. A subscriber can
    /// switch profiles during any setter, so never replay the previous viewer's rows.
    @MainActor func refreshLiveProtection(boardRefresh: Bool = false) {
        let target = PlaybackMutationTarget.capture(core: self)
        let revision = LiveTVPreferences.shared.layoutRevision
        func current() -> Bool {
            target.stillOwnsCurrentContext(core: self) && revision == LiveTVPreferences.shared.layoutRevision
        }
        let membership = LiveStationPrivacy.membership
        guard current() else { return }
        let changed = LiveStationPrivacy.shared.publish(membership)
        guard current() else { return }
        if !boardRefresh { boardRows = stationInventory.excludingUnboundLive(membership) }
        guard current(), !boardRefresh || changed else { return }
        discoverPublishedFingerprint = nil
        #if os(tvOS)
        defer {
            if current() { TopShelfSnapshotWriter.publishCurrent() }
        }
        #endif
        if let stationSearch, stationSearch.viewer.isCurrentViewer, searchPublication.accepts(stationSearch.token) {
            searchResults = displayedTitleMatches(stationSearch.items, token: stationSearch.token, membership: membership)
        } else if membership.restricted {
            searchResults = searchResults.excludingUnboundLive(membership)
        }
        guard current(), membership.restricted else { return }
        discover = discover?.excludingUnboundLive(membership)
        guard current() else { return }
        searchSuggestions = searchSuggestions.excludingUnboundLive(membership)
        guard current() else { return }
        library = library?.excludingUnboundLive(membership)
        guard current() else { return }
        continueWatching = continueWatching.excludingUnboundLive(membership)
        guard current() else { return }
        if let details = metaDetails, let selection = details.selected {
            if LiveTypes.contains(selection.metaPath.type) {
                if !boardRefresh || !LiveStationPrivacy.permitsLookup(type: selection.metaPath.type,
                    id: selection.metaPath.id, provider: selection.liveProvider) { unloadMeta() }
            } else if Self.protectedMetadata(details, membership: membership) != details {
                // Retire the old frame and its outstanding source callbacks together.
                unloadMeta()
            }
        }
    }

    #if os(tvOS)
    /// The enabled resource list omits flags. Join it to the management inventory from the
    /// same accepted board, never to a later account or a disabled provider. A configured
    /// third-party catalog cannot become public by setting its own "protected" flag.
    private struct NativeShelfCatalogBoard: Sendable {
        static let base = "https://v3-cinemeta.strem.io/manifest.json"
        let publication = UUID()
        let sourceID, accountGeneration, profileGeneration, registryGeneration: UUID
        let profileID: String
        let keys: [Int: (id: String, generation: String)]

        func includes(_ row: CoreBoardRow) -> Bool {
            guard let key = keys[row.engineIndex] else { return false }
            return key.id == row.id && key.generation == row.pageGeneration && !row.items.isEmpty
        }

        init(receipt: VortxNativeCoreFacade.ChangeReceipt, board: CoreBoardState?) {
            sourceID = receipt.sourceID
            accountGeneration = receipt.accountGeneration
            profileGeneration = receipt.profileGeneration
            registryGeneration = receipt.registryGeneration
            profileID = receipt.profileID
            func descriptor(_ field: String) -> VortxJSON? {
                let matches = receipt.values[field]?["profile"]?["addons"]?.array?.filter {
                    $0["transportUrl"] == .string(Self.base)
                }
                return matches?.count == 1 ? matches?.first : nil
            }
            guard receipt.values["board"]?["selected"]?["extra"] == .array([]),
                  let active = descriptor("ctx"), let installed = descriptor("addon_management"),
                  installed["flags"]?["protected"] == .bool(true), let manifest = active["manifest"],
                  manifest == installed["manifest"], manifest["id"] == .string("com.linvo.cinemeta"),
                  let catalogs = manifest["catalogs"]?.array else { keys = [:]; return }
            var admitted: [Int: (id: String, generation: String)] = [:]
            for (index, pages) in (board?.catalogs ?? []).enumerated() {
                guard let generation = pages.last?.pageGeneration, !generation.isEmpty,
                      let path = pages.first?.request.path, path.type == "movie" || path.type == "series",
                      !path.id.isEmpty, !path.id.contains("|"),
                      catalogs.contains(where: { $0["type"] == .string(path.type) && $0["id"] == .string(path.id) }),
                      pages.allSatisfy({ page in
                          let request = page.request
                          return request.base == Self.base && request.path.resource == "catalog"
                              && request.path.type == path.type && request.path.id == path.id
                      }) else { continue }
                admitted[index] = (CoreBridge.catalogKey(base: Self.base, type: path.type, id: path.id), generation)
            }
            keys = admitted
        }
    }

    @MainActor private var currentShelfBoard: NativeShelfCatalogBoard? {
        guard let board = shelfCatalogBoard, !board.keys.isEmpty,
              let target = captureNativeAcceptedNavigationTarget(),
              target.navigation.owner.facade.sourceID == board.sourceID,
              target.receipt.owner.accountGeneration == board.accountGeneration,
              target.receipt.owner.profileID == board.profileID,
              target.receipt.owner.profileGeneration == board.profileGeneration,
              target.receipt.registry.generation == board.registryGeneration,
              !ProfileStore.activeDisabledAddons().contains(NativeShelfCatalogBoard.base) else { return nil }
        return board
    }

    struct ShelfCatalogPublication: Sendable, Equatable {
        let receipt: UUID
        let visibleIndices: [Int]
    }

    @MainActor var shelfCatalogPublication: ShelfCatalogPublication? {
        guard let board = currentShelfBoard else { return nil }
        let visible = boardRows.compactMap { board.includes($0) ? $0.engineIndex : nil }
        return visible.isEmpty ? nil : .init(receipt: board.publication, visibleIndices: visible)
    }

    /// Only Home rows from the accepted, still enabled built-in catalog can reach the shelf.
    @MainActor
    func builtInCatalogRows() -> [CoreBoardRow] {
        guard let board = currentShelfBoard else { return [] }
        return boardRows.filter(board.includes)
    }
    #endif

    /// `{base|type|id → "Catalog name"}` from the installed addons' manifests. The addon's own catalog
    /// name is already descriptive (e.g. "Debridio TMDB - Trending Movies"), so we don't prefix the
    /// addon name.
    @MainActor
    private func catalogTitleMap() -> [String: String] {
        guard let ctx = decode(CoreCtx.self, field: "ctx") else { return [:] }
        var map: [String: String] = [:]
        for addon in ctx.profile.addons {
            for catalog in addon.manifest.catalogs {
                let key = Self.catalogKey(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                map[key] = Self.displayCatalogTitle(name: catalog.name ?? catalog.id, type: catalog.type)
            }
        }
        return map
    }

    /// Distinguish same-named movie/series catalogs, addons routinely name both "Trending", which renders
    /// as two identical "Trending" rows. Append the content type unless the name already says it (so an
    /// already-descriptive "… Trending Movies" isn't doubled).
    private static func displayCatalogTitle(name: String, type: String) -> String {
        let lower = name.lowercased()
        let t = type.lowercased()
        let label: String
        switch t {
        case "movie":   label = "Movies"
        case "series":  label = "Shows"
        case "channel": label = "Channels"
        case "tv":      label = "TV"
        default:        return AddonTerms.localize(name)
        }
        // Capture the add-on's category name + content-type label and localize each against our own term
        // dictionary (Stremio does the same); unknown add-on names pass through unchanged.
        if lower.contains(t) || lower.contains(label.lowercased()) { return AddonTerms.localize(name) }
        // Prefer a real whole-phrase translation ("Popular Shows" -> fr "Séries populaires") before
        // falling back to word-wise concatenation. Concatenating the individually-localized words
        // keeps English adjective/noun order ("Populaires émissions"), which is wrong in French and
        // other adjective-after-noun languages; the phrase key preserves natural grammar, and the
        // nil fallback keeps locales without a phrase byte-identical to the old output (#203).
        let phrase = "\(name) \(label)"
        if let whole = AddonTerms.localizeWhole(phrase) { return whole }
        return "\(AddonTerms.localize(name)) \(AddonTerms.localize(label))"
    }

    private static func catalogKey(base: String, type: String, id: String) -> String {
        "\(base)|\(type)|\(id)"
    }

    /// The engine's persisted-state directory: the SINGLE source of truth for where stremio-core
    /// keeps its buckets. `start()` hands this exact directory to the engine; `WatchedIndex` reads
    /// the persisted library buckets (library_recent.json / library.json) from it. Any reader must
    /// consume THIS, never re-derive the path, so relocating it here can never silently strand a
    /// reader on the old path (#111 review).
    static let storageDirURL: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("stremio-core", isDirectory: true)

    /// Create-if-needed and return the engine-facing path for a directory URL (the C init takes
    /// plain paths).
    private static func makeDir(at url: URL) -> String {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private static func makeDir(_ directory: FileManager.SearchPathDirectory, _ name: String) -> String {
        let base = FileManager.default.urls(for: directory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.path
    }
}

// MARK: - Search suggestions

extension CoreBridge {
    /// Autocomplete titles for `.searchSuggestions`, shared between tvOS and iOS/macOS search.
    ///
    /// Priority order:
    /// 1. Continue-watching titles that substring-match (personal, small, high signal).
    /// 2. Engine suggestion catalog, interleaved movie/series (may be empty depending on addons).
    /// 3. Current search results, interleaved by type (primary source when engine catalog is empty).
    /// 4. Home board rows as a last-resort fallback.
    ///
    /// All sources are filtered to titles that contain `query` as a case/diacritic-insensitive
    /// substring. The engine's suggestion API does fuzzy/related matching and can return unrelated
    /// titles; the substring guard drops them client-side. Results are capped at 10.
    @MainActor
    func searchSuggestionTitles(for query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var seen = Set<String>()
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        func keep(_ title: String) -> Bool {
            title.caseInsensitiveCompare(trimmed) != .orderedSame
                && title.range(of: trimmed, options: opts) != nil
                && seen.insert(title).inserted
        }

        func interleaved<T>(from items: [T], typeAt: KeyPath<T, String>, nameAt: KeyPath<T, String>) -> [String] {
            // Station discovery uses the visible, provider-bound local row.
            // Never send a private station alias back as a suggested query.
            let filtered = items.filter { !LiveGuideChannel.isLinearType($0[keyPath: typeAt]) && keep($0[keyPath: nameAt]) }
            let movies = filtered.filter { $0[keyPath: typeAt] == "movie" }
            let series = filtered.filter { $0[keyPath: typeAt] == "series" }
            let other  = filtered.filter { $0[keyPath: typeAt] != "movie" && $0[keyPath: typeAt] != "series" }
            var mixed: [String] = []
            for i in 0..<max(movies.count, series.count) {
                if i < movies.count { mixed.append(movies[i][keyPath: nameAt]) }
                if i < series.count { mixed.append(series[i][keyPath: nameAt]) }
            }
            return mixed + other.map { $0[keyPath: nameAt] }
        }

        let watching     = continueWatching.filter { !LiveGuideChannel.isLinearType($0.type) }.map(\.name).filter { keep($0) }
        let engineMixed  = interleaved(from: searchSuggestions, typeAt: \.type, nameAt: \.name)
        let resultsMixed = interleaved(from: searchResults,     typeAt: \.type, nameAt: \.name)
        // Home remains unchanged. Its cached titles are suggestions only for the
        // current viewer's still-enabled search sources.
        guard let searchBoardReader, nativeAcceptedNavigationTargetIsCurrent(searchBoardReader),
              seen.count < 10 else { return Array((watching + engineMixed + resultsMixed).prefix(10)) }
        let allowedRows = searchableHomeRows()
        let board = boardRows.flatMap { row -> [String] in
            guard !LiveGuideChannel.isLinearType(row.type), let choice = allowedRows[row.id] else { return [] }
            return row.items.compactMap { !$0.indicatesLive && !$0.hiddenFromTitleResults
                && !LiveGuideChannel.isLinearType($0.type) && choice.allows($0.type) && keep($0.name) ? $0.name : nil }
        }

        return Array((watching + engineMixed + resultsMixed + board).prefix(10))
    }
}


// MARK: - Captured Xperience host-profile adapter
extension CoreBridge {
    static let xperienceContextChangedNote = Notification.Name("vortx.xperienceContextChanged")
    struct NativeXperienceTarget {
        fileprivate let owner: NativeWatchlistTarget
        fileprivate let registry: VortxNativeCoreFacade.RegistryBinding
        fileprivate let authority: NativeXperienceCommitAuthority
        fileprivate let lifetime: XperienceImportLifetime
    }
    /// Lock-only worker receipt. Credential publication cannot overtake the checkpoint because it
    /// shares the Outbox mutation lease with bind/clear; installation swap shares nativeFacadeLock.
    fileprivate final class NativeXperienceCommitAuthority: VortxMutationAuthority, @unchecked Sendable {
        private weak var core: CoreBridge?
        private let facade: VortxNativeCoreFacade
        private let credential: CredentialScopeRegistry.Capture
        private let installation: UUID
        private let lifetime: XperienceImportLifetime
        init(core: CoreBridge, target: NativeWatchlistTarget, lifetime: XperienceImportLifetime) {
            self.core = core; facade = target.facade
            credential = target.owner.credential; installation = target.owner.sessionGeneration
            self.lifetime = lifetime
        }
        func withActive(_ operation: () throws -> Void) throws {
            guard let publication = CredentialPublicationOutbox.beginMutation() else { throw VortxNativeError.superseded }
            defer { CredentialPublicationOutbox.endMutation(publication) }
            guard let core, CredentialScopeRegistry.shared.isCurrent(credential) else { throw VortxNativeError.superseded }
            try core.nativeFacadeLock.withLock {
                guard core.nativeFacadeStorage === facade, core.nativeCredentialCapture == credential,
                      core.nativeInstallGeneration == installation else { throw VortxNativeError.superseded }
                try lifetime.withActive(operation)
            }
        }
    }
    @MainActor func captureNativeXperienceTarget() throws -> NativeXperienceTarget {
        // No deferred preparation/recapture: if the exact original gesture cannot be admitted,
        // the user must retry it after native restore/profile publication is ready.
        guard let owner = captureNativeWatchlistTarget(), let registry = owner.facade.registryBinding,
              owner.facade.capturedHostProfileSnapshot(expected: owner.binding, registry: registry) != nil else {
            throw XperiencePersistenceFailure.unavailable
        }
        let lifetime = XperienceImportLifetime()
        return .init(owner: owner, registry: registry, authority: .init(core: self, target: owner, lifetime: lifetime), lifetime: lifetime)
    }
    @MainActor func retireNativeXperienceTarget(_ target: NativeXperienceTarget) {
        // Own-lock-only revocation. Release it before callers clear or publish UI state.
        target.lifetime.revoke()
    }
    @MainActor func nativeXperienceTargetIsCurrent(_ target: NativeXperienceTarget) -> Bool {
        target.lifetime.isActive && nativeWatchlistTargetIsCurrent(target.owner)
            && target.owner.facade.capturedHostProfileSnapshot(expected: target.owner.binding, registry: target.registry) != nil
    }
    // Receipt-only check: a successful save retires its edit lifetime, but may still certify
    // the same original account/profile/installation/registry for secure connection readback.
    @MainActor func nativeXperienceContextIsCurrent(_ target: NativeXperienceTarget) -> Bool {
        nativeWatchlistTargetIsCurrent(target.owner)
            && target.owner.facade.capturedHostProfileSnapshot(expected: target.owner.binding,
                                                              registry: target.registry) != nil
    }
    @MainActor func nativeCurationRegisters() throws -> [String: VortxJSON] {
        guard let facade = nativeFacade, let snapshot = facade.profileSnapshot(),
              case .string(let id) = snapshot.state["activeProfileId"], let profile = UUID(uuidString: id),
              ProfileStore.shared.activeID == profile,
              case .object(let fields) = snapshot.host["profiles"]?[profile.uuidString]?["fields"] else {
            throw CurationFailure.unavailable
        }
        return fields
    }

    @MainActor func nativeCurationRegisters(target: NativeXperienceTarget) throws -> [String: VortxJSON] {
        guard nativeXperienceTargetIsCurrent(target),
              let snapshot = target.owner.facade.capturedHostProfileSnapshot(
                expected: target.owner.binding, registry: target.registry) else {
            throw CurationFailure.staleContext
        }
        return snapshot.registers
    }

    @MainActor func saveNativeCuration(_ edit: CurationNativeEdit, target: NativeXperienceTarget,
                                      validator: XperiencePreparedExport) async throws -> VortxJSON {
        try Task.checkCancellation()
        guard nativeXperienceTargetIsCurrent(target) else { throw CurationFailure.staleContext }
        // Decode/validate our bounded document again at the production seam. Native host admission
        // independently applies reserved-key/credential checks and full prospective export budget.
        _ = try CurationDocument(raw: edit.document.raw)
        let result = try await target.owner.facade.setCapturedHostProfileField(edit.nativeEdit,
            expected: target.owner.binding, registry: target.registry,
            sourceAuthority: target.authority, checkpointValidator: validator,
            admission: { fields in try edit.validateAdmission(fields) })
        guard nativeXperienceTargetIsCurrent(target) else { throw CurationFailure.staleContext }
        return result
    }

    @MainActor func saveNativeLegacyCuration(_ edit: VortxNativeHostFieldEdit, target: NativeXperienceTarget,
                                            validator: XperiencePreparedExport) async throws -> VortxJSON {
        try Task.checkCancellation()
        guard ForYouSync.isCollectionField(edit.field), nativeXperienceTargetIsCurrent(target) else {
            throw CurationFailure.staleContext
        }
        try ForYouSync.validate(edit.field, value: edit.value)
        let result = try await target.owner.facade.setCapturedHostProfileField(edit,
            expected: target.owner.binding, registry: target.registry,
            sourceAuthority: target.authority, checkpointValidator: validator)
        guard nativeXperienceTargetIsCurrent(target) else { throw CurationFailure.staleContext }
        return result
    }
    @MainActor func nativeXperienceSnapshot(target: NativeXperienceTarget) throws
        -> (registers: [String: VortxRawHostRegister], candidates: XperienceInstalledCatalogs.Snapshot) {
        guard target.lifetime.isActive, nativeWatchlistTargetIsCurrent(target.owner),
              let snapshot = target.owner.facade.capturedHostProfileSnapshot(expected: target.owner.binding, registry: target.registry) else {
            throw XperiencePersistenceFailure.staleContext
        }
        return (snapshot.rawRegisters,
                try XperienceInstalledCatalogs.project(snapshot.registry))
    }
    @MainActor func prepareNativeXperienceExportBudget(target: NativeXperienceTarget) async throws -> XperiencePreparedExport {
        guard nativeXperienceTargetIsCurrent(target) else { throw XperiencePersistenceFailure.staleContext }
        return try await VortXSyncManager.shared.prepareXperienceExportBudget(capture: target.owner.owner.credential,
            sourceIsCurrent: { [weak self] in self?.nativeXperienceTargetIsCurrent(target) == true })
    }
    @MainActor func saveNativeXperienceImport(_ edit: XperienceImportNamespace.RawEdit, target: NativeXperienceTarget,
                                            validator: XperiencePreparedExport) async throws -> VortxRawHostRegister {
        try Task.checkCancellation()
        guard edit.field == XperienceImportNamespace.field(edit.namespace),
              nativeXperienceTargetIsCurrent(target) else { throw XperiencePersistenceFailure.staleContext }
        try XperienceImportPrivacy.validate(edit)
        let result = try await target.owner.facade.setCapturedRawHostProfileField(edit.nativeEdit,
            expected: target.owner.binding, registry: target.registry,
            sourceAuthority: target.authority, checkpointValidator: validator,
            admission: { fields in try XperienceNativeHostFieldAdmission.validate(edit, fields: fields) })
        guard nativeXperienceTargetIsCurrent(target) else { throw XperiencePersistenceFailure.staleContext }
        return result
    }
}

// Same-file CoreBridge extension. Reuses the existing account/install/credential
// commit authority and actual Facade FIFO; it does not introduce a second queue.
extension CoreBridge {
    struct NativeOwnerHistoryRead {
        fileprivate let owner: NativeWatchlistTarget
        fileprivate let registry: VortxNativeCoreFacade.RegistryBinding
        fileprivate let lifetime: XperienceImportLifetime
        let acknowledged: VortxNativeSession.OwnerHistoryCheckpointRead
    }

    @MainActor var hasOwnerHistorySession: Bool {
        guard let target = captureNativeWatchlistTarget() else { return false }
        return target.facade.hasOwnerHistorySession
    }

    @MainActor func captureNativeOwnerHistoryRead(capture: CredentialScopeRegistry.Capture,
        allowLegacyUpgrade: Bool = false) async throws
        -> NativeOwnerHistoryRead {
        guard let target = captureNativeWatchlistTarget(), target.owner.credential == capture,
              (target.facade.hasOwnerHistorySession || allowLegacyUpgrade), let registry = target.facade.registryBinding else {
            throw VortxNativeError.closed
        }
        let lifetime = XperienceImportLifetime()
        let source = NativeXperienceCommitAuthority(core: self, target: target, lifetime: lifetime)
        let read = try await target.facade.captureOwnerHistoryCheckpointRead(expected: target.binding,
            registry: registry, sourceAuthority: source)
        do {
            try read.originalRead.withActive {}
            guard nativeWatchlistTargetIsCurrent(target), target.facade.registryBinding == registry else {
                throw VortxNativeError.superseded
            }
            return .init(owner: target, registry: registry, lifetime: lifetime, acknowledged: read)
        } catch { read.originalRead.cancel(); lifetime.revoke(); throw error }
    }

    @MainActor func cancelNativeOwnerHistoryRead(_ read: NativeOwnerHistoryRead) {
        read.acknowledged.originalRead.cancel(); read.lifetime.revoke()
    }

    @MainActor func mergeNativeOwnerHistoryPeer(_ prepared: OwnerHistoryPeerPreparation,
        original: NativeOwnerHistoryRead, capture: CredentialScopeRegistry.Capture,
        hostEdits: [VortxNativeHostPreferences.Edit] = [],
        publicationSource: (any VortxMutationAuthority)? = nil) async throws -> PlaybackMutationTarget {
        try publicationSource?.withActive {}
        guard original.owner.owner.credential == capture,
              prepared.acknowledged.originalRead === original.acknowledged.originalRead,
              nativeWatchlistTargetIsCurrent(original.owner),
              original.owner.facade.registryBinding == original.registry else { throw VortxNativeError.superseded }
        #if os(tvOS)
        defer { protectTopShelfAfterMerge(original.owner.facade) }
        #endif
        let accepted = try await original.owner.facade.mergeOwnerHistoryPeer(prepared, hostEdits: hostEdits)
        // Continuation publication precedes the member's defer/finish. Wait for that
        // actual task to settle before taking an export read; never race its running slot.
        await original.owner.facade.settleNativeMutations()
        try publicationSource?.withActive {}
        // The accepted transaction may itself delete the initiating profile. Do not
        // require the old profile binding after its own real native publication; also
        // never substitute another facade/installation to make a failed merge succeed.
        guard CredentialScopeRegistry.shared.isCurrent(capture), !enginePublicationBlocked,
              nativeFacadeLock.withLock({ nativeFacadeStorage === original.owner.facade
                && nativeCredentialCapture == capture
                && nativeInstallGeneration == original.owner.owner.sessionGeneration }),
              original.owner.facade.isCurrentOwnerHistoryPeerCommit(accepted) else {
            throw VortxNativeError.superseded
        }
        try refreshNativeProfiles()
        guard original.owner.facade.isCurrentOwnerHistoryPeerCommit(accepted) else { throw VortxNativeError.superseded }
        return captureNativePlaybackTarget()
    }

    @MainActor func nativeOwnerHistoryCompleteAccount(_ original: NativeOwnerHistoryRead,
        writeV2: Bool) async throws -> Data {
        guard nativeWatchlistTargetIsCurrent(original.owner),
              original.owner.facade.registryBinding == original.registry else { throw VortxNativeError.superseded }
        let bytes = try await original.owner.facade.ownerHistoryCompleteAccount(
            read: original.acknowledged.originalRead, writeV2: writeV2)
        try original.acknowledged.originalRead.withActive {}
        guard nativeWatchlistTargetIsCurrent(original.owner),
              original.owner.facade.registryBinding == original.registry else { throw VortxNativeError.superseded }
        return bytes
    }
}

// Append in CoreBridge.swift; its existing private installation/credential fields stay private.
extension CoreBridge {
    @MainActor
    func captureNativeExternalCWRead(target: PlaybackMutationTarget) -> TraktNextEpisodeNativeLease? {
        guard case .native(let requested?) = target, let owner = captureNativeWatchlistTarget(),
              requested == owner.owner, let registry = owner.facade.registryBinding else { return nil }
        let authority = ExternalCWSourceAuthority(core: self, owner: owner)
        guard let read = try? owner.facade.captureExternalCWRead(expected: owner.binding, registry: registry,
            sourceAuthority: authority) else { return nil }
        return .init(metadata: [], isCurrent: { read.isCurrent() }, query: { targets in
                let verdicts = try await read.query(targets.map {
                    .init(key: $0.key, type: $0.type, metaId: $0.metaID, videoId: $0.videoID,
                          titleSpellings: $0.titleSpellings, season: $0.season, episode: $0.episode)
                })
                return verdicts.map { verdict in
                    let disposition: TraktNextEpisodeVerdict.Disposition
                    switch verdict.disposition {
                    case .eligible: disposition = .eligible
                    case .suppressed: disposition = .suppressed
                    case .unresolved: disposition = .unresolved
                    }
                    return .init(key: verdict.key, disposition: disposition)
                }
            }, prepareMetadata: { id in
                let metadata = try await read.prepareMetadata(id: id)
                return .init(id: metadata.id, type: metadata.type,
                    videos: metadata.videos.map { .init(id: $0.id, season: $0.season, episode: $0.episode) })
            })
    }
    private final class ExternalCWSourceAuthority: VortxMutationAuthority, @unchecked Sendable {
        private weak var core: CoreBridge?
        private let owner: NativeWatchlistTarget
        init(core: CoreBridge, owner: NativeWatchlistTarget) { self.core = core; self.owner = owner }
        func withActive(_ operation: () throws -> Void) throws {
            guard let token = CredentialPublicationOutbox.beginMutation() else { throw VortxNativeError.superseded }
            defer { CredentialPublicationOutbox.endMutation(token) }
            guard let core, CredentialScopeRegistry.shared.isCurrent(owner.owner.credential) else {
                throw VortxNativeError.superseded
            }
            try core.nativeFacadeLock.withLock {
                guard core.nativeFacadeStorage === owner.facade,
                      core.nativeCredentialCapture == owner.owner.credential,
                      core.nativeInstallGeneration == owner.owner.sessionGeneration,
                      core.nativePublishedAccountGeneration == owner.binding.accountGeneration,
                      owner.facade.watchlistBinding == owner.binding else { throw VortxNativeError.superseded }
                try operation()
            }
        }
    }
}
extension CoreBridge {
    @MainActor private final class NativeMetadataBootstrapContinuation {
        private weak var core: CoreBridge?
        init(_ core: CoreBridge) { self.core = core }
        func restore(previous: VortxNativeCoreFacade?, original: NativeMetadataBoundaryRetirement) async {
            await CredentialPublicationOutbox.waitForSubtitleRetirement(original.subtitle)
            CredentialPublicationOutbox.finishSubtitleRetirement(original.subtitle)
            await previous?.shutdown()
            guard let core, core.originalMetadataLifecycleIsCurrent(original.lifecycle) else { return }
            _ = await VortXSyncManager.shared.restoreNativeCheckpoint(credentialCapture: original.lifecycle.owner.credential)
        }
        func hydrate(previous: VortxNativeCoreFacade?, capture: CredentialScopeRegistry.Capture,
                     original: NativeMetadataBoundaryRetirement) async {
            await CredentialPublicationOutbox.waitForSubtitleRetirement(original.subtitle)
            CredentialPublicationOutbox.finishSubtitleRetirement(original.subtitle)
            await previous?.shutdown()
            guard let core, CredentialScopeRegistry.shared.isCurrent(capture),
                  capture == original.lifecycle.owner.credential, core.originalMetadataLifecycleIsCurrent(original.lifecycle) else { return }
            await VortXSyncManager.shared.hydrateEngineFromOwnedAddons(credentialCapture: capture)
        }
    }
    @MainActor private func receiveNativeCredentialBoundary() {
        let capture = CredentialScopeRegistry.shared.capture(), previous = nativeFacade
        let retirement = revokeNativeSession()
        let continuation = NativeMetadataBootstrapContinuation(self)
        Task { @MainActor in
            await continuation.hydrate(previous: previous, capture: capture, original: retirement)
        }
    }
}

// MARK: - Source-owned metadata presentation

private struct NativeMetadataSlotProposal: Equatable, Sendable {
    fileprivate let identity: UUID
}

private struct NativeMetadataEmissionIdentity: Sendable {
    private let state: OSAllocatedUnfairLock<UUID>
    init(_ identity: UUID) { state = .init(initialState: identity) }
    func replace(_ identity: UUID) { state.withLock { $0 = identity } }
    func accepts(_ identity: UUID) -> Bool { state.withLock { $0 == identity } }
}

extension CoreBridge {
    private struct NativeMetadataPresentationProposal: Sendable {
        let metadata: NativeMetadataSlotProposal
        let streams: NativeMetadataSlotProposal
    }

    /// This is policy at the real Bridge/Facade seam, NOT a mockable source
    /// receipt and NOT a property of the SDK-free presentation primitive.
    private enum NativeMetadataFrameAdmission: Sendable {
        case source(facade: VortxNativeCoreFacade, change: VortxNativeCoreFacade.ChangeReceipt,
                    selection: VortxNativeCoreFacade.MetadataSelectionReceipt, libraryOverlay: Bool)
        case host(facade: VortxNativeCoreFacade, selection: VortxNativeCoreFacade.MetadataSelectionReceipt)
        case localOriginal

        @MainActor
        func storePreparedFrame(_ store: @MainActor () -> Void) -> Bool {
            switch self {
            case let .source(facade, change, selection, libraryOverlay):
                return facade.storeOriginalMetadataPresentationFrame(change, selection: selection,
                    libraryOverlay: libraryOverlay, storePreparedFrame: store)
            case let .host(facade, selection):
                return facade.storeOriginalMetadataHostFrame(selection: selection, storePreparedFrame: store)
            case .localOriginal:
                store()
                return true
            }
        }
    }

    private struct NativeMetadataPresentationFrame: Sendable {
        let details: CoreMetaDetails?
        let streamsEpoch: Int
        let status: StreamAddonStatusProjection?
    }

    /// Immutable eagerly allocated reference. Proposal IDs are separate from
    /// equality revisions: an accepted equal source can supersede an old pending
    /// attempt without creating an observable metadata/status change.
    private final class NativeMetadataFrameBox: Sendable {
        let frame: NativeMetadataPresentationFrame
        let metadataProposal: UUID
        let streamsProposal: UUID
        let statusProposal: UUID
        let metadataRevision: UUID
        let statusRevision: UUID
        let emission: UUID
        init(frame: NativeMetadataPresentationFrame, metadataProposal: UUID,
             streamsProposal: UUID, statusProposal: UUID,
             metadataRevision: UUID, statusRevision: UUID, emission: UUID) {
            self.frame = frame
            self.metadataProposal = metadataProposal
            self.streamsProposal = streamsProposal
            self.statusProposal = statusProposal
            self.metadataRevision = metadataRevision
            self.statusRevision = statusRevision
            self.emission = emission
        }
    }

    /// The exact owner is SDK-free apart from the actual app model types and
    /// comparators. trustedStore is NONESCAPING and is invoked only with the
    /// literal plain backing-reference swap below. Production forwarding uses
    /// NativeMetadataFrameAdmission; a RAM primitive lane proves no Facade policy.
    @MainActor private final class MetadataPresentation {
        private enum Mutation {
            case primary(CoreMetaDetails?, StreamAddonStatusProjection?)
            case overlay(CoreMetaDetails)
            case clear(bumpStreams: Bool)
            case counter

            var touchesMetadata: Bool {
                if case .counter = self { return false }
                return true
            }
            var touchesStatus: Bool {
                switch self { case .primary, .clear: return true; case .overlay, .counter: return false }
            }
        }
        private struct Change {
            let frame: NativeMetadataPresentationFrame
            let metadataChanged: Bool
            let statusChanged: Bool
            let counterChanged: Bool
            var observable: Bool { metadataChanged || statusChanged || counterChanged }
        }

        private let objectWillChange: ObservableObjectPublisher
        private var backing: NativeMetadataFrameBox // eager plain storage: NO observer/lazy accessor
        private let committed: NativeMetadataEmissionIdentity
        private let values: CurrentValueSubject<NativeMetadataFrameBox, Never>

        // Pending component reservations must exist OUTSIDE the committed box:
        // reserve BEFORE willChange, but do not store an unadmitted UI payload.
        // Counter-only attempts never rotate metadata/status reservations. Their
        // immutable copies retain these current reservations, including an outer
        // metadata attempt that has not reached final storage yet.
        private var metadataProposal: UUID
        private var streamsProposal: UUID
        private var statusProposal: UUID
        private var clearIdentity = UUID()

        init(objectWillChange: ObservableObjectPublisher) {
            self.objectWillChange = objectWillChange
            let metadata = UUID(), streams = UUID(), status = UUID(), emission = UUID()
            let initial = NativeMetadataFrameBox(frame: .init(details: nil, streamsEpoch: 0, status: nil),
                metadataProposal: metadata, streamsProposal: streams, statusProposal: status,
                metadataRevision: UUID(), statusRevision: UUID(), emission: emission)
            backing = initial
            metadataProposal = metadata; streamsProposal = streams; statusProposal = status
            committed = .init(emission)
            values = .init(initial)
        }

        var metaDetails: CoreMetaDetails? { backing.frame.details }
        var streamsEpoch: Int { backing.frame.streamsEpoch }
        var acceptedStatus: StreamAddonStatusProjection? { backing.frame.status }
        var proposal: NativeMetadataPresentationProposal {
            .init(metadata: .init(identity: metadataProposal), streams: .init(identity: streamsProposal))
        }
        var metaDetailsPublisher: AnyPublisher<CoreMetaDetails?, Never> {
            let committed = committed
            return values.filter { committed.accepts($0.emission) }
                .removeDuplicates { $0.metadataRevision == $1.metadataRevision }
                .map { $0.frame.details }.eraseToAnyPublisher()
        }
        var streamsEpochPublisher: AnyPublisher<Int, Never> {
            let committed = committed
            return values.filter { committed.accepts($0.emission) }
                .map { $0.frame.streamsEpoch }.removeDuplicates().eraseToAnyPublisher()
        }
        var statusPublisher: AnyPublisher<UUID, Never> {
            let committed = committed
            return values.filter { committed.accepts($0.emission) }
                .map(\.statusRevision).removeDuplicates().eraseToAnyPublisher()
        }

        func retireClearAuthority() { clearIdentity = UUID() }
        func beginClear() -> UUID {
            clearIdentity = UUID()
            retireStatusAdmission()
            return clearIdentity
        }
        func ownsClear(_ identity: UUID) -> Bool { clearIdentity == identity }
        /// Plain retirement only. Resident status remains paired with resident
        /// metadata until a whole-frame clear; no stale wakeup can write it later.
        func retireStatusAdmission() { statusProposal = UUID() }

        private func change(_ mutation: Mutation, from current: NativeMetadataPresentationFrame) -> Change {
            let next: CoreMetaDetails?, status: StreamAddonStatusProjection?, bump: Bool
            switch mutation {
            case let .primary(details, projection):
                next = details
                status = details == nil ? nil : projection
                bump = CoreBridge.metaDetailsStreamsChanged(current: current.details, next: details)
            case let .overlay(details):
                next = details; status = current.status; bump = false
            case let .clear(bumpStreams):
                next = nil; status = nil; bump = bumpStreams
            case .counter:
                next = current.details; status = current.status; bump = true
            }
            let metadataChanged = CoreBridge.metaDetailsNeedsRepublish(current: current.details, next: next)
            let statusChanged = current.status != status
            return .init(frame: .init(details: metadataChanged ? next : current.details,
                    streamsEpoch: bump ? current.streamsEpoch &+ 1 : current.streamsEpoch,
                    status: statusChanged ? status : current.status),
                metadataChanged: metadataChanged, statusChanged: statusChanged, counterChanged: bump)
        }

        @discardableResult
        private func commit(_ mutation: Mutation, expectedProposal: NativeMetadataSlotProposal,
            preservingClear clear: UUID?, isCurrent: @MainActor () -> Bool,
            trustedStore: @MainActor (_ store: @MainActor () -> Void) -> Bool) -> Bool {
            guard isCurrent() else { return false }
            if mutation.touchesMetadata {
                guard metadataProposal == expectedProposal.identity else { return false }
                if let clear { guard ownsClear(clear) else { return false } }
                else { retireClearAuthority() }
            } else {
                guard streamsProposal == expectedProposal.identity else { return false }
            }

            let attempt = UUID()
            if mutation.touchesMetadata { metadataProposal = attempt }
            else { streamsProposal = attempt }
            if mutation.touchesStatus { statusProposal = attempt }
            let expectedStatus = statusProposal
            let needsNotification = change(mutation, from: backing.frame).observable
            if needsNotification { objectWillChange.send() }

            // A counter-only reentry preserves these metadata/status IDs. A
            // metadata/clear/overlay reentry rotates metadata and vetoes old A.
            guard isCurrent(),
                  (mutation.touchesMetadata ? metadataProposal : streamsProposal) == attempt,
                  !mutation.touchesStatus || statusProposal == expectedStatus else { return false }
            if let clear { guard ownsClear(clear) else { return false } }

            // Reassemble AFTER willChange from the latest eager frame. A nested
            // counter is data to preserve, not a newly acquired source authority.
            // Comparisons, UUIDs, allocations and old graph retention stay OUTSIDE F.
            let previous = backing
            defer { withExtendedLifetime(previous) {} }
            let changed = change(mutation, from: previous.frame)
            let previousStreamsProposal = streamsProposal
            let rotatesStreamsAtFinal = mutation.touchesMetadata && changed.counterChanged
            if rotatesStreamsAtFinal { streamsProposal = UUID() }
            let prepared = NativeMetadataFrameBox(frame: changed.frame,
                metadataProposal: metadataProposal, streamsProposal: streamsProposal,
                statusProposal: statusProposal,
                metadataRevision: changed.metadataChanged ? UUID() : previous.metadataRevision,
                statusRevision: changed.statusChanged ? UUID() : previous.statusRevision,
                emission: UUID())

            // THE ONLY OPERATION INSIDE01c'S F: eager plain strong-ref swap.
            // previous remains strongly retained through this method's defer,
            // so replacing backing cannot release the last old model reference.
            let admitted = trustedStore { self.backing = prepared }
            guard admitted else {
                // A failed final source gate must not retire an otherwise live
                // earlier counter proposal. Never roll back a nested successor.
                if rotatesStreamsAtFinal, backing === previous,
                   streamsProposal == prepared.streamsProposal {
                    streamsProposal = previousStreamsProposal
                }
                return false
            }

            // F has unlocked before either the checked scalar gate or Combine.
            // A recursively committed successor (if a forwarding gate were ever
            // to drain one) owns its own fanout; do not resurrect this envelope.
            if backing === prepared {
                committed.replace(prepared.emission)
                // Send even an equality-quiet frame: per-subscription revisions
                // suppress unchanged values, while later subscribers in a nested
                // older send can still receive the current frame exactly once.
                values.send(prepared)
            }
            // Counter-only replacement after metadata fanout does not cancel a
            // valid original metadata tail. Original owner/source may still veto.
            guard isCurrent(),
                  (mutation.touchesMetadata ? metadataProposal : streamsProposal) == attempt,
                  !mutation.touchesStatus || statusProposal == expectedStatus else { return false }
            if let clear { return ownsClear(clear) }
            return true
        }

        @discardableResult
        func commitFrame(details: CoreMetaDetails?, status: StreamAddonStatusProjection?,
            expectedProposal: NativeMetadataSlotProposal, isCurrent: @MainActor () -> Bool,
            trustedStore: @MainActor (_ store: @MainActor () -> Void) -> Bool) -> Bool {
            commit(.primary(details, status), expectedProposal: expectedProposal,
                preservingClear: nil, isCurrent: isCurrent, trustedStore: trustedStore)
        }
        @discardableResult
        func commitOverlay(_ details: CoreMetaDetails, expectedProposal: NativeMetadataSlotProposal,
            isCurrent: @MainActor () -> Bool,
            trustedStore: @MainActor (_ store: @MainActor () -> Void) -> Bool) -> Bool {
            commit(.overlay(details), expectedProposal: expectedProposal,
                preservingClear: nil, isCurrent: isCurrent, trustedStore: trustedStore)
        }
        @discardableResult
        func clear(bumpStreams: Bool, preservingClear: UUID?, expectedProposal: NativeMetadataSlotProposal,
            isCurrent: @MainActor () -> Bool,
            trustedStore: @MainActor (_ store: @MainActor () -> Void) -> Bool) -> Bool {
            commit(.clear(bumpStreams: bumpStreams), expectedProposal: expectedProposal,
                preservingClear: preservingClear, isCurrent: isCurrent, trustedStore: trustedStore)
        }
        @discardableResult
        func advanceStreamsEpoch(expectedProposal: NativeMetadataSlotProposal,
            isCurrent: @MainActor () -> Bool,
            trustedStore: @MainActor (_ store: @MainActor () -> Void) -> Bool) -> Bool {
            commit(.counter, expectedProposal: expectedProposal,
                preservingClear: nil, isCurrent: isCurrent, trustedStore: trustedStore)
        }
    }

    @MainActor var metaDetailsPublisher: AnyPublisher<CoreMetaDetails?, Never> {
        metadataPresentation.metaDetailsPublisher
    }
    @MainActor var streamsEpochPublisher: AnyPublisher<Int, Never> {
        metadataPresentation.streamsEpochPublisher
    }
    @MainActor var statusPublisher: AnyPublisher<UUID, Never> { metadataPresentation.statusPublisher }
    @MainActor private func captureNativeMetadataPresentationProposal() -> NativeMetadataPresentationProposal {
        metadataPresentation.proposal
    }

    @MainActor @discardableResult
    private func commitOwnedMetadataFrame(details: CoreMetaDetails?, status: StreamAddonStatusProjection?,
        expectedProposal: NativeMetadataSlotProposal, isCurrent: @MainActor () -> Bool,
        finalAdmission: NativeMetadataFrameAdmission) -> Bool {
        guard case .source(_, _, _, false) = finalAdmission else { return false }
        return metadataPresentation.commitFrame(details: details, status: status,
            expectedProposal: expectedProposal, isCurrent: isCurrent,
            trustedStore: { finalAdmission.storePreparedFrame($0) })
    }
    @MainActor @discardableResult
    private func commitOwnedMetadataOverlay(_ details: CoreMetaDetails,
        expectedProposal: NativeMetadataSlotProposal, isCurrent: @MainActor () -> Bool,
        finalAdmission: NativeMetadataFrameAdmission) -> Bool {
        guard case .source(_, _, _, true) = finalAdmission else { return false }
        return metadataPresentation.commitOverlay(details, expectedProposal: expectedProposal,
            isCurrent: isCurrent, trustedStore: { finalAdmission.storePreparedFrame($0) })
    }
    @MainActor @discardableResult
    private func commitOwnedMetadataClear(bumpStreams: Bool, preservingClear: UUID?,
        expectedProposal: NativeMetadataSlotProposal, isCurrent: @MainActor () -> Bool,
        finalAdmission: NativeMetadataFrameAdmission) -> Bool {
        if case .source = finalAdmission { return false }
        return metadataPresentation.clear(bumpStreams: bumpStreams, preservingClear: preservingClear,
            expectedProposal: expectedProposal, isCurrent: isCurrent,
            trustedStore: { finalAdmission.storePreparedFrame($0) })
    }
    @MainActor @discardableResult
    private func advanceNativeStreamsEpoch(expectedProposal: NativeMetadataSlotProposal,
        isCurrent: @MainActor () -> Bool, finalAdmission: NativeMetadataFrameAdmission) -> Bool {
        if case .source = finalAdmission { return false }
        return metadataPresentation.advanceStreamsEpoch(expectedProposal: expectedProposal,
            isCurrent: isCurrent, trustedStore: { finalAdmission.storePreparedFrame($0) })
    }
}

private struct NativeCallbackLifetime: Sendable {
    private struct State: Sendable {
        var installation: UUID?
        var credential: CredentialScopeRegistry.Capture?
        var sourceID: UUID?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func prepare(_ installation: UUID) {
        state.withLock { $0 = .init(installation: installation) }
    }
    func bind(_ installation: UUID, credential: CredentialScopeRegistry.Capture, sourceID: UUID) {
        state.withLock { value in
            guard value.installation == installation else { return }
            value.credential = credential; value.sourceID = sourceID
        }
    }
    func retire() { state.withLock { $0 = .init() } }
    func accepts(_ installation: UUID, credential: CredentialScopeRegistry.Capture, sourceID: UUID) -> Bool {
        state.withLock { $0.installation == installation && $0.credential == credential && $0.sourceID == sourceID }
    }
}

extension CoreBridge {
    private struct NativeCallbackOrigin: Sendable {
        let producer: VortxNativeCoreFacade
        let installation: UUID
        let credential: CredentialScopeRegistry.Capture
        let publication: PublicationToken
        let playerWasActive: Bool
    }
    /// Preserve synchronous source callback append order across the actor hop.
    /// Independent Task creation is NOT a FIFO guarantee for changed versus ACK.
    /// This is per installation, not a fabricated global order of all producers.
    private struct NativeSourceMailbox: Sendable {
        struct Envelope: Sendable {
            let event: VortxNativeCoreFacade.SourceEvent
            let origin: NativeCallbackOrigin
        }
        private struct State: Sendable {
            var pending: [Envelope] = []
            var draining = false
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var hasPendingWrite: Bool {
            state.withLock { value in
                value.pending.contains {
                    switch $0.event.kind {
                    case .mutationAccepted, .progressAccepted: true
                    default: false
                    }
                }
            }
        }
        func append(_ envelope: Envelope) -> Bool {
            state.withLock { value in
                value.pending.append(envelope)
                guard !value.draining else { return false }
                value.draining = true
                return true
            }
        }
        func takeBatch() -> [Envelope]? {
            state.withLock { value in
                guard !value.pending.isEmpty else { value.draining = false; return nil }
                var batch: [Envelope] = []
                swap(&batch, &value.pending)
                return batch // retain the whole batch before releasing the lock
            }
        }
    }

    /// The only object crossing the callback executor boundary is a real
    /// MainActor receiver. It owns its weak Bridge reference on that executor;
    /// this is not a neutral relay asserting that mixed Bridge is Sendable.
    @MainActor private final class NativeCallbackReceiver {
        private weak var core: CoreBridge?
        init(core: CoreBridge) { self.core = core }
        func receive(_ event: VortxNativeCoreFacade.SourceEvent, origin: NativeCallbackOrigin) {
            guard let core, event.producer === origin.producer,
                  event.sourceID == origin.producer.sourceID,
                  core.nativeCallbackSourceIsCurrent(origin) else { return }
            switch event.kind {
            case .mutationAccepted:
                VortXSyncManager.shared.nativeMutationDidCommit(credentialCapture: origin.credential)
            case .progressAccepted:
                VortXSyncManager.shared.nativeMutationDidCommit(credentialCapture: origin.credential, progressOnly: true)
            case .progressSaveNoticeChanged:
                // An uncertain write blocks data publication. The warning must still invalidate
                // this viewer's UI while the exact installation, credential and epoch are live.
                guard core.publicationEpochMatches(origin.publication) else { return }
                core.objectWillChange.send()
            case .hostCarrierChanged(let receipt):
                core.receiveNativePlaylistHostChange(receipt, producer: event.producer, origin: origin)
            case .changed:
                guard core.nativeCallbackOriginIsCurrent(origin) else { return }
                core.receiveOwnedMetadata(event, origin: origin)
                // The metadata sink may synchronously retire the source via an
                // observer. The legacy adapter repeats the original source guard.
                core.receiveNativeLegacyEvent(event, origin: origin)
            }
        }
        func credentialBoundary() { core?.receiveNativeCredentialBoundary() }
        func flushOnQuit() { core?.flushNativeProgress(waitUpTo: 2) }
        func applyPlayerActive(_ on: Bool, flushProgressOnExit: Bool) {
            core?.applyPlayerActiveOnOwner(on, flushProgressOnExit: flushProgressOnExit)
        }
    }

    @MainActor private func nativeCallbackSourceIsCurrent(_ origin: NativeCallbackOrigin) -> Bool {
        guard CredentialScopeRegistry.shared.isCurrent(origin.credential),
              nativeCallbackLifetime.accepts(origin.installation, credential: origin.credential,
                  sourceID: origin.producer.sourceID) else { return false }
        return nativeFacadeLock.withLock {
            nativeFacadeStorage === origin.producer && nativeCallbackGeneration == origin.installation
                && nativeCredentialCapture == origin.credential
        }
    }
    @MainActor private func nativeCallbackOriginIsCurrent(_ origin: NativeCallbackOrigin) -> Bool {
        nativeCallbackSourceIsCurrent(origin) && publicationStillCurrent(origin.publication)
    }

    @MainActor private func receiveNativePlaylistHostChange(
        _ receipt: VortxNativeCoreFacade.HostChangeReceipt,
        producer: VortxNativeCoreFacade, origin: NativeCallbackOrigin) {
        guard producer === origin.producer, nativeCallbackOriginIsCurrent(origin),
              receipt.sourceID == producer.sourceID, producer.acceptsHostChange(receipt) else { return }
        nativePlaylistChangeRevision &+= 1
    }

    @MainActor private func makeNativeSourceCallback(installation: UUID,
        credential: CredentialScopeRegistry.Capture)
        -> @Sendable (VortxNativeCoreFacade.SourceEvent) -> Void {
        let receiver = nativeCallbackReceiver
        let lifetime = nativeCallbackLifetime
        let epoch = publicationEpochState
        let player = playerActiveSnapshotState
        let contextNote = Self.xperienceContextChangedNote
        let mailbox = NativeSourceMailbox()
        nativeSourceMailbox = mailbox
        return { event in
            // These are original scalar checks, never a recapture of a newer
            // producer/selection/task. Pre-install callbacks remain rejected.
            guard event.sourceID == event.producer.sourceID,
                  CredentialScopeRegistry.shared.isCurrent(credential),
                  lifetime.accepts(installation, credential: credential, sourceID: event.sourceID) else { return }
            let origin = NativeCallbackOrigin(producer: event.producer, installation: installation,
                credential: credential, publication: epoch.withLock { PublicationToken(epoch: $0) },
                playerWasActive: player.withLock { $0 })
            if case .changed(let fields, _) = event.kind,
               !Set(fields).isDisjoint(with: ["ctx", "native_state", "native_host_preferences"]) {
                // Existing control condition/count, synchronously on the producer
                // before post returns; F/B/lifetime are ALL released. Observers can
                // invalidate Xperience reads now, without main.sync lock inversion.
                NotificationCenter.default.post(name: contextNote, object: nil)
            }
            guard mailbox.append(.init(event: event, origin: origin)) else { return }
            Task { @MainActor in
                while let batch = mailbox.takeBatch() {
                    // Every current source Changed admission is called before
                    // its later ACK admission; detached decode still remains
                    // asynchronous and is NOT promised to finish before ACK.
                    for envelope in batch { receiver.receive(envelope.event, origin: envelope.origin) }
                }
            }
        }
    }

    /// Source-owned activation closes the unisolated singleton initializer seam.
    /// start() and installNativeSession() call this BEFORE any source/session or
    /// owner UI state is exposed. The queue is an actual Foundation main-queue
    /// delivery boundary; the block captures only the MainActor receiver.
    @MainActor private func activateNativePresentationBoundary() {
        guard credentialScopeObserver == nil else { return }
        let receiver = nativeCallbackReceiver
        credentialScopeObserver = NotificationCenter.default.addObserver(
            forName: VortXSyncManager.credentialScopeDidChangeNote, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { receiver.credentialBoundary() } }
    }

    /// Explicit HOST initialization, never a source callback upgrade. The source
    /// and installation are the originals just accepted by install, passed in
    /// before old.close can call out. No metadata/task is seeded by this path.
    @MainActor private func nativeInstalledSourceOrigin(producer: VortxNativeCoreFacade,
        installation: UUID, credential: CredentialScopeRegistry.Capture) -> NativeCallbackOrigin? {
        let origin = NativeCallbackOrigin(producer: producer, installation: installation,
            credential: credential, publication: capturePublicationToken(),
            playerWasActive: playerActiveSnapshot())
        return nativeCallbackOriginIsCurrent(origin) ? origin : nil
    }
    @MainActor private func seedNativeInstalledSource(_ origin: NativeCallbackOrigin) -> Bool {
        guard nativeCallbackOriginIsCurrent(origin),
              let receipt = origin.producer.captureHostChange(fields:
                ["ctx", "board", "library", "continue_watching_preview"]),
              nativeCallbackOriginIsCurrent(origin) else { return false }
        receiveNativeLegacyHostSeed(receipt, origin: origin)
        return nativeCallbackOriginIsCurrent(origin)
    }

    /// Preserve the existing queued player-depth transition, including nested
    /// public calls from observers, without sending a mixed weak Bridge capture.
    @MainActor func setPlayerActive(_ on: Bool, flushProgressOnExit: Bool = true) {
        let receiver = nativeCallbackReceiver
        DispatchQueue.main.async {
            MainActor.assumeIsolated { receiver.applyPlayerActive(on, flushProgressOnExit: flushProgressOnExit) }
        }
    }
    @MainActor private func applyPlayerActiveOnOwner(_ on: Bool, flushProgressOnExit: Bool) {
        playerActiveDepth = max(0, playerActiveDepth + (on ? 1 : -1))
        let active = playerActiveDepth > 0
        // Keep a normal player's pending flush if its close overlaps a private presentation.
        if !on, playerActive, flushProgressOnExit { playerProgressFlushPending = true }
        if !active, playerProgressFlushPending {
            playerProgressFlushPending = false
            flushNativeProgress()
        }
        if playerActive != active { playerActive = active }
        playerActiveSnapshotState.withLock { $0 = active }
    }

    private func capturePublicationToken() -> PublicationToken {
        publicationEpochState.withLock { .init(epoch: $0) }
    }
    private func publicationEpochMatches(_ token: PublicationToken) -> Bool {
        publicationEpochState.withLock { $0 == token.epoch }
    }
    private func playerActiveSnapshot() -> Bool { playerActiveSnapshotState.withLock { $0 } }
}

extension CoreBridge {
    @MainActor private struct NativeMetadataDirectEntry {
        let host: NativeMetadataHostRequest
        let owner: NativeMetadataOwner?
        let publication: PublicationToken
        let installation: UUID
        let proposals: NativeMetadataPresentationProposal
        let cancelOriginalWork: @MainActor () -> Void
    }

    /// This is an explicit HOST entry only. Capture the original owner/scope before
    /// detaching old work, and publish the replacement request identity before ANY
    /// cancellation. A missing facade still leaves the original pending scope in M.
    @MainActor
    private func prepareNativeMetadataDirectEntry(action: VortxJSON,
        originalScope: NativeResourceIntentScope? = nil) -> NativeMetadataDirectEntry? {
        guard Self.nativeMetadataNavigationIsValid(action) else { return nil }
        metadataPresentation.retireClearAuthority()
        let scope = originalScope ?? NativeResourceIntentScope(
            credential: CredentialScopeRegistry.shared.capture(),
            profileID: ProfileSelectionRead.snapshot()?.activeID)
        let owner = captureNativeMetadataOwner()
        let publication = capturePublicationToken()
        let installation = nativeMetadataAdmissionFence.captureInstallation()
        let identity = UUID()
        ownedMetadataHostIdentity = identity
        guard let host = prepareOwnedMetadataRequest(action: action, scope: scope,
            identity: identity) else { return nil }
        let proposals = captureNativeMetadataPresentationProposal()
        let cancelOwned = detachOwnedMetadataWork()
        let oldLegacyMetadata = metaDetailsWork
        metaDetailsWork = nil
        return .init(host: host, owner: owner, publication: publication,
            installation: installation, proposals: proposals,
            cancelOriginalWork: {
                cancelOwned()
                oldLegacyMetadata?.cancel()
            })
    }

    /// The small wire action is constructed without decoding resident metadata.
    /// Invalid/incomplete stream arguments preserve the current null-stream-path policy.
    private static func nativeDirectMetadataLoadAction(type: String, id: String,
        streamType: String?, streamID: String?, liveProvider: String? = nil, guessStream: Bool = true,
        onDemandProvider: String? = nil) -> VortxJSON {
        let stream: VortxJSON
        if let streamType, let streamID {
            stream = .object(["resource": .string("stream"), "type": .string(streamType),
                "id": .string(streamID), "extra": .array([])])
        } else { stream = .null }
        var args: [String: VortxJSON] = [
            "metaPath": .object(["resource": .string("meta"), "type": .string(type),
                "id": .string(id), "extra": .array([])]),
            "guessStream": .bool(guessStream), "streamPath": stream]
        if let liveProvider { args["liveProvider"] = .string(liveProvider) }
        if let onDemandProvider { args["onDemandProvider"] = .string(onDemandProvider) }
        return .object(["action": .string("Load"), "args": .object([
            "model": .string("MetaDetails"), "args": .object(args)])])
    }

    /// Route bookkeeping must already describe the new intent before this calls old
    /// cancellation handlers. Reentry may retire this exact host, never upgrade it.
    @MainActor @discardableResult
    private func startNativeMetadataDirectEntry(_ entry: NativeMetadataDirectEntry,
        refresh: Int? = nil, refind: Int, invalidateIndexer: Bool,
        cancelOriginalWork: Bool = true) -> Bool {
        if cancelOriginalWork { entry.cancelOriginalWork() }
        guard ownedMetadataHostRequestIsCurrent(entry.host) else { return false }
        if invalidateIndexer {
            invalidateNZBIndexerResults()
            guard ownedMetadataHostRequestIsCurrent(entry.host) else { return false }
        }
        guard let owner = entry.owner else {
            _ = clearNativeMetadataForPendingEntry(entry)
            return false
        }
        return startOwnedMetadataIntent(entry.host, owner: owner, refresh: refresh, refind: refind)
    }

    /// An unavailable source cannot publish metadata. Its explicit original HOST
    /// boundary may still clear stale resident UI while preserving the pending Load.
    /// W/epoch retirement rejects a new install without acquiring a replacement owner.
    @MainActor @discardableResult
    private func clearNativeMetadataForPendingEntry(_ entry: NativeMetadataDirectEntry) -> Bool {
        let owns: @MainActor @Sendable () -> Bool = {
            self.ownedMetadataHostRequestIsCurrent(entry.host)
                && self.publicationEpochMatches(entry.publication)
                && self.nativeMetadataAdmissionFence.captureInstallation() == entry.installation
        }
        guard entry.owner == nil, owns() else { return false }
        let hadDetails = metaDetails != nil
        guard commitOwnedMetadataClear(bumpStreams: hadDetails, preservingClear: nil,
            expectedProposal: entry.proposals.metadata, isCurrent: owns,
            finalAdmission: .localOriginal) else { return false }
        return owns()
    }

    /// Exact guarded direct clear; the final slot veto and all post-publisher tails
    /// use the SAME retained host and accepted intent. No clear authority is recaptured.
    @MainActor @discardableResult
    private func clearNativeMetadataForDirectEntry(_ entry: NativeMetadataDirectEntry) -> Bool {
        guard let intent = ownedMetadataIntent,
              intent.identity == entry.host.identity,
              let selection = ownedMetadataSelection else { return false }
        let owns: @MainActor @Sendable () -> Bool = {
            self.ownedMetadataHostRequestIsCurrent(entry.host)
                && self.nativeMetadataIntentIsCurrent(intent)
        }
        guard owns() else { return false }
        let hadDetails = metaDetails != nil
        guard commitOwnedMetadataClear(bumpStreams: hadDetails, preservingClear: nil,
            expectedProposal: entry.proposals.metadata, isCurrent: owns,
            finalAdmission: .host(facade: intent.owner.facade, selection: selection)) else { return false }
        return owns()
    }

    /// Replace actual loadMeta. The primitive dispatches using the original host M/W
    /// request and owner F selection, then schedules its immutable explicit host seed.
    @MainActor
    func loadMeta(type: String, id: String, streamType: String? = nil, streamId: String? = nil,
                  liveProvider: String? = nil) {
        _ = loadDirectMetadata(type: type, id: id, streamType: streamType, streamId: streamId,
                               liveProvider: liveProvider, guessStream: true)
    }

    /// A preview requests only the series inventory. A later navigation, even to the same
    /// series, retires this request before a redraw, skip or cancellation can touch its slot.
    @MainActor
    func beginSeriesMixPreview(id: String) -> (@MainActor () -> Bool)? {
        guard let host = loadDirectMetadata(type: "series", id: id, streamType: nil, streamId: nil,
                                            liveProvider: nil, guessStream: false) else { return nil }
        return seriesMixOwner(host)
    }

    /// Only the explicit Play action can replace its preview with an episode stream request.
    @MainActor
    func beginSeriesMixPlay(id: String, videoID: String) -> (@MainActor () -> Bool)? {
        guard let host = loadDirectMetadata(type: "series", id: id, streamType: "series", streamId: videoID,
                                            liveProvider: nil, guessStream: true) else { return nil }
        return seriesMixOwner(host)
    }

    /// A caller can inspect only its own installed catalogue. The returned receipt
    /// expires on a newer selection, registry, viewer or account.
    @MainActor func beginOnDemandLookup(type: String, id: String, provider: String,
                                        videoID: String?) -> (current: @MainActor () -> Bool, release: @MainActor () -> Void)? {
        let access = LiveStationAccess()
        guard access.allowsAlternatives, let catalogue = access.catalogue,
              LiveStationPrivacy.current != nil, type == "movie" || type == "series",
              !catalogue.visible.membership.unavailable(provider),
              !catalogue.visible.membership.withholds(id, provider: provider),
              videoID.map({ !catalogue.visible.membership.withholds($0, provider: provider) }) != false,
              let host = loadDirectMetadata(type: type, id: id, streamType: videoID == nil ? nil : type,
                                            streamId: videoID, liveProvider: nil, guessStream: false,
                                            onDemandProvider: provider),
              let owns = seriesMixOwner(host) else { return nil }
        // Losing viewing rights must still let this visit discard its own result. Never unload a successor.
        return (current: { access.allowsAlternatives && access.catalogue?.id == catalogue.id && owns() },
                release: { [weak self] in if owns() { self?.unloadMeta() } })
    }

    @MainActor func onDemandMovieUnclaimed(_ id: String) -> Bool {
        guard !enginePublicationBlocked, let selection = ownedMetadataSelection,
              let viewer = stationViewer, viewer.isCurrentViewer else { return false }
        return nativeFacade?.onDemandMovieUnclaimed(id, expected: selection) == true
    }

    @MainActor func onDemandFrame(provider: String) -> VortxJSON? {
        guard let raw = playerBindingDetails(), raw["selected"]?["onDemandProvider"] == .string(provider),
              raw["selected"]?["liveProvider"] == nil else { return nil }
        return raw
    }

    @MainActor
    func beginCWSourceLookup(type: String, id: String, videoID: String?) -> (@MainActor () -> Bool)? {
        guard type == "series" || type == "movie",
              let host = loadDirectMetadata(type: type, id: id, streamType: videoID == nil ? nil : type,
                                            streamId: videoID, liveProvider: nil, guessStream: videoID != nil)
        else { return nil }
        return seriesMixOwner(host)
    }

    @MainActor
    private func seriesMixOwner(_ host: NativeMetadataHostRequest) -> (@MainActor () -> Bool)? {
        // A provider or account change can replay the same host request under a new owner.
        guard let intent = ownedMetadataIntent, intent.host.identity == host.identity,
              intent.host.request == host.request, let selection = ownedMetadataSelection else { return nil }
        return { [weak self] in
            guard let self, self.ownedMetadataSelection == selection,
                  self.nativeMetadataIntentIsCurrent(intent) else { return false }
            return intent.owner.facade.metadataSelectionIsCurrent(selection)
        }
    }

    @MainActor
    private func loadDirectMetadata(type: String, id: String, streamType: String?, streamId: String?,
                                    liveProvider: String?, guessStream: Bool,
                                    onDemandProvider: String? = nil) -> NativeMetadataHostRequest? {
        guard LiveStationPrivacy.permitsLookup(type: type, id: id, provider: liveProvider) else { return nil }
        let action = Self.nativeDirectMetadataLoadAction(type: type, id: id, streamType: streamType,
            streamID: streamId, liveProvider: liveProvider, guessStream: guessStream,
            onDemandProvider: onDemandProvider)
        guard let entry = prepareNativeMetadataDirectEntry(action: action) else { return nil }
        // Plain replacement state is established BEFORE cancelling either old task.
        appleCWMetaRefreshRequest = nil
        appleCWMetaRefreshReceipt = nil
        appleCWMetaRefreshDetails = nil
        refindRequest = nil
        guard startNativeMetadataDirectEntry(entry, refind: refindGeneration,
            invalidateIndexer: true) else { return nil }
        let selected = metaDetails?.selected
        let sameMeta = selected?.liveProvider == liveProvider && selected?.onDemandProvider == onDemandProvider
            && selected?.metaPath.resource == "meta"
            && selected?.metaPath.type == type && selected?.metaPath.id == id
        let sameStream: Bool
        if let streamType, let streamId {
            sameStream = selected?.streamPath?.resource == "stream"
                && selected?.streamPath?.type == streamType && selected?.streamPath?.id == streamId
        } else { sameStream = selected?.streamPath == nil }
        // Preserve a ready same-route presentation without a second live Facade read.
        // The source-owned host seed handles same-load no-op and subsequent resources.
        if !guessStream || !(sameMeta && sameStream && metaDetails?.meta != nil) {
            _ = clearNativeMetadataForDirectEntry(entry)
        }
        return entry.host
    }

    /// Replace actual unloadMeta. Failed native admission cannot clear a successor.
    @MainActor
    func unloadMeta() {
        let action: VortxJSON = .object(["action": .string("Unload")])
        guard let entry = prepareNativeMetadataDirectEntry(action: action) else { return }
        appleCWMetaRefreshRequest = nil
        appleCWMetaRefreshReceipt = nil
        appleCWMetaRefreshDetails = nil
        refindRequest = nil
        guard startNativeMetadataDirectEntry(entry, refind: refindGeneration,
            invalidateIndexer: true) else { return }
        _ = clearNativeMetadataForDirectEntry(entry)
    }

    /// Replace actual two-phase CW start. The initial phase is merely pending until
    /// its exact Unload is accepted. Only the parent's original-selection receipt
    /// continuation may dispatch Load and advance to awaitingLoadSettlement.
    @MainActor
    func beginAppleCWAuthoritativeMetaRefresh(type: String, id: String,
        streamType: String?, streamId: String, navigationOnly: Bool = false) -> Int {
        let action: VortxJSON = .object(["action": .string("Unload")])
        guard let entry = prepareNativeMetadataDirectEntry(action: action) else {
            return appleCWMetaRefreshGeneration
        }
        refindRequest = nil
        refindGeneration &+= 1
        appleCWMetaRefreshGeneration &+= 1
        let generation = appleCWMetaRefreshGeneration
        appleCWMetaRefreshRequest = .init(generation: generation, type: type,
            libraryID: id, streamType: streamType, streamID: streamId,
            navigationOnly: navigationOnly, phase: .awaitingInvalidation)
        appleCWMetaRefreshReceipt = nil
        appleCWMetaRefreshDetails = nil
        guard startNativeMetadataDirectEntry(entry, refresh: generation,
            refind: refindGeneration, invalidateIndexer: false) else { return generation }
        _ = clearNativeMetadataForDirectEntry(entry)
        // The primitive's explicit HOST seed covers an already-null Unload. There
        // is no legacy metadata scheduler and no recapture from a delayed callback.
        return generation
    }

    /// Replace actual refindSources. Optional movie stream paths are preserved.
    @MainActor
    func refindSources(type: String, id: String, streamType: String? = nil, streamId: String? = nil,
                       liveProvider: String? = nil) {
        guard LiveStationPrivacy.permitsLookup(type: type, id: id, provider: liveProvider) else { return }
        let action: VortxJSON = .object(["action": .string("Unload")])
        guard let entry = prepareNativeMetadataDirectEntry(action: action) else { return }
        appleCWMetaRefreshRequest = nil
        appleCWMetaRefreshReceipt = nil
        appleCWMetaRefreshDetails = nil
        refindGeneration &+= 1
        let generation = refindGeneration
        refindRequest = .init(generation: generation, type: type, id: id,
            streamType: streamType, streamID: streamId, liveProvider: liveProvider, awaitingInvalidation: true)
        guard startNativeMetadataDirectEntry(entry, refind: generation,
            invalidateIndexer: true) else { return }
        _ = clearNativeMetadataForDirectEntry(entry)
    }

    /// Replace actual no-argument cancellation. No facade or source is captured.
    @MainActor
    func cancelAppleCWMetaRefresh() {
        guard let generation = appleCWMetaRefreshRequest?.generation else {
            appleCWMetaRefreshReceipt = nil
            appleCWMetaRefreshDetails = nil
            return
        }
        _ = cancelAppleCWMetaRefresh(generation: generation)
    }

    /// Replace actual generation-scoped cancellation. A stale player generation is
    /// a complete no-op. For the matching generation, preserve original ordinary
    /// resource ownership while removing only refresh-phase authority BEFORE cancel.
    @MainActor @discardableResult
    func cancelAppleCWMetaRefresh(generation: Int) -> Bool {
        guard AppleCWMetaRefreshGenerationFence.owns(capturedGeneration: generation,
            activeGeneration: appleCWMetaRefreshRequest?.generation) else { return false }
        metadataPresentation.retireClearAuthority()
        let originalIntent = ownedMetadataIntent
        let originalSelection = ownedMetadataSelection
        var cancelOwned: (@MainActor () -> Void)?
        if let intent = originalIntent, intent.refresh == generation {
            cancelOwned = detachOwnedMetadataWork()
            ownedMetadataIntent = .init(host: intent.host, owner: intent.owner,
                refresh: nil, refind: intent.refind)
            ownedMetadataSelection = originalSelection
        }
        let oldLegacyMetadata = metaDetailsWork
        metaDetailsWork = nil
        appleCWMetaRefreshRequest = nil
        appleCWMetaRefreshReceipt = nil
        appleCWMetaRefreshDetails = nil
        cancelOwned?()
        oldLegacyMetadata?.cancel()
        return true // NO state writes after either cancellation callout
    }

    /// Replace actual replayNativeResourceRestore. The metadata pending action,
    /// scope, owner and request are fixed BEFORE replaying search can call out.
    @MainActor
    func replayNativeResourceRestore(_ receipt: NativeResourceRestoreReceipt?, target: PlaybackMutationTarget) {
        guard let binding = nativeFacadeLock.withLock({ currentNativePlaybackBinding() }),
              PlaybackMutationOwnershipPolicy.allowsNative(target, binding: binding) else { return }
        let scope = NativeResourceIntentScope(credential: binding.credential, profileID: binding.profileID)
        let oldIntent = receipt.flatMap {
            $0.credential == binding.credential && $0.profileID == binding.profileID ? $0.intent : nil
        } ?? .init(searchQuery: nil, metadataAction: nil, metadataGeneration: UUID())
        let searchScope = nativeFacadeLock.withLock { nativeSearchRequestScope }
        let query = oldIntent.searchToReplay(currentQuery: searchPublication.activeQuery,
            hasPendingSearch: searchLoaded, pendingScopeIsCurrent: searchScope == scope)
        let searchToken = query.flatMap { searchPublication.capture(query: $0) }
        let metadata = metaLoadTargetLock.withLock {
            (nativeMetaRequestAction, nativeMetaRequestGeneration, nativeMetaRequestScope)
        }
        let actionData = oldIntent.metadataToReplay(currentAction: metadata.0,
            currentGeneration: metadata.1, pendingScopeIsCurrent: metadata.2 == scope)
        let action = actionData.flatMap { try? JSONDecoder().decode(VortxJSON.self, from: $0) }
        let entry = action.flatMap { prepareNativeMetadataDirectEntry(action: $0, originalScope: scope) }
        let refindAtReplay = refindGeneration
        // Detach installed the replacement before this original cancellation. Even
        // if search reenters and retires it next, original tasks are already cancelled.
        if let entry {
            appleCWMetaRefreshRequest = nil
            appleCWMetaRefreshReceipt = nil
            appleCWMetaRefreshDetails = nil
            refindRequest = nil
            entry.cancelOriginalWork()
        }
        if let query, let searchToken, searchPublication.accepts(searchToken),
           nativePlaybackTargetIsCurrent(target) { search(query) }
        guard let entry, nativePlaybackTargetIsCurrent(target),
              ownedMetadataHostRequestIsCurrent(entry.host) else { return }
        // Replay is a new explicit host action under the restored owner's original
        // scope. It cannot inherit an old CW completion claim from a retired owner.
        _ = startNativeMetadataDirectEntry(entry, refind: refindAtReplay,
            invalidateIndexer: false, cancelOriginalWork: false)
    }
}

extension CoreBridge {
    private struct NativeMetadataOwner: Sendable {
        let accepted: NativeAcceptedNavigationTarget
        let callbackInstallation: UUID
        let installation: UUID
        let publication: PublicationToken
        var facade: VortxNativeCoreFacade { accepted.navigation.owner.facade }
        var credential: CredentialScopeRegistry.Capture { accepted.navigation.owner.owner.credential }
        var navigation: VortxNativeCoreFacade.AcceptedNavigationReceipt { accepted.receipt }
    }
    private struct NativeMetadataHostRequest: Sendable {
        let identity: UUID
        let action: VortxJSON
        let request: UUID
        let scope: NativeResourceIntentScope
    }
    private struct NativeMetadataIntent: Sendable {
        let host: NativeMetadataHostRequest
        let owner: NativeMetadataOwner
        let refresh: Int?
        let refind: Int
        var identity: UUID { host.identity }
    }
    private struct NativeMetadataOperation: Sendable {
        enum Kind: Sendable { case resource, hostSeed, libraryOverlay }
        let kind: Kind
        let intent: NativeMetadataIntent
        let selection: VortxNativeCoreFacade.MetadataSelectionReceipt
        let source: VortxNativeCoreFacade.ChangeReceipt
        let decode: UUID
    }
    private struct NativeMetadataSample: Sendable {
        let details: CoreMetaDetails?
        let status: StreamAddonStatusProjection?
        let reuse: NativeStreamDecodeReuse?
    }
    @MainActor private final class NativeMetadataDecodeReceiver {
        private weak var core: CoreBridge?
        init(core: CoreBridge) { self.core = core }
        func publish(_ sample: NativeMetadataSample, operation: NativeMetadataOperation) {
            core?.publishOwnedMetadata(sample, operation: operation)
        }
    }

    @MainActor private func captureNativeMetadataOwner() -> NativeMetadataOwner? {
        let publication = capturePublicationToken()
        let installation = nativeMetadataAdmissionFence.captureInstallation()
        guard let accepted = captureNativeAcceptedNavigationTarget() else { return nil }
        let callback = nativeFacadeLock.withLock { nativeCallbackGeneration }
        let owner = NativeMetadataOwner(accepted: accepted, callbackInstallation: callback,
            installation: installation, publication: publication)
        return nativeMetadataOwnerIsCurrent(owner) ? owner : nil
    }
    @MainActor private func nativeMetadataOwnerIsCurrent(_ owner: NativeMetadataOwner) -> Bool {
        guard publicationStillCurrent(owner.publication),
              CredentialScopeRegistry.shared.isCurrent(owner.credential),
              nativeMetadataAdmissionFence.captureInstallation() == owner.installation,
              nativeAcceptedNavigationTargetIsCurrent(owner.accepted),
              nativeCallbackLifetime.accepts(owner.callbackInstallation,
                  credential: owner.credential, sourceID: owner.facade.sourceID) else { return false }
        return nativeFacadeLock.withLock {
            nativeFacadeStorage === owner.facade && nativeCallbackGeneration == owner.callbackInstallation
                && nativeCredentialCapture == owner.credential
        } && owner.facade.acceptedNavigationIsCurrent(owner.navigation)
    }

    /// Pure request installation under M -> W. Preserves original request-between-
    /// close/install scope, including Unload's old scope, without fabricating an
    /// admitted intent. The request is recorded BEFORE cancellation or hooks.
    @MainActor private func prepareOwnedMetadataRequest(action: VortxJSON,
        scope: NativeResourceIntentScope, identity: UUID) -> NativeMetadataHostRequest? {
        let load = action["action"] == .string("Load")
        guard Self.nativeMetadataNavigationIsValid(action),
              let data = try? JSONEncoder().encode(action) else {
            NSLog("[CoreBridge] native action rejected: %@", "invalid_meta_path")
            return nil
        }
        guard ownedMetadataHostIdentity == identity,
              CredentialScopeRegistry.shared.isCurrent(scope.credential),
              ProfileSelectionRead.snapshot()?.activeID == scope.profileID else { return nil }
        let request = UUID()
        metaLoadTargetLock.withLock {
            if load, case .string(let id) = action["args"]?["args"]?["metaPath"]?["id"] {
                let streamID: String?
                if case .string(let value) = action["args"]?["args"]?["streamPath"]?["id"] { streamID = value }
                else { streamID = nil }
                requestedMetaLoadTarget = .init(metaID: id, streamID: streamID)
                nativeMetaRequestAction = data
                nativeMetaRequestScope = scope
            } else {
                requestedMetaLoadTarget = nil; nativeMetaRequestAction = nil
                // DO NOT clear/recapture scope for Unload: preserve restoration policy.
            }
            nativeMetaRequestGeneration = request
            nativeMetadataAdmissionFence.replaceRequest(request)
        }
        // Recorded host intent only; dispatchOwnedMetadataIntent logs whether native admission accepted it.
        VXProbe.log("engine", "request \(load ? "Load MetaDetails" : "Unload") -> meta_details")
        return .init(identity: identity, action: action, request: request, scope: scope)
    }
    @MainActor private func ownedMetadataHostRequestIsCurrent(_ host: NativeMetadataHostRequest) -> Bool {
        ownedMetadataHostIdentity == host.identity
            && CredentialScopeRegistry.shared.isCurrent(host.scope.credential)
            && ProfileSelectionRead.snapshot()?.activeID == host.scope.profileID
            && metaLoadTargetLock.withLock { nativeMetaRequestGeneration == host.request }
    }
    @MainActor private func nativeMetadataIntentIsCurrent(_ intent: NativeMetadataIntent) -> Bool {
        ownedMetadataIntent?.identity == intent.identity
            && ownedMetadataIntent?.host.request == intent.host.request
            && ownedMetadataIntent?.refresh == intent.refresh
            && ownedMetadataIntent?.refind == intent.refind
            && ownedMetadataHostRequestIsCurrent(intent.host)
            && nativeMetadataOwnerIsCurrent(intent.owner)
            && appleCWMetaRefreshRequest?.generation == intent.refresh
            && refindGeneration == intent.refind
    }
    /// Stable selected-resource lifetime for independent NZB work. Completing or
    /// cancelling a CW phase may change refresh bookkeeping without replacing
    /// its original host/M request, owner or producing selection/task.
    @MainActor private func nativeMetadataSelectionLifecycleIsCurrent(_ intent: NativeMetadataIntent,
        selection: VortxNativeCoreFacade.MetadataSelectionReceipt) -> Bool {
        ownedMetadataIntent?.identity == intent.identity
            && ownedMetadataIntent?.host.request == intent.host.request
            && ownedMetadataHostRequestIsCurrent(intent.host)
            && nativeMetadataOwnerIsCurrent(intent.owner)
            && ownedMetadataSelection == selection
            && intent.owner.facade.metadataSelectionIsCurrent(selection)
    }
    @MainActor private func nativeMetadataOperationIsCurrent(_ operation: NativeMetadataOperation) -> Bool {
        let activeDecode = operation.kind == .libraryOverlay ? ownedMetadataOverlayDecode : ownedMetadataDecode
        guard nativeMetadataIntentIsCurrent(operation.intent), activeDecode == operation.decode,
              ownedMetadataSelection == operation.selection,
              operation.intent.owner.facade.metadataSelectionIsCurrent(operation.selection) else { return false }
        let facade = operation.intent.owner.facade
        if operation.kind == .libraryOverlay {
            // A retained library snapshot may overlay membership/watch only. It
            // carries BOTH original field sequence and actual current producer.
            return operation.source.fields.contains("library")
                && facade.acceptsChange(operation.source, field: "library")
                && facade.acceptsChange(operation.source, field: "meta_details", settlingResource: false)
                && facade.metadataSelection(for: operation.source, expected: operation.intent.owner.navigation,
                    settlingResource: false) == operation.selection
        }
        return operation.source.fields.contains("meta_details")
            && facade.acceptsChange(operation.source, field: "meta_details", settlingResource: true)
            && facade.metadataSelection(for: operation.source, expected: operation.intent.owner.navigation)
                == operation.selection
    }

    /// Detach originals before either cancellation can synchronously reenter.
    /// Caller installs its new host/M request first; this helper changes no host ID.
    @MainActor private func detachOwnedMetadataWork() -> @MainActor () -> Void {
        let primary = ownedMetadataTask, overlay = ownedMetadataOverlayTask
        ownedMetadataTask = nil; ownedMetadataOverlayTask = nil
        ownedMetadataDecode = UUID(); ownedMetadataOverlayDecode = UUID()
        let request = ownedMetadataIntent?.host.request
        let retries = sourceRetries
        ownedMetadataIntent = nil; ownedMetadataSelection = nil
        return {
            primary?.cancel()
            overlay?.cancel()
            if let request { retries.cancel(request: request) }
        }
    }

    @MainActor @discardableResult
    private func startOwnedMetadataIntent(_ host: NativeMetadataHostRequest, owner: NativeMetadataOwner,
        refresh: Int? = nil, refind: Int) -> Bool {
        guard ownedMetadataHostRequestIsCurrent(host), nativeMetadataOwnerIsCurrent(owner),
              host.scope.credential == owner.credential,
              host.scope.profileID?.uuidString == owner.navigation.owner.profileID else { return false }
        let intent = NativeMetadataIntent(host: host, owner: owner, refresh: refresh, refind: refind)
        ownedMetadataIntent = intent
        return dispatchOwnedMetadataIntent(intent)
    }
    @MainActor private func dispatchOwnedMetadataIntent(_ intent: NativeMetadataIntent) -> Bool {
        guard nativeMetadataIntentIsCurrent(intent) else { return false }
        let original = VortxNativeMetadataAdmissionFence.Stamp(
            installation: intent.owner.installation, request: intent.host.request)
        // NO B or M held across F dispatch/drain; F -> W insertion remains actual
        // committed admission. Synchronous notification may retire this intent.
        let name = intent.host.action["action"] == .string("Load") ? "Load MetaDetails" : "Unload"
        let focusedLookup = SourceFocus.shared.take(action: intent.host.action,
            fresh: intent.refresh != nil || refindRequest != nil)
        guard let selection = intent.owner.facade.dispatchMetadata(intent.host.action,
            expected: intent.owner.navigation, admissionFence: nativeMetadataAdmissionFence, original: original,
            focusedLookup: focusedLookup) else {
            let failure = intent.owner.facade.lastFailure ?? "unbound"
            NSLog("[CoreBridge] native action rejected: %@", failure)
            VXProbe.log("engine", "refused \(name) -> meta_details reason=\(failure)")
            if failure == "profile_transition_pending" { retryRefusedOwnedMetadataIntent(intent) }
            return false
        }
        guard nativeMetadataIntentIsCurrent(intent),
              intent.owner.facade.metadataSelectionIsCurrent(selection) else { return false }
        ownedMetadataSelection = selection
        ownedMetadataRedispatch.admitted(request: intent.host.request)
        VXProbe.log("engine", "admitted \(name) -> meta_details")
        // HOST no-op seed has explicit original host authority. It never upgrades
        // a callback into a newer task, and must join its retained producing ticket.
        if let seed = intent.owner.facade.captureHostChange(fields: ["meta_details"]),
           intent.owner.facade.metadataSelection(for: seed, expected: intent.owner.navigation) == selection,
           let value = seed.values["meta_details"] {
            scheduleOwnedMetadata(value, intent: intent, selection: selection, source: seed,
                kind: .hostSeed, debounce: false)
        }
        return nativeMetadataIntentIsCurrent(intent) && ownedMetadataSelection == selection
            && intent.owner.facade.metadataSelectionIsCurrent(selection)
    }
    /// Native admission refused this request while an owner transition was pending. A page dispatches its
    /// Load once (on appear), so nothing else would replay it: wait for the facade's mutation FIFO to settle,
    /// then re-dispatch the SAME host request once under a freshly captured owner. Covers Load, Unload and
    /// the re-find phases alike; a newer request, profile or credential wins. If the identity-change replay
    /// admitted the request meanwhile, the retry is spent without detaching the admitted legs.
    @MainActor private func retryRefusedOwnedMetadataIntent(_ intent: NativeMetadataIntent) {
        guard ownedMetadataRedispatch.scheduleRefusalRetry(request: intent.host.request) else { return }
        let facade = intent.owner.facade
        Task { @MainActor [weak self] in
            await facade.settleNativeMutations()
            guard let self, self.ownedMetadataRedispatch.takeRefusalRetry(request: intent.host.request,
                admitted: self.ownedMetadataLoadIsAdmitted(request: intent.host.request)) else { return }
            self.redispatchOwnedMetadataIntent(intent, cause: "owner-transition-settled")
        }
    }
    /// A committed identity change inside the live facade (a sync merge that changed the active add-on set,
    /// binding or account) retires every resource publication, including the page's admitted MetaDetails
    /// Load. Replay the same host request once under the new owner instead of leaving the list empty.
    @MainActor private func replayOwnedMetadataAfterIdentityChange() {
        guard let intent = ownedMetadataIntent, intent.host.action["action"] == .string("Load"),
              nativeFacadeLock.withLock({ nativeFacadeStorage === intent.owner.facade }),
              !nativeMetadataOwnerIsCurrent(intent.owner),
              ownedMetadataRedispatch.claim(.identityChanged, request: intent.host.request) else { return }
        redispatchOwnedMetadataIntent(intent, cause: "identity-changed")
    }
    /// The original host request, CW refresh and re-find phases must still be exactly the intent's; only the
    /// owner is recaptured. Old work is detached and cancelled before the new dispatch, as on any host entry.
    @MainActor @discardableResult
    private func redispatchOwnedMetadataIntent(_ intent: NativeMetadataIntent, cause: String) -> Bool {
        // A different owner must choose an installed on-demand source again.
        guard intent.host.action["args"]?["args"]?["onDemandProvider"] == nil,
              ownedMetadataIntent?.identity == intent.identity,
              ownedMetadataIntent?.host.request == intent.host.request,
              ownedMetadataHostRequestIsCurrent(intent.host),
              appleCWMetaRefreshRequest?.generation == intent.refresh,
              refindGeneration == intent.refind,
              let owner = captureNativeMetadataOwner() else { return false }
        VXProbe.log("engine", "redispatch meta_details cause=\(cause)")
        let cancel = detachOwnedMetadataWork()
        cancel()
        guard ownedMetadataHostRequestIsCurrent(intent.host) else { return false }
        return startOwnedMetadataIntent(intent.host, owner: owner, refresh: intent.refresh, refind: intent.refind)
    }
    /// Whether the page's current host request has an admitted, still-current selection.
    @MainActor private func ownedMetadataLoadIsAdmitted(request: UUID) -> Bool {
        guard let intent = ownedMetadataIntent, intent.host.request == request,
              let selection = ownedMetadataSelection else { return false }
        return intent.owner.facade.metadataSelectionIsCurrent(selection)
    }
    /// Whether the page's current host request is admitted or still owed its refusal retry.
    @MainActor private func ownedMetadataLoadIsInFlight(request: UUID) -> Bool {
        ownedMetadataRedispatch.retryIsPending(request: request) || ownedMetadataLoadIsAdmitted(request: request)
    }

    @MainActor private func continueOwnedMetadataIntent(_ intent: NativeMetadataIntent,
        action: VortxJSON) -> NativeMetadataIntent? {
        guard nativeMetadataIntentIsCurrent(intent),
              let host = prepareOwnedMetadataRequest(action: action, scope: intent.host.scope,
                  identity: intent.identity) else { return nil }
        // A NEW phase has a new immutable M request, retaining exactly the old
        // navigation/source/credential. No captureNativeMetadataOwner after hop.
        let successor = NativeMetadataIntent(host: host, owner: intent.owner,
            refresh: intent.refresh, refind: intent.refind)
        ownedMetadataIntent = successor
        ownedMetadataSelection = nil
        ownedMetadataDecode = UUID(); ownedMetadataOverlayDecode = UUID()
        let primary = ownedMetadataTask, overlay = ownedMetadataOverlayTask
        ownedMetadataTask = nil; ownedMetadataOverlayTask = nil
        primary?.cancel(); overlay?.cancel()
        guard nativeMetadataIntentIsCurrent(successor), dispatchOwnedMetadataIntent(successor) else { return nil }
        return nativeMetadataIntentIsCurrent(successor) ? successor : nil
    }

    @MainActor private func receiveOwnedMetadata(_ event: VortxNativeCoreFacade.SourceEvent,
        origin: NativeCallbackOrigin) {
        guard nativeCallbackOriginIsCurrent(origin), event.producer === origin.producer,
              case .changed(_, let change?) = event.kind,
              let intent = ownedMetadataIntent, nativeMetadataIntentIsCurrent(intent),
              intent.owner.facade === event.producer,
              intent.owner.callbackInstallation == origin.installation,
              intent.owner.credential == origin.credential,
              change.sourceID == event.sourceID else { return }
        let resource = change.fields.contains("meta_details")
        guard resource || (change.fields.contains("library") && !origin.playerWasActive),
              let selection = event.producer.metadataSelection(for: change,
                  expected: intent.owner.navigation, settlingResource: resource),
              selection == ownedMetadataSelection,
              let value = change.values["meta_details"] else { return }
        // The ACTUAL producing ticket came from the callback transaction. Do not
        // use captureMetadataSelection/stateData/metadataSnapshot to mend rejection.
        scheduleOwnedMetadata(value, intent: intent, selection: selection, source: change,
            kind: resource ? .resource : .libraryOverlay, debounce: resource)
    }
    @MainActor private func scheduleOwnedMetadata(_ value: VortxJSON,
        intent: NativeMetadataIntent, selection: VortxNativeCoreFacade.MetadataSelectionReceipt,
        source: VortxNativeCoreFacade.ChangeReceipt, kind: NativeMetadataOperation.Kind, debounce: Bool) {
        guard nativeMetadataIntentIsCurrent(intent), ownedMetadataSelection == selection else { return }
        let decode = UUID(), previous: Task<Void, Never>?
        if kind == .libraryOverlay {
            previous = ownedMetadataOverlayTask; ownedMetadataOverlayTask = nil; ownedMetadataOverlayDecode = decode
        } else {
            previous = ownedMetadataTask; ownedMetadataTask = nil; ownedMetadataDecode = decode
        }
        let operation = NativeMetadataOperation(kind: kind, intent: intent, selection: selection,
            source: source, decode: decode)
        // Wake the first rows and the final ordinary reply. Intermediate replies and
        // later metadata-only changes still share the trailing decode.
        let firstRows = debounce && !hasReadyStreamRows && VortxResourceProjection.hasStreamRows(value)
        let lastReply = debounce && !ordinaryStreamsComplete && VortxResourceProjection.ordinaryStreamsComplete(value)
        let receiver = metadataDecodeReceiver, delay = debounce && !firstRows && !lastReply ? Self.metaDetailsDebounce : 0
        previous?.cancel()
        guard nativeMetadataOperationIsCurrent(operation) else { return }
        let previousStreams = kind == .resource ? ownedStreamReuse : nil
        let task = Task.detached(priority: .userInitiated) { @Sendable [value, delay, receiver, operation, previousStreams] in
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try Task.checkCancellation()
                let (details, reuse) = try NativeStreamDecodeReuse.decode(value, reusing: previousStreams)
                try Task.checkCancellation()
                let status = try Self.streamAddonStatusProjection(value: value, details: details)
                try Task.checkCancellation()
                await receiver.publish(.init(details: details, status: status, reuse: reuse), operation: operation)
            } catch is CancellationError { return }
            catch { VXProbe.log("engine", "owned metadata decode failed; retaining last valid snapshot") }
        }
        // Task creation cannot synchronously execute MainActor receiver on this
        // stack. Still do not leave an old handle if an invariant ever changes.
        if kind == .libraryOverlay { ownedMetadataOverlayTask = task }
        else { ownedMetadataTask = task }
    }
    private static func protectedMetadata(_ details: CoreMetaDetails, membership: LiveStationMembership) -> CoreMetaDetails {
        guard membership.restricted, details.selected?.liveProvider == nil,
              !LiveTypes.contains(details.selected?.metaPath.type ?? "") else { return details }
        return details.onDemandProjection(withholds: { membership.withholds($0, from: $1) },
                                          permitsMetadata: { membership.permitsMetadata($0, from: $1) })
    }

    @MainActor private func publishOwnedMetadata(_ sample: NativeMetadataSample,
        operation: NativeMetadataOperation) {
        let owns: @MainActor @Sendable () -> Bool = { self.nativeMetadataOperationIsCurrent(operation) }
        guard owns() else { return }
        let proposal = captureNativeMetadataPresentationProposal()
        let sourceAdmission = NativeMetadataFrameAdmission.source(facade: operation.intent.owner.facade,
            change: operation.source, selection: operation.selection,
            libraryOverlay: operation.kind == .libraryOverlay)
        if operation.kind == .libraryOverlay {
            guard let merged = Self.libraryMetaDetailsUpdate(current: metaDetails, next: sample.details) else { return }
            _ = commitOwnedMetadataOverlay(merged, expectedProposal: proposal.metadata,
                isCurrent: owns, finalAdmission: sourceAdmission)
            return // no sources/status/epoch/phase settlement from a library marker
        }
        let privacy = LiveStationPrivacy.shared.revision
        let details = sample.details.map { Self.protectedMetadata($0, membership: LiveStationPrivacy.membership) }
        // One immutable frame commits metadata, ready-set epoch and normalized
        // same-buffer status BEFORE any fanout, under original source F admission.
        // This cannot lose an epoch if native B retires A during its later fanout.
        guard commitOwnedMetadataFrame(details: details, status: sample.status,
            expectedProposal: proposal.metadata, isCurrent: { owns() && privacy == LiveStationPrivacy.shared.revision },
            finalAdmission: sourceAdmission), owns() else { return }
        guard privacy == LiveStationPrivacy.shared.revision else { return }
        ownedStreamReuse = sample.reuse
        // Ordinary same-route Load deliberately invalidates indexers but may keep
        // a decoded-equivalent ready presentation. Its seed must relaunch the
        // independent lifecycle even when no metadata setter is needed.
        if let details {
            startNZBIndexerSearchIfNeeded(details: details, isCurrent: owns, lifecycleIsCurrent: { [weak self] in
                guard let self else { return false }
                return self.nativeMetadataSelectionLifecycleIsCurrent(operation.intent, selection: operation.selection)
            }, finalAdmission: .host(facade: operation.intent.owner.facade, selection: operation.selection))
        }
        guard owns(), details?.selected?.onDemandProvider == nil else { return }
        replayPendingEpisodeWatched(isCurrent: owns)
        guard owns() else { return }
        advanceOwnedMetadataPhase(details, operation: operation)
    }

    @MainActor private func advanceOwnedMetadataPhase(_ details: CoreMetaDetails?,
        operation: NativeMetadataOperation) {
        guard operation.kind != .libraryOverlay, nativeMetadataOperationIsCurrent(operation) else { return }
        let invalidated = AppleCWMetaInvalidationPolicy.isUnloaded(hasSelection: details?.selected != nil,
            hasMetaProviders: !(details?.metaItems.isEmpty ?? true),
            hasStreamRequests: !(details?.allStreamGroups.isEmpty ?? true))
        if let request = refindRequest, request.awaitingInvalidation, invalidated {
            guard let action = ownedMetadataLoadAction(type: request.type, id: request.id,
                    streamType: request.streamType, streamId: request.streamID, liveProvider: request.liveProvider),
                  let next = continueOwnedMetadataIntent(operation.intent, action: action),
                  nativeMetadataIntentIsCurrent(next), refindRequest?.generation == request.generation else { return }
            refindRequest = nil
            return
        }
        guard let request = appleCWMetaRefreshRequest,
              operation.intent.refresh == request.generation else { return }
        let settled = request.navigationOnly
            ? details?.appleCWNavigationMeta(for: request.libraryID, streamID: request.streamID) != nil
            : Self.appleCWMetaRefreshIsSettled(details, libraryID: request.libraryID, streamID: request.streamID)
        switch request.phase {
        case .awaitingInvalidation:
            guard invalidated, let action = ownedMetadataLoadAction(type: request.type, id: request.libraryID,
                streamType: request.streamType, streamId: request.streamID),
                  let next = continueOwnedMetadataIntent(operation.intent, action: action),
                  nativeMetadataIntentIsCurrent(next), appleCWMetaRefreshRequest?.generation == request.generation else { return }
            appleCWMetaRefreshRequest?.phase = .awaitingLoadSettlement
        case .awaitingLoadSettlement:
            guard settled, nativeMetadataOperationIsCurrent(operation) else { return }
            appleCWMetaRefreshReceipt = .init(requestGeneration: request.generation,
                selectedMetaID: details?.selectedMetaID, loadedMetaID: details?.meta?.id,
                settled: true, requestedStreamID: request.streamID)
            appleCWMetaRefreshDetails = details
            appleCWMetaRefreshRequest = nil
            // The original host remains, but the completed phase no longer owns
            // subsequent ordinary arrivals. Old tagged operations become stale.
            ownedMetadataIntent = .init(host: operation.intent.host, owner: operation.intent.owner,
                refresh: nil, refind: operation.intent.refind)
        }
    }

    @MainActor private func ownedMetadataLoadAction(type: String, id: String,
        streamType: String?, streamId: String?, liveProvider: String? = nil) -> VortxJSON? {
        if let liveProvider {
            return Self.nativeDirectMetadataLoadAction(type: type, id: id, streamType: streamType,
                streamID: streamId, liveProvider: liveProvider)
        }
        guard let data = try? JSONSerialization.data(withJSONObject:
            metaLoadAction(type: type, id: id, streamType: streamType, streamId: streamId)) else { return nil }
        return try? JSONDecoder().decode(VortxJSON.self, from: data)
    }

    /// Malformed navigation is rejected BEFORE changing clear/host/M/worker
    /// identity. This preserves committed00d's no-side-effect rejection contract.
    private static func nativeMetadataNavigationIsValid(_ action: VortxJSON) -> Bool {
        if action["action"] == .string("Unload") { return true }
        guard action["action"] == .string("Load"),
              action["args"]?["model"] == .string("MetaDetails"),
              case .string = action["args"]?["args"]?["metaPath"]?["id"] else { return false }
        return true
    }
}

extension CoreBridge {
    @MainActor private func dispatchOwnedMetadataHostAction(_ action: [String: Any],
        beforeDispatch: (() -> Void)?) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: action),
              let value = try? JSONDecoder().decode(VortxJSON.self, from: data) else { return false }
        guard Self.nativeMetadataNavigationIsValid(value) else {
            VXProbe.log("engine", "dispatch \(Self.actionName(action)) -> meta_details")
            NSLog("[CoreBridge] native action rejected: %@", "invalid_meta_path")
            return false
        }
        let scope = NativeResourceIntentScope(credential: CredentialScopeRegistry.shared.capture(),
            profileID: ProfileSelectionRead.snapshot()?.activeID)
        let owner = captureNativeMetadataOwner(), identity = UUID()
        metadataPresentation.retireClearAuthority()
        ownedMetadataHostIdentity = identity
        guard let host = prepareOwnedMetadataRequest(action: value, scope: scope, identity: identity) else { return false }
        let cancel = detachOwnedMetadataWork()
        let oldLegacy = metaDetailsWork; metaDetailsWork = nil
        // Generic explicit host dispatch replaces the old CW/refind metadata
        // owner too; only continueOwnedMetadataIntent may preserve its phase.
        appleCWMetaRefreshRequest = nil; appleCWMetaRefreshReceipt = nil; appleCWMetaRefreshDetails = nil
        refindRequest = nil; refindGeneration &+= 1
        cancel(); oldLegacy?.cancel()
        // The old cancellation handler can install a successor before the
        // optional caller hook. It must not receive an already-retired turn.
        guard ownedMetadataHostRequestIsCurrent(host) else { return false }
        beforeDispatch?()
        guard ownedMetadataHostRequestIsCurrent(host), let owner else { return false }
        return startOwnedMetadataIntent(host, owner: owner, refind: refindGeneration)
    }
}

extension CoreBridge {
    /// Called ONLY by03 while its original clearIdentity is owned. Pure plain
    /// retirement precedes all callouts. Returned closure holds captured old
    /// handles, not a lookup of whatever work a callback installs afterwards.
    @MainActor private func detachNativeMetadataClearEffects(preservingClear clear: UUID)
        -> @MainActor () -> Void {
        precondition(metadataPresentation.ownsClear(clear))
        ownedMetadataHostIdentity = UUID()
        let cancelOwned = detachOwnedMetadataWork()
        appleCWMetaRefreshGeneration &+= 1
        appleCWMetaRefreshRequest = nil; appleCWMetaRefreshReceipt = nil; appleCWMetaRefreshDetails = nil
        refindGeneration &+= 1; refindRequest = nil
        pendingEpisodeWatched.removeAll()
        let cancelIndexer = detachNZBIndexerResults()
        return { cancelOwned(); cancelIndexer() }
    }
    @MainActor private func detachNZBIndexerResults() -> @MainActor () -> Void {
        let old = Array(nzbIndexerTasks.values)
        let retries = sourceRetries, retiring = nzbIndexerGeneration
        nzbRecoveryBatch = nil
        nzbIndexerGeneration &+= 1
        nzbIndexerTasks.removeAll(); nzbIndexerResults.removeAll(); nzbIndexerTerminal.removeAll()
        activeNZBIndexerKey = nil; activeNZBIndexerCount = 0
        return {
            retries.cancel(indexerGeneration: retiring)
            for task in old { task.cancel() }
        }
    }
    @MainActor private func invalidateNZBIndexerResults() { detachNZBIndexerResults()() }

    @MainActor private func startNZBIndexerSearchIfNeeded(details: CoreMetaDetails,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        lifecycleIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        finalAdmission: NativeMetadataFrameAdmission) {
        guard details.selected?.liveProvider == nil, details.selected?.onDemandProvider == nil,
              isCurrent(), lifecycleIsCurrent() else { return }
        let scope = NZBIndexerStore.captureScope()
        let document = NZBIndexerStore.load(scope: scope)
        guard !document.enabled.isEmpty, let meta = details.meta else { return }
        let activityScope = NZBIndexerActivity.permits(scope) ? scope : nil
        let streamID = details.selected?.streamPath?.id
        let key = NZBIndexerResultKey(owner: scope.identity, profileID: scope.profileID,
            revision: document.revision, titleID: meta.id, streamID: streamID)
        guard !nzbIndexerTerminal.contains(key), nzbIndexerResults[key] == nil,
              nzbIndexerTasks[key] == nil else { return }
        let beforeCancellation = nzbIndexerGeneration
        let stale = nzbIndexerTasks.filter { $0.key != key }
        for oldKey in stale.keys { nzbIndexerTasks.removeValue(forKey: oldKey) }
        for task in stale.values { task.cancel() }
        guard isCurrent(), lifecycleIsCurrent(), nzbIndexerGeneration == beforeCancellation else { return }
        let video = streamID.flatMap { id in meta.videos?.first { $0.id == id } }
        let query = NZBIndexerClient.Search(title: meta.name,
            imdbID: meta.id.hasPrefix("tt") ? meta.id : nil, season: video?.season,
            episode: video?.episode, isSeries: meta.type == "series")
        // Do not terminalize an episode whose inventory has not arrived yet.
        if query.isSeries, query.season == nil || query.episode == nil { return }
        let configs = document.enabled.compactMap { config -> (NZBIndexerConfig, String)? in
            NZBIndexerStore.apiKey(for: config.id, scope: scope, expectedRevision: document.revision).map { (config, $0) }
        }
        guard !configs.isEmpty, isCurrent(), lifecycleIsCurrent(),
              nzbIndexerGeneration == beforeCancellation else { return }
        nzbIndexerResults.removeAll(); nzbIndexerTerminal.removeAll()
        nzbRecoveryBatch = nil
        activeNZBIndexerKey = key; activeNZBIndexerCount = configs.count
        nzbIndexerGeneration &+= 1
        let generation = nzbIndexerGeneration
        let ownsIndexer: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return lifecycleIsCurrent() && self.nzbIndexerGeneration == generation
        }
        let proposal = captureNativeMetadataPresentationProposal()
        _ = advanceNativeStreamsEpoch(expectedProposal: proposal.streams,
            isCurrent: { isCurrent() && ownsIndexer() }, finalAdmission: finalAdmission)
        guard ownsIndexer() else {
            // A nested successor has a different generation. Never clear it.
            if nzbIndexerGeneration == generation, activeNZBIndexerKey == key {
                activeNZBIndexerKey = nil; activeNZBIndexerCount = 0
            }
            return
        }
        nzbIndexerTasks[key] = Task { @MainActor [weak self] in
            defer {
                if let self, self.nzbIndexerGeneration == generation { self.nzbIndexerTasks[key] = nil }
            }
            var output: [(Int, CoreStreamSourceGroup)] = []
            var failed: Set<Int> = []
            await withTaskGroup(of: (Int, IndexerAnswer).self) { group in
                for (index, pair) in configs.enumerated() {
                    let (config, apiKey) = pair
                    group.addTask {
                        (index, await Self.searchIndexer(config: config, apiKey: apiKey, query: query, scope: scope,
                            activityScope: activityScope, document: document, key: key, isCurrent: ownsIndexer))
                    }
                }
                for await (slot, result) in group {
                    switch result {
                    case .failed: failed.insert(slot)
                    case .answered(let rows?): output.append((slot, rows))
                    case .answered(nil), .retired: break
                    }
                }
            }
            guard !Task.isCancelled, let self, ownsIndexer(), NZBIndexerStore.isCurrent(scope),
                  NZBIndexerStore.load(scope: scope).revision == key.revision,
                  scope.profileID == key.profileID,
                  self.metaDetails?.meta?.id == key.titleID,
                  self.metaDetails?.selected?.streamPath?.id == key.streamID else { return }
            // lifecycleIsCurrent retains the ORIGINAL selected resource/task,
            // not only these user-facing ID checks. Later same-selection batches
            // need not discard this already-authorized independent indexer job.
            self.nzbIndexerResults[key] = output.sorted { $0.0 < $1.0 }.map(\.1)
            if !failed.isEmpty {
                self.nzbRecoveryBatch = NZBRecoveryBatch(query: query,
                    providers: configs.map { ($0.0.id, $0.0.name) }, failed: failed)
            }
            self.nzbIndexerTerminal.insert(key)
            let finalProposal = self.captureNativeMetadataPresentationProposal()
            _ = self.advanceNativeStreamsEpoch(expectedProposal: finalProposal.streams,
                isCurrent: ownsIndexer, finalAdmission: finalAdmission)
        }
    }

    @MainActor func addonOrderDidChange() {
        let host = ownedMetadataHostIdentity, publication = capturePublicationToken()
        let installation = nativeMetadataAdmissionFence.captureInstallation()
        let proposal = captureNativeMetadataPresentationProposal()
        _ = advanceNativeStreamsEpoch(expectedProposal: proposal.streams, isCurrent: {
            self.ownedMetadataHostIdentity == host && self.publicationEpochMatches(publication)
                && self.nativeMetadataAdmissionFence.captureInstallation() == installation
        }, finalAdmission: .localOriginal)
    }
    @MainActor func nzbIndexerConfigurationDidChange() {
        let originalIntent = ownedMetadataIntent, selection = ownedMetadataSelection
        let host = ownedMetadataHostIdentity, publication = capturePublicationToken()
        let installation = nativeMetadataAdmissionFence.captureInstallation()
        let proposal = captureNativeMetadataPresentationProposal()
        let ownsHost: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.ownedMetadataHostIdentity == host && self.publicationEpochMatches(publication)
                && self.nativeMetadataAdmissionFence.captureInstallation() == installation
        }
        let cancel = detachNZBIndexerResults()
        cancel()
        guard ownsHost() else { return }
        _ = advanceNativeStreamsEpoch(expectedProposal: proposal.streams,
            isCurrent: ownsHost, finalAdmission: .localOriginal)
        guard ownsHost(), let intent = originalIntent, let selection,
              nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection),
              let details = metaDetails else { return }
        let owns: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return ownsHost() && self.nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection)
        }
        startNZBIndexerSearchIfNeeded(details: details, isCurrent: owns, lifecycleIsCurrent: owns,
            finalAdmission: .host(facade: intent.owner.facade, selection: selection))
    }

    @MainActor private func replayPendingEpisodeWatched(isCurrent: @MainActor () -> Bool) {
        let now = Date()
        for key in Array(pendingEpisodeWatched.keys) {
            guard isCurrent() else { return }
            guard let pending = pendingEpisodeWatched[key] else { continue }
            switch LibraryWatchedMutationPolicy.deferredDecision(
                expiresAt: pending.expiresAt, now: now,
                ownsContext: pending.target.stillOwnsCurrentContext(core: self),
                logoutPending: logoutAccountMutationPending,
                metadataMatches: episodeWatchedMetadataMatches(pending.meta)) {
            case .discard:
                guard isCurrent() else { return }
                if pendingEpisodeWatched[key]?.identity == pending.identity {
                    pendingEpisodeWatched.removeValue(forKey: key)
                }
                continue
            case .wait: continue
            case .dispatch: break
            }
            guard isCurrent(), pendingEpisodeWatched[key]?.identity == pending.identity else { return }
            var payload: [String: Any] = ["id": pending.meta.videoId]
            if let season = pending.meta.season { payload["season"] = season }
            if let episode = pending.meta.episode { payload["episode"] = episode }
            let admitted = dispatchMetaDetails(["action": "MarkVideoAsWatched", "args": [payload, true]])
            // Dispatch may synchronously call user observers. Preserve a new
            // same-key gesture instead of deleting it using only a string key.
            guard isCurrent() else { return }
            if admitted, pendingEpisodeWatched[key]?.identity == pending.identity {
                pendingEpisodeWatched.removeValue(forKey: key)
                VXProbe.log("playback", "deferred episode watched mark dispatched to exact metadata")
            }
        }
    }

    /// Actual field-nil Unload is rejected by the native ctx adapter, but its
    /// existing Bridge contract retires pending metadata before authentication
    /// callers proceed. Carry that ORIGINAL retirement through the hook; never
    /// clear a newer request installed by the hook after it returns.
    @MainActor private func prepareNativeGlobalMetadataRetirement() -> NativeMetadataDirectEntry? {
        guard let entry = prepareNativeMetadataDirectEntry(
            action: .object(["action": .string("Unload")])) else { return nil }
        appleCWMetaRefreshRequest = nil; appleCWMetaRefreshReceipt = nil; appleCWMetaRefreshDetails = nil
        refindRequest = nil; refindGeneration &+= 1
        return entry
    }
}


// MARK: - Captured encrypted-profile playlists
extension CoreBridge {
    struct NativePlaylistTarget {
        let profileID: UUID
        fileprivate let owner: NativeWatchlistTarget
        // These existing lock-only helpers are profile/credential gesture authority, despite
        // their historical import name; neither carries an add-on registry or import payload.
        fileprivate let authority: NativeXperienceCommitAuthority
        fileprivate let lifetime: XperienceImportLifetime
    }
    @MainActor func captureNativePlaylistTarget() throws -> NativePlaylistTarget {
        guard let owner = captureNativeWatchlistTarget(), case .account = owner.owner.credential.scope,
              let profileID = UUID(uuidString: owner.binding.profileID),
              owner.facade.capturedPlaylistRegisters(expected: owner.binding) != nil else {
            throw VortxNativeError.closed
        }
        let lifetime = XperienceImportLifetime()
        return .init(profileID: profileID, owner: owner,
            authority: .init(core: self, target: owner, lifetime: lifetime), lifetime: lifetime)
    }
    @MainActor func retireNativePlaylistTarget(_ target: NativePlaylistTarget) { target.lifetime.revoke() }
    @MainActor func nativePlaylistContextIsCurrent(_ target: NativePlaylistTarget) -> Bool {
        nativeWatchlistTargetIsCurrent(target.owner)
            && target.owner.facade.capturedPlaylistBindingIsCurrent(expected: target.owner.binding)
    }
    @MainActor func nativePlaylistTargetIsCurrent(_ target: NativePlaylistTarget) -> Bool {
        target.lifetime.isActive && nativePlaylistContextIsCurrent(target)
    }
    @MainActor func nativePlaylistRegisters(target: NativePlaylistTarget) throws -> [String: VortxJSON] {
        guard nativePlaylistTargetIsCurrent(target),
              let fields = target.owner.facade.capturedPlaylistRegisters(expected: target.owner.binding) else {
            throw VortxNativeError.superseded
        }
        return fields
    }
    @MainActor func prepareNativePlaylistExportBudget(target: NativePlaylistTarget) async throws -> XperiencePreparedExport {
        guard nativePlaylistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        // Reuse the actual complete-account sizing witness and provider/peer reconciliation.
        // The historical helper name does not make this a new transport or import operation.
        return try await VortXSyncManager.shared.prepareXperienceExportBudget(capture: target.owner.owner.credential,
            sourceIsCurrent: { [weak self] in self?.nativePlaylistTargetIsCurrent(target) == true })
    }
    @MainActor func saveNativePlaylist(_ edit: VortxNativeHostFieldEdit, target: NativePlaylistTarget,
                                     validator: XperiencePreparedExport) async throws -> VortxJSON {
        try Task.checkCancellation()
        guard nativePlaylistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        try VortxNativePlaylist.validateMutation(edit, fields: nativePlaylistRegisters(target: target))
        let accepted = try await target.owner.facade.setCapturedPlaylistField(edit, expected: target.owner.binding,
            sourceAuthority: target.authority, checkpointValidator: validator)
        guard nativePlaylistTargetIsCurrent(target) else { throw VortxNativeError.superseded }
        guard let receiptOwner = nativePlaylistReceiptOwner(target.owner) else { throw VortxNativeError.superseded }
        let originalCapture = target.owner.owner.credential
        // This publishes only pending intent after local CAS. It does not label a cloud save.
        _ = VortXSyncManager.shared.registerNativePlaylistMutation(credentialCapture: originalCapture,
            owner: receiptOwner, field: edit.field, register: accepted)
        return accepted // Local durable register only; cloud proof requires an exact accepted export.
    }
}


extension CoreBridge {

    @MainActor func captureNativePlaylistReceiptOwner() -> NativePlaylistReceiptOwner? {
        guard let target = captureNativeWatchlistTarget() else { return nil }
        return nativePlaylistReceiptOwner(target)
    }
    @MainActor private func nativePlaylistReceiptOwner(_ target: NativeWatchlistTarget) -> NativePlaylistReceiptOwner? {
        guard case .account = target.owner.credential.scope, let accountGeneration = target.owner.accountGeneration else { return nil }
        return .init(credentialNamespace: target.owner.credential.namespace,
            credentialGeneration: target.owner.credential.generation, accountGeneration: accountGeneration,
            profileID: target.owner.profileID, profileKey: target.binding.profileID,
            profileGeneration: target.binding.profileGeneration,
            sessionGeneration: target.owner.sessionGeneration)
    }

    /// Receipt check ignores the short-lived save-operation latch but requires the original account,
    /// session, profile, account generation and profile generation to remain selected and installed.
    @MainActor func nativePlaylistReceiptOwnerIsCurrent(_ owner: NativePlaylistReceiptOwner) -> Bool {
        guard let current = captureNativeWatchlistTarget() else { return false }
        return current.owner.credential.namespace == owner.credentialNamespace
            && current.owner.credential.generation == owner.credentialGeneration
            && current.owner.sessionGeneration == owner.sessionGeneration
            && current.owner.accountGeneration == owner.accountGeneration && current.owner.profileID == owner.profileID
            && current.binding.profileID == owner.profileKey
            && current.binding.profileGeneration == owner.profileGeneration
            && nativeWatchlistTargetIsCurrent(current)
    }
}

// MARK: - Explicit per-series subtitle choices in the signed-in profile
extension CoreBridge {
    struct SeriesSubtitleOffer {
        let choice: SeriesSubtitleShare
        fileprivate let viewer: NativeWatchlistTarget
        fileprivate let series: String
        fileprivate let field: String
        fileprivate let baseline: VortxJSON?
    }

    @MainActor private func seriesSubtitleViewerIsCurrent(_ viewer: NativeWatchlistTarget) -> Bool {
        let sync = VortXSyncManager.shared
        guard case .account(let account) = viewer.owner.credential.scope, sync.isSignedIn,
              sync.account?.id == account.uuidString.lowercased(),
              sync.accountRestoreState != .restoring, sync.accountRestoreState != .failed,
              let profile = ProfileStore.shared.active, profile.id == viewer.owner.profileID,
              !profile.isKids, !profile.usesOwnAccount,
              viewer.binding.scope.account == viewer.owner.credential.namespace,
              nativeWatchlistTargetIsCurrent(viewer) else { return false }
        // This lock-only check verifies the published profile header and denies queued
        // profile transitions. It reads no playlists or resource registry.
        return viewer.facade.capturedPlaylistBindingIsCurrent(expected: viewer.binding)
    }

    /// Inspect just this one register in the acknowledged local projection. A missing carrier
    /// is not permission to create a field. Opening Subtitle Settings must never start a pull.
    @MainActor func seriesSubtitleOffer(series: String, target: PlaybackMutationTarget) -> SeriesSubtitleOffer? {
        guard let viewer = captureNativeWatchlistTarget(), case .account(let account) = viewer.owner.credential.scope,
              PlaybackMutationOwnershipPolicy.allowsNative(target, binding: viewer.owner),
              let field = SeriesSubtitleShare.field(account: account, profile: viewer.owner.profileID, series: series),
              let snapshot = viewer.facade.profileSnapshot(), snapshot.generation == viewer.binding.accountGeneration,
              snapshot.state["activeProfileId"] == .string(viewer.binding.profileID),
              snapshot.host["schemaVersion"] == .integer(1) || snapshot.host["schemaVersion"] == .unsigned(1),
              snapshot.host["scope"] == .string(viewer.binding.scope.account),
              snapshot.host["ownerProfileId"] == .string(viewer.binding.scope.ownerProfileID),
              case .object(let profiles) = snapshot.host["profiles"] else { return nil }
        var baseline: VortxJSON?
        if let entry = profiles[viewer.binding.profileID] {
            guard case .object(let fields) = entry["fields"] else { return nil }
            baseline = fields[field]
        }
        var saved: String?
        if let baseline {
            guard case .object(let register) = baseline, register.count == 3,
                  case .string(let actor) = register["actor"], VortxNativeHostPreferences.validActor(actor)
            else { return nil }
            switch register["clock"] {
            case .integer(let n) where n >= 0 && UInt64(n) <= VortxNativeHostPreferences.maxClock: break
            case .unsigned(let n) where n <= VortxNativeHostPreferences.maxClock: break
            default: return nil
            }
            switch register["value"] {
            case .string(let value): saved = value
            case .null: break
            default: return nil
            }
        }
        guard seriesSubtitleViewerIsCurrent(viewer),
              let choice = SeriesSubtitleShare(local: SeriesSubtitleMemory.choice(for: series), saved: saved),
              !choice.actions.isEmpty else { return nil }
        return .init(choice: choice, viewer: viewer, series: series, field: field, baseline: baseline)
    }

    /// Use copies a semantic choice into device memory for the next load. Save and Remove
    /// change one clocked profile field through the existing authenticated checkpoint and FIFO.
    @MainActor func performSeriesSubtitleAction(_ action: SeriesSubtitleShare.Action, offer: SeriesSubtitleOffer,
                                                holdForCurrentLoad: (SeriesSubtitleChoice?) -> Void,
                                                playerIsCurrent: @MainActor () -> Bool) async -> String? {
        @MainActor func current() -> Bool {
            playerIsCurrent() && seriesSubtitleViewerIsCurrent(offer.viewer)
        }
        @MainActor func unchanged() -> Bool {
            guard current(), let fresh = seriesSubtitleOffer(series: offer.series, target: .native(offer.viewer.owner))
            else { return false }
            return fresh.field == offer.field && fresh.choice == offer.choice
                && VortxNativeHostFieldEvidence.json(fresh.baseline, offer.baseline)
        }
        let retry = "Check the latest subtitle choice and try again."
        guard offer.choice.actions.contains(action), unchanged() else { return current() ? retry : nil }
        if action == .use {
            guard offer.choice.adopt(series: offer.series, profile: offer.viewer.owner.profileID,
                                     holdForCurrentLoad: holdForCurrentLoad) else { return retry }
            return "This device will use the saved choice on the next load."
        }
        let value: VortxJSON
        if action == .remove {
            value = .null
        } else {
            guard let wire = offer.choice.localValue else { return retry }
            value = .string(wire)
        }
        do {
            let target = try captureNativeXperienceTarget()
            defer { retireNativeXperienceTarget(target) }
            guard current() else { return nil }
            let budget = try await prepareNativeXperienceExportBudget(target: target)
            try Task.checkCancellation()
            guard unchanged(), nativeXperienceTargetIsCurrent(target) else { return current() ? retry : nil }
            let edit = VortxNativeHostFieldEdit(field: offer.field, expectedRegister: offer.baseline, value: value)
            _ = try await target.owner.facade.setCapturedHostProfileField(edit,
                expected: target.owner.binding, registry: target.registry,
                sourceAuthority: target.authority, checkpointValidator: budget,
                admission: { fields in
                    if edit.value != .null, fields[edit.field]?["value"] == nil || fields[edit.field]?["value"] == .null {
                        let count = fields.lazy.filter {
                            $0.key.hasPrefix(SeriesSubtitleShare.prefix) && $0.value["value"] != .null
                        }.prefix(200).count
                        guard count < 200 else { throw VortxNativeError.invalidSnapshot }
                    }
                })
            guard current(), nativeXperienceTargetIsCurrent(target) else { return nil }
            return action == .remove ? "Removal queued for profile sync. Device choice kept."
                                     : "Subtitle choice queued for profile sync."
        } catch {
            return current() ? retry : nil
        }
    }
}

extension CoreBridge.NativePlaybackReadCapability {
    /// Parental-only edits do not change the native account generation. Recheck the
    /// acknowledged member and its primary before releasing a season file to a renderer.
    func permitsSeasonSubtitles() -> Bool {
        let id = facadeBinding.profileID, owner = facadeBinding.scope.ownerProfileID
        guard let snapshot = facade.profileSnapshot(), snapshot.generation == publishedAccount,
              snapshot.host["scope"] == .string(facadeBinding.scope.account),
              snapshot.host["ownerProfileId"] == .string(owner), snapshot.state["activeProfileId"] == .string(id),
              let records = snapshot.state["roster"]?["profiles"], let member = records[id],
              SceneCareRoster.unrestricted(member, id: id, owner: id == owner) else { return false }
        if id != owner, member["account"]?["kind"] != .string("own") {
            guard let primary = records[owner], SceneCareRoster.unrestricted(primary, id: owner, owner: true) else { return false }
        }
        return isCurrent()
    }
}

extension CoreBridge {
    /// The device choice and every draft belong to one authenticated installation and profile.
    struct SourcePatternOwner {
        fileprivate let target: NativeWatchlistTarget
        var profile: UUID { target.owner.profileID }
        var namespace: String { target.owner.credential.namespace }
    }

    @MainActor func sourcePatternOwner() -> SourcePatternOwner? {
        guard let target = captureNativeWatchlistTarget(), case .account = target.owner.credential.scope,
              target.binding.scope.account == target.owner.credential.namespace,
              !ProfileStore.shared.needsPicker, ProfileStore.shared.active?.id == target.owner.profileID else { return nil }
        return .init(target: target)
    }

    @MainActor func sourcePatternOwnerIsCurrent(_ owner: SourcePatternOwner) -> Bool {
        nativeWatchlistTargetIsCurrent(owner.target) && !ProfileStore.shared.needsPicker &&
            ProfileStore.shared.active?.id == owner.profile
    }

    @MainActor func sourcePatternRegister(_ owner: SourcePatternOwner) throws -> VortxJSON? {
        guard sourcePatternOwnerIsCurrent(owner), let registry = owner.target.facade.registryBinding,
              let snapshot = owner.target.facade.capturedHostProfileSnapshot(
                expected: owner.target.binding, registry: registry),
              sourcePatternOwnerIsCurrent(owner) else { throw SourcePatternTerms.Failure.changed }
        return snapshot.registers[SourcePatternTerms.field]
    }

    @MainActor func saveSourcePatterns(_ terms: SourcePatternTerms, owner: SourcePatternOwner,
                                       baseline: VortxJSON?, target: NativeXperienceTarget) async throws {
        try Task.checkCancellation()
        guard sourcePatternOwnerIsCurrent(owner), nativeXperienceTargetIsCurrent(target),
              ProfileStore.shared.active?.isKids == false,
              try SourcePatternTerms.decode(terms.wire) == terms else { throw SourcePatternTerms.Failure.changed }
        let edit = VortxNativeHostFieldEdit(field: SourcePatternTerms.field, expectedRegister: baseline,
                                            value: terms.wire.map(VortxJSON.string) ?? .null)
        let validator = try await prepareNativeXperienceExportBudget(target: target)
        try Task.checkCancellation()
        guard sourcePatternOwnerIsCurrent(owner), nativeXperienceTargetIsCurrent(target),
              ProfileStore.shared.active?.isKids == false else { throw SourcePatternTerms.Failure.changed }
        _ = try await target.owner.facade.setCapturedHostProfileField(edit, expected: owner.target.binding,
            registry: target.registry, sourceAuthority: target.authority, checkpointValidator: validator)
        guard sourcePatternOwnerIsCurrent(owner), nativeXperienceTargetIsCurrent(target) else {
            throw SourcePatternTerms.Failure.changed
        }
    }
}

#if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
extension CoreBridge {
    /// A repair may outlive the menu. Retain its original resource producer
    /// and reject a changed registry or result even before the next UI frame.
    @MainActor func captureNativeUsenetSelection(libraryID: String, type: String,
                                                episodeID: String?) -> (@Sendable () -> Bool)? {
        guard let intent = ownedMetadataIntent, let selection = ownedMetadataSelection,
              nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection),
              let selected = selection.selection,
              selected["metaPath"]?["id"] == .string(libraryID),
              selected["metaPath"]?["type"] == .string(type),
              episodeID.map({ selected["streamPath"]?["id"] == .string($0) }) ?? true else { return nil }
        let facade = intent.owner.facade, installation = intent.owner.installation
        let lifetime = nativeMetadataAdmissionFence
        guard let source = facade.captureHostChange(fields: ["meta_details"]),
              facade.metadataSelection(for: source, expected: intent.owner.navigation) == selection else { return nil }
        return {
            lifetime.captureInstallation() == installation && facade.metadataSelectionIsCurrent(selection)
                && facade.acceptsChange(source, field: "meta_details", settlingResource: true)
        }
    }
}
#endif

extension CoreBridge {
    struct FailedSource: Identifiable {
        let id: SourceRetryQueue.Key
        let name: String

        init(id: SourceRetryQueue.Key, name: String) {
            self.id = id
            self.name = id.provider.safeName(name)
        }
    }

    /// No keychain reads or requests from the view. Only opaque slot IDs leave this projector.
    @MainActor func failedSources(title: String, episode: String?) -> [FailedSource] {
        guard nzbRecoveryBatch?.failed.isEmpty == false ||
                metadataPresentation.acceptedStatus?.rows.contains(where: { $0.error != nil }) == true,
              let details = metaDetails, let selected = details.selected, selected.liveProvider == nil,
              selected.metaPath.id == title, !title.isEmpty,
              episode.map({ $0 == selected.streamPath?.id }) ?? (selected.metaPath.type == "movie"),
              let intent = ownedMetadataIntent, let selection = ownedMetadataSelection,
              selection.selection?["onDemandProvider"] == nil || selection.selection?["onDemandProvider"] == .null,
              let scope = sourceRetryOwner(intent: intent, selection: selection),
              let account = VortXSyncManager.shared.sourceRetryGeneration else { return [] }
        let profile = ContinueWatchingPreferences.selectionEpoch
        func identifier(_ provider: SourceRetryQueue.Provider) -> SourceRetryQueue.Key {
            .init(request: intent.host.request, accountIntent: account, profileVisit: profile, provider: provider)
        }
        var result: [FailedSource] = []
        if let projection = metadataPresentation.acceptedStatus, projection.selected == selected,
           projection.rows.contains(where: { $0.error != nil }),
           let frame = intent.owner.facade.metadataSnapshot(expected: selection),
           VortxResourceProjection.ordinaryStreamsComplete(frame),
           frame["metaItems"]?.array?.contains(where: { $0["content"]?["type"] == .string("Loading") }) == false,
           let rows = frame["streams"]?.array, rows.count == projection.rows.count {
            let names = addonNamesByBase()
            let disabled = ProfileStore.activeDisabledAddons()
            for (slot, row) in projection.rows.enumerated() where row.error != nil {
                let raw = rows[slot]
                guard raw["request"]?["base"] == .string(row.request.base),
                      raw["request"]?["path"] == selection.selection?["streamPath"],
                      !disabled.contains(ProfileAddonPreferencesPolicy.identity(row.request.base)),
                      raw["content"]?["type"] == .string("Err"),
                      let code = raw["content"]?["content"]?["code"]?.stringValue,
                      VortxResourceProjection.StreamRetry.supports(code) else { continue }
                result.append(.init(id: identifier(.addon(slot)),
                                    name: names[row.request.base] ?? String(localized: "Add-on")))
            }
        }
        if let batch = nzbRecoveryBatch, let key = activeNZBIndexerKey, key.owner == scope.identity,
           key.titleID == title, key.streamID == selected.streamPath?.id, nzbIndexerTerminal.contains(key) {
            for slot in batch.failed.sorted() where batch.providers.indices.contains(slot) {
                result.append(.init(id: identifier(.indexer(slot, generation: nzbIndexerGeneration)),
                                    name: batch.providers[slot].name))
            }
        }
        return result
    }

    @MainActor private func sourceRetryOwner(intent: NativeMetadataIntent,
        selection: VortxNativeCoreFacade.MetadataSelectionReceipt) -> NZBIndexerStore.Scope? {
        let scope = NZBIndexerStore.captureScope()
        guard !enginePublicationBlocked, !switchInFlight, !logoutAccountMutationPending,
              VortXSyncManager.shared.sourceRetryGeneration != nil, NZBIndexerActivity.permits(scope),
              scope.capture == intent.owner.credential, intent.host.scope.profileID == scope.profileID,
              nativeMetadataSelectionLifecycleIsCurrent(intent, selection: selection) else { return nil }
        return scope
    }

    @MainActor func retrySource(_ key: SourceRetryQueue.Key, title: String, episode: String?, visit: UUID) {
        guard let intent = ownedMetadataIntent, key.request == intent.host.request,
              let selection = ownedMetadataSelection, let scope = sourceRetryOwner(intent: intent, selection: selection),
              key.accountIntent == VortXSyncManager.shared.sourceRetryGeneration,
              key.profileVisit == ContinueWatchingPreferences.selectionEpoch,
              let owner = VortXSyncManager.shared.captureSourceRetryOwner(),
              let online = ConnectivityMonitor.shared.captureSourceRetryPath(),
              failedSources(title: title, episode: episode).contains(where: { $0.id == key }) else { return }
        let permitted: @Sendable () -> Bool = {
            owner() && online() && CredentialScopeRegistry.shared.isCurrent(scope.capture) &&
                ProfileSelectionRead.snapshot()?.activeID == scope.profileID && !ProfileStore.activeIsKids()
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, permitted(), ConnectivityMonitor.shared.permitsSourceRetry,
                  ContinueWatchingPreferences.selectionEpoch == key.profileVisit,
                  self.sourceRetryOwner(intent: intent, selection: selection) == scope else { return false }
            if case .indexer(_, let generation) = key.provider {
                return self.nzbIndexerGeneration == generation
            }
            return true
        }
        sourceRetries.begin(key, visit: visit, current: current) { [weak self] in
            guard let self else { return false }
            switch key.provider {
            case .addon(let slot):
                guard let rows = self.metadataPresentation.acceptedStatus?.rows, rows.indices.contains(slot),
                      !ProfileStore.shared.isAddonDisabledForActive(base: rows[slot].request.base) else { return false }
                let provider = ProfileAddonPreferencesPolicy.identity(rows[slot].request.base)
                return await intent.owner.facade.retryStream(slot: slot, expected: selection,
                    admissionFence: self.nativeMetadataAdmissionFence,
                    original: .init(installation: intent.owner.installation, request: key.request),
                    permitted: { permitted() && !ProfileStore.activeDisabledAddons().contains(provider) },
                    current: current)
            case .indexer(let slot, _):
                guard let batch = self.nzbRecoveryBatch, batch.failed.contains(slot), batch.providers.indices.contains(slot),
                      let original = self.activeNZBIndexerKey, original.owner == scope.identity,
                      let groups = self.nzbIndexerResults[original],
                      !groups.contains(where: { $0.id == "nzbindexer:" + batch.providers[slot].id }) else { return false }
                let document = NZBIndexerStore.load(scope: scope)
                guard document.revision == original.revision,
                      let config = document.enabled.first(where: { $0.id == batch.providers[slot].id }),
                      let apiKey = NZBIndexerStore.apiKey(for: config.id, scope: scope, expectedRevision: original.revision)
                      else { return false }
                let answer = await Self.searchIndexer(config: config, apiKey: apiKey, query: batch.query,
                    scope: scope, activityScope: scope, document: document, key: original, isCurrent: current,
                    permitted: permitted)
                guard !Task.isCancelled, current(), self.activeNZBIndexerKey == original,
                      NZBIndexerStore.isCurrent(scope, revision: original.revision),
                      let latest = self.nzbRecoveryBatch, latest.failed.contains(slot),
                      let rows = self.nzbIndexerResults[original], case .answered(let recovered) = answer else { return false }
                if let recovered {
                    guard let merged = latest.inserting(recovered, into: rows, slot: slot, id: { $0.id }) else { return false }
                    self.nzbIndexerResults[original] = merged
                }
                self.nzbRecoveryBatch?.failed.remove(slot)
                let proposal = self.captureNativeMetadataPresentationProposal()
                return self.advanceNativeStreamsEpoch(expectedProposal: proposal.streams, isCurrent: current,
                    finalAdmission: .host(facade: intent.owner.facade, selection: selection))
            }
        }
    }

    private enum IndexerAnswer: Sendable {
        case answered(CoreStreamSourceGroup?)
        case failed, retired
    }

    private static func searchIndexer(config: NZBIndexerConfig, apiKey: String, query: NZBIndexerClient.Search,
        scope: NZBIndexerStore.Scope, activityScope: NZBIndexerStore.Scope?, document: NZBIndexerStoreDocument,
        key: NZBIndexerResultKey, isCurrent: @escaping @MainActor @Sendable () -> Bool,
        permitted: @Sendable () -> Bool = { true }) async -> IndexerAnswer {
        do {
            try Task.checkCancellation()
            let releases = try await NZBIndexerClient.search(config: config, apiKey: apiKey, search: query,
                scope: activityScope, revision: document.revision, isCurrent: {
                    isCurrent() && NZBIndexerStore.isCurrent(scope, revision: document.revision)
                }, permitted: permitted)
            try Task.checkCancellation()
            let stamp = key.refusalScope
            let provider = UsenetIndexerRefusals.provider(scope: stamp, id: config.id)
            let streams = releases.compactMap {
                Self.nzbIndexerStream($0, indexerName: config.name, scope: stamp, provider: provider)
            }
            return .answered(streams.isEmpty ? nil : CoreStreamSourceGroup(
                id: "nzbindexer:" + config.id, addon: config.name, streams: streams))
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled ||
                (error as? NZBIndexerClient.Failure) == .invalidRequest { return .retired }
            return .failed
        }
    }
}
