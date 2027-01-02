import Foundation
import CryptoKit
import Metal
import ImageIO
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import Libmpv
#if canImport(Libavfilter)
import Libavfilter
#endif
import AVFoundation
import os

/// Own the native representation until load admission settles. In particular, lavf option maps cannot
/// round-trip arbitrary comma-bearing values through mpv's human-readable string serializer.
private final class MPVPlaybackProfileOption {
    private var node = mpv_node()

    init?(handle: OpaquePointer, name: String) {
        guard mpv_get_property(handle, name, MPV_FORMAT_NODE, &node) >= 0 else { return nil }
    }

    func restore(handle: OpaquePointer, name: String) -> Int32 {
        mpv_set_property(handle, name, MPV_FORMAT_NODE, &node)
    }

    deinit { mpv_free_node_contents(&node) }
}

// The player view controller is UIViewController on iOS/tvOS and NSViewController on macOS. iOS/tvOS
// resolve PlatformViewController to UIViewController, so their compiled code is unchanged.
#if canImport(UIKit)
typealias PlatformViewController = UIViewController
#elseif canImport(AppKit)
typealias PlatformViewController = NSViewController
#endif

/// Narrows mpv's floating-point duration to the integer probe format without allowing malformed,
/// non-finite, or out-of-range media metadata to trap the event queue.
enum MPVDurationProbePolicy {
    static func integerSeconds(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        return Int(exactly: value.rounded(.towardZero))
    }
}

/// Keeps the decoder REQUEST separate from mpv's negotiated decoder. `hwdec-current=no` can be a
/// silent fallback even while the user still requests VideoToolbox, so it must never be treated as
/// proof that the user selected Software.
enum MPVHardwareDecodePolicy {
    static let videoToolbox = "videotoolbox"

    static func hardwarePreference(simulator: Bool) -> String {
        // Keep zero-copy first. A real device can retain hardware decoding through copy-back
        // when the GPU surface importer rejects a format, instead of jumping straight to CPU.
        // Simulator uploads have a separate known Metal crash, so retain its direct-only lane.
        simulator ? videoToolbox : "videotoolbox,videotoolbox-copy"
    }

    static var preferredVideoToolbox: String {
        #if targetEnvironment(simulator)
        hardwarePreference(simulator: true)
        #else
        hardwarePreference(simulator: false)
        #endif
    }

    static func requestedDecoder(arguments: [String]) -> String {
        guard let index = arguments.firstIndex(of: "-stremiox-hwdec"),
              index + 1 < arguments.count else { return preferredVideoToolbox }
        return arguments[index + 1]
    }

    static func isSoftwareFallback(requested: String, active: String?) -> Bool {
        requested != "no" && active == "no"
    }
}

// warning: metal API validation has been disabled to ignore crash when playing HDR videos.
// Edit Scheme -> Run -> Diagnostics -> Metal API Validation -> Turn it off
// https://github.com/KhronosGroup/MoltenVK/issues/2226

/// The context object mpv's wakeup callback receives. mpv holds it retained (+1); the weak
/// controller reference inside means a callback racing teardown resolves to nil instead of
/// dereferencing a freed controller. Released only after `mpv_terminate_destroy` returns,
/// at which point mpv guarantees no further callbacks.
fileprivate final class WakeupRelay: Sendable {
    private struct State: Sendable {
        enum Phase: Sendable { case idle, scheduled, draining }
        var phase = Phase.idle
        var pending = false
        var retired = false
    }
    private let controller: @Sendable () -> MPVMetalViewController?
    private let contextID: ObjectIdentifier
    private let coalescesPreviewWakeups: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ controller: MPVMetalViewController, context: MPVNativeHandle,
         coalescesPreviewWakeups: Bool) {
        self.controller = { [weak controller] in controller }
        self.contextID = ObjectIdentifier(context)
        self.coalescesPreviewWakeups = coalescesPreviewWakeups
    }

    /// Notification only. Never borrow mpv or hold state across dispatch/controller work:
    /// mpv can call this reentrantly inside a load-admission transaction.
    func signal() {
        let shouldEnqueue = state.withLock { state -> Bool in
            guard !state.retired else { return false }
            guard coalescesPreviewWakeups else { return true }
            state.pending = true
            guard state.phase == .idle else { return false }
            state.phase = .scheduled
            return true
        }
        if shouldEnqueue { enqueueDrain() }
    }

    private func enqueueDrain() {
        guard let controller = controller() else { retire(); return }
        controller.enqueueEventDrain(previewRelay: self)
    }

    func owns(_ context: MPVNativeHandle) -> Bool {
        contextID == ObjectIdentifier(context)
    }

    /// The queued closure retains this exact relay, including for the non-coalesced lane.
    func beginDrain() -> Bool {
        state.withLock { state in
            guard !state.retired else { return false }
            guard coalescesPreviewWakeups else { return true }
            guard state.phase == .scheduled else { return false }
            state.phase = .draining
            state.pending = false
            return true
        }
    }

    func permitsPolling(context: MPVNativeHandle) -> Bool {
        guard owns(context) else { return false }
        return state.withLock {
            !$0.retired && (!coalescesPreviewWakeups || $0.phase == .draining)
        }
    }

    /// Atomic pending/idle handoff closes the final-wake race after MPV_EVENT_NONE.
    func finishDrain() {
        guard coalescesPreviewWakeups else { return }
        let continueDraining = state.withLock { state -> Bool in
            guard !state.retired, state.phase == .draining else { return false }
            let pending = state.pending
            state.phase = pending ? .scheduled : .idle
            return pending
        }
        if continueDraining { enqueueDrain() }
    }

    func retire() {
        state.withLock {
            $0.retired = true
            $0.pending = false
            $0.phase = .idle
        }
    }
}

/// The only new unchecked boundary is the opaque C context itself. libmpv permits concurrent
/// commands/property reads; Swift has no Sendable representation for its OpaquePointer.
/// Only the main-actor controller keeps the setup/UI alias. Worker borrows are synchronous,
/// never escape their closure, and require this exact serial queue. Retirement first closes
/// admission, disables callbacks and optionally requests quit, then enqueues destruction
/// behind every in-flight borrow. Queued work retains this owner and cannot borrow after
/// retirement. No actor/model state, callback payload, or policy is made unchecked here.
fileprivate final class MPVNativeHandle: @unchecked Sendable {
    private struct Lifecycle: Sendable {
        var retired = false
        var destroyed = false
        var relay: WakeupRelay?
        var nextOwnedReply: UInt64 = 0x5658_0000_0000_0000
        var ownedReplies: [UInt64: OwnedPrepareReply] = [:]
        var referenceReplies: [UInt64: ReferenceReply] = [:]
        var destroyObservers: [UUID: @Sendable () -> Void] = [:]
        var automaticSubtitleFileCount = 0
        var automaticSubtitleFileBytes = 0
    }
    private let handle: OpaquePointer
    private let queue: DispatchQueue
    private let cleanupQueueKey = DispatchSpecificKey<UInt8>()
    private let retirementEnqueued = DispatchGroup()
    private let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle())

    init(handle: OpaquePointer, queue: DispatchQueue) {
        self.handle = handle
        self.queue = queue
        queue.setSpecific(key: cleanupQueueKey, value: 1)
        retirementEnqueued.enter()
    }

    var isRetired: Bool { lifecycle.withLock { $0.retired } }

    /// libmpv invokes this on its own threads, including synchronously during registration.
    /// Keep the C entry point outside install's MainActor isolation; an inline closure there
    /// inherits the actor and traps before it can reach the thread-safe relay in Swift 6 Debug.
    private nonisolated static let wakeupCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
        guard let context else { return }
        Unmanaged<WakeupRelay>.fromOpaque(context).takeUnretainedValue().signal()
    }

    @MainActor
    func install(_ relay: WakeupRelay) {
        lifecycle.withLock {
            precondition(!$0.retired && $0.relay == nil)
            $0.relay = relay
        }
        let retained = Unmanaged.passRetained(relay)
        mpv_set_wakeup_callback(handle, MPVNativeHandle.wakeupCallback, retained.toOpaque())
    }

    /// Return values must be owned Swift values, never a native pointer or node view.
    @discardableResult
    func withBorrow<Result: Sendable>(_ body: (OpaquePointer) -> Result) -> Result? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isRetired else { return nil }
        return body(handle)
    }

    /// Bounded immutable normal-subtitle files are retained until this exact context is destroyed.
    /// A failed pre-mount reservation is released; successful native tracks keep their reservation.
    private nonisolated static let maximumAutomaticSubtitleFileCount = 128
    private nonisolated static let maximumAutomaticSubtitleRetainedBytes = 32 * 1024 * 1024
    func reserveAutomaticSubtitleFile(bytes: Int) -> Bool {
        lifecycle.withLock { state in
            guard !state.retired, !state.destroyed, bytes > 0, bytes <= Self.maximumAutomaticSubtitleRetainedBytes,
                  state.automaticSubtitleFileCount < Self.maximumAutomaticSubtitleFileCount,
                  state.automaticSubtitleFileBytes <= Self.maximumAutomaticSubtitleRetainedBytes - bytes else { return false }
            state.automaticSubtitleFileCount += 1
            state.automaticSubtitleFileBytes += bytes
            return true
        }
    }
    func releaseUninstalledAutomaticSubtitleFile(bytes: Int) {
        lifecycle.withLock { state in
            state.automaticSubtitleFileCount -= 1
            state.automaticSubtitleFileBytes -= bytes
        }
    }

    private struct OwnedPrepareReply: Sendable {
        let continuation: CheckedContinuation<MPVOwnedSubtitleTransport.PreparationResult, Never>
    }
    private struct ReferenceReply: Sendable {
        let identifier: UInt64
        let operation: MPVRemoteReferenceTransport.Operation
        let cancellation: MPVRemoteReferenceCancellation
        let continuation: CheckedContinuation<MPVRemoteReferenceTransport.Reply, Never>
    }

    /// The original context owns the identifier through a terminal reply or real destruction.
    /// Awaiting never occupies the playback/event queue, including owner-side commit validation.
    func referenceCommand(_ operation: MPVRemoteReferenceTransport.Operation, payload: String? = nil,
                          cancellation: MPVRemoteReferenceCancellation) async -> MPVRemoteReferenceTransport.Reply {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !isRetired, !cancellation.isCancelled else { continuation.resume(returning: .rejected); return }
                let identifier = lifecycle.withLock { state -> UInt64? in
                    guard !state.retired, state.nextOwnedReply < UInt64.max else { return nil }
                    state.nextOwnedReply += 1
                    let identifier = state.nextOwnedReply
                    state.referenceReplies[identifier] = .init(identifier: identifier, operation: operation, cancellation: cancellation,
                        continuation: continuation)
                    return identifier
                }
                guard let identifier else { continuation.resume(returning: .rejected); return }
                cancellation.install(identifier) { [self] in
                    queue.async { [self] in
                        guard !isDestroyed else { return }
                        mpv_abort_async_command(handle, identifier)
                    }
                }
                let status = MPVRemoteReferenceTransport.begin(handle, identifier: identifier,
                    operation: operation, payload: payload)
                if status < 0 {
                    let rejected = lifecycle.withLock { $0.referenceReplies.removeValue(forKey: identifier) }
                    cancellation.clear(identifier)
                    rejected?.continuation.resume(returning: .rejected)
                }
            }
        }
    }

    func revokeReferenceSynchronously(_ grant: Int64) -> Bool {
        let cleanup = { [self] in
            dispatchPrecondition(condition: .onQueue(queue))
            return isDestroyed || MPVRemoteReferenceTransport.revoke(handle, grant: grant)
        }
        if isOnNativeQueue { return cleanup() }
        return queue.sync(execute: cleanup)
    }

    var isDestroyed: Bool { lifecycle.withLock { $0.destroyed } }
    var isOnNativeQueue: Bool { DispatchQueue.getSpecific(key: cleanupQueueKey) != nil }

    func observeDestruction(id: UUID, _ callback: @escaping @Sendable () -> Void) {
        let completed = lifecycle.withLock { state -> Bool in
            guard !state.destroyed else { return true }
            state.destroyObservers[id] = callback
            return false
        }
        if completed { callback() }
    }
    func removeDestructionObserver(id: UUID) {
        _ = lifecycle.withLock { $0.destroyObservers.removeValue(forKey: id) }
    }

    /// Submission and reply decoding occur on the original MPV queue; await never occupies it.
    /// Only owned Swift result scalars cross the command-reply boundary. IDs never get reused.
    func prepareOwnedSubtitle(snapshot: MPVOwnedSubtitleTransport.Snapshot,
                              payload: String) async -> MPVOwnedSubtitleTransport.PreparationResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !isRetired else { continuation.resume(returning: .rejected); return }
                let identifier = lifecycle.withLock { state -> UInt64? in
                    guard !state.retired, state.nextOwnedReply < UInt64.max else { return nil }
                    state.nextOwnedReply += 1
                    let id = state.nextOwnedReply
                    state.ownedReplies[id] = .init(continuation: continuation)
                    return id
                }
                guard let identifier else { continuation.resume(returning: .rejected); return }
                let status = MPVOwnedSubtitleTransport.beginPrepare(handle, identifier: identifier,
                                                                   snapshot: snapshot, payload: payload)
                if status < 0 {
                    let rejected = lifecycle.withLock { $0.ownedReplies.removeValue(forKey: identifier) }
                    rejected?.continuation.resume(returning: .rejected)
                }
            }
        }
    }

    /// Called by this exact context's ordinary event drain AFTER its dequeue lock is released.
    func completeOwnedSubtitleReply(_ event: mpv_event) {
        dispatchPrecondition(condition: .onQueue(queue))
        let identifier = event.reply_userdata
        if let reference = lifecycle.withLock({ $0.referenceReplies.removeValue(forKey: identifier) }) {
            reference.cancellation.clear(identifier)
            let result: MPVRemoteReferenceTransport.Reply
            if event.error < 0 { result = .rejected }
            else if let data = event.data {
                let reply = data.assumingMemoryBound(to: mpv_event_command.self).pointee
                result = MPVRemoteReferenceTransport.decode(reply.result, operation: reference.operation)
            } else { result = .unconfirmed }
            reference.continuation.resume(returning: result)
            return
        }
        let pending = lifecycle.withLock { $0.ownedReplies.removeValue(forKey: identifier) }
        guard let pending else { return } // another command's reply cannot acquire this request
        let result: MPVOwnedSubtitleTransport.PreparationResult
        if event.error < 0 { result = .rejected }
        else if let data = event.data {
            let reply = data.assumingMemoryBound(to: mpv_event_command.self).pointee
            result = MPVOwnedSubtitleTransport.decodePreparationReply(reply.result)
        } else { result = .unconfirmed }
        pending.continuation.resume(returning: result)
    }

    /// No emergency destruction: only existing MainActor stop/deinit may retire this context.
    /// A strict true/false native receipt confirms exact-ticket absence; otherwise retain the drain.
    func revokeOwnedSubtitleSynchronously(_ ticket: Int64) -> Bool {
        let cleanup = { [self] in
            dispatchPrecondition(condition: .onQueue(queue))
            guard !isDestroyed else { return true }
            return MPVOwnedSubtitleTransport.revoke(handle, ticket: ticket)
        }
        if DispatchQueue.getSpecific(key: cleanupQueueKey) != nil { return cleanup() }
        return queue.sync(execute: cleanup)
    }

    /// Join only an already-requested PROPER retirement. The setup group closes the window
    /// between retired=true and callback-detach/quit/destruction-enqueue finishing on its owner.
    /// No future wait is permitted from the original event queue itself.
    func joinProperRetirement() -> Bool {
        guard isRetired else { return false }
        if DispatchQueue.getSpecific(key: cleanupQueueKey) != nil { return isDestroyed }
        retirementEnqueued.wait()
        queue.sync {} // proper stop enqueued actual termination before releasing the setup group
        return isDestroyed
    }

    func retire(sendQuit: Bool, surface: String? = nil) {
        let admission = lifecycle.withLock { state -> (Bool, WakeupRelay?) in
            guard !state.retired else { return (false, nil) }
            state.retired = true
            return (true, state.relay)
        }
        guard admission.0 else { return }
        admission.1?.retire()
        mpv_set_wakeup_callback(handle, nil, nil)
        if sendQuit { mpv_command_string(handle, "quit") }
        queue.async { [self] in
            dispatchPrecondition(condition: .onQueue(queue))
            mpv_terminate_destroy(handle)
            let finished = lifecycle.withLock { state -> (
                WakeupRelay?, [OwnedPrepareReply], [ReferenceReply], [@Sendable () -> Void]
            ) in
                precondition(state.retired && !state.destroyed)
                state.destroyed = true
                let result = (state.relay, Array(state.ownedReplies.values), Array(state.referenceReplies.values),
                    Array(state.destroyObservers.values))
                state.relay = nil; state.ownedReplies.removeAll(); state.referenceReplies.removeAll()
                state.destroyObservers.removeAll()
                return result
            }
            // Existing proper stop cleared the MainActor alias/context before this queued destroy.
            // Native termination is complete before unknown/pending ownership is called absent.
            if let relay = finished.0 { Unmanaged.passUnretained(relay).release() }
            for pending in finished.1 { pending.continuation.resume(returning: .terminated) }
            for pending in finished.2 {
                pending.cancellation.clear(pending.identifier)
                pending.continuation.resume(returning: .terminated)
            }
            for observer in finished.3 { observer() } // no lifecycle/coordinator mutex is held
            if let surface { DiagnosticsLog.log("mpv", "destroy-finished surface=\(surface)") }
        }
        retirementEnqueued.leave()
    }
}
/// One immutable request's cleanup witness. A pending/uncertain prepare is never renamed absence.
/// Native tickets are assigned once; retirement intent cannot be undone by a late successful reply.
private protocol MPVSubtitleCleanupChecking: Sendable { var retirementRequested: Bool { get } }
private final class MPVSubtitleRendererCleanup: MPVSubtitleCleanupChecking {
    private enum Resource: Sendable { case pending, ready(Int64), uncertain, absent }
    private struct State: Sendable { var resource: Resource = .pending; var retirementRequested = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let destructionObserverID = UUID()
    private let stopOnUnconfirmed: @Sendable () -> Bool

    init(stopOnUnconfirmed: @escaping @Sendable () -> Bool = { false }) {
        self.stopOnUnconfirmed = stopOnUnconfirmed
    }

    var retirementRequested: Bool { state.withLock { $0.retirementRequested } }

    func received(_ result: MPVOwnedSubtitleTransport.PreparationResult) {
        state.withLock { state in
            guard case .pending = state.resource else { return }
            switch result {
            case .ready(let ticket): state.resource = .ready(ticket)
            case .rejected, .terminated: state.resource = .absent
            case .unconfirmed: state.resource = .uncertain
            }
        }
    }

    func requestRevoke(context: MPVNativeHandle) -> Bool {
        let resource = state.withLock { state -> Resource in
            state.retirementRequested = true
            return state.resource
        }
        let confirmed: Bool
        if context.isDestroyed { confirmed = true }
        else {
            switch resource {
            case .pending: confirmed = false // worker/reply not terminal; never block its queue
            case .uncertain:
                confirmed = stopOnUnconfirmed() && context.isDestroyed
            case .absent: confirmed = true
            case .ready(let ticket):
                confirmed = context.revokeOwnedSubtitleSynchronously(ticket)
                    || (stopOnUnconfirmed() && context.isDestroyed)
            }
        }
        if confirmed { context.removeDestructionObserver(id: destructionObserverID) }
        return confirmed
    }
}

/// The grant owns remote request authority and its eventual real renderer. Unknown read replies
/// stay pending until original-context destruction; a known grant is always revoked by exact ID.
private final class MPVRemoteSubtitleCleanup: MPVSubtitleCleanupChecking {
    private struct State: Sendable {
        var grant: Int64?
        var finished = false
        var uncertain = false
        var retirementRequested = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let cancellation: MPVRemoteReferenceCancellation
    private let stopOnUnconfirmed: @Sendable () -> Bool
    let destructionObserverID = UUID()
    init(cancellation: MPVRemoteReferenceCancellation, stopOnUnconfirmed: @escaping @Sendable () -> Bool) {
        self.cancellation = cancellation; self.stopOnUnconfirmed = stopOnUnconfirmed
    }
    var retirementRequested: Bool { state.withLock { $0.retirementRequested } }
    func receivedRead(_ reply: MPVRemoteReferenceTransport.Reply) {
        state.withLock { state in
            guard !state.finished else { return }
            state.finished = true
            switch reply {
            case .read(let receipt): state.grant = receipt.grant
            case .rejected, .terminated: break
            default: state.uncertain = true
            }
        }
    }
    func requestRevoke(context: MPVNativeHandle) -> Bool {
        let original = state.withLock { state -> State in
            state.retirementRequested = true
            return state
        }
        cancellation.cancel() // abort is only enqueued, never waited for on the original event queue
        let confirmed: Bool
        if context.isDestroyed { confirmed = true }
        else if let grant = original.grant {
            confirmed = context.revokeReferenceSynchronously(grant)
                || (stopOnUnconfirmed() && context.isDestroyed)
        } else if original.uncertain {
            confirmed = stopOnUnconfirmed() && context.isDestroyed
        } else { confirmed = original.finished }
        if confirmed { context.removeDestructionObserver(id: destructionObserverID) }
        return confirmed
    }
}


/// Exceptional active-ticket cleanup failure only. MainActor profile publication can retire this
/// ORIGINAL controller inline; workers merely request one MainActor stop and retain their drain.
@MainActor
private final class MPVSubtitleRetirementStopper {
    private weak var controller: MPVMetalViewController?
    private nonisolated let originalContext: MPVNativeHandle
    private struct State: Sendable { var enqueued = false; var stopping = false }
    private nonisolated let state = OSAllocatedUnfairLock(initialState: State())

    init(controller: MPVMetalViewController, context: MPVNativeHandle) {
        self.controller = controller; originalContext = context
    }

    nonisolated func requestStop() -> Bool {
        if originalContext.isDestroyed { return true }
        if Thread.isMainThread && !originalContext.isOnNativeQueue {
            return MainActor.assumeIsolated { stopOriginalAndJoin() }
        }
        let enqueue = state.withLock { state -> Bool in
            guard !state.enqueued else { return false }
            state.enqueued = true
            return true
        }
        if enqueue {
            DispatchQueue.main.async { [self] in _ = stopOriginalAndJoin() }
        }
        return originalContext.isDestroyed
    }

    private func stopOriginalAndJoin() -> Bool {
        if originalContext.isDestroyed { return true }
        let entered = state.withLock { state -> Bool in
            guard !state.stopping else { return false }
            state.stopping = true
            return true
        }
        guard entered else { return false } // stop() can re-enter this exact registration's cleanup
        defer { state.withLock { $0.stopping = false } }
        if let controller { return controller.stopOriginalSubtitleContext(originalContext) }
        // A deinitializing controller has no live UI alias. Its proper existing retirement owns
        // physical destruction; never issue quit/destroy here or stop a successor controller.
        return originalContext.joinProperRetirement()
    }
}

private struct MPVAlignedSubtitleRecord: Sendable {
    let selection: PlayerAlignedSubtitleSelection
    let ticket: Int64
    let remoteGrant: Int64?
    let originalOwner: PlayerSubtitleAlignmentOwner
    let generation: UInt64
}

private struct MPVCacheReanchorEventWitness: Equatable, Sendable {
    let id: UInt64
    let owner: PlayerLoadToken
    let attempt: Int
    let commandGeneration: UInt64
}

/// Policies have checked value conformances in their defining files. The recursive
/// transaction retains the existing command/dequeue admission boundary while individual
/// accesses use a checked lock. Recursion is solely for accessors inside that transaction;
/// the unfair storage lock is never held across native calls or arbitrary callbacks.
/// When one accepted `loadfile` was issued, so START_FILE and FILE_LOADED can say how long the open took.
private struct MPVLoadfileIssue: Sendable {
    let token: PlayerLoadToken
    let entryID: Int64
    let uptimeNs: UInt64
}

/// What the latest accepted replace did to an armed or started prefetch, for the handoff line.
private struct MPVPrefetchVerdict: Sendable {
    let token: PlayerLoadToken
    let outcome: MPVPrefetchReplaceOutcome
}

private struct MPVDownloadSubtitle: Sendable {
    let load: PlayerLoadToken
    let file: URL
    let track: Int
    let permits: @Sendable () -> Bool
}

private final class MPVNativeState: Sendable {
    struct State: Sendable {
        var context: MPVNativeHandle?
        var loadProvenance = PlayerLoadProvenanceState()
        var loadfileIssue: MPVLoadfileIssue?
        /// The prefetch outcome of the latest replace, labelled once its open completes.
        var prefetchVerdict: MPVPrefetchVerdict?
        var contributionLoad: SubtitlePoolClient.ContributionLoad?
        var initializationFailure = MPVInitializationFailureState<PlayerLoadToken>()
        var requestedFreshOrigin: Double?
        var requestedFreshOriginGeneration: UInt64 = 0
        var freshOrigin = FreshPlaybackOriginPolicy<PlayerLoadToken>()
        var initialPosition = MPVInitialPositionGate<PlayerLoadToken>()
        var cacheReanchorEventWitness: MPVCacheReanchorEventWitness?
        var seekSettlement = MPVSeekSettlementPolicy<PlayerLoadToken>()
        var nativeSeekDiagnostics = MPVNativeSeekDiagnosticPolicy<PlayerLoadToken>()
        var previewSeekStorm = MPVPreviewSeekStormPolicy<PlayerLoadToken>()
        var latestAcceptedAbsoluteSeek: MPVResumeSeekTicket<PlayerLoadToken>?
        var startMuted = false
        var loopPlayback = false
        var probeChannel: StaticString = "player"
        var playURLHost: String?
        var decoderFailureReceipts = Set<String>()
        var audioOutputReceipts = Set<String>()
        var lastTimePosEmit: TimeInterval = 0
        var episodeFileTail = EpisodeFileTail<PlayerLoadToken>()
        var lastCacheTimeEmit: TimeInterval = 0
        var userSeekedSinceRampSample = false
        var cacheReadaheadRampGeneration: UInt64 = 0
        var cacheReadaheadRampAppliedSecs = 0
        var cacheReadaheadRampLastFrameDrop = 0
        var cacheReadaheadRampStartSecs = 0
        var externalSubtitleRequestGeneration: UInt64 = 0
        var downloadSubtitle: MPVDownloadSubtitle?
        var subtitleAlignmentGeneration: UInt64 = 0
        var subtitleAlignmentCancellation: SubtitleEmbeddedExtractor.TimingWindowCancellation?
        var subtitleRemoteCancellation: MPVRemoteReferenceCancellation?
        var subtitleRendererRegistration: CredentialPublicationOutbox.SubtitleRendererRegistration?
        var alignedSubtitle: MPVAlignedSubtitleRecord?
        #if os(tvOS)
        var seekCacheHoldArmed = false
        #endif
    }
    let transaction = NSRecursiveLock()
    private let storage = OSAllocatedUnfairLock(initialState: State())

    /// Wakeup notification must not acquire the command/dequeue transaction: libmpv
    /// can notify reentrantly while that transaction is held across a native command.
    /// No native call runs under this short storage lock.
    var currentContext: MPVNativeHandle? { storage.withLock { $0.context } }

    func read<Value: Sendable>(_ body: @Sendable (State) -> Value) -> Value {
        transaction.lock(); defer { transaction.unlock() }
        return storage.withLock { body($0) }
    }

    @discardableResult
    func update<Value: Sendable>(_ body: @Sendable (inout State) -> Value) -> Value {
        transaction.lock(); defer { transaction.unlock() }
        return storage.withLock(body)
    }

    func takeContext() -> MPVNativeHandle? {
        transaction.lock(); defer { transaction.unlock() }
        retireContributionLoad()
        return storage.withLock { state in
            defer { state.context = nil }
            return state.context
        }
    }

    /// Engine transaction -> contribution scope; no native operation or cancellation under the scope lock.
    func retireContributionLoad(ifToken token: PlayerLoadToken? = nil,
                                ifContext expectedContext: MPVNativeHandle? = nil) {
        transaction.lock(); defer { transaction.unlock() }
        // Context publication uses this same transaction. A stale borrowed handle must never
        // retire a successor scope, even if native playlist-entry IDs are reused by a new context.
        if let expectedContext, !storage.withLock({ $0.context === expectedContext }) { return }
        let original = storage.withLock { $0.contributionLoad }
        if let token, original?.token != token { return }
        original?.retire()
        storage.withLock { $0.contributionLoad = nil }
    }

    func publishContributionLoad(for token: PlayerLoadToken) {
        transaction.lock(); defer { transaction.unlock() }
        retireContributionLoad()
        let fresh = SubtitlePoolClient.ContributionLoad(token: token)
        storage.withLock { $0.contributionLoad = fresh }
    }
}

/// The protocol's legacy completion type is not Sendable. Keep it on its calling
/// actor and carry only an immutable result across the native/capture/I/O boundary.
@MainActor
private final class MPVMainCompletion<Value: Sendable> {
    private var completion: ((Value) -> Void)?
    private nonisolated let subtitleLifetime: MPVRemoteReferenceCancellation?
    init(_ completion: @escaping (Value) -> Void, subtitleLifetime: MPVRemoteReferenceCancellation? = nil) {
        self.completion = completion; self.subtitleLifetime = subtitleLifetime
    }

    nonisolated func finish(_ value: Value) {
        subtitleLifetime?.complete()
        DispatchQueue.main.async { [self] in
            let callback = completion
            completion = nil
            callback?(value)
        }
    }
}

/// One automatic request's typed verdict and the reference it read, recorded by its worker and taken once on
/// the main actor when the request finishes (subtitle timing seam, task A4). The first record wins.
private final class MPVSubtitleTimingVerdictSlot: Sendable {
    struct Record: Sendable {
        var verdict: SubtitleTimingVerdict?
        var reference: PlayerSubtitleReferenceSnapshot?
    }

    private let state = OSAllocatedUnfairLock(initialState: Record())

    func record(_ verdict: SubtitleTimingVerdict, reference: PlayerSubtitleReferenceSnapshot? = nil) {
        state.withLock { current in
            guard current.verdict == nil else { return }
            current = Record(verdict: verdict, reference: reference)
        }
    }

    func take() -> Record {
        state.withLock { current in
            let taken = current
            current = Record()
            return taken
        }
    }
}

/// Mutable Core Image and receipt state confined to one explicit serial capture queue.
/// The precondition turns an accidental future cross-queue access into a development failure.
private final class CaptureQueueState: @unchecked Sendable {
    private let queue: DispatchQueue
    private var ciContext: CIContext?
    private var ciContextDevice: ObjectIdentifier?
    private var receiptKey: String?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func prepare(for texture: MTLTexture) -> (context: CIContext, shouldEmitReceipt: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        let deviceID = ObjectIdentifier(texture.device)
        let context: CIContext
        if let existing = ciContext, ciContextDevice == deviceID {
            context = existing
        } else {
            let replacement = CIContext(mtlDevice: texture.device)
            ciContext = replacement
            ciContextDevice = deviceID
            receiptKey = nil
            context = replacement
        }

        let nextReceiptKey = "\(texture.width)x\(texture.height)-\(texture.pixelFormat.rawValue)"
        let shouldEmitReceipt = receiptKey != nextReceiptKey
        receiptKey = nextReceiptKey
        return (context, shouldEmitReceipt)
    }
}

#if os(tvOS)
/// Thread-safe admission gate between mpv's serial event queue and the main-actor memory policy.
private final class TVOSMemorySampleThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSample: TimeInterval = 0

    func shouldSchedule(now: TimeInterval, interval: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard now - lastSample >= interval else { return false }
        lastSample = now
        return true
    }
}
#endif

#if os(macOS)
private enum MacVolumeHeadroom {
    static func levels(maximum: Double, format: String?, spdif: String?, volume: Double, audible: Bool) -> [Int] {
        guard audible, maximum.isFinite, spdif == "", let format,
              ["s16", "s16p", "s32", "s32p", "float", "floatp", "double", "doublep"].contains(format),
              [100.0, 110, 120].contains(volume) else { return [] }
        return [110, 120].filter { Double($0) <= maximum }
    }
}
#endif

final class MPVMetalViewController: PlatformViewController {
    private nonisolated let native = MPVNativeState()
    private nonisolated var nativeContext: MPVNativeHandle? { native.currentContext }
    var metalLayer = MetalLayer()
    /// Main-actor setup/UI alias; worker code borrows only through nativeContext.
    private var mpv: OpaquePointer!
    var playDelegate: MPVPlayerDelegate?
    var multipartPlayback: PlexMultipartPlayback?
    private var nextEditionOrigin = 0.0
    nonisolated let queue = DispatchQueue(label: "mpv", qos: .userInitiated)
    /// mpv loads asynchronously after `loadfile` returns. Bind logical request tokens through mpv's unique
    /// playlist-entry IDs instead of assuming START_FILE order. The same lock covers command registration
    /// and event binding, so a wakeup cannot observe START_FILE before its exact entry ID is registered.
    private nonisolated var loadTokenLock: NSRecursiveLock { native.transaction }
    private nonisolated var loadProvenance: PlayerLoadProvenanceState {
        get { native.read { $0.loadProvenance } }
        set { native.update { $0.loadProvenance = newValue } }
    }
    private nonisolated var initializationFailure: MPVInitializationFailureState<PlayerLoadToken> {
        get { native.read { $0.initializationFailure } }
        set { native.update { $0.initializationFailure = newValue } }
    }
    /// UI/main-actor-owned and intentionally not persisted; ordinary loadfile/source changes retain it.
    private(set) var sessionAudioPreset = PlayerSessionAudioPresetState()
    var openingSound = PlayerSoundOpening()
    var audioDelayAtOpen: (() -> Double?)?
    var previewSoundProfile: PlayerSoundProfile?
    var soundCeiling: Int { openingSound.preferences.ceiling }
    private(set) var volumeWriteFailed = false
    private(set) var soundMode = AudioOutputMode.auto
    private(set) var soundRequestFailed = false
    #if os(tvOS)
    private var pinnedBitstreamOutput = false
    #endif
    // Protected by loadTokenLock: load admission, raw event reads, and explicit UI seeks all
    // participate. An origin is one-shot configuration for the next load, never inherited.
    private nonisolated var requestedFreshOrigin: Double? {
        get { native.read { $0.requestedFreshOrigin } }
        set { native.update { $0.requestedFreshOrigin = newValue } }
    }
    private nonisolated var requestedFreshOriginGeneration: UInt64 {
        get { native.read { $0.requestedFreshOriginGeneration } }
        set { native.update { $0.requestedFreshOriginGeneration = newValue } }
    }
    private nonisolated var freshOrigin: FreshPlaybackOriginPolicy<PlayerLoadToken> {
        get { native.read { $0.freshOrigin } }
        set { native.update { $0.freshOrigin = newValue } }
    }
    /// One destructive cache flight per controller; all mutations occur on the main queue.
    private var cacheFlushFlight = CacheFlushSingleFlight<PlayerLoadToken>()
    /// Mirrored under loadTokenLock so queued main-queue callbacks retain the command attempt
    /// they actually observed, rather than adopting whichever flight exists when they execute.
    private typealias CacheReanchorEventWitness = MPVCacheReanchorEventWitness
    private nonisolated var cacheReanchorEventWitness: CacheReanchorEventWitness? {
        get { native.read { $0.cacheReanchorEventWitness } }
        set { native.update { $0.cacheReanchorEventWitness = newValue } }
    }
    private func acceptsCacheReanchorEventWitness(_ witness: CacheReanchorEventWitness?) -> Bool {
        guard let witness else { return false }
        loadTokenLock.lock()
        let ownsCommand = loadProvenance.callbackToken(requiresLoadedFile: true) == witness.owner
            && seekSettlement.accepts(.init(generation: witness.commandGeneration, settled: false), owner: witness.owner)
        loadTokenLock.unlock()
        guard ownsCommand else { return false }
        return cacheFlushFlight.acceptsEvent(id: witness.id, owner: witness.owner, attempt: witness.attempt)
    }
    /// The source inputs needed for the one bounded same-source retry after a proven false EOF. Kept per
    /// accepted load (rather than reading mpv's redirected path) so signed URLs, headers, and sidecars keep
    /// the exact normal `loadFile` ownership and sanitisation path on reopen.
    private struct SeekEOFReloadSource {
        let url: URL
        let headers: [String: String]?
        let live: Bool
        let audioSidecar: URL?
    }
    private var seekEOFRecovery = SeekEOFRecoveryPolicy<PlayerLoadToken>()
    private var seekEOFTerminalPark = SeekEOFTerminalParkPolicy<PlayerLoadToken>()
    private var lateOpenGrace = PlayerLateOpenGrace<PlayerLoadToken>()
    /// Protected by loadTokenLock, including command admission and raw event dequeue.
    private nonisolated var seekSettlement: MPVSeekSettlementPolicy<PlayerLoadToken> {
        get { native.read { $0.seekSettlement } }
        set { native.update { $0.seekSettlement = newValue } }
    }
    // All three policies share loadTokenLock and reset only on accepted replacement/invalidation.
    private nonisolated var nativeSeekDiagnostics: MPVNativeSeekDiagnosticPolicy<PlayerLoadToken> {
        get { native.read { $0.nativeSeekDiagnostics } }
        set { native.update { $0.nativeSeekDiagnostics = newValue } }
    }
    private nonisolated var previewSeekStorm: MPVPreviewSeekStormPolicy<PlayerLoadToken> {
        get { native.read { $0.previewSeekStorm } }
        set { native.update { $0.previewSeekStorm = newValue } }
    }
    private nonisolated var latestAcceptedAbsoluteSeek: MPVResumeSeekTicket<PlayerLoadToken>? {
        get { native.read { $0.latestAcceptedAbsoluteSeek } }
        set { native.update { $0.latestAcceptedAbsoluteSeek = newValue } }
    }
    /// A callback can cross the main queue after a newer seek on the SAME file was issued.
    /// Source ownership alone is insufficient; retain the generation captured at raw dequeue.
    private nonisolated func acceptsCurrentSeekEvent(_ evidence: MPVSeekSettlementEvidence?,
                                         owner: PlayerLoadToken) -> Bool {
        guard let evidence else { return false }
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return seekSettlement.acceptsAttributedEvent(evidence, owner: owner)
    }
    /// Terminal callbacks need generation ownership, not settled/non-EOF proof: EOF itself cannot
    /// be a settled playback sample. Capture this evidence beside raw dequeue under loadTokenLock.
    private nonisolated func acceptsCurrentTerminalSeekEvent(_ evidence: MPVSeekSettlementEvidence?,
                                                  owner: PlayerLoadToken) -> Bool {
        guard let evidence else { return false }
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return seekSettlement.accepts(evidence, owner: owner)
    }

    private nonisolated func acceptsSettledPosition(_ evidence: MPVSeekSettlementEvidence?,
                                        owner: PlayerLoadToken) -> Bool {
        guard let evidence, evidence.settled else { return false }
        return acceptsCurrentSeekEvent(evidence, owner: owner)
    }

    /// Native SEEK + non-EOF RESTART can prove a physical position even when overlapping
    /// commands cannot be individually attributed. Preserve that distinction at UI delivery;
    /// command-driven resume/EOF/recovery decisions retain acceptsSettledPosition's stricter gate.
    /// The opening position callback can itself dispatch a deferred user seek.
    /// Recheck its generation after startup work and before consuming it as a landing.
    func stillOwnsSeekPosition(_ event: PlayerTimePositionEvent) -> Bool {
        guard let evidence = event.mpvSeekSettlement else { return false }
        return acceptsCurrentPosition(evidence, owner: event.loadToken)
    }

    private nonisolated func acceptsCurrentPosition(_ evidence: MPVSeekSettlementEvidence,
                                        owner: PlayerLoadToken) -> Bool {
        guard evidence.settled else { return false }
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return seekSettlement.accepts(evidence, owner: owner)
    }

    /// Called on the controller or event queue while loadTokenLock fences the exact accepted
    /// source and seek generation. Values are observational, never a replacement for settlement.
    private nonisolated func nativeSeekSnapshot(handle: OpaquePointer) -> MPVSeekNativeSnapshot {
        let cache = MPVDemuxerCacheSnapshot.read(from: handle)
        return MPVSeekNativeSnapshot(
            position: diagnosticDouble(MPVProperty.timePos, handle: handle),
            seeking: diagnosticFlag("seeking", handle: handle),
            eof: diagnosticFlag("eof-reached", handle: handle),
            paused: diagnosticFlag(MPVProperty.pause, handle: handle),
            pausedForCache: diagnosticFlag(MPVProperty.pausedForCache, handle: handle),
            cacheDuration: diagnosticDouble("demuxer-cache-duration", handle: handle),
            cacheEnd: diagnosticDouble("demuxer-cache-time", handle: handle),
            demuxSeeking: cache.double("debug-seeking"),
            lowLevelSeeks: cache.integer("debug-low-level-seeks"),
            forwardBytes: cache.integer("fw-bytes"),
            softwareDecoder: diagnosticString("hwdec-current", handle: handle).map { $0 == "no" })
    }

    private nonisolated func cacheReanchorNativeSample(handle: OpaquePointer) -> MPVCacheReanchorPolicy.Sample {
        let cache = MPVDemuxerCacheSnapshot.read(from: handle)
        return .init(position: diagnosticDouble(MPVProperty.timePos, handle: handle),
                     seeking: diagnosticFlag("seeking", handle: handle),
                     eof: diagnosticFlag("eof-reached", handle: handle),
                     paused: diagnosticFlag(MPVProperty.pause, handle: handle),
                     lowLevelSeeks: cache.integer("debug-low-level-seeks"))
    }

    /// Three bounded observations of an accepted seek that has not restarted. Supersession,
    /// settlement, source replacement, or stop makes each pending observation inert. These do
    /// not seek, change pause/decoder options, or extend the surface's recovery deadline.
    private func scheduleNativeSeekWitness(owner: PlayerLoadToken, evidence: MPVSeekSettlementEvidence) {
        guard let context = nativeContext else { return }
        for delay in [2.0, 6.0, 11.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self, context] in
                guard let self, self.nativeContext === context else { return }
                context.withBorrow { handle in
                    self.loadTokenLock.lock()
                    guard self.loadProvenance.callbackToken(requiresLoadedFile: true) == owner,
                          self.seekSettlement.accepts(evidence, owner: owner),
                          self.seekSettlement.needsNativeWitness else {
                        self.loadTokenLock.unlock()
                        return
                    }
                    let snapshot = self.nativeSeekSnapshot(handle: handle)
                    let transport = MPVSeekTransportDiagnostic.read(from: handle)
                    self.loadTokenLock.unlock()
                    DiagnosticsLog.log("playback", "seek-native pending=\(Int(delay))s load=\(owner.hashValue) seek=\(evidence.generation) \(snapshot.receipt) \(transport.receipt)")
                }
            }
        }
    }
    private var seekEOFReloadSource: SeekEOFReloadSource?
    private var seekEOFRecoveryTimeout: DispatchWorkItem?
    private var trailerProxyOwnerID: UInt64?
    /// A trailer listener may be preparing asynchronously. The generation is
    /// invalidated by stop, seek, or a newer source before any prepared URL is
    /// admitted into mpv.
    private var trailerPreparationGeneration: UInt64 = 0
    private var trailerPreparationTask: Task<Void, Never>?
    private var trailerOutputOwner: PlayerLoadToken?

    /// A time-pos sample alone can belong to the audio sidecar. Require a live
    /// video track and a mounted layer before attributing drawables to this file.
    func trailerDrawableCount(for owner: PlayerLoadToken) -> UInt64? {
        guard mpv != nil, isViewLoaded, view.window != nil, activeLoadToken == owner,
              callbackLoadToken(requiresLoadedFile: true) == owner else { return nil }
        #if os(macOS)
        guard view.window?.occlusionState.contains(.visible) == true else { return nil }
        #endif
        if trailerOutputOwner != owner {
            guard getInt("video-params/w") > 0 else { return 0 }
            trailerOutputOwner = owner
        }
        return metalLayer.drawableGeneration
    }

    private static let seekEOFRecoveryTimeoutSeconds: TimeInterval = 12
    nonisolated var activeLoadToken: PlayerLoadToken? {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return loadProvenance.activeToken ?? initializationFailure.activeToken
    }

    nonisolated func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        guard nativeContext?.isRetired == false,
              loadProvenance.callbackToken(requiresLoadedFile: true) == token,
              let original = native.read({ $0.contributionLoad }),
              original.token == token, original.isCurrent else { return nil }
        return original
    }
    private lazy var captureQueue = DispatchQueue(label: "com.stremiox.trickplay.capture", qos: .utility)
    private lazy var captureQueueState = CaptureQueueState(queue: captureQueue)
    /// One-time breadcrumb for the Apple TV HD capture gate (#188). Main-thread confined:
    /// captureFrameJPEGData is only invoked from the main-actor player views.
    private var loggedUnsupportedGPUCaptureGate = false
    // Tracks the Metal device for which the capture queue/scaler were built. Drawable size and format
    // are handled lazily inside MetalLayer because the bounded target follows each capture request.
    private var capturePipelineDevice: ObjectIdentifier?
    weak var nativePlaybackLease: UsenetNodeClient.OperationLease?
    private weak var acceptedPlaybackLease: UsenetNodeClient.OperationLease?
    private(set) var nativeMediaAdmission: (@Sendable () -> Bool)?

    private func admitsNativeLoad(_ url: URL, preserving: Bool) -> Bool {
        UsenetNodeClient.OperationLease.admitsMedia(url, lease: preserving ? acceptedPlaybackLease : nativePlaybackLease)
    }

    var playUrl: URL? {
        didSet {
            let host = playUrl?.host
            native.update { $0.playURLHost = host }
        }
    }
    var playHeaders: [String: String]?
    var playUrlLive = false
    /// Opt-in launch origin for `playUrl` (see `configureLoadStartOrigin`). Nil opens at zero as before.
    var playStartOrigin: Double?
    var startPaused = false
    /// yt-direct adaptive pair: an EXTERNAL AUDIO stream mounted alongside `playUrl` at load (mpv
    /// `--audio-files`). Set BEFORE viewDidLoad by MPVMetalPlayerView when a trailer resolved to a
    /// video-only adaptive stream + separate audio; nil (the normal case) changes nothing.
    var playAudioSidecarURL: URL?
    var onSingleTap: (() -> Void)?
    var hdrAvailable : Bool = false
    /// All previews start muted and remain isolated from the full player's display,
    /// route and transport policy. Audio is enabled separately for opted-in previews.
    var previewAudio = false
    private var previewSound = TrailerPreviewAudio()
    private var previewOutput: TrailerPreviewAudio.Output?
    private var previewVolumeReady = false
    private var previewSampleRate: Int?
    private var previewSidecar: URL?
    nonisolated var startMuted: Bool {
        get { native.read { $0.startMuted } }
        set { native.update { $0.startMuted = newValue } }
    }
    /// A trailer in the full player. It has sound, unlike a preview, but it also leaves the TV's mode alone.
    var keepsDisplayMode = false
    nonisolated var loopPlayback: Bool {
        get { native.read { $0.loopPlayback } }
        set { native.update { $0.loopPlayback = newValue } }
    }
    /// The VXProbe channel this instance narrates under. The real playback surface keeps `"player"`, which
    /// every existing diagnostic and export tool greps for; the ambient hero trailer sets `"trailer"` so its
    /// buffering / playing / endfile lines cannot be misread as the main player's. A muted decorative clip
    /// impersonating `[player]` produced phantom overlapping playbacks in an exported device log and cost a
    /// diagnosis. `StaticString` because a VXProbe category is a compile-time literal, never runtime text.
    nonisolated var probeChannel: StaticString {
        get { native.read { $0.probeChannel } }
        set { native.update { $0.probeChannel = newValue } }
    }
    /// True only for the real playback surface. `VXProbeState.shared` holds ONE player line that the heartbeat
    /// prints, so an ambient trailer writing into it overwrites the real player's position, duration, buffering
    /// and state with a muted decorative clip's - which is exactly the phantom-playback confusion `probeChannel`
    /// was added to end, left half-fixed because the narration moved channel but the shared STATE writes did
    /// not. Compared through `description` because `StaticString` is not `Equatable`; every call site below is
    /// an event (load, pause, buffering, duration) or already coalesced to a few Hz, so the cost is noise.
    private nonisolated var ownsSharedProbeState: Bool { probeChannel.description == "player" }
    /// Load timing goes to the always-on log for the real playback surface only. A trailer or a muted hero
    /// preview reloads often and would crowd out the lines that explain a slow episode open.
    private nonisolated var narratesLoadDiagnostics: Bool { ownsSharedProbeState && !startMuted }
    private nonisolated let mpvLog = Logger(subsystem: "com.stremiox.app", category: "mpv")
    /// What the app/user asked mpv to use. This intentionally differs from `hwdec-current`, which is the
    /// negotiated truth and can silently become `no` when VideoToolbox cannot decode the stream.
    private var requestedHardwareDecoder = MPVHardwareDecodePolicy.videoToolbox
    /// One negotiation receipt per file or explicit decoder change. Reset before either operation so a
    /// later fallback is visible without repeating the same line in every 30-second performance receipt.
    private var loggedHardwareDecoderNegotiation = false
    /// Event-queue owned, bounded for the controller lifetime. Only allowlisted decoder receipts escape.
    private nonisolated var decoderFailureReceipts: Set<String> {
        get { native.read { $0.decoderFailureReceipts } }
        set { native.update { $0.decoderFailureReceipts = newValue } }
    }
    /// Event-queue owned: distinct audio-output error receipts, bounded per load. Every accepted load clears
    /// it, because a binge reopens the audio output per episode and a repeated CoreAudio failure must show again.
    private nonisolated var audioOutputReceipts: Set<String> {
        get { native.read { $0.audioOutputReceipts } }
        set { native.update { $0.audioOutputReceipts = newValue } }
    }
    /// The upscaling preset, scaler options and custom option keys setupMpv installed. macOS diffs
    /// against these when a new source size arrives, so only a real change becomes a property write.
    private var appliedVideoUpscaling = VideoUpscaling.standard
    private var appliedVideoScalingOptions: [(key: String, value: String)] = []
    private var appliedCustomOptionKeys: [String] = []
    /// The value of a power-user `ao` option mpv accepted at setup, which replaces the app's audio
    /// output list. The fallback receipt needs it to tell a deliberate choice from a CoreAudio failure.
    private var appliedCustomAudioOutput: String?
    private var configuredLiveMode = false
    /// The libmpv prefetch handoff of the next episode (BingePrefetchHandoff.swift). Main actor only.
    private var bingePrefetch = MPVPrefetchHandoff<PlayerLoadToken>(capBytes: BingePrefetchConfig.capBytes(for: .current))
    /// One end of file per load: the kept-open end synthesized from eof-reached and mpv's own END_FILE eof.
    private var bingeEOFDedupe = MPVEOFDedupe<PlayerLoadToken>()
    /// The request identity the last load wrote into mpv's options; a prefetch opens with it.
    private var appliedRequestIdentity: PlayerMediaRequestIdentity.Identity?
    /// The last `demuxer-max-bytes` any path asked for, before the prefetch clamp.
    private var requestedDemuxerMaxBytes: String?
    private var bingePrefetchCacheSampledAt: TimeInterval = 0
    /// The load whose refused arm was already logged: a header refusal does not spend the arm, so the tick asks
    /// again, and one line per load is enough.
    private var bingePrefetchRefusalLogged: PlayerLoadToken?
    private static let demuxerMaxBytesOption = "demuxer-max-bytes"
    /// The forward-cache cap (`demuxer-max-bytes`, option-string form) loadFile applied for the CURRENT
    /// file, so the paused-cache clamp can restore it on resume. nil until the first load.
    private var activeReadAheadCap: String?
    /// The SAME cap as loadFile applied it, kept untouched by every clamp so a recovery has a ceiling to
    /// walk back toward (`activeReadAheadCap` is overwritten by each shed and therefore cannot serve as
    /// one). This is the only safe ceiling: DIAG-12 proved a recomputed or larger tvOS cap is not
    /// device-safe, and this value already passed the platform limit and the RemoteConfig clamp, so a
    /// restore may reach it and never exceed it. nil until the first load.
    private var baselineReadAheadCap: String?
    /// The back-buffer cap (`demuxer-max-back-bytes`) every file starts with on this platform: the
    /// setupMpv pre-load default. shedForMemoryPressure drops the live option to 8MiB for the rest of the
    /// CURRENT file, and nothing else re-applied it for LATER files on the same instance (loadFile's clamp
    /// reset only restored the forward cap, and configureLiveMode(false) skips its write when consecutive
    /// loads are both non-live), so every post-shed load inherited the shrunken seek-back buffer. loadFile
    /// re-applies this default per non-live file in its clamp-reset block; live keeps configureLiveMode's
    /// own tight value.
    #if os(macOS)
    private let defaultBackBufferCap = "64MiB"
    #else
    private let defaultBackBufferCap = "24MiB"
    #endif
    /// Pending "still paused after the grace period" cache clamp; cancelled on resume / new load / stop.
    private var pausedCacheClampWork: DispatchWorkItem?
    /// True while the paused clamp holds `demuxer-max-bytes` at the small floor (restored on resume).
    private var pausedCacheClamped = false
    /// True once a GENUINE-low-headroom memory warning stepped this file's cache down. The ROOT FIX means an
    /// advisory warning with ample real headroom no longer sets it (nor lowers the cap). A bookkeeping marker
    /// now that the shed steps the cap down one 64 MiB rung at a time toward the raised floor rather than
    /// distinguishing a first warning from a later one. Reset on the next loadFile (a new file starts with its
    /// buffers freed and its normal budget), and on tvOS cleared by a sustained-headroom restore that reaches
    /// the load budget, at which point this file's state matches a fresh load's.
    private var memoryCacheClamped = false
    /// When the cache was last emptied to free memory, by a warning or by the sampler.
    private var lastMemoryFlushUptime: TimeInterval?
    #if os(tvOS)
    /// Nonisolated because the locked helper is the boundary between mpv's event queue and main actor.
    private nonisolated let proactiveMemorySampleThrottle = TVOSMemorySampleThrottle()
    /// Main-thread transition state: true while a proactive clamp holds this file below its load budget.
    /// It makes the clamp one-shot, so pressure cannot ratchet the cache down sample after sample; a
    /// sustained-headroom restore clears it again, which is what re-arms the clamp for the raised cap.
    private var proactiveMemoryCacheClamped = false
    private var lastProactiveMemoryReceipt: TimeInterval = 0
    /// Consecutive proactive samples that saw restore-grade headroom (twice the clamp threshold). Any
    /// sample below it resets the run, and applying a restore resets it too, so every rung of the way
    /// back up costs a fresh sustained window instead of letting the cap chatter around one boundary.
    private var proactiveRecoveredSampleCount = 0
    /// Restores this file has been granted. Capped at `TVOSProactiveMemoryPressurePolicy
    /// .maxRestoreCyclesPerFile`, after which the clamp is one-way for the rest of the file exactly as it was
    /// before recovery existed: a restore re-arms the clamp, so under external pressure oscillating around the
    /// threshold an uncapped ladder would keep paying the forced re-anchor seek. Reset
    /// in loadFile with the rest of the per-file cache state.
    private var restoreCyclesThisFile = 0
    #endif
    /// True only after the pinned engine's payload-offload capability is confirmed and setupMpv successfully
    /// arms cache-on-disk. The current pinned MPVKit capability gate is false, so ordinary RAM baselines remain
    /// authoritative even when the user has requested a streaming disk cache.
    private var diskCacheOnDiskArmed = false
    /// Forward read-ahead ramp state (disk-cache-armed remote VOD). See armDiskCacheReadaheadRamp.
    // Pending ramp closures are cancelled by the checked generation below; no actor-bound work item.
    private nonisolated var cacheReadaheadRampGeneration: UInt64 {
        get { native.read { $0.cacheReadaheadRampGeneration } }
        set { native.update { $0.cacheReadaheadRampGeneration = newValue } }
    }
    private nonisolated var cacheReadaheadRampAppliedSecs: Int {
        get { native.read { $0.cacheReadaheadRampAppliedSecs } }
        set { native.update { $0.cacheReadaheadRampAppliedSecs = newValue } }
    }
    private nonisolated var cacheReadaheadRampLastFrameDrop: Int {
        get { native.read { $0.cacheReadaheadRampLastFrameDrop } }
        set { native.update { $0.cacheReadaheadRampLastFrameDrop = newValue } }
    }
    /// The rung the ramp started at (loadFile), so a drop-burst back-off never sinks the forward depth below the
    /// opening cache-secs. Stored per file alongside the applied depth.
    private nonisolated var cacheReadaheadRampStartSecs: Int {
        get { native.read { $0.cacheReadaheadRampStartSecs } }
        set { native.update { $0.cacheReadaheadRampStartSecs = newValue } }
    }
    /// Set on a USER-initiated seek (the remote's directional hop, a scrub commit, the iOS control bar), read-and-
    /// cleared by each read-ahead ramp sample. A high-bitrate 4K HDR remux legitimately re-decodes from a keyframe
    /// on a user seek and drops well past the burst threshold; without this the ramp reads that one-off seek burst
    /// as fill starvation and BACKS OFF the forward buffer exactly when a seek most needs it refilled (the Beta 17
    /// directional-press stutter, #202). Gates ONLY the back-off branch: a clean post-seek window may still climb,
    /// and a real starvation burst with no user seek in the window still backs off unchanged. Written from the seek
    /// entry points and read/cleared in the ramp step, both marshalled on `queue` (the serial mpv queue), so the
    /// two never race. Internal reseeks/watchdog/track-change refresh-seeks deliberately leave it unset, so genuine
    /// internal stalls are still caught.
    private nonisolated var userSeekedSinceRampSample: Bool {
        get { native.read { $0.userSeekedSinceRampSample } }
        set { native.update { $0.userSeekedSinceRampSample = newValue } }
    }
    private nonisolated static let diskCacheReadaheadRampStepSecs = 60      // cache-secs added per stable rung
    private nonisolated static let diskCacheReadaheadRampIntervalSecs: TimeInterval = 15   // wall time between rungs
    private nonisolated static let diskCacheRampReadaheadFloorSecs = 30     // demuxer-readahead-secs during the ramp (< start)
    private nonisolated static let diskCacheReadaheadRampDropTolerance = 2  // output drops since last rung that still count as steady
    /// A REAL output-drop burst since the last rung (well past the jitter tolerance): the disk-offload fill is
    /// starving the Metal present thread NOW, so the ramp backs OFF one rung instead of merely holding, then
    /// resumes climbing once a clean rung passes. Tuned above the tolerance so ordinary jitter still only holds.
    private nonisolated static let diskCacheReadaheadRampBurstDropThreshold = 6
    /// Bitrate-aware depth guard. A very-high-bitrate stream (UHD remux, ~80 Mbit/s+) tops out below the 900s
    /// ceiling so the forward payload the disk cache commits never over-fills; the byte budget is generous
    /// enough that ordinary 4K (well under it) keeps the FULL configured depth. Never trims below the floor.
    private nonisolated static let diskCacheReadaheadRampMaxReadaheadBytes: Int64 = 8 << 30   // 8 GiB forward-payload budget
    private nonisolated static let diskCacheReadaheadRampBitrateFloorSecs = 300               // never trim the ceiling below 5 min
    /// The dynamic range currently applied to the output chain (mpv transfer curve, Metal layer
    /// colorspace, and on tvOS the display mode), or nil = "unknown, force a fresh apply". Reset to nil on
    /// every file load and teardown so the FIRST re-evaluation of a new file always applies (the guard
    /// `range != appliedDynamicRange` can never be swallowed by a stale value): an in-place HDR episode
    /// switch reliably re-enters HDR, and an HDR-to-SDR switch correctly drops it.
    /// NOTE: mpv's own target-colorspace-hint must stay OFF. It is unsupported on the Metal/MoltenVK
    /// backend and known to crash it (double free); the app does the HDR signalling itself in
    /// syncDisplayDynamicRange.
    private var appliedDynamicRange: ContentDynamicRange? = nil
    #if os(tvOS)
    private let displayHold = TVDisplayPlaybackHold()
    // libmpv carries the physical pause flag across loadfile on a reused core.
    private var restoreDisplayPlayOnLoad = false
    #endif

    /// Set by the launch site (via the `PlayerEngine` protocol) from the stream's Dolby Vision flag. When true,
    /// `syncDisplayDynamicRange` drives the Apple TV into Dolby Vision display mode for DV content this lane
    /// renders as a tone-mapped PQ base layer, so the TV lights its DV badge exactly as the reference player
    /// does on a decoded MKV. tvOS-only effect (the display-mode request is tvOS); harmless elsewhere.
    var contentIsDolbyVision = false

    /// Profile-aware evidence for `contentIsDolbyVision`, set by the same launch site when it has proof
    /// beyond the text-parsed Boolean - see DVPlaybackPolicy.DolbyVisionFallbackInfo. Defaults to `.unknown`
    /// so the pre-probe colour policy in `syncDisplayDynamicRange` never treats "labelled Dolby Vision" as
    /// proof of PQ/BT.2020 on its own; it waits for either this descriptor to prove a compatible base layer
    /// or for mpv to report real decoded parameters. `MPVMetalPlayerView.makeController` copies this from
    /// its Coordinator on every fresh mount; `demoteAVPlayerToMPV` (PlayerScreen/TVPlayerView) is the only
    /// caller that ever sets the Coordinator's copy to real evidence (the outgoing AVPlayer's own remux
    /// parse, `AVPlayerEngineController.dolbyVisionFallbackInfo`), read BEFORE the remux session tears
    /// down. Every ordinary load (`loadIntoPlayer`) resets this instance's copy back to `.unknown` first, so
    /// the evidence can never outlive the one demote it was captured for.
    var dolbyVisionFallbackInfo = DVPlaybackPolicy.DolbyVisionFallbackInfo.unknown

    /// Set only by the full playback chrome. Embedded hero/trailer controllers keep the
    /// default false and therefore cannot arm the tvOS chroma mitigation or diagnostics.
    var isFullPlayerPresentation = false {
        didSet {
            #if os(tvOS)
            if isFullPlayerPresentation {
                startFramePresentationDiagnosticsIfReady()
                updateFramePresentationPolicy()
            } else {
                stopFramePresentationDiagnostics()
                restoreFramePresentationCscale()
            }
            #endif
        }
    }

    #if os(tvOS)
    private nonisolated let framePresentationDiagnostics = FramePresentationDiagnosticsAccumulator()
    /// B-instrument: last logged chroma arm-decision signature, so the one-shot decision receipt in
    /// updateFramePresentationPolicy logs only when the decision or its inputs actually change (a policy pass
    /// runs on many events and must not spam). Instrumentation only.
    private var lastFramePresentationDecisionSignature: String?
    /// Last frame-drop RATE observed by the receipt path, so the Playback info overlay can report "N total,
    /// R/min". Only the receipt may take a snapshot (taking one resets the interval), so the overlay reads
    /// what the receipt last measured instead of sampling its own. nil until the first receipt of a mount.
    private var lastReceiptFrameDropsPerMinute: Double?
    private var framePresentationGeneration: UInt64 = 0
    private var framePresentationLoadedGeneration: UInt64?
    private var framePresentationStartedGeneration: UInt64?
    private var framePresentationPriorCscale: String?
    private var framePresentationMitigationApplied = false
    /// Output drops went on in settled playback of the current file. Kept until the next load, so the
    /// cheaper chroma scaler never comes and goes within one film.
    private var framePresentationDropsSustained = false
    /// Kept until the app ends. A device that was too slow for one 4K HDR file is not asked again by the next one.
    private static var deviceNeedsCheaperChroma = false
    private var framePresentationRestorePending = false
    private var framePresentationVOPassesWork: DispatchWorkItem?
    private static let framePresentationVOPassesCooldown: TimeInterval = 2
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        
        metalLayer.frame = view.bounds
        metalLayer.framebufferOnly = false  // must be false for MoltenVK internal blits (e.g. format resolve)
        // Insurance against render-thread/main-thread deadlocks: the drawable present must never wait
        // on the main run loop's CATransaction commit (presentsWithTransaction = false, the default,
        // made explicit), and nextDrawable() must be able to time out instead of blocking the vo thread
        // forever if drawables can't be recycled while the main thread is busy.
        metalLayer.presentsWithTransaction = false
        metalLayer.allowsNextDrawableTimeout = true
        #if os(tvOS)
        metalLayer.presentationDiagnostics = framePresentationDiagnostics
        #endif
        #if canImport(UIKit)
        metalLayer.contentsScale = UIScreen.main.nativeScale
        metalLayer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(metalLayer)
        #elseif canImport(AppKit)
        // NSView is not layer-backed by default and its `layer` is optional, so opt in first.
        metalLayer.contentsScale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.backgroundColor = NSColor.black.cgColor
        view.wantsLayer = true
        view.layer?.addSublayer(metalLayer)
        #endif

        // iOS only: a tap toggles the touch controls. On tvOS this UIKit recognizer would swallow
        // the Siri-remote Select press before SwiftUI's player controls see it, so don't add it,         // the tvOS player drives everything through SwiftUI focus + command modifiers.
        #if os(iOS)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        view.addGestureRecognizer(tap)
        #endif

        // Pin pixel dimensions before mpv can open its VO or load audio/video. A later first-layout
        // `vid=no`/`vid=auto` used to destroy an already running decoder while audio kept advancing.
        if let pixels = initialVideoSurface.prepare(
            bounds: view.bounds.size, scale: metalLayer.contentsScale
        ) {
            metalLayer.drawableSize = pixels
        }
        VXProbe.log(probeChannel, "vo-start surfaceValidAtInit=\(!initialVideoSurface.needsInitialRebuild)")
        setupMpv()
        if startPaused { pause() }

        #if canImport(UIKit)
        // Jetsam relief: the system memory warning is the last call before tvOS/iOS kills the app. mpv's
        // demuxer cache is by far the largest shedable allocation in this process, so respond by clamping
        // it (see shedForMemoryPressure). Selector-based observer: stop() removes it, and NotificationCenter
        // auto-unregisters deallocated selector observers as the safety net.
        NotificationCenter.default.addObserver(self, selector: #selector(handleMemoryWarningNote),
                                               name: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil)
        #endif

        if let url = playUrl, UsenetNodeClient.OperationLease.admitsMedia(url, lease: nativePlaybackLease) {
            if let playStartOrigin { configureLoadStartOrigin(seconds: playStartOrigin) }
            loadFile(url, headers: playHeaders, live: playUrlLive, audioSidecar: playAudioSidecarURL)
        }
    }
    
    private var lastLaidOutSize: CGSize = .zero
    private var subtitlePortrait = false

    /// Preserve the unsized embedded Mac preview rescue, without applying it to a surface that
    /// was already usable when mpv initialized. Ordinary layout/scale changes use native resize.
    private var initialVideoSurface = MPVVideoSurfacePolicy()

    #if canImport(UIKit)
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutDrawable()
    }
    #elseif canImport(AppKit)
    override func viewDidLayout() {
        super.viewDidLayout()
        layoutDrawable()
    }

    /// macOS: `viewDidLoad` runs BEFORE the view is attached to a window, so `view.window` is nil there and
    /// the Metal layer's `contentsScale` was seeded from `NSScreen.main` (a guess) with no drawable pinned to
    /// a real backing yet. For the full-window main player that is fine (it mounts straight into the window),
    /// but an EMBEDDED instance (the ambient Home/Detail hero trailer clip, which is the ONLY non-full-window
    /// libmpv surface on Mac) mounted inside a scrolling SwiftUI container could be left with a stale
    /// contentsScale / an unsized drawable and never present a frame - the "hero trailer autoplay is broken on
    /// macOS" report (works on iPhone/tvOS). `viewDidAppear` fires once the view is in the window hierarchy, so
    /// re-sync the backing scale to the ACTUAL window and re-pin the drawable there so the embedded clip
    /// renders. Idempotent (a no-op when scale + size are already current). iOS/tvOS use the UIKit path and
    /// are untouched.
    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }
        let scale = window.backingScaleFactor
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
            // Force layoutDrawable to re-pin the drawable against the corrected backing scale.
            lastLaidOutSize = .zero
            // A changed pixel size is handled by the patched moltenvk resize path; it does not
            // justify disabling the selected video track or restarting its decoder.
        }
        layoutDrawable()
    }
    #endif

    /// Pin the Metal drawable to the current bounds on every layout (the platform layout callbacks
    /// above forward here). Shared across UIKit and AppKit.
    private func layoutDrawable() {
        let size = view.bounds.size
        let pixels = CGSize(width: size.width * metalLayer.contentsScale,
                            height: size.height * metalLayer.contentsScale)
        guard size.width.isFinite, size.height.isFinite,
              pixels.width.isFinite, pixels.height.isFinite,
              size.width > 1, size.height > 1, pixels.width > 1, pixels.height > 1 else { return }
        let didResize = metalLayer.drawableSize != pixels
            || (lastLaidOutSize != .zero && size != lastLaidOutSize)

        // Always size the drawable to the current bounds, not only on resize. If the first layout
        // leaves a stale/auto drawable, the video renders against the wrong surface and the size
        // mode (fill/fit) looks different per clip. Pinning it every layout makes every video fill
        // identically. (MetalLayer ignores <=1px sizes, so this is safe during transitions.)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = view.bounds
        metalLayer.drawableSize = pixels
        CATransaction.commit()

        if mpv != nil { updateSubtitlePlacement(size) }
        lastLaidOutSize = size

        if initialVideoSurface.consumeInitialRebuild() {
            VXProbe.log(probeChannel, "vo-initial-rebuild reason=unsized-at-init")
            reconfigureVideoOutput()
        } else if didResize {
            // A live resize (rotation, macOS window drag) no longer needs the VO rebuilt. Our mpv
            // build carries scripts/mpv-moltenvk-resize.patch, which makes the moltenvk render
            // context answer VOCTRL_CHECK_EVENTS by re-reading the layer's drawableSize, resizing
            // its own swapchain and raising VO_EVENT_RESIZE. mpv therefore refills the surface by
            // itself, and the old `vid=no` then `vid=auto` teardown (which threw away the decoder
            // and the whole video chain on every single rotation) is gone.
            applyVideoSize { self.setString($0, $1) }
            wakeVideoOutputThread()
        }
    }

    /// Kick mpv's video-output thread so it polls the layer size NOW rather than whenever it next
    /// happens to run. That thread's loop checks events once per iteration and then parks for a very
    /// long time whenever it has nothing to render (video/out/vo.c), so a rotation performed while
    /// PAUSED would otherwise not be picked up until playback resumed, leaving the last frame
    /// stretched to the new bounds. Measured, not assumed: test/moltenvk-resize probes a paused
    /// rotation with no follow-up, with the size properties re-applied, and with this call.
    ///
    /// Re-applying the size properties is NOT sufficient on its own. mpv only notifies option
    /// listeners when a value actually changes (options/m_config_core.c), and `keepaspect` and
    /// `panscan` do not change across a rotation, so those writes are inert.
    ///
    /// `display-names` is read purely for the dispatch: its getter is one of the few property reads
    /// that goes through vo_control(), which hands work to the video-output thread and therefore
    /// wakes it. The value is discarded, and this lane answers VO_NOTIMPL anyway. Async so nothing
    /// on the calling thread can ever block on the video-output thread finishing a frame; this runs
    /// from a layout callback on the main thread, and that thread must never wait on the renderer
    /// (see the MetalLayer EDR note for what that costs when it goes wrong).
    private func wakeVideoOutputThread() {
        guard mpv != nil else { return }
        mpv_get_property_async(mpv, 0, "display-names", MPV_FORMAT_STRING)
    }

    /// One-shot VO rebuild for the zero-size-at-init case only (see initialVideoSurface). Live
    /// resizes no longer come through here: mpv's own render context now notices a layer resize, so
    /// layoutDrawable just re-applies the size mode. This remains because a VO that was configured
    /// against a surface with NO size never built a presentable context at all, which no amount of
    /// resizing after the fact can repair.
    private func reconfigureVideoOutput() {
        guard mpv != nil else { return }
        // `vid` must be set as a PROPERTY. mpv_set_option_string is a silent no-op after
        // mpv_initialize, so the option-string form never actually rebuilt the VO.
        checkError(mpv_set_property_string(mpv, "vid", "no"))
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            self.checkError(mpv_set_property_string(self.mpv, "vid", "auto"))
            self.applyVideoSize { self.setString($0, $1) }   // re-apply size after the rebuild
        }
    }

    @objc private func handleSingleTap() { onSingleTap?() }

    #if os(iOS)
    /// Force the player into landscape (or back to portrait), for users who keep
    /// device auto-rotation off. Uses the iOS 16+ scene geometry request. (tvOS has no
    /// rotation, it's always landscape, so this is iOS-only.)
    func setOrientation(landscape: Bool) {
        guard let scene = view.window?.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait))
        setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    #endif

    /// tvOS and iOS default the audio session to `soloAmbient`, which does not reliably route to
    /// an external receiver or soundbar over HDMI eARC: some setups get NO audio at all while the
    /// system and other apps play fine (reported on Apple TV 4K + eARC soundbar, while the same
    /// hardware has sound in other players). A video player must claim `.playback`; `.moviePlayback`
    /// mode also lets multichannel PCM (decoded TrueHD / DTS-HD / Atmos) reach the receiver. Set
    /// before mpv's audio output is created.
    /// Output channels the active audio route can take. Read after the session is active so the
    /// mpv channel-layout policy can be chosen: a stereo endpoint must get a DOWNMIX or a
    /// multichannel (5.1/Atmos) stream renders into a 2-channel sink as SILENCE (the "UI sounds
    /// play but the movie is silent" report). A real receiver advertising >2 still gets native
    /// multichannel PCM, preserving the 0.2.43 eARC fix.
    private var outputChannels = 2

    /// The mpv `audio-channels` policy for the current AudioOutputMode and route. Stereo forces a
    /// 2.0 downmix every endpoint can play; Surround forces the full layout for an under-reporting
    /// receiver; Auto downmixes a stereo route but keeps native multichannel for a real receiver.
    private var channelPolicy: String {
        #if canImport(UIKit)
        return AudioRoutePolicy.channelPolicy(
            mode: AudioOutputMode.current,
            actualOutputChannels: outputChannels,
            routeIsStereoOnly: routeIsStereoOnly,
            routeIsAirPods: routeIsAirPods
        )
        #else
        return AudioRoutePolicy.channelPolicy(
            mode: AudioOutputMode.current,
            actualOutputChannels: outputChannels,
            routeIsStereoOnly: false,
            routeIsAirPods: false
        )
        #endif
    }

    /// The active route's hardware output sample rate (e.g. 48000 over HDMI-ARC), read after the
    /// session is active. 0 = unknown, do not force a rate.
    private var outputSampleRate: Double = 0

    #if canImport(UIKit)
    /// The active output route's first port type (e.g. `.HDMI`, `.builtInSpeaker`, `.airPlay`),
    /// read after the session is active. Used to keep the hard-won soundbar/eARC path on real
    /// external audio (`.HDMI` / `.usbAudio` / `.lineOut`) while giving routes that cannot drive a
    /// decoded multichannel / Atmos / passthrough config (TV built-in speakers, AirPlay) a plain,
    /// route-openable stereo config so the audiounit AO opens instead of producing silence (#78).
    private var outputPortType: AVAudioSession.Port?

    /// True when the active route can only render plain stereo PCM and must NOT be handed a native
    /// multichannel / spdif / inflated-rate config. tvOS reports the TV's own speakers as built-in
    /// when the system audio format is set to Atmos / Best-Available, and the audiounit AO then
    /// silently fails to open the negotiated multichannel layout (#78: "no sound on built-in TV
    /// speakers under Atmos/Best-Available; Passthrough freezes"). A real AVR / soundbar reaches the
    /// Apple TV over `.HDMI` (ARC/eARC), so it stays on the existing path and the 0.2.43 fix holds.
    private var routeIsStereoOnly: Bool {
        switch outputPortType {
        case .some(.builtInSpeaker), .some(.airPlay): return true
        default: return false
        }
    }

    /// True when the active route is AirPods (or another A2DP / LE Bluetooth audio sink). They can take a
    /// system-spatialized multichannel layout (#88 Spatial Audio) but can NEVER take a raw spdif
    /// bitstream, so passthrough is never armed on this route.
    private var routeIsAirPods: Bool {
        switch outputPortType {
        case .some(.bluetoothA2DP), .some(.bluetoothLE): return true
        default: return false
        }
    }
    #endif

    private func configureAudioSession() {
        guard !startMuted else { return }
        // AVAudioSession is iOS/tvOS only; on macOS mpv's coreaudio AO owns audio routing, so this
        // is a no-op there.
        #if canImport(UIKit)
        do {
            let session = AVAudioSession.sharedInstance()
            // .playback + setActive is the issue-20 eARC fix (audio routes to the receiver instead
            // of soloAmbient). The MODE here is only best-effort: mpv's ao_audiounit re-issues
            // setCategory(.playback)+setMode(.moviePlayback)+setActive on every AO open (verified in
            // libmpv 0.41.0 source), so it governs only the brief pre-init window. The REAL
            // soundbar fix is the sample rate below, not the mode.
            let mode: AVAudioSession.Mode = AudioOutputMode.current == .stereo ? .default : .moviePlayback
            try session.setCategory(.playback, mode: mode, options: [])
            // Request 48 kHz BEFORE setActive: HDMI/eARC links run at 48 kHz, so a 48 kHz source
            // (TrueHD/DD+/most movies) passes through un-resampled instead of the session sitting at 44.1 kHz
            // and forcing a downsample. The OS clamps to a true 44.1k-only sink (no-op there). The tvOS
            // sampleRatePolicy below still pins mpv's resampler to whatever rate the route opens at (#78).
            try? session.setPreferredSampleRate(48_000)
            try session.setActive(true)
            // #78: re-assert the route's OWN realized rate as the preferred rate so the AudioUnit opens at a
            // rate the locked Atmos/eARC route actually accepts. This backstops the pre-activation 48 kHz hint
            // above: if the route opened at its native rate (already 48k on eARC, or a different fixed rate),
            // this pins to that realized rate; on every other route the session already reports its native rate
            // so this is a no-op. Keep it (do NOT remove): it is part of the #78 eARC-silence fix.
            if session.sampleRate >= 8000 { try? session.setPreferredSampleRate(session.sampleRate) }
            refreshAudioSessionPolicy()
        } catch {
            mpvLog.error("AVAudioSession .playback setup failed: \(error.localizedDescription, privacy: .public)")
        }
        #endif
    }

    #if canImport(UIKit)
    /// Refresh the active route's AVAudioSession policy. Maximum channels bound what we request;
    /// `outputNumberOfChannels` after that request is the only count used to select mpv's layout.
    private func refreshAudioSessionPolicy() {
        guard !startMuted else { return }
        let session = AVAudioSession.sharedInstance()
        let mode = AudioOutputMode.current
        let sessionMode: AVAudioSession.Mode = mode == .stereo ? .default : .moviePlayback
        do {
            try session.setCategory(.playback, mode: sessionMode, options: [])
        } catch {
            mpvLog.error("AVAudioSession policy refresh failed: \(error.localizedDescription, privacy: .public)")
        }

        outputPortType = session.currentRoute.outputs.first?.portType
        let maximumOutputChannels = session.maximumOutputNumberOfChannels
        let supportsMultichannelContent = AudioRoutePolicy.supportsMultichannelContent(
            mode: mode,
            maximumOutputChannels: maximumOutputChannels,
            routeIsStereoOnly: routeIsStereoOnly,
            routeIsAirPods: routeIsAirPods
        )
        if #available(iOS 15.0, tvOS 15.0, *) {
            try? session.setSupportsMultichannelContent(supportsMultichannelContent)
        }

        let requestedOutputChannels = AudioRoutePolicy.preferredOutputChannels(
            mode: mode,
            maximumOutputChannels: maximumOutputChannels,
            routeIsStereoOnly: routeIsStereoOnly,
            routeIsAirPods: routeIsAirPods
        )
        try? session.setPreferredOutputNumberOfChannels(requestedOutputChannels)

        let actualOutputChannels = AudioRoutePolicy.resolvedOutputChannels(session.outputNumberOfChannels)
        outputChannels = actualOutputChannels
        outputSampleRate = session.sampleRate
        DiagnosticsLog.log(
            "player",
            "audio route policy mode=\(mode.rawValue) port=\(outputPortType?.rawValue ?? "none") max=\(maximumOutputChannels) actual=\(actualOutputChannels) requested=\(requestedOutputChannels) resolved=\(channelPolicy)"
        )
    }
    #endif

    /// mpv `audio-samplerate` for the current route, or nil to leave mpv on the content rate.
    /// THE soundbar fix: mpv's audiounit AO sets its RemoteIO input to the CONTENT rate and never
    /// resamples to the route, so 44.1k (or hi-res) content over a fixed ~48k HDMI-ARC link is
    /// silently dropped (no audio on the soundbar, fine on a bare TV, plays in official Stremio
    /// which resamples). Forcing mpv's own resampler to the route's actual rate before the AO
    /// hand-off fixes it. Gated to stereo routes (<=2ch) so a true multichannel receiver keeps its
    /// native-rate PCM path untouched.
    private var sampleRatePolicy: Int? {
        guard outputSampleRate >= 8000 else { return nil }
        #if canImport(UIKit)
        // Force the route's own rate on a stereo-only endpoint too: under Atmos / Best-Available the
        // TV's built-in speakers can advertise >2 channels yet still need mpv to resample to the
        // route, or the AO opens onto a layout/rate it can't drive and goes silent (#78).
        if routeIsStereoOnly { return Int(outputSampleRate.rounded()) }
        #endif
        #if os(tvOS)
        // #78: ALWAYS force the route's native rate on tvOS HDMI. ao_audiounit does NOT resample to the route,
        // so on a >2ch Atmos / Best-Available route, leaving mpv on the decoded content rate makes the AudioUnit
        // open at a rate the locked eARC link rejects -> the AO never opens -> tvOS swaps in the null AO ->
        // dead silence (silent EVEN at Stereo, because the old `outputChannels <= 2` gate keyed on the ROUTE's
        // channel count, not the user's mode). Pinning mpv's resampler to the route rate makes the AO open; the
        // decoded channel LAYOUT is untouched (only the clock is pinned), so a working receiver is unaffected.
        return Int(outputSampleRate.rounded())
        #else
        guard outputChannels <= 2 else { return nil }
        return Int(outputSampleRate.rounded())
        #endif
    }

    /// Mandatory TLS setup owns the handle retirement on rejection, before native initialization.
    private func applyRequiredTLSPolicy() -> Bool {
        guard let handle = mpv else { return false }
        guard let rejection = MPVTLSOptions.enforceInitialization(setOption: { name, value in
            mpv_set_option_string(handle, name, value)
        }) else { return true }
        checkError(rejection.status)
        initializationFailure.fail("VortX Player could not enable secure connections. Try another player or reopen playback.")
        mpv = nil
        mpv_terminate_destroy(handle)
        return false
    }

    func setupMpv() {
        native.retireContributionLoad()
        sessionAudioPreset = PlayerSessionAudioPresetState()
        soundMode = AudioOutputMode.current
        if !openingSound.allowsReceiverRequests, soundMode == .passthrough { soundMode = .auto }
        #if os(macOS)
        soundMode = soundMode == .stereo ? .stereo : .auto
        #elseif os(tvOS)
        pinnedBitstreamOutput = false
        #endif
        soundRequestFailed = false
        // Previews never claim the main player's route-aware .playback policy.
        if !startMuted { configureAudioSession() }
        mpv = mpv_create()
        if mpv == nil {
            mpvLog.error("failed creating mpv context")
            initializationFailure.fail("VortX Player could not create its playback engine. Try another player or reopen playback.")
            return
        }

        // Muting alone keeps mpv's audio renderer/session alive. Preview audio track selection is
        // disabled after custom options below, before initialization. Native looping is preview-only.
        if startMuted { checkError(mpv_set_option_string(mpv, "mute", "yes")) }
        if loopPlayback { checkError(mpv_set_option_string(mpv, "loop-file", "inf")) }

        // Do NOT apply mpv's "fast" profile by default. It overrides gpu-next/libplacebo's sharp default
        // upscaler (lanczos) with bilinear and disables debanding/dither, which made upscaled video look
        // soft/blurry, the "player size/quality is pathetic vs the 0.1.6 IPA" report. v0.1.6 left this
        // OFF and looked sharp. Apple-Silicon's gpu-next + VideoToolbox defaults are already performant;
        // re-enable per-device ONLY if a constrained GPU stutters on 4K (the original reason it was added).
        // checkError(mpv_set_option_string(mpv, "profile", "fast"))

        // https://mpv.io/manual/stable/#options
#if DEBUG
        checkError(mpv_request_log_messages(mpv, "v"))
#else
        // FFmpeg's AV_LOG_VERBOSE maps to mpv DEBUG, not "v". Subscribe only to decoder categories when
        // probing: global verbose logs include HTTP traffic and can flood the playback event queue.
        // macOS also admits audio-output errors, so a CoreAudio init failure (and the fallback it
        // causes) reaches the always-on log; see MPVOutputPolicy.releaseMessageLevel.
        checkError(mpv_set_option_string(mpv, "terminal", "no"))
        checkError(mpv_set_option_string(mpv, "msg-level",
            MPVOutputPolicy.releaseMessageLevel(platform: .current, decoderProbe: VXProbe.enabled)))
        checkError(mpv_request_log_messages(mpv, "terminal-default"))
#endif
#if os(macOS)
        checkError(mpv_set_option_string(mpv, "input-media-keys", "yes"))
#endif
        // mpv expects an int64_t containing the layer address, not a pointer to a Swift reference.
        // The controller continues to own the layer; this borrowed handle transfers no ownership.
        var windowID = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
        checkError(mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &windowID))
        checkError(mpv_set_option_string(mpv, "subs-match-os-language", "yes"))
        checkError(mpv_set_option_string(mpv, "subs-fallback", "yes"))
        // Point libass at the bundled fonts for non-Latin subtitle rendering. Every target ships
        // the same set in a "fonts" folder reference today; the bundle-root fallback stays in
        // case a build ever lays the optional font resources out flat.
        if let res = Bundle.main.resourcePath {
            let fontsSubdir = res + "/fonts"
            let fontsDir = FileManager.default.fileExists(atPath: fontsSubdir) ? fontsSubdir : res
            checkError(mpv_set_option_string(mpv, "sub-fonts-dir", fontsDir))
        }
        checkError(mpv_set_option_string(mpv, "embeddedfonts", "yes"))
        // User-configured subtitle appearance (font / size / colour / background), see SubtitleStyle.
        // sub-font is part of mpvOptions; the bundled Noto fonts above stay the non-Latin fallback.
        subtitlePortrait = SubtitleStyle.isPortrait(view.bounds.size)
        for (name, value) in SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook, viewport: view.bounds.size) {
            checkError(mpv_set_option_string(mpv, name, value))
        }
        checkError(mpv_set_option_string(mpv, "vo", "gpu-next"))
        checkError(mpv_set_option_string(mpv, "gpu-api", "vulkan"))
        checkError(mpv_set_option_string(mpv, "gpu-context", "moltenvk"))
        // Hardware-decode via VideoToolbox on both device and the (Apple-Silicon) simulator.
        // Prefer keeping decoded frames as GPU textures, which matters for more than speed: software
        // decode puts frames in CPU memory, forcing libplacebo to upload them via a PBO, and
        // that path (vkAllocateMemory → MTLSimDevice) crashes the simulator's Metal driver on
        // large 4K frames. GPU-resident frames skip the upload entirely. Real devices may try the
        // hardware copy-back path if direct interop fails; simulators remain direct-only. A launch arg overrides
        // for diagnostics: -stremiox-hwdec <videotoolbox|no|auto-safe>.
        let hwdec = MPVHardwareDecodePolicy.requestedDecoder(
            arguments: ProcessInfo.processInfo.arguments)
        requestedHardwareDecoder = hwdec
        hardwareDecoding = hwdec != "no"
        checkError(mpv_set_option_string(mpv, "hwdec", hwdec))
        mpvLog.log("hwdec requested = \(hwdec, privacy: .public)")
        checkError(mpv_set_option_string(mpv, "video-rotate", "no"))
        // Quality tone curve for any HDR -> SDR mapping (used when the Dolby Vision /
        // HDR compatibility toggle forces SDR output for displays that show DV P7
        // remuxes as green/purple garbage). Harmless for native SDR content.
        checkError(mpv_set_option_string(mpv, "tone-mapping", "bt.2446a"))
        // Dolby Vision Profile 7 enhancement layer (FEL). For a dual-track P7 MKV (a separate base and
        // enhancement video track, i.e. ~every UHD-BluRay DV rip), libmpv now pairs the two tracks and
        // libplacebo composites the EL's residual detail onto the base layer, instead of us decoding the
        // base alone and throwing the enhancement layer away. It also means such a title finally carries
        // real DV metadata rather than none. This engages AUTOMATICALLY once the pairing succeeds, so the
        // only control we need is the OFF switch: `enhancement-layer=no` makes the format filter discard
        // the paired EL frame, which is exactly the pre-FEL behaviour. Baked ON, fleet-flippable, so a
        // field problem is a same-day remote revert instead of an emergency build. `vf` is set nowhere
        // else in the app, so owning the whole chain here is safe.
        if !RemoteConfig.snapshot.isFeatureOn("dvEnhancementLayer", default: true) {
            checkError(mpv_set_option_string(mpv, "vf", "format=enhancement-layer=no"))
            mpvLog.log("dv enhancement layer DISABLED by remote config")
        }
        // Keep the enhancement-layer track VISIBLE in `track-list`. Upstream hides dependent tracks by
        // default, which would make the FEL diagnostic below a permanent false negative: it could never
        // tell "paired and compositing" from "never found, base layer only", and that silent no-op is
        // the exact failure this feature is prone to. `tracks(ofType:)` re-hides them, so the user-facing
        // audio/subtitle pickers are byte-for-byte unchanged, and mpv's own track-preference comparator
        // ranks non-dependent tracks first, so the base layer still wins auto-selection.
        checkError(mpv_set_option_string(mpv, "show-dependent-tracks", "yes"))
        // Apply the saved video-size mode up front so the first frame is sized correctly + uniformly.
        applyVideoSize { self.checkError(mpv_set_option_string(self.mpv, $0, $1)) }

        // Debrid/addon stream URLs (e.g. debridio) are web-ready links meant for a browser
        // <video>; their resolvers often 500/504 on ffmpeg's default "Lavf/*" User-Agent. The
        // web player fetched them with the browser UA, so present a Safari-like UA here. Also
        // follow HTTP redirects to the final CDN file (debrid resolvers 30x to it).
        checkError(mpv_set_option_string(mpv, "user-agent",
            defaultUserAgent))
        checkError(mpv_set_option_string(mpv, "network-timeout", "30"))
        // Reconnect on dropped/stalled HTTP (debrid CDNs sometimes reset mid-stream); without this
        // a hiccup looks like an infinite buffer. Followed by hard failure → MPV_EVENT_END_FILE.
        // FFmpeg 9 makes willclose follow multiple_requests. Persistent requests keep bounded 206 spans
        // from reopening TCP/TLS.
        checkError(mpv_set_option_string(mpv, "stream-lavf-o",
            "reconnect=1,reconnect_streamed=1,reconnect_delay_max=7,multiple_requests=1"))

        // Read-ahead cache: buffer past the play head so transient network dips on big 4K streams
        // don't stall playback. These are the exact values proven on-device for weeks (0.2.5 to
        // 0.2.10). The deeper disk-backed cache experiment (2 GiB via cache-on-disk, 0.2.11) was
        // reverted: real Apple TVs crashed at a constant ~21 seconds into heavy 4K remuxes, the
        // signature of a fixed-rate fill hitting a hard ceiling, while the simulator (with the
        // Mac's RAM and disk underneath) played the same file untouched. Do not re-raise these
        // without on-device soak testing of the same DV remuxes.
        checkError(mpv_set_option_string(mpv, "cache", "yes"))
        checkError(mpv_set_option_string(mpv, "demuxer-readahead-secs", "300"))
#if os(macOS)
        checkError(mpv_set_option_string(mpv, "demuxer-max-back-bytes", defaultBackBufferCap))
        checkError(mpv_set_option_string(mpv, "demuxer-max-bytes", "256MiB"))
#else
        // iOS/tvOS: the server is in-process and jetsam-bound and its RSS includes these mpv buffers, so
        // keep the back-buffer (already-played, for seek-back) small. The per-file demuxer-max-bytes below
        // overrides the forward cache; this init is just the pre-load default.
        checkError(mpv_set_option_string(mpv, "demuxer-max-back-bytes", defaultBackBufferCap))
        checkError(mpv_set_option_string(mpv, "demuxer-max-bytes", "128MiB"))
#endif

        // The Settings value is a REQUEST, not proof that this pinned MPVKit offloads forward payloads. Device
        // evidence shows its forward buffer remains in process RAM, so the single capability gate in
        // VortXCacheShedPolicy stays false: do not set disk options, do not claim the cache is armed, and do not
        // replace the normal RAM baseline with the smaller metadata-only cap. Keeping the dormant setup behind
        // that gate makes a future, device-proven enablement one explicit capability change instead of another
        // preference-driven guess. The requested value is logged without a filesystem path for truthful field
        // diagnosis.
        let diskCacheRequestedBytes = DiskCacheSetting.storedBytes
        let diskCacheRequestedMode = diskCacheRequestedBytes == 0
            ? "off"
            : (diskCacheRequestedBytes == DiskCacheSetting.unlimitedSentinel ? "unlimited" : "finite")
        let diskCacheRequested = DiskCacheSetting.diskCacheEnabled
        diskCacheOnDiskArmed = false
        if !startMuted {
            mpvLog.log("streaming cache requestedMode=\(diskCacheRequestedMode, privacy: .public) enabledAfterFleetGate=\(diskCacheRequested, privacy: .public) payloadOffloadConfirmed=\(VortXCacheShedPolicy.diskCachePayloadOffloadConfirmed, privacy: .public)")
        }
        if VortXCacheShedPolicy.shouldArmDiskCache(
            payloadOffloadRequested: diskCacheRequested,
            muted: startMuted
        ), let cacheDir = DiskCacheSetting.ensureCacheDirectory() {
            checkError(mpv_set_option_string(mpv, "cache-on-disk", "yes"))
            diskCacheOnDiskArmed = true
            checkError(mpv_set_option_string(mpv, "demuxer-cache-dir", cacheDir))
            checkError(mpv_set_option_string(mpv, "demuxer-cache-unlink-files", "immediate"))
            checkError(mpv_set_option_string(mpv, "cache-secs", String(RemoteConfig.snapshot.diskCacheReadaheadSecs)))
            let writable = FileManager.default.isWritableFile(atPath: cacheDir)
            mpvLog.log("streaming cache armed requested=true payloadOffloadConfirmed=true writable=\(writable, privacy: .public) cacheSecs=\(RemoteConfig.snapshot.diskCacheReadaheadSecs, privacy: .public)")
        }

#if os(tvOS)
        // Post-seek/track-change smoothing for the tvOS avfoundation AO. Every scrub commit empties the
        // forward cache and every audio/subtitle track change triggers a demuxer refresh-seek that
        // discards + re-reads it; playback then resumed instantly on a near-empty cache while the refill
        // burst saturated the network + demuxer + decoder, so the audio output underran repeatedly,
        // heard as several seconds of crackly/distorted audio with video lagging until the cache caught
        // up. The avfoundation AO is also known upstream to drop 30+ frames each time it resumes from an
        // underrun (mpv-player/mpv#16346), which compounds the visible lag. Only the deeper `audio-buffer`
        // is set globally here: it just grows a buffer, giving the AO slack to ride out the refill burst's
        // CPU spikes without underrunning. The cache hold itself (`cache-pause-initial` +
        // `cache-pause-wait`) is deliberately NOT set at setup: applied globally it held EVERY playback
        // start in the buffering state and doubled every ordinary mid-play rebuffer's wait. Instead
        // armSeekCacheHold() toggles the hold on immediately before the seeks that actually empty the
        // cache (scrub commits and the track-change refresh-seeks), and the pausedForCache=false edge in
        // the event drain releases it once playback has resumed. tvOS-only: iOS/macOS ride the
        // audiounit/coreaudio AOs and don't show this. The muted hero-preview instance keeps mpv defaults
        // so its ambient clip still starts instantly.
        if !startMuted {
            checkError(mpv_set_option_string(mpv, "audio-buffer", "0.5"))
        }
#endif

        // HLS: pick the HIGHEST-bandwidth variant of an adaptive master playlist. mpv's documented
        // default is already `max`, but add-ons that serve a single adaptive master (e.g. KhmerHub's
        // OK.ru streams) were starting at the lowest rendition (the "144p instead of 720p" report),
        // so set it explicitly and unambiguously before init. (If a stream is proxied through the
        // embedded server, the playlist rewrite must preserve all variants for this to take effect.)
        checkError(mpv_set_option_string(mpv, "hls-bitrate", "max"))

//        checkError(mpv_set_option_string(mpv, "target-colorspace-hint", "yes")) // HDR passthrough
//        checkError(mpv_set_option_string(mpv, "tone-mapping-visualize", "yes"))  // only for debugging purposes
//        checkError(mpv_set_option_string(mpv, "profile", "fast"))   // can fix frame drop in poor device when play 4k

        // Audio channel policy. A 5.1/EAC3/Atmos stream rendered into a 2-channel sink with no
        // downmix is SILENT (the "movie has no sound but the app's own UI sounds play, and the
        // same stream has audio in official Stremio" report). UI sounds are already stereo, so
        // they survive; a multichannel movie does not. mpv's default `auto-safe` negotiates a
        // layout against what the route reports, which on built-in / ARC / stereo-soundbar paths
        // can advertise multichannel yet deliver nothing. So: gate on the route's real output
        // channel count (captured in configureAudioSession after the session went active). A true
        // receiver advertising >2 keeps native multichannel PCM, preserving the 0.2.43 eARC fix;
        // anything <=2 is forced to a stereo DOWNMIX so the endpoint always gets sound. The viewer
        // can override the whole policy with the Audio Output setting (Auto / Stereo / Surround).
        // Audio route policy is iOS/tvOS only: mpv there uses the low-level audiounit AO that does
        // not resample or downmix to the route on its own, so we drive it (the soundbar fixes). On
        // macOS mpv uses the coreaudio AO, which negotiates rate, channels, and routing natively
        // like desktop mpv. Only a saved Stereo compatibility override needs app-side setup there.
        #if canImport(UIKit)
        #if os(tvOS)
        // #78/#101: prefer the avfoundation AO (AVSampleBufferAudioRenderer) over audiounit on tvOS. The
        // low-level audiounit AO cannot OPEN an Apple TV HDMI route that "continuous audio playback" (a 2nd-gen+
        // feature) expands to many channels -> dead silence; avfoundation negotiates that route the way AVPlayer
        // does, and falls back to audiounit if unavailable. Requires MPVKit >= 0.41.0-n8.1.2 (PR #73 builds the
        // avfoundation AO for tvOS). THIS is the actual fix; the rate/channel tweaks below are belt-and-suspenders.
        checkError(mpv_set_option_string(mpv, "ao", "avfoundation,audiounit"))
        #endif
        checkError(mpv_set_option_string(mpv, "audio-channels", channelPolicy))
        // Passthrough mode bitstreams Dolby/DTS to a capable AV receiver instead of decoding to PCM. On tvOS
        // raw spdif WEDGES the AO open and freezes the WHOLE player (#78/#101 "passthrough freezes the video"),
        // even on a real receiver - and with the avfoundation AO now decoding while the system negotiates the
        // HDMI/eARC format (incl Atmos) to the receiver, app-side bitstream is both unnecessary and unsafe. So
        // never arm spdif on tvOS by default. iOS keeps it, gated off stereo-only / AirPods routes that can't
        // take it.
        #if !os(tvOS)
        if !startMuted, soundMode == .passthrough, outputPortType == .HDMI, !soundCodecs.isEmpty,
           !PlayerSoundRequest.custom(PlaybackSettings.parsedCustomMpvOptions.map { $0.key }) {
            checkError(mpv_set_option_string(mpv, "audio-spdif", soundCodecs))
        }
        #else
        // tvOS bitstream EXPERIMENT (Atmos survival on the libmpv fallback lane; see
        // AudioOutputMode.tvosSpdifExperimentEnabled for the full gate rationale). Whenever a DV title lands
        // on this lane (a demoted remux, a torrent), decoding E-AC-3 to PCM strips the JOC (Atmos) metadata:
        // the receiver shows "Dolby Audio"/PCM, never Atmos. DOUBLE-gated so the fleet default is EXACTLY
        // today's decode path: the user's explicit Passthrough pick AND the tvosSpdif defaults/RemoteConfig
        // flag, on a route that can take a bitstream (never built-in speakers / AirPlay / Bluetooth), and
        // never for the muted hero-preview instance. When armed, the AO list is pinned to avfoundation ALONE:
        // the #78/#101 freeze was audiounit + spdif, and that pair must never re-arise via AO fallback. If
        // the avfoundation AO refuses the compressed format, mpv falls back to decoding the same track to
        // PCM (the documented spdif fallback; also asserted by AudioOutputMode.detail), i.e. the worst case
        // is exactly today's behavior.
        if !startMuted, outputPortType == .HDMI,
           soundMode == .passthrough, AudioOutputMode.tvosSpdifExperimentEnabled,
           !PlayerSoundRequest.custom(PlaybackSettings.parsedCustomMpvOptions.map { $0.key }) {
            pinnedBitstreamOutput = mpv_set_option_string(mpv, "ao", "avfoundation") >= 0
            if pinnedBitstreamOutput, !soundCodecs.isEmpty {
                checkError(mpv_set_option_string(mpv, "audio-spdif", soundCodecs))
            }
        }
        #endif
        // AO-open failure handling, route-aware. On a stereo-only route (TV built-in / AirPlay) the
        // failure mode is the user being stranded silent or the file freezing, so allow the null AO:
        // playback keeps running (video continues) instead of wedging, the graceful fallback for #78.
        // #78 SAFETY NET: tvOS always outputs over HDMI to a TV / AVR, and the reported Atmos failure is
        // the audiounit AO failing to open the negotiated layout -> silent + frozen. Allow the null AO on
        // every tvOS route too, so a failed open degrades to no-audio-but-video-keeps-playing instead of a
        // dead player. This is the lowest-risk mitigation; it does not change a route where the AO opens
        // fine (working 5.1 / stereo keep their audio). iOS/macOS keep `no` on a real external route so a
        // soundbar mis-negotiation still surfaces as a diagnosable log rather than silently dropping audio.
        // #78: do NOT blanket-null on tvOS. With the route rate now FORCED (sampleRatePolicy), the AO opens on
        // the Atmos/eARC route; the null AO is reserved for routes that genuinely can't open (built-in speakers
        // / AirPlay, caught by routeIsStereoOnly). Keeping "no" on the HDMI path lets a residual open failure
        // surface in the log instead of silently dropping to no-audio (the exact #78 failure mode).
        let fallbackToNull = routeIsStereoOnly ? "yes" : "no"
        checkError(mpv_set_option_string(mpv, "audio-fallback-to-null", fallbackToNull))
        // THE soundbar fix: resample to the route's actual rate so a rate mismatch over a fixed-rate
        // HDMI-ARC link can't drop to silence (mpv's audiounit AO does not resample to the route).
        if let rate = sampleRatePolicy {
            checkError(mpv_set_option_string(mpv, "audio-samplerate", String(rate)))
        }
        appliedAudioPolicy = (channelPolicy, sampleRatePolicy ?? 0)   // baseline so reapply only fires on a real change
        mpvLog.log("audio-channels = \(self.channelPolicy, privacy: .public), audio-samplerate = \(self.sampleRatePolicy.map(String.init) ?? "content", privacy: .public) (route \(self.outputChannels) ch @ \(Int(self.outputSampleRate)) Hz)")
        #elseif os(macOS)
        // Desktop mpv's CoreAudio output owns route, sample-rate, and multichannel negotiation. The
        // one safe persisted override is Stereo, which must be installed before `mpv_initialize` so
        // a saved compatibility choice survives relaunch. All other modes retain CoreAudio/mpv's
        // normal automatic route and do not make an app-side SPDIF request at startup.
        if AudioOutputMode.current == .stereo {
            checkError(mpv_set_option_string(mpv, "audio-channels", "stereo"))
        }
        // CoreAudio first with AVFoundation as the only, explicit fallback (no autoprobe tail). Same
        // order as mpv's autoprobe, so this does not change which output opens; it keeps the fallback
        // from being silent. A CoreAudio failure is logged by the ao=error log admission and the
        // negotiated-audio poll names the fallback in use. Upstream's AVFoundation feed spin (a field
        // CPU report: 96% over 93 s) is fixed in libmpv by scripts/mpv-avfoundation-feed-backoff.patch.
        // A power-user `ao` custom option applied below still wins.
        if let drivers = MPVOutputPolicy.audioOutputDrivers(platform: .macOS) {
            checkError(mpv_set_option_string(mpv, "ao", drivers))
        }
        #endif

        // Video upscaling / quality preset (Performance / Standard / High Quality / Anime4K). Applied as a
        // baseline BEFORE the power-user customMpvOptions below, so a custom snippet still wins. Standard is
        // a no-op (keeps libplacebo's sharp defaults). Takes effect on the next played file, like customMpvOptions.
        // The source size is unknown here (0x0), so this is the preset table itself; macOS High Quality
        // re-evaluates it per decoded size in updateVideoScalingForCurrentSource.
        let upscaling = PlaybackSettings.videoUpscaling
        let customOptionKeys = PlaybackSettings.parsedCustomMpvOptions.map { $0.key }
        let scalingBaseline = MPVOutputPolicy.videoScalingOptions(
            preset: upscaling, platform: .current, videoWidth: 0, videoHeight: 0,
            customOptionKeys: customOptionKeys
        )
        for (key, value) in scalingBaseline {
            let err = mpv_set_option_string(mpv, key, value)
            if err < 0 {
                mpvLog.error("upscaling option rejected: \(key, privacy: .public)=\(value, privacy: .public) (\(String(cString: mpv_error_string(err)), privacy: .public))")
            }
        }
        appliedVideoUpscaling = upscaling
        appliedVideoScalingOptions = scalingBaseline
        appliedCustomOptionKeys = customOptionKeys
        // Broadcast and disc video shows combed edges without this. mpv decides per decoded frame, so
        // progressive video keeps its direct path to the renderer.
        if let deinterlace = MPVOutputPolicy.deinterlaceMode(customOptionKeys: customOptionKeys) {
            let err = mpv_set_option_string(mpv, "deinterlace", deinterlace)
            if err < 0 {
                mpvLog.error("deinterlace rejected: \(String(cString: mpv_error_string(err)), privacy: .public)")
            }
        }
        // Anime4K preset: the scaler prerequisites above came from mpvOptions; the glsl-shaders chain
        // itself is a list of bundle paths only knowable at runtime, so set it here. Resolved + joined
        // by anime4kShaderPaths; an empty result (preset not anime4k, or a missing/incomplete bundle)
        // leaves glsl-shaders untouched so the player still runs with the baseline scalers.
        if let shaderList = anime4kShaderPaths(for: upscaling) {
            let err = mpv_set_option_string(mpv, "glsl-shaders", shaderList)
            if err < 0 {
                mpvLog.error("glsl-shaders rejected: \(String(cString: mpv_error_string(err)), privacy: .public)")
            } else {
                mpvLog.log("glsl-shaders set for Anime4K preset")
            }
        }
        mpvLog.log("video upscaling preset = \(upscaling.rawValue, privacy: .public)")

        // Power-user rendering/audio options retain their existing precedence. Trust/config/script
        // channels are app-owned: do not let a custom option load a later policy or a custom CA.
        // Malformed or reserved options are skipped; the mandatory policy below still must succeed.
        appliedCustomAudioOutput = nil
        for (key, value) in PlaybackSettings.parsedCustomMpvOptions {
            guard MPVTLSOptions.allowsCustomOption(key, value: value) else {
                mpvLog.error("custom mpv option reserved by TLS policy: \(key, privacy: .public)")
                continue
            }
            let err = mpv_set_option_string(mpv, key, value)
            if err < 0 {
                mpvLog.error("custom mpv option rejected: \(key, privacy: .public)=\(value, privacy: .public) (\(String(cString: mpv_error_string(err)), privacy: .public))")
            } else {
                mpvLog.log("custom mpv option applied: \(key, privacy: .public)=\(value, privacy: .public)")
                if key == "ao" { appliedCustomAudioOutput = value }
            }
        }

        guard applyRequiredTLSPolicy() else { return }

        // Clamp after custom options and before mpv_initialize. A rejected cap must not
        // start the item at the engine default while the UI is still waiting for a frame.
        if !startMuted {
            volumeWriteFailed = false
            let requested = PlaybackSettings.parsedCustomMpvOptions.last { $0.key == "volume" }
                .flatMap { Double($0.value) } ?? openingSound.level
            let initial = openingSound.preferences.volume(min(openingSound.level, requested))
            guard mpv_set_option_string(mpv, "volume", String(initial)) >= 0,
                  !openingSound.muted || mpv_set_option_string(mpv, "mute", "yes") >= 0 else {
                initializationFailure.fail(String(localized: "Couldn’t apply the player volume limit."))
                let failedContext = mpv
                mpv = nil
                mpv_terminate_destroy(failedContext)
                return
            }
        }

        // A viewer mute permanently excludes the audio leg. A temporarily unavailable
        // session instead keeps the authorized leg attached behind a verified mute.
        if startMuted {
            if previewAudio {
                previewSound = TrailerPreviewAudio(options: PlaybackSettings.parsedCustomMpvOptions)
                previewAudio = previewSound.permitted && !FullscreenPlaybackGate.shared.playerActive
                    && mpv_set_option_string(mpv, "mute", "yes") >= 0
                #if canImport(UIKit)
                if UIApplication.shared.applicationState != .active { previewAudio = false }
                if previewAudio {
                    reportPreviewAudio(restorePreviewSession(initial: true) ? .prepared : .sessionPending)
                }
                #else
                if previewAudio { reportPreviewAudio(.prepared) }
                #endif
            }
            if !previewAudio {
                reportPreviewAudio(previewSound.permitted ? .disabled : .customMute)
                playAudioSidecarURL = nil
                let disabledAudio = mpv_set_option_string(mpv, "aid", "no")
                guard disabledAudio >= 0 else {
                    checkError(disabledAudio)
                    initializationFailure.fail("The silent preview could not disable audio.")
                    let failedContext = mpv
                    mpv = nil
                    mpv_terminate_destroy(failedContext)
                    return
                }
            }
        }
        let initializationStatus = mpv_initialize(mpv)
        guard initializationStatus >= 0 else {
            checkError(initializationStatus)
            initializationFailure.fail("VortX Player could not initialize its playback engine. Try another player or reopen playback.")
            // No wakeup observer or media load has been installed yet. Retire the failed context
            // before publishing an error; never carry a partially initialized handle into loadFile.
            let failedContext = mpv
            mpv = nil
            mpv_terminate_destroy(failedContext)
            return
        }

        mpv_observe_property(mpv, 0, MPVProperty.videoParamsSigPeak, MPV_FORMAT_DOUBLE)
        // Also observe the transfer characteristic (gamma): HLG content can sit at sig-peak ~1.0, so the
        // sig-peak observer alone never flips it to HDR. A late gamma settle (pq/hlg arriving after the
        // first sig-peak event on an in-place switch) re-drives the dynamic-range apply.
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsGamma, MPV_FORMAT_STRING)
        #if os(tvOS)
        // Sparse counter/cue events feed one lock-backed aggregate. `sub-start` is numeric,
        // so repeated property notifications can be deduplicated without reading subtitle text.
        mpv_observe_property(mpv, 0, MPVProperty.frameDropCount, MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, MPVProperty.decoderFrameDropCount, MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, MPVProperty.subtitleStart, MPV_FORMAT_DOUBLE)
        #endif
        mpv_observe_property(mpv, 0, MPVProperty.pausedForCache, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.timePos, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.duration, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.seekable, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.demuxerCacheTime, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.pause, MPV_FORMAT_FLAG)
        // keep-open holds an armed file at its end without END_FILE; eof-reached is then its end of file.
        mpv_observe_property(mpv, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.trackList, MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "vortx-owned-subtitle-state", MPV_FORMAT_NONE)
        // mpv gets a retained relay holding a WEAK controller reference, never the controller
        // itself: an unretained `self` was a use-after-free if the wakeup fired (on mpv's
        // internal thread) while the controller was mid-dealloc.
        let context = MPVNativeHandle(handle: mpv, queue: queue)
        native.update { $0.context = context }
        let relay = WakeupRelay(self, context: context,
            coalescesPreviewWakeups: startMuted && (loopPlayback || previewAudio))
        context.install(relay)

        setupNotification()
    }

    /// The mpv `glsl-shaders` value for an Anime4K preset: the bundled shader chain resolved to absolute
    /// bundle paths, in the order Anime4K's Mode A requires, joined with mpv's list separator (`:`).
    /// Returns nil for any non-Anime4K preset (so the caller leaves glsl-shaders alone), and also nil if
    /// NONE of the shaders resolve from the bundle, so a build that somehow shipped without the resource
    /// folder degrades to the baseline scalers instead of half-applying a broken chain. Any individual
    /// shader that can't be found is logged and skipped; a partial chain still upscales.
    private func anime4kShaderPaths(for preset: VideoUpscaling) -> String? {
        let names = preset.glslShaderFileNames
        guard !names.isEmpty else { return nil }
        let paths: [String] = names.compactMap { name in
            // The folder reference lands the files under a `shaders/` subdirectory of the bundle; fall
            // back to the bundle root in case a future build lays them out flat (mirrors the fonts dir
            // handling above).
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            if let url = Bundle.main.url(forResource: stem, withExtension: ext, subdirectory: "shaders") {
                return url.path
            }
            if let url = Bundle.main.url(forResource: stem, withExtension: ext) {
                return url.path
            }
            mpvLog.error("Anime4K shader missing from bundle: \(name, privacy: .public)")
            return nil
        }
        guard !paths.isEmpty else { return nil }
        // mpv parses glsl-shaders as a `:`-separated list and treats `\` as the escape char, so a bundle
        // path containing either (e.g. an app folder with a literal ':' is rare but legal) must be escaped
        // or mpv would split the path. Escape '\' first, then ':'.
        let escaped = paths.map { $0.replacingOccurrences(of: "\\", with: "\\\\")
                                     .replacingOccurrences(of: ":", with: "\\:") }
        return escaped.joined(separator: ":")
    }

    public func setupNotification() {
        // App-lifecycle + audio-route observers are iOS/tvOS only (UIApplication notifications and
        // AVAudioSession both exist there). On macOS mpv's coreaudio AO handles routing and the app
        // is a window, so there is nothing to observe here.
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(enterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        // The output route can change AFTER the channel policy was chosen: a receiver powers on,
        // an eARC handshake finishes, the user swaps to a different output. mpv's AO stays
        // negotiated against the old route, which can strand audio on a layout the new endpoint
        // can't play. Re-evaluate the channel count and reapply the policy on any route change.
        if !startMuted {
            NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        }
        #endif
    }

    #if canImport(UIKit)
    var continuitySource: URL? { seekEOFReloadSource?.url }
    private(set) var replacedMediaForAudio = false
    private var backgroundPreview: PlayerLoadToken?

    @objc public func enterBackground() {
        guard mpv != nil else { return }
        backgroundPreview = startMuted && !getFlag(MPVProperty.pause) ? activeLoadToken : nil
        // The full-screen owner alone knows about viewer intent, PiP and permission changes.
        if !ApplePlaybackLifecycle.shared.manages(self) {
            pause()
        }
        // Clamp the read-ahead NOW rather than after the 60s grace. The grace exists for a FOREGROUND pause,
        // where the viewer may resume at any second and a refill would be visible; a backgrounded pause has no
        // picture to buffer for, and the timer could not fire there anyway: `pausedStateChanged` arms it on the
        // main queue, main-queue timers do not run while the process is suspended, and the overdue work item
        // then bails on its own `pause` guard once foregrounding has already resumed playback. So the clamp
        // written for exactly this case never applied to it.
        // Guarded by applyPausedCacheClamp's own `pause` read, which is what makes the iOS background-AUDIO
        // case fail open: with keepPlayingInBackground on and audio still playing we are NOT paused, the
        // demuxer is still feeding the AO, and clamping would starve it. Only a title actually paused at
        // background time (every tvOS background, and iOS either without the keep-alive or paused by the
        // viewer) is clamped.
        pausedCacheClampWork?.cancel(); pausedCacheClampWork = nil
        applyPausedCacheClamp(reason: "backgrounded while paused")
        holdPausedFrame()
        // `vid` is toggled at RUNTIME here, so it must go through the PROPERTY setter: mpv_set_option_string
        // is a silent no-op after mpv_initialize (see applyChannelPolicy), so the option-string form left the
        // background "drop video decode" doing nothing.
        checkError(mpv_set_property_string(mpv, "vid", "no"))
    }

    /// Keep the frame the viewer paused on. With the picture off mpv reports how far it decoded the audio,
    /// which was four seconds ahead on an Apple TV and became both the trim's seek target and the saved
    /// position. The trim's exact seek prevents that when it is issued while the picture still owns the
    /// position, and the frame then stays put until playback resumes. A buffer that is already small is
    /// not trimmed and needs the seek on its own.
    private func holdPausedFrame() {
        guard !pausedCacheClamped, cacheFlushFlight.current == nil, !startMuted, !configuredLiveMode,
              getFlag(MPVProperty.pause) else { return }
        _ = flushDemuxerCachePreservingPosition(reason: .pausedCacheClamp)
    }

    @objc public func enterForeground() {
        guard mpv != nil else { return }
        checkError(mpv_set_property_string(mpv, "vid", "auto"))
        applyVideoSize { self.setString($0, $1) }
        defer { backgroundPreview = nil }
        if startMuted, let backgroundPreview, backgroundPreview == activeLoadToken,
           !FullscreenPlaybackGate.shared.playerActive { play() }
    }

    func restorePlaybackAudio() {
        guard !startMuted, mpv != nil, activeLoadToken != nil, nativeMediaAdmission?() != false,
              !requestedPauseIntent, replayAudioMuted == false, getDouble("volume") > 0 else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            applyChannelPolicy()
        } catch {
            mpvLog.error("Could not restore the active playback audio session")
        }
    }

    /// The (channels, sampleRate) last pushed to mpv, so a route-change storm does not reinit the
    /// AO repeatedly. An eARC handshake emits several routeChange events in a row; reinitialising on
    /// each (and mpv's own setActive can itself emit one) risks dropouts or a feedback loop, so we
    /// only reapply when the resolved policy actually changes.
    private var appliedAudioPolicy: (String, Int)?

    /// Re-read the active route and reapply mpv's downmix + sample-rate policy when it changed. Safe
    /// mid-playback: setting these as PROPERTIES (via setString, mpv_set_property_string) reinits the
    /// AO against the new route. `mpv_set_option_string` is only valid before `mpv_initialize` (a
    /// silent no-op after), which is why the reapply path uses setString. Handles a receiver
    /// powering on or an HDMI-ARC/eARC handshake settling after the AO was first opened.
    private func applyChannelPolicy(force: Bool = false) {
        guard !startMuted, mpv != nil else { return }
        refreshAudioSessionPolicy()
        refreshBitstreamPolicy()
        let next = (channelPolicy, sampleRatePolicy ?? 0)
        if !force, let applied = appliedAudioPolicy, applied == next { return }   // no real change: don't churn the AO
        appliedAudioPolicy = next
        setString("audio-channels", next.0)
        setString("audio-samplerate", String(next.1))
        mpvLog.log("audio reapplied: channels=\(next.0, privacy: .public) samplerate=\(next.1 > 0 ? String(next.1) : "content", privacy: .public) (route \(self.outputChannels) ch @ \(Int(self.outputSampleRate)) Hz)")
    }

    // The system posts route changes on a secondary thread, and NotificationCenter calls this selector there.
    // This controller is main-actor isolated, so the selector is nonisolated: a main-actor @objc thunk would
    // trap on that thread before this body ran. `startMuted` is lock-backed and nonisolated.
    @objc private nonisolated func audioRouteChanged(_ note: Notification) {
        guard !startMuted else { return }
        // Hop to the main actor: we touch the mpv handle. (mpv option-set is thread-safe, but keep the
        // AVAudioSession read + log ordering deterministic.)
        DispatchQueue.main.async { [weak self] () -> Void in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard ApplePlaybackLifecycle.shared.manages(self) else { return }
                self.applyChannelPolicy()
            }
        }
    }
    #endif   // canImport(UIKit): audio-session + lifecycle observers are iOS/tvOS only

    private func retirePendingTrailerPreparation(invalidateNativeLease: Bool = false) {
        trailerPreparationGeneration &+= 1
        trailerPreparationTask?.cancel()
        trailerPreparationTask = nil
        guard invalidateNativeLease, let owner = trailerProxyOwnerID else { return }
        // Teardown releases only this controller's ownership. A second
        // controller may still be using the shared native listener.
        VXTrailerProxy.shared.release(owner: owner)
        trailerProxyOwnerID = nil
    }

    private static func needsTrailerProxy(video: URL, audio: URL?) -> Bool {
        (video.host?.contains("googlevideo") == true && !YouTubeDirectResolver.isManifestURL(video))
            || audio?.host?.contains("googlevideo") == true
    }

    /// Backgrounding invalidates the listener even if its controller survives.
    /// Rebind before a retry mutates the UI. Never replace a file after a synchronous
    /// caller already rejected its not-yet-admitted token.
    func deferTrailerRetryIfNeeded(video: URL, audio: URL?,
                                    completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard Self.needsTrailerProxy(video: video, audio: audio) else { return false }
        guard let owner = ensureTrailerProxyOwnerID() else { completion(false); return true }
        guard !VXTrailerProxy.shared.isReady(for: owner) else { return false }
        retirePendingTrailerPreparation()
        let generation = trailerPreparationGeneration
        let token = activeLoadToken
        trailerPreparationTask = Task { @MainActor [weak self] in
            _ = await VXTrailerProxy.shared.prepare(video: video, audio: audio, owner: owner)
            guard let self, !Task.isCancelled, self.trailerPreparationGeneration == generation,
                  self.activeLoadToken == token else { return }
            self.trailerPreparationTask = nil
            completion(VXTrailerProxy.shared.isReady(for: owner))
        }
        return true
    }

    private func ensureTrailerProxyOwnerID() -> UInt64? {
        if let trailerProxyOwnerID { return trailerProxyOwnerID }
        guard let owner = VXTrailerProxy.shared.registerOwner() else { return nil }
        trailerProxyOwnerID = owner
        return owner
    }

    func invalidateLoadToken() {
        native.retireContributionLoad()
        retireSubtitleAlignment()
        #if os(tvOS)
        if displayHold.invalidate() == false { restoreDisplayPlayOnLoad = true }
        #endif
        #if os(iOS)
        setPictureZoom(1)
        #endif
        #if os(macOS)
        resetMacVolumeBoost()
        #endif
        resetSubtitleTimingSeam()
        retirePendingTrailerPreparation(invalidateNativeLease: true)
        finishCacheFlushFlight(cacheFlushFlight.reset())
        seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
        seekEOFRecovery.reset()
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        loadProvenance.invalidate()
        seekSettlement.reset(owner: nil)
        native.update { $0.initialPosition.begin(owner: nil) }
        nativeSeekDiagnostics.reset(owner: nil)
        previewSeekStorm.reset(owner: nil)
        latestAcceptedAbsoluteSeek = nil
        initializationFailure.invalidateLoad()
        freshOrigin.supersede()
        requestedFreshOrigin = nil
        requestedFreshOriginGeneration &+= 1
    }

    private nonisolated func callbackLoadToken(requiresLoadedFile: Bool = false) -> PlayerLoadToken? {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return loadProvenance.callbackToken(requiresLoadedFile: requiresLoadedFile)
    }

    private nonisolated func bindStartFile(entryID: Int64) {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        loadProvenance.bindStart(entryID: entryID)
    }

    private nonisolated func markActiveFileLoaded() {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        loadProvenance.markFileLoaded()
    }

    /// `[player] start-file`: mpv began opening the entry, and how long after its loadfile.
    private nonisolated func narrateStartFile(entryID: Int64) {
        guard narratesLoadDiagnostics else { return }
        let token = loadToken(forEntryID: entryID)
        let issue = native.read { $0.loadfileIssue }
        let since = issue.flatMap { issue in
            issue.entryID == entryID
                ? PlayerLoadDiagnostics.elapsedMs(fromNs: issue.uptimeNs, toNs: DispatchTime.now().uptimeNanoseconds)
                : nil
        }
        if let token { BingeHandoff.recorder.mark(.startFile, owner: token) }
        DiagnosticsLog.log("player", PlayerLoadDiagnostics.startFileLine(
            token: token?.diagnosticLabel, entryID: entryID, sinceLoadfileMs: since))
    }

    /// `[player] open stats` at FILE_LOADED: the demuxer mpv chose, the time from loadfile, and how many
    /// byte-level seeks the open needed (each one is a new HTTP range request on a remote file).
    private nonisolated func narrateOpenStats(loadToken: PlayerLoadToken, handle: OpaquePointer) {
        guard narratesLoadDiagnostics else { return }
        let issue = native.read { $0.loadfileIssue }
        let openMs = issue.flatMap { issue in
            issue.token == loadToken
                ? PlayerLoadDiagnostics.elapsedMs(fromNs: issue.uptimeNs, toNs: DispatchTime.now().uptimeNanoseconds)
                : nil
        }
        if let verdict = native.read({ $0.prefetchVerdict }), verdict.token == loadToken {
            native.update { $0.prefetchVerdict = nil }
            let label = BingePrefetchLabel.label(verdict.outcome, openMs: openMs)
            BingeHandoff.recorder.notePrefetch(label, owner: loadToken)
            DiagnosticsLog.log("binge", "prefetch verdict token=\(loadToken.diagnosticLabel) prefetch=\(label.rawValue) "
                + "open=\(openMs.map(String.init) ?? "-")ms")
        }
        BingeHandoff.recorder.mark(.loaded, owner: loadToken)
        let byteSeeks = MPVDemuxerCacheSnapshot.read(from: handle).integer("debug-byte-level-seeks")
        DiagnosticsLog.log("player", PlayerLoadDiagnostics.openStatsLine(
            token: loadToken.diagnosticLabel, fileFormat: self.getString("file-format", handle: handle),
            openMs: openMs, byteSeeks: byteSeeks))
    }

    private nonisolated func loadToken(forEntryID entryID: Int64) -> PlayerLoadToken? {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return loadProvenance.token(forEntryID: entryID)
    }

    private nonisolated func propagateRedirect(_ event: mpv_event_end_file) {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        loadProvenance.propagateRedirect(
            from: event.playlist_entry_id,
            firstInsertedID: event.playlist_insert_id,
            count: Int(event.playlist_insert_num_entries)
        )
    }

    /// Tear mpv down safely when the player closes. Clearing the wakeup callback first
    /// prevents it from firing into a deallocated controller (the crash on close), and
    /// destruction is serialized onto the event queue so it can't race `readEvents`.
    func stop() {
        multipartPlayback?.close()
        multipartPlayback = nil
        sessionAudioPreset = PlayerSessionAudioPresetState()
        seekEOFTerminalPark.reset()
        loadTokenLock.lock()
        initializationFailure.stop()
        loadTokenLock.unlock()
        #if os(tvOS)
        stopFramePresentationDiagnostics()
        restoreFramePresentationCscale()
        #endif
        invalidateLoadToken()
        resetBingePrefetch()
        NotificationCenter.default.removeObserver(self)
        pausedCacheClampWork?.cancel(); pausedCacheClampWork = nil
        cacheReadaheadRampGeneration &+= 1
#if os(tvOS)
        cancelSeekRefillWatchdog()   // no pending reseek may fire after teardown
        // Ambient hero previews (#44, startMuted) never requested a mode, and their teardown runs on
        // every hero change while scrolling (and right as full-screen playback starts), so a preview
        // reset here cleared the MAIN player's criteria and wiped the request ledger: one more HDMI
        // renegotiation per scroll step. Only non-preview instances reset the panel.
        if !startMuted {
            HDRDisplayMode.releaseDisplay(for: self, in: viewIfLoaded?.window)
        }
#endif
        appliedDynamicRange = nil
        // Retire the main-actor alias synchronously, then detach this exact native owner.
        // Every queued worker retains that owner and its borrow refuses retirement.
        guard mpv != nil else { return }
        mpv = nil
        let context = native.takeContext()
        let surface = isFullPlayerPresentation || probeChannel.description == "player" ? "player" : "ambient"
        DiagnosticsLog.log("mpv", "stop-requested surface=\(surface)")
        context?.retire(sendQuit: true, surface: surface)
    }

    /// Exceptional active owned-ticket error only. The original context identity is checked
    /// before using the existing stop path; an old retirement can never stop a successor player.
    fileprivate func stopOriginalSubtitleContext(_ original: MPVNativeHandle) -> Bool {
        if nativeContext === original { stop() }
        return original.joinProperRetirement()
    }

    deinit {
        retireSubtitleAlignment()
        // No actor-isolated pointer/queue access from deinit. The checked state detaches
        // once; the native owner closes wakeups and destroys only on its serial queue.
        native.takeContext()?.retire(sendQuit: false)
    }

    private func finishCacheFlushFlight(
        _ flight: CacheFlushFlight<PlayerLoadToken>?,
        sampleLiveState: Bool = true
    ) {
        guard let flight else { return }
        loadTokenLock.lock()
        if cacheReanchorEventWitness?.id == flight.id { cacheReanchorEventWitness = nil }
        loadTokenLock.unlock()
        // Restore before replacement/explicit-seek ownership changes. An old callback must never
        // write its option snapshot into a newer source or flight.
        if let handle = mpv, activeLoadToken == flight.owner,
           cacheFlushFlight.current == nil {
            let status = mpv_set_property_string(handle, "demuxer-seekable-cache", flight.originalSeekableCache)
            if status < 0 { mpvLog.error("cache seek option restoration failed status=\(status)") }
        }
        #if canImport(UIKit)
        let bufferedAheadReceipt: String
        let pausedForCacheReceipt: String
        if sampleLiveState {
            bufferedAheadReceipt = cacheFlushSampleReceipt("demuxer-cache-duration")
            pausedForCacheReceipt = diagnosticFlag("paused-for-cache")
                .map { $0 ? "true" : "false" } ?? "unknown"
        } else {
            bufferedAheadReceipt = "unknown"
            pausedForCacheReceipt = "unknown"
        }
        DiagnosticsLog.log(
            "player",
            "internal-cache-flush-end operation=low-level-reanchor flightId=\(flight.id) reason=\(flight.reason.rawValue) target=\(flight.targetArgument) bufferedAhead=\(bufferedAheadReceipt) pausedForCache=\(pausedForCacheReceipt) loadToken=\(flight.owner.hashValue) coalesced=\(flight.coalescedCount) elapsed=\(cacheFlushElapsedReceipt(startUptime: flight.startUptime)) outcome=\(flight.result.rawValue)"
        )
        #else
        _ = flight
        _ = sampleLiveState
        #endif
    }

    /// The app's immutable setup User-Agent, also restored when a source omits its own identity.
    /// A lazy native-property read can capture the FIRST source's custom UA on a later default load.
    private let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    func configureResumeOrigin(seconds: Double) {
        nextEditionOrigin = seconds
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        requestedFreshOrigin = seconds
        requestedFreshOriginGeneration &+= 1
    }

    /// One-shot request for the next load attempt: open AT this source-time origin through mpv's own per-file
    /// `start` option instead of opening at zero and seeking once the first frame rendered (a second cold
    /// seek measured at ~4 s on a resumed 4K start). Opt-in: only the iOS/macOS player's launch surface sets
    /// it, so every other load (tvOS, previews, trailers, in-place switches) keeps its existing origin path.
    private var requestedLoadStartOrigin: Double?
    /// A one-shot hint for automatic episode handoff. Track confirmation still belongs to the player.
    var nextEpisodeAudioLanguage: String?
    /// The accepted load that consumed a start origin, so `ownsLoadResumeOrigin` answers for exactly it.
    private var loadStartOrigin: (owner: PlayerLoadToken, seconds: Double)?

    func configureLoadStartOrigin(seconds: Double) {
        requestedLoadStartOrigin = seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// One-shot request for the next load: the URL it opens is a prepared final media URL resolved from this
    /// add-on link (`PreparedTransportPolicy`). Its issued line then says kind=final, and its seek-EOF reopen
    /// opens the add-on link, which mints a fresh final URL if the prepared one has expired by then.
    private var requestedFinalTransportOrigin: URL?

    func configureFinalTransport(addonURL: URL) {
        requestedFinalTransportOrigin = addonURL
    }

    // MARK: - Binge prefetch handoff (BingePrefetchHandoff.swift)

    private var bingePrefetchCommands: MPVPrefetchCommandSink? {
        mpv.map { MPVPrefetchCommands(handle: $0) }
    }

    /// The playing load could arm now (nothing armed, its one arm not spent). A cheap check for every tick.
    var bingePrefetchCanArm: Bool {
        guard mpv != nil, !startMuted, let owner = activeLoadToken else { return false }
        return bingePrefetch.canArm(owner: owner)
    }

    /// The URL a same-URL replace would still adopt: the armed one, or one whose prefetch a disarm orphaned.
    var bingePrefetchReusableURL: URL? {
        (bingePrefetch.armed?.url ?? bingePrefetch.prefetchedURL).flatMap(URL.init(string:))
    }

    /// Appends the next episode's `url` for mpv to prefetch while the playing file ends, and keeps that file
    /// open at its end so the app's own replace, not mpv, starts the next episode. Once per load; the caller
    /// has already applied the arm gate. Refused when `headers` would send another request identity than the
    /// one the prefetch opens with.
    @discardableResult
    func armBingePrefetch(url: URL, headers: [String: String]?) -> Bool {
        guard mpv != nil, !startMuted, narratesLoadDiagnostics, let applied = appliedRequestIdentity,
              let owner = callbackLoadToken(requiresLoadedFile: true), owner == activeLoadToken else { return false }
        let matches = PlayerMediaRequestIdentity.identity(for: headers) == applied
        guard let sink = bingePrefetchCommands else { return false }
        let outcome = bingePrefetch.arm(owner: owner, url: url.absoluteString, requestIdentityMatches: matches,
                                        diskCacheArmed: diskCacheOnDiskArmed, sink: sink)
        let target = "url=\(VXProbeRedaction.token("url", url.absoluteString))"
        switch outcome {
        case .armed(let entryID):
            bingePrefetchCacheSampledAt = 0
            DiagnosticsLog.log("binge", "prefetch armed token=\(owner.diagnosticLabel) entry=\(entryID) \(target)")
            return true
        case .refused(let reason):
            if reason != "armed" && reason != "once" && bingePrefetchRefusalLogged != owner {
                bingePrefetchRefusalLogged = owner
                DiagnosticsLog.log("binge", "prefetch refused token=\(owner.diagnosticLabel) reason=\(reason) \(target)")
            }
            return false
        }
    }

    /// A non-advance end of the arm (still watching, credits, sleep, exit, error). `owner` nil disarms any load.
    func disarmBingePrefetch(owner: PlayerLoadToken?, reason: String) {
        guard let sink = bingePrefetchCommands, bingePrefetch.disarm(owner: owner, sink: sink) else { return }
        DiagnosticsLog.log("binge", "prefetch disarmed reason=\(reason) bounded=\(bingePrefetch.prefetchedURL != nil ? "Y" : "N")")
    }

    /// Called after every accepted replace, right after the loadfile command.
    private func completeBingePrefetchReplace(url: String, owner: PlayerLoadToken) {
        guard let sink = bingePrefetchCommands else { return }
        let outcome = bingePrefetch.completeReplace(url: url, sink: sink)
        bingePrefetchCacheSampledAt = 0
        native.update { $0.prefetchVerdict = outcome == .notArmed ? nil : MPVPrefetchVerdict(token: owner, outcome: outcome) }
        guard outcome != .notArmed else { return }
        DiagnosticsLog.log("binge", "prefetch replace token=\(owner.diagnosticLabel) outcome=\(outcome)")
    }

    /// The core is gone, and every started prefetch with it.
    private func resetBingePrefetch() {
        bingePrefetch.reset()
        requestedDemuxerMaxBytes = nil
        native.update { $0.prefetchVerdict = nil }
    }

    /// An eof-reached change (`flag` is mpv's raw value). For the kept-open armed load this is its only end:
    /// mpv sends no END_FILE for it. If the end cannot be accepted here, the arm is dropped so mpv's own
    /// END_FILE takes over instead of the file staying parked at its end.
    private func synthesizeKeptOpenEOF(owner: PlayerLoadToken, flag: Int32?, seekEvidence: MPVSeekSettlementEvidence?) {
        let end = bingeEOFDedupe.keptOpenEnd(flag: flag, keptOpenOwner: bingePrefetch.armed?.owner, owner: owner,
                                             activeOwner: mpv == nil ? nil : activeLoadToken) {
            acceptsCurrentTerminalSeekEvent(seekEvidence, owner: owner)
        }
        switch end {
        case .ignore:
            return
        case .disarm:
            disarmBingePrefetch(owner: owner, reason: "eof-unaccepted")
        case .end:
            DiagnosticsLog.log("binge", "prefetch kept-open end token=\(owner.diagnosticLabel)")
            handleEndFileEOF(loadToken: owner, seekEvidence: seekEvidence)
        }
    }

    private func claimEndOfFile(_ owner: PlayerLoadToken) -> Bool {
        bingeEOFDedupe.claim(owner)
    }

    /// MPVKeptOpenPositionPolicy: while the arm keeps this file open, mpv's own seek to its end is no position.
    private func deliversKeptOpenPosition(_ seconds: Double, evidence: MPVSeekSettlementEvidence,
                                          owner: PlayerLoadToken) -> Bool {
        guard bingePrefetch.keepsOpen(owner: owner) else { return true }
        loadTokenLock.lock()
        let command = seekSettlement.lastAcceptedCommandGeneration
        loadTokenLock.unlock()
        return MPVKeptOpenPositionPolicy.delivers(keptOpen: true, evidence: evidence, lastCommandGeneration: command,
                                                  position: seconds, duration: getDouble(MPVProperty.duration))
    }

    /// mpv started the appended entry itself (an error end, which keep-open does not hold). It is removed so
    /// nothing plays that the app did not load; the app's own error handling continues for the old load.
    private func removeUnexpectedPrefetchAdvance(entryID: Int64) {
        guard let sink = bingePrefetchCommands,
              let removed = bingePrefetch.unexpectedAdvance(startedEntryID: entryID) else { return }
        _ = sink.removePrefetchEntry(id: removed)
        _ = sink.setPrefetchOption("keep-open", "no")
        _ = sink.setPrefetchOption("prefetch-playlist", "no")
        DiagnosticsLog.log("binge", "prefetch entry started by mpv; removed entry=\(removed)")
    }

    /// At most once a second while armed: once the demuxer has read the playing file to its end, mpv starts the
    /// prefetch, and the global cap drops to the prefetch cap so the two demuxers stay bounded.
    private func observeBingePrefetchCache(owner: PlayerLoadToken) {
        guard bingePrefetch.keepsOpen(owner: owner), !bingePrefetch.capLowered, let mpv else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - bingePrefetchCacheSampledAt >= 1 else { return }
        bingePrefetchCacheSampledAt = now
        guard bingePrefetch.observeCache(owner: owner, demuxerEOF: MPVDemuxerCacheSnapshot.read(from: mpv).flag("eof")) == .lower
        else { return }
        reapplyDemuxerMaxBytes()
        DiagnosticsLog.log("binge", "prefetch started token=\(owner.diagnosticLabel) cap=\(bingePrefetch.capBytes)")
    }

    /// A seek while the cap is held: the handoff decides whether it left the cached range. If it did, the
    /// playing demuxer reads again while the started prefetch keeps reading, so the two share the cap (half
    /// each, never under the prefetch cap). The next cache sample at its end lowers it again while armed.
    private func seekLeavesPrefetchCache(target: Double) {
        guard bingePrefetch.capLowered, let mpv else { return }
        guard bingePrefetch.observeSeek(target: target, cachedStart: MPVDemuxerCacheSnapshot.read(from: mpv).double("seekable-start")) != nil
        else { return }
        reapplyDemuxerMaxBytes()
        DiagnosticsLog.log("binge", "prefetch cap shared for a seek out of cache")
    }

    /// Every runtime `demuxer-max-bytes` write. While a started prefetch can be reading, the value never exceeds
    /// its bound (memory shed, pause clamp and their restores included).
    private func writeDemuxerMaxBytes(_ requested: String) {
        requestedDemuxerMaxBytes = requested
        setString(Self.demuxerMaxBytesOption, bingePrefetch.demuxerMaxBytesValue(requested: requested))
    }

    private func reapplyDemuxerMaxBytes() {
        guard let requestedDemuxerMaxBytes else { return }
        writeDemuxerMaxBytes(requestedDemuxerMaxBytes)
    }

    func ownsLoadResumeOrigin(seconds: Double) -> Bool {
        guard let loadStartOrigin, seconds.isFinite,
              loadStartOrigin.owner == activeLoadToken else { return false }
        return abs(loadStartOrigin.seconds - seconds) < 0.001
    }

    @discardableResult
    func loadFile(
        _ url: URL,
        headers: [String: String]? = nil,
        live: Bool = false,
        audioSidecar: URL? = nil,
        reusing loadToken: PlayerLoadToken? = nil
    ) -> PlayerLoadToken {
        // Even a declined multipart request retires work for the previous load.
        native.retireContributionLoad()
        retireSubtitleAlignment()
        let episodeAudio = nextEpisodeAudioLanguage
        nextEpisodeAudioLanguage = nil
        let editionOrigin = nextEditionOrigin
        nextEditionOrigin = 0
        if url.scheme == "vortx-plex" {
            let start = requestedLoadStartOrigin ?? editionOrigin
            requestedLoadStartOrigin = nil
            return PlexMultipartPlayback.load(url, on: self, origin: start, live: live, headers: headers, sidecar: audioSidecar)
        }
        let needsTrailerProxy = Self.needsTrailerProxy(video: url, audio: audioSidecar)
        if needsTrailerProxy {
            requestedFinalTransportOrigin = nil
            retirePendingTrailerPreparation()
            let issuedToken = PlayerLoadToken()
            let generation = trailerPreparationGeneration
            guard let owner = ensureTrailerProxyOwnerID() else { return issuedToken }
            if let prepared = VXTrailerProxy.shared.prepareIfReady(video: url, audio: audioSidecar, owner: owner) {
                return loadFile(url, headers: headers, live: live, audioSidecar: audioSidecar,
                                reusing: nil, preservingSeekEOFRecovery: false,
                                preparedTrailer: prepared, preissuedToken: issuedToken)
            }
            trailerPreparationTask = Task { @MainActor [weak self] in
                let prepared = await VXTrailerProxy.shared.prepare(video: url, audio: audioSidecar, owner: owner)
                guard let self, !Task.isCancelled,
                      self.trailerPreparationGeneration == generation else { return }
                self.trailerPreparationTask = nil
                _ = self.loadFile(
                    url, headers: headers, live: live, audioSidecar: audioSidecar,
                    reusing: nil, preservingSeekEOFRecovery: false,
                    preparedTrailer: prepared, preissuedToken: issuedToken
                )
            }
            return issuedToken
        }
        retirePendingTrailerPreparation()
        // reusing remains source-compatible for callers, but ordinary
        // loads always mint a fresh provenance token. Only the private async
        // trailer continuation may pass its reserved token below.
        return loadFile(url, headers: headers, live: live, audioSidecar: audioSidecar,
                        reusing: nil, preservingSeekEOFRecovery: false,
                        preissuedToken: nil, episodeAudio: live || audioSidecar != nil ? nil : episodeAudio)
    }

    @discardableResult
    private func loadFile(
        _ url: URL,
        headers: [String: String]? = nil,
        live: Bool = false,
        audioSidecar: URL? = nil,
        reusing loadToken: PlayerLoadToken? = nil,
        preservingSeekEOFRecovery: Bool,
        preparedTrailer: VXTrailerPreparedURLs? = nil,
        preissuedToken: PlayerLoadToken? = nil,
        episodeAudio: String? = nil
    ) -> PlayerLoadToken {
        // Covers internal reloads and the asynchronous trailer continuation as well as UI loads.
        native.retireContributionLoad()
        // Even a retry/rejected replacement retires work prepared before this new load intent.
        retireSubtitleAlignment()
        // A rejected replacement cannot lend its authority to the old seek-recovery source.
        guard admitsNativeLoad(url, preserving: preservingSeekEOFRecovery) else { return PlayerLoadToken() }
        #if os(macOS)
        guard resetMacVolumeBoost() else { return PlayerLoadToken() }
        #endif
        #if os(iOS)
        setPictureZoom(1)
        #endif
        resetSubtitleTimingSeam()
        // libmpv has no exact AVPlayerItem-style ownership fence. Every load therefore mints a fresh token,
        // including internal reloads, so a queued callback can never become valid again through token reuse.
        // Ordinary and internal synchronous loads are fresh. A pre-issued
        // token is accepted only from the private async trailer preparation
        // transaction that reserved it before awaiting native readiness.
        let issuedToken = preissuedToken ?? PlayerLoadToken()
        loadTokenLock.lock()
        let requestedOrigin = requestedFreshOrigin
        let requestedOriginGeneration = requestedFreshOriginGeneration
        loadTokenLock.unlock()
        // Strictly one-shot: whether or not this attempt is accepted, a stale origin can never reach a later,
        // unrelated load. Recovery reloads and trailers never open at a start origin.
        let loadStart = live || preservingSeekEOFRecovery || preparedTrailer != nil ? nil : requestedLoadStartOrigin
        requestedLoadStartOrigin = nil
        // The same one-shot rule for a final transport hint: only the next ordinary load can carry it.
        let finalTransportOrigin = live || preservingSeekEOFRecovery || preparedTrailer != nil
            ? nil : requestedFinalTransportOrigin
        requestedFinalTransportOrigin = nil
        // Keep the prior request's provenance until `loadfile replace` succeeds. The synchronous command can
        // reject before changing mpv's playlist; eagerly invalidating here would erase the still-playing
        // request and make a caller-restored pending episode impossible to commit. START_FILE is blocked by
        // `loadTokenLock` during the command below, then success atomically retires the old request and
        // registers the new entry.
        // Teardown nils the handle; a loadFile racing close must not hand a NULL mpv to the raw
        // mpv_set_property_string calls below (the setString/command helpers self-guard, these do not).
        guard mpv != nil else {
            loadTokenLock.lock()
            let failure = initializationFailure.admit(issuedToken)
            loadTokenLock.unlock()
            if let failure {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.mpv == nil else { return }
                    self.loadTokenLock.lock()
                    let ownsFailure = self.initializationFailure.accepts(issuedToken)
                    self.loadTokenLock.unlock()
                    guard ownsFailure else { return }
                    self.playDelegate?.propertyChange(
                        propertyName: MPVProperty.endFileError, data: failure, loadToken: issuedToken
                    )
                }
            }
            return issuedToken
        }
        // Capture exact native values before any replacement mutations. If a read fails, the fresh token
        // remains unadmitted and the outgoing profile stays intact, even if that option is still writable.
        guard let priorPlaybackProfile = MPVPlaybackProfileSnapshot(
            configuredLiveMode: configuredLiveMode,
            read: { name in mpv.flatMap { MPVPlaybackProfileOption(handle: $0, name: name) } }
        ) else {
            DiagnosticsLog.log("player", "loadfile refused: playback profile snapshot unavailable")
            return issuedToken
        }
        // Header-admission transaction begins before mutating the still-owned source's state.
        // Per-stream HTTP headers (behaviorHints.proxyHeaders): some add-ons front CDNs that
        // require a specific Referer or a browser User-Agent; without them the server rejects
        // the stream ("loading failed" on sources that play fine in clients that apply them).
        // ALWAYS set all three so the previous file's headers never bleed into this one.
        var fields: [String] = []
        var userAgent = ""
        var referrer = ""
        for (name, value) in StreamRequestHeaderPolicy.sanitized(headers).sorted(by: { $0.key < $1.key }) {
            switch name.lowercased() {
            case "user-agent":         userAgent = value
            case "referer", "referrer": referrer = value
            default:                    fields.append("\(name): \(value)")
            }
        }
        let isGoogleVideo = { (u: URL?) in u?.host?.contains("googlevideo") ?? false }
        let usesGoogleVideo = isGoogleVideo(url) || isGoogleVideo(audioSidecar)
        if usesGoogleVideo {
            // Choose the final trailer headers now, not a second fallible clear after source mutation.
            // Both adaptive legs share the minting client; the registry lookup starts no request.
            fields = []
            referrer = ""
            userAgent = YouTubeDirectResolver.requiredUserAgent(for: (isGoogleVideo(url) ? url : audioSidecar) ?? url)
        }
        let headerStatus = MPVHTTPHeaderOptions.set(fields, on: mpv)
        guard headerStatus >= 0 else {
            // Refuse this replacement before loadfile: a rejected option must not admit a source
            // with the previous source's headers. Preserve the existing load's provenance.
            checkError(headerStatus)
            return issuedToken
        }
        setString("user-agent", userAgent.isEmpty ? defaultUserAgent : userAgent)
        setString("referrer", referrer)
        // The same split as above (pinned by PlayerMediaRequestIdentity's contract test); trailers never arm.
        appliedRequestIdentity = usesGoogleVideo ? nil : PlayerMediaRequestIdentity.identity(for: headers)
        finishCacheFlushFlight(cacheFlushFlight.reset())
        loggedHardwareDecoderNegotiation = false
        audioOutputReceipts = []
        // Re-arm HDR detection for THIS file. appliedDynamicRange otherwise persists from the previous
        // file, so an in-place episode / source switch left it stale and the guard SKIPPED re-applying the
        // colorspace; the new (HDR) episode then kept rendering in the previous SDR output (dull) until a
        // full replay rebuilt the player. Resetting to the nil SENTINEL (not .sdr) means the next
        // re-evaluation ALWAYS applies the new file's true range (nil != any real range), so an HDR->HDR,
        // HDR->SDR, or SDR->HDR switch all re-tag correctly. The re-evaluation no longer depends on the
        // value-coalesced sig-peak property event firing (two same-mastering-peak HDR episodes fire none):
        // MPV_EVENT_VIDEO_RECONFIG drives reapplyDynamicRange() on every new file. This was the "~2 of 3
        // auto-advanced / skipped episodes are washed out" report. (HDR is only verifiable on a real HDR
        // display, not the Simulator.)
        appliedDynamicRange = nil
        // A fresh `loadfile ... replace` re-runs mpv's track auto-selection, which clears any secondary
        // subtitle back to none. Mirror that here so an in-place episode / source switch doesn't leave the
        // dual-subtitle picker showing a stale second-language checkmark from the previous file.
        secondarySubtitleID = -1
        // `sub-visibility` is deliberately NOT written here. Off keeps the track selected and hides it, and mpv keeps
        // `sid` across `loadfile` while the track layout is unchanged, exactly as an Off `sid=no` used to survive.
        // Same-source reloads (stall recovery, retry, a foreground re-mount, the seek-EOF reopen) do not re-run the
        // subtitle decision, so a reset here would draw the hidden track. Every new-source path writes visibility
        // itself: the load decision, a restored pick, and an external `sub-add select`.
        // The URL / audio sidecar mpv actually opens. `url` and `audioSidecar` are `let` params; a googlevideo
        // trailer swaps these to their local VXTrailerProxy (127.0.0.1) equivalents below, BEFORE they are handed
        // to mpv via `args` and the `audio-files` append. Everything downstream (args, isLocalStream, the audio
        // sidecar append, the redacted log) reads these, so the swap flows through the rest of loadFile untouched.
        var playURL = preparedTrailer?.video ?? url
        var sidecar = preparedTrailer?.audio ?? audioSidecar
        var args = [playURL.absoluteString]

        args.append("replace")
        let baseOptions = AudioLanguagePolicy.mpvFileOptions(start: loadStart, episodeAudio: episodeAudio)
        let offset = live || startMuted || preparedTrailer != nil ? nil : audioDelayAtOpen?()
        if let options = PlayerAudioDelaySession.fileOptions(baseOptions, seconds: offset) {
            // mpv 0.38+ takes an insertion index before the per-file options; -1 is the documented value when
            // the action is not insert-at. Per-file options revert when this file ends.
            args.append(contentsOf: ["-1", options])
        }

        // yt-direct googlevideo streams no longer play when handed to mpv directly: googlevideo now 403s every
        // Range shape FFmpeg can send (open-ended `bytes=0-` and no-Range alike), so libmpv reports
        // `endFileError reason=loading failed` (the "Trailer unavailable" overlay) even with the correct UA.
        // The proven fix is VXTrailerProxy: a local 127.0.0.1 HTTP range-proxy that answers mpv with a clean 206
        // and fetches googlevideo in bounded <=1 MiB `&range=` windows (each a plain HTTP 200), sending the
        // InnerTube IOS-client UA upstream. So DETECT the googlevideo host here and SWAP both the video URL and
        // the audio sidecar to their proxy (127.0.0.1) equivalents BEFORE mpv opens them; the proxy falls back to
        // the raw URL (nil) if it cannot start, so playback degrades to the old direct path rather than breaking.
        // After the swap mpv talks to 127.0.0.1, which the isLocalStream read-ahead branch below already handles.
        // The UA-force is kept as a harmless fallback: it targets the raw googlevideo host and simply will not
        // match 127.0.0.1 once proxied. mpv's `user-agent` option applies to EVERY stream this load opens,
        // including the `--audio-files` sidecar. Non-googlevideo streams are untouched, so debrid/direct/torrent
        // playback keeps its own UA.
        if usesGoogleVideo {
            if isGoogleVideo(url) {
                if YouTubeDirectResolver.isManifestURL(url) {
                    // V2 HLS-master fallback: mpv opens the manifest DIRECTLY. The range-proxy cannot serve it
                    // (it needs the `clen`/`&range=` mechanics of a bare media URL, which a manifest lacks),
                    // and manifests + their segment fetches are plain GETs, so there is no Range shape to fix;
                    // only the UA force below matters. This branch never fires with the flag off (the resolver
                    // then never returns a manifest URL).
                    playURL = url
                } else {
                    playURL = preparedTrailer?.video
                        ?? VXTrailerProxy.shared.proxied(url, mime: "video/mp4")
                        ?? url
                }
            }
            if let audioSidecar, isGoogleVideo(audioSidecar) {
                sidecar = preparedTrailer?.audio
                    ?? VXTrailerProxy.shared.proxied(audioSidecar, mime: "audio/mp4")
                    ?? audioSidecar
            }
            args[0] = playURL.absoluteString
            // Trailer audio-language belt-and-suspenders: the resolver already selects the preferred-language
            // audio LEG (the load-bearing fix for multi-language trailers). This additionally tells mpv which
            // language to auto-select IF a single opened file itself exposes more than one embedded audio track
            // (a muxed multi-audio format, or a future HLS path). Set only on this googlevideo (trailer) branch,
            // so the main player's default track selection is never touched. Trailer instances only ever play
            // trailers, so it does not bleed into anything else.
            let trailerAlang = TrackPreferences.trailerAudioLanguages
            if !trailerAlang.isEmpty {
                setString("alang", trailerAlang.joined(separator: ","))
            }
            NSLog("[trailer] loadFile googlevideo: proxying via 127.0.0.1 playHost=%@ sidecar=%@ alang=%@ ua=%@",
                  playURL.host ?? "?", sidecar == nil ? "none" : (sidecar!.host ?? "?"),
                  trailerAlang.joined(separator: ","), userAgent)
        }

        // yt-direct adaptive pair: mount the external audio stream so mpv merges it with the video-only
        // file at load (`--audio-files`, applied per file at load time). ALWAYS clear first so a previous
        // trailer's sidecar never bleeds into the next stream (same hygiene as the headers above).
        // `change-list append` hands the URL to mpv as ONE argument: setting the property as a string
        // would re-parse it against the path-list separator (":"), which every https URL contains.
        command("change-list", args: ["audio-files", "clr", ""])
        // Retain the final proxy-bound leg only for the opted-in preview that owns it.
        previewSidecar = startMuted && previewAudio ? sidecar : nil
        if !startMuted || previewAudio, let sidecar {
            command("change-list", args: ["audio-files", "append", sidecar.absoluteString])
        }

        // Size the read-ahead by where the bytes come from. A torrent plays from the embedded server
        // on 127.0.0.1, which already buffers the file into its OWN disk cache, so a 512 MiB mpv
        // read-ahead just double-buffers it in RAM. Stacked on the embedded server's own memory, that
        // drove the whole process RSS up without bound during a torrent (the heartbeat caught it climb
        // 161 -> 499 MB and still rising) until tvOS jetsam-killed the app -- the "server died" with the
        // torrent still playing. So a LOCAL (torrent) stream gets a small read-ahead; a remote debrid or
        // direct CDN keeps the full buffer for network resilience. Set per file at runtime.
        // A buffered episode has a loopback address but still reads remote media.
        let isLocalStream = StreamRequestHeaderPolicy.isLocalPlaybackURL(finalTransportOrigin ?? playURL)
            // A trailer is a short clip and never needs the big remote read-ahead. A googlevideo trailer is
            // already proxied to 127.0.0.1 (small), but a worker-fallback trailer (trailer.vortx.tv, a remote
            // host) otherwise takes the full 256 MiB remote buffer and contributes to the tvOS jetsam that the
            // owner sees as "the server died". Give the trailer host the small read-ahead too.
            || (playURL.host?.contains("trailer.vortx.tv") ?? false)
            // V2 HLS-master trailer fallback: also a short clip, opened directly on its remote googlevideo
            // manifest host (never proxied), so give it the small read-ahead for the same jetsam reason.
            // Never true with the flag off (no manifest URLs exist then).
            || (isGoogleVideo(playURL) && YouTubeDirectResolver.isManifestURL(playURL))
            || DirectTrailerSource.serves(playURL)
        configureLiveMode(live)
        let readAhead: String
        if live {
            readAhead = "64MiB"
        } else if PerformanceMode.reduced {
            readAhead = isLocalStream ? "64MiB" : "96MiB"   // 2 GB Apple TV HD: keep buffers tightest
        } else {
            #if os(macOS)
            readAhead = isLocalStream ? "128MiB" : "512MiB"
            #else
            // iOS/tvOS run the streaming server IN-PROCESS and are jetsam-bound. Crucially, the node
            // server's reported RSS INCLUDES this mpv demuxer cache (same process), so a big read-ahead
            // contributes directly to the process ceiling even on DEBRID playback. tvOS uses 128 MiB
            // below; iOS keeps its existing 256 MiB baseline. The Mac keeps a larger buffer because its
            // server and swap model are different.
            #if os(tvOS)
            // The tvOS NORMAL remote read-ahead baseline, RemoteConfig-backed (default 384 MiB, raised from
            // 128). Twelve field logs proved the earlier 128 MiB starved the forward buffer into constant
            // rebuffering because a SPURIOUS advisory-warning shed kept slamming the cap down; the shed is now
            // gated on real headroom (shedForMemoryPressure), so a 384 MiB baseline is both safe and necessary
            // for smooth 4K in the biggest files. 384 stays under the ~700 MiB jetsam wall; the applied-cap
            // policy below still bounds this even with the disk-cache setting armed. Local torrents keep the
            // tight 96 MiB (jetsam-critical in-process server), and the reduced (2 GB Apple TV HD) branch is
            // untouched.
            readAhead = isLocalStream ? "96MiB" : "\(RemoteConfig.snapshot.tvosReadAheadBaseline)MiB"
            #else
            readAhead = isLocalStream ? "96MiB" : "256MiB"
            #endif
            #endif
        }
        // `demuxer-max-bytes` for a REMOTE (debrid/direct CDN) VOD stream, reconciled by CONFIRMED cache-on-disk
        // capability rather than the user's requested setting.
        //
        // WHAT demuxer-max-bytes MEANS depends on whether the on-disk cache is armed:
        //   - cache-on-disk OFF (default): it is a HARD in-memory forward-PAYLOAD cap. mpv stops reading ahead
        //     when the RAM buffer fills, so it, not `cache-secs`, is the binding forward limit. Keep the device's
        //     RAM baseline here, UNCHANGED.
        //   - cache-on-disk ON: mpv offloads forward payloads to `demuxer-cache-dir` and frees their RAM, so this
        //     cap bounds packet METADATA (~50 MB per hour of media), NOT payload. Setting it to the multi-GB disk
        //     budget (the 0.2.11 mistake) is therefore a GB METADATA budget authorizing hours of runaway
        //     read-ahead -> jetsam (that build died ~47s in, buffer ~800s / ~700MB ahead, even on a 3 GB ATV 4K).
        //     So on this path we use a MODEST metadata cap (RemoteConfig diskCacheMetadataCapMiB, baked 128 MiB),
        //     deliberately allowed BELOW the RAM baseline because metadata is cheap; the forward DEPTH is bounded
        //     in TIME by `cache-secs` at setup. That modest value is also the RAM-payload guardrail should offload
        //     silently fall back (dir not writable).
        //
        // tvOS additionally caps the armed value under its device-safe process-memory wall (384 MiB normal /
        // 96 MiB reduced) so its server and mpv, which share one jetsam-limited process, stay bounded. A LOCAL
        // torrent buffers into the embedded server's own disk cache, and live owns its tight buffers, so both are
        // excluded from the armed branch and retain readAhead.
        let diskCacheRequestedForFile = DiskCacheSetting.diskCacheEnabled
        let usesConfirmedDiskOffload = VortXCacheShedPolicy.shouldUseDiskCacheForLoad(
            payloadOffloadRequested: diskCacheRequestedForFile,
            diskCacheOnDiskArmed: diskCacheOnDiskArmed,
            live: live,
            local: isLocalStream
        )
        let appliedCap: String
        if usesConfirmedDiskOffload {
            // ON-DISK STREAMING CACHE ARMED. Under cache-on-disk, demuxer-max-bytes bounds packet METADATA, not
            // payload, and the real forward lever is `cache-secs` (set at setup). So set a MODEST, independently
            // tunable metadata budget instead of the RAM read-ahead ceiling or the multi-GB disk budget: the
            // RemoteConfig knob diskCacheMetadataCapMiB (baked 128 MiB, clamp 48..256), which is allowed to fall
            // BELOW the RAM baseline. This is also the RAM-payload guardrail on the offload-fallback path.
            let metadataCapBytes = Int64(RemoteConfig.snapshot.diskCacheMetadataCapBytes)
            #if os(tvOS)
            // tvOS caps it under the device-safe process-memory wall (remoteVODCapBytes: 384 MiB normal /
            // 96 MiB reduced) so a remote diskCacheMetadataCapMiB near 256 can never breach it; a smaller remote
            // value passes through, so the armed cap can still go below the RAM baseline (metadata is cheap).
            // remoteVODCapBytes ignores baselineBytes when diskCacheEnabled is true, so passing the metadata cap
            // for both arguments is exact.
            let tvOSApplied = TVOSProactiveMemoryPressurePolicy.remoteVODCapBytes(
                diskCacheEnabled: true,
                baselineBytes: metadataCapBytes,
                configuredDiskCacheBytes: metadataCapBytes,
                performanceReduced: PerformanceMode.reduced,
                enforceTVOSLimit: true
            )
            appliedCap = String(tvOSApplied)
            #else
            appliedCap = String(metadataCapBytes)
            #endif
        } else {
            #if os(tvOS)
            if !live, !isLocalStream {
                let baselineBytes = Int64(
                    VortXCacheShedPolicy.capBytes(readAhead)
                        ?? (PerformanceMode.reduced ? 96 << 20 : 128 << 20)
                )
                let tvOSApplied = TVOSProactiveMemoryPressurePolicy.remoteVODCapBytes(
                    diskCacheEnabled: false,
                    baselineBytes: baselineBytes,
                    configuredDiskCacheBytes: baselineBytes,
                    performanceReduced: PerformanceMode.reduced,
                    enforceTVOSLimit: true
                )
                appliedCap = String(tvOSApplied)
            } else {
                appliedCap = readAhead
            }
            #else
            appliedCap = readAhead
            #endif
        }
        // Local gateway tokens and provider credentials can also be part of the path.
        let redactedURL = "\(playURL.scheme ?? "?")://\(playURL.host ?? "?")"
        mpvLog.log("loadFile → \(redactedURL, privacy: .public)\(sidecar != nil ? " (+audio sidecar)" : "", privacy: .public)\(loadStart.map { String(format: " start=%.1fs", $0) } ?? "", privacy: .public)")
        // Apply before load admission so the first frame cannot outrun the NNTP cushion. A rejected
        // replacement restores the prior profile, including an outstanding manual-seek hold.
        let nextCachePauseWait = LocalNNTPBufferPolicy.waitSeconds(url: playURL, live: live, preview: startMuted)
        setString("cache-pause-initial", nextCachePauseWait > 1 ? "yes" : "no")
        setString("cache-pause-wait", String(nextCachePauseWait))
        // `loadfile replace` mutates the playlist synchronously, while actual loading begins later. Hold the
        // same lock START_FILE takes and consume the immutable entry id returned by this exact command before
        // a racing event can bind. Reading playlist/0 afterward is racy because redirects and START_FILE may
        // mutate index zero as soon as the mpv core releases its own lock.
        loadTokenLock.lock()
        let loadfileIssuedNs = DispatchTime.now().uptimeNanoseconds
        var commandNode = mpv_node()
        let commandResult = commandReturningNode("loadfile", args: args, result: &commandNode)
        let entryID: Int64
        if commandResult >= 0 {
            entryID = Self.returnedPlaylistEntryID(from: commandNode) ?? 0
            mpv_free_node_contents(&commandNode)
            if entryID == 0 {
                mpvLog.error("loadfile accepted without one valid returned playlist entry id; callback attribution invalidated")
            }
        } else {
            entryID = 0
        }
        loadProvenance.completeReplacement(
            commandSucceeded: commandResult >= 0,
            entryID: entryID,
            token: issuedToken
        )
        if loadProvenance.activeToken == issuedToken {
            native.publishContributionLoad(for: issuedToken)
        }
        let narratesLoad = commandResult >= 0 && narratesLoadDiagnostics
        if narratesLoad {
            // Stamped under the lock START_FILE takes, so its narration always sees this load's issue time.
            native.update { $0.loadfileIssue = MPVLoadfileIssue(token: issuedToken, entryID: entryID, uptimeNs: loadfileIssuedNs) }
            BingeHandoff.recorder.mark(.loadfile, owner: issuedToken)
        }
        if commandResult >= 0 {
            loadStartOrigin = loadStart.map { (owner: issuedToken, seconds: $0) }
            seekSettlement.reset(owner: issuedToken)
            let opening = ownsSharedProbeState && !startMuted && !startPaused && !loopPlayback && !live
                && !preservingSeekEOFRecovery && preparedTrailer == nil && sidecar == nil
                && loadStart == nil && (requestedOrigin == nil || requestedOrigin == 0)
            native.update { $0.initialPosition.begin(owner: opening ? issuedToken : nil) }
            nativeSeekDiagnostics.reset(owner: issuedToken)
            previewSeekStorm.reset(owner: issuedToken)
            latestAcceptedAbsoluteSeek = nil
            // Refused replacements do not consume configuration. A concurrent newer configure call
            // belongs to a later load and must not be cleared by this command's admission.
            if requestedFreshOriginGeneration == requestedOriginGeneration {
                requestedFreshOrigin = nil
            }
            freshOrigin.begin(owner: issuedToken,
                              requestedOrigin: preservingSeekEOFRecovery ? nil : requestedOrigin,
                              live: live, preview: startMuted || probeChannel.description == "trailer")
        }
        #if os(tvOS)
        if commandResult >= 0 {
            beginFramePresentationLoad()
        }
        #endif
        loadTokenLock.unlock()
        multipartPlayback?.didLoad(url, token: issuedToken, on: self)
        if narratesLoad {
            DiagnosticsLog.log("player", PlayerLoadDiagnostics.issuedLine(
                token: issuedToken.diagnosticLabel, entryID: entryID,
                kind: PlayerLoadTransportKind.classify(playURL, resolvedFinal: finalTransportOrigin != nil),
                url: playURL, start: loadStart))
        }
        if commandResult >= 0 {
            #if os(tvOS)
            // Only an accepted load retires the prior timer. A refused
            // replacement must leave its predecessor and intent intact.
            let previousDisplayPause = displayHold.invalidate()
            if previousDisplayPause == false || restoreDisplayPlayOnLoad {
                setFlag(MPVProperty.pause, false)
            }
            #endif
            if !preservingSeekEOFRecovery {
                seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
                seekEOFRecovery.reset()
                // Only an accepted fresh load releases terminal parking. A refused Retry keeps the
                // old source parked; captured requestedPauseIntent remains the viewer's prior choice.
                if let paused = seekEOFTerminalPark.acceptedFreshLoad() { _ = setFlag(MPVProperty.pause, paused) }
            }
            #if canImport(UIKit)
            replacedMediaForAudio = seekEOFReloadSource != nil
            #endif
            seekEOFReloadSource = SeekEOFReloadSource(
                url: finalTransportOrigin ?? url, headers: headers, live: live, audioSidecar: audioSidecar
            )
            if !preservingSeekEOFRecovery {
                acceptedPlaybackLease = nativePlaybackLease
                nativeMediaAdmission = UsenetNodeClient.OperationLease.nativeAdmission(for: url, lease: acceptedPlaybackLease)
            }
            finishCacheFlushFlight(cacheFlushFlight.reset(), sampleLiveState: false)
            // The replace above already cleared mpv's playlist and adopted or abandoned any prefetch; only now do
            // keep-open and the playlist prefetch go off, and the new file's cap follows unclamped.
            completeBingePrefetchReplace(url: args[0], owner: issuedToken)
            writeDemuxerMaxBytes(appliedCap)
            activeReadAheadCap = appliedCap
            baselineReadAheadCap = appliedCap
            // Pace the forward-cache fill for an offload-armed remote VOD: start cache-secs small and ramp to the
            // 900s ceiling so the fill never bursts the present thread (climb-time output drops). Non-armed / live
            // / local sources keep their existing single cap; cancel any stale ramp from a prior in-place source.
            if usesConfirmedDiskOffload {
                armDiskCacheReadaheadRamp()
            } else {
                cacheReadaheadRampGeneration &+= 1
            }
            // Only an accepted replacement owns the new per-file cache lifecycle. A rejected command leaves
            // the current flight, cap bookkeeping, and paused state untouched so the old source can continue.
            pausedCacheClampWork?.cancel(); pausedCacheClampWork = nil
            pausedCacheClamped = false
            memoryCacheClamped = false
            // A new file starts with a fresh headroom episode: an in-band advisory flush may fire once again.
            #if canImport(UIKit)
            hasFlushedInBandSinceHeadroomRecovered = false
            #endif
            #if os(tvOS)
            proactiveMemoryCacheClamped = false
            proactiveRecoveredSampleCount = 0
            restoreCyclesThisFile = 0
            #endif
            // Restore the back-buffer for the accepted new file. A prior memory shed may have reduced it to
            // 8MiB; live keeps configureLiveMode's own tight value.
            if !live { setString("demuxer-max-back-bytes", defaultBackBufferCap) }
            // The startup/rebuffer profile applies on macOS and iOS too. Memory caps above remain
            // device-specific; this changes only when mpv releases its automatic cache pause.
            cachePauseWaitSeconds = nextCachePauseWait
            #if os(tvOS)
            // A seek cache hold with no pausedForCache release edge must not hold THIS accepted file's start.
            releaseSeekCacheHoldIfArmed()
            #endif
            if nextCachePauseWait > 1 {
                DiagnosticsLog.log("player", "local NNTP startup/rebuffer cushion=\(Int(nextCachePauseWait))s; memory cap unchanged")
            }
        } else {
            // Rejected replace: restore the previous source's exact profile and cache budget. The request
            // already canceled maintenance and restored its temporary option before attempting replacement;
            // the mode flag must follow the native properties so the next load is not short-circuited.
            configuredLiveMode = priorPlaybackProfile.configuredLiveMode
            priorPlaybackProfile.restore { name, value in
                if let mpv { checkError(value.restore(handle: mpv, name: name)) }
            }
        }
        return issuedToken
    }

    /// Decode only the command result map promised by mpv for `loadfile`. The pure field selector lives in
    /// `PlayerLoadProvenanceState` so malformed and duplicate result cases are covered by the standalone
    /// callback-provenance contract without mirroring libmpv's threading behavior.
    fileprivate nonisolated static func returnedPlaylistEntryID(from result: mpv_node) -> Int64? {
        guard result.format == MPV_FORMAT_NODE_MAP,
              let list = result.u.list,
              list.pointee.num > 0,
              let keys = list.pointee.keys,
              let values = list.pointee.values else { return nil }
        var fields: [PlayerLoadProvenanceState.CommandResultField] = []
        fields.reserveCapacity(Int(list.pointee.num))
        for index in 0..<Int(list.pointee.num) {
            guard let keyPointer = keys[index] else { continue }
            let value = values[index]
            fields.append(.init(
                key: String(cString: keyPointer),
                int64Value: value.format == MPV_FORMAT_INT64 ? value.u.int64 : nil
            ))
        }
        return PlayerLoadProvenanceState.playlistEntryID(from: fields)
    }

    private func configureLiveMode(_ live: Bool) {
        guard mpv != nil else { return }   // raw mpv_set_property_string below: never pass a nil handle post-teardown
        guard configuredLiveMode != live else { return }
        configuredLiveMode = live
        if live {
            mpv_set_property_string(mpv, "demuxer-readahead-secs", "18")
            mpv_set_property_string(mpv, "demuxer-max-back-bytes", "8MiB")
            checkError(mpv_set_property_string(mpv, "demuxer-lavf-o", MPVTLSOptions.demuxerOptions(live: true)))
            // The VOD/debrid reconnect settings are hostile to HLS live: normal
            // playlist/segment EOFs trigger ffmpeg's exponential "reconnect at 0"
            // delay (1s, 3s, 7s), which is exactly the recurring live stall.
            checkError(mpv_set_property_string(mpv, "stream-lavf-o", MPVTLSOptions.streamOptions(live: true)))
        } else {
            mpv_set_property_string(mpv, "demuxer-readahead-secs", "300")
            mpv_set_property_string(mpv, "demuxer-max-back-bytes", "64MiB")
            checkError(mpv_set_property_string(mpv, "demuxer-lavf-o", MPVTLSOptions.demuxerOptions(live: false)))
            checkError(mpv_set_property_string(mpv, "stream-lavf-o", MPVTLSOptions.streamOptions(live: false)))
        }
    }
    
    /// Ramp the forward-cache DEPTH (`cache-secs`) from a small start to the RemoteConfig ceiling instead of
    /// setting the ceiling at load. Under cache-on-disk `cache-secs` is the binding forward lever, and a fast
    /// source fills it in one max-rate burst (network TLS + demux parse + disk writes) that contends with the
    /// Metal present thread on the CPU-limited Apple TV, so frames miss their deadline WHILE the cache climbs
    /// (diag 3/4: drops accrue only as cacheSeconds rises, none once it is steady). Stepping keeps the full 900s
    /// depth but turns one long burst into short ones. demuxer-readahead-secs is dropped below the start because
    /// mpv only lets cache-secs override it when LARGER, so a low cache-secs alone would be floored at setup's 300s.
    private func armDiskCacheReadaheadRamp() {
        guard mpv != nil else { return }
        let ceiling = max(1, RemoteConfig.snapshot.diskCacheReadaheadSecs)
        let start = min(RemoteConfigDefaults.diskCacheReadaheadStartSecs, ceiling)
        cacheReadaheadRampGeneration &+= 1
        cacheReadaheadRampAppliedSecs = start
        cacheReadaheadRampStartSecs = start
        cacheReadaheadRampLastFrameDrop = diagnosticInt(MPVProperty.frameDropCount) ?? 0
        setString("demuxer-readahead-secs", String(Self.diskCacheRampReadaheadFloorSecs))
        setString("cache-secs", String(start))
        mpvLog.log("disk cache readahead ramp start=\(start, privacy: .public)s ceiling=\(ceiling, privacy: .public)s")
        guard start < ceiling else { return }
        scheduleDiskCacheReadaheadRampStep(generation: cacheReadaheadRampGeneration, ceiling: ceiling)
    }

    /// The ramp ceiling re-derived from the live stream bitrate. An extreme-bitrate stream (UHD remux) tops out
    /// below the configured 900s so the offloaded forward payload never over-commits; an unknown or ordinary
    /// bitrate keeps the FULL configured ceiling (the byte budget is generous, so normal 4K is unaffected). Only
    /// ever lowers, and never below the floor.
    private nonisolated func bitrateBoundedRampCeiling(configured: Int, handle: OpaquePointer) -> Int {
        let videoBits = max(0, diagnosticDouble("video-bitrate", handle: handle) ?? 0)
        let audioBits = max(0, diagnosticDouble("audio-bitrate", handle: handle) ?? 0)
        let bytesPerSec = (videoBits + audioBits) / 8
        guard bytesPerSec > 0 else { return configured }
        let budgetSecs = Int(Double(Self.diskCacheReadaheadRampMaxReadaheadBytes) / bytesPerSec)
        // Reduce toward the bitrate budget but never above the configured ceiling, and never below the floor -
        // with the floor itself capped at the configured ceiling so a small remote ceiling is never exceeded.
        let bounded = min(configured, budgetSecs)
        return max(bounded, min(configured, Self.diskCacheReadaheadRampBitrateFloorSecs))
    }

    private nonisolated func scheduleDiskCacheReadaheadRampStep(generation: UInt64, ceiling: Int) {
        guard let context = nativeContext else { return }
        queue.asyncAfter(deadline: .now() + Self.diskCacheReadaheadRampIntervalSecs) { [weak self, context] in
            guard let self, self.nativeContext === context else { return }
            context.withBorrow { handle in
            self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
            guard self.cacheReadaheadRampGeneration == generation else { return }
            // Read-and-clear the user-seek marker for THIS sample window (serialized with the seek entry points on
            // `queue`). A user seek's keyframe re-decode legitimately bursts frame drops, so its window must never
            // be mistaken for fill starvation and trigger a back-off; see userSeekedSinceRampSample.
            let seeked = self.userSeekedSinceRampSample
            self.userSeekedSinceRampSample = false
            // Re-derive the ceiling from the live bitrate: a very-high-bitrate stream tops out lower so the disk
            // offload never over-fills; ordinary 4K keeps the full depth (see bitrateBoundedRampCeiling).
            let effectiveCeiling = self.bitrateBoundedRampCeiling(configured: ceiling, handle: handle)
            let dropCount = self.diagnosticInt(MPVProperty.frameDropCount, handle: handle) ?? self.cacheReadaheadRampLastFrameDrop
            let stalled = self.diagnosticFlag(MPVProperty.pausedForCache, handle: handle) ?? false
            // Deinterlacing doubles the picture rate, so a display at the file's own rate drops every second
            // picture. That says nothing about the fill and must not hold the buffer at its opening depth.
            let deinterlacing = self.diagnosticFlag("deinterlace-active", handle: handle) ?? false
            let dropDelta = deinterlacing ? 0 : dropCount - self.cacheReadaheadRampLastFrameDrop
            self.cacheReadaheadRampLastFrameDrop = dropCount
            let floor = max(1, self.cacheReadaheadRampStartSecs)
            if !seeked, dropDelta > Self.diskCacheReadaheadRampBurstDropThreshold {
                // A REAL burst with no user seek this window: the fill is starving the present thread now. Back OFF
                // one rung (never below the opening depth) to relieve read pressure; the climb resumes on the next
                // clean rung. A seek's own keyframe re-decode burst is gated out above so a directional press never
                // shrinks the buffer it is about to need refilled - that window HOLDs instead (#202).
                let next = max(floor, self.cacheReadaheadRampAppliedSecs - Self.diskCacheReadaheadRampStepSecs)
                if next != self.cacheReadaheadRampAppliedSecs {
                    self.cacheReadaheadRampAppliedSecs = next
                    self.setString("cache-secs", String(next), handle: handle)
                    self.mpvLog.log("disk cache readahead ramp backed off to \(next, privacy: .public)s (drop burst \(dropDelta, privacy: .public))")
                }
            } else if !stalled, dropDelta <= Self.diskCacheReadaheadRampDropTolerance {
                // Steady: no burst and no cache stall, so add one rung toward the (bitrate-bounded) ceiling.
                let next = min(self.cacheReadaheadRampAppliedSecs + Self.diskCacheReadaheadRampStepSecs, effectiveCeiling)
                if next > self.cacheReadaheadRampAppliedSecs {
                    self.cacheReadaheadRampAppliedSecs = next
                    self.setString("cache-secs", String(next), handle: handle)
                }
            }
            // else: minor jitter (tolerance < delta <= burst) or a cache stall -> HOLD this rung.
            guard self.cacheReadaheadRampAppliedSecs < effectiveCeiling else {
                self.mpvLog.log("disk cache readahead ramp reached ceiling \(effectiveCeiling, privacy: .public)s")
                return
            }
            self.scheduleDiskCacheReadaheadRampStep(generation: generation, ceiling: ceiling)
            }
        }
    }

    func togglePause() {
        if let paused = seekEOFTerminalPark.pausedIntent {
            paused ? play() : pause()
            return
        }
        // During seek-EOF recovery mpv is deliberately forced paused to avoid presenting the reopened file
        // at zero. Toggle the desired transport state, not that temporary implementation pause.
        if let intent = seekEOFRecovery.current,
           seekEOFRecovery.reloadIsInFlight(owner: intent.owner) {
            intent.wasPaused ? play() : pause()
            return
        }
        getFlag(MPVProperty.pause) ? play() : pause()
    }

    #if canImport(UIKit)
    // MARK: - Jetsam relief: paused-cache clamp + memory-warning shedding (iOS/tvOS)
    //
    // mpv keeps FILLING the forward demuxer cache to `demuxer-max-bytes` while PAUSED, so a viewer who
    // starts a stream and immediately pauses parks the app at its peak cache footprint (256 MiB default
    // remote; up to 256 MiB with the Streaming-cache setting) for the whole pause. On tvOS the pause also
    // re-enables the idle timer, so a few minutes in the SCREENSAVER (its own 4K video pipeline) starts on
    // top, exactly when this app is at its fattest, and jetsam reaps the app: the "start a video, pause
    // for some minutes, app is suddenly gone" crash. Two defenses, both engine-local and reset per load:
    //  1. Paused clamp: background parking or genuinely low headroom may drop the forward cap and
    //     reanchor the demuxer. A foreground pause with healthy headroom keeps its downloaded buffer.
    //  2. Memory warning / proactive sampling: measured pressure lowers the budget in bounded steps;
    //     sustained recovered headroom can restore it. These remain active while paused.

    private static let pausedClampGraceSeconds: TimeInterval = 60
    private static let clampedCacheCap = "48MiB"

    /// The paused-cache clamp target in bytes (`clampedCacheCap`, 48 MiB). This "user walked away" jetsam floor
    /// is DISTINCT from the memory-warning/proactive shed floor (`shedFloorBytes`, 192/128 MiB): a parked
    /// viewer whose tvOS screensaver stacks a second 4K pipeline on top still wants the buffer cut to the
    /// minimum, then restored on resume. Kept at 48 MiB on every tier so the paused-clamp arming guards below
    /// stay correct on the 2 GB Apple TV HD too (a 96 MiB reduced buffer is still > 48 and so still arms).
    private var pausedClampFloorBytes: Int {
        VortXCacheShedPolicy.capBytes(Self.clampedCacheCap) ?? (48 << 20)
    }

    /// The device-scaled, RemoteConfig-backed shed floor in bytes for the memory-warning and (tvOS) proactive
    /// clamp/restore paths: 192 MiB on the normal tier, scaled down on PerformanceMode.reduced. This is the
    /// controller's single point of RemoteConfig/PerformanceMode resolution; the dependency-free policy takes
    /// it as a parameter.
    private var shedFloorBytes: Int {
        RemoteConfig.snapshot.tvosShedFloorBytes(reduced: PerformanceMode.reduced)
    }

    /// One memory-warning shed rung (64 MiB): a genuine-low warning steps the cap down by this toward the
    /// floor rather than halving it or slamming it to the floor in one move.
    private var shedStepBytes: Int { VortXCacheShedPolicy.stepBytes }

    /// This file's CURRENT forward-cache budget in bytes: `activeReadAheadCap` as applied by loadFile,
    /// permanently reduced by each memory-warning shed. Falls back to the paused-clamp floor when the stored
    /// spelling is unparseable (never happens with the two spellings loadFile writes; defensive only).
    private var currentReadAheadBudgetBytes: Int {
        activeReadAheadCap.flatMap(VortXCacheShedPolicy.capBytes) ?? pausedClampFloorBytes
    }

    /// Main-thread mirror of mpv's pause property. Checks paused memory pressure after the grace period,
    /// and restores the per-file cache cap on resume. The timer alone never authorizes eviction.
    private func pausedStateChanged(_ paused: Bool) {
        pausedCacheClampWork?.cancel(); pausedCacheClampWork = nil
        if paused {
            // Live keeps its own tight buffers, and a budget already at the shed floor has nothing left to
            // clamp. #148: a memory-warning shed no longer disarms this - after a first-warning step-down the
            // file keeps a real (halved) budget, and a parked viewer must still drop to the paused floor.
            guard mpv != nil, !configuredLiveMode, !pausedCacheClamped,
                  currentReadAheadBudgetBytes > pausedClampFloorBytes else { return }
            let graceReason = "paused \(Int(Self.pausedClampGraceSeconds))s"
            let work = DispatchWorkItem { [weak self] in self?.applyPausedCacheClamp(reason: graceReason) }
            pausedCacheClampWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.pausedClampGraceSeconds, execute: work)
        } else {
            // Restore only the 60-second pause floor. A pressure-triggered reanchor can exist before that timer;
            // its `activeReadAheadCap` was already lowered by the pressure policy and must never be inflated.
            if pausedCacheClamped {
                pausedCacheClamped = false
                if mpv != nil, let cap = activeReadAheadCap {
                    writeDemuxerMaxBytes(cap)
                    mpvLog.log("resumed: paused cache clamp released, demuxer-max-bytes back to \(cap, privacy: .public)")
                }
            }
        }
    }

    private static let cacheFlushTimeoutSeconds: TimeInterval = 15

    private func cacheFlushSampleReceipt(_ name: String) -> String {
        guard let value = diagnosticDouble(name), value.isFinite else { return "unknown" }
        return String(format: "%.3f", value)
    }

    private func cacheFlushElapsedReceipt(startUptime: TimeInterval) -> String {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now.isFinite && startUptime.isFinite ? max(0, now - startUptime) : 0
        return String(format: "%.3f", elapsed)
    }

    private func beginCacheFlushReceipt(_ flight: CacheFlushFlight<PlayerLoadToken>) {
        let bufferedAheadReceipt = cacheFlushSampleReceipt("demuxer-cache-duration")
        let pausedForCacheReceipt = diagnosticFlag("paused-for-cache")
            .map { $0 ? "true" : "false" } ?? "unknown"
        DiagnosticsLog.log(
            "player",
            "internal-cache-flush-begin operation=low-level-reanchor flightId=\(flight.id) reason=\(flight.reason.rawValue) target=\(flight.targetArgument) bufferedAhead=\(bufferedAheadReceipt) pausedForCache=\(pausedForCacheReceipt) loadToken=\(flight.owner.hashValue) coalesced=\(flight.coalescedCount)"
        )
    }

    private func cacheFlushCommandErrorReceipt(
        _ flight: CacheFlushFlight<PlayerLoadToken>,
        commandName: String,
        status: Int32
    ) {
        DiagnosticsLog.log(
            "player",
            "internal-cache-flush-command-error flightId=\(flight.id) reason=\(flight.reason.rawValue) target=\(flight.targetArgument) loadToken=\(flight.owner.hashValue) coalesced=\(flight.coalescedCount) command=\(commandName) status=\(status)"
        )
    }

    private func cacheFlushDispositionReceipt(_ disposition: CacheFlushDisposition) -> String {
        switch disposition {
        case .started: return "flush started"
        case .coalesced: return "flush coalesced"
        case .skipped: return "flush skipped"
        }
    }

    private func handleCacheFlushTimeout(id: UInt64, owner: PlayerLoadToken) {
        guard let ended = cacheFlushFlight.settle(id: id, owner: owner) else { return }
        mpvLog.log("cache flush settle window ended id=\(id, privacy: .public)")
        finishCacheFlushFlight(ended)
    }

    /// Recheck both transport and real lifecycle/headroom at execution, not when the timer was armed.
    /// In diag19 a healthy foreground pause discarded 24s of NNTP data and restarted with less than 1s.
    /// Background parking retains its guard; advisory elapsed pause time does not justify a reanchor.
    private func applyPausedCacheClamp(reason: String = "long pause") {
        guard mpv != nil, !configuredLiveMode, !pausedCacheClamped,
              currentReadAheadBudgetBytes > pausedClampFloorBytes else { return }
        guard getFlag(MPVProperty.pause) else { return }   // belt-and-suspenders; resume cancels the work item
        let availableBytes = UInt64(os_proc_available_memory())
        guard VortXCacheShedPolicy.shouldClampPausedCache(
            isBackgrounded: UIApplication.shared.applicationState == .background,
            availableBytes: availableBytes,
            physicalBytes: ProcessInfo.processInfo.physicalMemory
        ) else {
            DiagnosticsLog.log("player", "\(reason): foreground paused buffer preserved, headroom=\(availableBytes >> 20)MiB")
            return
        }
        pausedCacheClamped = true
        writeDemuxerMaxBytes(Self.clampedCacheCap)
        let flushDisposition = flushDemuxerCachePreservingPosition(reason: .pausedCacheClamp)
        mpvLog.log("\(reason, privacy: .public): demuxer cache clamped to \(Self.clampedCacheCap, privacy: .public) until resume (\(self.cacheFlushDispositionReceipt(flushDisposition), privacy: .public))")
        DiagnosticsLog.log("player", "\(reason): mpv read-ahead clamped to \(Self.clampedCacheCap) until resume (\(cacheFlushDispositionReceipt(flushDisposition)))")
    }

    private static let cacheReanchorProgressEpsilon = 0.25

    /// A queued time sample from before the forced low-level seek is never accepted as transport progress.
    private func completeCacheFlushFlightRecovery(
        owner: PlayerLoadToken,
        observedPosition: Double,
        witness: CacheReanchorEventWitness?,
        lowLevelSeeks: Int?,
        native: MPVCacheReanchorPolicy.Sample?,
        settlement: MPVSeekSettlementEvidence?
    ) {
        guard let witness, acceptsCacheReanchorEventWitness(witness), let flight = cacheFlushFlight.current,
              let native, MPVCacheReanchorPolicy.canSettle(native, target: flight.target,
                pausedIntent: flight.wasPaused,
                transportSettled: acceptsSettledPosition(settlement, owner: owner)) else { return }
        guard let completed = cacheFlushFlight.completeOnProgress(
            owner: owner,
            observedPosition: observedPosition,
            progressEpsilon: Self.cacheReanchorProgressEpsilon,
            lowLevelSeeks: lowLevelSeeks
        ) else { return }
        finishCacheFlushFlight(completed)
    }

    private func observeCacheReanchorSeek(owner: PlayerLoadToken, witness: CacheReanchorEventWitness?) {
        guard acceptsCacheReanchorEventWitness(witness) else { return }
        guard cacheFlushFlight.markSeekEventObserved(owner: owner) else { return }
        DiagnosticsLog.log("player", "internal-cache-reanchor seek-observed loadToken=\(owner.hashValue)")
    }

    private func completeCacheReanchorOnPlaybackRestart(owner: PlayerLoadToken,
        witness: CacheReanchorEventWitness?, position: Double, seeks: Int?,
        native: MPVCacheReanchorPolicy.Sample?, settlement: MPVSeekSettlementEvidence?) {
        guard let witness, acceptsCacheReanchorEventWitness(witness), let flight = cacheFlushFlight.current,
              let native, MPVCacheReanchorPolicy.canSettle(native, target: flight.target,
                pausedIntent: flight.wasPaused,
                transportSettled: acceptsSettledPosition(settlement, owner: owner)) else { return }
        if let completed = cacheFlushFlight.completeOnPlaybackRestart(
            owner: owner, position: position, lowLevelSeeks: seeks
        ) {
            finishCacheFlushFlight(completed)
        } else if let retry = cacheFlushFlight.reissueAfterCachedRestart(owner: owner, lowLevelSeeks: seeks) {
            issueCacheReanchorSeek(retry, after: witness.commandGeneration)
        }
    }

    /// Force a low-level seek with the decoder intact until mpv actually executes it. Pinned mpv
    /// 8c67647b clears the cache range inside demux_seek when seekable caching is disabled. A
    /// separate buffer-drop command resets playback before the delayed seek and can produce EOF.
    private func flushDemuxerCachePreservingPosition(reason: CacheFlushReason) -> CacheFlushDisposition {
        guard mpv != nil else { return .skipped }
        guard var owner = callbackLoadToken(requiresLoadedFile: true) else { return .skipped }

        if cacheFlushFlight.current?.owner == owner {
            _ = cacheFlushFlight.admit(owner: owner)
            return .coalesced
        }
        if cacheFlushFlight.current != nil {
            finishCacheFlushFlight(cacheFlushFlight.reset())
            guard mpv != nil,
                  let refreshedOwner = callbackLoadToken(requiresLoadedFile: true) else {
                return .skipped
            }
            owner = refreshedOwner
        }
        guard cacheFlushFlight.admit(owner: owner) == .started else { return .coalesced }
        guard let handle = mpv else { return .skipped }
        loadTokenLock.lock()
        let native = cacheReanchorNativeSample(handle: handle)
        let settlement = seekSettlement.evidence(owner: owner, seeking: native.seeking, eofReached: native.eof)
        let admission = MPVCacheReanchorPolicy.admit(native,
            seekable: diagnosticFlag(MPVProperty.seekable, handle: handle),
            transportSettled: settlement.settled && settlement.attributed)
        let originalSeekableCache = diagnosticString("demuxer-seekable-cache", handle: handle)
        let sameOwner = loadProvenance.callbackToken(requiresLoadedFile: true) == owner
        loadTokenLock.unlock()
        guard sameOwner, let admission, let originalSeekableCache else { return .skipped }
        let pos = admission.target
        let lowLevelSeeks = admission.lowLevelSeeks
        let wasPaused = admission.paused
        let targetArgument = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), pos)

        precondition(cacheFlushFlight.nextFlightID < UInt64.max)
        let nextFlightID = cacheFlushFlight.nextFlightID + 1
        let timeoutWorkItem = DispatchWorkItem { [weak self, owner] in
            self?.handleCacheFlushTimeout(id: nextFlightID, owner: owner)
        }
        let flight = cacheFlushFlight.install(
            owner: owner,
            reason: reason,
            target: pos,
            targetArgument: targetArgument,
            startUptime: ProcessInfo.processInfo.systemUptime,
            timeoutWorkItem: timeoutWorkItem,
            originalSeekableCache: originalSeekableCache,
            lowLevelSeeksAtIssue: lowLevelSeeks,
            wasPaused: wasPaused
        )
        beginCacheFlushReceipt(flight)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.cacheFlushTimeoutSeconds,
            execute: timeoutWorkItem
        )

        issueCacheReanchorSeek(flight, after: settlement.generation)
        return .started
    }

    private func issueCacheReanchorSeek(_ requested: CacheFlushFlight<PlayerLoadToken>, after generation: UInt64) {
        guard let flight = cacheFlushFlight.current, flight.id == requested.id,
              cacheFlushFlight.matches(id: flight.id, owner: flight.owner),
              flight.phase == .seeking,
              let handle = mpv,
              let currentOwner = callbackLoadToken(requiresLoadedFile: true),
              currentOwner == flight.owner else {
            return
        }
        // This reports command-list acceptance only. SEEK plus restart/progress remain the required completion
        // evidence, and a real EOF is still terminal rather than being hidden as an internal maintenance edge.
        loadTokenLock.lock()
        let native = cacheReanchorNativeSample(handle: handle)
        let settlement = seekSettlement.evidence(owner: flight.owner, seeking: native.seeking, eofReached: native.eof)
        guard loadProvenance.callbackToken(requiresLoadedFile: true) == flight.owner,
              settlement.generation == generation,
              native.lowLevelSeeks == flight.lowLevelSeeksAtIssue,
              MPVCacheReanchorPolicy.canSettle(native, target: flight.target, pausedIntent: flight.wasPaused,
                transportSettled: settlement.settled && settlement.attributed),
              let settlementLease = seekSettlement.beginIssue(owner: flight.owner, seeking: native.seeking) else {
            loadTokenLock.unlock()
            finishCacheFlushFlight(cacheFlushFlight.reset(owner: flight.owner))
            return
        }
        // Option change and command acceptance share the dequeue lock. A stale event cannot
        // acquire this attempt's witness between its admission and the actual mpv command.
        let optionStatus = mpv_set_property_string(handle, "demuxer-seekable-cache", "no")
        let commandResult = optionStatus < 0 ? optionStatus : mpv_command_string(
            handle, "no-osd seek \(flight.targetArgument) absolute+exact")
        seekSettlement.completeIssue(settlementLease, accepted: commandResult >= 0)
        if commandResult >= 0 {
            cacheReanchorEventWitness = .init(id: flight.id, owner: flight.owner,
                attempt: flight.reissues, commandGeneration: settlementLease)
        }
        loadTokenLock.unlock()
        if commandResult >= 0 {
            _ = cacheFlushFlight.markSeekCommandAccepted(id: flight.id, owner: flight.owner)
            // This is still only command acceptance for the cache flight. The separate EOF policy waits for
            // MPV_EVENT_SEEK before it can classify anything, so an accepted maintenance command is never
            // treated as a completed seek.
            seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
            seekEOFRecovery.begin(
                owner: flight.owner, target: flight.target, wasPaused: flight.wasPaused,
                duration: getDouble(MPVProperty.duration),
                origin: .cacheReanchor, now: ProcessInfo.processInfo.systemUptime
            )
        } else if let ended = cacheFlushFlight.seekCommandError(id: flight.id, owner: flight.owner) {
            cacheFlushCommandErrorReceipt(ended, commandName: optionStatus < 0 ? "disable-cache-seeking" : "seek", status: commandResult)
            finishCacheFlushFlight(ended)
        }
    }

    /// System memory warning (registered in viewDidLoad). Posted on the main thread; re-dispatch is a
    /// cheap guarantee in case a future SDK posts it elsewhere.
    @objc private func handleMemoryWarningNote() {
        DispatchQueue.main.async { [weak self] in self?.handleMemoryWarningCoalesced() }
    }

    /// The main-thread-only cooldown deadline `handleMemoryWarningCoalesced` enforces. Not `TimeInterval`-
    /// zero-initialized as "never fired": `ProcessInfo.processInfo.systemUptime` starts at boot, so 0 is
    /// already in the past on first call and the very first warning is always acted on immediately.
    private var memoryWarningCooldownUntil: TimeInterval = 0
    /// Beta 26 stutter fix: latched after ONE destructive flush at an advisory-band headroom ([pressure,
    /// restore)), cleared only when headroom recovers to the restore bar or a new file loads. Below the pressure
    /// bar this never gates anything - jetsam relief stays unconditional.
    private var hasFlushedInBandSinceHeadroomRecovered = false
    /// Report item 8: "coalesce OS memory warnings, but do not let each callback initiate additional
    /// main-thread work" - the diagnosed log shows six `didReceiveMemoryWarningNotification`s land in one
    /// window. `shedForMemoryPressure()` is not free (an `os_proc_available_memory()` syscall, and when it
    /// decides to act, mpv property-string IPC), so running it once per callback turns one system burst
    /// into N redundant passes on the same main thread that also owns frame presentation.
    private static let memoryWarningCoalesceWindow: TimeInterval = 2

    /// Act on the FIRST warning in a burst immediately - jetsam relief must never wait on a debounce timer -
    /// then ignore every further warning until the cooldown lapses. A warning arriving after the cooldown
    /// starts a fresh one-shot evaluation rather than being silently dropped, so sustained pressure keeps
    /// getting a fresh read of `os_proc_available_memory()` every window instead of acting once and going
    /// silent for the rest of playback.
    private func handleMemoryWarningCoalesced() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= memoryWarningCooldownUntil else { return }
        memoryWarningCooldownUntil = now + Self.memoryWarningCoalesceWindow
        shedForMemoryPressure()
    }

    private func shedForMemoryPressure() {
        guard mpv != nil else { return }
        // ROOT FIX ("buffers constantly after Beta 8"): the old handler LOWERED the forward cap on EVERY
        // memory warning. But those warnings are system-wide ADVISORY signals, not this process's headroom.
        // Twelve field logs settled it: across 743 os_proc_available_memory samples during playback the
        // MINIMUM free was 712 MiB and NONE dipped below the ~384 MiB pressure threshold, yet the cap was
        // slammed toward 48 MiB 65+ times, starving the forward buffer into constant rebuffering. Now the cap
        // is lowered ONLY when THIS process's real headroom is below the PRESSURE threshold (the same bar the
        // proactive clamp uses, ~384 MiB on the 3 GB box - so the 712 MiB field-min holds comfortably), and
        // then by one 64 MiB rung toward the raised, device-scaled floor (192 MiB normal / 128 MiB reduced),
        // never to a razor-thin 48 MiB. Headroom meeting the pressure bar leaves the cap UNCHANGED. The
        // forwardCap decision owns that bar; the expensive flush stays on the stricter restore bar (see
        // shedForMemory below and shouldDeferFlushOnWarning).
        let currentCapBytes = currentReadAheadBudgetBytes
        let floor = shedFloorBytes
        let step = shedStepBytes
        let availableBytes = UInt64(os_proc_available_memory())
        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let newCapBytes = VortXCacheShedPolicy.forwardCapAfterWarning(
            currentBytes: currentCapBytes,
            availableBytes: availableBytes,
            physicalBytes: physicalBytes,
            floorBytes: floor,
            stepBytes: step)
        let capLowered = newCapBytes < currentCapBytes

        // The flush gate: a forced exact re-anchor frees resident bytes NOW but causes a visible
        // frame-drop burst, so defer it when headroom is provably ample AND the live cache already fits the
        // reduced cap (the drop would free nothing the cap does not already bound). A failed fill read passes
        // Int.max, which overflows any reduced cap, so an unreadable fill keeps the drop; when headroom is
        // genuinely low the drastic flush fires, jetsam intact.
        //
        // Beta 26 stutter fix: field logs show headroom PARKED at ~400-420 MiB on the 3 GB box - permanently in
        // the [pressure, restore) band - with advisory warnings arriving every minute or two. The level-triggered
        // gate above flushed on EVERY one (~15 s of disruption each), producing a metronome-steady mid-play
        // stutter while freeing nothing durable (the cache just refills to the same held cap). The in-band flush
        // is now edge-triggered: once per headroom episode, re-armed only when headroom actually recovers to the
        // restore bar. Below the pressure bar the flush still fires unconditionally.
        let cacheFillBytes = diagnosticInt("demuxer-cache-state/fw-bytes") ?? Int.max
        let pressureBar = TVOSProactiveMemoryPressurePolicy.pressureThresholdBytes(physicalMemoryBytes: physicalBytes)
        let restoreBar = TVOSProactiveMemoryPressurePolicy.restoreThresholdBytes(physicalMemoryBytes: physicalBytes)
        if availableBytes >= restoreBar {
            // Headroom recovered: a future in-band warning earns its own single flush again.
            hasFlushedInBandSinceHeadroomRecovered = false
        }
        let policyDefer = VortXCacheShedPolicy.shouldDeferFlushOnWarning(
            availableBytes: availableBytes,
            physicalBytes: physicalBytes,
            currentCapBytes: currentCapBytes,
            cacheFillBytes: cacheFillBytes,
            floorBytes: floor,
            stepBytes: step)
        let deferFlush = VortXCacheShedPolicy.shouldDeferInBandFlush(
            availableBytes: availableBytes,
            pressureThresholdBytes: pressureBar,
            restoreThresholdBytes: restoreBar,
            policyDefer: policyDefer,
            hasFlushedSinceHeadroomRecovered: hasFlushedInBandSinceHeadroomRecovered)

        if capLowered {
            // Genuine low headroom: apply the non-increasing step-down and remember this file was shed. A
            // parked player keeps the paused floor on the live property (re-inflating a parked player's
            // read-ahead is the jetsam case the paused clamp prevents); pausedStateChanged picks the reduced
            // budget up on resume.
            memoryCacheClamped = true
            activeReadAheadCap = String(newCapBytes)
            if !pausedCacheClamped {
                writeDemuxerMaxBytes(String(newCapBytes))
            }
        }
        let flushDisposition: CacheFlushDisposition
        if !deferFlush {
            // Real pressure relief: shrink the seek-back buffer and drop the forward cache. Coupled to the
            // flush so an advisory warning with ample headroom never quietly costs the viewer their rewind
            // window or a frame-drop burst.
            setString("demuxer-max-back-bytes", "8MiB")
            flushDisposition = flushDemuxerCachePreservingPosition(reason: .memoryWarning)
            if flushDisposition.freesMemory {
                lastMemoryFlushUptime = ProcessInfo.processInfo.systemUptime
                if availableBytes < restoreBar {
                    // Advisory-band flush: latch it so the next advisory warning at the same parked headroom
                    // defers instead of stuttering playback again for no durable gain.
                    hasFlushedInBandSinceHeadroomRecovered = true
                }
            }
        } else {
            flushDisposition = .skipped
        }

        let mib = newCapBytes >> 20
        let flushNote = deferFlush ? "flush deferred" : cacheFlushDispositionReceipt(flushDisposition)
        if capLowered {
            // Genuine low headroom (below the pressure bar): cap stepped down toward the floor.
            mpvLog.log("memory warning: low headroom, demuxer cache stepped down to \(mib, privacy: .public)MiB")
            DiagnosticsLog.log("player", "memory warning: available \(availableBytes >> 20)MiB below pressure bar, cache -> \(mib)MiB + \(flushNote)")
        } else {
            // Cap HELD (headroom meets the cap threshold). The overwhelming field case; note the flush may
            // still have fired in the [pressure, restore) band, where the cap holds but the conservative flush
            // does not yet defer.
            mpvLog.log("memory warning: cap held at \(mib, privacy: .public)MiB, headroom \(availableBytes >> 20, privacy: .public)MiB (\(flushNote, privacy: .public))")
            DiagnosticsLog.log("player", "memory warning: available \(availableBytes >> 20)MiB, cap held at \(mib)MiB + \(flushNote)")
        }
    }

    #if os(tvOS)
    /// Called from the mpv event queue. It posts at most one main-thread evaluation per sample interval.
    private nonisolated func maybeScheduleProactiveMemoryCheck(now: TimeInterval) {
        guard proactiveMemorySampleThrottle.shouldSchedule(
            now: now,
            interval: TVOSProactiveMemoryPressurePolicy.sampleInterval
        ) else { return }
        DispatchQueue.main.async { [weak self] in self?.evaluateProactiveMemoryPressure() }
    }

    /// Proactive tvOS headroom check using Apple's public dirty-memory-limit snapshot. It lowers the cache
    /// the moment headroom dips, and raises it one rung at a time only after headroom has stayed at twice
    /// the clamp threshold for a sustained run of samples. It never restores under pressure and never
    /// exceeds the cap loadFile applied for this file.
    private func evaluateProactiveMemoryPressure() {
        // Ambient hero previews (#44, `startMuted`) are excluded exactly as they are from the audio session,
        // the disk cache and the display mode: a decorative clip must neither run the clamp/restore ladder on
        // its own tiny buffers nor narrate "[player] mpv cache restored…" into the diagnostics of the real
        // playback surface, which is not even the instance being measured.
        guard mpv != nil, !configuredLiveMode, !startMuted else { return }
        let available = UInt64(os_proc_available_memory())
        let physical = ProcessInfo.processInfo.physicalMemory
        let threshold = TVOSProactiveMemoryPressurePolicy.pressureThresholdBytes(
            physicalMemoryBytes: physical
        )
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProactiveMemoryReceipt
                >= TVOSProactiveMemoryPressurePolicy.receiptInterval {
            lastProactiveMemoryReceipt = now
            DiagnosticsLog.log(
                "player",
                "tvOS memory headroom \(available >> 20)MiB, threshold \(threshold >> 20)MiB, mpv cache \(currentReadAheadBudgetBytes >> 20)MiB, proactive=\(proactiveMemoryCacheClamped)"
            )
        }

        // FAIL-260804-04: every path in this lane could only LOWER the budget, so a file that shed once
        // stayed at the reduced cap for its whole runtime, underrunning a 4K stream while the sampler
        // logged hundreds of free MiB every minute. Track the recovered run first (any sample short of the
        // restore threshold breaks it), then step back up one rung. Deliberately NOT a jump to baseline
        // and NOT a buffer flush: raising `demuxer-max-bytes` is enough, mpv refills on its own, and
        // flushDemuxerCachePreservingPosition exists for the drop path (its exact seek would be a
        // gratuitous re-anchor here, the "jumps forward after a pause" regression surface).
        if available >= TVOSProactiveMemoryPressurePolicy.restoreThresholdBytes(
            physicalMemoryBytes: physical
        ) {
            proactiveRecoveredSampleCount += 1
        } else {
            proactiveRecoveredSampleCount = 0
        }
        if let baseline = baselineReadAheadCap.flatMap(VortXCacheShedPolicy.capBytes),
           let restored = TVOSProactiveMemoryPressurePolicy.restoreTargetBytes(
                availableMemoryBytes: available,
                physicalMemoryBytes: physical,
                currentCapBytes: currentReadAheadBudgetBytes,
                baselineCapBytes: baseline,
                consecutiveRecoveredSamples: proactiveRecoveredSampleCount,
                completedRestoreCycles: restoreCyclesThisFile
           ) {
            // The next rung must re-earn its own two minutes, which is what bounds how often this file can
            // pay for a raise-then-reclamp cycle; the cycle count is the hard stop behind that (past it the
            // policy returns nil for the rest of the file and the clamp is one-way again).
            proactiveRecoveredSampleCount = 0
            restoreCyclesThisFile += 1
            let restoredString = String(restored)
            activeReadAheadCap = restoredString
            // Same discipline as the clamp below: a PAUSED player keeps the paused floor on the live
            // property (re-inflating a parked player's read-ahead is the jetsam case the paused clamp
            // exists to prevent); pausedStateChanged picks the raised budget up on resume.
            if !pausedCacheClamped {
                writeDemuxerMaxBytes(restoredString)
            }
            // Re-arm the one-shot proactive clamp on EVERY rung, including partial ones: a raise that left
            // the shrink control disabled would be a control that cannot answer the pressure the raise
            // itself creates. `memoryCacheClamped` is the "this file was shed by a warning" marker; clear it
            // only on a FULL return to baseline, where this file's budget is once again exactly what a fresh
            // load would have given it.
            proactiveMemoryCacheClamped = false
            if restored >= baseline { memoryCacheClamped = false }
            let restoredMiB = restored >> 20
            mpvLog.log(
                "proactive memory recovery: demuxer cache restored to \(restoredMiB, privacy: .public)MiB"
            )
            DiagnosticsLog.log(
                "player",
                "mpv cache restored to \(restoredMiB)MiB after sustained headroom (available \(available >> 20)MiB, ceiling \(baseline >> 20)MiB)"
            )
            return
        }

        guard let target = TVOSProactiveMemoryPressurePolicy.clampTargetBytes(
            availableMemoryBytes: available,
            physicalMemoryBytes: physical,
            currentCapBytes: currentReadAheadBudgetBytes,
            floorBytes: shedFloorBytes,
            alreadyClamped: proactiveMemoryCacheClamped
        ) else {
            relieveFallingMemory(available: available, physical: physical, now: now)
            return
        }

        proactiveMemoryCacheClamped = true
        let targetString = String(target)
        activeReadAheadCap = targetString
        if !pausedCacheClamped {
            writeDemuxerMaxBytes(targetString)
        }
        let flushDisposition = flushDemuxerCachePreservingPosition(reason: .proactiveMemoryPressure)
        if flushDisposition.freesMemory { lastMemoryFlushUptime = now }
        let targetMiB = target >> 20
        mpvLog.log(
            "proactive memory pressure: demuxer cache clamped to \(targetMiB, privacy: .public)MiB for this file"
        )
        DiagnosticsLog.log(
            "player",
            "proactive memory clamp: available \(available >> 20)MiB below \(threshold >> 20)MiB, mpv cache -> \(targetMiB)MiB + \(cacheFlushDispositionReceipt(flushDisposition))"
        )
    }

    /// The clamp works once per file. If memory keeps falling after it, empty the cache again in time
    /// instead of letting the system end the app mid-episode. A skipped flush retries on the next sample.
    private func relieveFallingMemory(available: UInt64, physical: UInt64, now: TimeInterval) {
        lazy var cached = diagnosticInt("demuxer-cache-state/total-bytes") ?? Int.max
        guard TVOSProactiveMemoryPressurePolicy.shouldRelieveInPlace(
            availableMemoryBytes: available,
            physicalMemoryBytes: physical,
            cachedBytes: cached,
            secondsSinceLastFlush: lastMemoryFlushUptime.map { now - $0 },
            flushInFlight: cacheFlushFlight.current != nil
        ) else { return }
        let disposition = flushDemuxerCachePreservingPosition(reason: .proactiveMemoryPressure)
        if disposition.freesMemory { lastMemoryFlushUptime = now }
        let held = cached == Int.max ? "unknown" : "\(cached >> 20)MiB"
        DiagnosticsLog.log(
            "player",
            "proactive memory relief: available \(available >> 20)MiB, cached \(held), \(cacheFlushDispositionReceipt(disposition))"
        )
    }
    #endif
    #endif

    private func updateCapturePipeline() {
        guard let device = metalLayer.device else { return }
        let deviceID = ObjectIdentifier(device)
        guard deviceID != capturePipelineDevice else { return }

        guard let queue = device.makeCommandQueue() else { return }
        metalLayer.setupCaptureQueue(queue)
        capturePipelineDevice = deviceID
    }

    #if os(macOS)
    /// Re-evaluates the live scaler options from the decoded source size. Runs on every video
    /// reconfiguration, and is the only path for a file whose container reported no size.
    private func updateVideoScalingForCurrentSource() {
        applyVideoScaling(width: getInt("video-params/w"), height: getInt("video-params/h"), containerHint: false)
    }

    /// Moves the live scaler options to what MPVOutputPolicy picks for a source size: High Quality on
    /// a UHD source gets the cheaper chroma scaler and one deband pass, and the next smaller file (an
    /// in-place episode load) gets the preset values back. The size is the container's hint when the
    /// file loads, so the relief is in place before the first frame, and the decoded size on every
    /// video reconfiguration after it. A settled state issues no writes, so the second call costs
    /// nothing when the hint was right. A rejected write keeps its old record.
    private func applyVideoScaling(width: Int, height: Int, containerHint: Bool) {
        guard let handle = mpv else { return }
        let target = MPVOutputPolicy.videoScalingOptions(
            preset: appliedVideoUpscaling, platform: .macOS, videoWidth: width, videoHeight: height,
            customOptionKeys: appliedCustomOptionKeys
        )
        let changes = MPVOutputPolicy.scalingOptionChanges(applied: appliedVideoScalingOptions, target: target)
        guard !changes.isEmpty else { return }
        var applied = appliedVideoScalingOptions
        var written: [String] = []
        for change in changes {
            let status = mpv_set_property_string(handle, change.key, change.value)
            guard status >= 0 else {
                mpvLog.error("video scaling option rejected: \(change.key, privacy: .public)=\(change.value, privacy: .public) (\(String(cString: mpv_error_string(status)), privacy: .public))")
                continue
            }
            if let index = applied.firstIndex(where: { $0.key == change.key }) {
                applied[index] = change
            } else {
                applied.append(change)
            }
            written.append("\(change.key)=\(change.value)")
        }
        appliedVideoScalingOptions = applied
        guard !written.isEmpty else { return }
        DiagnosticsLog.log(
            "perf",
            "video scaling preset=\(appliedVideoUpscaling.rawValue) source=\(width)x\(height)\(containerHint ? " container-hint" : "") set \(written.joined(separator: " "))"
        )
    }
    #endif

    #if os(tvOS)
    /// A successful replacement owns a fresh diagnostics generation. The old cscale is
    /// restored before any new file can become eligible, including in-place episode loads.
    private func beginFramePresentationLoad() {
        restoreFramePresentationCscale()
        framePresentationVOPassesWork?.cancel()
        framePresentationVOPassesWork = nil
        framePresentationDiagnostics.end()
        lastReceiptFrameDropsPerMinute = nil   // a new file must not inherit the previous title's drop rate
        framePresentationDropsSustained = false
        framePresentationGeneration &+= 1
        framePresentationLoadedGeneration = nil
        framePresentationStartedGeneration = nil
    }

    private func framePresentationFileLoaded(loadToken: PlayerLoadToken) {
        guard PlayerLoadProvenanceState.accepts(
            callbackToken: loadToken,
            activeToken: activeLoadToken
        ) else { return }
        framePresentationLoadedGeneration = framePresentationGeneration
        startFramePresentationDiagnosticsIfReady()
        updateFramePresentationPolicy()
    }

    private func startFramePresentationDiagnosticsIfReady() {
        guard isFullPlayerPresentation,
              mpv != nil,
              framePresentationLoadedGeneration == framePresentationGeneration,
              framePresentationStartedGeneration != framePresentationGeneration else {
            return
        }
        framePresentationDiagnostics.begin(
            generation: framePresentationGeneration,
            now: ProcessInfo.processInfo.systemUptime,
            frameDropRaw: diagnosticInt(MPVProperty.frameDropCount),
            decoderDropRaw: diagnosticInt(MPVProperty.decoderFrameDropCount)
        )
        framePresentationStartedGeneration = framePresentationGeneration
    }

    private func stopFramePresentationDiagnostics() {
        framePresentationVOPassesWork?.cancel()
        framePresentationVOPassesWork = nil
        framePresentationStartedGeneration = nil
        framePresentationLoadedGeneration = nil
        framePresentationDiagnostics.end()
    }

    private func scheduleFramePresentationTerminalCleanup(
        generation: UInt64,
        loadToken: PlayerLoadToken
    ) {
        guard framePresentationStartedGeneration == generation,
              framePresentationDiagnostics.currentGeneration() == generation,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken,
                activeToken: activeLoadToken
              ) else {
            return
        }
        stopFramePresentationDiagnostics()
        restoreFramePresentationCscale()
    }

    private func restoreFramePresentationCscale() {
        guard !framePresentationRestorePending else { return }
        guard framePresentationMitigationApplied,
              let prior = framePresentationPriorCscale else {
            // `mpv` is set to nil only when this controller permanently tears its
            // handle down. Until then, keep any incomplete state available for a
            // later retry rather than claiming an unverified restoration.
            guard mpv == nil else { return }
            framePresentationPriorCscale = nil
            framePresentationMitigationApplied = false
            return
        }
        guard mpv != nil else {
            framePresentationPriorCscale = nil
            framePresentationMitigationApplied = false
            return
        }

        guard let context = nativeContext else { return }
        framePresentationRestorePending = true
        queue.async { [weak self, context] in
            guard let self else { return }
            let restoreValue = TVOSFramePresentationPolicy.restoreCscaleValue(prior: prior)
            guard let status = context.withBorrow({ handle in
                mpv_set_property_string(handle, "cscale", restoreValue)
            }) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.framePresentationRestorePending = false
                    guard self.mpv == nil else { return }
                    self.framePresentationPriorCscale = nil
                    self.framePresentationMitigationApplied = false
                }
                return
            }

            // Only the status and exact owner cross to the UI; the borrowed pointer does not.
            DispatchQueue.main.async { [weak self, context] in
                guard let self else { return }
                self.framePresentationRestorePending = false
                guard self.framePresentationMitigationApplied,
                      self.framePresentationPriorCscale == prior else {
                    return
                }
                if self.mpv == nil {
                    // stop() has permanently retired the handle. There is no live
                    // property left to restore and no future retry to preserve.
                    self.framePresentationPriorCscale = nil
                    self.framePresentationMitigationApplied = false
                    return
                }
                // A result belongs only to the exact handle on which the setter ran.
                // If a future controller lifecycle ever replaces the live handle,
                // keep the state fail-closed instead of crediting the replacement
                // with an old handle's result.
                guard self.nativeContext === context else { return }
                guard status >= 0 else {
                    self.mpvLog.error(
                        "tvOS frame presentation cscale restore failed: \(String(cString: mpv_error_string(status)), privacy: .public)"
                    )
                    return
                }

                self.framePresentationPriorCscale = nil
                self.framePresentationMitigationApplied = false
                DiagnosticsLog.log(
                    "perf",
                    "tvOS frame presentation restored cscale=\(prior)"
                )
                // A new file can finish loading while the serialized restore is in
                // flight. Re-evaluate it now that the previous state is truly gone.
                self.updateFramePresentationPolicy()
            }
        }
    }

    private func framePresentationDropsBecameSustained(
        generation: UInt64,
        loadToken: PlayerLoadToken
    ) {
        guard framePresentationStartedGeneration == generation,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken,
                activeToken: activeLoadToken
              ) else {
            return
        }
        framePresentationDropsSustained = true
        updateFramePresentationPolicy()
    }

    /// Applies only the single requested runtime property. Every other scaler and
    /// renderer option stays untouched, and an unreadable prior value fails closed.
    private func updateFramePresentationPolicy() {
        guard mpv != nil,
              isFullPlayerPresentation,
              framePresentationLoadedGeneration == framePresentationGeneration,
              framePresentationStartedGeneration == framePresentationGeneration else {
            restoreFramePresentationCscale()
            return
        }
        let input = TVOSFramePresentationPolicy.Input(
            fullPlayer: isFullPlayerPresentation,
            standardQuality: PlaybackSettings.videoUpscaling == .standard,
            videoWidth: getInt("video-params/w"),
            videoHeight: getInt("video-params/h"),
            gamma: getString(MPVProperty.videoParamsGamma) ?? "",
            dolbyVision: contentIsDolbyVision,
            signalPeak: getDouble(MPVProperty.videoParamsSigPeak),
            customOptionKeys: PlaybackSettings.parsedCustomMpvOptions.map { $0.key },
            sustainedDrops: framePresentationDropsSustained || Self.deviceNeedsCheaperChroma
        )
        // The prior read is EMPTY on `.standard` (libplacebo default is unset), and diagnosticString
        // maps empty -> nil. The pure decision treats that nil as the default sentinel and arms,
        // instead of the old guard that bailed on an unreadable prior and so could never arm here.
        let shouldApply = TVOSFramePresentationPolicy.shouldUseBilinearChroma(input)
        let action = TVOSFramePresentationPolicy.armDecision(
            shouldApply: shouldApply,
            alreadyApplied: framePresentationMitigationApplied,
            priorCscale: diagnosticString("cscale") ?? diagnosticString("options/cscale")
        )
        // B-instrument: a one-shot receipt of the chroma arm-decision inputs, so a device capture shows exactly
        // why the mitigation did (or did not) arm, since the observed drops are the chroma mitigation, not the
        // memory clamp. Log only when the decision signature changes so a frequently-run pass does not spam.
        // Instrumentation only: it changes no behavior.
        let armActionName: String
        switch action {
        case .restore: armActionName = "restore"
        case .noChange: armActionName = "noChange"
        case .arm: armActionName = "arm"
        }
        let customScaler = TVOSFramePresentationPolicy.hasCustomRendererOrScaler(input.customOptionKeys)
        let decisionSignature = "\(armActionName)|up=\(input.standardQuality)|\(input.videoWidth)x\(input.videoHeight)|g=\(input.gamma)|dv=\(input.dolbyVision)|sp=\(input.signalPeak)|cs=\(customScaler)|drops=\(input.sustainedDrops)"
        if decisionSignature != lastFramePresentationDecisionSignature {
            lastFramePresentationDecisionSignature = decisionSignature
            DiagnosticsLog.log(
                "perf",
                "tvOS frame presentation decision armAction=\(armActionName) upscaling=\(PlaybackSettings.videoUpscaling.rawValue) vparams=\(input.videoWidth)x\(input.videoHeight) gamma=\(input.gamma.isEmpty ? "na" : input.gamma) dv=\(input.dolbyVision) sigPeak=\(input.signalPeak) customScaler=\(customScaler) sustainedDrops=\(input.sustainedDrops) shouldApply=\(shouldApply)"
            )
        }
        switch action {
        case .restore:
            restoreFramePresentationCscale()
        case .noChange:
            break
        case .arm(let prior):
            guard let handle = mpv else { return }
            let status = mpv_set_property_string(handle, "cscale", "bilinear")
            guard status >= 0 else {
                mpvLog.error(
                    "tvOS frame presentation cscale apply failed: \(String(cString: mpv_error_string(status)), privacy: .public)"
                )
                return
            }
            framePresentationPriorCscale = prior
            framePresentationMitigationApplied = true
            Self.deviceNeedsCheaperChroma = true
            DiagnosticsLog.log(
                "perf",
                "tvOS frame presentation armed gate=production-4k-hdr size=\(input.videoWidth)x\(input.videoHeight) gamma=\(input.gamma) sigPeak=\(input.signalPeak) priorCscale=\(prior)"
            )
        }
    }

    private func scheduleFramePresentationVOPassesSnapshot(
        generation: UInt64,
        loadToken: PlayerLoadToken
    ) {
        guard isFullPlayerPresentation,
              framePresentationStartedGeneration == generation,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken,
                activeToken: activeLoadToken
              ),
              framePresentationVOPassesWork == nil,
              !framePresentationDiagnostics.hasVOPasses(generation: generation) else {
            return
        }
        guard let context = nativeContext else { return }
        let work = DispatchWorkItem { @Sendable [weak self, context] in
            guard let self, self.nativeContext === context else { return }
            context.withBorrow { handle in
                guard self.framePresentationDiagnostics.currentGeneration() == generation,
                      PlayerLoadProvenanceState.accepts(
                        callbackToken: loadToken,
                        activeToken: self.callbackLoadToken(requiresLoadedFile: true)
                      ) else { return }
                self.captureFramePresentationVOPasses(handle: handle, generation: generation)
            }
        }
        framePresentationVOPassesWork = work
        queue.asyncAfter(
            deadline: .now() + Self.framePresentationVOPassesCooldown,
            execute: work
        )
    }

    /// One bounded snapshot shortly after a generation's first drop. Raw sample arrays
    /// and perf-info are intentionally not read.
    private nonisolated func captureFramePresentationVOPasses(
        handle: OpaquePointer,
        generation: UInt64
    ) {
        guard framePresentationDiagnostics.currentGeneration() == generation,
              !framePresentationDiagnostics.hasVOPasses(generation: generation) else {
            return
        }
        let passCount = min(max(
            diagnosticInt("vo-passes/fresh/count", handle: handle) ?? 0,
            0
        ), 16)
        var totalAverageNanoseconds = 0
        var peakNanoseconds = 0
        var slowestPass: String?
        for index in 0..<passCount {
            let average = max(
                0,
                diagnosticInt(
                    "vo-passes/fresh/\(index)/avg",
                    handle: handle
                ) ?? 0
            )
            let peak = max(
                0,
                diagnosticInt(
                    "vo-passes/fresh/\(index)/peak",
                    handle: handle
                ) ?? 0
            )
            totalAverageNanoseconds += average
            if peak > peakNanoseconds {
                peakNanoseconds = peak
                slowestPass = diagnosticString(
                    "vo-passes/fresh/\(index)/desc",
                    handle: handle
                ).map { String($0.prefix(48)) }
            }
        }
        framePresentationDiagnostics.recordVOPasses(
            FramePresentationVOPassesSnapshot(
                count: passCount,
                averageMilliseconds: Double(totalAverageNanoseconds) / 1_000_000,
                peakMilliseconds: Double(peakNanoseconds) / 1_000_000,
                slowest: slowestPass
            ),
            generation: generation
        )
    }

    private func selectedSubtitleFramePresentationInfo()
        -> (codec: String?, source: String) {
        let selectedID = getInt(MPVProperty.sid)
        guard selectedID > 0, diagnosticFlag(MPVProperty.subVisibility) != false else { return (nil, "off") }
        let count = getInt("track-list/count")
        guard count > 0 else { return (nil, "unknown") }
        for index in 0..<count {
            guard getString("track-list/\(index)/type") == "sub",
                  getInt("track-list/\(index)/id") == selectedID else {
                continue
            }
            let source = diagnosticFlag("track-list/\(index)/external")
                .map { $0 ? "external" : "embedded" }
                ?? "unknown"
            return (
                diagnosticString("track-list/\(index)/codec"),
                source
            )
        }
        return (nil, "unknown")
    }
    #endif

    /// Re-derive the dynamic range from the CURRENTLY decoded video params and apply it. Used by the
    /// gamma observer and MPV_EVENT_VIDEO_RECONFIG, neither of which carries a sig-peak value, so it
    /// reads sig-peak fresh. Unlike the sig-peak property-change observer this does NOT depend on a value
    /// delta, so it re-applies HDR on an in-place episode switch even when the new file's mastering peak
    /// equals the previous one's (mpv coalesces equal property values and fires no change event).
    private func reapplyDynamicRange() {
        guard mpv != nil else { return }
        syncDisplayDynamicRange(sigPeak: getDouble(MPVProperty.videoParamsSigPeak))
    }

    /// Force a FULL dynamic-range re-apply after a window/backing swap (macOS native fullscreen enter/exit,
    /// which re-hosts the content view in a new fullscreen window and drops the CAMetalLayer's EDR
    /// activation + color environment). Re-arming the nil sentinel is mandatory: the content range did not
    /// change across the transition, so without it the `range != appliedDynamicRange` guard in
    /// syncDisplayDynamicRange early-returns and the colorspace tag + wantsExtendedDynamicRangeContent are
    /// never re-applied to the new backing (the exact "force a fresh apply" pattern loadFile/teardown use).
    /// Cheap and idempotent for SDR content (re-tags nil colorspace + EDR off). Called by the macOS chrome
    /// from the didEnter/didExitFullScreen notification handlers; harmless from any other window change.
    func resyncDynamicRangeForWindowChange() {
        appliedDynamicRange = nil
        reapplyDynamicRange()
    }

    /// Whether the current display can actually present HDR. Drives the Auto tone-map mode. On tvOS the
    /// Apple TV switches the connected display into HDR for HDR content itself (HDRDisplayMode below), so
    /// Auto leaves HDR alone there and only the manual On mode forces SDR.
    private func displaySupportsHDR() -> Bool {
        #if os(iOS)
        return (view.window?.screen.potentialEDRHeadroom ?? 1.0) > 1.0
        #elseif os(macOS)
        return (view.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        #else
        return true
        #endif
    }

    private func syncDisplayDynamicRange(sigPeak: Double) {
        guard let handle = mpv else { return }
        let gamma = getString(MPVProperty.videoParamsGamma) ?? ""
        #if os(tvOS)
        updateFramePresentationPolicy()
        #endif
        var range: ContentDynamicRange
        if gamma == "hlg" {
            range = .hlg
        } else if gamma == "pq" || sigPeak > 1.0 {
            range = .hdr10
        } else if contentIsDolbyVision && gamma.isEmpty && sigPeak <= 1.0 {
            // Demote-to-libmpv edge (#148): a DV/HDR title that just fell back from the AVPlayer remux lane
            // runs this the FIRST time before mpv has probed the stream (the first videoParamsSigPeak observer
            // fires with sigPeak=0.0 and gamma still empty). This branch used to treat the bare
            // `contentIsDolbyVision` text-parsed Boolean as proof the eventual frames are PQ/BT.2020 and seed
            // HDR10 immediately - unsafe: a title labelled Dolby Vision can be Profile 5, which has no
            // independently playable HDR10-compatible base layer, so pre-tagging it HDR10 before any real
            // decoded evidence exists can present a genuine green/purple matrix error as if it were correct
            // HDR10 output. Consult the profile-aware descriptor instead of assuming the label is proof.
            switch DVPlaybackPolicy.dolbyVisionFallbackOutput(
                contentIsDolbyVision: contentIsDolbyVision,
                info: dolbyVisionFallbackInfo,
                // The libmpv/libplacebo lane only ever tone-maps Dolby Vision to a PQ base layer (see the
                // .dolbyVision case comment below); it has no true DV output path to map into.
                mappedDolbyVisionAvailable: false
            ) {
            case .hdr10, .mappedDolbyVision:
                // A proven HDR10-compatible base layer (e.g. Profile 8.1). The frames ARE PQ, so seed HDR10
                // up front instead of a transient SDR tag. The later real-params apply (gamma=pq,
                // sigPeak~4.9) resolves to the same .hdr10 and no-ops on the `range != appliedDynamicRange`
                // guard below, so there is no second mode switch.
                range = .hdr10
            case .waitForDecodedParameters, .rejectAndHopSource:
                // No decoded evidence and no proven-compatible base layer. Apply NOTHING: do not set
                // target-trc/target-prim, do not tag the layer colourspace, and do not request a tvOS
                // display mode yet. Falling through to `.sdr` here would be the same kind of guess in the
                // other direction (a Profile 5 title is not proven SDR either); leaving `appliedDynamicRange`
                // untouched means the next sig-peak/gamma callback, once mpv actually decodes, makes the
                // real decision instead of this one guessing it.
                DiagnosticsLog.log(
                    "dv",
                    "libmpv pre-probe: no decoded params and no proven base-layer compatibility "
                        + "(dv=\(contentIsDolbyVision) profile=\(dolbyVisionFallbackInfo.profile.map(String.init) ?? "?") "
                        + "blHDR10Compat=\(dolbyVisionFallbackInfo.baseLayerHDR10Compatible.map(String.init) ?? "?")); "
                        + "deferring colour/display-mode apply")
                return
            }
        } else {
            range = .sdr
        }
        // Dolby Vision / HDR handling. Auto (default) tone-maps HDR/DV to SDR only when the display can't
        // actually show HDR (so a non-HDR screen no longer renders HDR washed-out, and a capable screen
        // still gets real HDR). On always tone-maps (the manual DV Profile 7 green/purple fix); Off never
        // does. Migrates the old forceSDRTonemap bool: on -> "on", off -> "auto".
        if range != .sdr {
            let mode = UserDefaults.standard.string(forKey: "stremiox.hdrToneMapMode")
                ?? (UserDefaults.standard.bool(forKey: "stremiox.forceSDRTonemap") ? "on" : "auto")
            let forceSDR: Bool
            switch mode {
            case "on":  forceSDR = true
            case "off": forceSDR = false
            default:    forceSDR = !displaySupportsHDR()   // auto
            }
            if forceSDR {
                DiagnosticsLog.log("mpv", "HDR tone-map (mode=\(mode)) -> \(range.rawValue) to SDR")
                range = .sdr
            }
        }
#if os(tvOS)
        if keepsDisplayMode { range = .sdr }   // without a mode switch the picture has to be tone-mapped
        // HONEST OUTPUT: the mpv lane decodes/tone-maps Dolby Vision to PQ pixels, so it requests HDR10 and
        // NEVER the panel's Dolby Vision mode. An earlier build promoted .hdr10 -> .dolbyVision here when the
        // stream was DV-flagged; that flips the TV into real DV mode over tone-mapped PQ pixels ("fake Dolby
        // Vision", the behavior other players are criticized for), and decoded-pixel pipelines deliberately
        // downgrade DV requests to HDR10 for exactly this reason. The DV badge is earned only by the AVPlayer
        // remux lane, which carries the genuine bitstream to VideoToolbox. The breadcrumb for it is emitted
        // AFTER the transition guard below, so it logs once per actual transition, not on every re-derive.
#endif
        guard range != appliedDynamicRange else { return }
        appliedDynamicRange = range
        #if os(tvOS)
        // A13: one breadcrumb per real HDR10 transition (it fired 4x in 91ms when it sat above the guard).
        if contentIsDolbyVision, range == .hdr10 {
            DiagnosticsLog.log("dv", "Dolby Vision source tag on libmpv, requesting HDR10 rendering")
        }
        #endif

        // Synchronous breadcrumbs: if any of these statements kills the process
        // (MoltenVK owns the layer's drawables and mid-stream colorspace changes
        // are crash-suspect territory), the last line in diagnostics.log names it.
        let trc = (range == .hdr10 || range == .dolbyVision) ? "pq" : (range == .hlg ? "hlg" : "auto")
        let prim = range == .sdr ? "auto" : "bt.2020"
        DiagnosticsLog.logSync("mpv", "applying target-trc=\(trc)")
        checkError(mpv_set_property_string(handle, "target-trc", trc))
        DiagnosticsLog.logSync("mpv", "applying target-prim=\(prim)")
        checkError(mpv_set_property_string(handle, "target-prim", prim))
        DiagnosticsLog.logSync("mpv", "tagging layer colorspace for \(range.rawValue)")
        switch range {
        case .hdr10: metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        case .hlg:   metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        case .sdr:   metalLayer.colorspace = nil
        // The libmpv lane tone-maps Dolby Vision through its PQ path and reports .hdr10 for it, so it never
        // actually produces .dolbyVision here; map it to the PQ colorspace defensively (true DV plays on the
        // AVPlayer remux lane, which owns the .dolbyVision display-mode request).
        case .dolbyVision: metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        }
        #if os(iOS) || os(macOS)
        // EDR is APP-ASSERTED here, never left to MoltenVK. MoltenVK sets
        // wantsExtendedDynamicRangeContent=true only as a one-time side effect of building the swapchain
        // (from the vo thread; see MetalLayer's override), so it is not re-assertable: on macOS, entering
        // native fullscreen moves the content into a NEW fullscreen window/backing store, which drops the
        // layer's EDR activation, and with nothing re-asserting it the PQ/HLG pixels present as SDR (the
        // washed-out fullscreen HDR/DV report). Setting it alongside the colorspace tag makes the whole
        // output chain deterministic and re-appliable via resyncDynamicRangeForWindowChange(). The MetalLayer
        // setter override is main-thread-safe (async hop when needed). tvOS has no EDR layer control at all
        // (HDR rides HDRDisplayMode below).
        metalLayer.wantsExtendedDynamicRangeContent = (range != .sdr)
        #endif
        DiagnosticsLog.logSync("mpv", "layer colorspace tagged")
        mpvLog.log("requested range → \(range.rawValue, privacy: .public) (gamma=\(gamma, privacy: .public) sigPeak=\(sigPeak, privacy: .public))")
        DiagnosticsLog.log("mpv", "requested range → \(range.rawValue) (gamma=\(gamma) sigPeak=\(sigPeak))")

#if os(tvOS)
        // Ambient hero previews (#44, startMuted) must NEVER drive the panel's display mode: assigning
        // preferredDisplayCriteria renegotiates the HDMI link and blanks the screen, so a Home/Detail
        // scroll that mounts one preview after another read as constant flicker on device. The preview
        // keeps its layer colorspace tagging above (per-layer compositing, no HDMI effect); only genuine
        // full-screen playback may switch the display. The main player never sets startMuted, so real
        // HDR10/HLG output on the mpv lane is unchanged.
        if startMuted || keepsDisplayMode {
            DiagnosticsLog.log("hdr", "display switch suppressed: \(startMuted ? "muted hero preview" : "trailer") never drives the panel mode")
        } else {
            HDRDisplayMode.claimDisplay(for: self)
            // Deinterlacing shows every field as a picture of its own. At the file's rate the television would take
            // only each second one, and the full queue would hold the picture behind the sound.
            let requested = HDRDisplayMode.request(range,
                fps: getDouble("container-fps") * (getFlag("deinterlace-active") ? 2 : 1),
                width: getInt("video-params/w"),
                height: getInt("video-params/h"),
                in: view.window)
            // A decoded frame can precede HDMI Start by several frames. Stop
            // at the accepted match request, before the output goes black.
            if requested, !HDRDisplayMode.nativeDisplaySwitchSettled {
                holdForDisplaySwitch { HDRDisplayMode.nativeDisplaySwitchSettled }
            }
        }
#endif
    }
    
    func play() {
        if seekEOFTerminalPark.updateIntent(paused: false) { return }
        if let owner = activeLoadToken,
           seekEOFRecovery.updateTransportIntent(owner: owner, paused: false) != nil {
            return
        }
        if setFlag(MPVProperty.pause, false), let owner = activeLoadToken {
            cacheFlushFlight.updateTransportIntent(owner: owner, paused: false)
        }
    }

    /// Internal EOF repair temporarily pauses the core; replacement recovery must carry the
    /// viewer's latest transport intent rather than that implementation pause.
    var requestedPauseIntent: Bool {
        seekEOFTerminalPark.pausedIntent ?? seekEOFRecovery.current?.wasPaused ?? getFlag(MPVProperty.pause)
    }
    
    func pause() {
        if seekEOFTerminalPark.updateIntent(paused: true) { return }
        if let owner = activeLoadToken,
           seekEOFRecovery.updateTransportIntent(owner: owner, paused: true) != nil {
            return
        }
        if setFlag(MPVProperty.pause, true), let owner = activeLoadToken {
            cacheFlushFlight.updateTransportIntent(owner: owner, paused: true)
        }
    }

    /// A new viewer seek cancels the recovery transaction, including its temporary forced pause. Restore the
    /// latest Play/Pause action before issuing the new seek so it captures the real user intent and cannot hang.
    private func supersedeSeekEOFRecoveryForExplicitSeek() {
        seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
        let hadForcedRecovery = seekEOFRecovery.current.map {
            switch $0.phase {
            case .awaitingReloadFile, .awaitingReloadSeekEvent, .awaitingReloadPosition: return true
            default: return false
            }
        } ?? false
        if let intent = seekEOFRecovery.supersedeForNewExplicitSeek(), hadForcedRecovery {
            setFlag(MPVProperty.pause, intent.wasPaused)
            DiagnosticsLog.log("player", "seek-eof-recovery superseded generation=\(intent.transportGeneration) loadToken=\(intent.owner.hashValue)")
        }
    }

    /// A viewer-controlled seek supersedes a cache-maintenance reanchor before it can reissue an old target.
    private func cancelCacheReanchorForExplicitSeek() {
        loadTokenLock.lock()
        freshOrigin.supersede()
        loadTokenLock.unlock()
        #if os(tvOS)
        cancelSeekRefillWatchdog()
        lastOutOfWindowSeekTarget = nil
        #endif
        guard let owner = callbackLoadToken(requiresLoadedFile: true) else { return }
        if let canceled = cacheFlushFlight.reset(owner: owner) {
            finishCacheFlushFlight(canceled)
            DiagnosticsLog.log("player", "cache-reanchor canceled by explicit seek loadToken=\(owner.hashValue)")
        }
        #if os(tvOS)
        releaseSeekCacheHoldIfArmed()
        #endif
    }

    func seek(to seconds: Double) {
        if multipartPlayback?.seek(seconds, on: self) == true { return }
        retirePendingTrailerPreparation()
        cancelCacheReanchorForExplicitSeek()
        supersedeSeekEOFRecoveryForExplicitSeek()
        seekLeavesPrefetchCache(target: seconds)
        // Mark this as a USER seek so the disk-cache read-ahead ramp does not misread the keyframe re-decode drop
        // burst as fill starvation (#202). Marshalled on `queue` to serialize with the ramp step's read/clear.
        queue.async { [weak self] in self?.userSeekedSinceRampSample = true }
        #if os(tvOS)
        // Only arm the cache-empty hold when the target lands OUTSIDE the currently buffered window. An in-window
        // scrub (a short hop while the forward cache holds minutes) is a cheap in-cache seek: arming there would
        // needlessly dump that buffer and stall ~2s refilling from the network (the scrub-forward stall, worst on
        // remote/aiostreams sources).
        let needsSeekRefill = seekTargetOutsideCache(seconds)
        if needsSeekRefill {
            armSeekCacheHold()   // out-of-window jump empties the forward cache; hold so the AO resumes once on a refilled cache
            lastOutOfWindowSeekTarget = seconds
        }
        #endif
        let owner = callbackLoadToken(requiresLoadedFile: true)
        let wasPaused = getFlag(MPVProperty.pause)
        let duration = getDouble(MPVProperty.duration)
        command("seek", args: [String(seconds), "absolute"], returnValueCallback: { [weak self] status in
            guard let self else { return }
            #if os(tvOS)
            if status < 0 || owner == nil { self.releaseSeekCacheHoldIfArmed() }
            #endif
            guard status >= 0, let owner else { return }
            #if os(tvOS)
            if needsSeekRefill { self.armSeekRefillWatchdog(owner: owner) }
            #endif
            self.seekEOFRecovery.begin(
                owner: owner, target: seconds, wasPaused: wasPaused, duration: duration, origin: .viewer,
                now: ProcessInfo.processInfo.systemUptime
            )
        })
    }

    /// Apply a saved Continue Watching offset after the player has produced its first frame.
    ///
    /// This is intentionally not a viewer scrub.  The ordinary absolute-seek route marks a user seek,
    /// and, on tvOS, may empty the forward cache and park output until a cold mid-file range refill
    /// completes.  A stored resume must be allowed to fail independently of presentation, so it issues
    /// the same mpv command without adopting that manual-scrub cache hold/watchdog transaction.
    func seekForResume(to seconds: Double) {
        seekForResume(to: seconds, recoverEOF: true)
    }

    // Trailer recovery already changed rendition. Reopening the same broken
    // transport after the resume seek would bypass the presentation's budget.
    func seekForTrailerResume(to seconds: Double) {
        seekForResume(to: seconds, recoverEOF: false)
    }

    private func seekForResume(to seconds: Double, recoverEOF: Bool) {
        if multipartPlayback?.seek(seconds, on: self, resume: true) == true { return }
        retirePendingTrailerPreparation()
        cancelCacheReanchorForExplicitSeek()
        supersedeSeekEOFRecoveryForExplicitSeek()
        let owner = callbackLoadToken(requiresLoadedFile: true)
        let wasPaused = getFlag(MPVProperty.pause)
        let duration = getDouble(MPVProperty.duration)
        command("seek", args: [String(seconds), "absolute"], returnValueCallback: { [weak self] status in
            DiagnosticsLog.log("playback", "resume seek command target=\(seconds) status=\(status)")
            guard recoverEOF, let self, status >= 0, let owner else { return }
            self.seekEOFRecovery.begin(
                owner: owner, target: seconds, wasPaused: wasPaused, duration: duration, origin: .resume,
                now: ProcessInfo.processInfo.systemUptime)
        })
    }

    /// Capture immediately after issuing seekForResume. A refused command, manual seek, or
    /// different source cannot acquire this watchdog's destination.
    func resumeSeekRecoveryTicket(target: Double, owner: PlayerLoadToken) -> MPVResumeSeekTicket<PlayerLoadToken>? {
        guard let intent = seekEOFRecovery.current, intent.owner == owner,
              intent.origin == .resume, intent.target == target else { return nil }
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        guard loadProvenance.callbackToken(requiresLoadedFile: true) == owner,
              let ticket = latestAcceptedAbsoluteSeek, ticket.owner == owner,
              ticket.target == target else { return nil }
        return ticket
    }

    /// A native read at the original deadline, before any recovery command changes the evidence.
    /// Does not relax restart/EOF settlement or infer failure from a synthetic target timestamp.
    func failedResumeSeekTarget(ticket: MPVResumeSeekTicket<PlayerLoadToken>,
                                confirmedPosition: Double, landingTolerance: Double) -> Double? {
        guard let handle = mpv else { return nil }
        loadTokenLock.lock()
        let owner = loadProvenance.callbackToken(requiresLoadedFile: true)
        guard owner == ticket.owner,
              latestAcceptedAbsoluteSeek?.generation == ticket.generation else {
            loadTokenLock.unlock()
            return nil
        }
        let snapshot = nativeSeekSnapshot(handle: handle)
        let transport = MPVSeekTransportDiagnostic.read(from: handle)
        guard let evidence = seekSettlement.evidenceForLatestCommand(
            owner: ticket.owner, generation: ticket.generation,
            seeking: snapshot.seeking, eofReached: snapshot.eof
        ) else {
            loadTokenLock.unlock()
            return nil
        }
        let target = MPVResumeSeekRecoveryPolicy.target(
            ticket: ticket, activeOwner: owner, evidence: evidence, playbackRequested: !requestedPauseIntent,
            nativePaused: snapshot.paused, nativeSeeking: snapshot.seeking, nativeEOF: snapshot.eof,
            confirmedPosition: confirmedPosition, landingTolerance: landingTolerance)
        loadTokenLock.unlock()
        DiagnosticsLog.log("playback", "seek-native deadline load=\(ticket.owner.hashValue) seek=\(ticket.generation) target=\(ticket.target) recover=\(target != nil) \(snapshot.receipt) \(transport.receipt)")
        return target
    }

    /// A parked recovery cannot advance from a preceding keyframe. Admit only the loaded
    /// replacement, and request an exact frame without the viewer-scrub cache hold.
    func durationForPausedRecovery(owner: PlayerLoadToken) -> Double? {
        guard activeLoadToken == owner, callbackLoadToken(requiresLoadedFile: true) == owner else { return nil }
        let duration = getDouble(MPVProperty.duration)
        return duration.isFinite && duration > 0 ? duration : nil
    }

    func seekForPausedRecovery(to seconds: Double, owner: PlayerLoadToken) -> Bool {
        retirePendingTrailerPreparation()
        guard seconds.isFinite, activeLoadToken == owner,
              callbackLoadToken(requiresLoadedFile: true) == owner else { return false }
        cancelCacheReanchorForExplicitSeek()
        supersedeSeekEOFRecoveryForExplicitSeek()
        let wasPaused = getFlag(MPVProperty.pause)
        let duration = getDouble(MPVProperty.duration)
        var accepted = false
        command("seek", args: [String(seconds), "absolute+exact"], returnValueCallback: { [weak self] status in
            guard let self, status >= 0, self.activeLoadToken == owner else { return }
            accepted = true
            self.seekEOFRecovery.begin(
                owner: owner, target: seconds, wasPaused: wasPaused, duration: duration, origin: .resume,
                now: ProcessInfo.processInfo.systemUptime)
        })
        return accepted
    }

    /// Relative seek (e.g. -10 / +10), used by the tvOS remote's left/right. Apply the same cache-window
    /// decision as an absolute scrub: a ten-second backward hop can exceed the small back buffer.
    func seek(by seconds: Double) {
        if multipartPlayback?.seek(seconds, on: self, relative: true) == true { return }
        retirePendingTrailerPreparation()
        cancelCacheReanchorForExplicitSeek()
        supersedeSeekEOFRecoveryForExplicitSeek()
        seekLeavesPrefetchCache(target: getDouble(MPVProperty.timePos) + seconds)
        // Mark this as a USER seek (the tvOS remote's directional hop routes here via hiddenSeek) so the disk-cache
        // read-ahead ramp does not misread the keyframe re-decode drop burst as fill starvation (#202). Marshalled
        // on `queue` to serialize with the ramp step's read/clear.
        queue.async { [weak self] in self?.userSeekedSinceRampSample = true }
        let owner = callbackLoadToken(requiresLoadedFile: true)
        let position = getDouble(MPVProperty.timePos)
        let target = max(0, position + seconds)
        let wasPaused = getFlag(MPVProperty.pause)
        let duration = getDouble(MPVProperty.duration)
        #if os(tvOS)
        let needsSeekRefill = position.isFinite && seconds.isFinite && target.isFinite && seekTargetOutsideCache(target)
        if needsSeekRefill {
            armSeekCacheHold()
            lastOutOfWindowSeekTarget = target
        }
        #endif
        command("seek", args: [String(format: "%.1f", seconds), "relative"], returnValueCallback: { [weak self] status in
            guard let self else { return }
            #if os(tvOS)
            if status < 0 || owner == nil { self.releaseSeekCacheHoldIfArmed() }
            #endif
            guard status >= 0, let owner, position.isFinite, seconds.isFinite else { return }
            #if os(tvOS)
            if needsSeekRefill { self.armSeekRefillWatchdog(owner: owner) }
            #endif
            self.seekEOFRecovery.begin(
                owner: owner, target: target, wasPaused: wasPaused, duration: duration, origin: .viewer,
                now: ProcessInfo.processInfo.systemUptime)
        })
    }

    /// A local NNTP load assembles articles on this device, unlike an already-served HTTP file.
    /// Let mpv prebuffer/rebuffer a cushion automatically without changing the viewer's pause property.
    /// mpv releases early at EOF or its byte cap, so short/high-bitrate inputs cannot wait for an
    /// impossible duration. Every accepted source replacement resets this profile.
    private var cachePauseWaitSeconds = 1.0

    /// The local-starvation watchdog samples raw decoder state, never the chrome's resume floor.
    /// Seek generation also catches a complete backward/forward seek between watchdog polls.
    func localNNTPPlaybackSample(owner: PlayerLoadToken) -> LocalNNTPPlaybackSample? {
        guard let handle = mpv else { return nil }
        loadTokenLock.lock()
        defer { loadTokenLock.unlock() }
        guard loadProvenance.callbackToken(requiresLoadedFile: true) == owner else { return nil }
        let settled = seekSettlement.evidence(
            owner: owner, seeking: diagnosticFlag("seeking", handle: handle),
            eofReached: diagnosticFlag("eof-reached", handle: handle))
        return LocalNNTPPlaybackSample(
            position: diagnosticDouble(MPVProperty.timePos, handle: handle),
            cachedAhead: diagnosticDouble("demuxer-cache-duration", handle: handle),
            pausedForCache: diagnosticFlag("paused-for-cache", handle: handle),
            playbackRequested: !requestedPauseIntent,
            seekSettled: settled.settled, seekGeneration: settled.generation)
    }

    #if os(tvOS)
    /// True while the one-shot post-seek cache hold is armed for an in-flight cache-emptying seek
    /// (a scrub commit, or the demuxer refresh-seek an audio/subtitle track change triggers).
    /// Main-thread only: armed from the UI's seek/track calls, released via a main hop from the
    /// event drain (mirroring pausedStateChanged).
    private nonisolated var seekCacheHoldArmed: Bool {
        get { native.read { $0.seekCacheHoldArmed } }
        set { native.update { $0.seekCacheHoldArmed = newValue } }
    }

    /// Bounded, progress-aware watchdog for the OUT-OF-WINDOW scrub refill. An out-of-window jump empties the
    /// forward cache and then refills from a cold mid-file range read; on some sources (slow debrid CDN edges)
    /// that read resyncs slowly or wedges outright - paused-for-cache never clears and the vo never draws again
    /// (the scrub-back/forth stall). This retries the SAME seek a bounded number of times when the refill shows
    /// no forward-cache growth across a wedge window, so a wedged refill recovers in seconds instead of waiting
    /// on the ~30s mid-play stall reload. Same one-shot lifetime as the cache hold: armed by the out-of-window
    /// seek, cancelled on the pausedForCache=false release edge / loadFile / teardown. Main-thread only.
    private var seekRefillWatchdogWork: DispatchWorkItem?
    private var seekRefillWatchdogGeneration: UInt64 = 0
    private var seekRefillOwner: PlayerLoadToken?
    private var seekRefillCommandGeneration: UInt64?
    private var lastOutOfWindowSeekTarget: Double?
    private var seekRefillRecoveriesThisSeek = 0
    private static let seekRefillWedgeWindowSecs: TimeInterval = 4   // no cache growth + still paused-for-cache => wedged
    private static let seekRefillProgressEpsilonSecs = 0.10          // buffered-ahead growth that proves the refill is live
    private static let seekRefillMaxRecoveries = 2                   // reseeks before deferring to the mid-play stall reload

    /// Conservative back window (seconds) still expected in the demuxer back-buffer: demuxer-max-back-bytes is
    /// small on tvOS (a handful of seconds at 4K bitrates), so a small back-scrub within this stays in cache and
    /// needs no hold.
    private let seekBackInCacheGuardSecs = 5.0

    /// True when an absolute seek target falls outside the demuxer's currently buffered window, so the seek
    /// empties the forward cache and needs the post-seek hold. A target inside [pos - backGuard, pos +
    /// forwardCached] is served from cache with no refill and must NOT arm the hold: that unnecessary dump is the
    /// scrub-forward stall. No cache sampled -> treat as out-of-window (safe: keeps the hold).
    private func seekTargetOutsideCache(_ target: Double) -> Bool {
        guard mpv != nil else { return true }
        let pos = getDouble(MPVProperty.timePos)
        let forwardCached = getDouble("demuxer-cache-duration")   // seconds buffered ahead of the playhead
        guard forwardCached > 0 else { return true }
        let forwardEdge = pos + max(0, forwardCached - 2)         // leave the last ~2s so a near-edge landing still refills cleanly
        let backEdge = pos - seekBackInCacheGuardSecs
        return target > forwardEdge || target < backEdge
    }

    /// Arm the post-seek cache hold for the seek about to be issued: hold playback in the normal
    /// buffering state until `cache-pause-wait` seconds are cached, so the avfoundation AO resumes
    /// ONCE on a refilled cache instead of stuttering through the refill (the crackly/distorted
    /// audio after scrubs and track changes; see the setupMpv comment). One-shot by design: setting
    /// these options globally at setup held EVERY playback start and doubled every ordinary mid-play
    /// rebuffer's wait. Released by releaseSeekCacheHoldIfArmed() once playback resumes (the
    /// pausedForCache=false edge), and defensively by loadFile so a lingering hold can never slow a
    /// fresh start. The muted hero-preview instance never arms, so its ambient clip keeps starting
    /// instantly.
    private func armSeekCacheHold() {
        guard !startMuted, mpv != nil else { return }
        seekCacheHoldArmed = true
        setString("cache-pause-initial", "yes")
        setString("cache-pause-wait", String(max(1.5, cachePauseWaitSeconds)))
    }

    /// Put the cache-pause options back to their fast defaults once the held seek's playback has
    /// resumed (or, from loadFile, before a fresh start: a hold armed by a seek that never dipped
    /// into pausedForCache would otherwise linger onto the next file).
    private func releaseSeekCacheHoldIfArmed() {
        guard seekCacheHoldArmed else { return }
        seekCacheHoldArmed = false
        cancelSeekRefillWatchdog()   // the refill reached cache-pause-wait and playback resumed: the wedge net is done
        guard mpv != nil else { return }
        setString("cache-pause-initial", cachePauseWaitSeconds > 1 ? "yes" : "no")
        setString("cache-pause-wait", String(cachePauseWaitSeconds))
    }

    /// A queued buffering-end edge from before a newer scrub cannot release that scrub's hold.
    /// Track-change holds without a viewer watchdog retain their ordinary buffering-end behavior.
    private func releaseSeekCacheHoldAfterBuffering(owner: PlayerLoadToken, commandGeneration: UInt64?, seekObserved: Bool) {
        guard callbackLoadToken(requiresLoadedFile: true) == owner,
              diagnosticFlag(MPVProperty.pausedForCache) == false else { return }
        if let refillOwner = seekRefillOwner {
            guard refillOwner == owner, seekObserved,
                  commandGeneration == seekRefillCommandGeneration,
                  let command = seekRefillCommandState(owner: owner),
                  command.generation == seekRefillCommandGeneration,
                  command.observed else { return }
        }
        releaseSeekCacheHoldIfArmed()
    }

    /// Arm the bounded refill watchdog for the out-of-window seek just issued. Cancels any prior arm (a new
    /// scrub supersedes the old refill), resets the recovery budget, and starts the progress-aware poll.
    private func armSeekRefillWatchdog(owner: PlayerLoadToken) {
        guard !startMuted, mpv != nil,
              callbackLoadToken(requiresLoadedFile: true) == owner,
              let command = seekRefillCommandState(owner: owner) else {
            releaseSeekCacheHoldIfArmed()
            return
        }
        seekRefillWatchdogGeneration &+= 1
        seekRefillWatchdogWork?.cancel(); seekRefillWatchdogWork = nil
        seekRefillOwner = owner
        seekRefillCommandGeneration = command.generation
        seekRefillRecoveriesThisSeek = 0
        scheduleSeekRefillWatchdogCheck(
            generation: seekRefillWatchdogGeneration,
            lastCacheSample: nil
        )
    }

    private func cancelSeekRefillWatchdog() {
        seekRefillWatchdogWork?.cancel(); seekRefillWatchdogWork = nil
        seekRefillWatchdogGeneration &+= 1
        seekRefillOwner = nil
        seekRefillCommandGeneration = nil
    }

    /// Command admission is not the asynchronous native SEEK boundary. Native refresh events
    /// may advance the transport generation, but only a new accepted command supersedes this flight.
    private func seekRefillCommandState(owner: PlayerLoadToken) -> (generation: UInt64, observed: Bool)? {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        guard seekSettlement.owner == owner,
              let generation = seekSettlement.lastAcceptedCommandGeneration,
              let attempt = seekSettlement.current else { return nil }
        return (generation, attempt.phase != .awaitingSeek)
    }

    private func scheduleSeekRefillWatchdogCheck(generation: UInt64, lastCacheSample: Double?) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mpv != nil,
                  self.seekRefillWatchdogGeneration == generation,
                  self.seekCacheHoldArmed else { return }   // hold released => refill succeeded, the watchdog is done
            guard let owner = self.seekRefillOwner,
                  self.callbackLoadToken(requiresLoadedFile: true) == owner,
                  let command = self.seekRefillCommandState(owner: owner),
                  command.generation == self.seekRefillCommandGeneration else {
                self.releaseSeekCacheHoldIfArmed()
                return
            }
            if self.getFlag(MPVProperty.pause) || !command.observed {
                self.scheduleSeekRefillWatchdogCheck(generation: generation, lastCacheSample: nil)
                return
            }
            let stillBuffering = self.diagnosticFlag(MPVProperty.pausedForCache)
            // A live refill is pulling bytes: the buffered-ahead edge grows. Only a genuine wedge - still
            // paused-for-cache AND no forward-cache growth across the whole window - is retried, so a healthy but
            // slow refill is never clobbered (mirrors the progress-aware start watchdog).
            if stillBuffering == false {
                self.releaseSeekCacheHoldIfArmed()
                return
            }
            guard stillBuffering == true,
                  let forwardCache = self.diagnosticDouble("demuxer-cache-duration"),
                  forwardCache.isFinite, forwardCache >= 0 else {
                self.scheduleSeekRefillWatchdogCheck(generation: generation, lastCacheSample: nil)
                return
            }
            // A command returns before its old cache is discarded. Never compare the new range
            // with that old payload, and never count paused/unknown observations as a wedge window.
            guard let lastCacheSample, forwardCache >= lastCacheSample else {
                self.scheduleSeekRefillWatchdogCheck(generation: generation, lastCacheSample: forwardCache)
                return
            }
            if forwardCache > lastCacheSample + Self.seekRefillProgressEpsilonSecs {
                self.scheduleSeekRefillWatchdogCheck(generation: generation, lastCacheSample: forwardCache)
                return
            }
            guard self.seekRefillRecoveriesThisSeek < Self.seekRefillMaxRecoveries,
                  let target = self.lastOutOfWindowSeekTarget else {
                self.mpvLog.log("seek refill watchdog: wedged refill not recovered (budget spent); deferring to stall reload")
                return
            }
            self.seekRefillRecoveriesThisSeek += 1
            self.mpvLog.log("seek refill watchdog: refill wedged at \(String(format: "%.2f", forwardCache), privacy: .public)s buffered; reseek #\(self.seekRefillRecoveriesThisSeek, privacy: .public) to \(Int(target), privacy: .public)s")
            // Re-issue the SAME absolute seek: a fresh demuxer seek drops the stuck cold-range read and reopens
            // it, which is what unsticks a slow-resyncing mid-file range. Bounded; the mid-play stall watchdog
            // remains the ultimate backstop.
            self.command("seek", args: [String(target), "absolute"], returnValueCallback: { [weak self] status in
                guard let self, self.seekRefillWatchdogGeneration == generation else { return }
                guard status >= 0,
                      self.callbackLoadToken(requiresLoadedFile: true) == owner,
                      let accepted = self.seekRefillCommandState(owner: owner) else {
                    self.releaseSeekCacheHoldIfArmed()
                    return
                }
                self.seekRefillCommandGeneration = accepted.generation
                self.scheduleSeekRefillWatchdogCheck(generation: generation, lastCacheSample: nil)
            })
        }
        seekRefillWatchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.seekRefillWedgeWindowSecs, execute: work)
    }
    #endif

    private func getDouble(_ name: String) -> Double {
        guard let handle = mpv else { return 0.0 }
        var data = Double()
        mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &data)
        return data
    }
    
    private func getString(_ name: String) -> String? {
        guard let handle = mpv else { return nil }
        return getString(name, handle: handle)
    }

    private nonisolated func getString(_ name: String, handle: OpaquePointer) -> String? {
        let cstr = mpv_get_property_string(handle, name)
        let str: String? = cstr == nil ? nil : String(cString: cstr!)
        mpv_free(cstr)
        return str
    }
    
    private func getFlag(_ name: String) -> Bool {
        #if os(tvOS)
        if name == MPVProperty.pause, let requested = displayHold.requestedPause { return requested }
        #endif
        guard let handle = mpv else { return false }   // teardown nils mpv; a late togglePause() must not pass NULL to libmpv
        return getFlag(name, handle: handle)
    }

    private nonisolated func getFlag(_ name: String, handle: OpaquePointer) -> Bool {
        var data = Int32()   // MPV_FORMAT_FLAG is a 4-byte C int, not Int/Int64; an 8-byte read only works by little-endian luck
        mpv_get_property(handle, name, MPV_FORMAT_FLAG, &data)
        return data > 0
    }
    
    @discardableResult
    private func setFlag(_ name: String, _ flag: Bool) -> Bool {
        guard let handle = mpv else { return false }
        #if os(tvOS)
        if name == MPVProperty.pause {
            restoreDisplayPlayOnLoad = false
            if displayHold.updateIntent(paused: flag) {
                emit(name, flag, loadToken: activeLoadToken)
                return true
            }
        }
        #endif
        var data: Int32 = flag ? 1 : 0   // MPV_FORMAT_FLAG is a 4-byte C int; write exactly 4 bytes, not 8
        return mpv_set_property(handle, name, MPV_FORMAT_FLAG, &data) >= 0
    }

    private func getInt(_ name: String) -> Int {
        guard let handle = mpv else { return 0 }
        return getInt(name, handle: handle)
    }

    private nonisolated func getInt(_ name: String, handle: OpaquePointer) -> Int {
        var data = Int64()
        mpv_get_property(handle, name, MPV_FORMAT_INT64, &data)
        return Int(data)
    }

    /// Optional property reads used only by the low-rate performance receipt.
    /// Unlike the player-facing helpers, these preserve "unsupported" as nil.
    private func diagnosticDouble(_ name: String) -> Double? {
        guard let handle = mpv else { return nil }
        return diagnosticDouble(name, handle: handle)
    }

    private nonisolated func diagnosticDouble(_ name: String, handle: OpaquePointer) -> Double? {
        if name.hasPrefix("demuxer-cache-state/") {
            return MPVDemuxerCacheSnapshot.read(from: handle).double(String(name.dropFirst("demuxer-cache-state/".count)))
        }
        var value = Double()
        guard mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0,
              value.isFinite else { return nil }
        return value
    }

    private func diagnosticInt(_ name: String) -> Int? {
        guard let handle = mpv else { return nil }
        return diagnosticInt(name, handle: handle)
    }

    private nonisolated func diagnosticInt(_ name: String, handle: OpaquePointer) -> Int? {
        if name.hasPrefix("demuxer-cache-state/") {
            return MPVDemuxerCacheSnapshot.read(from: handle).integer(String(name.dropFirst("demuxer-cache-state/".count)))
        }
        var value = Int64()
        guard mpv_get_property(handle, name, MPV_FORMAT_INT64, &value) >= 0 else { return nil }
        return Int(value)
    }

    /// mpv closes a file at its end unless the prefetch arm holds it open. Without a file no seek can land.
    var hasOpenFile: Bool { diagnosticFlag("eof-reached") != nil }

    private func diagnosticFlag(_ name: String) -> Bool? {
        guard let handle = mpv else { return nil }
        return diagnosticFlag(name, handle: handle)
    }

    private nonisolated func diagnosticFlag(_ name: String, handle: OpaquePointer) -> Bool? {
        if name.hasPrefix("demuxer-cache-state/") {
            return MPVDemuxerCacheSnapshot.read(from: handle).flag(String(name.dropFirst("demuxer-cache-state/".count)))
        }
        var value = Int32()
        guard mpv_get_property(handle, name, MPV_FORMAT_FLAG, &value) >= 0 else { return nil }
        return value > 0
    }

    private func diagnosticString(_ name: String) -> String? {
        guard let handle = mpv else { return nil }
        return diagnosticString(name, handle: handle)
    }

    private nonisolated func diagnosticString(_ name: String, handle: OpaquePointer) -> String? {
        guard let cString = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(cString) }
        let value = String(cString: cString)
        return value.isEmpty ? nil : value
    }

    private func setString(_ name: String, _ value: String) {
        guard let handle = mpv else { return }
        setString(name, value, handle: handle)
    }

    private nonisolated func setString(_ name: String, _ value: String, handle: OpaquePointer) {
        mpv_set_property_string(handle, name, value)
    }

    /// Positive evidence that Dolby Vision Profile 7 FEL pairing actually engaged.
    ///
    /// This exists because upstream mpv logs NOTHING on the success path: `f_output_chain` only warns
    /// when pairing FAILS, so "no warning" is indistinguishable from "the enhancement layer was never
    /// found and we silently rendered the base layer alone". `track-list/N/dependent` is the one
    /// property that proves the demuxer paired a base and enhancement video track, so we read it and
    /// state the outcome plainly in the probe trail.
    ///
    /// Note this reports the DEMUXER pairing. A "paired" line plus no "Failed to set up
    /// enhancement-layer" warning from mpv means the EL decoder came up and libplacebo is
    /// compositing it. Single-track interleaved Profile 7 uses mpv's splitter instead of track
    /// pairing, backed by `dovi_split` in the pinned FFmpeg release/9.0 build.
    private nonisolated func probeEnhancementLayer(handle: OpaquePointer) {
        let count = getInt("track-list/count", handle: handle)
        guard count > 0 else { return }
        var videoTracks = 0
        var dependentIDs: [Int] = []
        for i in 0..<count where (getString("track-list/\(i)/type", handle: handle) ?? "") == "video" {
            videoTracks += 1
            if getFlag("track-list/\(i)/dependent", handle: handle) { dependentIDs.append(getInt("track-list/\(i)/id", handle: handle)) }
        }
        guard videoTracks > 1 || !dependentIDs.isEmpty else { return }   // ordinary single-layer source
        if dependentIDs.isEmpty {
            VXProbe.log("dv", "FEL pairing unproven: \(videoTracks) video tracks, none marked dependent (no dependent-track/FEL pairing evidence)")
        } else {
            VXProbe.log("dv", "FEL paired: enhancement-layer track(s) \(dependentIDs) of \(videoTracks) video tracks")
        }
    }

    /// Read the current audio/subtitle/video tracks from mpv's `track-list`.
    func tracks(ofType type: String) -> [MPVTrack] {
        hidingPreparedSubtitleTracks(presentingPrimarySubtitleVisibility(readTracks(matching: { $0 == type })))
    }

    /// One fresh inventory read for both control lists, without caching between refreshes.
    /// Unexpected native node shapes retain the existing scalar-read fallback.
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack]) {
        let tracks = hidingPreparedSubtitleTracks(
            presentingPrimarySubtitleVisibility(readTracks(matching: { $0 == "audio" || $0 == "sub" })))
        return (tracks.filter { $0.type == "audio" }, tracks.filter { $0.type == "sub" })
    }

    /// A hidden primary subtitle stays selected in mpv (see `setSubtitleTrack(_:visible:)`); the chrome reads it
    /// as Off. Only a confirmed `sub-visibility=no` hides it, so an unsupported read keeps historic behavior.
    private func presentingPrimarySubtitleVisibility(_ tracks: [MPVTrack]) -> [MPVTrack] {
        guard tracks.contains(where: { $0.type == "sub" && $0.selected }),
              diagnosticFlag(MPVProperty.subVisibility) == false else { return tracks }
        return MPVTrack.presentingPrimarySubtitle(tracks, primaryID: getInt(MPVProperty.sid), visible: false)
    }

    /// Fetch one fresh native value per refresh. No inventory survives a call, so live topology,
    /// selected flags and late language metadata still converge without a track-list notification.
    private func readTracks(matching matches: (String) -> Bool) -> [MPVTrack] {
        guard let handle = mpv else { return [] }
        var node = mpv_node()
        if mpv_get_property(handle, MPVProperty.trackList, MPV_FORMAT_NODE, &node) >= 0 {
            defer { mpv_free_node_contents(&node) }
            if let tracks = Self.decodeTracks(node, matching: matches) { return tracks }
        }
        // Preserve the existing scalar behavior when a native build cannot supply the expected
        // typed shape. Never publish a partial inventory after an unexpected row or field.
        return readScalarTracks(matching: matches)
    }

    /// Copy the public track fields while the native node is owned by readTracks. Unknown fields
    /// are ignored; absent optional fields keep the same defaults as the scalar getters below.
    private static func decodeTracks(_ node: mpv_node, matching matches: (String) -> Bool) -> [MPVTrack]? {
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list,
              list.pointee.num >= 0,
              list.pointee.num == 0 || list.pointee.values != nil else { return nil }
        var result: [MPVTrack] = []
        for index in 0..<Int(list.pointee.num) {
            let row = list.pointee.values[index]
            guard row.format == MPV_FORMAT_NODE_MAP, let fields = row.u.list,
                  fields.pointee.num >= 0,
                  fields.pointee.num == 0 || (fields.pointee.keys != nil && fields.pointee.values != nil) else { return nil }
            var id = 0, type = "", title = "", lang = ""
            var selected = false, forced = false, dependent = false, external = false
            var hearingImpaired = false, original = false
            var subtitleCodec: String?
            var seen = Set<String>()
            for field in 0..<Int(fields.pointee.num) {
                guard let keyPointer = fields.pointee.keys[field] else { return nil }
                let key = String(cString: keyPointer)
                let value = fields.pointee.values[field]
                switch key {
                case "id":
                    guard seen.insert(key).inserted, value.format == MPV_FORMAT_INT64,
                          let integer = Int(exactly: value.u.int64) else { return nil }
                    id = integer
                case "type", "title", "lang":
                    guard seen.insert(key).inserted, value.format == MPV_FORMAT_STRING,
                          let string = value.u.string else { return nil }
                    let text = String(cString: string)
                    if key == "type" { type = text }
                    else if key == "title" { title = text }
                    else { lang = text }
                case "codec":
                    if value.format == MPV_FORMAT_STRING, let codec = value.u.string {
                        subtitleCodec = String(cString: codec)
                    }
                case "selected", "forced", "dependent", "external", "hearing-impaired", "original":
                    guard seen.insert(key).inserted, value.format == MPV_FORMAT_FLAG else { return nil }
                    let flag = value.u.flag > 0
                    if key == "selected" { selected = flag }
                    else if key == "forced" { forced = flag }
                    else if key == "external" { external = flag }
                    else if key == "hearing-impaired" { hearingImpaired = flag }
                    else if key == "original" { original = flag }
                    else { dependent = flag }
                default: break
                }
            }
            guard matches(type), !dependent else { continue }
            result.append(MPVTrack(id: id, type: type, title: title, lang: lang,
                                   selected: selected, forced: forced, isAddedSubtitle: type == "sub" && external,
                                   hearingImpaired: hearingImpaired, original: original,
                                   subtitleCodec: type == "sub" ? subtitleCodec : nil))
        }
        return result
    }

    private func readScalarTracks(matching matches: (String) -> Bool) -> [MPVTrack] {
        guard mpv != nil else { return [] }
        let count = getInt("track-list/count")
        guard count > 0 else { return [] }
        var result: [MPVTrack] = []
        for i in 0..<count {
            let type = getString("track-list/\(i)/type") ?? ""
            guard matches(type) else { continue }
            // We ask mpv for `--show-dependent-tracks=yes` so the DV enhancement-layer track stays
            // observable for the FEL diagnostic. Dependent tracks are not independently decodable and
            // upstream hides them from `track-list` for exactly that reason, so re-hide them here and
            // keep the pickers identical to stock behaviour. Today this only ever matches a video EL
            // (never listed anyway), but it also pre-empts things like IAMF audio element layers.
            if getFlag("track-list/\(i)/dependent") { continue }
            result.append(MPVTrack(
                id: getInt("track-list/\(i)/id"),
                type: type,
                title: getString("track-list/\(i)/title") ?? "",
                lang: getString("track-list/\(i)/lang") ?? "",
                selected: getFlag("track-list/\(i)/selected"),
                forced: getFlag("track-list/\(i)/forced"),
                isAddedSubtitle: type == "sub" && getFlag("track-list/\(i)/external"),
                hearingImpaired: getFlag("track-list/\(i)/hearing-impaired"),
                original: getFlag("track-list/\(i)/original")
            ))
        }
        return result
    }

    /// Named chapters from mpv's `chapter-list` (title + start time). Empty for files without chapters.
    /// Read via the same scalar getters as `tracks(ofType:)`, no `MPV_FORMAT_NODE` parsing needed.
    func chapters() -> [MPVChapter] {
        guard mpv != nil else { return [] }
        let count = getInt("chapter-list/count")
        guard count > 0 else { return [] }
        return (0..<count).map { i in
            MPVChapter(title: getString("chapter-list/\(i)/title") ?? "",
                       start: getDouble("chapter-list/\(i)/time"))
        }
    }

    func setAudioTrack(_ id: Int) {
        guard !startMuted else { return }
        guard TrackSelector.shouldApplyAudioSelection(id, to: tracks(ofType: "audio")) else { return }
        #if os(macOS)
        guard resetMacVolumeBoost() else { return }
        #endif
        #if os(tvOS)
        armSeekCacheHold()   // an aid change triggers a demuxer refresh-seek that discards + re-reads the forward cache
        #endif
        setString(MPVProperty.aid, id < 0 ? "no" : String(id))
    }

    var replayMediaEligible: Bool {
        !startMuted && nativeMediaAdmission?() != false && callbackLoadToken(requiresLoadedFile: true) != nil &&
            diagnosticFlag(MPVProperty.seekable) == true && diagnosticFlag("eof-reached") == false
    }

    var replayTransportReady: Bool { replayMediaEligible && diagnosticFlag("seeking") == false }

    var replayStepReady: Bool {
        replayTransportReady && requestedPauseIntent && diagnosticFlag(MPVProperty.pause) == true &&
            (diagnosticInt("vid") ?? 0) > 0 && (diagnosticInt("video-params/w") ?? 0) > 0
    }

    var replayAudioMuted: Bool? { diagnosticFlag("mute") }

    func replaySubtitleAvailable(_ id: Int) -> Bool {
        guard id > 0, let handle = mpv, let load = callbackLoadToken(requiresLoadedFile: true) else { return false }
        return permitsSubtitleTrack(id, load: load, handle: handle)
    }

    /// Viewer picks: a negative id is Off, any other id is shown.
    func setSubtitleTrack(_ id: Int) {
        setSubtitleTrack(id, visible: id >= 0)
    }

    /// Select the primary subtitle and whether it is drawn. Writing `sid` mid-play makes mpv run a demuxer
    /// refresh-seek that throws away and re-reads the forward cache: turning an embedded subtitle on wiped the
    /// preloaded range and stalled playback for seconds. So Off and turning the held track back on flip only
    /// `sub-visibility`; `sid` is written only when a DIFFERENT track is chosen. A negative id keeps the current
    /// selection and hides it. With `visible: false` a load-time decision holds the track ready but hidden.
    func setSubtitleTrack(_ id: Int, visible: Bool) {
        retireSubtitleAlignment()
        // Off or an embedded pick supersedes an older external download for this load.
        // Its final sub-add guard shares this transaction, so a late result cannot undo the choice.
        native.update { $0.externalSubtitleRequestGeneration &+= 1 }
        #if os(tvOS)
        if id >= 0, id != getInt(MPVProperty.sid) {
            armSeekCacheHold()   // a sid change triggers the same demuxer refresh-seek as an audio switch
        }
        #endif
        // mpv refuses to render one track as BOTH the primary and the secondary subtitle. If the new
        // primary is the track currently pinned as the secondary, drop the secondary first so the primary
        // switch always lands (and the dual-subtitle picker stays consistent). No-op when no secondary is set.
        if id >= 0, id == secondarySubtitleID {
            setSecondarySubtitleTrack(-1)
        }
        enqueueManualPrimarySubtitle(id, visible: visible && id >= 0)
    }

    /// The current SECONDARY subtitle id (mpv `secondary-sid`), -1 = none. libmpv can render two subtitle
    /// tracks at once for language study, with the second opposite the primary text position.
    /// Tracked here (not read back from the property each time) because the chrome's picker needs a
    /// stable selected-id and the track-list `selected` flag is true for BOTH the primary and secondary
    /// tracks once dual subtitles are on, so it can't tell them apart.
    private(set) var secondarySubtitleID: Int = -1

    /// Only the reading aid asks for visible text, never diagnostics or the property event stream.
    var readingCaptionText: String? {
        guard let handle = mpv, let load = callbackLoadToken(requiresLoadedFile: true),
              activeLoadToken == load, getFlag(MPVProperty.subVisibility, handle: handle) else { return nil }
        let id = getInt(MPVProperty.sid, handle: handle)
        guard id > 0, permitsSubtitleTrack(id, load: load, handle: handle) else { return nil }
        return getString("sub-text", handle: handle)
    }

    /// The current PRIMARY subtitle id (mpv `sid`), or -1 when subtitles are off. Read back so the chrome can
    /// distinguish the primary track from the secondary one when building the dual-subtitle pickers. mpv
    /// subtitle track ids are 1-based, so a 0/absent read means "off".
    var primarySubtitleID: Int {
        // A hidden primary is held selected for a free On, but it is Off to the chrome.
        guard mpv != nil, diagnosticFlag(MPVProperty.subVisibility) != false else { return -1 }
        let v = getInt(MPVProperty.sid)
        return v > 0 ? v : -1
    }

    /// The primary held selected but hidden (an Off, or the load decision's ready track), or -1. Turning this one
    /// on is a visibility switch; any other track reselects a demuxer stream.
    var hiddenPrimarySubtitleID: Int {
        guard mpv != nil, diagnosticFlag(MPVProperty.subVisibility) == false else { return -1 }
        let v = getInt(MPVProperty.sid)
        return v > 0 ? v : -1
    }

    /// Keep secondary text opposite the primary placement selected at setup or during playback.
    func setSecondarySubtitleTrack(_ id: Int) {
        retireSubtitleAlignment()
        secondarySubtitleID = id
        #if os(tvOS)
        armSeekCacheHold()   // a secondary-sid change triggers the same demuxer refresh-seek as a primary sid switch
        #endif
        guard id >= 0 else {
            enqueueManualSubtitleProperty(MPVProperty.secondarySid, "no")
            return
        }
        // A hidden primary still holds its track, and mpv refuses one track in both slots: release it first.
        if diagnosticFlag(MPVProperty.subVisibility) == false, getInt(MPVProperty.sid) == id {
            enqueueManualSubtitleProperty(MPVProperty.sid, "no")
        }
        enqueueManualSubtitleProperty(MPVProperty.secondarySid, String(id))
    }

    /// Session-lived map of add-on subtitle URL -> already-downloaded LOCAL file. Once a subtitle has been
    /// fetched, re-selecting that track or re-opening the same episode hands the on-disk file straight to mpv
    /// with NO network (see below), so it loads instantly instead of re-downloading from scratch every time.
    /// Guarded by the checked `subtitleCache` lock; keyed by the remote URL. Static so it survives player teardown within a
    /// session (re-opening an episode makes a fresh controller).
    private struct SubtitleCache: Sendable {
        var files: [URL: URL] = [:]
        var order: [URL] = []
    }
    private nonisolated static let subtitleCache = OSAllocatedUnfairLock(initialState: SubtitleCache())
    private nonisolated static let subtitleCacheCap = 256

    /// Record under the checked cache lock; never retain a controller or callback.
    private nonisolated static func rememberSubtitleFile(_ remote: URL, _ local: URL) {
        subtitleCache.withLock { cache in
            if cache.files[remote] == nil {
                cache.order.append(remote)
                while cache.order.count > subtitleCacheCap {
                    cache.files[cache.order.removeFirst()] = nil
                }
            }
            cache.files[remote] = local
        }
    }

    /// Per-pick network timeout and retry count for subtitle downloads. Hardcoded constants for now (a later
    /// pass may move these to RemoteConfig). 20s rides out a slow provider that shares bandwidth with a big
    /// remux spool (the "subtitle fails to load on big files" report); ONE retry rescues a transient timeout
    /// or flaky first connection.
    private nonisolated static let subtitleDownloadTimeout: TimeInterval = 20
    private nonisolated static let subtitleDownloadRetries = 1
    private nonisolated static let maximumExternalSubtitleBytes = 8 * 1024 * 1024
    private nonisolated var externalSubtitleRequestGeneration: UInt64 {
        get { native.read { $0.externalSubtitleRequestGeneration } }
        set { native.update { $0.externalSubtitleRequestGeneration = newValue } }
    }

    /// Cancel only this original request, even when the same controller now hosts a successor.
    /// Scalar admission/take is atomic; native cleanup runs after the state mutex is released.
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration request: UInt64) {
        let cancelled = native.update { state -> (SubtitleEmbeddedExtractor.TimingWindowCancellation?, MPVRemoteReferenceCancellation?) in
            guard state.externalSubtitleRequestGeneration == request else { return (nil, nil) }
            let cancellation = state.subtitleAlignmentCancellation
            state.externalSubtitleRequestGeneration &+= 1
            state.subtitleAlignmentCancellation = nil
            let remote = state.subtitleRemoteCancellation
            // Keep the last original lifetime as the next request's drain predecessor.
            return (cancellation, remote)
        }
        cancelled.0?.cancel()
        cancelled.1?.cancel()
    }

    /// New alignment work replaces only prior preparation. The successfully mounted
    /// renderer and its manual/source witness stay authoritative until a new commit wins.
    private nonisolated func beginSubtitleAlignmentRequest(
        _ cancellation: SubtitleEmbeddedExtractor.TimingWindowCancellation,
        lifetime: MPVRemoteReferenceCancellation
    ) -> (request: UInt64, manual: UInt64, remotePredecessor: MPVRemoteReferenceCancellation?) {
        let admitted = native.update { state in
            let previous = state.subtitleAlignmentCancellation
            let previousRemote = state.subtitleRemoteCancellation
            state.externalSubtitleRequestGeneration &+= 1
            state.subtitleAlignmentCancellation = cancellation
            state.subtitleRemoteCancellation = lifetime
            return ((state.externalSubtitleRequestGeneration, state.subtitleAlignmentGeneration), previous, previousRemote)
        }
        lifetime.setPredecessor(admitted.2)
        admitted.1?.cancel()
        admitted.2?.cancel()
        return (admitted.0.0, admitted.0.1, admitted.2)
    }

    /// Called only after the native atomic commit succeeded under the original live
    /// witnesses. A newer alignment request cannot turn that commit into a failure;
    /// manual/load/owner retirement still denies publication and exact cleanup follows.
    private nonisolated func acceptCommittedSubtitleAlignment(
        request: UInt64, manualGeneration: UInt64, context: MPVNativeHandle, load: PlayerLoadToken,
        registration: CredentialPublicationOutbox.SubtitleRendererRegistration,
        selection: PlayerAlignedSubtitleSelection, ticket: Int64, owner: PlayerSubtitleAlignmentOwner,
        cleanup: any MPVSubtitleCleanupChecking, remoteGrant: Int64? = nil
    ) -> (accepted: Bool, retired: CredentialPublicationOutbox.SubtitleRendererRegistration?) {
        native.update { state in
            guard state.context === context,
                  state.loadProvenance.callbackToken(requiresLoadedFile: true) == load,
                  state.subtitleAlignmentGeneration == manualGeneration,
                  !cleanup.retirementRequested else { return (false, nil) }
            let previous = state.subtitleRendererRegistration
            state.subtitleRendererRegistration = registration
            state.alignedSubtitle = .init(selection: selection, ticket: ticket, remoteGrant: remoteGrant,
                originalOwner: owner, generation: manualGeneration)
            // A3 can start after A2's native commit admission, before this handoff.
            // Preserve A3's pending cancellation while publishing the committed A2.
            if state.externalSubtitleRequestGeneration == request {
                state.subtitleAlignmentCancellation = nil
            }
            return (true, previous)
        }
    }

    var subtitleAlignmentRevision: UInt64? {
        native.read { $0.subtitleAlignmentGeneration }
    }

    /// Separate from fetch retirement: changing sync must not cancel a subtitle the viewer is downloading.
    private nonisolated func retireSubtitleAlignment() {
        let retired = takeSubtitleAlignmentRetirement()
        retired.0?.cancel()
        retired.2?.cancel()
        if let registration = retired.1 {
            CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
        }
    }

    /// Scalar take only; callers that already hold loadTokenLock release it before cancellation
    /// or the synchronous exact-native cleanup is invoked.
    private nonisolated func takeSubtitleAlignmentRetirement() -> (
        SubtitleEmbeddedExtractor.TimingWindowCancellation?,
        CredentialPublicationOutbox.SubtitleRendererRegistration?,
        MPVRemoteReferenceCancellation?
    ) {
        native.update { state in
            state.subtitleAlignmentGeneration &+= 1
            defer {
                state.subtitleAlignmentCancellation = nil
                state.subtitleRendererRegistration = nil
                state.alignedSubtitle = nil
                // Cancellation is not terminal effect release. A successor must still await it.
            }
            return (state.subtitleAlignmentCancellation, state.subtitleRendererRegistration, state.subtitleRemoteCancellation)
        }
    }

    private nonisolated static func acceptsExternalSubtitleURL(_ url: URL) -> Bool {
        guard (url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http"),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              url.user == nil, url.password == nil else { return false }
        // Early literal rejection only. downloadSubtitle still applies the pinned transport's HTTPS,
        // resolved-address, TLS, redirect and body-budget gates to every uncached network fetch.
        let forbidden = ["localhost", "::1", "0.0.0.0"]
        // fc/fd identify unique-local IPv6 only in an IPv6 literal, not a DNS name such as fctv.example.
        let uniqueLocalIPv6 = host.contains(":") && (host.hasPrefix("fc") || host.hasPrefix("fd"))
        guard !forbidden.contains(host), !host.hasPrefix("127."), !host.hasPrefix("10."),
              !host.hasPrefix("192.168."), !host.hasPrefix("169.254."), !uniqueLocalIPv6 else { return false }
        if host.hasPrefix("172."), let second = host.split(separator: ".").dropFirst().first,
           let octet = Int(second), (16...31).contains(octet) { return false }
        return true
    }

    /// Load an external subtitle from a (possibly slow) add-on URL WITHOUT blocking the caller, then
    /// select it. The old form ran `sub-add <remoteURL>` straight through `mpv_command`, which downloads
    /// the file INLINE on the calling thread; called from the subtitles panel on the main thread, a slow
    /// or hanging subtitle endpoint (an on-demand generator like Submaker, or a laggy provider) froze the
    /// whole app for the entire fetch. Instead we download the file ourselves on a background queue with a
    /// timeout, then `sub-add` the LOCAL file on the mpv queue (no network, instant). `completion` runs on
    /// the main thread with whether the subtitle loaded, so the UI can show progress and surface failures.
    ///
    /// Fast path: if we already downloaded this URL this session and the file is still on disk, we `sub-add`
    /// it immediately with NO network, so re-selecting a track / re-opening an episode is instant.
    func addExternalSubtitle(url: String, title: String, lang: String,
                             timeout: TimeInterval = MPVMetalViewController.subtitleDownloadTimeout,
                             completion: ((Bool) -> Void)? = nil) {
        guard let remote = URL(string: url), Self.acceptsExternalSubtitleURL(remote),
              let requestToken = activeLoadToken, let context = nativeContext else {
            completion?(false)
            return
        }
        retireSubtitleAlignment()
        let requestGeneration = native.update {
            $0.externalSubtitleRequestGeneration &+= 1
            return $0.externalSubtitleRequestGeneration
        }
        let finish = MPVMainCompletion<Bool> { completion?($0) }
        let apply: @Sendable (URL?) -> Void = { [weak self, context] localFile in
            guard let self, let localFile else { finish.finish(false); return }
            self.queue.async { [weak self, context] in
                guard let self else { finish.finish(false); return }
                finish.finish(self.applyExternalSubtitle(
                    localFile, title: title, lang: lang, context: context,
                    loadToken: requestToken, requestGeneration: requestGeneration
                ))
            }
        }
        // File existence and network/file I/O stay off the UI actor, including cache hits.
        DispatchQueue.global(qos: .utility).async {
            if let cached = Self.cachedSubtitleFile(for: remote) {
                apply(cached)
            } else {
                Self.downloadSubtitle(remote, timeout: timeout,
                                      retriesLeft: Self.subtitleDownloadRetries, done: apply)
            }
        }
    }

    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection? {
        let record = native.read { $0.alignedSubtitle }
        guard let record, let handle = mpv,
              CredentialScopeRegistry.shared.isCurrent(record.originalOwner.account),
              LegacyWatchOwnership.applicationEpochIsCurrent(record.originalOwner.applicationEpoch),
              native.read({ $0.subtitleAlignmentGeneration }) == record.generation else { return nil }
        if let grant = record.remoteGrant {
            guard MPVRemoteReferenceTransport.active(handle, grant: grant, ticket: record.ticket) else { return nil }
        } else {
            guard MPVOwnedSubtitleTransport.snapshot(handle)?.activeTicket == record.ticket else { return nil }
        }
        return record.selection
    }

    var automaticSubtitleAlignmentAvailable: Bool {
        guard let handle = mpv, let entry = loadProvenance.activeEntryID else { return false }
        if MPVRemoteReferenceTransport.capability(handle, expectedEntry: entry) != nil { return true }
        guard let original = MPVReferenceAlignmentCapture.read(handle, expectedEntryID: entry),
              let snapshot = MPVOwnedSubtitleTransport.snapshot(handle) else { return false }
        return snapshot.entry == entry && snapshot.source == original.localFile.generation
            && snapshot.sid == original.trackID && snapshot.referenceCommandIndex == original.streamIndex
            && snapshot.origin == original.timestampOrigin
    }

    /// This receipt can be created only by the actual successful normal mount below. It never
    /// grants a new account/load/manual/request generation and cannot be made from an ambient UI read.
    private final class AutomaticSubtitleLocalFile: Sendable {
        let url: URL
        let retentionID = UUID()
        init(url: URL) { self.url = url }
        deinit { url.path.withCString { _ = Darwin.unlink($0) } }
    }

    private struct AutomaticSubtitleSnapshot: Sendable {
        let file: AutomaticSubtitleLocalFile
        let bytes: Data
        let permitsUse: @Sendable () -> Bool
        var url: URL { file.url }
    }

    private struct AutomaticSubtitleMountReceipt: Sendable {
        let snapshot: AutomaticSubtitleSnapshot
        let trackID: Int64
        var localFile: URL { snapshot.url }
        var externalBytes: Data { snapshot.bytes }
    }

    private enum AutomaticSubtitleMountResult: Sendable {
        case selected(AutomaticSubtitleMountReceipt), failed, superseded, needsStop
    }

    private struct OriginalSubtitleAlignmentAdmission: Sendable {
        let context: MPVNativeHandle
        let load: PlayerLoadToken
        let request: UInt64
        let manual: UInt64
        let cancellation: SubtitleEmbeddedExtractor.TimingWindowCancellation
        let lifetime: MPVRemoteReferenceCancellation
        let predecessor: MPVRemoteReferenceCancellation?
        let permitsUse: @Sendable () -> Bool
    }

    private func beginOriginalSubtitleAlignment(context: MPVNativeHandle, load: PlayerLoadToken,
        permitsUse: @escaping @Sendable () -> Bool = { true })
        -> OriginalSubtitleAlignmentAdmission {
        let cancellation = SubtitleEmbeddedExtractor.TimingWindowCancellation()
        let lifetime = MPVRemoteReferenceCancellation()
        let generation = beginSubtitleAlignmentRequest(cancellation, lifetime: lifetime)
        return .init(context: context, load: load, request: generation.request, manual: generation.manual,
            cancellation: cancellation, lifetime: lifetime, predecessor: generation.remotePredecessor,
            permitsUse: permitsUse)
    }

    func selectExternalSubtitleAutomatically(url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        guard let remote = URL(string: url), Self.acceptsExternalSubtitleURL(remote),
              let context = nativeContext, let load = activeLoadToken else { completion(.failed); return nil }
        return selectAutomaticExternalSubtitle(remote: remote, url: url, title: title, lang: lang,
            owner: owner, context: context, load: load, localSource: nil, completion: completion)
    }

    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        guard let owner, source.permitsUse(), activeLoadToken == expectedLoad,
              subtitleAlignmentRevision == expectedRevision,
              let context = nativeContext else { completion(.superseded); return nil }
        return selectAutomaticExternalSubtitle(remote: source.identityURL,
            url: source.identityURL.absoluteString, title: title, lang: lang, owner: owner,
            context: context, load: expectedLoad, localSource: source, completion: completion)
    }

    private func selectAutomaticExternalSubtitle(remote: URL, url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner, context: MPVNativeHandle, load: PlayerLoadToken,
        localSource: PlayerLocalSubtitleSource?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        // Typed before use: Xcode 26 infers a bare `?? { true }` as non-Sendable and rejects the conversion.
        var permitsUse: @Sendable () -> Bool = { true }
        if let localSource { permitsUse = localSource.permitsUse }
        let original = beginOriginalSubtitleAlignment(context: context, load: load, permitsUse: permitsUse)
        let finish = MPVMainCompletion(completion, subtitleLifetime: original.lifetime)
        // The raw file an earlier attempt of this load mounted, offered again before anything is added.
        let kept = originalSubtitleMounts.reusable(url: url, load: load)
        DispatchQueue.global(qos: .utility).async { [weak self, context] in
            let consume: @Sendable (AutomaticSubtitleSnapshot?) -> Void = { [weak self, context] value in
                guard let self, let snapshot = value else { finish.finish(.failed); return }
                Task.detached(priority: .utility) { [weak self, context] in
                    if let predecessor = original.predecessor { await predecessor.waitForCompletion() }
                    guard let self, !original.cancellation.isCancelled else { finish.finish(.superseded); return }
                    let mounted: AutomaticSubtitleMountResult = await withCheckedContinuation { continuation in
                        self.queue.async { [weak self, context] in
                            guard let self, self.permitsOriginalSubtitleSelection(original),
                                  let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                                continuation.resume(returning: .superseded); return
                            }
                            defer { CredentialPublicationOutbox.endSubtitleEffect(effect) }
                            // Detach only the previous COMMITTED renderer. Do not retire/cancel this
                            // original request or manufacture a newer generation for its normal mount.
                            let retired = self.native.update { state -> (Bool,
                                CredentialPublicationOutbox.SubtitleRendererRegistration?) in
                                guard state.context === context,
                                      state.loadProvenance.callbackToken(requiresLoadedFile: true) == load,
                                      state.externalSubtitleRequestGeneration == original.request,
                                      state.subtitleAlignmentGeneration == original.manual else { return (false, nil) }
                                let previous = state.subtitleRendererRegistration
                                state.subtitleRendererRegistration = nil
                                state.alignedSubtitle = nil
                                return (true, previous)
                            }
                            guard retired.0 else { continuation.resume(returning: .superseded); return }
                            if let previous = retired.1,
                               !CredentialPublicationOutbox.unregisterSubtitleRenderer(previous) {
                                continuation.resume(returning: .needsStop); return
                            }
                            let receipt = context.withBorrow { handle -> AutomaticSubtitleMountResult in
                                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                                guard self.permitsOriginalSubtitleSelection(original) else { return .superseded }
                                // Back to automatic timing on the same bytes: the raw file this load already
                                // mounted is still the selected track, so it is used again, never added twice.
                                if let kept, kept.externalBytes == snapshot.bytes,
                                   Self.selectedExternalSubtitle(handle, localFile: kept.localFile) == kept.trackID {
                                    self.setString(MPVProperty.subVisibility, "yes", handle: handle)
                                    guard self.permitsOriginalSubtitleSelection(original) else { return .superseded }
                                    return .selected(kept)
                                }
                                var trackCount: Int64 = 0
                                guard mpv_get_property(handle, "track-list/count", MPV_FORMAT_INT64, &trackCount) >= 0,
                                      (0..<128).contains(trackCount),
                                      context.reserveAutomaticSubtitleFile(bytes: snapshot.bytes.count) else { return .failed }
                                guard self.mountLocalExternalSubtitle(snapshot.url, title: title, lang: lang, handle: handle) else {
                                    context.releaseUninstalledAutomaticSubtitleFile(bytes: snapshot.bytes.count)
                                    return .failed
                                }
                                // MPV may reselect the ordinary raw track after owned-renderer retirement.
                                // Keep its private immutable file until this exact native context is destroyed.
                                let fileOwner = snapshot.file
                                context.observeDestruction(id: fileOwner.retentionID) { withExtendedLifetime(fileOwner) {} }
                                guard let selected = Self.selectedExternalSubtitle(handle, localFile: snapshot.url) else { return .failed }
                                guard self.permitsOriginalSubtitleSelection(original) else { return .superseded }
                                return .selected(.init(snapshot: snapshot, trackID: selected))
                            } ?? .superseded
                            continuation.resume(returning: receipt)
                        }
                    }
                    let receipt: AutomaticSubtitleMountReceipt
                    switch mounted {
                    case .selected(let value): receipt = value
                    case .failed: finish.finish(.failed); return
                    case .superseded: finish.finish(.superseded); return
                    case .needsStop: finish.finish(.needsStop); return
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { finish.finish(.superseded); return }
                        // The raw subtitle is drawn: announce it before its automatic attempt starts.
                        self.automaticSubtitleTracks[url] = Int(exactly: receipt.trackID)
                        self.originalSubtitleMounts.keep(receipt, url: url, load: load)
                        self.emitSubtitleTiming(self.subtitleTimingGate.mounted(url: url, request: original.request))
                        let verdictSlot = MPVSubtitleTimingVerdictSlot()
                        // Continue the SAME original operation. Calling public alignExternalSubtitle
                        // here would capture a fresh generation and could adopt an intervening Off.
                        let alignmentFinish = MPVMainCompletion<PlayerSubtitleAlignmentResult> { [weak self] result in
                            guard let self else { finish.finish(.superseded); return }
                            MainActor.assumeIsolated {
                                self.reportSubtitleTimingVerdict(url: url, request: original.request, load: load,
                                    result: result, slot: verdictSlot)
                            }
                            switch PlayerExternalSubtitleSelectionPolicy.action(after: result) {
                            case .aligned: finish.finish(.aligned)
                            case .needsStop: finish.finish(.needsStop)
                            case .superseded: finish.finish(.superseded)
                            case .keepRequestedSelection:
                                self.queue.async { [weak self, context] in
                                    guard let self else { finish.finish(.superseded); return }
                                    let current = context.withBorrow { handle -> Bool in
                                        self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                                        return self.permitsOriginalSubtitleSelection(original) &&
                                            Self.selectedExternalSubtitle(handle, localFile: receipt.localFile) == receipt.trackID
                                    } ?? false
                                    finish.finish(current ? .selectedWithoutAlignment : .superseded)
                                }
                            }
                        }
                        self.prepareOriginalSubtitleAlignment(remote: remote, url: url, title: title, lang: lang,
                            owner: owner, original: original, normalMount: receipt, verdict: verdictSlot,
                            finish: alignmentFinish)
                    }
                }
            }
            if let localSource {
                guard self?.permitsOriginalSubtitleSelection(original) == true,
                      let prepared = localSource.preparedNativeSubtitle() else {
                    finish.finish(localSource.permitsUse() ? .failed : .superseded); return
                }
                consume(Self.snapshotAutomaticSubtitle(bytes: prepared.data, suffix: prepared.format,
                    permitsUse: localSource.permitsUse))
            } else {
                let downloaded: @Sendable (URL?) -> Void = { local in
                    consume(local.flatMap { Self.snapshotAutomaticSubtitle($0) })
                }
                if let cached = Self.cachedSubtitleFile(for: remote) { downloaded(cached) }
                else { Self.downloadSubtitle(remote, timeout: Self.subtitleDownloadTimeout,
                    retriesLeft: Self.subtitleDownloadRetries, done: downloaded) }
            }
        }
        return original.request
    }

    private nonisolated func permitsOriginalSubtitleSelection(_ original: OriginalSubtitleAlignmentAdmission) -> Bool {
        original.permitsUse() && !original.cancellation.isCancelled && !original.lifetime.isCancelled && native.read { state in
            state.context === original.context && !original.context.isRetired &&
                state.loadProvenance.callbackToken(requiresLoadedFile: true) == original.load &&
                state.externalSubtitleRequestGeneration == original.request && state.subtitleAlignmentGeneration == original.manual
        }
    }

    /// A shared URL cache file can be replaced by another controller. Mount and query instead use
    /// one exact request-owned body and unique O_EXCL file, never a later shared-cache observation.
    private nonisolated static func snapshotAutomaticSubtitle(_ source: URL) -> AutomaticSubtitleSnapshot? {
        guard source.isFileURL, !Thread.isMainThread else { return nil }
        let descriptor = source.path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var before = stat()
        let limit = maximumExternalSubtitleBytes
        guard fstat(descriptor, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              before.st_size > 0, before.st_size <= Int64(limit) else { return nil }
        var bytes = Data(count: Int(before.st_size))
        let readAll = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(descriptor, base.advanced(by: offset), buffer.count - offset)
                if count < 0 { if errno == EINTR { continue }; return false }
                if count == 0 { return false }
                offset += count
            }
            return true
        }
        var after = stat()
        guard readAll, fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return nil }
        let suffix = ["srt", "vtt", "ass", "ssa"].contains(source.pathExtension.lowercased())
            ? source.pathExtension.lowercased() : "srt"
        return snapshotAutomaticSubtitle(bytes: bytes, suffix: suffix)
    }

    private nonisolated static func snapshotAutomaticSubtitle(bytes: Data, suffix: String,
        permitsUse: @escaping @Sendable () -> Bool = { true }
    ) -> AutomaticSubtitleSnapshot? {
        guard !Thread.isMainThread, !bytes.isEmpty, bytes.count <= maximumExternalSubtitleBytes,
              ["srt", "vtt", "ass", "ssa"].contains(suffix), permitsUse() else { return nil }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("vortx-auto-sub-" + UUID().uuidString).appendingPathExtension(suffix)
        let output = target.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard output >= 0 else { return nil }
        let written = bytes.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(output, base.advanced(by: offset), buffer.count - offset)
                if count < 0 { if errno == EINTR { continue }; return false }
                if count == 0 { return false }
                offset += count
            }
            return true
        }
        let closed = Darwin.close(output) == 0
        guard written, closed else { target.path.withCString { _ = Darwin.unlink($0) }; return nil }
        return .init(file: AutomaticSubtitleLocalFile(url: target), bytes: bytes, permitsUse: permitsUse)
    }

    /// Exactly the current primary external track for the file just mounted, never a picker ordinal,
    /// count-growth guess, title/language match, or a newly sampled selected file from another request.
    private nonisolated static func selectedExternalSubtitle(_ handle: OpaquePointer, localFile: URL) -> Int64? {
        func integer(_ key: String) -> Int64? {
            var value: Int64 = 0
            return mpv_get_property(handle, key, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
        }
        func string(_ key: String) -> String? {
            guard let raw = mpv_get_property_string(handle, key) else { return nil }
            defer { mpv_free(raw) }
            return String(cString: raw)
        }
        func flag(_ key: String) -> Bool? {
            var value: Int32 = 0
            guard mpv_get_property(handle, key, MPV_FORMAT_FLAG, &value) >= 0, value == 0 || value == 1 else { return nil }
            return value == 1
        }
        guard localFile.isFileURL, let sid = integer("sid"), sid > 0,
              let count = integer("track-list/count"), (1...128).contains(count) else { return nil }
        var match: Int64?
        for row in 0..<count {
            let prefix = "track-list/\(row)/"
            guard string(prefix + "type") == "sub", integer(prefix + "id") == sid else { continue }
            guard match == nil, flag(prefix + "external") == true, flag(prefix + "selected") == true,
                  integer(prefix + "main-selection") == 0,
                  string(prefix + "external-filename") == localFile.path else { return nil }
            match = sid
        }
        guard integer("sid") == sid else { return nil }
        return match
    }

    /// A queued primary, secondary or timing reselect must not bring back an
    /// expired companion, including an Off that left its sid held but hidden.
    private nonisolated func permitsSubtitleTrack(_ id: Int, load: PlayerLoadToken?, handle: OpaquePointer) -> Bool {
        guard id >= 0, let record = native.read({ $0.downloadSubtitle }), record.load == load else { return true }
        if record.track >= 0 { return record.track != id || record.permits() }

        // MPV may publish a pickable id before the private file's path. A missing
        // path is not evidence of a different track. Require one positively
        // identified embedded row or a different local external file at dispatch.
        let count = getInt("track-list/count", handle: handle)
        guard id > 0, (1...4096).contains(count) else { return false }
        var matched = false
        for row in 0..<count {
            let prefix = "track-list/\(row)/"
            guard getString(prefix + "type", handle: handle) == "sub",
                  getInt(prefix + "id", handle: handle) == id else { continue }
            guard !matched, let external = diagnosticFlag(prefix + "external", handle: handle) else { return false }
            let filename = getString(prefix + "external-filename", handle: handle)
            if external {
                guard let filename, filename.hasPrefix("/"),
                      URL(fileURLWithPath: filename).standardizedFileURL.path != record.file.standardizedFileURL.path
                else { return false }
            } else if let filename, !filename.isEmpty { return false }
            matched = true
        }
        return matched
    }

    /// Identify the exact added local file even if the user selected another
    /// track before retirement. Never infer ownership from the selected ID.
    private nonisolated func downloadTrack(_ file: URL, handle: OpaquePointer) -> Int? {
        let count = getInt("track-list/count", handle: handle)
        guard (1...4096).contains(count) else { return nil }
        for row in 0..<count {
            let prefix = "track-list/\(row)/"
            guard getString(prefix + "type", handle: handle) == "sub",
                  getFlag(prefix + "external", handle: handle),
                  getString(prefix + "external-filename", handle: handle) == file.path else { continue }
            let id = getInt(prefix + "id", handle: handle)
            return id > 0 ? id : nil
        }
        return nil
    }

    /// Private files are added without selecting them. Require the track for this
    /// exact file and a live grant before either selecting it or turning visibility on.
    private nonisolated func selectDownloadTrack(_ file: URL, load: PlayerLoadToken, handle: OpaquePointer,
                                                 permits: @escaping @Sendable () -> Bool) -> Int? {
        guard let id = downloadTrack(file, handle: handle) else {
            // Remember the unselected path even if mpv publishes its id late.
            native.update { $0.downloadSubtitle = MPVDownloadSubtitle(load: load, file: file,
                                                                        track: -1, permits: { false }) }
            return nil
        }
        let record = MPVDownloadSubtitle(load: load, file: file, track: id, permits: permits)
        native.update { $0.downloadSubtitle = record }
        guard permits() else { removeDownloadTrack(record, handle: handle); return nil }
        setString(MPVProperty.sid, String(id), handle: handle)
        guard permits(), getInt(MPVProperty.sid, handle: handle) == id else {
            removeDownloadTrack(record, handle: handle)
            return nil
        }
        setString(MPVProperty.subVisibility, "yes", handle: handle)
        return id
    }

    // Called under the native load transaction, on the same queue as sub-add.
    private nonisolated func removeDownloadTrack(_ record: MPVDownloadSubtitle, handle: OpaquePointer) {
        guard let track = downloadTrack(record.file, handle: handle),
              record.track < 0 || record.track == track else { return }
        if getInt(MPVProperty.sid, handle: handle) == track {
            setString(MPVProperty.subVisibility, "no", handle: handle)
        }
        if getInt(MPVProperty.secondarySid, handle: handle) == track {
            setString(MPVProperty.secondarySid, "no", handle: handle)
        }
        let arguments = ["sub-remove", String(track)]
        var pointers: [UnsafePointer<CChar>?] = arguments.map { UnsafePointer(strdup($0)) } + [nil]
        defer { for case let p? in pointers { free(UnsafeMutablePointer(mutating: p)) } }
        _ = mpv_command(handle, &pointers)
    }

    func isDownloadSubtitle(track: Int, load: PlayerLoadToken) -> Bool {
        guard let record = native.read({ $0.downloadSubtitle }) else { return false }
        return record.load == load && record.track == track && record.permits()
    }

    func withdrawExpiredDownloadSubtitle(load: PlayerLoadToken) {
        guard activeLoadToken == load, let context = nativeContext else { return }
        if let record = native.read({ $0.downloadSubtitle }), record.load == load, !record.permits() {
            if secondarySubtitleID == record.track { secondarySubtitleID = -1 }
            mountedSubtitleTracks = mountedSubtitleTracks.filter { $0.value != record.track }
        }
        queue.async { [weak self, context] in
            guard let self else { return }
            context.withBorrow { handle in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context, !context.isRetired,
                      self.callbackLoadToken(requiresLoadedFile: true) == load,
                      let record = self.native.read({ $0.downloadSubtitle }),
                      record.load == load, !record.permits() else { return }
                self.removeDownloadTrack(record, handle: handle)
            }
        }
    }

    /// Manual property writes share the same native queue as final local fallback admission.
    /// A manual action retires the scalar choice immediately, and its queued write follows any
    /// already-admitted predecessor mount. The existing accepted-load lock fences same-context
    /// source replacement; no account/profile coordinator lock is held during the local write.
    private func enqueueManualSubtitleProperty(_ name: String, _ value: String) {
        guard let context = nativeContext else { return }
        let load = callbackLoadToken(requiresLoadedFile: false)
        queue.async { [weak self, context] in
            guard let self else { return }
            context.withBorrow { handle in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context,
                      self.callbackLoadToken(requiresLoadedFile: false) == load else { return }
                if name == MPVProperty.secondarySid, let id = Int(value),
                   !self.permitsSubtitleTrack(id, load: load, handle: handle) { return }
                self.setString(name, value, handle: handle)
            }
        }
    }

    /// The primary selection shares the manual-property queue and its load/context guard. The `sid` comparison
    /// runs there, after every earlier queued write, so it compares against the track mpv will actually hold.
    private func enqueueManualPrimarySubtitle(_ id: Int, visible: Bool) {
        guard let context = nativeContext else { return }
        let load = callbackLoadToken(requiresLoadedFile: false)
        queue.async { [weak self, context] in
            guard let self else { return }
            context.withBorrow { handle in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context,
                      self.callbackLoadToken(requiresLoadedFile: false) == load else { return }
                guard self.permitsSubtitleTrack(id, load: load, handle: handle) else { return }
                if id >= 0, self.getInt(MPVProperty.sid, handle: handle) != id {
                    self.setString(MPVProperty.sid, String(id), handle: handle)
                }
                self.setString(MPVProperty.subVisibility, visible ? "yes" : "no", handle: handle)
            }
        }
    }

    /// Explicit alignment keeps the previous selected subtitle when no reliable match is available.
    func alignExternalSubtitle(url: String, title: String, lang: String,
                               owner: PlayerSubtitleAlignmentOwner,
                               completion: @escaping (PlayerSubtitleAlignmentResult) -> Void) -> UInt64? {
        guard let remote = URL(string: url), Self.acceptsExternalSubtitleURL(remote),
              let load = activeLoadToken, let context = nativeContext else { completion(.unavailable); return nil }
        let original = beginOriginalSubtitleAlignment(context: context, load: load)
        let finish = MPVMainCompletion(completion, subtitleLifetime: original.lifetime)
        prepareOriginalSubtitleAlignment(remote: remote, url: url, title: title, lang: lang,
            owner: owner, original: original, normalMount: nil, finish: finish)
        return original.request
    }

    /// Keep-current alignment consumes the SAME guarded local value without selecting its raw track.
    /// The identity URL is never a fallback fetch instruction, including the remote-reference branch.
    func alignLocalExternalSubtitle(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerSubtitleAlignmentResult) -> Void
    ) -> UInt64? {
        guard source.permitsUse(), activeLoadToken == expectedLoad,
              subtitleAlignmentRevision == expectedRevision,
              let context = nativeContext else { completion(.superseded); return nil }
        let original = beginOriginalSubtitleAlignment(context: context, load: expectedLoad,
            permitsUse: source.permitsUse)
        let finish = MPVMainCompletion(completion, subtitleLifetime: original.lifetime)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.permitsOriginalSubtitleSelection(original) else {
                finish.finish(.superseded); return
            }
            guard let prepared = source.preparedNativeSubtitle(),
                  let snapshot = Self.snapshotAutomaticSubtitle(bytes: prepared.data,
                    suffix: prepared.format, permitsUse: source.permitsUse) else {
                finish.finish(source.permitsUse() ? .unavailable : .superseded); return
            }
            Task { @MainActor [weak self] in
                guard let self, self.permitsOriginalSubtitleSelection(original) else {
                    finish.finish(.superseded); return
                }
                self.prepareOriginalSubtitleAlignment(remote: source.identityURL,
                    url: source.identityURL.absoluteString, title: title, lang: lang,
                    owner: owner, original: original, normalMount: nil, localSnapshot: snapshot, finish: finish)
            }
        }
        return original.request
    }

    private func prepareOriginalSubtitleAlignment(remote: URL, url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner, original: OriginalSubtitleAlignmentAdmission,
        normalMount: AutomaticSubtitleMountReceipt?, localSnapshot: AutomaticSubtitleSnapshot? = nil,
        verdict: MPVSubtitleTimingVerdictSlot? = nil, probeAttempt: Int = 0,
        finish: MPVMainCompletion<PlayerSubtitleAlignmentResult>
    ) {
        let context = original.context
        let load = original.load
        let generation = (request: original.request, manual: original.manual, remotePredecessor: original.predecessor)
        let cancellation = original.cancellation
        let requestLifetime = original.lifetime
        let permitsUse = original.permitsUse
        let retirementStopper = MPVSubtitleRetirementStopper(controller: self, context: context)
        queue.async { [weak self, context] in
            guard let self, self.permitsOriginalSubtitleSelection(original) else { finish.finish(.superseded); return }
            if let normalMount {
                let matches = context.withBorrow { handle -> Bool in
                    self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                    return self.permitsOriginalSubtitleSelection(original) &&
                        Self.selectedExternalSubtitle(handle, localFile: normalMount.localFile) == normalMount.trackID
                } ?? false
                guard matches else { finish.finish(.superseded); return }
            }
            let localReference = context.withBorrow { handle -> (MPVReferenceAlignmentCapture, MPVOwnedSubtitleTransport.Snapshot)? in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context, self.callbackLoadToken(requiresLoadedFile: true) == load,
                      self.externalSubtitleRequestGeneration == generation.0,
                      self.native.read({ $0.subtitleAlignmentGeneration }) == generation.1,
                      let entry = self.loadProvenance.activeEntryID,
                      let capture = MPVReferenceAlignmentCapture.read(handle, expectedEntryID: entry),
                      let snapshot = MPVOwnedSubtitleTransport.snapshot(handle),
                      snapshot.entry == entry, snapshot.source == capture.localFile.generation,
                      snapshot.sid == capture.trackID, snapshot.referenceCommandIndex == capture.streamIndex,
                      snapshot.origin == capture.timestampOrigin,
                      normalMount.map({ snapshot.primarySID == $0.trackID && snapshot.primaryExternal }) ?? true else { return nil }
                return (capture, snapshot)
            } ?? nil
            guard !cancellation.isCancelled else { finish.finish(.superseded); return }
            guard let (capture, snapshot) = localReference else {
                let probe = context.withBorrow { handle -> Result<MPVRemoteReferenceTransport.Capture, SubtitleReferenceProbeFailure>? in
                    self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                    guard self.permitsOriginalSubtitleSelection(original),
                          let entry = self.loadProvenance.activeEntryID else { return nil }
                    let result = MPVRemoteReferenceTransport.probe(handle, expectedEntry: entry)
                    if case .success(let capability) = result, let normalMount,
                       capability.primarySID != normalMount.trackID || !capability.primaryExternal {
                        return .failure(.primaryPending)
                    }
                    if case .failure(.notReady) = result,
                       SubtitleReferenceProbeFailure.notReady.waitMilliseconds(after: probeAttempt) == nil,
                       MPVReferenceAlignmentCapture.hasEmbeddedSubtitle(handle) == false {
                        return .failure(.noEmbeddedTrack)
                    }
                    return result
                } ?? nil
                guard let probe, self.permitsOriginalSubtitleSelection(original) else {
                    finish.finish(.superseded); return
                }
                let remoteCapture: MPVRemoteReferenceTransport.Capture
                switch probe {
                case .success(let ready):
                    remoteCapture = ready
                    if probeAttempt > 0 {
                        DiagnosticsLog.log("subtitles", "reference ready retry=\(probeAttempt)")
                    }
                case .failure(let reason):
                    // Keep the original mount visible. Recheck its owner and track after each wait.
                    if normalMount != nil, let delay = reason.waitMilliseconds(after: probeAttempt) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                            guard let self, self.permitsOriginalSubtitleSelection(original) else {
                                finish.finish(.superseded); return
                            }
                            self.prepareOriginalSubtitleAlignment(remote: remote, url: url, title: title, lang: lang,
                                owner: owner, original: original, normalMount: normalMount, localSnapshot: localSnapshot,
                                verdict: verdict, probeAttempt: probeAttempt + 1, finish: finish)
                        }
                        return
                    }
                    DiagnosticsLog.log("subtitles", "reference check reason=\(reason.rawValue) retries=\(probeAttempt)")
                    verdict?.record(reason.verdict)
                    finish.finish(.unavailable); return
                }
                let referenceTrack = Int(exactly: remoteCapture.sid).flatMap { sid in
                    context.withBorrow { handle in MPVReferenceAlignmentCapture.referenceTrackFacts(handle, trackID: sid) }
                }
                self.alignRemoteExternalSubtitle(remote: remote, url: url, title: title, lang: lang,
                    owner: owner, context: context, load: load, generation: (generation.request, generation.manual),
                    predecessor: generation.remotePredecessor,
                    remoteCancellation: requestLifetime,
                    capture: remoteCapture, cancellation: cancellation, normalMount: normalMount,
                    localSnapshot: localSnapshot, permitsUse: permitsUse,
                    retirementStopper: retirementStopper, referenceLanguage: referenceTrack?.language,
                    referenceForced: referenceTrack?.forced, verdict: verdict, finish: finish)
                return
            }
            DispatchQueue.global(qos: .utility).async { [weak self, context] in
                guard let self, permitsUse(), !cancellation.isCancelled,
                      let source = try? SubtitleEmbeddedExtractor.LocalTimingSource.open(input: capture.input),
                      capture.localFile.matches(source.identity) else { finish.finish(.unavailable); return }
                let consume: @Sendable (URL?) -> Void = { [weak self, context] local in
                    guard let self, let local, permitsUse(), !cancellation.isCancelled,
                          let bytes = normalMount?.externalBytes ?? localSnapshot?.bytes
                            ?? MPVOwnedSubtitleTransport.externalSRT(local),
                          let window = try? SubtitleEmbeddedExtractor.TimingWindow(
                            startSeconds: 0, endSeconds: 1_080, purpose: .reference) else { finish.finish(.unavailable); return }
                    let identity = SubtitleReferencePreparation.Identity(originalJob: UUID(), originalLoad: load,
                        originalReferenceTrackID: capture.trackID, originalReferenceStreamIndex: capture.streamIndex,
                        originalManualGeneration: generation.1, originalAccount: owner.account,
                        originalApplicationEpoch: owner.applicationEpoch, originalProfileID: owner.profileID)
                    let request = SubtitleReferencePreparation.Request(identity: identity, source: source,
                        originalTimestampOriginSeconds: capture.timestampOrigin, referenceWindow: window,
                        externalSRT: bytes, cancellation: cancellation,
                        referenceLanguage: capture.language, referenceForced: capture.forced)
                    let prepared: SubtitleReferencePreparation.Prepared
                    switch SubtitleReferencePreparation.prepare(request) {
                    case .success(let value): prepared = value
                    case .failure(.cancelled): finish.finish(.superseded); return
                    case .failure(.nativeRefused(let outcome, reference: let reference)):
                        verdict?.record(SubtitleTimingVerdict(outcome, sent: []), reference: reference)
                        finish.finish(.unmatched); return
                    case .failure(.extraction), .failure(.originalExtractionMismatch):
                        DiagnosticsLog.log("subtitles", "reference check reason=extractionFailed")
                        verdict?.record(SubtitleReferenceProbeFailure.extractionFailed.verdict)
                        finish.finish(.unavailable); return
                    case .failure: finish.finish(.unavailable); return
                    }
                    verdict?.record(SubtitleTimingVerdict(.aligned(prepared.file, prepared.reference.facts),
                        sent: Self.sentSubtitleCues(bytes)), reference: prepared.reference)
                    guard let payload = MPVOwnedSubtitleTransport.payload(prepared, language: lang),
                          !cancellation.isCancelled else { finish.finish(.superseded); return }
                    Task.detached(priority: .utility) { [weak self, context, prepared] in
                        if let predecessor = generation.remotePredecessor { await predecessor.waitForCompletion() }
                        guard let self, !cancellation.isCancelled,
                              permitsUse(),
                              self.nativeContext === context,
                              self.callbackLoadToken(requiresLoadedFile: true) == load,
                              self.externalSubtitleRequestGeneration == generation.0,
                              self.native.read({ $0.subtitleAlignmentGeneration }) == generation.1,
                              let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                            finish.finish(.superseded); return
                        }
                        let cleanup = MPVSubtitleRendererCleanup(stopOnUnconfirmed: {
                            retirementStopper.requestStop()
                        })
                        // Reserve BEFORE native work allocates a ticket. A pending callback returns
                        // false immediately, so it never waits for an async reply on the event queue.
                        guard let registration = CredentialPublicationOutbox.registerSubtitleRenderer(effect, revoke: {
                            cleanup.requestRevoke(context: context)
                        }) else {
                            CredentialPublicationOutbox.endSubtitleEffect(effect)
                            finish.finish(.superseded); return
                        }
                        context.observeDestruction(id: cleanup.destructionObserverID) {
                            _ = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                        }
                        let preparedReply: MPVOwnedSubtitleTransport.PreparationResult
                        if !permitsUse() || cancellation.isCancelled || cleanup.retirementRequested
                            || (try? prepared.originalSource.validateUnchanged()) == nil {
                            preparedReply = .rejected
                        } else {
                            // This asynchronous libmpv submission leaves the serial event queue free
                            // for pause, seek, controls and its ORIGINAL opaque command-reply receipt.
                            preparedReply = await context.prepareOwnedSubtitle(snapshot: snapshot, payload: payload)
                        }
                        cleanup.received(preparedReply)
                        let result: PlayerSubtitleAlignmentResult
                        switch preparedReply {
                        case .ready(let ticket):
                            result = await withCheckedContinuation { continuation in
                                self.queue.async { [weak self, context, prepared] in
                                    guard let self else {
                                        let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                                        continuation.resume(returning: closed ? .superseded : .needsStop)
                                        return
                                    }
                                    let handoff = context.withBorrow { handle -> (
                                        accepted: Bool,
                                        retired: CredentialPublicationOutbox.SubtitleRendererRegistration?
                                    ) in
                                        // Original descriptor is held through native preparation and
                                        // checked again after its worker finishes; no owner lock is held.
                                        guard !cancellation.isCancelled, !cleanup.retirementRequested,
                                              permitsUse(),
                                              (try? prepared.originalSource.validateUnchanged()) != nil,
                                              prepared.originalSourceIdentity == prepared.originalSource.identity,
                                              self.nativeContext === context,
                                              self.callbackLoadToken(requiresLoadedFile: true) == load,
                                              self.externalSubtitleRequestGeneration == generation.0,
                                              self.native.read({ $0.subtitleAlignmentGeneration }) == generation.1,
                                              MPVOwnedSubtitleTransport.commit(handle, ticket: ticket, snapshot: snapshot) else { return (false, nil) }
                                        return self.acceptCommittedSubtitleAlignment(
                                            request: generation.0, manualGeneration: generation.1,
                                            context: context, load: load, registration: registration,
                                            selection: .init(url: url, title: title, lang: lang),
                                            ticket: ticket, owner: owner, cleanup: cleanup)
                                    } ?? (accepted: false, retired: nil)
                                    if handoff.accepted {
                                        // The new native slot and host selection now own the renderer.
                                        // Retire A1's exact ticket only after the handoff and all host locks.
                                        let oldClosed = handoff.retired.map {
                                            CredentialPublicationOutbox.unregisterSubtitleRenderer($0)
                                        } ?? true
                                        continuation.resume(returning: oldClosed ? .aligned : .needsStop)
                                    }
                                    else {
                                        let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                                        continuation.resume(returning: closed ? .superseded : .needsStop)
                                    }
                                }
                            }
                        case .rejected, .terminated:
                            let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                            result = closed ? (cancellation.isCancelled ? .superseded : .unavailable) : .needsStop
                        case .unconfirmed:
                            _ = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                            // The bounded pending record and original destruction observer are kept.
                            // Only proper existing teardown can certify unknown-ticket absence.
                            result = .needsStop
                        }
                        CredentialPublicationOutbox.endSubtitleEffect(effect)
                        finish.finish(result)
                    }
                }
                if let normalMount { consume(normalMount.localFile) }
                else if let localSnapshot { consume(localSnapshot.url) }
                else if let cached = Self.cachedSubtitleFile(for: remote) { consume(cached) }
                else { Self.downloadSubtitle(remote, timeout: Self.subtitleDownloadTimeout,
                                               retriesLeft: Self.subtitleDownloadRetries, done: consume) }
            }
        }
    }

    /// The remote branch retains the original owner effect from BEFORE native reading/fetch until
    /// exact commit or revoke. Local descriptor preparation above remains its separate path.
    private nonisolated func alignRemoteExternalSubtitle(
        remote: URL, url: String, title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        context: MPVNativeHandle, load: PlayerLoadToken, generation: (request: UInt64, manual: UInt64),
        predecessor: MPVRemoteReferenceCancellation?,
        remoteCancellation: MPVRemoteReferenceCancellation,
        capture: MPVRemoteReferenceTransport.Capture,
        cancellation: SubtitleEmbeddedExtractor.TimingWindowCancellation,
        normalMount: AutomaticSubtitleMountReceipt?,
        localSnapshot: AutomaticSubtitleSnapshot?, permitsUse: @escaping @Sendable () -> Bool,
        retirementStopper: MPVSubtitleRetirementStopper,
        referenceLanguage: String? = nil, referenceForced: Bool? = nil,
        verdict: MPVSubtitleTimingVerdictSlot? = nil,
        finish: MPVMainCompletion<PlayerSubtitleAlignmentResult>
    ) {
        let installed = native.read { state -> Bool in
            state.context === context &&
                  state.loadProvenance.callbackToken(requiresLoadedFile: true) == load &&
                  state.externalSubtitleRequestGeneration == generation.request &&
                  state.subtitleAlignmentGeneration == generation.manual &&
                  state.subtitleRemoteCancellation === remoteCancellation
        }
        guard installed else { finish.finish(.superseded); return }
        Task.detached(priority: .utility) { [weak self, context] in
            if let predecessor { await predecessor.waitForCompletion() }
            guard let self, !cancellation.isCancelled, !remoteCancellation.isCancelled,
                  permitsUse(),
                  self.nativeContext === context, self.callbackLoadToken(requiresLoadedFile: true) == load,
                  self.externalSubtitleRequestGeneration == generation.request,
                  self.native.read({ $0.subtitleAlignmentGeneration }) == generation.manual,
                  let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                finish.finish(.superseded); return
            }
            let result = await self.prepareAndMountRemoteSubtitle(remote: remote, url: url, title: title,
                lang: lang, owner: owner, context: context, load: load, generation: generation,
                capture: capture, cancellation: cancellation, remoteCancellation: remoteCancellation,
                normalMount: normalMount, localSnapshot: localSnapshot, permitsUse: permitsUse,
                retirementStopper: retirementStopper, effect: effect, referenceLanguage: referenceLanguage,
                referenceForced: referenceForced, verdict: verdict)
            CredentialPublicationOutbox.endSubtitleEffect(effect)
            finish.finish(result)
        }
    }

    private nonisolated func prepareAndMountRemoteSubtitle(
        remote: URL, url: String, title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        context: MPVNativeHandle, load: PlayerLoadToken, generation: (request: UInt64, manual: UInt64),
        capture: MPVRemoteReferenceTransport.Capture,
        cancellation: SubtitleEmbeddedExtractor.TimingWindowCancellation,
        remoteCancellation: MPVRemoteReferenceCancellation,
        normalMount: AutomaticSubtitleMountReceipt?,
        localSnapshot: AutomaticSubtitleSnapshot?, permitsUse: @escaping @Sendable () -> Bool,
        retirementStopper: MPVSubtitleRetirementStopper,
        effect: CredentialPublicationOutbox.SubtitleEffectLease,
        referenceLanguage: String?, referenceForced: Bool?,
        verdict: MPVSubtitleTimingVerdictSlot?
    ) async -> PlayerSubtitleAlignmentResult {
        guard let track = Int(exactly: capture.sid), let stream = Int(exactly: capture.stream) else { return .unavailable }
        let identity = SubtitleReferencePreparation.Identity(originalJob: UUID(), originalLoad: load,
            originalReferenceTrackID: track, originalReferenceStreamIndex: stream,
            originalManualGeneration: generation.manual, originalAccount: owner.account,
            originalApplicationEpoch: owner.applicationEpoch, originalProfileID: owner.profileID)
        let cleanup = MPVRemoteSubtitleCleanup(cancellation: remoteCancellation,
            stopOnUnconfirmed: { retirementStopper.requestStop() })
        guard let registration = CredentialPublicationOutbox.registerSubtitleRenderer(effect, revoke: {
            cleanup.requestRevoke(context: context)
        }) else { return .superseded }
        context.observeDestruction(id: cleanup.destructionObserverID) {
            _ = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
        }
        func close(_ desired: PlayerSubtitleAlignmentResult) -> PlayerSubtitleAlignmentResult {
            CredentialPublicationOutbox.unregisterSubtitleRenderer(registration) ? desired : .needsStop
        }
        func current() -> Bool {
            permitsUse()
                && !cancellation.isCancelled && !remoteCancellation.isCancelled && !cleanup.retirementRequested
                && nativeContext === context && callbackLoadToken(requiresLoadedFile: true) == load
                && externalSubtitleRequestGeneration == generation.request
                && native.read({ $0.subtitleAlignmentGeneration }) == generation.manual
        }
        // READ captures its owned original resource before any external subtitle fetch starts.
        // Its utility work and later final-owner validation never occupy the MPV event queue.
        guard current() else { return close(.superseded) }
        let read = await context.referenceCommand(.read(capture), cancellation: remoteCancellation)
        cleanup.receivedRead(read)
        guard case .read(let reference) = read else {
            guard current() else { return close(.superseded) }
            let reason: SubtitleReferenceProbeFailure = switch read {
            case .rejected: .readRejected
            case .unconfirmed: .readUnconfirmed
            case .terminated: .readTerminated
            default: .invalidResponse
            }
            DiagnosticsLog.log("subtitles", "reference check reason=\(reason.rawValue)")
            verdict?.record(reason.verdict)
            return close(.unavailable)
        }
        guard current() else { return close(.superseded) }
        let bytes: Data?
        if let normalMount { bytes = normalMount.externalBytes }
        else if let localSnapshot { bytes = localSnapshot.bytes }
        else {
            let local: URL? = await withCheckedContinuation { continuation in
                if let cached = Self.cachedSubtitleFile(for: remote) { continuation.resume(returning: cached) }
                else {
                    Self.downloadSubtitle(remote, timeout: Self.subtitleDownloadTimeout,
                        retriesLeft: Self.subtitleDownloadRetries) { continuation.resume(returning: $0) }
                }
            }
            bytes = local.flatMap(MPVOwnedSubtitleTransport.externalSRT)
        }
        guard current() else { return close(.superseded) }
        guard let bytes else { verdict?.record(.notEligible); return close(.unavailable) }
        // The facts ride on a copy for the app's own rules; the native commands keep the receipt as read.
        var factual = reference
        factual.referenceLanguage = referenceLanguage
        factual.referenceForced = referenceForced
        let prepared: SubtitleRemoteReferencePreparation.Prepared
        switch SubtitleRemoteReferencePreparation.prepare(identity: identity,
            reference: factual, externalSRT: bytes, cancellation: cancellation) {
        case .success(let value): prepared = value
        case .failure(.nativeRefused(let outcome, reference: let kept)):
            verdict?.record(SubtitleTimingVerdict(outcome, sent: []), reference: kept)
            return close(cancellation.isCancelled ? .superseded : .unmatched)
        case .failure:
            return close(cancellation.isCancelled ? .superseded : .unmatched)
        }
        verdict?.record(SubtitleTimingVerdict(.aligned(prepared.file, prepared.reference.facts),
            sent: Self.sentSubtitleCues(bytes)), reference: prepared.reference)
        guard current(), let payload = MPVRemoteReferenceTransport.payload(prepared.file, language: lang) else {
            return close(.superseded)
        }
        let preparation = await context.referenceCommand(.prepare(reference), payload: payload,
            cancellation: remoteCancellation)
        guard case .prepared(let grant, let ticket) = preparation, grant == reference.grant else {
            return close(cancellation.isCancelled ? .superseded : .unavailable)
        }
        guard current() else { return close(.superseded) }
        let commit = await context.referenceCommand(.commit(reference, ticket: ticket), cancellation: remoteCancellation)
        guard case .committed(let committedGrant, let committedTicket) = commit,
              committedGrant == reference.grant, committedTicket == ticket else {
            return close(cancellation.isCancelled ? .superseded : .unavailable)
        }
        let result: PlayerSubtitleAlignmentResult = await withCheckedContinuation { continuation in
            queue.async { [weak self, context, prepared] in
                guard let self else {
                    let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                    continuation.resume(returning: closed ? .superseded : .needsStop); return
                }
                guard permitsUse() else {
                    let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                    continuation.resume(returning: closed ? .superseded : .needsStop); return
                }
                // Native commit is already atomic. As on the local path, a newer pending A3
                // cannot rename this winning A2 failure; manual/load/owner retirement still denies it.
                let handoff = self.acceptCommittedSubtitleAlignment(request: generation.request,
                    manualGeneration: generation.manual, context: context, load: load,
                    registration: registration, selection: .init(url: url, title: title, lang: lang),
                    ticket: ticket, owner: owner, cleanup: cleanup, remoteGrant: reference.grant)
                withExtendedLifetime(prepared) {}
                if handoff.accepted {
                    let oldClosed = handoff.retired.map { CredentialPublicationOutbox.unregisterSubtitleRenderer($0) } ?? true
                    continuation.resume(returning: oldClosed ? .aligned : .needsStop)
                } else {
                    let closed = CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
                    continuation.resume(returning: closed ? .superseded : .needsStop)
                }
            }
        }
        withExtendedLifetime(prepared) {}
        return result
    }

    private nonisolated func applyExternalSubtitle(
        _ localFile: URL, title: String, lang: String, context: MPVNativeHandle,
        loadToken: PlayerLoadToken, requestGeneration: UInt64
    ) -> Bool {
        // Deny stale fetches and detach their old alignment bookkeeping while load admission
        // is held, then release every host mutex before exact renderer cleanup can wait on mpv.
        let retirement = context.withBorrow { _ -> (
            SubtitleEmbeddedExtractor.TimingWindowCancellation?,
            CredentialPublicationOutbox.SubtitleRendererRegistration?,
            MPVRemoteReferenceCancellation?
        )? in
            loadTokenLock.lock(); defer { loadTokenLock.unlock() }
            guard nativeContext === context, !context.isRetired,
                  externalSubtitleRequestGeneration == requestGeneration,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: loadToken, activeToken: loadProvenance.activeToken
                  ) else { return nil }
            return takeSubtitleAlignmentRetirement()
        } ?? nil
        guard let retirement else { return false }
        retirement.0?.cancel()
        retirement.2?.cancel()
        if let registration = retirement.1 {
            CredentialPublicationOutbox.unregisterSubtitleRenderer(registration)
        }
        // An intervening new pick/load gets a different request generation and cannot be
        // overwritten after the unlocked cleanup. Ordinary sub-add retains its existing guard.
        return context.withBorrow { handle in
            loadTokenLock.lock(); defer { loadTokenLock.unlock() }
            guard nativeContext === context, !context.isRetired,
                  externalSubtitleRequestGeneration == requestGeneration,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: loadToken, activeToken: loadProvenance.activeToken
                  ) else { return false }
            return mountLocalExternalSubtitle(localFile, title: title, lang: lang, handle: handle)
        } ?? false
    }

    private nonisolated func mountLocalExternalSubtitle(_ localFile: URL, title: String, lang: String,
        handle: OpaquePointer, select: Bool = true) -> Bool {
        var arguments = makeCArgs("sub-add", [localFile.path, select ? "select" : "auto", title, lang])
            .map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for case let pointer? in arguments { free(UnsafeMutablePointer(mutating: pointer)) }
        }
        let status = mpv_command(handle, &arguments)
        checkError(status)
        // `select` makes the added file the primary; draw it even if subtitles were hidden by an earlier Off.
        if status >= 0, select { setString(MPVProperty.subVisibility, "yes", handle: handle) }
        return status >= 0
    }

    /// The cache contains only owned URLs. A purged file evicts its entry atomically.
    private nonisolated static func cachedSubtitleFile(for remote: URL) -> URL? {
        subtitleCache.withLock { cache in
            guard let file = cache.files[remote] else { return nil }
            if FileManager.default.fileExists(atPath: file.path) { return file }
            cache.files[remote] = nil
            cache.order.removeAll { $0 == remote }
            return nil
        }
    }

    /// Download `remote` on the shared cached session, write it to a DETERMINISTIC temp file (hashed from the
    /// URL, so it survives and is reused across the session), record it in the cache, and hand the local file
    /// to `done` on failure/success. Retries ONCE on a failed/empty/timed-out response before giving up.
    private nonisolated static func downloadSubtitle(_ remote: URL, timeout: TimeInterval, retriesLeft: Int,
                                         done: @escaping @Sendable (URL?) -> Void) {
        // Route through the pinned transport (resolve-once, connect to a vetted numeric peer) so an add-on
        // subtitle hostname cannot re-resolve to a private address between validation and the socket open.
        // Plain-HTTP subtitle URLs fail closed here, exactly like the AVPlayer overlay path (SubtitleFileFetcher).
        guard remote.scheme?.lowercased() == "https" else { done(nil); return }
        Task.detached(priority: .utility) {
            var limits = PinnedHTTPClient.Limits()
            limits.maximumBodyBytes = maximumExternalSubtitleBytes
            limits.maximumStreamBytes = maximumExternalSubtitleBytes
            limits.maximumWireBytes = maximumExternalSubtitleBytes + 32 * 1024
            limits.timeout = max(0.1, timeout)
            do {
                let response = try await PinnedHTTPClient.execute(.init(url: remote), limits: limits)
                // Redirects fail closed (the pinned transport does not follow them) and the body is
                // budget-bounded before it is written to disk.
                guard (200 ..< 300).contains(response.statusCode),
                      !response.body.isEmpty,
                      response.body.count <= maximumExternalSubtitleBytes else { done(nil); return }
                let ext = subtitleExtension(for: remote, contentType: response.headers["content-type"])
                // Deterministic, content-addressed filename so the same subtitle reuses one on-disk file all session
                // AND two distinct URLs never collide onto the same file (a 64-bit `hashValue` gives no such
                // guarantee, which would let one track's file serve the other's cached entry).
                let digest = SHA256.hash(data: Data(remote.absoluteString.utf8))
                let name = "stremiox-sub-\(digest.map { String(format: "%02x", $0) }.joined()).\(ext)"
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                guard (try? response.body.write(to: tmp)) != nil else { done(nil); return }
                rememberSubtitleFile(remote, tmp)
                done(tmp)
            } catch {
                if retriesLeft > 0 {
                    downloadSubtitle(remote, timeout: timeout, retriesLeft: retriesLeft - 1, done: done)
                } else { done(nil) }
            }
        }
    }

    /// Best-effort subtitle file extension so mpv parses the downloaded bytes (it sniffs format too, but a
    /// correct extension is the reliable hint). Prefer the URL's own extension, then the content type, else srt.
    private nonisolated static func subtitleExtension(for url: URL, contentType: String?) -> String {
        let known = ["srt", "vtt", "ass", "ssa", "sub", "smi"]
        let ext = url.pathExtension.lowercased()
        if known.contains(ext) { return ext }
        if let ct = contentType?.lowercased() {
            if ct.contains("vtt") { return "vtt" }
            if ct.contains("ass") || ct.contains("ssa") { return "ass" }
        }
        return "srt"
    }

    /// Manual subtitle sync, in seconds (positive = subtitles appear later). Maps to mpv `sub-delay`.
    func setSubDelay(_ seconds: Double) {
        retireSubtitleAlignment()
        enqueueManualSubtitleProperty("sub-delay", String(format: "%.2f", seconds))
    }

    /// Video frame-rate for the community-subtitle release fingerprint. Prefers the container-declared fps,
    /// falling back to the estimated video-filter fps; 0 when unknown (the fingerprint tolerates a 0/absent
    /// value). Read off the player state exactly like the HDR path already reads `container-fps`.
    func containerFrameRate() -> Double {
        let container = getDouble("container-fps")
        if container > 0 { return container }
        return getDouble("estimated-vf-fps")
    }

    /// Media runtime in seconds for the community-subtitle release fingerprint (the same `duration` property
    /// the scrubber/trickplay read). 0 before the file is open.
    func mediaDurationSeconds() -> Double { getDouble("duration") }

    /// The current subtitle delay in seconds (mpv `sub-delay`), read back so the sync-capture path can pool
    /// the user's learned offset. 0 when unset / unavailable.
    func currentSubDelaySeconds() -> Double { getDouble("sub-delay") }

    // MARK: - Subtitle timing seam (design 5.5, task A4)

    var subtitleTimingSink: PlayerSubtitleTimingSink?
    private var subtitleTimingGate = SubtitleTimingEventGate()
    private var subtitleReferenceRetention = SubtitleReferenceRetention<PlayerLoadToken>()
    /// Files mounted through `mountPreparedLocalSubtitle` in the current load, by mount.
    private var mountedSubtitleTracks: [SubtitleMountID: Int] = [:]
    /// Their track ids, hidden from the subtitle list: the viewer sees one row per subtitle.
    private var preparedSubtitleTrackIDs: Set<Int> = []
    /// The automatic path's raw files on screen in the current load, by identity URL, until adopted as a mount.
    private var automaticSubtitleTracks: [String: Int] = [:]
    /// Their mount receipts: a later attempt on the same bytes selects the track again instead of adding it.
    private var originalSubtitleMounts = SubtitleOriginalMounts<PlayerLoadToken, AutomaticSubtitleMountReceipt>()

    var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot? {
        subtitleReferenceRetention.snapshot(for: activeLoadToken)
    }

    /// A new load drops the seam's per-load state; late events of the old load are refused by the gate.
    private func resetSubtitleTimingSeam() {
        subtitleTimingGate.reset()
        subtitleReferenceRetention.load(nil)
        mountedSubtitleTracks = [:]
        native.update { $0.downloadSubtitle = nil }
        preparedSubtitleTrackIDs = []
        automaticSubtitleTracks = [:]
        originalSubtitleMounts.reset()
    }

    private func emitSubtitleTiming(_ event: PlayerSubtitleTimingEvent?) {
        guard let event, let sink = subtitleTimingSink else { return }
        sink(event)
    }

    /// Reports an automatic attempt's verdict once, after its mount, and keeps its reference for this load.
    private func reportSubtitleTimingVerdict(url: String, request: UInt64, load: PlayerLoadToken,
        result: PlayerSubtitleAlignmentResult, slot: MPVSubtitleTimingVerdictSlot) {
        let record = slot.take()
        let end: SubtitleAttemptEnd
        switch result {
        case .aligned: end = .applied
        case .unavailable, .unmatched, .failed: end = .ended
        case .superseded: end = .superseded
        case .needsStop: end = .stopped
        }
        guard end != .superseded, activeLoadToken == load else { return }
        if let reference = record.reference {
            subtitleReferenceRetention.load(load)
            subtitleReferenceRetention.retain(reference, for: load)
        }
        guard let verdict = SubtitleTimingVerdict.reported(recorded: record.verdict, end: end) else { return }
        emitSubtitleTiming(subtitleTimingGate.verdict(url: url, request: request, verdict))
    }

    /// The cues of the subtitle as it was sent, for the measured correction. A cue the parser cannot place
    /// is left out; the verdict is then unmeasured: it carries no number and never folds.
    private nonisolated static func sentSubtitleCues(_ bytes: Data) -> [SubtitleTimedCue] {
        SubtitleCueRenderer.parse(data: bytes).compactMap { cue in
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end <= 604_800 else { return nil }
            return SubtitleTimedCue(startMs: Int64((cue.start * 1000).rounded()),
                                    endMs: Int64((cue.end * 1000).rounded()), text: cue.text)
        }
    }

    func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let context = nativeContext else { completion(false); return }
        // A delay write retires drawn corrected cues natively; keep the bookkeeping in step, as a nudge does.
        retireSubtitleAlignment()
        let load = callbackLoadToken(requiresLoadedFile: false)
        queue.async { [weak self, context] in
            guard let self else { Task { @MainActor in completion(false) }; return }
            let confirmed = context.withBorrow { handle -> Bool in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context,
                      self.callbackLoadToken(requiresLoadedFile: false) == load else { return false }
                self.setString("sub-delay", "0", handle: handle)
                var delay = Double.nan
                return mpv_get_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &delay) >= 0 && delay == 0
            } ?? false
            Task { @MainActor in completion(confirmed) }
        }
    }

    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64? {
        guard file.isFileURL, mount.base != .original || sourcePermit != nil, sourcePermit?() != false,
              let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, bytes > 0,
              let context = nativeContext, let load = activeLoadToken else { completion(nil); return nil }
        // A prepared file is a new subtitle choice: it supersedes an older external request now, exactly as a
        // viewer pick does, so a late automatic result cannot land over it.
        let mountGeneration = native.update { state -> UInt64 in
            state.externalSubtitleRequestGeneration &+= 1
            return state.externalSubtitleRequestGeneration
        }
        queue.async { [weak self, context] in
            guard let self else { Task { @MainActor in completion(nil) }; return }
            let result: (added: Bool, track: Int?) = context.withBorrow { handle -> (added: Bool, track: Int?) in
                self.loadTokenLock.lock(); defer { self.loadTokenLock.unlock() }
                guard self.nativeContext === context, !context.isRetired,
                      self.externalSubtitleRequestGeneration == mountGeneration,
                      self.callbackLoadToken(requiresLoadedFile: true) == load,
                      context.reserveAutomaticSubtitleFile(bytes: bytes) else { return (false, nil) }
                let offline = mount.subtitleKey.hasPrefix("file:download:")
                if offline {
                    guard sourcePermit != nil, let count = self.diagnosticInt("track-list/count", handle: handle),
                          (0..<4096).contains(count) else {
                        context.releaseUninstalledAutomaticSubtitleFile(bytes: bytes)
                        return (false, nil)
                    }
                }
                guard sourcePermit?() != false, self.mountLocalExternalSubtitle(file, title: title, lang: lang,
                                                                                 handle: handle, select: !offline) else {
                    context.releaseUninstalledAutomaticSubtitleFile(bytes: bytes)
                    return (false, nil)
                }
                if offline, let sourcePermit {
                    let track = self.selectDownloadTrack(file, load: load, handle: handle, permits: sourcePermit)
                    return (track != nil, track)
                }
                return (true, Self.selectedExternalSubtitle(handle, localFile: file).flatMap { Int(exactly: $0) })
            } ?? (false, nil)
            let added = result.added
            // The old presentation (a correction drawn over the raw file) is retired only once the new file is
            // selected: the track switch has already replaced it on screen, so the raw timing never shows in
            // between. Outside load admission, like every retirement. A refused mount changes nothing.
            if added { self.retireSubtitleAlignment() }
            let mounted = result.track
            Task { @MainActor [weak self] in
                if mount.subtitleKey.hasPrefix("file:download:"), sourcePermit?() == false {
                    self?.withdrawExpiredDownloadSubtitle(load: load)
                }
                guard let self, let mounted, self.activeLoadToken == load,
                      self.externalSubtitleRequestGeneration == mountGeneration, sourcePermit?() != false else {
                    completion(nil)
                    return
                }
                self.mountedSubtitleTracks[mount] = mounted
                // The original file is the subtitle's own row; only prepared corrections stay out of the list.
                if mount.base != .original { self.preparedSubtitleTrackIDs.insert(mounted) }
                completion(mounted)
            }
        }
        // Cancellation must target this queued operation, not an unrelated prepared-file counter.
        return mountGeneration
    }

    func isMountedAddonSubtitle(track: Int, load: PlayerLoadToken, url: URL, key: String) -> Bool {
        guard track >= 0, activeLoadToken == load else { return false }
        // Off can stop alignment after the row is mounted. This identifies the track only.
        if let adopted = mountedSubtitleTracks[SubtitleMountID(subtitleKey: key, base: .original)] {
            return adopted == track
        }
        return originalSubtitleMounts.reusable(url: url.absoluteString, load: load)?.trackID == Int64(track)
    }

    func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool {
        guard let track = mountedSubtitleTracks[id] else { return false }
        setSubtitleTrack(track, visible: true)
        return true
    }

    func adoptMountedSubtitle(url: String, as id: SubtitleMountID) {
        guard let track = automaticSubtitleTracks[url] else { return }
        mountedSubtitleTracks[id] = track
    }

    private func hidingPreparedSubtitleTracks(_ tracks: [MPVTrack]) -> [MPVTrack] {
        guard !preparedSubtitleTrackIDs.isEmpty else { return tracks }
        return tracks.filter { $0.type != "sub" || !preparedSubtitleTrackIDs.contains($0.id) }
    }

    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        let origin = loadProvenance
        guard origin.callbackToken(requiresLoadedFile: true) == load, let entry = origin.activeEntryID,
              let track = diagnosticInt(MPVProperty.aid), track > 0, let seconds = diagnosticDouble("audio-delay"),
              callbackLoadToken(requiresLoadedFile: true) == load, loadProvenance.activeEntryID == entry else { return nil }
        return (entry, track, seconds)
    }

    /// Manual audio sync, in seconds. Maps to mpv `audio-delay`.
    func setAudioDelay(_ seconds: Double) { setString("audio-delay", String(format: "%.2f", seconds)) }

    /// Current media summary for the player's metadata line: encoded video size and active audio codec.
    /// The channel field stays zero on this unchanged libmpv lane; produced-channel truth is currently owned
    /// only by the AVPlayer remux, where source and encoded output can differ.
    func mediaSummary() -> (width: Int, height: Int, audioCodec: String, audioChannels: Int) {
        guard mpv != nil else { return (0, 0, "", 0) }
        return (getInt("video-params/w"), getInt("video-params/h"),
                getString("audio-codec-name") ?? "", 0)
    }

    /// Sampled only by existing track/gamma events, never by the transport/frame clock.
    func playbackMetadataFacts() -> PlaybackMetadataFacts {
        guard mpv != nil else { return PlaybackMetadataFacts() }
        let width = getInt("video-params/w"), height = getInt("video-params/h")
        let range = PlaybackMetadataFacts.mpvRange(
            getString("video-out-params/gamma") ?? getString(MPVProperty.videoParamsGamma) ?? "")
        let audioIDBefore = getString(MPVProperty.aid).flatMap(Int.init)
        let selected = tracks(ofType: "audio").first { $0.selected && $0.isSelectable }
        let codec = selected == nil ? "" : (getString("audio-codec-name") ?? "")
        let channels = selected == nil ? 0 : getInt("audio-params/channel-count")
        let audioIDAfter = getString(MPVProperty.aid).flatMap(Int.init)
        let audioCurrent = PlaybackMetadataFacts.audioSelectionMatches(
            selectedRowID: selected?.id, beforeID: audioIDBefore, afterID: audioIDAfter)
        return PlaybackMetadataFacts(
            width: width, height: height, dynamicRange: range,
            audioSelected: audioCurrent, audioLanguage: audioCurrent ? (selected?.lang ?? "") : "",
            audioCodec: audioCurrent ? codec : "", audioChannels: audioCurrent ? channels : 0)
    }

    /// Persisted video-size mode, read at startup so the first frame already uses it.
    private(set) var videoSizeMode = UserDefaults.standard.string(forKey: "stremiox.videoSize") ?? MPVMetalViewController.defaultVideoSizeMode

    /// Default sizing per device. iPhone fills the screen (crop) so a 16:9 stream doesn't leave thick side
    /// bars on a tall phone in landscape, the "thick bezels, fill it like this" report. iPad / Mac / Apple
    /// TV keep "original" (whole frame, letterboxed): their larger screens make bars fine, and cropping a
    /// 2.39:1 film on a TV would lose too much of the picture. The user can still change it in the player's
    /// Aspect control, which persists the override.
    private static var defaultVideoSizeMode: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone ? "fill" : "original"
        #else
        return "original"
        #endif
    }

    /// Video sizing. "original" (default) = the whole frame at its correct aspect, with bars where
    /// the film is wider/narrower than the screen, exactly like actual Stremio. "zoom" crops to fill
    /// the screen; "stretch" distorts to fill. The render now looks identical across clips because
    /// the drawable is pinned to the screen size every layout (the real "4 videos 4 sizes" fix).
    func setVideoSize(_ mode: String) {
        videoSizeMode = mode
        UserDefaults.standard.set(mode, forKey: "stremiox.videoSize")
        applyVideoSize { self.setString($0, $1) }
    }

    #if os(iOS)
    private var pictureZoom: CGFloat = 1

    func setPictureZoom(_ scale: CGFloat) {
        guard scale.isFinite, (1...3).contains(scale), scale != pictureZoom else { return }
        pictureZoom = scale
        // mpv uses powers of two and keeps its subtitle renderer outside this transform.
        setString("video-zoom", String(log2(Double(scale))))
    }
    #endif

    /// Apply `videoSizeMode` via `set`, `mpv_set_option_string` before init, `setString` (property)
    /// after, so the mode is realised identically at startup and on every video-output rebuild.
    /// When true, this instance ALWAYS crops-to-fill regardless of the user's global videoSize setting. Set
    /// only by the ambient hero trailer clip (#44) so it fills the whole hero band instead of letterboxing in
    /// a small centered box on iPad/Mac/tvOS. Never set on the main player, so real playback aspect is unchanged.
    var forceFillVideo = false

    private func applyVideoSize(_ set: (String, String) -> Void) {
        if forceFillVideo { set("keepaspect", "yes"); set("panscan", "1.0"); return }   // ambient hero: fill the band
        switch videoSizeMode {
        case "zoom", "fill": set("keepaspect", "yes"); set("panscan", "1.0")   // crop to fill
        case "stretch":      set("keepaspect", "no");  set("panscan", "0.0")   // distort to fill
        default:             set("keepaspect", "yes"); set("panscan", "0.0")   // original: whole frame, keep aspect
        }
    }

    func setSpeed(_ speed: Double) { setString(MPVProperty.speed, String(format: "%.2f", speed)) }

    /// Live playback position (mpv `time-pos`), for the wall-clock trickplay capture driver. 0 before the
    /// first frame or when nothing is open.
    var playbackPositionSeconds: Double { getDouble("time-pos") }

    #if os(macOS)
    // Explicitly chosen for the current load only. Never raise volume-max or
    // restore a boost from preferences, a previous load or an output change.
    private(set) var macVolumeBoost: Int?

    var macVolumeLevels: [Int] {
        guard !startMuted, !exclusiveSoundOutput, let owner = activeLoadToken, callbackLoadToken(requiresLoadedFile: true) == owner,
              getDouble("volume") == Double(macVolumeBoost ?? 100) else { return [] }
        return MacVolumeHeadroom.levels(maximum: min(getDouble("options/volume-max"), Double(soundCeiling)),
            format: getString("audio-out-params/format"), spdif: getString("audio-spdif"),
            volume: Double(macVolumeBoost ?? 100), audible: getString("mute") == "no" &&
                getInt("audio-out-params/channel-count") > 0 && getInt("audio-out-params/samplerate") > 0)
    }

    func macVolumeChoices(playerVolume: Double, muted: Bool) -> [Int] {
        let levels = playerVolume == 100 && !muted ? macVolumeLevels : []
        guard !levels.isEmpty || macVolumeBoost != nil else { return [] }
        return [100] + levels
    }

    @discardableResult
    func setMacVolumeLevel(_ level: Int, owner: PlayerLoadToken) -> Bool {
        guard let handle = mpv, activeLoadToken == owner, callbackLoadToken(requiresLoadedFile: true) == owner
        else { return false }
        if level == 100 { return resetMacVolumeBoost() }
        guard macVolumeLevels.contains(level),
              mpv_set_property_string(handle, "volume", String(level)) >= 0 else { return false }
        macVolumeBoost = level
        guard getDouble("volume") == Double(level), activeLoadToken == owner else {
            resetMacVolumeBoost()
            return false
        }
        return true
    }

    @discardableResult
    private func resetMacVolumeBoost() -> Bool {
        guard macVolumeBoost != nil else { return true }
        guard let handle = mpv else { macVolumeBoost = nil; return true }
        guard let raw = getString("volume"), let current = Double(raw), current.isFinite, current >= 0 else {
            // Keep revocation pending. An unreadable level may already be quieter.
            setFlag("mute", true)
            return false
        }
        let limit = min(soundCeiling, 100)
        if current <= Double(limit) {
            macVolumeBoost = nil
            return true
        }
        guard mpv_set_property_string(handle, "volume", String(limit)) >= 0,
              getDouble("volume") == Double(limit) else {
            setFlag("mute", true)
            return false
        }
        macVolumeBoost = nil
        return true
    }
    #endif

    /// Live audio volume on mpv's 0...100 scale (`volume` property; 100 = source level). Clamped 0...100.
    /// Independent of `mute`, so the chrome can restore the level after an unmute.
    func setVolume(_ volume0to100: Double) {
        #if os(macOS)
        guard resetMacVolumeBoost() else { return }
        #endif
        if startMuted {
            previewVolumeReady = false
            guard previewAudio, let capped = previewSoundProfile?.previewVolume(volume0to100), let handle = mpv else {
                setMuted(true)
                return
            }
            let level = min(previewSound.volumeLimit, capped)
            previewVolumeReady = mpv_set_property_string(handle, "volume", String(level)) >= 0
            if !previewVolumeReady { setMuted(true) }
            return
        }
        guard let handle = mpv else { return }
        let v = openingSound.preferences.volume(volume0to100)
        volumeWriteFailed = mpv_set_property_string(handle, "volume", String(v)) < 0
        if volumeWriteFailed { setFlag("mute", true) }
    }

    private func reportPreviewAudio(_ state: TrailerPreviewAudio.Output) {
        guard state != previewOutput else { return }
        previewOutput = state
        let source = playAudioSidecarURL == nil ? "single" : "paired"
        DiagnosticsLog.log("trailer", "preview-audio state=\(state.rawValue) source=\(source)")
    }

    #if canImport(UIKit)
    /// On TV use a mixable media session and resample to the active HDMI route.
    /// On iPhone/iPad respect the silent switch. Never take the fullscreen route.
    private func restorePreviewSession(initial: Bool = false, reconfigured: Bool = false) -> Bool {
        guard startMuted, previewAudio, let handle = mpv, UIApplication.shared.applicationState == .active,
              !FullscreenPlaybackGate.shared.playerActive else { return false }
        let session = AVAudioSession.sharedInstance()
        do {
            #if os(tvOS)
            let changed = session.category != .playback || !session.categoryOptions.contains(.mixWithOthers)
            if changed { try session.setCategory(.playback, mode: .default, options: [.mixWithOthers]) }
            #else
            let changed = session.category != .ambient
            if changed { try session.setCategory(.ambient, mode: .default) }
            #endif
            // A matching category alone says nothing about activation after an interruption.
            if changed || !reconfigured { try session.setActive(true) }
            if let rate = previewSound.routeRate(session.sampleRate), rate != previewSampleRate {
                let result = initial ? mpv_set_option_string(handle, "audio-samplerate", String(rate))
                    : mpv_set_property_string(handle, "audio-samplerate", String(rate))
                if result >= 0 { previewSampleRate = rate }
            }
            return true
        } catch {
            return false
        }
    }
    #endif

    /// Late audio can become ready after the video. A decoded stream or null
    /// driver alone cannot certify that the preview has a real audio output.
    var trailerSoundEnabled: Bool {
        guard startMuted, previewAudio, previewSound.mayUnmute else { return false }
        let state = TrailerPreviewAudio.output(muted: diagnosticFlag("mute"), volume: diagnosticDouble("volume"),
                                               driver: diagnosticString("current-ao"),
                                               rate: diagnosticInt("audio-out-params/samplerate"))
        if state != .muted || previewOutput != .sessionPending { reportPreviewAudio(state) }
        return state == .ready
    }

    /// A trailer's separate sound never opened, or ended before its picture. Sound the viewer turned off, a
    /// mute and an output that is not there are no failure of the clip.
    func trailerSoundIsMissing(for owner: PlayerLoadToken) -> Bool {
        guard !startMuted, mpv != nil, activeLoadToken == owner, callbackLoadToken(requiresLoadedFile: true) == owner,
              let count = diagnosticInt("track-list/count"), (1...64).contains(count) else { return false }
        guard (0..<count).contains(where: { diagnosticString("track-list/\($0)/type") == "audio" }) else { return true }
        // The engine has no sound clock once the selected track has run out.
        return diagnosticString("aid").map { $0 != "no" } == true && diagnosticDouble("audio-pts") == nil
    }

    private func deferPreviewSound() {
        setFlag("mute", true)
        previewSound.activationFailed()
        reportPreviewAudio(.sessionPending)
    }

    private func activatePreviewSound() {
        guard previewSound.mayUnmute, previewVolumeReady, !FullscreenPlaybackGate.shared.playerActive else { return }
        guard previewSoundProfile?.current == true else { setMuted(true); return }
        #if canImport(UIKit)
        guard restorePreviewSession() else { deferPreviewSound(); return }
        #endif
        if !setFlag("mute", false) { deferPreviewSound() }
    }

    /// Only reached from the visible preview's advancing video. A pause, disappearance,
    /// user mute or new owner cancels permission to retry. Never block the UI opening audio.
    func repairTrailerSound(for owner: PlayerLoadToken) {
        guard startMuted, previewAudio, previewSound.requested, let handle = mpv,
              activeLoadToken == owner, callbackLoadToken(requiresLoadedFile: true) == owner,
              !FullscreenPlaybackGate.shared.playerActive else { return }
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        guard previewSoundProfile?.current == true else { setMuted(true); return }
        if previewSound.takeActivationRetry() { activatePreviewSound(); return }
        guard previewOutput == .noOutput, !previewSound.customTrack, let sidecar = previewSidecar else { return }
        previewSidecar = nil  // inspect this leg at most once, including when the track already exists
        guard let count = diagnosticInt("track-list/count"), (1...64).contains(count) else { return }
        let hasTrack = (0..<count).contains { diagnosticString("track-list/\($0)/type") == "audio" }
        guard previewSound.takeSidecarRetry(hasTrack: hasTrack) else { return }
        let status = "audio-add".withCString { command in
            sidecar.absoluteString.withCString { url in
                var args: [UnsafePointer<CChar>?] = [command, url, nil]
                return mpv_command_async(handle, 0, &args)
            }
        }
        reportPreviewAudio(status >= 0 ? .retrySidecar : .sidecarRejected)
    }

    /// A preview is muted the moment it runs dry, when the engine can be busy for seconds.
    /// Home must not wait for it. Sound waits for the engine's answer instead, see `TrailerPreviewAudio.mayUnmute`.
    private func mutePreviewSoon() {
        guard let handle = mpv, let reply = previewSound.beginMute() else { return }
        var on: Int32 = 1 // MPV_FORMAT_FLAG is a 4-byte C int; the call copies it
        guard mpv_set_property_async(handle, reply, "mute", MPV_FORMAT_FLAG, &on) < 0 else { return }
        previewSound.muteRefused()
        setFlag("mute", true)
    }

    private func previewMuteAnswered(_ reply: UInt64, error: Int32, from context: MPVNativeHandle) {
        guard nativeContext === context, !context.isRetired, previewSound.muteFinished(reply) else { return }
        // The hero may have asked for sound since. This checks its permission again.
        if previewSound.requested { activatePreviewSound() } else if error < 0 { setFlag("mute", true) }
    }

    /// Mute / unmute the live audio output (mpv `mute`) without disturbing the `volume` level.
    func setMuted(_ muted: Bool) {
        guard muted || !startMuted || previewAudio else { return }
        if startMuted {
            previewSound.requestSound(!muted && previewVolumeReady)
            if previewSound.requested { activatePreviewSound(); return }
            mutePreviewSoon()
            return
        }
        #if os(macOS)
        guard resetMacVolumeBoost() else { return }
        #endif
        setFlag("mute", muted || volumeWriteFailed)
    }

    /// Whether VideoToolbox hardware decoding is currently requested (the player's Decoder option).
    private(set) var hardwareDecoding = true

    /// Switch between hardware (VideoToolbox) and software decoding at runtime. mpv re-probes the
    /// decoder on the property change, so this takes effect on the playing file without a reload.
    /// Software decode is a rescue path for clips whose hardware decode misbehaves (artifacts,
    /// green frames, unsupported profile); it costs CPU, so hardware stays the default.
    func setHardwareDecoding(_ on: Bool) {
        hardwareDecoding = on
        requestedHardwareDecoder = on ? MPVHardwareDecodePolicy.preferredVideoToolbox : "no"
        loggedHardwareDecoderNegotiation = false
        setString("hwdec", requestedHardwareDecoder)
    }

    /// Player-settings detail that preserves explicit intent while exposing negotiated truth. A silent
    /// VideoToolbox fallback therefore leaves Hardware selected, but no longer presents it as active.
    var hardwareDecoderSettingDetail: String {
        if MPVHardwareDecodePolicy.isSoftwareFallback(
            requested: requestedHardwareDecoder,
            active: getString("hwdec-current")) {
            return "VideoToolbox requested, software active"
        }
        return "recommended"
    }

    private func recordHardwareDecoderNegotiation() {
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        guard !loggedHardwareDecoderNegotiation,
              let handle = mpv,
              let owner = loadProvenance.callbackToken(requiresLoadedFile: true),
              let active = getString("hwdec-current"),
              getInt("video-params/w") > 0,
              getInt("video-params/h") > 0 else { return }
        loggedHardwareDecoderNegotiation = true
        let width = getInt("video-params/w")
        let height = getInt("video-params/h")
        let codec = getString("video-format") ?? getString("video-codec") ?? "unknown"
        let pixelFormat = getString("video-params/pixelformat") ?? "unknown"
        let hardwarePixelFormat = getString("video-params/hw-pixelformat") ?? "none"
        let codecProfile = MPVSeekTransportDiagnostic.codecProfile(from: handle)
        let fallback = MPVHardwareDecodePolicy.isSoftwareFallback(
            requested: requestedHardwareDecoder, active: active)
        DiagnosticsLog.log(
            "player",
            "hwdec negotiation load=\(owner.hashValue) requested=\(requestedHardwareDecoder) active=\(active) fallback=\(fallback) codec=\(codec) codecProfile=\(codecProfile.receipt) video=\(width)x\(height) pixelFormat=\(pixelFormat) hardwarePixelFormat=\(hardwarePixelFormat)"
        )
    }

    /// Inspect the catalogue in the linked mpv package, before replacing any custom audio filters.
    private func hasSessionAudioFilter(_ name: String) -> Bool {
        #if canImport(Libavfilter)
        return name.withCString { avfilter_get_by_name($0) != nil }
        #else
        return false
        #endif
    }

    func sessionAudioPresetDetail(for preset: PlayerSessionAudioPreset) -> String {
        if preset == .dialogue, let filter = preset.availableFilter({ hasSessionAudioFilter($0) }),
           filter != preset.filter { return "Speech EQ · softer overall" }
        return preset.detail
    }

    /// Presets are session-only and concrete-MPV-only; AVPlayer exposes no equivalent DSP path.
    /// Re-evaluated on every menu/action so route/output changes cannot use a cached eligibility claim.
    func sessionAudioPresetUnavailableReason(for preset: PlayerSessionAudioPreset) -> String? {
        guard mpv != nil, !startMuted else { return "Audio processing isn't ready" }
        if preset == .normal { return nil } // recovery/bitstream cleanup must remain possible
        guard sessionAudioPreset.selected != nil else { return PlayerSessionAudioPresetState.unknownState }
        guard callbackLoadToken(requiresLoadedFile: true) != nil else { return "Audio processing isn't ready" }
        // Configured bitstream intent is conservative: it may fall back to PCM, but DSP must not
        // silently force that fallback. nil is unknown/unsupported, never evidence of decoded PCM.
        guard let spdif = getString("audio-spdif") else { return "Audio processing availability is unknown" }
        guard spdif.isEmpty else { return "Unavailable while bitstream passthrough is enabled" }
        guard preset.hasRequiredFilters({ hasSessionAudioFilter($0) }) else { return "Audio filter unavailable" }
        return nil
    }

    @discardableResult
    func setSessionAudioPreset(_ preset: PlayerSessionAudioPreset) -> Bool {
        var next = sessionAudioPreset
        let unavailable = sessionAudioPresetUnavailableReason(for: preset)
        guard let handle = mpv, !startMuted else {
            let accepted = next.refuse(unavailable ?? "Audio processing isn't ready")
            sessionAudioPreset = next
            return accepted
        }
        if preset != .normal, let unavailable {
            let accepted = next.refuse(unavailable)
            sessionAudioPreset = next
            return accepted
        }
        if next.selected == preset {
            let accepted = next.apply(preset, unavailableReason: unavailable,
                                      command: { _ in -1 }, restore: { -1 })
            sessionAudioPreset = next
            return accepted
        }
        // Typed af snapshot is the existing lossless native-option transaction helper. Rollback
        // restores custom filter ordering/options exactly; string serialization is not a backup.
        guard let snapshot = MPVPlaybackProfileOption(handle: handle, name: "af") else {
            let accepted = next.refuse("Audio processing can't be safely changed on this player")
            sessionAudioPreset = next
            return accepted
        }
        let accepted = next.apply(preset, unavailableReason: unavailable,
                                  hasFilter: { hasSessionAudioFilter($0) }, command: { args in
            var status: Int32 = -1 // command() on an absent handle must never imply acceptance
            command("af", args: args.map { Optional($0) }, checkForErrors: false) { status = $0 }
            return status
        }, restore: {
            snapshot.restore(handle: handle, name: "af")
        })
        sessionAudioPreset = next
        return accepted
    }
    private var soundCodecs: String { openingSound.preferences.codecs }

    var soundRoute: PlayerSoundRoute {
        guard !startMuted, let load = callbackLoadToken(requiresLoadedFile: true),
              let track = diagnosticInt(MPVProperty.aid), track > 0, nativeMediaAdmission?() != false
        else { return .unknown }
        let sample = PlayerSoundRoute(driver: diagnosticString("current-ao"),
                                     format: diagnosticString("audio-out-params/format"),
                                     channels: diagnosticInt("audio-out-params/channel-count") ?? 0,
                                     sampleRate: diagnosticInt("audio-out-params/samplerate") ?? 0)
        guard load == callbackLoadToken(requiresLoadedFile: true), diagnosticInt(MPVProperty.aid) == track
        else { return .unknown }
        return sample
    }

    var customSoundOutput: Bool {
        PlayerSoundRequest.custom(appliedCustomOptionKeys) || diagnosticFlag("options/audio-exclusive") == true
    }

    var exclusiveSoundOutput: Bool {
        diagnosticString("current-ao") == "coreaudio_exclusive" || diagnosticFlag("options/audio-exclusive") == true
    }

    /// A candidate route allows the viewer to request passthrough. It proves nothing
    /// about the receiver's capabilities or the format the OS will ultimately deliver.
    var offersBitstream: Bool {
        guard !startMuted, openingSound.allowsReceiverRequests, !customSoundOutput, getString("audio-spdif") != nil,
              callbackLoadToken(requiresLoadedFile: true) != nil else { return false }
        #if canImport(UIKit)
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs
        guard outputPortType == .HDMI, ports.count == 1, ports.first?.portType == .HDMI else { return false }
        #if os(tvOS)
        return pinnedBitstreamOutput && AudioOutputMode.tvosSpdifExperimentEnabled
            && diagnosticString("current-ao") == "avfoundation"
        #else
        return diagnosticString("current-ao") == "audiounit"
        #endif
        #else
        guard let driver = diagnosticString("current-ao"), MPVOutputPolicy.isCoreAudioOutput(driver),
              driver != "coreaudio_exclusive" || soundMode == .passthrough,
              getString("audio-device") == "auto", let transport = ApplePlaybackOutput.rows().first?.1
        else { return false }
        return transport == "HDMI" || transport == "DisplayPort"
        #endif
    }

    private func writeSoundCodecs(_ requested: String) -> Bool {
        guard let handle = mpv, !customSoundOutput else { return false }
        let accepted = PlayerSoundRequest.change(to: requested, read: { getString("audio-spdif") },
            write: { mpv_set_property_string(handle, "audio-spdif", $0) >= 0 })
        soundRequestFailed = !accepted
        return accepted
    }

    /// Never use an automatic route change to remove a viewer's manually chosen filter.
    func refreshBitstreamPolicy() {
        guard soundMode == .passthrough, !customSoundOutput, !startMuted,
              callbackLoadToken(requiresLoadedFile: true) != nil else { return }
        let next = offersBitstream ? soundCodecs : ""
        guard next.isEmpty || sessionAudioPreset.selected == .normal else { return }
        _ = writeSoundCodecs(next)
    }

    func setSoundExceptions(_ rules: PlayerSoundPreferences) -> Bool {
        guard soundMode == .passthrough, offersBitstream,
              rules.codecs.isEmpty || sessionAudioPreset.selected == .normal,
              writeSoundCodecs(rules.codecs) else { return false }
        openingSound.preferences.decode = rules.decode
        return true
    }

    /// An explicit output choice may disable our own DSP. Refused native changes
    /// must not persist a choice the current player did not accept.
    func setAudioOutputMode(_ mode: AudioOutputMode) {
        guard !customSoundOutput, !startMuted, mode != .passthrough || offersBitstream else { return }
        #if os(macOS)
        guard resetMacVolumeBoost() else { return }
        #elseif canImport(UIKit)
        if mode == .passthrough, routeIsStereoOnly || routeIsAirPods { return }
        #endif
        let next = mode == .passthrough ? soundCodecs : ""
        let previous = sessionAudioPreset.selected
        if !next.isEmpty, previous != .normal {
            guard setSessionAudioPreset(.normal) else { return }
        }
        guard writeSoundCodecs(next) else {
            if let previous, previous != .normal { setSessionAudioPreset(previous) }
            return
        }
        soundMode = mode
        #if os(macOS)
        if mode != .passthrough { UserDefaults.standard.set(mode.rawValue, forKey: AudioOutputMode.key) }
        #else
        UserDefaults.standard.set(mode.rawValue, forKey: AudioOutputMode.key)
        #endif
        #if canImport(UIKit)
        applyChannelPolicy(force: true)
        #elseif os(macOS)
        // macOS CoreAudio owns normal route negotiation. Stereo is the supported persistent
        // compatibility override; every other saved choice returns to mpv's safe automatic policy.
        setString("audio-channels", mode == .stereo ? "stereo" : "auto-safe")
        #else
        setString("audio-channels", channelPolicy)
        #endif
    }

    var playbackInfoGeneration: UInt64? { loadProvenance.activeEntryID.map { UInt64(bitPattern: $0) } }

    /// A read-only sample of this mounted file. Do not consume the frame-presentation
    /// receipt or use requested output settings as evidence of what actually opened.
    func playbackStats() -> [(String, String)] {
        playbackStats(readMeter: nil)
    }

    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] {
        guard mpv != nil, let owner = activeLoadToken, callbackLoadToken(requiresLoadedFile: true) == owner,
              nativeMediaAdmission?() != false else { return [] }
        var rows = [("Player", "VortX Player (mpv)")]
        func add(_ key: String, _ value: String?) {
            if let value { rows.append((key, value)) }
        }
        add("Container", PlaybackInfo.container(getString("file-format")))
        let w = getInt("video-params/w"), h = getInt("video-params/h")
        add("Resolution", PlaybackInfo.resolution(w, h))
        add("Video codec", PlaybackInfo.videoCodec(getString("video-format")))
        add("Decoded pixels", PlaybackInfo.pixels(getString("video-params/hw-pixelformat"))
            ?? PlaybackInfo.pixels(getString("video-params/pixelformat")))
        let gamma = getString("video-params/gamma") ?? ""
        if w > 0, h > 0, callbackLoadToken(requiresLoadedFile: true) != nil {
            let range = switch PlaybackMetadataFacts.mpvRange(gamma) {
            case .pq: "HDR (PQ)"
            case .hlg: "HLG"
            case .sdr: "SDR"
            case .dolbyVision: "Dolby Vision"
            case .unknown: "Unknown"
            }
            let primaries = getString("video-params/primaries") ?? ""
            let known = ["bt.709", "bt.2020", "display-p3", "dci-p3"].contains(primaries)
            rows.append(("Input range", known && range != "Unknown" ? "\(range) · \(primaries)" : range))
            if let appliedDynamicRange {
                let target = appliedDynamicRange == .dolbyVision ? "Dolby Vision" : appliedDynamicRange.rawValue.uppercased()
                rows.append(("Renderer request", target))
            }
            rows.append(("Display HDR output", "Unknown"))
        }
        let activeDecoder = getString("hwdec-current")
        if w > 0, h > 0 {
            if MPVHardwareDecodePolicy.isSoftwareFallback(requested: requestedHardwareDecoder, active: activeDecoder) {
                add("Video decoder", String(localized: "software (VideoToolbox unavailable)"))
            } else {
                switch activeDecoder {
                case "no": add("Video decoder", String(localized: "Software"))
                case "videotoolbox": add("Video decoder", String(localized: "Hardware · VideoToolbox"))
                case "videotoolbox-copy": add("Video decoder", String(localized: "Hardware · VideoToolbox copy"))
                default: break
                }
            }
            add("Frame rate", PlaybackInfo.fps(diagnosticDouble("container-fps")))
            add("Measured FPS", PlaybackInfo.fps(diagnosticDouble("estimated-vf-fps")))
            add("Video bitrate", PlaybackInfo.bitrate(diagnosticDouble("video-bitrate")))
            if let count = diagnosticInt("decoder-frame-drop-count"), count >= 0 {
                add("Decoder drops", String(count))
            }
        }
        // tvOS already measures a rate on its separate 30-second receipt.
        if let dropped = diagnosticInt("frame-drop-count"), dropped >= 0 {
            #if os(tvOS)
            if let rate = lastReceiptFrameDropsPerMinute {
                rows.append(("Dropped", "\(dropped) total, \(String(format: "%.0f", rate))/min"))
            } else {
                rows.append(("Dropped", "\(dropped) total"))
            }
            #else
            rows.append(("Dropped", "\(dropped) total"))
            #endif
        }
        // --- Audio ---
        if let track = diagnosticInt(MPVProperty.aid), track > 0 {
            let audioStart = rows.count
            add("Audio codec", PlaybackInfo.audioCodec(getString("audio-codec-name")))
            // Encoded IEC carriers can report stereo at 192 kHz regardless of the
            // programme. Only a known PCM format describes decoded samples.
            let pcm = ["u8", "u8p", "s16", "s16p", "s32", "s32p", "float", "floatp", "double", "doublep"]
            func pcmFormat(_ key: String) -> String? {
                PlaybackInfo.audioFormat(channels: diagnosticInt("\(key)/channel-count"),
                    layout: getString("\(key)/channels"), rate: diagnosticDouble("\(key)/samplerate"))
            }
            if let format = getString("audio-params/format"), pcm.contains(format) {
                add("Audio format", pcmFormat("audio-params"))
            }
            add("Audio bitrate", PlaybackInfo.bitrate(diagnosticDouble("audio-bitrate")))
            let driver = getString("current-ao")
            switch driver {
            case "avfoundation": add("Audio driver", "AVFoundation")
            case "audiounit": add("Audio driver", "Audio Unit")
            case "coreaudio", "coreaudio_exclusive": add("Audio driver", "Core Audio")
            case "null": add("Audio driver", String(localized: "No audio output"))
            default: break
            }
            if let driver, !driver.isEmpty, driver != "null", let format = getString("audio-out-params/format") {
                if pcm.contains(format) {
                    let parts = ["PCM", pcmFormat("audio-out-params")].compactMap { $0 }
                    add("Audio output", parts.joined(separator: " · "))
                } else if ["spdif-ac3", "spdif-dts", "spdif-dts-hd", "spdif-eac3", "spdif-truehd",
                           "spdif-aac", "spdif-mp3"].contains(format) {
                    add("Audio output", "IEC 61937")
                }
            }
            if diagnosticInt(MPVProperty.aid) != track { rows.removeSubrange(audioStart...) }
        }
        if let readMeter {
            if let handle = mpv, let transport = localNNTPPlaybackSample(owner: owner), transport.seekSettled {
                let cache = MPVDemuxerCacheSnapshot.read(from: handle, includeMeterData: true)
                let range = transport.position.flatMap { PlaybackMeterInput.bounds(at: $0, ranges: cache.meterRanges) }
                readMeter(.init(path: .demux, revision: transport.seekGeneration, running: transport.playbackRequested,
                                ahead: transport.cachedAhead, cached: range, inputBytesPerSecond: cache.integer("raw-input-rate"),
                                dropped: diagnosticInt("frame-drop-count"),
                                outputCount: w > 0 && h > 0 ? metalLayer.drawableGeneration : nil))
            }
        } else {
            add("Buffer", PlaybackInfo.buffer(diagnosticDouble("demuxer-cache-duration")))
        }
        if let speed = diagnosticDouble("speed"), speed > 0, speed <= 100, abs(speed - 1) > 0.01 {
            add("Speed", "\(speed.formatted())×")
        }
        guard callbackLoadToken(requiresLoadedFile: true) == owner, nativeMediaAdmission?() != false else { return [] }
        return rows
    }

    /// Read a larger mpv evidence set once per receipt interval. No property is
    /// observed and no playback option is changed, so unsupported builds simply
    /// report nil for that field.
    func playbackDiagnostics() -> PlaybackDiagnostics {
        let framePresentation: FramePresentationDiagnosticsSnapshot?
        #if os(tvOS)
        updateFramePresentationPolicy()
        let subtitle = selectedSubtitleFramePresentationInfo()
        framePresentation = framePresentationDiagnostics.takeSnapshot(
            now: ProcessInfo.processInfo.systemUptime,
            subtitleCodec: subtitle.codec,
            subtitleSource: subtitle.source,
            activeCscale: diagnosticString("cscale")
                ?? diagnosticString("options/cscale"),
            mitigationPriorCscale: framePresentationPriorCscale,
            mitigationApplied: framePresentationMitigationApplied,
            mitigationGate: "production-4k-hdr"
        )
        // Keep the rate the overlay renders (see playbackStats); this snapshot has already consumed the
        // interval, so the overlay must never take one of its own.
        if let framePresentation { lastReceiptFrameDropsPerMinute = framePresentation.frameDropsPerMinute }
        #else
        framePresentation = nil
        #endif
        let hardwareDecoder = diagnosticString("hwdec-current")
        recordHardwareDecoderNegotiation()
        return PlaybackDiagnostics(
            frameDropCount: diagnosticInt(MPVProperty.frameDropCount),
            decoderFrameDropCount: diagnosticInt(MPVProperty.decoderFrameDropCount),
            mistimedFrameCount: diagnosticInt("mistimed-frame-count"),
            delayedFrameCount: diagnosticInt("vo-delayed-frame-count"),
            avSync: diagnosticDouble("avsync"),
            totalAVSyncChange: diagnosticDouble("total-avsync-change"),
            pausedForCache: diagnosticFlag("paused-for-cache"),
            cacheUnderrun: diagnosticFlag("demuxer-cache-state/underrun"),
            cacheIdle: diagnosticFlag("demuxer-cache-state/idle"),
            cacheBufferingPercent: diagnosticInt("cache-buffering-state"),
            cacheDuration: diagnosticDouble("demuxer-cache-duration"),
            hardwareDecoder: hardwareDecoder,
            estimatedVideoFPS: diagnosticDouble("estimated-vf-fps"),
            containerFPS: diagnosticDouble("container-fps"),
            displayFPS: diagnosticDouble("display-fps"),
            videoSyncMode: diagnosticString("video-sync"),
            videoSpeedCorrection: diagnosticDouble("video-speed-correction"),
            audioSpeedCorrection: diagnosticDouble("audio-speed-correction"),
            audioOutput: diagnosticString("current-ao"),
            framePresentation: framePresentation
        )
    }

    private func updateSubtitlePlacement(_ size: CGSize) {
        let vertical = SubtitleStyle.isPortrait(size)
        guard vertical != subtitlePortrait else { return }
        subtitlePortrait = vertical
        let style = SubtitleStyle.activeLook.adjustments
        guard let portrait = style.portrait, portrait != style.position else { return }
        let position = style.position(in: size)
        setString("sub-pos", position.mpv)
        setString("secondary-sub-pos", position.secondaryMPV)
    }

    /// Re-apply the current subtitle appearance to a running player (used after a settings change).
    func applySubtitleStyle() {
        subtitlePortrait = SubtitleStyle.isPortrait(view.bounds.size)
        for (name, value) in SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook, viewport: view.bounds.size) { setString(name, value) }
    }

    func command(
        _ command: String,
        args: [String?] = [],
        checkForErrors: Bool = true,
        returnValueCallback: ((Int32) -> Void)? = nil
    ) {
        guard mpv != nil else {
            return
        }
        var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for ptr in cargs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }
        //print("\(command) -- \(args)")
        let returnValue: Int32
        var seekWitness: (PlayerLoadToken, MPVSeekSettlementEvidence)?
        if command == "seek" {
            loadTokenLock.lock()
            let owner = loadProvenance.callbackToken(requiresLoadedFile: true)
            let settlementLease = owner.flatMap {
                seekSettlement.beginIssue(owner: $0, seeking: diagnosticFlag("seeking"))
            }
            returnValue = mpv_command(mpv, &cargs)
            if let settlementLease {
                seekSettlement.completeIssue(settlementLease, accepted: returnValue >= 0)
                if returnValue >= 0, let owner {
                    seekWitness = (owner, .init(generation: settlementLease, settled: false))
                    // Keep command admission distinct from a later native refresh SEEK. That
                    // refresh must not silently lend its generation to the earlier resume.
                    if args.count > 1, args[1]?.hasPrefix("absolute") == true,
                       let argument = args[0], let target = Double(argument), target.isFinite {
                        latestAcceptedAbsoluteSeek = .init(owner: owner, generation: settlementLease, target: target)
                    } else {
                        latestAcceptedAbsoluteSeek = nil
                    }
                }
            }
            loadTokenLock.unlock()
        } else {
            returnValue = mpv_command(mpv, &cargs)
        }
        if checkForErrors {
            checkError(returnValue)
        }
        if let cb = returnValueCallback {
            cb(returnValue)
        }
        if let (owner, evidence) = seekWitness {
            scheduleNativeSeekWitness(owner: owner, evidence: evidence)
        }
    }

    /// Synchronous command variant for commands whose returned node is part of correctness. The caller owns
    /// the successful result and must release it with `mpv_free_node_contents` after parsing.
    private func commandReturningNode(
        _ command: String,
        args: [String?] = [],
        result: inout mpv_node
    ) -> Int32 {
        guard mpv != nil else { return -1 }
        var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for ptr in cargs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }
        let returnValue = mpv_command_ret(mpv, &cargs, &result)
        checkError(returnValue)
        return returnValue
    }

    /// Encoding and lease release remain on the capture queue; deliver the owned result on
    /// the calling UI actor so the legacy non-Sendable completion never crosses queues.
    func captureFrameJPEGData(maxWidth: CGFloat, completion: @escaping (Data?) -> Void) {
        guard mpv != nil else { completion(nil); return }
        let finish = MPVMainCompletion<Data?>(completion)
        let captureQueue = captureQueue
        let captureQueueState = captureQueueState
        // Build or rebuild the pipeline lazily; at VIDEO_RECONFIG time the device/drawableSize may
        // not be set yet (especially on tvOS); calling here retries until everything is ready.
        // updateCapturePipeline is a no-op once the queue matches the current Metal device.
        updateCapturePipeline()
        // Apple TV HD gate (#188): on pre-Apple3 GPUs the drawable-sourced MPS scale inside
        // nextDrawable() aborts the process, so MetalLayer refuses captures there. Log the gate
        // once so field diagnostics show WHY thumbnails are absent on that device class.
        if !MetalLayer.inlineDrawableCaptureAllowed(device: metalLayer.device) {
            if !loggedUnsupportedGPUCaptureGate {
                loggedUnsupportedGPUCaptureGate = true
                DiagnosticsLog.log(
                    "tp",
                    "on-device trickplay capture disabled: pre-Apple3 GPU (Apple TV HD class); drawable-sourced MPS scale unsafe there"
                )
            }
        }
        // requestCapture schedules a bounded GPU scale for the next nextDrawable() call on mpv's VO thread.
        // handler(nil) is called immediately by MetalLayer if the scale cannot be submitted, so
        // the caller's in-flight guard is always released even when the pipeline isn't ready yet.
        metalLayer.requestCapture(maxWidth: max(1, Int(maxWidth.rounded(.down)))) { [weak self] lease in
            guard let lease else { finish.finish(nil); return }
            guard self != nil else {
                lease.release()
                finish.finish(nil)
                return
            }
            captureQueue.async {
                let texture = lease.texture
                let prepared = captureQueueState.prepare(for: texture)
                let ctx = prepared.context
                if prepared.shouldEmitReceipt {
                    DiagnosticsLog.log(
                        "player",
                        "GPU capture \(texture.label ?? "bounded target"), format \(texture.pixelFormat.rawValue), requested max \(Int(maxWidth))px"
                    )
                }
                let jpeg: Data? = {
                    // CIImage(mtlTexture:) wraps the texture lazily. Metal textures have (0,0) at
                    // top-left; CIImage has (0,0) at bottom-left; flip y while scaling to 480px wide.
                    guard let raw = CIImage(
                        mtlTexture: texture,
                        options: [.colorSpace: CGColorSpaceCreateDeviceRGB()]
                    ) else {
                        return nil
                    }
                    let tw = CGFloat(texture.width), th = CGFloat(texture.height)
                    let s = min(maxWidth, tw) / tw
                    let image = raw.transformed(
                        by: CGAffineTransform(a: s, b: 0, c: 0, d: -s, tx: 0, ty: th * s)
                    )
                    guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else {
                        return nil
                    }
                    return ctx.jpegRepresentation(
                        of: image,
                        colorSpace: sRGB,
                        options: [
                            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7
                        ]
                    )
                }()
                // CI/JPEG has fully materialized the Data. Release the reusable GPU target before
                // invoking arbitrary caller work so thumbnail decoding cannot hold the next capture.
                lease.release()
                finish.finish(jpeg)
            }
        }
    }

    private nonisolated func makeCArgs(_ command: String, _ args: [String?]) -> [String?] {
        if !args.isEmpty, args.last == nil {
            fatalError("Command do not need a nil suffix")
        }
        
        var strArgs = args
        strArgs.insert(command, at: 0)
        strArgs.append(nil)
        
        return strArgs
    }
    
    private nonisolated func previewSeekStormHasFailed(owner: PlayerLoadToken) -> Bool {
        guard startMuted, loopPlayback else { return false }
        loadTokenLock.lock(); defer { loadTokenLock.unlock() }
        return previewSeekStorm.hasFailed(owner: owner)
    }

    /// Deliver a property change on the main thread, dropping it if the player has been torn
    /// down (mpv == nil). Without the guard, a queued block force-unwraps the nil IUO mpv and
    /// traps, the crash on close.
    private nonisolated func emit(_ name: String, _ data: (any Sendable)?, loadToken: PlayerLoadToken? = nil) {
        guard let capturedToken = loadToken ?? callbackLoadToken() else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mpv != nil,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: capturedToken, activeToken: self.activeLoadToken
                  ) else { return }
            #if os(tvOS)
            // A temporary transport pause must not publish a viewer pause
            // to the chrome, Watch Party, scrobbling or resume bookkeeping.
            if name == MPVProperty.pause, let paused = data as? Bool,
               paused != self.getFlag(MPVProperty.pause) { return }
            #endif
            // A contained preview can only deliver its error, never stale progress/completion.
            guard name == MPVProperty.endFileError
                || !self.previewSeekStormHasFailed(owner: capturedToken) else { return }
            // A slow jump can still land after the file was stopped for good. Its picture is no start.
            if name == MPVProperty.timePos, self.seekEOFTerminalPark.owner == capturedToken { return }
            if let exhaustion = data as? SeekEOFRecoveryExhaustion,
               !self.seekEOFRecovery.acceptsExhaustion(exhaustion, owner: capturedToken) { return }
            if let position = data as? PlayerTimePositionEvent, let evidence = position.mpvSeekSettlement,
               !self.deliversKeptOpenPosition(position.seconds, evidence: evidence, owner: capturedToken) { return }
            var deliveredData: Any? = data
            if let position = data as? PlayerTimePositionEvent,
               let evidence = position.mpvSeekSettlement {
                // Preserve raw UI positions; only downgrade authority after an intervening seek.
                deliveredData = PlayerTimePositionEvent(
                    seconds: position.seconds, loadToken: position.loadToken,
                    mpvSeekSettlement: MPVSeekSettlementEvidence(
                        generation: evidence.generation,
                        settled: self.acceptsCurrentPosition(evidence, owner: capturedToken),
                        attributed: evidence.attributed))
            }
            self.playDelegate?.propertyChange(
                propertyName: name, data: deliveredData, loadToken: capturedToken
            )
        }
    }

    /// Deliver every EOF as terminal media state. Cache maintenance uses a normal low-level seek and must never
    /// hide an EOF from a finite source.
    private func emitEndFileEOF(loadToken: PlayerLoadToken, seekEvidence: MPVSeekSettlementEvidence?) {
        guard !previewSeekStormHasFailed(owner: loadToken) else { return }
        let exhaustion = seekEOFRecovery.exhaustion(owner: loadToken,
            reason: "source ended again after its seek reopen")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mpv != nil,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: loadToken, activeToken: self.activeLoadToken
                  ) else { return }
            guard self.acceptsCurrentTerminalSeekEvent(seekEvidence, owner: loadToken) else { return }
            guard !self.previewSeekStormHasFailed(owner: loadToken) else { return }
            if let exhaustion,
               !self.seekEOFRecovery.acceptsExhaustion(exhaustion, owner: loadToken) { return }
            self.failFreshOriginCorrection(owner: loadToken, reason: "EOF before opening position")
            self.loadTokenLock.lock()
            let originFailed = self.freshOrigin.hasFailed(owner: loadToken)
            self.loadTokenLock.unlock()
            guard !originFailed else { return }
            self.finishCacheFlushFlight(self.cacheFlushFlight.reset(owner: loadToken))
            #if os(tvOS)
            if let generation = self.framePresentationDiagnostics.currentGeneration() {
                self.scheduleFramePresentationTerminalCleanup(
                    generation: generation, loadToken: loadToken
                )
            }
            #endif
            VXProbe.event(self.probeChannel, "endfile eof")
            self.playDelegate?.propertyChange(
                propertyName: MPVProperty.endFileEof,
                data: exhaustion, loadToken: loadToken
            )
        }
    }

    /// An END_FILE right after a source-fenced, observed seek to a known mid-file position is not a
    /// completion. Only finite VOD is reopened once; live/unknown-duration sources keep their normal terminal
    /// semantics. A failed reopen becomes an error so the UI can offer source recovery without marking the
    /// episode watched or advancing it.
    private func handleEndFileEOF(loadToken: PlayerLoadToken, seekEvidence: MPVSeekSettlementEvidence?) {
        guard seekEOFTerminalPark.owner != loadToken,
              !previewSeekStormHasFailed(owner: loadToken) else { return }
        guard acceptsCurrentTerminalSeekEvent(seekEvidence, owner: loadToken), mpv != nil,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken, activeToken: activeLoadToken
              ) else { return }
        if seekEOFRecovery.reloadIsInFlight(owner: loadToken) {
            failSeekEOFRecovery(loadToken: loadToken, reason: "reopen reached EOF before the seek restored")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let source = seekEOFReloadSource, !source.live,
           (seekEOFRecovery.shouldRejectUnprovenEOF(owner: loadToken, now: now)
             || seekEOFRecovery.shouldRejectUnsettledEOF(owner: loadToken, now: now)) {
            // The current source really is parked at the just-accepted target, but no command-correlated SEEK
            // boundary exists. Do not convert that ambiguity into a retry or a terminal completion.
            failSeekEOFRecovery(loadToken: loadToken, reason: "mid-file EOF before seek boundary")
            return
        }
        guard let source = seekEOFReloadSource, !source.live,
              seekEOFRecovery.shouldRecoverEOF(owner: loadToken, now: now),
              let intent = seekEOFRecovery.consumeEOFForReload(owner: loadToken) else {
            emitEndFileEOF(loadToken: loadToken, seekEvidence: seekEvidence)
            return
        }
        DiagnosticsLog.log("player", "seek-eof-recovery begin origin=\(intent.origin) target=\(String(format: "%.3f", intent.target)) paused=\(intent.wasPaused) loadToken=\(loadToken.hashValue)")
        // EOF recovery is already inside the admitted load path. Do not start
        // a second asynchronous trailer-preparation task here: the active
        // native lease is reused synchronously, and the returned token must be
        // immediately attributable to this recovery transaction.
        let replacement = loadFile(source.url, headers: source.headers, live: source.live,
                                   audioSidecar: source.audioSidecar, reusing: nil,
                                   preservingSeekEOFRecovery: true, preparedTrailer: nil,
                                   preissuedToken: nil)
        guard PlayerLoadProvenanceState.accepts(callbackToken: replacement, activeToken: activeLoadToken),
              seekEOFRecovery.adoptReload(owner: replacement) != nil else {
            failSeekEOFRecovery(loadToken: loadToken, reason: "same-source reopen command was rejected")
            return
        }
        seekEOFRecoveryTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self, replacement] in
            guard let self, self.seekEOFRecovery.reloadIsInFlight(owner: replacement) else { return }
            self.failSeekEOFRecovery(loadToken: replacement, reason: "same-source reopen did not restore target")
        }
        seekEOFRecoveryTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.seekEOFRecoveryTimeoutSeconds, execute: timeout)
    }

    /// Keep a timed-out reopen from starting late behind its terminal overlay without destroying the
    /// reusable mpv core. Play/Pause updates intent only; an accepted deliberate fresh load releases it.
    func parkAfterExhaustedSeekEOF(_ exhaustion: SeekEOFRecoveryExhaustion) {
        guard let owner = activeLoadToken, mpv != nil,
              seekEOFRecovery.acceptsExhaustion(exhaustion, owner: owner) else { return }
        parkAfterTerminalFailure(owner: owner)
    }

    /// Keep Retry usable. Destroying the core here would make a fresh load a no-op.
    func parkAfterTerminalFailure(owner: PlayerLoadToken) {
        guard activeLoadToken == owner, mpv != nil else { return }
        retirePendingTrailerPreparation()
        let paused = requestedPauseIntent
        seekEOFTerminalPark.park(owner: owner, pausedIntent: paused)
        seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
        seekEOFRecovery.cancel(owner: owner)
        _ = setFlag(MPVProperty.pause, true)
    }

    func takeLateOpenGrace(owner: PlayerLoadToken) -> Bool {
        activeLoadToken == owner && lateOpenGrace.take(
            owner: owner, now: ProcessInfo.processInfo.systemUptime)
    }

    private func beginSeekEOFRecoveryReloadSeek(loadToken: PlayerLoadToken) {
        guard let intent = seekEOFRecovery.beginReloadSeek(owner: loadToken) else { return }
        // Do not flash the beginning of the reopened file; resume only once target position is observed.
        setFlag(MPVProperty.pause, true)
        command("seek", args: [String(intent.target), "absolute+exact"], returnValueCallback: { [weak self] status in
            guard status < 0 else { return }
            DispatchQueue.main.async {
                self?.failSeekEOFRecovery(loadToken: loadToken, reason: "reopen seek command failed")
            }
        })
    }

    private func completeSeekEOFRecovery(loadToken: PlayerLoadToken, position: Double,
                                         settlement: MPVSeekSettlementEvidence?) {
        guard acceptsSettledPosition(settlement, owner: loadToken),
              settlement?.attributed == true,
              let intent = seekEOFRecovery.completeReloadAtPosition(owner: loadToken, position: position) else { return }
        seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
        setFlag(MPVProperty.pause, intent.wasPaused)
        DiagnosticsLog.log("player", "seek-eof-recovery restored origin=\(intent.origin) target=\(String(format: "%.3f", intent.target)) paused=\(intent.wasPaused) loadToken=\(loadToken.hashValue)")
    }

    private func failSeekEOFRecovery(loadToken: PlayerLoadToken, reason: String) {
        guard seekEOFTerminalPark.owner != loadToken else { return }
        seekEOFRecoveryTimeout?.cancel(); seekEOFRecoveryTimeout = nil
        let intent = seekEOFRecovery.current
        if intent?.owner == loadToken, seekEOFRecovery.reloadIsInFlight(owner: loadToken),
           activeLoadToken == loadToken, let intent {
            setFlag(MPVProperty.pause, intent.wasPaused)
        }
        let exhaustion = seekEOFRecovery.exhaustion(owner: loadToken, reason: reason)
        seekEOFRecovery.cancel(owner: loadToken)
        guard PlayerLoadProvenanceState.accepts(callbackToken: loadToken, activeToken: activeLoadToken) else { return }
        finishCacheFlushFlight(cacheFlushFlight.reset(owner: loadToken))
        mpvLog.error("seek-adjacent EOF recovery failed: \(reason, privacy: .public)")
        VXProbe.event(probeChannel, "seek-eof-recovery failed \(reason)")
        emit(MPVProperty.endFileError,
             exhaustion.map { $0 as any Sendable } ?? "Seek recovery failed: \(reason)", loadToken: loadToken)
    }

    /// Use the cached read from the event queue. Never ask the retired player synchronously at EOF.
    func episodeFileTailReached(owner: PlayerLoadToken, seconds: Double, now: TimeInterval) -> Bool {
        native.read { $0.episodeFileTail.reached(owner: owner, at: seconds, now: now) }
    }

    private nonisolated func sampleEpisodeFileTail(_ seconds: Double, owner: PlayerLoadToken,
                                                  now: TimeInterval, handle: OpaquePointer) {
        guard native.read({ $0.episodeFileTail.wantsSample(owner: owner, seconds: seconds, now: now) }) else { return }
        let position = diagnosticInt("stream-pos", handle: handle)
        let size = diagnosticInt("file-size", handle: handle)
        let cacheEnd = diagnosticDouble("demuxer-cache-time", handle: handle)
        native.update { state in
            guard state.loadProvenance.activeToken == owner else { return }
            state.episodeFileTail.sample(owner: owner, seconds: seconds, now: now, position: position,
                                        size: size, cacheEnd: cacheEnd)
        }
    }

    /// mpv emits time-pos changes far faster than the UI needs (often per decoded
    /// frame), and each one hops to the main actor and re-renders the player's
    /// scrubber. Coalesce to ~4 Hz: smooth for a scrubber, and it stops the playhead
    /// from competing with remote input on the main thread (the player-sluggishness
    /// the audit flagged). Threshold logic in the delegate still fires fine at 4 Hz.
    /// Check the opening exception and clock under one lock. Native pause reads
    /// happen outside the storage lock only when an extra sample is possible.
    private nonisolated func shouldEmitPosition(
        owner: PlayerLoadToken, seconds: Double, evidence: MPVSeekSettlementEvidence?,
        now: TimeInterval, minInterval: TimeInterval, handle: OpaquePointer
    ) -> Bool {
        let (due, first) = native.update { state in
            (now - state.lastTimePosEmit >= minInterval,
             state.initialPosition.take(owner: owner, seconds: seconds,
                                        evidence: evidence, transport: state.seekSettlement))
        }
        guard due || (first && diagnosticFlag(MPVProperty.pause, handle: handle) == false
            && diagnosticFlag(MPVProperty.pausedForCache, handle: handle) == false
            && acceptsSettledPosition(evidence, owner: owner)) else { return false }
        native.update { $0.lastTimePosEmit = now }
        return true
    }

    /// Coalesces the buffered-ahead (`demuxer-cache-time`) emits to ~2 Hz for the grey scrubber band.
    private nonisolated var lastCacheTimeEmit: TimeInterval {
        get { native.read { $0.lastCacheTimeEmit } }
        set { native.update { $0.lastCacheTimeEmit = newValue } }
    }

    /// Check raw positions before UI coalescing. In the affected TV receipt, a fresh next episode
    /// first reported 4.046s with resume=0: accepting it immediately committed/skipped its opening.
    /// Reanchor once on the already-warm decoder, without a load/restart, cache flush, or pause toggle.
    private nonisolated func acceptsFreshOriginPosition(_ value: Double, owner: PlayerLoadToken) -> Bool {
        loadTokenLock.lock()
        let decision = freshOrigin.observe(position: value, owner: owner)
        loadTokenLock.unlock()
        switch decision {
        case .forward: return true
        case .suppress: return false
        case .recovered:
            VXProbe.event(probeChannel, "fresh-origin recovered position=\(String(format: "%.3f", value))")
            return true
        case .correct:
            VXProbe.event(probeChannel, "fresh-origin correcting unexpected first position=\(String(format: "%.3f", value)) target=0")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mpv != nil, self.activeLoadToken == owner else { return }
                self.loadTokenLock.lock()
                let admitted = self.freshOrigin.admitCorrection(owner: owner)
                self.loadTokenLock.unlock()
                guard admitted else { return } // an intervening user seek superseded it
                self.command("seek", args: ["0", "absolute+exact"], returnValueCallback: { status in
                    if status < 0 { self.failFreshOriginCorrection(owner: owner, reason: "seek rejected") }
                })
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                    self?.failFreshOriginCorrection(owner: owner, reason: "opening position not reached")
                }
            }
            return false
        }
    }

    /// A failed origin correction is a source error, never a successful episode or an EOF auto-advance.
    private func failFreshOriginCorrection(owner: PlayerLoadToken, reason: String) {
        guard mpv != nil, activeLoadToken == owner else { return }
        loadTokenLock.lock()
        let failed = freshOrigin.failCorrection(owner: owner)
        loadTokenLock.unlock()
        guard failed else { return }
        VXProbe.event(probeChannel, "fresh-origin failed reason=\(reason)")
        emit(MPVProperty.endFileError, "Could not start this episode from its opening. Try another source.", loadToken: owner)
    }

    /// Asked on the event queue, before any colour work goes to the main thread. The same event also arrives
    /// while a file closes, with no picture left to describe, and the core answers slowly then. Waiting for
    /// that answer on the main thread froze the remote for 1.4 to 2.1 s when a trailer ended.
    private nonisolated func hasDecodedPicture(_ handle: OpaquePointer) -> Bool {
        getInt("video-params/w", handle: handle) > 0
    }

    nonisolated func readEvents() {
        // Main-player and non-looping preview scheduling remains one block per notification.
        enqueueEventDrain(previewRelay: nil)
    }

    fileprivate nonisolated func enqueueEventDrain(previewRelay: WakeupRelay?) {
        guard let context = nativeContext,
              previewRelay.map({ $0.owns(context) }) ?? true else {
            previewRelay?.retire()
            return
        }
        queue.async { [weak self, context] in
            // The closure strongly captures the relay, independently of the native +1 retain.
            // In particular, a continuation queued behind destruction only sees a retired relay.
            if let previewRelay, !previewRelay.beginDrain() { return }
            defer { previewRelay?.finishDrain() }
            guard let self else { previewRelay?.retire(); return }
            context.withBorrow { handle in
            while true {
                // Re-check per iteration and hold a local: stop() nils `mpv` from the main
                // thread mid-drain, and the handle itself stays valid until stop()'s destroy
                // block, which is queued BEHIND this drain on the same serial queue.
                guard !context.isRetired, self.nativeContext === context else {
                    previewRelay?.retire()
                    break
                }
                if let previewRelay, !previewRelay.permitsPolling(context: context) {
                    previewRelay.retire()
                    break
                }
                // Command admission and dequeue share this boundary; queued main callbacks carry
                // immutable evidence instead of adopting a newer transport generation.
                self.loadTokenLock.lock()
                guard !context.isRetired, self.nativeContext === context else {
                    self.loadTokenLock.unlock()
                    previewRelay?.retire()
                    break
                }
                let event = mpv_wait_event(handle, 0)
                let rawSeekOwner = self.loadProvenance.callbackToken(requiresLoadedFile: true)
                let eventID = event?.pointee.event_id
                var samplesPosition = eventID == MPV_EVENT_PLAYBACK_RESTART
                if eventID == MPV_EVENT_PROPERTY_CHANGE,
                   let data = event?.pointee.data {
                    let property = UnsafePointer<mpv_event_property>(OpaquePointer(data)).pointee
                    samplesPosition = String(cString: property.name) == MPVProperty.timePos
                }
                // Sample after a seek restart only. A failed read may unload the file while
                // the node is being copied, so recheck both native flags afterwards.
                let emptyRestart = eventID == MPV_EVENT_PLAYBACK_RESTART
                    && self.seekSettlement.current?.phase == .seekObserved
                    && MPVDemuxerCacheSnapshot.read(from: handle).contradictsSeekRestart
                let rawSeeking = samplesPosition ? self.diagnosticFlag("seeking", handle: handle) : nil
                // RESTART also fires with both streams at EOF; time-pos can then be last_seek_pts.
                // Explicit non-EOF evidence is required even for an otherwise settled property sample.
                let rawEOF = samplesPosition ? self.diagnosticFlag("eof-reached", handle: handle) : nil
                if let owner = rawSeekOwner {
                    if eventID == MPV_EVENT_SEEK { self.seekSettlement.observeSeek(owner: owner) }
                    if eventID == MPV_EVENT_PLAYBACK_RESTART, !emptyRestart {
                        self.seekSettlement.observeRestart(owner: owner, seeking: rawSeeking, eofReached: rawEOF)
                    }
                }
                let rawSeekEvidence = rawSeekOwner.map {
                    self.seekSettlement.evidence(owner: $0, seeking: rawSeeking, eofReached: rawEOF)
                }
                let isLoopingPreview = self.startMuted && self.loopPlayback
                if isLoopingPreview, let owner = rawSeekOwner {
                    if eventID == MPV_EVENT_SEEK {
                        self.previewSeekStorm.recordNativeSeek(owner: owner)
                    }
                    if samplesPosition, rawSeekEvidence?.settled == true {
                        self.previewSeekStorm.recordSettledPlayback(owner: owner)
                    }
                }
                let rawTerminalOwner = eventID == MPV_EVENT_END_FILE ? self.loadProvenance.activeToken : nil
                if eventID == MPV_EVENT_END_FILE, let data = event?.pointee.data {
                    let terminal = UnsafePointer<mpv_event_end_file>(OpaquePointer(data)).pointee
                    if terminal.reason != MPV_END_FILE_REASON_REDIRECT,
                       let token = self.loadProvenance.token(forEntryID: terminal.playlist_entry_id),
                       token == rawTerminalOwner {
                        // Sharing ends at the owned native terminal receipt, before later UI handling.
                        // This does not change EOF/seek/history state or stop playback.
                        self.native.retireContributionLoad(ifToken: token, ifContext: context)
                    }
                } else if eventID == MPV_EVENT_SHUTDOWN {
                    self.native.retireContributionLoad(ifContext: context)
                }
                let rawTerminalSeekEvidence = rawTerminalOwner.map {
                    self.seekSettlement.evidence(owner: $0, seeking: nil, eofReached: nil)
                }
                #if os(tvOS)
                let rawSeekCommandGeneration = self.seekSettlement.lastAcceptedCommandGeneration
                let rawSeekCommandObserved = self.seekSettlement.current.map { $0.phase != .awaitingSeek } ?? false
                #endif
                // Capture beside raw dequeue, never later after a new main-thread command.
                let rawCacheWitness = self.cacheReanchorEventWitness
                let rawCacheNativeSample = samplesPosition && rawCacheWitness != nil
                    ? self.cacheReanchorNativeSample(handle: handle) : nil
                let rawRestartPosition = eventID == MPV_EVENT_PLAYBACK_RESTART
                    ? self.diagnosticDouble(MPVProperty.timePos, handle: handle) : nil
                // Settlement above still sees every event. Only the expensive diagnostic reads
                // and their file records are sampled; error and terminal events are never gated.
                let nativeSeekEvent = eventID == MPV_EVENT_SEEK || eventID == MPV_EVENT_PLAYBACK_RESTART
                let nativeSeekNow = ProcessInfo.processInfo.systemUptime
                #if os(tvOS)
                if nativeSeekEvent { self.framePresentationDiagnostics.restartSustainedDrops(now: nativeSeekNow) }
                #endif
                let diagnosticAdmission = nativeSeekEvent && self.seekSettlement.current != nil
                    ? rawSeekOwner.flatMap { self.nativeSeekDiagnostics.admit(owner: $0, now: nativeSeekNow) }
                    : nil
                let nativeSeekSnapshot = diagnosticAdmission != nil
                    ? self.nativeSeekSnapshot(handle: handle) : nil
                let nativeSeekTransport = nativeSeekSnapshot != nil ? MPVSeekTransportDiagnostic.read(from: handle) : nil
                var containedPreview: (owner: PlayerLoadToken, stopStatus: Int32)?
                if isLoopingPreview, let owner = rawSeekOwner, let snapshot = nativeSeekSnapshot,
                   self.previewSeekStorm.observe(owner: owner, now: nativeSeekNow, sample: .init(
                    position: snapshot.position, seeking: snapshot.seeking, paused: snapshot.paused,
                    cacheSeconds: snapshot.cacheDuration, forwardBytes: snapshot.forwardBytes)) {
                    // Fence admission and the stop command against source replacement. Stop is
                    // a failure containment, not EOF; destruction remains owned by normal stop().
                    self.native.retireContributionLoad(ifToken: owner, ifContext: context)
                    let status = mpv_command_string(handle, "stop")
                    containedPreview = (owner, status)
                }
                var drainedRestart: (PlayerLoadToken, Double, MPVSeekSettlementEvidence)?
                if eventID == MPV_EVENT_NONE,
                   self.seekSettlement.needsDrainedRestartConfirmation,
                   let owner = rawSeekOwner, let ticket = self.latestAcceptedAbsoluteSeek,
                   ticket.owner == owner {
                    // An immutable queued event stays ambiguous. Only a fresh native read after
                    // the drain can prove the latest absolute destination actually rendered.
                    let snapshot = self.nativeSeekSnapshot(handle: handle)
                    if let evidence = self.seekSettlement.confirmDrainedRestart(
                        owner: owner, commandGeneration: ticket.generation, target: ticket.target,
                        position: snapshot.position, seeking: snapshot.seeking, eofReached: snapshot.eof
                    ), let position = snapshot.position {
                        drainedRestart = (owner, position, evidence)
                    }
                }
                self.loadTokenLock.unlock()
                if let snapshot = nativeSeekSnapshot, let transport = nativeSeekTransport,
                   let owner = rawSeekOwner, let evidence = rawSeekEvidence,
                   let admission = diagnosticAdmission {
                    let kind = eventID == MPV_EVENT_SEEK ? "seek" : "restart"
                    let surface = self.startMuted ? "ambient" : self.probeChannel.description
                    DiagnosticsLog.log("playback", "seek-native event=\(kind) surface=\(surface) load=\(owner.hashValue) seek=\(evidence.generation) suppressed=\(admission.suppressedEvents) settled=\(evidence.settled) attributed=\(evidence.attributed) \(snapshot.receipt) \(transport.receipt)")
                }
                if let contained = containedPreview {
                    // One owner-fenced failure survives sampling and lets the hero fall back to art.
                    DiagnosticsLog.log("trailer", "preview-native-seek-storm contained surface=ambient load=\(contained.owner.hashValue) stopStatus=\(contained.stopStatus)")
                    self.emit(MPVProperty.endFileError,
                              "The preview could not continue playing.",
                              loadToken: contained.owner)
                }
                if event?.pointee.event_id == MPV_EVENT_NONE {
                    if let (owner, position, evidence) = drainedRestart {
                        DiagnosticsLog.log("playback", "seek-native drained-restart load=\(owner.hashValue) seek=\(evidence.generation) position=\(position)")
                        self.emit(MPVProperty.timePos,
                                  PlayerTimePositionEvent(seconds: position, loadToken: owner,
                                                          mpvSeekSettlement: evidence), loadToken: owner)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.activeLoadToken == owner,
                                  self.acceptsSettledPosition(evidence, owner: owner) else { return }
                            // This independent witness may complete a parked reopen whose earlier
                            // untagged events were quarantined. Its original EOF ambiguity stays intact.
                            _ = self.seekEOFRecovery.observeSeek(owner: owner)
                            self.completeSeekEOFRecovery(loadToken: owner, position: position,
                                                         settlement: evidence)
                        }
                    }
                    break
                }
                
                switch event!.pointee.event_id {
                case MPV_EVENT_PROPERTY_CHANGE:
                    let dataOpaquePtr = OpaquePointer(event!.pointee.data)
                    if let property = UnsafePointer<mpv_event_property>(dataOpaquePtr)?.pointee {
                        let propertyName = String(cString: property.name)
                        switch propertyName {
                        case MPVProperty.videoParamsSigPeak:
                            if let sigPeak = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee,
                               let loadToken = self.callbackLoadToken() {
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.mpv != nil,
                                          PlayerLoadProvenanceState.accepts(
                                            callbackToken: loadToken,
                                            activeToken: self.activeLoadToken
                                          ) else { return }
                                    #if canImport(UIKit)
                                    let maxEDRRange = self.view.window?.screen.potentialEDRHeadroom ?? 1.0
                                    #elseif canImport(AppKit)
                                    let maxEDRRange = self.view.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
                                    #endif
                                    // display screen support HDR and current playing HDR video
                                    self.hdrAvailable = maxEDRRange > 1.0 && sigPeak > 1.0
                                    self.syncDisplayDynamicRange(sigPeak: sigPeak)
                                    self.playDelegate?.propertyChange(
                                        propertyName: propertyName, data: sigPeak, loadToken: loadToken
                                    )
                                }
                            }
                        case MPVProperty.videoParamsGamma:
                            // Gamma settled (e.g. HLG, or a late pq on an in-place switch). Re-derive the
                            // range from the current params; reapplyDynamicRange reads sig-peak fresh.
                            guard let loadToken = self.callbackLoadToken(), self.hasDecodedPicture(handle) else { break }
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.mpv != nil,
                                      PlayerLoadProvenanceState.accepts(
                                        callbackToken: loadToken, activeToken: self.activeLoadToken
                                      ) else { return }
                                self.reapplyDynamicRange()
                                self.playDelegate?.propertyChange(
                                    propertyName: MPVProperty.videoParamsGamma, data: nil, loadToken: loadToken
                                )
                            }
                        #if os(tvOS)
                        case MPVProperty.frameDropCount:
                            guard let loadToken = self.callbackLoadToken(
                                    requiresLoadedFile: true
                                  ),
                                  let raw = UnsafePointer<Int64>(
                                    OpaquePointer(property.data)
                                  )?.pointee else {
                                break
                            }
                            // Report item 8: mpv's OUTPUT drop counter bursts during a display-mode
                            // transition, the first seconds of a new renderer generation, before the
                            // drawable stabilises, or a seek/remount - none of those are presentation
                            // regressions, they are expected renegotiation/startup noise. Score a delta
                            // into the reported total only once the generation is past its own startup
                            // window AND no seek or HDMI display-mode switch is currently in flight; the
                            // raw counter still advances underneath regardless (recordDrop/observe), so a
                            // drop that occurs while unsettled is discarded, never deferred into the next
                            // settled sample.
                            let presentationSettled = self.framePresentationDiagnostics
                                .isGenerationPastStartupWindow(now: ProcessInfo.processInfo.systemUptime)
                                && !self.seekCacheHoldArmed
                                && HDRDisplayMode.isSwitchSettled
                            guard let sample = self.framePresentationDiagnostics.recordDrop(
                                raw: Int(raw), decoder: false, presentationSettled: presentationSettled
                            ) else {
                                break
                            }
                            if sample.shouldEmitOutputContext {
                                let cacheDuration = self.diagnosticDouble(
                                    "demuxer-cache-duration", handle: handle
                                ).map { String(format: "%.3f", $0) } ?? "na"
                                let cacheBuffering = self.diagnosticInt(
                                    "cache-buffering-state", handle: handle
                                ).map(String.init) ?? "na"
                                let pausedForCache = self.diagnosticFlag(
                                    "paused-for-cache", handle: handle
                                ).map { $0 ? "true" : "false" } ?? "na"
                                let cacheUnderrun = self.diagnosticFlag(
                                    "demuxer-cache-state/underrun", handle: handle
                                ).map { $0 ? "true" : "false" } ?? "na"
                                let cacheIdle = self.diagnosticFlag(
                                    "demuxer-cache-state/idle", handle: handle
                                ).map { $0 ? "true" : "false" } ?? "na"
                                DiagnosticsLog.log(
                                    "perf",
                                    "frame-drop output-context generation=\(sample.generation) outputDelta=\(sample.delta) demuxer-cache-duration=\(cacheDuration) cache-buffering-state=\(cacheBuffering) paused-for-cache=\(pausedForCache) demuxer-cache-state/underrun=\(cacheUnderrun) demuxer-cache-state/idle=\(cacheIdle)"
                                )
                            }
                            if sample.delta > 0, presentationSettled {
                                DispatchQueue.main.async { [weak self] in
                                    self?.scheduleFramePresentationVOPassesSnapshot(
                                        generation: sample.generation,
                                        loadToken: loadToken
                                    )
                                }
                            }
                            // Not gated on presentationSettled: a seek that never had to refill leaves its
                            // cache hold armed, and the measurement restarts on seeks and refills by itself.
                            if sample.delta > 0, self.framePresentationDiagnostics.recordSustainedDrop(
                                now: ProcessInfo.processInfo.systemUptime,
                                displaySettled: HDRDisplayMode.isSwitchSettled
                            ) {
                                DispatchQueue.main.async { [weak self] in
                                    self?.framePresentationDropsBecameSustained(
                                        generation: sample.generation,
                                        loadToken: loadToken
                                    )
                                }
                            }
                        case MPVProperty.decoderFrameDropCount:
                            guard let loadToken = self.callbackLoadToken(
                                    requiresLoadedFile: true
                                  ),
                                  let raw = UnsafePointer<Int64>(
                                    OpaquePointer(property.data)
                                  )?.pointee,
                                  let sample = self.framePresentationDiagnostics
                                    .recordDrop(raw: Int(raw), decoder: true) else {
                                break
                            }
                            if sample.delta > 0 {
                                DispatchQueue.main.async { [weak self] in
                                    self?.scheduleFramePresentationVOPassesSnapshot(
                                        generation: sample.generation,
                                        loadToken: loadToken
                                    )
                                }
                            }
                        case MPVProperty.subtitleStart:
                            guard self.callbackLoadToken(requiresLoadedFile: true) != nil else {
                                break
                            }
                            let start = property.format == MPV_FORMAT_DOUBLE
                                ? UnsafePointer<Double>(
                                    OpaquePointer(property.data)
                                  )?.pointee
                                : nil
                            self.framePresentationDiagnostics.recordSubtitleStart(start)
                        #endif
                        case MPVProperty.pausedForCache:
                            let buffering = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee ?? true
                            let callbackToken = self.callbackLoadToken(requiresLoadedFile: true)
                            if self.ownsSharedProbeState {
                                VXProbeState.shared.setPlayer(buffering: buffering)
                            }
                            VXProbe.event(self.probeChannel, "buffering \(buffering ? "start" : "end")")
                            self.emit(propertyName, buffering)
                            #if os(tvOS)
                            self.framePresentationDiagnostics.restartSustainedDrops(
                                now: ProcessInfo.processInfo.systemUptime)
                            // Seek cache hold: buffering just ended, so the held seek's refill reached
                            // cache-pause-wait and playback resumed. Release the one-shot hold back to
                            // the fast defaults (main hop, mirroring pausedStateChanged below).
                            if !buffering {
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, let callbackToken else { return }
                                    self.releaseSeekCacheHoldAfterBuffering(
                                        owner: callbackToken, commandGeneration: rawSeekCommandGeneration,
                                        seekObserved: rawSeekCommandObserved)
                                }
                            }
                            #endif
                        case MPVProperty.duration:
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee,
                               let duration = MPVDurationProbePolicy.integerSeconds(value) {
                                if let owner = rawSeekOwner, !isLoopingPreview {
                                    self.native.update { $0.episodeFileTail.observeDuration(value, owner: owner) }
                                }
                                if self.ownsSharedProbeState { VXProbeState.shared.setPlayer(dur: duration) }
                                self.emit(propertyName, value)
                            }
                        case MPVProperty.seekable:
                            let seekable = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee ?? true
                            self.emit(propertyName, seekable)
                        case MPVProperty.demuxerCacheTime:
                            // Buffered-ahead edge (absolute seconds). mpv fires this often; coalesce to a
                            // couple of Hz so the grey scrubber band updates smoothly without churn.
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee {
                                let now = ProcessInfo.processInfo.systemUptime
                                #if os(tvOS)
                                self.maybeScheduleProactiveMemoryCheck(now: now)
                                #endif
                                if now - self.lastCacheTimeEmit >= 0.5 {
                                    self.lastCacheTimeEmit = now
                                    self.emit(propertyName, value)
                                }
                            }
                        case MPVProperty.timePos:
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee {
                                guard let originOwner = rawSeekOwner,
                                      self.acceptsFreshOriginPosition(value, owner: originOwner) else { break }
                                let now = ProcessInfo.processInfo.systemUptime
                                #if os(tvOS)
                                self.maybeScheduleProactiveMemoryCheck(now: now)
                                #endif
                                // Coalesce the play head (mpv fires this per decoded frame). 4 Hz on
                                // capable hardware for a smooth progress bar; 2 Hz on a constrained
                                // Apple TV (A8) so the play-head re-render stops competing with decode
                                // and the embedded server for its weak main thread, which is what froze
                                // the remote during torrent playback there. Capable devices are unaffected.
                                let minInterval = PerformanceMode.reduced ? 0.5 : 0.25
                                if self.shouldEmitPosition(
                                    owner: originOwner, seconds: value, evidence: rawSeekEvidence,
                                    now: now, minInterval: minInterval, handle: handle
                                ) {
                                    if self.ownsSharedProbeState { VXProbeState.shared.setPlayer(pos: Int(value)) }
                                    if let loadToken = rawSeekOwner {
                                        if rawSeekEvidence?.settled == true, rawSeekEvidence?.attributed == true, !isLoopingPreview {
                                            self.sampleEpisodeFileTail(value, owner: loadToken, now: now, handle: handle)
                                        }
                                        self.emit(
                                            propertyName,
                                            PlayerTimePositionEvent(seconds: value, loadToken: loadToken,
                                                                    mpvSeekSettlement: rawSeekEvidence),
                                            loadToken: loadToken
                                        )
                                        #if canImport(UIKit)
                                        let cacheWitness = rawCacheWitness
                                        let cacheSeeks = rawCacheNativeSample?.lowLevelSeeks
                                        #endif
                                        DispatchQueue.main.async { [weak self] in
                                            guard let self,
                                                  PlayerLoadProvenanceState.accepts(
                                                    callbackToken: loadToken,
                                                    activeToken: self.activeLoadToken
                                                  ) else { return }
                                            self.observeBingePrefetchCache(owner: loadToken)
                                            #if canImport(UIKit)
                                            self.completeCacheFlushFlightRecovery(
                                                owner: loadToken,
                                                observedPosition: rawCacheNativeSample?.position ?? value,
                                                witness: cacheWitness, lowLevelSeeks: cacheSeeks,
                                                native: rawCacheNativeSample, settlement: rawSeekEvidence
                                            )
                                            #endif
                                            guard self.acceptsCurrentSeekEvent(rawSeekEvidence, owner: loadToken) else { return }
                                            let receipt = self.seekEOFRecovery.current
                                            self.seekEOFRecovery.observePosition(
                                                owner: loadToken, position: value,
                                                now: ProcessInfo.processInfo.systemUptime
                                            )
                                            if let receipt, receipt.owner == loadToken, receipt.origin == .resume,
                                               receipt.positionAfterSeek == nil,
                                               self.seekEOFRecovery.current?.positionAfterSeek != nil {
                                                DiagnosticsLog.log("playback", "resume seek observed position=\(value) target=\(receipt.target) generation=\(receipt.transportGeneration)")
                                            }
                                            self.seekEOFRecovery.observeRecoveredProgress(
                                                owner: loadToken, position: value,
                                                now: ProcessInfo.processInfo.systemUptime,
                                                settled: self.acceptsSettledPosition(rawSeekEvidence, owner: loadToken)
                                            )
                                            self.completeSeekEOFRecovery(
                                                loadToken: loadToken, position: value,
                                                settlement: rawSeekEvidence
                                            )
                                        }
                                    }
                                }
                            }
                        case MPVProperty.pause:
                            let paused = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee ?? false
                            let callbackToken = self.callbackLoadToken(requiresLoadedFile: true)
                            if self.ownsSharedProbeState {
                                // A10-ii: always name the engine alongside the state so an mpv pause can never
                                // publish state=playing/paused with engine=- (a stale/blank lane in the heartbeat).
                                VXProbeState.shared.setPlayer(state: paused ? "paused" : "playing", engine: "mpv")
                            }
                            VXProbe.log(self.probeChannel, paused ? "paused" : "playing")
                            self.emit(propertyName, paused)
                            #if canImport(UIKit)
                            // Jetsam relief: arm/release the paused-cache clamp (main thread; this drain
                            // runs on the mpv event queue).
                            DispatchQueue.main.async { [weak self] in
                                guard let self, let callbackToken,
                                      PlayerLoadProvenanceState.accepts(
                                        callbackToken: callbackToken, activeToken: self.activeLoadToken
                                      ),
                                      self.getFlag(MPVProperty.pause) == paused else { return }
                                self.pausedStateChanged(paused)
                            }
                            #endif
                        case "eof-reached":
                            // Only an armed (kept-open) file turns this into its end of file; every other file
                            // still ends through END_FILE. The pure dedupe reads the raw flag.
                            guard property.format == MPV_FORMAT_FLAG,
                                  let owner = self.callbackLoadToken(requiresLoadedFile: true) else { break }
                            let flag = UnsafePointer<Int32>(OpaquePointer(property.data))?.pointee
                            let evidence = self.seekSettlement.evidence(owner: owner, seeking: nil, eofReached: nil)
                            DispatchQueue.main.async { [weak self] in
                                self?.synthesizeKeptOpenEOF(owner: owner, flag: flag, seekEvidence: evidence)
                            }
                        case MPVProperty.trackList, "vortx-owned-subtitle-state":
                            self.emit(propertyName, nil)
                        default: break
                        }
                    }
                case MPV_EVENT_SEEK:
                    // A full muted loop normally has no recovery transaction, but system memory
                    // pressure can create a real cache-reanchor flight even for a preview.
                    // Preserve that flight's raw-dequeue witness and callbacks; only omit the
                    // unused callback when no cache transaction was present at dequeue.
                    if isLoopingPreview && rawCacheWitness == nil { break }
                    if let owner = self.callbackLoadToken(requiresLoadedFile: true) {
                        self.loadTokenLock.lock()
                        self.freshOrigin.observedSeek(owner: owner)
                        self.loadTokenLock.unlock()
                    }
                    guard let loadToken = self.callbackLoadToken(requiresLoadedFile: true) else { break }
                    #if canImport(UIKit)
                    let cacheWitness = rawCacheWitness
                    #endif
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.mpv != nil,
                              PlayerLoadProvenanceState.accepts(
                                callbackToken: loadToken, activeToken: self.activeLoadToken
                              ) else { return }
                        #if canImport(UIKit)
                        self.observeCacheReanchorSeek(owner: loadToken, witness: cacheWitness)
                        #endif
                        guard self.acceptsCurrentSeekEvent(rawSeekEvidence, owner: loadToken) else { return }
                        let observed = self.seekEOFRecovery.observeSeek(owner: loadToken)
                        if observed != nil, let receipt = self.seekEOFRecovery.current,
                           receipt.owner == loadToken, receipt.origin == .resume {
                            DiagnosticsLog.log("playback", "resume seek event target=\(receipt.target) generation=\(receipt.transportGeneration)")
                        }
                    }
                case MPV_EVENT_PLAYBACK_RESTART:
                    // Shared on macOS/iOS/tvOS. Paused exact seeks and audio-only items may have no
                    // later time-pos change. Publish this restart sample without unpausing or delay.
                    if let owner = rawSeekOwner, let evidence = rawSeekEvidence, evidence.settled,
                       let position = rawRestartPosition, position.isFinite, position >= 0,
                       self.acceptsFreshOriginPosition(position, owner: owner) {
                        self.native.update { state in
                            state.initialPosition.take(owner: owner, seconds: position,
                                evidence: evidence, transport: state.seekSettlement)
                        }
                        self.emit(MPVProperty.timePos,
                                  PlayerTimePositionEvent(seconds: position, loadToken: owner,
                                                          mpvSeekSettlement: evidence),
                                  loadToken: owner)
                        if isLoopingPreview && rawCacheWitness == nil { break }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.activeLoadToken == owner else { return }
                            self.completeSeekEOFRecovery(loadToken: owner, position: position,
                                                         settlement: evidence)
                        }
                    }
                    #if canImport(UIKit)
                    if isLoopingPreview && rawCacheWitness == nil { break }
                    guard let loadToken = self.callbackLoadToken(requiresLoadedFile: true) else { break }
                    let cacheWitness = rawCacheWitness
                    let cacheSeeks = rawCacheNativeSample?.lowLevelSeeks
                    let cachePosition = rawCacheNativeSample?.position ?? 0
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.mpv != nil,
                              PlayerLoadProvenanceState.accepts(
                                callbackToken: loadToken, activeToken: self.activeLoadToken
                              ) else { return }
                        self.completeCacheReanchorOnPlaybackRestart(owner: loadToken,
                            witness: cacheWitness, position: cachePosition, seeks: cacheSeeks,
                            native: rawCacheNativeSample, settlement: rawSeekEvidence)
                    }
                    #else
                    break
                    #endif
                case MPV_EVENT_START_FILE:
                    if let data = event!.pointee.data {
                        let start = UnsafePointer<mpv_event_start_file>(OpaquePointer(data)).pointee
                        self.bindStartFile(entryID: start.playlist_entry_id)
                        self.narrateStartFile(entryID: start.playlist_entry_id)
                        let startedEntryID = start.playlist_entry_id
                        DispatchQueue.main.async { [weak self] in
                            self?.removeUnexpectedPrefetchAdvance(entryID: startedEntryID)
                        }
                    }
                case MPV_EVENT_FILE_LOADED:
                    self.markActiveFileLoaded()
                    guard let loadedToken = self.callbackLoadToken(requiresLoadedFile: true) else { break }
                    // The file opened and its tracks/params are known. Push a compact source label (the
                    // current path's host, redacted of any token-bearing query) into the probe state so the
                    // heartbeat names what is playing, and mark the engine as mpv + state playing.
                    let loadedHost = self.getString("path", handle: handle).flatMap { URL(string: $0)?.host }
                        ?? self.native.read { $0.playURLHost } ?? "?"
                    if self.ownsSharedProbeState {
                        VXProbeState.shared.setPlayer(state: "playing", source: loadedHost, engine: "mpv")
                    }
                    VXProbe.event(self.probeChannel, "loaded \(loadedHost)")
                    self.narrateOpenStats(loadToken: loadedToken, handle: handle)
                    self.probeEnhancementLayer(handle: handle)
                    #if os(tvOS)
                    DispatchQueue.main.async { [weak self] in
                        self?.framePresentationFileLoaded(loadToken: loadedToken)
                    }
                    #endif
                    let openedAt = ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeLoadToken == loadedToken else { return }
                        self.lateOpenGrace.opened(owner: loadedToken, now: openedAt)
                        self.beginSeekEOFRecoveryReloadSeek(loadToken: loadedToken)
                    }
                    #if os(macOS)
                    // The container already names the selected video track's size here, ahead of the
                    // first decoded frame, so High Quality's UHD relief is in place before a frame is
                    // rendered with the full preset. A container without a size leaves it to
                    // VIDEO_RECONFIG, which re-evaluates from the decoded size either way.
                    if let hint = MPVOutputPolicy.earlySourceSize(
                        demuxWidth: self.getInt("current-tracks/video/demux-w", handle: handle),
                        demuxHeight: self.getInt("current-tracks/video/demux-h", handle: handle)
                    ) {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.mpv != nil,
                                  PlayerLoadProvenanceState.accepts(
                                    callbackToken: loadedToken, activeToken: self.activeLoadToken
                                  ) else { return }
                            self.applyVideoScaling(width: hint.width, height: hint.height, containerHint: true)
                        }
                    }
                    #endif
                    // One-shot audio-negotiation diagnostic: what mpv DECODED vs what the AO actually OPENED
                    // (the negotiated output layout, e.g. 5.1 vs a silent stereo downmix). A6: skip it for a
                    // muted decorative clip or a trailer probe (neither opens a real AO, so it only sampled the
                    // "?@?" noise), and for the real player poll until the AO is actually open instead of a
                    // blind fixed 2.0s read that raced ahead of it.
                    if !self.startMuted, self.probeChannel.description != "trailer" {
                        self.pollNegotiatedAudio(loadToken: loadedToken, attemptsRemaining: 10)
                    }
                #if os(macOS)
                case MPV_EVENT_AUDIO_RECONFIG:
                    guard let owner = self.callbackLoadToken(requiresLoadedFile: true) else { break }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeLoadToken == owner else { return }
                        self.resetMacVolumeBoost()
                        NotificationCenter.default.post(name: PlayerSoundClock.routeChanged, object: self)
                    }
                #elseif canImport(UIKit)
                case MPV_EVENT_AUDIO_RECONFIG:
                    guard let owner = self.callbackLoadToken() else { break }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeLoadToken == owner else { return }
                        if !self.startMuted {
                            NotificationCenter.default.post(name: PlayerSoundClock.routeChanged, object: self)
                        } else if self.previewAudio, !self.restorePreviewSession(reconfigured: true) {
                            self.deferPreviewSound()
                        }
                    }
                #endif
                case MPV_EVENT_VIDEO_RECONFIG:
                    // The video output was (re)configured for the now-current file/params. This EVENT is
                    // not value-coalesced like the sig-peak property observer, so it fires reliably on
                    // every in-place episode switch even when two HDR episodes share a mastering peak,
                    // exactly the case that left ~2 of 3 switches dull. Re-derive + re-apply HDR from the
                    // freshly settled params (the nil sentinel set in loadFile guarantees it isn't swallowed).
                    guard let loadToken = self.callbackLoadToken(), self.hasDecodedPicture(handle) else { break }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.mpv != nil,
                              PlayerLoadProvenanceState.accepts(
                                callbackToken: loadToken, activeToken: self.activeLoadToken
                              ) else { return }
                        self.reapplyDynamicRange()
                        #if os(macOS)
                        self.updateVideoScalingForCurrentSource()
                        #endif
                        self.updateCapturePipeline()
                        self.recordHardwareDecoderNegotiation()
                    }
                case MPV_EVENT_END_FILE:
                    // A file finished, if it ENDED IN ERROR (couldn't open: dead/uncached link,
                    // refused, unsupported, timed out), surface it so the UI can stop "buffering
                    // forever" and let the user pick another source.
                    if let data = event!.pointee.data {
                        let ef = UnsafePointer<mpv_event_end_file>(OpaquePointer(data)).pointee
                        if ef.reason == MPV_END_FILE_REASON_REDIRECT {
                            self.propagateRedirect(ef)
                            break
                        }
                        guard let loadToken = self.loadToken(forEntryID: ef.playlist_entry_id) else { break }
                        if ef.reason == MPV_END_FILE_REASON_ERROR {
                            self.native.update { $0.episodeFileTail.recordFailure(owner: loadToken) }
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.mpv != nil,
                                      PlayerLoadProvenanceState.accepts(
                                        callbackToken: loadToken,
                                        activeToken: self.activeLoadToken
                                      ) else { return }
                                self.finishCacheFlushFlight(self.cacheFlushFlight.reset(owner: loadToken))
                            }
                        }
                        if ef.reason == MPV_END_FILE_REASON_ERROR {
                            #if os(tvOS)
                            DispatchQueue.main.async { [weak self] in
                                guard let self,
                                      let generation = self.framePresentationDiagnostics.currentGeneration()
                                else { return }
                                self.scheduleFramePresentationTerminalCleanup(
                                    generation: generation, loadToken: loadToken)
                            }
                            #endif
                            let msg = String(cString: mpv_error_string(ef.error))
                            self.mpvLog.error("end-file error: \(msg, privacy: .public)")
                            VXProbe.event(self.probeChannel, "endfile error \(msg) code=\(ef.error)")
                            DispatchQueue.main.async { [weak self] in
                                guard let self, rawTerminalOwner == loadToken,
                                      self.acceptsCurrentTerminalSeekEvent(rawTerminalSeekEvidence, owner: loadToken) else { return }
                                if self.seekEOFRecovery.reloadIsInFlight(owner: loadToken) {
                                    self.failSeekEOFRecovery(loadToken: loadToken,
                                        reason: "reopen failed before seek restoration")
                                } else if let exhaustion = self.seekEOFRecovery.exhaustion(owner: loadToken,
                                    reason: "source failed again after its seek reopen") {
                                    self.emit(MPVProperty.endFileError, exhaustion, loadToken: loadToken)
                                } else {
                                    self.emit(MPVProperty.endFileError, msg, loadToken: loadToken)
                                }
                            }
                        } else if ef.reason == MPV_END_FILE_REASON_EOF {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, rawTerminalOwner == loadToken,
                                      self.claimEndOfFile(loadToken) else { return }
                                self.handleEndFileEOF(loadToken: loadToken, seekEvidence: rawTerminalSeekEvidence)
                            }
                        }
                    }
                case MPV_EVENT_SHUTDOWN:
                    // "quit" landed (only stop() sends it). Destruction belongs to stop()'s
                    // queued block, which runs after this drain on the same serial queue;
                    // destroying here too was a double terminate. Just stop draining.
                    previewRelay?.retire()
                    return
                case MPV_EVENT_LOG_MESSAGE:
                    if let msg = UnsafeMutablePointer<mpv_event_log_message>(OpaquePointer(event!.pointee.data)) {
                        let prefix = String(cString: msg.pointee.prefix)
                        let text = String(cString: msg.pointee.text).trimmingCharacters(in: .newlines)
                        if self.decoderFailureReceipts.count < 24,
                           let receipt = MPVDecoderFailureReceipt.code(prefix: prefix, message: text),
                           self.decoderFailureReceipts.insert(receipt).inserted {
                            DiagnosticsLog.log("decoder", receipt)
                        }
                        // Audio-output errors (admitted on macOS by the msg-level policy): why CoreAudio
                        // did not open, so the fallback line from pollNegotiatedAudio has a cause.
                        if self.audioOutputReceipts.count < 8,
                           let receipt = MPVOutputPolicy.audioOutputErrorReceipt(
                               prefix: prefix, level: String(cString: msg.pointee.level), message: text
                           ),
                           self.audioOutputReceipts.insert(receipt).inserted {
                            DiagnosticsLog.log("player", receipt)
                        }
                        // mpv's verbose log echoes resolved URLs and request headers (Authorization / Cookie),
                        // so keep the message body private; prefix + level stay public for log filtering.
                        #if DEBUG
                        let level = String(cString: msg.pointee.level)
                        if !text.isEmpty { self.mpvLog.log("[\(prefix, privacy: .public)/\(level, privacy: .public)] \(text, privacy: .private)") }
                        #endif
                    }
                case MPV_EVENT_COMMAND_REPLY:
                    context.completeOwnedSubtitleReply(event!.pointee)
                case MPV_EVENT_SET_PROPERTY_REPLY where self.startMuted:
                    let reply = event!.pointee.reply_userdata, error = event!.pointee.error
                    DispatchQueue.main.async { [weak self, context] in
                        self?.previewMuteAnswered(reply, error: error, from: context)
                    }
                case MPV_EVENT_GET_PROPERTY_REPLY:
                    // wakeVideoOutputThread reads a property purely to hand work to the
                    // video-output thread. The reply carries nothing anyone wants; swallow it here
                    // so a rotation does not print a puzzling event line in debug builds.
                    break
                default:
                    #if DEBUG
                    let eventName = mpv_event_name(event!.pointee.event_id)
                    print("event: \(String(cString: eventName!))")
                    #endif
                    break
                }
                
            }
            }
        }
    }
    
    
    /// A6: sample the negotiated audio (decoded layout vs the layout the AO actually opened) once the AO is
    /// really open. Poll every 0.5s up to `attemptsRemaining` times (~5s) until `current-ao` is non-nil, then
    /// log once. A genuine no-AO player still logs after the cap with ao="?" (the #78 signal that no audio
    /// output ever opened). Bounded and provenance-gated, so a superseded load stops sampling.
    private nonisolated func pollNegotiatedAudio(loadToken: PlayerLoadToken, attemptsRemaining: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.mpv != nil,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: loadToken, activeToken: self.activeLoadToken
                  ) else { return }
            let ao = self.getString("current-ao")
            if ao == nil, attemptsRemaining > 1 {
                self.pollNegotiatedAudio(loadToken: loadToken, attemptsRemaining: attemptsRemaining - 1)
                return
            }
            // The handoff's audio point: the first poll that finds an open output (0.5 s granularity).
            if ao != nil { BingeHandoff.recorder.mark(.audio, owner: loadToken) }
            let dec = "\(self.getString("audio-params/hr-channels") ?? self.getString("audio-params/channel-count") ?? "?")@\(self.getString("audio-params/samplerate") ?? "?")"
            let out = "\(self.getString("audio-out-params/hr-channels") ?? self.getString("audio-out-params/channel-count") ?? "?")@\(self.getString("audio-out-params/samplerate") ?? "?")"
            let aoName = ao ?? "?"
            NSLog("%@", "[#78 audio] negotiated decode=\(dec) out=\(out) ao=\(aoName)")
            VXProbe.log(self.probeChannel, "audio negotiated decode=\(dec) out=\(out) ao=\(aoName)")
            // Always-on (not probe-gated): a macOS session that did not get CoreAudio says so.
            if let fallback = MPVOutputPolicy.audioOutputFallbackReceipt(
                platform: .current, currentAO: ao, customAO: self.appliedCustomAudioOutput
            ) {
                DiagnosticsLog.log("player", fallback)
            }
        }
    }

    private nonisolated func checkError(_ status: CInt) {
        if status < 0 {
            mpvLog.error("MPV API error: \(String(cString: mpv_error_string(status)), privacy: .public)")
        }
    }

}

// MARK: - The libmpv commands of the binge prefetch handoff

/// The handoff's libmpv commands on one core handle. libmpv's client API is thread-safe; the handoff state that
/// decides them stays on the controller's main actor.
private final class MPVPrefetchCommands: MPVPrefetchCommandSink {
    private let handle: OpaquePointer

    init(handle: OpaquePointer) {
        self.handle = handle
    }

    func setPrefetchOption(_ name: String, _ value: String) -> Bool {
        mpv_set_property_string(handle, name, value) >= 0
    }

    /// `loadfile <url> append`. The entry only gives mpv something to prefetch; the app never plays it.
    func appendPrefetchEntry(_ url: String) -> Int64? {
        var node = mpv_node()
        let status = Self.withCArgs(["loadfile", url, "append"]) { mpv_command_ret(handle, &$0, &node) }
        guard status >= 0 else { return nil }
        defer { mpv_free_node_contents(&node) }
        return MPVMetalViewController.returnedPlaylistEntryID(from: node)
    }

    /// `playlist-remove` takes an index, so the entry is found by its id; an entry already gone is not an error.
    func removePrefetchEntry(id: Int64) -> Bool {
        var count = Int64()
        guard mpv_get_property(handle, "playlist-count", MPV_FORMAT_INT64, &count) >= 0,
              count > 0, count <= 1_024 else { return false }
        for index in 0..<count {
            var entryID = Int64()
            guard mpv_get_property(handle, "playlist/\(index)/id", MPV_FORMAT_INT64, &entryID) >= 0,
                  entryID == id else { continue }
            return Self.withCArgs(["playlist-remove", String(index)]) { mpv_command(handle, &$0) } >= 0
        }
        return false
    }

    private static func withCArgs(_ words: [String], _ body: (inout [UnsafePointer<CChar>?]) -> Int32) -> Int32 {
        var cargs: [UnsafePointer<CChar>?] = words.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer {
            for pointer in cargs { if let pointer { free(UnsafeMutablePointer(mutating: pointer)) } }
        }
        return body(&cargs)
    }
}

extension MPVMetalViewController: PlexMultipartDecoder {
    func loadPlexPart(_ url: URL, origin: Double) -> PlayerLoadToken {
        configureResumeOrigin(seconds: origin)
        configureLoadStartOrigin(seconds: origin)
        return loadFile(url, headers: nil, live: false, audioSidecar: nil, reusing: nil)
    }
}

#if os(tvOS)
extension MPVMetalViewController: TVDisplayPlaybackParticipant {
    func holdForDisplaySwitch(until settled: @escaping @MainActor () -> Bool) {
        guard !startMuted, !keepsDisplayMode, !configuredLiveMode, !displayHold.isHolding,
              let owner = activeLoadToken, nativeMediaAdmission?() != false,
              let handle = mpv else { return }
        let paused = getFlag(MPVProperty.pause)
        guard paused || setFlag(MPVProperty.pause, true) else { return }
        DiagnosticsLog.log("hdr", "mpv transport held for display match")
        displayHold.begin(paused: paused, until: settled) { [weak self] requestedPause in
            guard let self, self.mpv == handle, self.activeLoadToken == owner,
                  self.nativeMediaAdmission?() != false else { return }
            DiagnosticsLog.log("hdr", "mpv display hold ended paused=\(requestedPause)")
            if !requestedPause { self.setFlag(MPVProperty.pause, false) }
        }
    }
}
#endif
