#if os(iOS) || os(tvOS) || os(macOS)
import Foundation
import AVKit
import AVFoundation
import Combine
import CoreMedia
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import os
#if canImport(UIKit)
import UIKit
#endif

@MainActor private enum DirectMovieOutput {
    static var airPlayActive: Bool {
        #if os(iOS) || os(tvOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        // macOS routes a specific AVPlayer through its own picker, independent of system audio.
        false
        #endif
    }
}

private enum AVSubtitleRequestRetirementCause: Equatable {
    case successor, ownerRevoked, uncertainNativeCommit, cancelledNativeCommit, engineTeardown
}

/// Current-item remux intent published to startup watchdogs. `pendingGeneration` is stamped only after the
/// matching `loadFile` has decided to enter a remux lane, so intent from a retired item cannot extend a newer
/// direct load. Mounted state is already current-item-owned by synchronous teardown and guarded async attach.
struct AVPlayerRemuxStartupSignal: Equatable {
    let itemGeneration: UInt64
    let pendingGeneration: UInt64?
    let mounted: Bool

    var pendingOrMounted: Bool {
        mounted || pendingGeneration == itemGeneration
    }
}

/// Owns a cold listener until its issuing load adopts it. No remux producer is started here.
/// Cancellation may race the blocking listener factory, so a late result is retired on its worker queue.
final class AVPlayerColdRemuxPreparation: @unchecked Sendable {
    typealias Mount = (server: VortXRemuxHLSServer, playlistURL: URL)
    private let lock = NSLock()
    private var retired = false
    private var mount: Mount?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return retired
    }

    func publish(_ result: Mount?) {
        lock.lock()
        if retired {
            lock.unlock()
            result?.server.invalidate()
            return
        }
        mount = result
        lock.unlock()
    }

    /// Only the main actor's current load can take ownership, immediately before starting the producer.
    func take() -> Mount? {
        lock.lock(); defer { lock.unlock() }
        guard !retired else { return nil }
        retired = true
        defer { mount = nil }
        return mount
    }

    func cancel() {
        lock.lock()
        retired = true
        let abandoned = mount
        mount = nil
        lock.unlock()
        abandoned?.server.invalidate()
    }

    deinit { cancel() }
}

// MARK: - PiP state machine (dependency-free)

enum AVPlayerPictureInPictureCommand: Equatable, Sendable {
    case start(UInt64)
    case stop(UInt64)
}

/// An idle AVKit attachment can follow its layer. An explicit presentation belongs
/// to exactly one physical item, including while the start callback is pending.
enum AVPlayerPictureInPictureOwnershipEvent: Equatable, Sendable {
    case itemReplacement(isActive: Bool, isTransitioning: Bool)
    case engineStop
    case layerReplacement
    case presentationRetired

    var invalidatesController: Bool {
        switch self {
        case .itemReplacement(let active, let transitioning): active || transitioning
        case .engineStop, .layerReplacement, .presentationRetired: true
        }
    }
}

/// Main-actor AVKit callbacks are asynchronous and can arrive after a replacement has retired the controller
/// that emitted them. This small state machine owns the request latch and generation fence independently of
/// AVKit, so unsupported devices, failed starts, repeated taps, and old callbacks all fail closed.
struct AVPlayerPictureInPictureState: Equatable, Sendable {
    enum Transition: Equatable, Sendable {
        case starting
        case stopping
    }

    private(set) var generation: UInt64 = 0
    private(set) var isSupported = false
    private(set) var isPossible = false
    private(set) var isActive = false
    private(set) var transition: Transition?

    var isAvailable: Bool { isSupported && isPossible }
    var isTransitioning: Bool { transition != nil }

    @discardableResult
    mutating func attach(supported: Bool, possible: Bool, active: Bool) -> UInt64 {
        generation &+= 1
        isSupported = supported
        isPossible = supported && possible
        isActive = supported && active
        transition = nil
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
        isSupported = false
        isPossible = false
        isActive = false
        transition = nil
    }

    mutating func requestStart() -> AVPlayerPictureInPictureCommand? {
        guard isAvailable, !isActive, transition == nil else { return nil }
        transition = .starting
        return .start(generation)
    }

    mutating func requestStop() -> AVPlayerPictureInPictureCommand? {
        guard isSupported, isActive, transition == nil else { return nil }
        transition = .stopping
        return .stop(generation)
    }

    @discardableResult
    mutating func willStart(generation callbackGeneration: UInt64) -> Bool {
        // The delegate callback is AVKit's authoritative start decision; a possible-state KVO update may still
        // be queued behind it, so do not reject a current explicit start on stale `isPossible`.
        guard isCurrent(callbackGeneration), !isActive, transition != .stopping else { return false }
        transition = .starting
        return true
    }

    @discardableResult
    mutating func willStop(generation callbackGeneration: UInt64) -> Bool {
        guard isCurrent(callbackGeneration), isSupported, transition != .starting else { return false }
        transition = .stopping
        return true
    }

    /// Observe state from the current AVPictureInPictureController without settling a transition. AVKit can
    /// transiently report `isPictureInPicturePossible == false` while a start or stop is still in flight, so
    /// only the matching-generation delegate callbacks below may settle those transitions.
    @discardableResult
    mutating func observe(possible: Bool, active: Bool, generation callbackGeneration: UInt64) -> Bool {
        guard isCurrent(callbackGeneration) else { return false }
        isPossible = possible
        isActive = active
        return true
    }

    @discardableResult
    mutating func didStart(
        possible: Bool,
        active: Bool,
        generation callbackGeneration: UInt64
    ) -> Bool {
        guard isCurrent(callbackGeneration) else { return false }
        isPossible = possible
        isActive = active
        transition = nil
        return true
    }

    @discardableResult
    mutating func didStop(
        possible: Bool,
        active: Bool,
        generation callbackGeneration: UInt64
    ) -> Bool {
        guard isCurrent(callbackGeneration) else { return false }
        isPossible = possible
        isActive = active
        transition = nil
        return true
    }

    @discardableResult
    mutating func failStart(generation callbackGeneration: UInt64) -> Bool {
        guard isCurrent(callbackGeneration) else { return false }
        isActive = false
        transition = nil
        return true
    }

    private func isCurrent(_ callbackGeneration: UInt64) -> Bool {
        isSupported && generation == callbackGeneration
    }
}

// MARK: - Stall telemetry episode (dependency-free)

/// One logical AVPlayer stall can span many `timeControlStatus` KVO callbacks: the wait reason changes
/// mid-wait (buffering-rate -> minimize-stalls), and the transport can flip to `.paused` and back while the
/// media clock never moves. Deriving `stall start`/`stall end` straight off `timeControlStatus == .waitingToPlayAtSpecifiedRate`
/// therefore emits a duplicate start on every reason change and a false end on pause, which was making the
/// recovery telemetry lie (root-cause report section 2). This owns ONE episode per item/load-generation: a
/// start fires only on the genuine idle -> waiting edge, a reason change updates the episode without a second
/// start, and the episode ends only once the media clock has proven forward progress, never off `.paused` or
/// `.playing` alone.
struct AVPlayerStallEpisodeState: Equatable {
    enum Event: Equatable {
        case none
        case started(AVPlayer.WaitingReason?)
        case reasonChanged(AVPlayer.WaitingReason?)
        case ended
    }

    /// Media/displayed time must advance at least this much past the episode's baseline before it counts as
    /// proven progress rather than clock jitter.
    static let minimumProgressSeconds: Double = 0.10

    private(set) var active = false
    private(set) var reason: AVPlayer.WaitingReason?
    private(set) var baselinePosition: Double?

    mutating func enteredWaiting(reason: AVPlayer.WaitingReason?, position: Double) -> Event {
        if !active {
            active = true
            self.reason = reason
            baselinePosition = position
            return .started(reason)
        }
        if self.reason != reason {
            self.reason = reason
            return .reasonChanged(reason)
        }
        return .none
    }

    mutating func mediaAdvanced(to position: Double) -> Event {
        guard active, let baselinePosition,
              position.isFinite, position - baselinePosition >= Self.minimumProgressSeconds else {
            return .none
        }
        self = .init()
        return .ended
    }

    /// Item/load-generation replacement: retire the episode WITHOUT emitting `stall end`. The retired item's
    /// own telemetry stream is already closed by whatever terminal event (ready/failed/endfile) ended it.
    mutating func reset() {
        self = .init()
    }
}

// MARK: - AVPlayer engine

// Objective-C does not promise a callback executor for this protocol. Only
// immutable event values cross to the owner; the SDK controller and its restore
// completion remain in the original callback's synchronous stack.
final class AVPlayerPiPDelegateBridge: NSObject, AVPictureInPictureControllerDelegate, Sendable {
    enum Kind: Sendable {
        case willStart
        case didStart(possible: Bool, active: Bool)
        case failedToStart(String)
        case willStop
        case didStop(possible: Bool, active: Bool)
        case observed(possible: Bool, active: Bool)
    }
    struct Event: Sendable {
        let controllerID: ObjectIdentifier
        let generation: UInt64
        let kind: Kind
    }
    private struct Reservation: Sendable {
        let controllerID: ObjectIdentifier
        let generation: UInt64
        let ordinal: UInt64
    }
    private enum Phase: Sendable { case pending, active(UInt64), retired }
    private struct State: Sendable {
        var phase = Phase.pending
        var lastReserved: UInt64 = 0
        var nextDelivery: UInt64 = 1
        var ready: [UInt64: Event] = [:]
        var drainScheduled = false
    }
    private let controllerID: ObjectIdentifier
    private let receive: @MainActor @Sendable (Event) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(controllerID: ObjectIdentifier, receive: @escaping @MainActor @Sendable (Event) -> Void) {
        self.controllerID = controllerID
        self.receive = receive
        super.init()
    }

    func activate(generation: UInt64) {
        state.withLock {
            guard case .pending = $0.phase else { return }
            $0.phase = .active(generation)
        }
    }

    func retire() {
        state.withLock {
            $0.phase = .retired
            $0.ready.removeAll()
        }
    }

    private func isActive(for controller: AVPictureInPictureController) -> Bool {
        guard ObjectIdentifier(controller) == controllerID else { return false }
        return state.withLock {
            guard case .active = $0.phase else { return false }
            return true
        }
    }

    // Admission and ordinal reservation precede every SDK getter or error
    // localization. A slower/reentrant payload cannot let a later event overtake it.
    private func reserve(for controller: AVPictureInPictureController,
                         expectedGeneration: UInt64?) -> Reservation? {
        guard ObjectIdentifier(controller) == controllerID else { return nil }
        return state.withLock {
            guard case .active(let generation) = $0.phase,
                  expectedGeneration == nil || expectedGeneration == generation,
                  $0.lastReserved < UInt64.max else { return nil }
            $0.lastReserved += 1
            return Reservation(controllerID: controllerID, generation: generation, ordinal: $0.lastReserved)
        }
    }

    private func commit(_ kind: Kind, reservation: Reservation) {
        let event = Event(controllerID: reservation.controllerID, generation: reservation.generation, kind: kind)
        let schedule = state.withLock {
            guard case .active(let original) = $0.phase, original == reservation.generation,
                  reservation.ordinal >= $0.nextDelivery,
                  $0.ready[reservation.ordinal] == nil else { return false }
            $0.ready[reservation.ordinal] = event
            guard !$0.drainScheduled, $0.ready[$0.nextDelivery] != nil else { return false }
            $0.drainScheduled = true
            return true
        }
        if schedule { DispatchQueue.main.async { [self] in drain() } }
    }

    @MainActor private func drain() {
        while let batch = state.withLock({ state -> [Event]? in
            var batch: [Event] = []
            while let event = state.ready.removeValue(forKey: state.nextDelivery) {
                batch.append(event)
                state.nextDelivery &+= 1
            }
            guard !batch.isEmpty else {
                state.drainScheduled = false
                return nil
            }
            return batch
        }) {
            // Only contiguous original reservations are delivered. No SDK work,
            // owner callback, or completion executes while this lock is held.
            for event in batch { receive(event) }
        }
    }

    func observe(_ controller: AVPictureInPictureController, generation: UInt64) {
        guard let original = reserve(for: controller, expectedGeneration: generation) else { return }
        commit(.observed(possible: controller.isPictureInPicturePossible,
                         active: controller.isPictureInPictureActive), reservation: original)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let original = reserve(for: controller, expectedGeneration: nil) else { return }
        commit(.willStart, reservation: original)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let original = reserve(for: controller, expectedGeneration: nil) else { return }
        commit(.didStart(possible: controller.isPictureInPicturePossible,
                        active: controller.isPictureInPictureActive), reservation: original)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        guard let original = reserve(for: controller, expectedGeneration: nil) else { return }
        commit(.failedToStart(error.localizedDescription), reservation: original)
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let original = reserve(for: controller, expectedGeneration: nil) else { return }
        commit(.willStop, reservation: original)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let original = reserve(for: controller, expectedGeneration: nil) else { return }
        commit(.didStop(possible: controller.isPictureInPicturePossible,
                       active: controller.isPictureInPictureActive), reservation: original)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // PlayerScreen remains mounted: answer from this original attachment,
        // synchronously exactly once, after releasing the checked state lock.
        let restored = isActive(for: controller)
        completionHandler(restored)
    }
}

#if os(tvOS)
/// The app streaming server stops on background. Check the original source
/// and the actual player input, since a remote title can use a local proxy.
enum TVPictureInPictureInput {
    static func supports(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.isFileURL { return (url.host ?? "").isEmpty && !url.path.isEmpty }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")),
              !host.isEmpty else { return false }
        return host != "localhost" && !host.hasSuffix(".localhost") && !host.hasPrefix("127.")
            && host != "::1" && !host.hasPrefix("::ffff:127.") && host != "0.0.0.0" && host != "::"
    }
}

extension AVPictureInPictureController {
    /// On tvOS a stop request can also stop another app's PiP. Release our
    /// own layer even if a pending start has not yet made it into AVKit.
    @MainActor func retireTVPictureInPicture(stopping: Bool) {
        if !stopping, isPictureInPictureActive { stopPictureInPicture() }
        contentSource = nil
    }
}
#endif

// A main-actor owner for the existing non-Sendable PlayerEngine completion API.
// The worker receives this owner, never the raw caller closure or UI controller.
@MainActor private final class AVPlayerFrameCaptureCompletion {
    private var callback: ((Data?) -> Void)?
    init(_ callback: @escaping (Data?) -> Void) { self.callback = callback }
    func deliver(_ data: Data?) {
        let original = callback
        callback = nil
        original?(data)
    }
}

/// AVFoundation implementation of `PlayerEngine`. It drives one `AVPlayer` and maps its KVO + a periodic
/// time observer onto the SAME `MPVProperty` event keys the chrome already listens for, so the full
/// PlayerScreen chrome can drive AVPlayer exactly as it drives the libmpv controller (the chrome holds the
/// engine as `coordinator.player`, an `any PlayerEngine`). This is the engine VortX routes Dolby Vision and
/// HTTP/HLS streams to: libmpv/MoltenVK cannot do true DV passthrough (it tone-maps to SDR), while
/// AVPlayerLayer is DV/EDR native.
///
/// iOS + macOS + tvOS (#46, #76): all three route Dolby Vision / HLS here under the full player chrome via
/// `PlayerEngineRouter`, with a fail-soft fallback to libmpv if the AVPlayer item fails to load. tvOS now hosts
/// this same engine under the existing `TVPlayerView` chrome (the control bar, scrubber, options panels, and
/// failover are plain SwiftUI over the video surface, driven only through `coordinator.player` and the
/// `MPVProperty` event bus, so they render over an `AVPlayerLayer` exactly as over libmpv). Remote input still
/// goes through `TVPlayerView`'s UIKit `RemoteCatcher`, so no focusable SwiftUI overlay competes with the
/// Siri-remote focus engine.
///
/// This conforms to `PlayerEngine` and emits events; rendering is owned by a sibling AVPlayerLayer host that
/// calls `attachLayer`, while this object owns playback + state only. Embedded track selection (audio +
/// subtitles via `AVMediaSelectionGroup`), `mediaSummary`, and `playbackStats` are real; chapters load from
/// asset metadata when present. External add-on / community subtitles ARE real here: AVFoundation cannot
/// side-load an SRT, so VortX downloads + parses the file and draws the cues over the AVPlayerLayer itself
/// (`subtitleOverlay`), with `setSubDelay` as a live offset and `applySubtitleStyle` styling that overlay.
/// Trickplay frame capture is real too (`AVPlayerItemVideoOutput`, tone-mapped to SDR). The genuine no-ops
/// are the controls with no AVFoundation equivalent: audio delay (`setAudioDelay`), audio output mode
/// (`setAudioOutputMode`, the system negotiates routing), and the hardware-decoding toggle
/// (`setHardwareDecoding`, always hardware); the chrome hides those rows when this engine is active. iOS HLS
/// now flows through this same full-chrome engine (Gap 1), so the bare `HLSPlayerView` path is no longer mounted.
@MainActor
final class AVPlayerEngineController: NSObject, ObservableObject, PlayerEngine {
    let player = AVPlayer()
    /// The chrome's Coordinator. Property changes are pushed here with the same string keys the libmpv
    /// controller emits, so `handleProperty()` runs unchanged against either engine.
    weak var playDelegate: MPVPlayerDelegate?
    var multipartPlayback: PlexMultipartPlayback?
    private var nextEditionOrigin = 0.0

    private var item: AVPlayerItem?
    /// Monotonic exact-item ownership. Logical retries may intentionally reuse a load token, so queued
    /// delivery must also prove that the AVPlayerItem generation that emitted the event is still mounted.
    private var itemGeneration: UInt64 = 0
    /// The chrome captures this value when it starts a surface-stall observation and passes it back to
    /// `recoverFreshItemForProvenSurfaceStall`. A source switch or item replacement changes the value, so an
    /// old watchdog callback is unable to touch the newer item.
    var currentItemGeneration: UInt64 { itemGeneration }
    private(set) var activeLoadToken: PlayerLoadToken?
    private var contributionLoad: SubtitlePoolClient.ContributionLoad?
    private var contributionItemGeneration: UInt64?

    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? {
        guard !fatalErrorEmitted, !terminalLatch.hasEmitted,
              activeLoadToken == token, let item, player.currentItem === item,
              contributionItemGeneration == itemGeneration,
              let original = contributionLoad, original.token == token, original.isCurrent else { return nil }
        return original
    }

    private func retireSubtitleContributionLoad() {
        contributionLoad?.retire()
        contributionLoad = nil; contributionItemGeneration = nil
    }

    private func advanceContributionItemGeneration() {
        resetPictureInPictureController(for: .itemReplacement(
            isActive: pipState.isActive || pipController?.isPictureInPictureActive == true,
            isTransitioning: pipState.isTransitioning))
        retireSubtitleContributionLoad()
        #if os(iOS)
        setPictureZoom(1)
        zoomLegibleGeneration = nil
        #endif
        itemGeneration &+= 1
    }

    private func replaceContributionPlayerItem(with replacement: AVPlayerItem?) {
        #if os(tvOS)
        displayHold.invalidate()
        #endif
        retireSubtitleContributionLoad()
        player.replaceCurrentItem(with: replacement)
    }

    private func publishSubtitleContributionLoad(for token: PlayerLoadToken) {
        guard !fatalErrorEmitted, !terminalLatch.hasEmitted,
              activeLoadToken == token, let item, player.currentItem === item else { return }
        retireSubtitleContributionLoad()
        contributionLoad = .init(token: token)
        contributionItemGeneration = itemGeneration
    }

    /// Called only after the branch's existing owned recovery/defer decisions accept a terminal.
    /// No callback or await occurs between latch admission and irrevocable sharing retirement.
    private func claimTerminalAndRetireContribution(generation: UInt64) -> Bool {
        guard generation == itemGeneration,
              terminalLatch.claim(generation: generation) else { return false }
        retireSubtitleContributionLoad()
        return true
    }
    /// Newest-wins ownership for asynchronous local-HLS seeks. A later scrub/D-pad input invalidates every
    /// older task and completion callback, even when they target the same AVPlayerItem generation.
    private var seekRequestGeneration: UInt64 = 0
    private var preparedSeekTask: Task<Void, Never>?
    private var seekCompletionTimeoutTask: Task<Void, Never>?
    private var seekDestination = AVPlayerRecoverySettlementPolicy.SeekDestination()
    private var seekDestinationOwnership: AVPlayerRecoverySettlementPolicy.Ownership {
        .init(generation: itemGeneration, mountIdentity: playbackMountIdentity, revision: seekRequestGeneration)
    }
    /// A recovery-position seek shares the normal seek request epoch and HLS admission transaction. This
    /// ticket records only the recovery origin so a later viewer seek can retire it before AVFoundation calls
    /// its completion handler.
    private var recoverySeekSettlement = AVPlayerRecoverySettlementPolicy.RecoverySeekSettlement()
    private weak var registeredSeekServer: VortXRemuxHLSServer?
    private var registeredSeekRequestID: UInt64?
    private var nativePreflightState = AppleAVStartWatchdogPolicy.NativePreflightState()
    var nativeStartupPhase: AppleAVStartWatchdogPolicy.NativePreflightState.Phase {
        nativePreflightState.currentPhase(
            generation: itemGeneration,
            terminal: fatalErrorEmitted || terminalLatch.hasEmitted)
    }
    #if os(tvOS)
    /// Current native-DV preflight. A new load/stop cancels it, and its completion must also match both the
    /// logical load token and exact item generation before it may switch the display or attach anything.
    private var nativePreAttachTask: Task<Void, Never>?
    private var nativePreAttachDeadlineTask: Task<Void, Never>?
    /// The exact object loaded from `AVAsset.preferredDisplayCriteria`. Ready-to-play may reapply this same
    /// Apple-owned object if the window's display manager was replaced; it never constructs a second criterion.
    private var nativeDisplayCriteria: AVDisplayCriteria?
    #endif
    private var isReady = false
    private var didStart = false
    /// One fatal `endFileError` per loaded item. The item's `.failed` KVO and the failed-to-play-to-end
    /// notification can BOTH fire for one failure; a duplicate event lands after the chrome has already
    /// demoted to libmpv and used to punch through into its retry/error path (the DV "error screen").
    private var fatalErrorEmitted = false
    /// EOF and error share one exact-item terminal edge. Unlike `fatalErrorEmitted`, this also suppresses a
    /// later failure after EOF and resets only when `itemGeneration` advances.
    private var terminalLatch = VortXPlaybackTerminalLatch()
    /// A true terminal receipt captured while the viewer is paused. Its exact item generation prevents a
    /// replacement item from replaying the previous item's completion when the viewer presses Play.
    private var deferredTerminal = VortXPlaybackEndNotificationPolicy.DeferredTerminal()
    private var seekEndBoundary = VortXPlaybackEndNotificationPolicy.SeekBoundary()
    /// Exact ownership and producer snapshot taken when AVPlayer reports a recoverable local-HLS event. A
    /// paused viewer resumes the same bounded observation on Play, rather than receiving a background autoplay
    /// or borrowing an unrelated surface-watchdog sample.
    private struct EventOwnedRecoveryReceipt {
        let loadToken: PlayerLoadToken
        let generation: UInt64
        let mountIdentity: UInt64
        let seekRequestID: UInt64
        let progress: VortXMKVRemuxStream.MountProgress
    }
    private struct DeferredEventOwnedRecovery {
        let receipt: EventOwnedRecoveryReceipt
        let terminal: VortXPlaybackEndNotificationPolicy.Terminal
        let reason: String
        let claimsPublishedTailRetry: Bool
    }
    private var deferredEventOwnedRecovery: DeferredEventOwnedRecovery?
    /// A growing playlist left static by a lead-parked producer while paused; AVFoundation expires it
    /// (CoreMedia -12888) even though the mount is healthy. Shared by the deferral and the Play resume.
    private static let pausedExpiryRecoveryReason = "paused failed-to-end on healthy published tail"
    /// A CoreMedia consumer failure or a growing-playlist item-end owns one short event-local corroboration
    /// task. Its item/token/generation/mount fences make cancellation and a later source switch harmless.
    private var eventOwnedRecoveryTask: Task<Void, Never>?
    /// One-shot per mount for an explicit HDR-only recovery item. The initial DV item has exactly one video
    /// variant, so AVPlayer cannot jump into a stripped-DV representation inside the same adaptive set. An exact
    /// CoreMedia -12927 rejection on a healthy, base-layer-compatible mount gets one fresh item at
    /// `/master-hdr.m3u8`; a second failure demotes normally.
    private var hdrFallbackRetried = false
    /// True only while the current item is the explicit HDR-only recovery item.
    private var usingHDRFallbackItem = false
    /// A fresh item must prove sustained playback before a separate published-tail failure can retry again.
    private var publishedTailRecoveryBudget = VortXPublishedTailRecoveryBudget()
    /// One identity for each source/remux mount. HDR recovery advances the item generation while deliberately
    /// keeping this identity; a source-audio remount or hosted-to-local recovery advances both.
    private var playbackMountIdentity: UInt64 = 0
    /// Mount-scoped proof survives same-mount item replacement, unlike the per-item startup watchdog latch.
    private var mountDVPictureProof = DVPlaybackPolicy.MountDVPictureProof()
    /// The exact loopback HLS master published by the current local remux mount. A CoreMedia -1008 callback
    /// may replace an item only when it still points at this URL; it must never turn a stale item failure into
    /// a same-token `loadFile` remount.
    private var localRemuxPlaylistURL: URL?
    /// The only remount-spanning snapshot. Audio replacement, HDR recovery and host loss update and rebind this
    /// same value until the replacement item becomes ready.  It owns position restoration only; media
    /// selection then moves into `pendingMediaSelectionIntent` so an unavailable AVAsset group cannot hold
    /// transport or a remux-seek transaction hostage.
    private var pendingPlaybackIntent: PlaybackIntentPolicy.Intent?
    private var replacementReadyDeadlineTask: Task<Void, Never>?

    /// Only the currently bound replacement may pin the old source clock or reuse a mount's ready edge.
    private var pendingReplacementSourceSeconds: Double? {
        guard let intent = pendingPlaybackIntent, !intent.consumed,
              intent.ownerGeneration == itemGeneration,
              intent.mountIdentity == playbackMountIdentity else { return nil }
        return intent.sourceSeconds
    }

    private var recoveryPinnedSourceSeconds: Double? {
        pendingReplacementSourceSeconds ?? recoverySeekSettlement.target(ownership: seekDestinationOwnership)
    }
    /// Selection-only continuation of a consumed playback intent.  It is deliberately writable while the
    /// asset's media-selection groups are loading, but it never owns a seek or defers play/pause.
    private var pendingMediaSelectionIntent: PlaybackIntentPolicy.Intent?
    /// A hosted status poll may lag the init-surgery publication that makes HDR recovery possible. Exactly one
    /// bounded refresh owns that uncertainty for the current failed item; duplicate KVO and notification
    /// callbacks observe this task and wait for its single retry or fatal completion.
    private var hdrFallbackCapabilityRefreshTask: Task<Void, Never>?
    /// #147 reactive net, one-shot: a RAW (non-remux) mount that failed container-unsupported ("Cannot Open" -
    /// AVFoundation has no Matroska demuxer) gets ONE retry through the PLAIN remux lane before the libmpv
    /// demote (which would lose Picture in Picture). Loop-safe even though loadFile resets it: the retry
    /// mounts the remux, and the retry gate refuses any remux-mounted failure (`!isRemuxMounted`), so a failed
    /// retry demotes normally.
    private var plainRemuxRetried = false
    // One same-engine reload is available only after a CoreMedia consumer failure has an event-owned bounded
    // corroboration. A merely healthy mount is not that proof.
    private var coreMediaReloadRetried = false
    /// Forces the next loadFile onto the PLAIN remux lane (#147), bypassing the router's explicit-Matroska
    /// candidacy (the reactive retry has already proven raw AVPlayer cannot demux the bytes). Consumed (reset
    /// to false) inside loadFile; set only by the container-unsupported retry in handleStatus.
    private var forcePlainRemux = false
    // AUDIO-OVER-BLACK watchdog state (#76 residual, native DV lane only; see checkAudioOverBlackWatchdog).
    // `videoFrameEverProduced` latches TRUE on the first observed video frame and permanently disarms the
    // watchdog for this item, so it can never fire on a session that ever showed a picture. `audioOverBlackSince`
    // anchors the sustained no-picture window (0 = not currently counting); `audioOverBlackFired` makes the
    // demote one-shot per item, alongside the fatalErrorEmitted latch it shares with the other fatal paths.
    private var videoFrameEverProduced = false
    /// Exact origin for the current item's forward-buffer and stall-wait policy.
    private var forwardBufferMount: VortXRemuxForwardBufferPolicy.Mount {
        if remuxRemoteMount != nil { return .remoteRemux }
        if remuxHLSServer != nil || remuxLoader != nil { return .localRemux }
        return .direct
    }
    /// Render proof for the chrome's first-frame commit. AVPlayer can hold its clock at exactly zero while its
    /// layer already displays the first decoded frame, so a positive time position cannot be the sole owner of
    /// timer cancellation or episode-identity publication.
    var hasProducedPlayableVideoFrame: Bool {
        let seconds = item?.currentTime().seconds ?? 0
        return latchPlayableVideoFrame(atClock: seconds.isFinite ? seconds : 0)
    }

    private var nativeStartupClock = ApplePlaybackStartPolicy.NativeClockProgress()
    private var pictureProbe: PlaybackPictureProbe?
    var playbackStartEvidence: ApplePlaybackStartPolicy.AVPlayerEvidence {
        .init(requiresVideoFrame: contentIsDolbyVision || isRemuxMounted,
              renderedVideoFrame: hasProducedPlayableVideoFrame,
              settledNativeClockAdvanced: nativeStartupClock.hasAdvanced(generation: itemGeneration),
              positionSettled: recoveryPinnedSourceSeconds == nil && !seekEndBoundary.isPending
                  && !nativeStartupClock.isSeekPending(generation: itemGeneration),
              outputObscured: player.isOutputObscuredDueToInsufficientExternalProtection)
    }

    /// Diag-6 coupling ownership state, keyed by `itemGeneration` (branch review finding 2). The first frame
    /// can render before the server has its 10 s bitrate sample and before `signaling.bandwidth` is parsed,
    /// so the coupling RETRIES on the periodic observer instead of latching once; a replaced item resets the
    /// schedule because the stored generation no longer matches.
    private var forwardBufferCouplingState = VortXRemuxForwardBufferCoupling.AttemptState()
    /// Monotonic first-frame receipt for the exact item generation. The coupling policy samples in real elapsed
    /// time, not periodic-observer callbacks: the 0.25 s observer may run four times a second without spending
    /// its two-second evidence cadence. A replacement clears this receipt before its new item can publish.
    private var forwardBufferCouplingFirstFrameUptime: (generation: UInt64, uptime: TimeInterval)?

    /// Applies (or retries) the producer-budget coupling for the CURRENT local-remux item. Only meaningful
    /// after the first frame: before it, the item must keep the proven-startable startup floor.
    private func applyForwardBufferCouplingIfDue() {
        guard videoFrameEverProduced,
              isRemuxMounted,
              forwardBufferMount == .localRemux,
              let server = remuxHLSServer,
              let firstFrame = forwardBufferCouplingFirstFrameUptime,
              firstFrame.generation == itemGeneration else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - firstFrame.uptime
        guard elapsed.isFinite, elapsed >= 0,
              VortXRemuxForwardBufferCoupling.isAttemptDue(
                  state: forwardBufferCouplingState,
                  currentGeneration: itemGeneration,
                  elapsedSinceFirstFrame: elapsed) else { return }
        let decision = VortXRemuxForwardBufferCoupling.nextCouplingAttempt(
            state: forwardBufferCouplingState,
            currentGeneration: itemGeneration,
            elapsedSinceFirstFrame: elapsed,
            observedBitsPerSecond: server.observedSourceBitsPerSecond(),
            indicatedBitsPerSecond: (server.signaling?.bandwidth).map(Double.init),
            aheadByteBudget: VortXRemuxProducerLeadPolicy.maximumAheadBytes,
            baseDuration: VortXRemuxForwardBufferPolicy.preferredDuration(
                mount: .localRemux,
                hasProducedFirstFrame: true))
        forwardBufferCouplingState = decision.state
        if let appliedDuration = decision.applyDuration {
            if item?.preferredForwardBufferDuration != appliedDuration {
                item?.preferredForwardBufferDuration = appliedDuration
            }
            let phase = decision.finished ? "coupled" : "fallback"
            DiagnosticsLog.log(
                "dv",
                "forward-buffer \(phase) to producer byte budget seconds=\(String(format: "%.1f", appliedDuration)) bps=\(decision.state.bestBitsPerSecond.map { Int($0.rounded()) }.map(String.init) ?? "unknown") budget=\(VortXRemuxProducerLeadPolicy.maximumAheadBytes) generation=\(itemGeneration)")
        }
        guard decision.finished else { return }
        if decision.applyDuration == nil {
            DiagnosticsLog.log(
                "dv",
                "forward-buffer coupling gave up without an estimate after \(decision.state.attemptsUsed) attempts base=\(String(format: "%.1f", VortXRemuxForwardBufferPolicy.steadyStateSeconds))s generation=\(itemGeneration)")
        }
    }

    private func latchPlayableVideoFrame(atClock seconds: Double) -> Bool {
        if videoFrameEverProduced { return true }
        guard hasProducedPicture(atClock: seconds) else { return false }
        videoFrameEverProduced = true
        if let item, player.currentItem === item,
           VortXRemuxForwardBufferPolicy.enableWaitingAfterFirstFrame(
               mount: forwardBufferMount, live: lastLoadLive, url: lastLoadURL) {
            player.automaticallyWaitsToMinimizeStalling = true
        }
        mountDVPictureProof.notePicture(
            mountIdentity: playbackMountIdentity,
            itemGeneration: itemGeneration,
            isPrimaryDVItem: contentIsDolbyVision && isRemuxMounted && !usingHDRFallbackItem,
            pictureProduced: true)
        forwardBufferCouplingFirstFrameUptime = (
            generation: itemGeneration,
            uptime: ProcessInfo.processInfo.systemUptime
        )
        if isRemuxMounted {
            applyForwardBufferCouplingIfDue()
        }
        if let server = remuxHLSServer {
            // Report the EFFECTIVE duration: the diag-6 coupling may have lowered it under the 30 s cap.
            let effectiveSeconds = Int((item?.preferredForwardBufferDuration
                ?? VortXRemuxForwardBufferPolicy.steadyStateSeconds).rounded())
            DiagnosticsLog.log(
                "dv",
                "startup phase=first-video-frame elapsedMs=\(server.startupElapsedMilliseconds) "
                    + "forwardBufferSeconds=\(effectiveSeconds)")
        } else if remuxRemoteMount != nil {
            DiagnosticsLog.log(
                "engine",
                "startup phase=first-video-frame forwardBufferSeconds="
                    + "\(Int(VortXRemuxForwardBufferPolicy.steadyStateSeconds))")
        }
        return true
    }
    /// Pin the one-variant DV item only after AVFoundation has produced a real picture. This avoids a
    /// pre-decode hint changing route selection while preventing any later throughput heuristic from moving
    /// away from the proven variant.
    private var preferredPeakBitRatePinned = false
    private var audioOverBlackSince: TimeInterval = 0
    private var audioOverBlackFired = false
    /// Progress-proven AVPlayer stall episode for the CURRENT item (root-cause report section 2). Advanced by
    /// the `timeControlStatus` KVO (start on the idle -> waiting edge, reason changes update it silently) and
    /// by the periodic time observer (end, only once the media clock proves forward progress). Reset alongside
    /// the other item-scoped latches in `loadFile`.
    private var stallEpisode = AVPlayerStallEpisodeState()
    private var bufferedWait = AVPlayerBufferedWait()
    /// Last producer sample used by the engine-owned mid-play recovery contract. It is deliberately item
    /// generation scoped: a previous title's byte or playlist movement must never suppress recovery here.
    private var lastMidPlaybackRecoveryProgress: VortXMKVRemuxStream.MountProgress?
    private var midPlaybackRecoveryProgressGeneration: UInt64?
    private var midPlaybackRecoveryBudget = AVPlayerMidPlaybackRecoveryPolicy.RecoveryBudget()
    private var midPlaybackHardStallTimer = AVPlayerMidPlaybackRecoveryPolicy.HardStallTimer()
    /// Unlike `midPlaybackHardStallTimer`, this timer follows the frozen AVPlayer clock even while the producer
    /// advances. That distinction detects the diag9 consumer wedge without mistaking source starvation for it.
    private var midPlaybackSurfaceStallTimer = AVPlayerMidPlaybackRecoveryPolicy.HardStallTimer()
    /// Sustained window of advancing playback clock with ZERO video frames before demoting. Long enough to
    /// clear a slow first-frame on a healthy native DV start (normally sub-second once timePos ticks), short
    /// enough that black-with-Atmos flips to a working picture on libmpv in well under ten seconds.
    private let audioOverBlackWindowSeconds: TimeInterval = 8
    private var pendingSeek: Double?
    private var requestedRate: Float = 1
    /// User transport intent, independent of AVPlayer's transient status during item failure and replacement.
    /// A recovery item must not turn a deliberate pause into autoplay.
    private var playbackRequested = true
    #if os(tvOS)
    private let displayHold = TVDisplayPlaybackHold()
    #endif
    private var timeObserver: Any?
    /// SECOND periodic observer, delivered OFF the main queue, whose only job is the DV/remux playhead receipt.
    /// The receipt is the single input that lets the local HLS server slide its published window and reclaim
    /// spool bytes; while it is missing the window PINS and the remux producer parks on the spool ceiling
    /// (VortXRemuxHLSServer.swift:1206-1209), which drains AVPlayer's buffer and stalls playback. Delivering it
    /// on .main made any main-actor stall (a settings-sync burst, a heavy SwiftUI re-render) able to cause that,
    /// so it now rides a dedicated serial queue and is immune to main-thread pressure. Torn down in lockstep
    /// with `timeObserver`.
    private var playheadObserver: Any?
    private let playheadQueue = DispatchQueue(label: "vortx.dvremux.playhead")
    /// Throttle marks for the two EXPENSIVE per-tick side effects, mirroring the libmpv path
    /// (MPVMetalViewController.swift lastTimePosEmit / lastCacheTimeEmit). The periodic observer still
    /// fires at 0.25s, but the probe write (NSLock) and the loadedTimeRanges scan are gated behind the same
    /// PerformanceMode-scaled interval so a constrained device gets the same relief the libmpv path already has.
    /// Confined to the main actor (only read/written inside the observer's MainActor.assumeIsolated block).
    private var lastProbeEmit: TimeInterval = 0
    private var lastCacheEmit: TimeInterval = 0
    /// Local stream truth can change after the initial AVMediaSelection load, while remote truth arrives through
    /// the host's status poll. This wall-clock task keeps propagation bounded even while playback is paused.
    private static let remuxSubtitleInventoryRefreshInterval: Duration = .milliseconds(500)
    private var remuxSubtitleInventoryRefreshTask: Task<Void, Never>?
    private var observations: [NSKeyValueObservation] = []
    private var movieRouteObservation: AnyCancellable?
    private var pipController: AVPictureInPictureController?
    private var pipDelegate: AVPlayerPiPDelegateBridge?
    private var pipObservations: [NSKeyValueObservation] = []
    private var pipState = AVPlayerPictureInPictureState()
    /// Published from the current AVPictureInPictureController only. The PlayerScreen child view observes the
    /// engine so the button appears/disappears and changes glyph after AVKit settles, including a failed start.
    @Published private(set) var isPictureInPicturePossible = false
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var pictureInPictureTransition: AVPlayerPictureInPictureState.Transition? = nil
    var isPictureInPictureTransitioning: Bool { pictureInPictureTransition != nil }
    private weak var playerLayer: AVPlayerLayer?
    /// On-demand video frame tap for trickplay (community scrub previews). Pull-model: AVFoundation only
    /// converts a frame when copyPixelBuffer is called (~every 10s), so it adds no steady-state cost. The MPV
    /// engine captures via a Metal blit; AVPlayer previously had NO capture path (captureFrameJPEGData was a
    /// nil stub), so AVPlayer-routed titles (Dolby Vision / HLS on Auto) generated zero trickplay frames.
    /// Native tvOS DV starts with the layer alone. The first preview request can add a wide-colour
    /// output after presentation settles, leaving colour conversion to the JPEG renderer.
    private var videoOutput: AVPlayerItemVideoOutput?
    private lazy var captureContext = CIContext(options: nil)
    private var keyframeCaptureInFlight = false
    private(set) var videoSizeMode = UserDefaults.standard.string(forKey: "stremiox.videoSize") ?? "original"
    // Cached AVMediaSelection groups + their MPVTrack views (loaded async once the item is ready). The
    // MPVTrack.id is the option's index in the group; mpv's -1 = off (deselect the group).
    private var audioGroup: AVMediaSelectionGroup?
    private var subGroup: AVMediaSelectionGroup?
    private var audioCaptionSnapshot: AVAudioCaptionSnapshot?
    private var audioTracks: [MPVTrack] = []
    private weak var badgeMetadataItem: AVPlayerItem?
    private var badgeMetadataSelection: AVMediaSelectionOption?
    private var badgeMetadataTask: Task<Void, Never>?
    private var badgeMetadataAttempted = false
    private var badgeMetadataRevision: UInt64 = 0
    private var badgeVideoRange: PlaybackMetadataFacts.DynamicRange = .unknown
    private var badgeNativeAudioChannels = 0
    private var infoFormat = AVPlaybackInfo.Format()
    private var infoNativeProfile: Int?
    private var subTracks: [MPVTrack] = []
    /// Source-container audio identities published by the active remux. Unlike AVMediaSelection options these
    /// IDs survive replacement mounts and include every deliverable track without spawning parallel muxers.
    private var remuxSourceAudioTracks: [VortXEngineProtocol.AudioTrack] = []
    private var selectedRemuxAudioSourceIndex: Int?
    /// Main-actor snapshot taken once for a fresh logical load and retained across same-token fallbacks or
    /// explicit source remounts. Optional storage distinguishes startup before any load from an explicit
    /// current-client empty preference chain.
    private var remuxPreferredAudioLanguages: [String]?
    private var remuxAudioRejectTerms: [String]?
    /// Stable source subtitle identities. Text rows map to HLS rendition indices; bitmap rows stay visible
    /// with an unavailable reason instead of silently disappearing.
    private var remuxSourceSubtitleTracks: [VortXEngineProtocol.SubtitleTrack] = []
    /// One fresh load may explicitly retain a selected source identity, used when a hosted mount fails over to
    /// the device. The boolean distinguishes "not configured" from a deliberate nil reset.
    private var configuredAudioSourceIndex: Int?
    private var hasConfiguredAudioSourceIndex = false
    /// Generation-owned replacement transaction for a source-audio change. It keeps the previous working
    /// source as a one-shot rollback and remains writable while no AVPlayerItem is mounted.
    private var audioReplacement: RemuxAudioReplacementPolicy.State?
    private var selectionRefreshState = DVPlaybackPolicy.SelectionRefreshState()
    /// Track-list is one atomic topology publication. AVFoundation selection notifications and synchronous
    /// chapter discovery can both arrive while the audible and legible group loads are still suspended.
    /// Publishing either path early lets the chrome consume its one-shot automatic selection on audio-only
    /// rows. The generation becomes publishable only after both group loads and intent restoration finish.
    private var selectionTopologyGeneration: UInt64?
    // External-subtitle rendering (add-on + community-pooled srt/vtt). AVFoundation has no API to side-load or
    // time-shift an external SRT, so VortX owns it: parse the file into cues and draw the active cue in
    // `subtitleOverlay` (a view above the AVPlayerLayer), synced to the player clock, with `setSubDelay` as an
    // offset. `externalSubActive` is true while an external overlay sub is showing; when it is, any AVPlayer-native
    // legible track is deselected to avoid double subtitles.
    private let subtitleRenderer = SubtitleCueRenderer()
    private(set) weak var subtitleOverlay: SubtitleOverlayView?
    private var subtitleViewport = CGSize.zero

    func updateSubtitleViewport(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = SubtitleStyle.isPortrait(subtitleViewport) != SubtitleStyle.isPortrait(size)
        subtitleViewport = size
        if changed { applyEmbeddedSubtitleTextStyle() }
    }
    private var nativeSubtitleOverlayBridge: AVNativeSubtitleOverlayBridge?
    private var externalSubActive = false
    /// Supersedes delayed native-legible settlement reads after a newer subtitle intent or item lifecycle.
    private var subtitleSelectionRevision: UInt64 = 0
    /// New external subtitle requests supersede every earlier fetch, including a later Off/built-in choice on
    /// the same AVPlayerItem.  Item/token ownership alone cannot distinguish those requests.
    private var externalSubtitleRequestRevision: UInt64 = 0
    /// Subtitle intent/timing authority is independent of fetch and native-legible settlement revisions.
    private var subtitleAlignmentGeneration: UInt64 = 0
    /// One original subtitle request owns its guarded bytes, optional raw mount, native deselection
    /// settlement, local reference read and final prepared-presentation publication. Explicit alignment
    /// leaves the current subtitle untouched until a prepared result is accepted.
    @MainActor
    private final class AutomaticSubtitleRequest {
        enum Kind { case automaticSelection, explicitKeepCurrent }
        let kind: Kind
        let generation: UInt64
        let requestRevision: UInt64
        let item: AVPlayerItem
        let load: PlayerLoadToken
        let itemGeneration: UInt64
        let mountIdentity: UInt64
        let owner: PlayerSubtitleAlignmentOwner?
        let permitsUse: @Sendable () -> Bool
        var selectionRevision: UInt64?
        /// True only when the external overlay's AV native-deselection fence settled. The `kind`
        /// distinguishes an ordinary raw selection from an explicit prepared keep-current commit.
        var rawSettled = false
        var nativeCommitStarted = false
        var retirementCause: AVSubtitleRequestRetirementCause?
        var publication: AVKitSubtitleAlignmentPublication?
        init(generation: UInt64, requestRevision: UInt64, item: AVPlayerItem, load: PlayerLoadToken,
             itemGeneration: UInt64, mountIdentity: UInt64, owner: PlayerSubtitleAlignmentOwner?,
             kind: Kind = .automaticSelection,
             permitsUse: @escaping @Sendable () -> Bool = { true }) {
            self.kind = kind
            self.generation = generation; self.requestRevision = requestRevision
            self.item = item; self.load = load; self.itemGeneration = itemGeneration
            self.mountIdentity = mountIdentity; self.owner = owner; self.permitsUse = permitsUse
        }
    }
    private var automaticSubtitleRequest: AutomaticSubtitleRequest?
    private var automaticSubtitleTask: Task<Void, Never>?
    private var alignedSubtitlePresentation: SubtitleReferencePresentation.Prepared?
    private var alignedSubtitleClock = SubtitleReferencePresentation.Clock()
    private var alignedSubtitlePublication: AVKitSubtitleAlignmentPublication?
    private var alignedSubtitleSelection: PlayerAlignedSubtitleSelection?
    /// A loaded external cue file waits here while AVFoundation is still resolving native legible deselection.
    /// Unlike a Boolean, its generation/mount/revision ownership survives the final bounded retry and lets the
    /// matching media-selection notification consume the overlay activation exactly once.
    private var externalSubtitleSettlement = AVPlayerRecoverySettlementPolicy.ExternalSubtitleSettlement()
    /// Label of the loaded external overlay subtitle, so it can be published as a REAL row of `tracks(ofType:
    /// "sub")` instead of being invisible to the chrome. Build 191 field defect: on this engine an add-on /
    /// pooled subtitle rendered over the video while the picker showed "Off" ticked and the row the viewer
    /// tapped vanished from the add-on section (the chrome hides an added row because on libmpv the same
    /// subtitle re-appears in the ordinary track list - a promise this engine never kept). Non-nil exactly
    /// while `externalSubActive` is true, so a load / disable can never leave a phantom row behind.
    private var externalSubLabel: (title: String, lang: String)?
    /// A pending overlay can outlive its automatic request. Keep the exact file's
    /// worker-safe permit with its cues through delayed native deselection.
    private var externalSubtitlePermit: (@Sendable () -> Bool)?
    private(set) var externalLocalSubtitleID: URL?
    // Asset chapter markers, loaded async once the item is ready (empty when the asset carries none).
    private var loadedChapters: [MPVChapter] = []
    // Container frame rate for the subtitle release fingerprint (Gap 8), loaded async at readyToPlay from the
    // video track's nominalFrameRate. 0 until resolved / for HLS (no AVAssetTrack objects); the fingerprint
    // tolerates 0 and rebuilds. Read synchronously by containerFrameRate(); the async load avoids the
    // deprecated synchronous AVAssetTrack.nominalFrameRate accessor.
    private var containerFPS: Double = 0
    // DV-for-MKV streaming remux (Phase 1). When non-nil, this session is playing an MKV that was remuxed
    // in-process to fragmented MP4 and served to AVPlayer over the `vortxremux://` scheme. Held for the whole
    // session so its resource-loader delegate + remux thread stay alive; torn down in stop()/loadFile().
    // LEGACY delivery: kept compiled as the rollback path behind VortXRemuxHLSServer.deliveryEnabled.
    private var remuxLoader: VortXRemuxResourceLoader?
    // DV-for-MKV streaming remux, LOCAL HLS delivery (b166, the default). The same remux stream, indexed
    // into init + media segments and served to AVPlayer as vanilla HLS from 127.0.0.1, which is the one
    // delivery AVFoundation supports for a growing fMP4 (the progressive loader path above never framed on
    // device). Held for the whole session; torn down in stop()/loadFile().
    private var remuxHLSServer: VortXRemuxHLSServer?
    private var coldLocalRemuxPreparation: AVPlayerColdRemuxPreparation?
    private var coldLocalRemuxMountTask: Task<Void, Never>?
    private struct ConfiguredPreparedRemux {
        let handle: VortXPreparedRemuxHandle
        let ownerIdentity: VortXPreparedRemuxOwnerIdentity
    }
    // Configured immediately before loadFile and consumed even on rejection.
    var nextVideoRemuxInput: NextVideoInput?
    /// Supplied by this surface for one proposed load only. An unrelated load cannot inherit it.
    var nextAudioLanguages: [String]?
    private var mountedNextVideo: NextVideoInput?

    /// Set by the presenting surface before the first load and retained across item replacements.
    var localPlaybackOnly = false

    /// Check the physical asset too. A playlist produced locally or by a paired
    /// host is private even if the original movie had a public address.
    private func permitsAirPlayVideo(for item: AVPlayerItem) -> Bool {
        guard !localPlaybackOnly else { return false }
        guard let source = lastLoadURL, let asset = item.asset as? AVURLAsset,
              asset.url == source, multipartPlayback == nil,
              nativeMediaAdmission == nil else { return false }
        return AirPlayVideoPolicy.permits(source, headers: lastLoadHeaders)
    }

    func canPrepareBufferedAirPlayVideo(_ source: URL, owner: PlayerLoadToken) -> Bool {
        guard !localPlaybackOnly else { return false }
        guard let item, let asset = item.asset as? AVURLAsset,
              let mountedNextVideo, !isRemuxMounted, didStart, !fatalErrorEmitted, !terminalLatch.hasEmitted,
              owns(item, loadToken: owner), lastLoadURL == source, nativeMediaAdmission == nil,
              multipartPlayback == nil, !pipState.isActive, !pipState.isTransitioning,
              mountedNextVideo.ownsDirectMovie(source: source, transport: asset.url) else { return false }
        return AirPlayVideoPolicy.permits(source, headers: lastLoadHeaders)
    }

    /// The viewer explicitly asked to prepare video. Reuse the same-token
    /// recovery path so pause, track choices and pending seeks survive.
    func prepareBufferedAirPlayVideo(_ source: URL, owner: PlayerLoadToken) -> Bool {
        guard canPrepareBufferedAirPlayVideo(source, owner: owner) else { return false }
        return loadFile(source, headers: lastLoadHeaders, live: lastLoadLive,
                        audioSidecar: nil, reusing: owner) == owner
    }

    var canMountBufferedVideo: Bool {
        guard !player.isExternalPlaybackActive, case .onDevice = VortXExternalEngine.shared.mountPlan else {
            return false
        }
        return VortXRemuxHLSServer.deliveryEnabled
    }

    func acceptsBufferedVideo(_ source: URL, stream: CoreStream) -> Bool {
        if StreamRanking.isDolbyVision(StreamRanking.signature(stream)) {
            return canMountBufferedDVRemux(source)
        }
        return PlayerEngineRouter.shouldPlainRemux(url: source) ? canMountBufferedVideo : canMountDirectMovie(source)
    }

    // The normal remuxer may probe extensionless links. Speculative reads are limited to explicit MKVs.
    private func canMountBufferedDVRemux(_ source: URL) -> Bool {
        source.scheme?.lowercased() == "https" && source.pathExtension.lowercased() == "mkv"
            && canMountBufferedVideo && !DirectMovieOutput.airPlayActive
            && PlayerEngineRouter.shouldDVRemux(url: source)
            && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                  default: PreparedTransportPolicy.bakedDefault)
    }

    private func canMountDirectMovie(_ source: URL) -> Bool {
        source.scheme?.lowercased() == "https" && source.pathExtension.lowercased() == "mp4"
            && !pipState.isActive && !pipState.isTransitioning && pipController?.isPictureInPictureActive != true
            && canMountBufferedVideo && !DirectMovieOutput.airPlayActive
    }

    // A receiver cannot fetch a loopback URL. Switch only on a real route
    // change, never just because the picker opened. The same-token recovery
    // path carries position, pending seek, pause, rate and track selections.
    private func reconcileMovieOutput(_ observedItem: AVPlayerItem, loadToken: PlayerLoadToken) {
        guard let mountedNextVideo, !isRemuxMounted, didStart, !fatalErrorEmitted, !terminalLatch.hasEmitted,
              owns(observedItem, loadToken: loadToken), nativeMediaAdmission?() != false,
              let original = lastLoadURL, let asset = observedItem.asset as? AVURLAsset,
              mountedNextVideo.ownsDirectMovie(source: original, transport: asset.url),
              DirectMovieOutput.airPlayActive else { return }
        _ = loadFile(original, headers: lastLoadHeaders, live: lastLoadLive, audioSidecar: nil, reusing: loadToken)
    }

    /// One transport-only next load candidate. The caller must configure the exact owner immediately before
    /// issuing that load. `loadFile` consumes this slot even on rejection, so it cannot leak into a later title.
    private var configuredPreparedRemux: ConfiguredPreparedRemux?
    /// EXTERNAL ENGINE MODE: the same remux, produced on ANOTHER machine and mounted over the LAN.
    ///
    /// A separate optional rather than a protocol over the local server, deliberately. The local type is at the
    /// centre of a lane that took two field regressions to stabilise, and the engine already reads its mount
    /// through a two-lane `??` chain (`remuxHLSServer?.x ?? remuxLoader?.x`) for the legacy delivery. Extending
    /// that chain by one arm leaves every existing local expression untouched and makes default-off provably
    /// byte-identical: with external mode off this is always nil and every `??` short-circuits before reaching
    /// it. A protocol refactor would have touched the local path at ten sites to buy nothing a user can see.
    private var remuxRemoteMount: VortXRemoteRemuxMount?
    /// Generations owned by `remuxRemoteMount`. The opening generation identifies the asynchronous mount
    /// request; the item generation advances when the same mount receives its one HDR recovery item.
    private var remuxRemoteOpeningGeneration: UInt64?
    private var remuxRemoteItemGeneration: UInt64?
    /// One-shot: forces the NEXT loadFile to skip external engine mode and mount on-device. Consumed inside
    /// loadFile, just like `forcePlainRemux`. Set when a host refuses or dies, so the retry
    /// takes the ordinary local lane instead of asking the same dead host again.
    private var bypassExternalEngine = false
    /// The in-flight external mount preflight, cancelled by the next load exactly as `nativePreAttachTask` is.
    private var externalMountTask: Task<Void, Never>?
    /// A pending remote open can already have caused the host to construct a producer before its response
    /// reaches us. Its terminal relay is owned immediately and joins AV→MPV teardown just like an attached
    /// remote mount; cancellation alone is not a physical-release receipt.
    private var externalMountTerminalRelay: VortXRemuxProducerTerminalRelay?
    /// One-shot resume request configured by the chrome before `loadFile`. `currentLoadResumeOrigin` retains
    /// the request only for same-token internal remounts (plain-remux and hvc1 repair); a new logical load with
    /// no configuration resets it to zero. `remuxTimelineOrigin` is the achieved base-video timestamp reported
    /// by the mounted stream and is the sole offset used for source-clock/player-clock conversion.
    private var resumeConfiguration = RemuxResumeConfiguration()
    private var currentLoadResumeOrigin: Double = 0
    private var remuxTimelineOrigin: Double = 0
    /// A user seek outside the current forward-only item is fulfilled by opening a new remux at that source
    /// second. The target remains set until the replacement publishes and restores its playback intent, so a
    /// failed replacement still exposes the requested source position to the chrome's libmpv fallback.
    private var remuxSeekRemountTarget: Double?
    // Keep the identity of a replacement until its owned seek settles. Ready clears the
    // pending mount before admission, which must not recursively start that same mount.
    private var restoringSeekMountTarget: Double?
    private var retriedMountedLanding = false
    /// Whether the forward-only remux is mounted for the CURRENT item (either delivery). A mounted origin can
    /// begin part-way through the source, but later seeks remain bounded to the bytes produced from that point.
    var isRemuxMounted: Bool { remuxLoader != nil || remuxHLSServer != nil || remuxRemoteMount != nil }

    /// Authoritative startup state for the exact current item. The chrome re-reads this every watchdog poll so
    /// an engine-internal same-token retry can become pending after the surface initially routed direct.
    private var pendingRemuxGeneration: UInt64?
    var remuxStartupSignal: AVPlayerRemuxStartupSignal {
        AVPlayerRemuxStartupSignal(
            itemGeneration: itemGeneration,
            pendingGeneration: pendingRemuxGeneration,
            mounted: isRemuxMounted)
    }

    /// Progress counters for the mounted DV remux (either delivery), or nil when no remux is mounted. The
    /// chrome's PROGRESS-AWARE start watchdog polls this ~1 Hz to tell a slow-but-alive 4K source (counters
    /// still moving -> extend the start window) from a TRUE stall (nothing moved for the whole stall window
    /// -> demote to libmpv). Cheap: two lock hops per read, no allocation beyond the tiny struct.
    var remuxMountProgress: VortXMKVRemuxStream.MountProgress? {
        if let server = remuxHLSServer { return server.mountProgress }
        if let remote = remuxRemoteMount { return remote.mountProgress }
        if let loader = remuxLoader { return loader.mountProgress }
        return nil
    }

    /// Current evidence for a later chrome-owned mid-play watchdog. The chrome supplies only two facts it owns:
    /// that its exact generation is still selected, and that the AVPlayer surface is genuinely frozen. The
    /// engine supplies the rest from the mounted remux, the committed transport intent and the item's published
    /// window. A caller must map `.replaceFreshItem` to `recoverFreshItemForProvenSurfaceStall`, `.terminal` to
    /// its normal terminal path, and every `.retain` to continuing to observe the current item.
    func midPlaybackRecoveryDecision(
        expectedItemGeneration: UInt64,
        surfaceStalled: Bool
    ) -> AVPlayerMidPlaybackRecoveryPolicy.Action {
        let progress = remuxMountProgress
        let hasCurrentOwnership = expectedItemGeneration == itemGeneration
            && item != nil
            && player.currentItem === item
        let previous = midPlaybackRecoveryProgressGeneration == itemGeneration
            ? lastMidPlaybackRecoveryProgress
            : nil
        let producerProgressed = progress.map { current in
            guard let previous else { return false }
            return current.producedBytes > previous.producedBytes
                || (current.inputBytesRead ?? -1) > (previous.inputBytesRead ?? -1)
        } ?? false
        let playlistProgressed = progress.map { current in
            guard let previous else { return false }
            return current.segmentCount > previous.segmentCount
                || (!previous.initPublished && current.initPublished)
                || (!previous.signalingPublished && current.signalingPublished)
        } ?? false
        let terminalProof: AVPlayerMidPlaybackRecoveryPolicy.TerminalProof
        if item?.error != nil || terminalLatch.hasEmitted {
            terminalProof = .itemFailed
        } else if progress?.failed == true {
            terminalProof = .producerFailed
        } else if progress?.ended == true {
            terminalProof = .producerEnded
        } else {
            terminalProof = .none
        }
        let playerSeconds = item?.currentTime().seconds ?? 0
        let window = mountedPlayerWindowBounds
        let publishedAhead = playerSeconds.isFinite ? max(0, window.producedEdge - playerSeconds) : 0
        let finalizedWindowContainsPosition = terminalProof == .producerEnded
            && remuxHLSServer?.isMountHealthy == true && !seekEndBoundary.isPending
            && pendingPlaybackIntent == nil && recoveryPinnedSourceSeconds == nil
            && VortXRemuxItemEndPolicy.canResumeFinalizedWindow(
                position: playerSeconds, servedStart: window.servedStart, producedEdge: window.producedEdge)
        let inputOpenInFlight = progress?.inputOpenInFlight == true
        let hardStallObserved = surfaceStalled
            && !producerProgressed
            && !inputOpenInFlight
            && !playlistProgressed
        _ = midPlaybackHardStallTimer.elapsed(
            generation: itemGeneration,
            hardStallObserved: hardStallObserved,
            now: ProcessInfo.processInfo.systemUptime)
        let surfaceStallElapsed = midPlaybackSurfaceStallTimer.elapsed(
            generation: itemGeneration,
            hardStallObserved: surfaceStalled && !inputOpenInFlight,
            now: ProcessInfo.processInfo.systemUptime)
        let evidence = AVPlayerMidPlaybackRecoveryPolicy.Evidence(
            generation: itemGeneration,
            ownershipMatches: hasCurrentOwnership,
            playbackRequested: playbackRequested,
            isLocalRemux: forwardBufferMount == .localRemux,
            hasPreviousProgressSample: previous != nil,
            producerProgressed: producerProgressed,
            inputOpenInFlight: inputOpenInFlight,
            playlistProgressed: playlistProgressed,
            surfaceStalled: surfaceStalled,
            surfaceStallElapsedSeconds: surfaceStallElapsed,
            publishedAheadSeconds: publishedAhead,
            terminalProof: terminalProof,
            finalizedWindowContainsPosition: finalizedWindowContainsPosition
        )
        lastMidPlaybackRecoveryProgress = progress
        midPlaybackRecoveryProgressGeneration = itemGeneration
        return AVPlayerMidPlaybackRecoveryPolicy.action(
            evidence: evidence,
            replacementAlreadyUsed: midPlaybackRecoveryBudget.replacementUsed
        )
    }

    /// Keep a generation-owned producer baseline while the media clock is healthy. The first watchdog poll
    /// after a visible freeze is therefore an evidence comparison, not an unproven snapshot. If AVFoundation
    /// stops delivering ticks entirely, the watchdog's first poll retains and records a baseline; only a later
    /// unchanged sample can qualify as a proven surface stall.
    private func recordMidPlaybackRecoveryProgressSnapshot() {
        lastMidPlaybackRecoveryProgress = remuxMountProgress
        midPlaybackRecoveryProgressGeneration = itemGeneration
    }

    /// Use the screen's existing watchdog so scrubbing, transitions and lifecycle holds
    /// still own admission. Never seek, change wait policy or open another input here.
    func inspectBufferedWait(expectedItemGeneration: UInt64) -> AVPlayerBufferedWait.Action {
        guard let started = bufferedWait.timer.sinceUptime, itemGeneration == expectedItemGeneration else { return .none }
        guard let item, let token = activeLoadToken, owns(item, loadToken: token),
              nativeMediaAdmission?() != false, videoFrameEverProduced, !lastLoadLive,
              playbackRequested, requestedRate > 0, player.rate == requestedRate,
              isReady, item.status == .readyToPlay, item.error == nil,
              player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              player.reasonForWaitingToPlay == .toMinimizeStalls,
              !player.isExternalPlaybackActive, !player.isOutputObscuredDueToInsufficientExternalProtection,
              !fatalErrorEmitted, !terminalLatch.hasEmitted, eventOwnedRecoveryTask == nil,
              deferredEventOwnedRecovery == nil, pendingPlaybackIntent == nil,
              remuxSeekRemountTarget == nil, replayInterstitials.currentEvent == nil,
              pendingRequestedSourcePositionSeconds == nil, recoveryPinnedSourceSeconds == nil,
              !seekEndBoundary.isPending, !nativeStartupClock.isSeekPending(generation: itemGeneration)
        else {
            bufferedWait.end()
            return .none
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - started >= PlayerMidPlaybackStallPolicy.pollIntervalSeconds else { return .none }
        let position = item.currentTime().seconds
        let ahead = AVPlaybackInfo.bufferAhead(at: position, ranges: item.loadedTimeRanges.map {
            let range = $0.timeRangeValue
            return (range.start.seconds, range.end.seconds)
        }) ?? 0
        let empty = item.isPlaybackBufferEmpty
        var window: ClosedRange<Double>?
        var finalized = false
        if forwardBufferMount == .localRemux, !midPlaybackRecoveryBudget.replacementUsed,
           let server = remuxHLSServer, let progress = remuxMountProgress,
           !progress.inputOpenInFlight, !progress.failed, progress.initPublished,
           server.isMountHealthy {
            finalized = progress.ended
            window = server.publishedPlayerWindowSeconds
        }
        let action = bufferedWait.poll(
            generation: expectedItemGeneration, position: position, now: now, rate: Double(requestedRate),
            loadedAhead: ahead, bufferEmpty: empty, healthyWindow: window, finalized: finalized)
        if action != .none {
            let seconds = String(format: "wait=%.1f position=%.2f loaded=%.2f published=%.2f",
                                 now - started, position, ahead, window.map { $0.upperBound - position } ?? -1)
            DiagnosticsLog.log("avplayer", "buffer wait \(seconds) empty=\(empty) action=\(action.rawValue)")
        }
        switch action {
        case .resume:
            player.playImmediately(atRate: requestedRate)
        case .requestReplacement:
            // Only carry the measured, uninterrupted interval. The existing transaction
            // rechecks ownership, producer state and budget, and restores source time.
            midPlaybackSurfaceStallTimer = bufferedWait.timer
        case .observe, .none:
            break
        }
        return action
    }

    private func resetSurfaceStallEvidence() {
        midPlaybackHardStallTimer.reset()
        midPlaybackSurfaceStallTimer.reset()
    }

    /// Executes the only non-terminal action the engine's mid-play policy can authorize. This is intentionally
    /// separate from the existing published-tail/HDR retry paths: those have their own terminal semantics and
    /// must not be reclassified as a surface stall. A successful same-mount item replacement carries the
    /// current source time, transport intent, DV signaling and semantic media selections through the existing
    /// `retryFreshItemOnHealthyMount` transaction.
    @discardableResult
    func recoverFreshItemForProvenSurfaceStall(
        expectedItemGeneration: UInt64,
        surfaceStalled: Bool
    ) -> AVPlayerMidPlaybackRecoveryPolicy.Action {
        let action = midPlaybackRecoveryDecision(
            expectedItemGeneration: expectedItemGeneration,
            surfaceStalled: surfaceStalled)
        guard action == .replaceFreshItem else { return action }
        let receipt: EventOwnedRecoveryReceipt?
        if let item, let activeLoadToken {
            receipt = makeEventOwnedRecoveryReceipt(for: item, loadToken: activeLoadToken, allowFinalized: true)
        } else {
            receipt = nil
        }
        guard retryFreshItemOnHealthyMount(
            reason: "proven AVPlayer surface stall",
            claimsPublishedTailRetry: false, finalizedReceipt: receipt) else {
            return .retain(.insufficientPublishedTail)
        }
        midPlaybackRecoveryBudget.recordReplacement(for: playbackMountIdentity)
        lastMidPlaybackRecoveryProgress = nil
        midPlaybackRecoveryProgressGeneration = itemGeneration
        resetSurfaceStallEvidence()
        return .replaceFreshItem
    }

    /// One coherent player-clock window for a mounted remux. Local HLS reads both bounds from one server
    /// snapshot so a concurrent playlist slide cannot combine an evicted lower bound with a newer upper bound.
    /// Other deliveries retain their existing AVPlayer range fallback.
    private var mountedPlayerWindowBounds: (servedStart: Double?, producedEdge: Double) {
        // EXTERNAL ENGINE with full-timeline retention: AVPlayer's seekable range now advertises the WHOLE
        // timeline, which is exactly the point (it is what makes a backward seek an ordinary seek instead of a
        // demote), but it therefore can no longer stand in for the PRODUCED edge. The host reports that
        // separately and it is the only trustworthy forward bound here. Converted from source seconds to player
        // seconds through the achieved origin, which is the space this property is read in.
        if let remote = remuxRemoteMount, remote.retainsFullTimeline {
            return (
                avPlayerServedStartPlayerSeconds,
                max(0, remote.producedEdgeSeconds - remuxTimelineOrigin)
            )
        }
        if let localWindow = remuxHLSServer?.publishedPlayerWindowSeconds {
            return (localWindow.lowerBound, localWindow.upperBound)
        }
        guard let item else { return (nil, 0) }
        var start: Double?
        var edge = 0.0
        for value in item.seekableTimeRanges {
            let r = value.timeRangeValue
            let candidate = r.start.seconds
            if candidate.isFinite, candidate >= 0 {
                start = min(start ?? candidate, candidate)
            }
            let end = (r.start + r.duration).seconds
            if end.isFinite { edge = max(edge, end) }
        }
        if edge <= 0 {
            for value in item.loadedTimeRanges {
                let r = value.timeRangeValue
                let end = (r.start + r.duration).seconds
                if end.isFinite { edge = max(edge, end) }
            }
        }
        return (start, edge)
    }

    /// The furthest position the forward-only remux can serve. 0 means unknown and does not clamp.
    var producedEdgeSeconds: Double { mountedPlayerWindowBounds.producedEdge }

    /// Earliest AVPlayer seekable second, used only by a retaining remote mount whose produced edge is reported
    /// separately. Local HLS obtains both bounds atomically from `mountedPlayerWindowBounds`.
    private var avPlayerServedStartPlayerSeconds: Double? {
        guard let item else { return nil }
        var start: Double?
        for value in item.seekableTimeRanges {
            let candidate = value.timeRangeValue.start.seconds
            guard candidate.isFinite, candidate >= 0 else { continue }
            start = min(start ?? candidate, candidate)
        }
        return start
    }

    /// The launch site sets this from the stream's Dolby Vision flag BEFORE loadFile (same plumbing as the
    /// libmpv lane, MPVMetalViewController.contentIsDolbyVision). Used to request the Apple TV's Dolby Vision
    /// display mode BEFORE the AVPlayerItem is attached (Apple Tech Talk 503 ordering) for ALL DV routes:
    /// with only the remux-gated post-ready request, a native DV MP4/MOV/HLS routed here never switched the
    /// panel at all (a raw AVPlayerLayer gets no AVKit auto-switching).
    var contentIsDolbyVision = false
    // Keep the original source and headers across a native sample-entry or profile repair.
    var nextNativeMediaAdmission: (@Sendable () -> Bool)?
    private(set) var nativeMediaAdmission: (@Sendable () -> Bool)?
    private var lastLoadURL: URL?
    private var lastLoadHeaders: [String: String]?
    private var lastLoadLive = false
    /// The same repaired native movie must stay on the corrected transport through a
    /// host-to-device retry, seek or audio change. A new logical request clears this proof.
    private var incompatibleEntryHandled = false
    private var nativeDVFallbackInfo = DVPlaybackPolicy.DolbyVisionFallbackInfo.unknown
    // Dedicated serial queue for the resource-loader delegate callbacks, so the blocking buffer reads never
    // run on the main thread.
    private let remuxLoaderQueue = DispatchQueue(label: "vortx.dvremux.delegate")

    // MARK: Loading + transport

    func invalidateLoadToken() {
        retireSubtitleContributionLoad()
        retireSubtitleAlignment(cause: .successor)
        #if os(iOS)
        setPictureZoom(1)
        #endif
        nextVideoRemuxInput = nil
        if coldLocalRemuxPreparation != nil, remuxHLSServer == nil {
            mountedNextVideo?.retire()
            mountedNextVideo = nil
        }
        replacementReadyDeadlineTask?.cancel()
        replacementReadyDeadlineTask = nil
        cancelColdLocalRemuxPreparation()
        nativePreflightState.retire()
        #if os(tvOS)
        displayHold.invalidate()
        nativePreAttachTask?.cancel()
        nativePreAttachTask = nil
        nativePreAttachDeadlineTask?.cancel()
        nativePreAttachDeadlineTask = nil
        #endif
        activeLoadToken = nil
    }

    /// Retire the prior asynchronous admission without creating a replacement. Pre-ready intent updates,
    /// capability-refresh deferrals, item replacement and teardown all pass through here, so none of them can
    /// leave a server playhead pinned behind an admission that AVPlayer will never receive.
    @discardableResult
    private func supersedeSeekRequest() -> UInt64 {
        // A complete seek can fit between observer ticks. Its landing must seed a new native baseline,
        // never turn the old position -> target jump into first-start proof.
        nativeStartupClock.reset(generation: itemGeneration)
        seekDestination.clear()
        seekEndBoundary.reset()
        seekCompletionTimeoutTask?.cancel()
        seekCompletionTimeoutTask = nil
        preparedSeekTask?.cancel()
        preparedSeekTask = nil
        if let requestID = registeredSeekRequestID,
           let server = registeredSeekServer {
            server.cancelPreparedSeek(requestID: requestID)
            if remuxHLSServer === server { installPlayheadReceiptObserver() }
        }
        registeredSeekServer = nil
        registeredSeekRequestID = nil
        seekRequestGeneration &+= 1
        return seekRequestGeneration
    }

    private func invalidateSeekRequests() {
        recoverySeekSettlement.supersede()
        _ = supersedeSeekRequest()
    }

    /// A seek temporarily excludes ordinary HLS consumption receipts. Bound that exclusion independently
    /// of playback ticks: AVFoundation may still be waiting for data and cannot prove its own liveness.
    /// This is one recovery of an explicit seek, not a mid-play watchdog or a reason to change engines.
    private func armSeekCompletionDeadline(requestID: UInt64, sourceSeconds: Double) {
        guard requestID == seekRequestGeneration else { return }
        seekDestination.record(sourceSeconds: sourceSeconds, ownership: seekDestinationOwnership)
        seekCompletionTimeoutTask?.cancel()
        let seekItem = item
        let generation = itemGeneration
        let loadToken = activeLoadToken
        seekCompletionTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 12_000_000_000)
            } catch { return }
            guard let self, !Task.isCancelled,
                  self.seekRequestGeneration == requestID,
                  self.itemGeneration == generation,
                  self.item === seekItem,
                  self.activeLoadToken == loadToken,
                  self.seekEndBoundary.requestID == requestID else { return }
            self.seekCompletionTimeoutTask = nil
            // Advance ownership before cancelling AVFoundation: its resulting completion is now stale.
            let recoveryRepair = self.recoverySeekSettlement.fail(requestID: requestID)
            self.invalidateSeekRequests()
            seekItem?.cancelPendingSeeks()
            DiagnosticsLog.log("avplayer", "seek completion deadline: aborting owned seek and restoring requested target")
            let repairSourceSeconds = recoveryRepair?.sourceSeconds ?? sourceSeconds
            if self.retryMountedLanding(repairSourceSeconds) { return }
            if !self.remountForSeek(sourceSeconds: repairSourceSeconds), let loadToken {
                // A direct asset cannot use the remux seek replacement. Expose a failure instead of
                // leaving the chrome frozen or manufacturing an EOF that would advance the episode.
                self.emitUnfinishedSeekFailure(sourceSeconds: repairSourceSeconds, loadToken: loadToken)
            }
        }
    }

    /// An interrupted landing on the replacement can be transient. Give the
    /// mounted item one fresh seek transaction without reopening the producer.
    private func retryMountedLanding(_ seconds: Double) -> Bool {
        guard !retriedMountedLanding, isRemuxMounted, item?.status == .readyToPlay,
              nativeMediaAdmission?() != false,
              RemuxResumePolicy.ownsSeekMount(restoringSeekMountTarget, target: seconds) else { return false }
        retriedMountedLanding = true
        DiagnosticsLog.log("avplayer", "retrying interrupted seek on existing mount")
        seek(to: seconds, recoveryTicket: nil)
        return true
    }

    /// Invalidating the failed native request must not discard its destination before the chrome
    /// reads it for fallback. A newer seek retires both this receipt and its queued error delivery.
    private func emitUnfinishedSeekFailure(sourceSeconds: Double, loadToken: PlayerLoadToken) {
        guard loadToken == activeLoadToken else { return }
        seekDestination.record(sourceSeconds: sourceSeconds, ownership: seekDestinationOwnership)
        // Optional sharing fails closed at this owned error; preserve the seek-scoped, nonlatching
        // delivery so a newer seek can still recover without changing playback terminal policy.
        retireSubtitleContributionLoad()
        emit(MPVProperty.endFileError, "The seek did not finish. Please retry this source.",
             loadToken: loadToken, seekRequestID: seekRequestGeneration)
    }

    private func registerSeekAdmission(
        requestID: UInt64,
        server: VortXRemuxHLSServer
    ) -> Bool {
        guard seekRequestGeneration == requestID else { return false }
        server.registerLatestSeekRequest(requestID: requestID)
        registeredSeekServer = server
        registeredSeekRequestID = requestID
        return true
    }

    private func cancelSeekAdmission(
        requestID: UInt64,
        server: VortXRemuxHLSServer
    ) {
        server.cancelPreparedSeek(requestID: requestID)
        guard registeredSeekRequestID == requestID,
              registeredSeekServer === server else { return }
        registeredSeekServer = nil
        registeredSeekRequestID = nil
        if remuxHLSServer === server { installPlayheadReceiptObserver() }
    }

    private func completeSeekAdmission(
        requestID: UInt64,
        server: VortXRemuxHLSServer,
        playerSeconds: Double
    ) {
        server.completePreparedSeek(
            requestID: requestID,
            playerSeconds: playerSeconds
        )
        guard registeredSeekRequestID == requestID,
              registeredSeekServer === server else { return }
        registeredSeekServer = nil
        registeredSeekRequestID = nil
        if remuxHLSServer === server { installPlayheadReceiptObserver() }
    }

    /// Store a sanitized origin for exactly the next logical `loadFile`. This must be called before the load:
    /// initial AVPlayer attachment happens synchronously in `AVPlayerEngineView.makeHostView`, before any
    /// SwiftUI `onAppear` callback can safely retrofit the mount.
    func configureResumeOrigin(seconds: Double) {
        nextEditionOrigin = seconds
        resumeConfiguration.configure(seconds: seconds)
    }

    private func configureAudioSourceForNextLoad(_ sourceIndex: Int?) {
        configuredAudioSourceIndex = sourceIndex
        hasConfiguredAudioSourceIndex = true
    }

    /// Create a transport-only next-episode remux using the same initial audio preference snapshot a fresh
    /// `loadFile` uses. This creates no AVPlayerItem and no visual decoder.
    static func prepareRemuxTransport(
        input: URL,
        headers: [String: String]?,
        mode: VortXPreparedRemuxMode,
        startAtSeconds: Double = 0,
        ownerIdentity: VortXPreparedRemuxOwnerIdentity,
        initialAudioLanguages: [String]? = nil,
        selectedAudioStreamIndex: Int? = nil
    ) async -> VortXPreparedRemuxHandle? {
        guard VortXRemuxHLSServer.deliveryEnabled else { return nil }
        let preferences = TrackPreferences.current.withInitialAudio(initialAudioLanguages)
        let normalized = VortXEngineProtocol.normalizedAudioSelectionPreferences(
            preferredLanguages: preferences.audioLanguages,
            rejectTerms: preferences.rejectTerms)
        return await VortXPreparedRemuxHandle.prepare(
            input: input,
            headers: headers,
            mode: mode,
            startAtSeconds: startAtSeconds,
            ownerIdentity: ownerIdentity,
            selectedAudioStreamIndex: selectedAudioStreamIndex,
            preferredAudioLanguages: normalized?.preferredLanguages,
            audioRejectTerms: normalized?.rejectTerms)
    }

    /// Arm exactly one prepared handle for the next load. A stale owner is rejected at configuration time;
    /// source, headers, mode, origin and audio inputs are checked again inside `loadFile`.
    @discardableResult
    func configurePreparedRemuxForNextLoad(
        _ handle: VortXPreparedRemuxHandle,
        ownerIdentity: VortXPreparedRemuxOwnerIdentity
    ) -> Bool {
        guard handle.identity.owner == ownerIdentity else {
            handle.abandon(reason: "owner-mismatch")
            return false
        }
        configuredPreparedRemux?.handle.abandon(reason: "superseded-before-load")
        configuredPreparedRemux = ConfiguredPreparedRemux(
            handle: handle,
            ownerIdentity: ownerIdentity)
        return true
    }

    func discardPreparedRemuxForNextLoad(reason: String = "caller-discarded") {
        configuredPreparedRemux?.handle.abandon(reason: reason)
        configuredPreparedRemux = nil
    }

    /// Engine-internal audio and seek remounts reuse the accepted source. An
    /// explicit replacement carries its own witness even on a reused loopback URL.
    private func admitNativeLoad(_ url: URL) -> Bool {
        let admission = nextNativeMediaAdmission ?? (lastLoadURL == url ? nativeMediaAdmission : nil)
        nextNativeMediaAdmission = nil
        guard admission?() != false else { return false }
        nativeMediaAdmission = admission
        return true
    }

    @discardableResult
    func loadFile(_ url: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
                  reusing loadToken: PlayerLoadToken?) -> PlayerLoadToken {
        let initialAudioLanguages = nextAudioLanguages
        nextAudioLanguages = nil
        // Even a declined multipart request retires work for the previous load.
        retireSubtitleContributionLoad()
        retireSubtitleAlignment(cause: .successor)
        let editionOrigin = nextEditionOrigin
        nextEditionOrigin = 0
        if url.scheme == "vortx-plex" {
            resumeConfiguration.reset()
            return PlexMultipartPlayback.load(url, on: self, origin: editionOrigin, live: live, headers: headers, sidecar: audioSidecar)
        }
        let buffered = nextVideoRemuxInput
        nextVideoRemuxInput = nil
        guard admitNativeLoad(url) else {
            discardPreparedRemuxForNextLoad()
            return PlayerLoadToken()
        }
        let carriedSeekTarget = pendingRequestedSourcePositionSeconds
        invalidateSeekRequests()
        eventOwnedRecoveryTask?.cancel()
        eventOwnedRecoveryTask = nil
        let preparedCandidate = configuredPreparedRemux
        configuredPreparedRemux = nil
        let sameLogicalRequest = loadToken != nil && loadToken == activeLoadToken
            && lastLoadURL == url && lastLoadHeaders == headers && lastLoadLive == live
        let carriesOwnedRecoveryIntent = PlaybackIntentPolicy.carriesIntentForOwnedRecovery(
            recoveryTokenMatchesActiveLoad: loadToken != nil && loadToken == activeLoadToken,
            sameRequestMetadata: lastLoadURL == url
                && lastLoadHeaders == headers
                && lastLoadLive == live,
            hasCurrentItem: item != nil,
            hasProducedPlayback: didStart || videoFrameEverProduced,
            fatalErrorEmitted: fatalErrorEmitted,
            terminalClaimed: terminalLatch.hasEmitted)
        if carriesOwnedRecoveryIntent {
            pendingPlaybackIntent = beginPlaybackRemountIntent(from: item)
            if let carriedSeekTarget { pendingPlaybackIntent?.updateSourceSeconds(carriedSeekTarget) }
        }
        let isIntentRemount = pendingPlaybackIntent != nil
            && (loadToken != nil || carriesOwnedRecoveryIntent)
        if !isIntentRemount {
            let preferences = TrackPreferences.current.withInitialAudio(initialAudioLanguages)
            if let normalized = VortXEngineProtocol.normalizedAudioSelectionPreferences(
                preferredLanguages: preferences.audioLanguages,
                rejectTerms: preferences.rejectTerms
            ) {
                remuxPreferredAudioLanguages = normalized.preferredLanguages
                remuxAudioRejectTerms = normalized.rejectTerms
            } else {
                remuxPreferredAudioLanguages = nil
                remuxAudioRejectTerms = nil
                DiagnosticsLog.log(
                    "avplayer",
                    "ignored oversized initial audio preferences")
            }
        }
        if hasConfiguredAudioSourceIndex {
            selectedRemuxAudioSourceIndex = configuredAudioSourceIndex
            configuredAudioSourceIndex = nil
            hasConfiguredAudioSourceIndex = false
        } else if !isIntentRemount {
            selectedRemuxAudioSourceIndex = nil
            remuxSourceAudioTracks = []
            remuxSourceSubtitleTracks = []
            audioReplacement = nil
        }
        // Consume before ANY remux mount can be constructed. An internal same-token remount deliberately
        // reuses the logical request's origin; a fresh unrelated load with no configuration starts at zero.
        currentLoadResumeOrigin = RemuxResumePolicy.originForLoad(
            configuredOrigin: resumeConfiguration.consumeForNextLoad(),
            sameLogicalRequest: sameLogicalRequest,
            previousOrigin: currentLoadResumeOrigin)
        let requestedRemuxOrigin = currentLoadResumeOrigin
        if carriesOwnedRecoveryIntent,
           remuxSeekRemountTarget == nil, audioReplacement == nil,
           let existingToken = activeLoadToken,
           retryFreshItemOnHealthyMount(
               reason: "surface same-source stall recovery",
               claimsPublishedTailRetry: false) {
            preparedCandidate?.handle.abandon(reason: "same-mount-item-replacement")
            return existingToken
        }
        let issuedToken = loadToken ?? PlayerLoadToken()
        advanceContributionItemGeneration()
        terminalLatch.reset(generation: itemGeneration)
        deferredTerminal.reset(generation: itemGeneration)
        deferredEventOwnedRecovery = nil
        playbackMountIdentity &+= 1
        let issuedGeneration = itemGeneration
        mountDVPictureProof.reset(
            mountIdentity: playbackMountIdentity,
            itemGeneration: issuedGeneration)
        midPlaybackRecoveryBudget.reset(for: playbackMountIdentity)
        lastMidPlaybackRecoveryProgress = nil
        midPlaybackRecoveryProgressGeneration = nil
        resetSurfaceStallEvidence()
        audioReplacement?.bind(to: issuedGeneration)
        pendingPlaybackIntent?.bind(
            generation: issuedGeneration,
            mountIdentity: playbackMountIdentity)
        // Invalidate first so callbacks from the retired item cannot publish during replacement setup.
        // The new logical request becomes active before any mount failure or observer can emit.
        invalidateLoadToken()
        activeLoadToken = issuedToken
        #if os(tvOS)
        // The remux server can request a display mode on behalf of this load.
        HDRDisplayMode.claimDisplay(for: self)
        #endif
        multipartPlayback?.didLoad(url, token: issuedToken, on: self)
        nativePreflightState = AppleAVStartWatchdogPolicy.NativePreflightState()
        externalMountTask?.cancel()
        externalMountTask = nil
        hdrFallbackCapabilityRefreshTask?.cancel()
        hdrFallbackCapabilityRefreshTask = nil
        #if os(tvOS)
        nativePreAttachTask?.cancel()
        nativePreAttachTask = nil
        nativeDisplayCriteria = nil
        #endif
        teardownObservers()
        teardownRemux()
        localRemuxPlaylistURL = nil
        remuxTimelineOrigin = 0
        // A preflight can wait on display criteria. The old title cannot keep playing during that wait.
        player.pause()
        replaceContributionPlayerItem(with: nil)
        item = nil
        videoOutput = nil
        isReady = false; didStart = false; pendingSeek = nil; fatalErrorEmitted = false
        if !sameLogicalRequest { playbackRequested = true }
        hdrFallbackRetried = false; usingHDRFallbackItem = false
        publishedTailRecoveryBudget = VortXPublishedTailRecoveryBudget()
        if !isIntentRemount {
            pendingPlaybackIntent = nil
            restoringSeekMountTarget = nil
            remuxSeekRemountTarget = nil
        }
        if !sameLogicalRequest {
            incompatibleEntryHandled = false
            nativeDVFallbackInfo = .unknown
        }
        plainRemuxRetried = false
        coreMediaReloadRetried = false
        lastLoadURL = url; lastLoadHeaders = headers; lastLoadLive = live
        videoFrameEverProduced = false; preferredPeakBitRatePinned = false
        forwardBufferCouplingFirstFrameUptime = nil
        audioOverBlackSince = 0; audioOverBlackFired = false
        stallEpisode.reset()
        audioGroup = nil; subGroup = nil; audioTracks = []; subTracks = []; loadedChapters = []; containerFPS = 0
        selectionTopologyGeneration = nil
        selectionRefreshState.reset()
        // The old item's delayed group task cannot own choices on this mount.  A fresh continuation is made
        // only when this item's position transaction is released at ready.
        pendingMediaSelectionIntent = nil
        // A source-audio remount is the same title and keeps the parsed external cues; a new title discards them.
        disableExternalSubtitle(discardingCues: !isIntentRemount)
        // Claim .playback before play so PiP and locked-screen audio work, and advertise multichannel so the
        // system passes through Atmos (#78) and applies AirPods Spatial Audio (#88). Idempotent with the
        // libmpv path since only one engine is live at a time. macOS has no AVAudioSession (the system routes
        // audio automatically), so this is iOS/tvOS only.
        #if os(tvOS)
        AVPlayerAudioSession.activateForMovie()
        #endif
        #if os(iOS)
        // Keep the AVPlayer lane aligned with the existing user-facing background-playback preference. PiP and
        // inline playback remain AVKit-owned; this only tells AVPlayer what to do when the app backgrounds.
        player.audiovisualBackgroundPlaybackPolicy = PlaybackSettings.keepPlayingInBackground
            ? .continuesIfPossible : .pauses
        #endif
        // DV-for-MKV streaming remux path (Phase 1, opt-in): if the router flagged this URL for the in-process
        // MKV -> fMP4 remux, mount the remux instead of loading the MKV directly (AVFoundation has no Matroska
        // demuxer). DEFAULT delivery (b166) is LOCAL HLS: the remux output is indexed into init + media
        // segments and served from 127.0.0.1 as vanilla HLS, the one way AVFoundation consumes a growing fMP4
        // (and the lane Apple documents for Dolby Vision 8.1). The legacy `vortxremux://` progressive loader
        // stays compiled behind VortXRemuxHLSServer.deliveryEnabled for instant rollback. Everything below
        // (KVO, track selection, trickplay tap) is identical; only the asset's source differs.
        let newAsset: AVURLAsset
        // An incompatible sample entry on this exact movie overrides the normal MP4/MOV container gate.
        // Gate the auto-remux on an actual Dolby Vision signal (#147): shouldDVRemux checks only container
        // candidacy + a DV-capable display, never DV itself, on the false assumption (its docstring) that
        // "only DV sources reach the AVPlayer remux lane under Auto". That holds under Auto, but the "Prefer
        // AVPlayer" override (PlayerEngineRouter rule 2) sends ANY non-torrent URL here, so a plain non-DV MKV
        // was mounted on the DV remux, failed fast (dvProfile=-1 -> HDR10 404), and demoted to libmpv, losing
        // Picture in Picture after a ~2s detour. `contentIsDolbyVision` is set from the same
        // StreamRanking.isDolbyVision signal the router routes on, BEFORE this loadFile (and re-set before a
        // source-switch loadFile). A proven native incompatibility survives only retries of that same request.
        let dvRemuxEnabled = PlayerEngineRouter.dvRemuxEnabled(
            dvDisplayCapable: DVDisplaySupport.isCapable)
        let wantsDVRemux = dvRemuxEnabled
            && (incompatibleEntryHandled || (contentIsDolbyVision && PlayerEngineRouter.shouldDVRemux(url: url)))
        // #147 (the remaining item): PLAIN (non-DV) remux lane. A NON-DV MKV can only reach this engine on
        // explicit AVPlayer intent (the "Prefer AVPlayer" override, the in-player engine pick, or the reactive
        // container-unsupported retry below - NEVER Auto, whose rule 5 keeps non-DV MKVs on libmpv untouched),
        // and AVFoundation has no Matroska demuxer, so the raw mount was a GUARANTEED "Cannot Open" ->
        // endFileError -> libmpv demote that lost Picture in Picture, the very thing the viewer chose AVPlayer
        // for. Route it through the SAME local remux machinery in `.plain` mode instead: a straight container
        // re-wrap (no DV/RPU handling, no panel switch, range-unlabeled single-variant HLS). HLS delivery
        // only: with the delivery lane rolled back (deliveryEnabled=false) this lane is fully OFF and the raw
        // path behaves exactly as before #147. Flag-gated via PlayerEngineRouter.plainRemuxEnabled
        // (UserDefaults stremiox.plainRemux > RemoteConfig features.plainRemux > baked ON).
        let wantsPlainRemux = !wantsDVRemux && !contentIsDolbyVision && VortXRemuxHLSServer.deliveryEnabled
            && PlayerEngineRouter.plainRemuxEnabled()
            && (forcePlainRemux || PlayerEngineRouter.shouldPlainRemux(url: url))
        forcePlainRemux = false
        let wantsRemux = wantsDVRemux || wantsPlainRemux
        pendingRemuxGeneration = wantsRemux ? issuedGeneration : nil
        let startupTimeout: @Sendable (VortXRemuxHLSServer) -> Void = { [weak self] timedOutServer in
            Task { @MainActor [weak self] in
                self?.handleRemuxStartupTimeout(
                    timedOutServer, loadToken: issuedToken)
            }
        }
        guard nativeMediaAdmission?() != false else {
            preparedCandidate?.handle.abandon(reason: "owner-retired")
            return issuedToken
        }
        var adoptedPrepared: VortXPreparedRemuxHandle.AdoptedTransport?
        if let preparedCandidate {
            if wantsRemux, VortXRemuxHLSServer.deliveryEnabled {
                let expectedIdentity = VortXPreparedRemuxIdentity(
                    owner: preparedCandidate.ownerIdentity,
                    input: url,
                    headers: headers,
                    mode: wantsPlainRemux ? .plain : .dolbyVision,
                    startAtSeconds: requestedRemuxOrigin,
                    selectedAudioStreamIndex: selectedRemuxAudioSourceIndex,
                    preferredAudioLanguages: remuxPreferredAudioLanguages,
                    audioRejectTerms: remuxAudioRejectTerms)
                if case .adopted(let transport) = preparedCandidate.handle.adopt(
                    expectedIdentity: expectedIdentity,
                    onStartupTimeout: startupTimeout
                ) {
                    adoptedPrepared = transport
                }
            } else {
                preparedCandidate.handle.abandon(reason: "load-not-local-remux")
            }
        }
        // EXTERNAL ENGINE MODE. When the user has paired a Mac and turned this on, the remux is produced THERE
        // and mounted over the LAN, so this device spends its whole chip decoding instead of demuxing, rewriting
        // the Dolby Vision RPU, muxing and spooling. The stream is a copy either way: nothing is re-encoded, so
        // the picture and the RPU are identical to the on-device lane's.
        //
        // Opening a session is a network round trip, so it cannot happen inline on this main-actor path. It
        // follows the SAME pattern the tvOS native-DV preflight already uses in this function: the old item has
        // already been retired above, an async task does the work, and `attachPreparedItem` is still the only
        // place a replacement mounts. If anything at all goes wrong (host asleep, refused, unreachable, no
        // signalling) the task sets `bypassExternalEngine` and re-enters this function on the same token, which
        // takes the ordinary local branch below. There is no state in which a bad host is worse than no host.
        let externalConsumed = bypassExternalEngine
        bypassExternalEngine = false
        if !localPlaybackOnly, adoptedPrepared == nil,
           wantsRemux, VortXRemuxHLSServer.deliveryEnabled, !externalConsumed,
           !PlayerEngineRouter.isLoopbackURL(url),
           case .external = VortXExternalEngine.shared.mountPlan {
            beginExternalEngineMount(
                url: url,
                headers: headers,
                wantsPlainRemux: wantsPlainRemux,
                startAtSeconds: requestedRemuxOrigin,
                selectedAudioStreamIndex: selectedRemuxAudioSourceIndex,
                preferredAudioLanguages: remuxPreferredAudioLanguages,
                audioRejectTerms: remuxAudioRejectTerms,
                live: live,
                audioSidecar: audioSidecar,
                loadToken: issuedToken,
                generation: issuedGeneration)
            return issuedToken
        }
        if let adopted = adoptedPrepared {
            remuxHLSServer = adopted.server
            localRemuxPlaylistURL = adopted.playlistURL
            newAsset = AVURLAsset(url: adopted.playlistURL)
            let lane = wantsPlainRemux ? "plain-remux" : "dv-remux"
            DiagnosticsLog.log(
                "avplayer",
                "\(lane) mount (prepared local HLS) host=\(url.host ?? "?") -> 127.0.0.1:\(adopted.server.port)")
            VXProbe.log(
                "dv",
                "\(lane) adopted (prepared local HLS) host=\(url.host ?? "?") -> 127.0.0.1:\(adopted.server.port)")
        } else if wantsRemux, VortXRemuxHLSServer.deliveryEnabled {
            // Only this local container reader may use the opening. Keep the original
            // URL for playback identity, retries, seek recovery and audio changes.
            let bufferedInput = buffered?.take(
                source: url, headers: headers, live: live, audioSidecar: audioSidecar,
                remux: wantsPlainRemux ? .plain : .dolbyVision,
                localMount: wantsPlainRemux ? canMountBufferedVideo :
                    (wantsDVRemux && contentIsDolbyVision && !sameLogicalRequest
                        && preparedCandidate == nil && canMountBufferedDVRemux(url)))
            if bufferedInput != nil { mountedNextVideo = buffered }
            beginColdLocalRemuxMount(
                url: url, headers: headers, bufferedInput: bufferedInput,
                wantsPlainRemux: wantsPlainRemux, wantsDVRemux: wantsDVRemux,
                startAtSeconds: requestedRemuxOrigin,
                selectedAudioStreamIndex: selectedRemuxAudioSourceIndex,
                preferredAudioLanguages: remuxPreferredAudioLanguages,
                audioRejectTerms: remuxAudioRejectTerms,
                live: live, loadToken: issuedToken, generation: issuedGeneration,
                onStartupTimeout: startupTimeout)
            return issuedToken
        } else if wantsDVRemux, !VortXRemuxHLSServer.deliveryEnabled,
                  let built = VortXRemuxResourceLoader.make(
                    input: url,
                    headers: headers,
                    selectedAudioStreamIndex: selectedRemuxAudioSourceIndex,
                    preferredAudioLanguages: remuxPreferredAudioLanguages,
                    audioRejectTerms: remuxAudioRejectTerms) {
            remuxLoader = built.loader
            let asset = AVURLAsset(url: built.assetURL)
            asset.resourceLoader.setDelegate(built.loader, queue: remuxLoaderQueue)
            built.loader.start()
            newAsset = asset
            DiagnosticsLog.log("avplayer", "dv-remux mount host=\(url.host ?? "?") -> \(built.assetURL.scheme ?? "?")")
            VXProbe.log("dv", "remux mounted host=\(url.host ?? "?") -> \(built.assetURL.scheme ?? "?")")
        } else if wantsRemux {
            failRemuxMount(url: url, wantsPlainRemux: wantsPlainRemux,
                           loadToken: issuedToken, generation: issuedGeneration)
            return issuedToken
        } else if !contentIsDolbyVision, !sameLogicalRequest, preparedCandidate == nil,
                  let local = buffered?.takeForDirectMovie(
                    source: url, headers: headers, live: live, audioSidecar: audioSidecar,
                    localMount: canMountDirectMovie(url) && RemoteConfig.snapshot.isFeatureOn(
                        PreparedTransportPolicy.remoteConfigKey, default: PreparedTransportPolicy.bakedDefault)) {
            // Only the asset reads the local ranges. Keep the source URL for metadata,
            // resume and the existing one-shot fallback on a failed opening.
            mountedNextVideo = buffered
            newAsset = AVURLAsset(url: local, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
        } else {
            let safeHeaders = StreamRequestHeaderPolicy.sanitized(headers)
            let options = safeHeaders.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": safeHeaders]
            newAsset = AVURLAsset(url: url, options: options)
        }
        finishLoadAsset(newAsset, url: url, headers: headers, live: live,
                        wantsDVRemux: wantsDVRemux,
                        loadToken: issuedToken, generation: issuedGeneration)
        return issuedToken
    }

    private func cancelColdLocalRemuxPreparation() {
        coldLocalRemuxPreparation?.cancel()
        coldLocalRemuxPreparation = nil
        coldLocalRemuxMountTask?.cancel()
        coldLocalRemuxMountTask = nil
    }

    private func beginColdLocalRemuxMount(
        url: URL, headers: [String: String]?, bufferedInput: URL? = nil,
        wantsPlainRemux: Bool, wantsDVRemux: Bool,
        startAtSeconds: Double,
        selectedAudioStreamIndex: Int?,
        preferredAudioLanguages: [String]?, audioRejectTerms: [String]?,
        live: Bool, loadToken: PlayerLoadToken, generation: UInt64,
        onStartupTimeout: @escaping @Sendable (VortXRemuxHLSServer) -> Void
    ) {
        cancelColdLocalRemuxPreparation()
        let preparation = AVPlayerColdRemuxPreparation()
        coldLocalRemuxPreparation = preparation
        // make() waits for NWListener binding for up to two seconds. Only immutable request inputs
        // cross to this worker; AVPlayerItem, display criteria and UI publication stay on the main actor.
        let admission = nativeMediaAdmission
        let work = Task.detached(priority: .utility) {
            guard !preparation.isCancelled, admission?() != false else { return }
            let mounted = VortXRemuxHLSServer.make(
                input: bufferedInput ?? url, headers: bufferedInput == nil ? headers : nil,
                mode: wantsPlainRemux ? .plain : .dolbyVision,
                startAtSeconds: startAtSeconds,
                selectedAudioStreamIndex: selectedAudioStreamIndex,
                preferredAudioLanguages: preferredAudioLanguages,
                audioRejectTerms: audioRejectTerms,
                onStartupTimeout: onStartupTimeout)
            preparation.publish(mounted)
        }
        coldLocalRemuxMountTask = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                preparation.cancel()
                work.cancel()
            }
            guard let self else { preparation.cancel(); return }
            defer {
                if self.coldLocalRemuxPreparation === preparation {
                    self.coldLocalRemuxPreparation = nil
                    self.coldLocalRemuxMountTask = nil
                }
            }
            guard !Task.isCancelled,
                  self.pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
                  !self.fatalErrorEmitted, !self.terminalLatch.hasEmitted else {
                preparation.cancel()
                return
            }
            guard let mounted = preparation.take() else {
                self.failRemuxMount(url: url, wantsPlainRemux: wantsPlainRemux,
                                    loadToken: loadToken, generation: generation)
                return
            }
            // Before this exact ownership transfer there is only a listener, no producer or input
            // connection. A cancelled mount therefore cannot overlap a later AV-to-MPV handoff.
            self.remuxHLSServer = mounted.server
            self.localRemuxPlaylistURL = mounted.playlistURL
            mounted.server.start()
            let lane = wantsPlainRemux ? "plain-remux" : "dv-remux"
            DiagnosticsLog.log("avplayer", "\(lane) mount (local HLS) host=\(url.host ?? "?") -> 127.0.0.1:\(mounted.server.port)")
            VXProbe.log("dv", "\(lane) mounted (local HLS) host=\(url.host ?? "?") -> 127.0.0.1:\(mounted.server.port)")
            self.finishLoadAsset(AVURLAsset(url: mounted.playlistURL),
                                 url: url, headers: headers, live: live,
                                 wantsDVRemux: wantsDVRemux,
                                 loadToken: loadToken, generation: generation)
        }
    }

    private func failRemuxMount(url: URL, wantsPlainRemux: Bool,
                               loadToken: PlayerLoadToken, generation: UInt64) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else { return }
        let lane = wantsPlainRemux ? "plain-remux" : "dv-remux"
        if recoverAudioReplacementIfNeeded(generation: generation, reason: "\(lane) mount build failed") {
            return
        }
        DiagnosticsLog.log("avplayer", "\(lane) mount build failed host=\(url.host ?? "?") -> demoting to libmpv")
        VXProbe.log("dv", "\(lane) mount build failed -> endFileError demote host=\(url.host ?? "?")")
        guard claimTerminalAndRetireContribution(generation: generation) else { return }
        fatalErrorEmitted = true
        emit(MPVProperty.endFileError,
             wantsPlainRemux ? "Remux unavailable" : "DV remux unavailable",
             loadToken: loadToken)
    }

    /// Adding any video output, including a wide-colour one after first frame,
    /// can change the display renderer's Dolby Vision processing for this item.
    private func preparePreviewOutput(for item: AVPlayerItem, dolbyVision: Bool,
                                      verifiedNativeFormat: Bool = false) -> AVPlayerItemVideoOutput? {
        guard !contentIsDolbyVision, !dolbyVision else {
            item.appliesPerFrameHDRDisplayMetadata = true
            return nil
        }
        // A native file can be unlabelled. Let the selected track prove its
        // format before attaching an output. Remuxes have already been classified.
        guard isRemuxMounted || verifiedNativeFormat else { return nil }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ])
        item.add(output)
        return output
    }

    /// Common attachment tail for direct, prepared, legacy and newly constructed local assets.
    private func finishLoadAsset(_ newAsset: AVURLAsset,
                                 url: URL, headers: [String: String]?, live: Bool,
                                 wantsDVRemux: Bool,
                                 loadToken: PlayerLoadToken, generation: UInt64) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
              !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
        let newItem = AVPlayerItem(asset: newAsset)
        // A10-ii: name the AVPlayer lane on the probe at the mount, so the first heartbeat after routing shows
        // engine=avplayer + the source host instead of a stale or blank lane. The KVO observers refine the
        // state, position and duration as playback settles.
        VXProbeState.shared.setPlayer(state: "buffering", source: url.host, engine: "avplayer")
        if isRemuxMounted {
            // The remux window bounds OUR buffer, but AVPlayer keeps its OWN forward buffer of the served HLS
            // and, left unset, sizes it at its discretion (hundreds of MB at 4K DV bitrates, in the SAME
            // jetsam-bound process as node + mpv). Local production starts at the four-second HLS floor,
            // then restores the field-proven 30s cap at the first rendered frame.
            newItem.preferredForwardBufferDuration =
                VortXRemuxForwardBufferPolicy.preferredDuration(
                    mount: forwardBufferMount,
                    hasProducedFirstFrame: false)
        }
        let output = preparePreviewOutput(for: newItem, dolbyVision: wantsDVRemux)
        #if os(tvOS)
        // TRUE DOLBY VISION: switch the panel into DV mode BEFORE the item is attached (Apple Tech Talk 503:
        // "perform this switch before assigning the AVPlayerItem"; current tvOS can even reject mismatched
        // VIDEO-RANGE HLS variants with -11868 when the panel is not switched first). Fires when the DV remux
        // mounted (it only mounts for DV) OR the routed stream is DV-flagged (a native DV MP4/MOV/HLS, which
        // previously never set preferredDisplayCriteria at all). fps/size are unknown pre-attach; the
        // readyToPlay request below re-asserts with the real values. Fail-soft: a refused/ignored request
        // changes nothing about playback, and reset() on stop() restores the default mode.
        if isRemuxMounted, wantsDVRemux {
            // DV REMUX lane: DEFER the panel switch to the point classify confirms a DECODABLE DV profile (#76).
            // The remux stream knows the profile ~1.5-6s in; VortXRemuxHLSServer.serveMaster fires the switch
            // once the DV signaling is published and BEFORE the media playlist / first segment (still ahead of
            // the video mount, per Tech Talk 503 ordering). Firing it here on mount cycled the panel twice per
            // hop whenever classify then rejected a non-DV / undecodable source. Neither switch NOR reset here:
            // a reject 404s the playlist and demotes to libmpv (which resets on stop), and a same-DV back-to-back
            // play keeps the panel steady instead of reset-then-reswitch. Matches the old behavior of never
            // resetting on the remux path, just deferring the request.
            DiagnosticsLog.log("dv", "Dolby Vision display switch deferred to classify (remux lane)")
        } else if contentIsDolbyVision {
            // NATIVE DV lane: `request(... fps: 0)` was a dead pre-attach path because unknown rates are
            // correctly rejected. The async preflight below loads Apple's own preferredDisplayCriteria, applies
            // that exact object, then attaches. No criterion is constructed from the text-parse DV hint.
            DiagnosticsLog.log("dv", "native Dolby Vision item awaiting asset-owned display criteria before attach")
        } else {
            // A non-DV stream loading into this SAME engine (an in-player source/episode switch) must not
            // inherit a previous title's DV criteria. Idempotent: reset only clears when criteria are set.
            // #147: a mounted PLAIN remux lands here too (contentIsDolbyVision=false, wantsDVRemux=false), so
            // a plain MKV following a DV title correctly clears the panel; the plain lane's server never
            // requests a switch (serveMaster is gated on sig.dolbyVision).
            HDRDisplayMode.reset(in: nil)
        }
        #endif
        // Remux mounts use AVPlayer's stall-aware start against their explicit bounded startup buffer. Direct
        // mounts retain the established prompt-start behavior because their source buffering remains unbounded
        // by VortX and their watchdog contract has not changed.
        player.automaticallyWaitsToMinimizeStalling =
            VortXRemuxForwardBufferPolicy.automaticallyWaitsToMinimizeStalling(
                mount: forwardBufferMount)
        DiagnosticsLog.log("avplayer", "load host=\(url.host ?? "?") scheme=\(url.scheme ?? "?") ext=\(url.pathExtension) headers=\(headers?.count ?? 0) live=\(live)")
        #if os(tvOS)
        if contentIsDolbyVision && !isRemuxMounted {
            beginNativeDVPreAttach(
                asset: newAsset,
                item: newItem,
                output: output,
                loadToken: loadToken,
                generation: generation)
            return
        }
        #endif
        attachPreparedItem(
            newItem,
            output: output,
            loadToken: loadToken,
            generation: generation)
    }

    private func pendingLoadIsCurrent(loadToken: PlayerLoadToken, generation: UInt64) -> Bool {
        activeLoadToken == loadToken && itemGeneration == generation && nativeMediaAdmission?() != false
    }

    /// The only initial-item attach point. There is no suspension inside this main-actor method, but each
    /// side effect still rechecks token + generation so the ownership contract stays explicit and auditable.
    private func attachPreparedItem(_ newItem: AVPlayerItem,
                                    output: AVPlayerItemVideoOutput?,
                                    loadToken: PlayerLoadToken,
                                    generation: UInt64) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else { return }
        item = newItem
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else { return }
        videoOutput = output
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else { return }
        // Revoke access before a private item can replace the old one. Only
        // reopen after the new public item owns the actual player.
        let allowsVideo = mountedNextVideo == nil && !isRemuxMounted && permitsAirPlayVideo(for: newItem)
        if !allowsVideo { player.allowsExternalPlayback = false }
        replaceContributionPlayerItem(with: newItem)
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
              player.currentItem === newItem else { return }
        if allowsVideo { player.allowsExternalPlayback = true }
        publishSubtitleContributionLoad(for: loadToken)
        nativePreflightState.didAttach(
            generation: generation, uptime: ProcessInfo.processInfo.systemUptime)
        observe(newItem, loadToken: loadToken)
        // KVO uses [.initial, .new], but an already-ready item still gets an explicit kick.
        if newItem.status != .unknown { handleStatus(newItem, loadToken: loadToken) }
    }

    #if os(tvOS)
    private func beginNativeDVPreAttach(asset: AVAsset,
                                        item newItem: AVPlayerItem,
                                        output: AVPlayerItemVideoOutput?,
                                        loadToken: PlayerLoadToken,
                                        generation: UInt64) {
        nativePreAttachTask?.cancel()
        nativePreAttachDeadlineTask?.cancel()
        nativePreflightState.begin(generation: generation)
        // Do not use a structured task group here: AVAsset loading can ignore cancellation, and waiting
        // for that child on scope exit would defeat the deadline. Both independent tasks share a one-shot
        // generation/phase fence. Late metadata can neither switch the display nor attach another item.
        nativePreAttachDeadlineTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(AppleAVStartWatchdogPolicy.nativePreflightTimeoutSeconds))
            } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.completeNativeDVPreAttach(
                criteria: nil, item: newItem, output: output,
                loadToken: loadToken, generation: generation, reason: "metadata-deadline-criteria-unavailable")
        }
        nativePreAttachTask = Task { @MainActor [weak self] in
            do {
                let criteria = try await asset.load(.preferredDisplayCriteria)
                guard let self, !Task.isCancelled else { return }
                self.completeNativeDVPreAttach(
                    criteria: criteria, item: newItem, output: output,
                    loadToken: loadToken, generation: generation, reason: "metadata-loaded")
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.completeNativeDVPreAttach(
                    criteria: nil, item: newItem, output: output,
                    loadToken: loadToken, generation: generation, reason: "metadata-failed")
                DiagnosticsLog.log(
                    "dv", "native preferredDisplayCriteria load failed; attach fail-soft error=\(error.localizedDescription)")
            }
        }
        DiagnosticsLog.log(
            "dv", "native display preflight started; metadata bounded to \(Int(AppleAVStartWatchdogPolicy.nativePreflightTimeoutSeconds))s, decode budget begins at exact-item attach generation=\(generation)")
    }

    private func completeNativeDVPreAttach(criteria: AVDisplayCriteria?,
                                          item newItem: AVPlayerItem,
                                          output: AVPlayerItemVideoOutput?,
                                          loadToken: PlayerLoadToken,
                                          generation: UInt64,
                                          reason: String) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
              nativePreflightState.isPreparing(generation: generation),
              !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
        var applied = false
        _ = DVPlaybackPolicy.completeNativePreAttach(
            loadedCriteria: criteria,
            isCurrent: {
                self.pendingLoadIsCurrent(loadToken: loadToken, generation: generation)
                    && self.nativePreflightState.isPreparing(generation: generation)
                    && !self.fatalErrorEmitted && !self.terminalLatch.hasEmitted
            },
            apply: { loadedCriteria in
                self.nativeDisplayCriteria = loadedCriteria
                applied = HDRDisplayMode.applyNativePreferredCriteria(loadedCriteria, in: nil)
                DiagnosticsLog.log(
                    "dv", "native asset-owned criteria pre-attach apply=\(applied ? "accepted" : "fail-soft") generation=\(generation)")
            },
            attach: {
                guard applied, !HDRDisplayMode.nativeDisplaySwitchSettled else {
                    self.finishNativeDVAttachment(
                        newItem, output: output, loadToken: loadToken, generation: generation,
                        reason: criteria == nil && self.nativeDisplayCriteria != nil ? "display-deadline" : reason)
                    return
                }
                // The criteria setter starts a switch asynchronously. Attaching immediately lets
                // AVFoundation configure its decoder against the old output. Keep the existing
                // independent preflight deadline armed even if HDMI never reports completion.
                DiagnosticsLog.log("dv", "native display preflight waiting for output generation=\(generation)")
                self.nativePreAttachTask = Task { @MainActor [weak self] in
                    while !HDRDisplayMode.nativeDisplaySwitchSettled {
                        guard !Task.isCancelled, self?.fatalErrorEmitted == false,
                              self?.terminalLatch.hasEmitted == false,
                              self?.pendingLoadIsCurrent(loadToken: loadToken, generation: generation) == true,
                              self?.nativePreflightState.isPreparing(generation: generation) == true else { return }
                        do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    self?.finishNativeDVAttachment(
                        newItem, output: output, loadToken: loadToken, generation: generation, reason: "display-settled")
                }
            })
    }

    private func finishNativeDVAttachment(_ newItem: AVPlayerItem,
                                          output: AVPlayerItemVideoOutput?,
                                          loadToken: PlayerLoadToken,
                                          generation: UInt64,
                                          reason: String) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
              nativePreflightState.isPreparing(generation: generation),
              !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
        nativePreAttachTask?.cancel()
        nativePreAttachTask = nil
        nativePreAttachDeadlineTask?.cancel()
        nativePreAttachDeadlineTask = nil
        DiagnosticsLog.log("dv", "native display preflight completed reason=\(reason) generation=\(generation)")
        attachPreparedItem(newItem, output: output, loadToken: loadToken, generation: generation)
    }
    #endif

    // MARK: - External engine mode

    /// Open a hosted remux session, wait for its signalling, switch the panel, then attach.
    ///
    /// Modelled directly on `beginNativeDVPreAttach`: the retired item is already detached by the time this is
    /// called, the async work is cancellable, every side effect rechecks token and generation, and
    /// `attachPreparedItem` remains the only place a replacement mounts. The chrome's existing start watchdog is
    /// still the outer bound on a slow load, so nothing new can hang playback.
    private func beginExternalEngineMount(url: URL,
                                          headers: [String: String]?,
                                          wantsPlainRemux: Bool,
                                          startAtSeconds: Double,
                                          selectedAudioStreamIndex: Int?,
                                          preferredAudioLanguages: [String]?,
                                          audioRejectTerms: [String]?,
                                          live: Bool,
                                          audioSidecar: URL?,
                                          loadToken: PlayerLoadToken,
                                          generation: UInt64) {
        externalMountTask?.cancel()
        let terminalRelay = VortXRemuxProducerTerminalRelay()
        externalMountTerminalRelay = terminalRelay
        let mode: VortXEngineProtocol.RemuxMode = wantsPlainRemux ? .plain : .dolbyVision
        DiagnosticsLog.log("engine", "external engine mount requested mode=\(mode.rawValue) generation=\(generation)")
        externalMountTask = Task { @MainActor [weak self] in
            defer {
                terminalRelay.fire()
                if self?.externalMountTerminalRelay === terminalRelay {
                    self?.externalMountTerminalRelay = nil
                }
            }
            guard let self else { return }
            let mount = await VortXRemoteRemuxMount.open(
                input: url, headers: headers, mode: mode, startAtSeconds: startAtSeconds,
                selectedAudioStreamIndex: selectedAudioStreamIndex,
                preferredAudioLanguages: preferredAudioLanguages,
                audioRejectTerms: audioRejectTerms,
                onLost: { [weak self] emittingMount in
                    Task { @MainActor [weak self] in
                        self?.handleExternalEngineLost(
                            loadToken: loadToken,
                            openingGeneration: generation,
                            emittingMount: emittingMount)
                    }
                })
            guard !Task.isCancelled,
                  self.pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else {
                mount?.invalidate()
                return
            }
            guard let mount else {
                // The host refused, is asleep, or is unreachable. Re-enter loadFile on the SAME token with the
                // external lane bypassed, which is the ordinary on-device mount and therefore the shipped
                // behaviour exactly. The user sees a slightly slower start, never a failure.
                DiagnosticsLog.log(
                    "engine",
                    "external engine fallback reason=session-open-failed -> on-device remux mount")
                self.bypassExternalEngine = true
                _ = self.loadFile(url, headers: headers, live: live,
                                  audioSidecar: audioSidecar, reusing: loadToken)
                return
            }
            // Wait for init plus classify under one bounded startup deadline. Steady-state health polling starts
            // only after this succeeds, so a young host session cannot be abandoned on its first legacy
            // `healthy=false` status before init publication.
            let readiness = await mount.awaitSignalling()
            guard !Task.isCancelled,
                  self.pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else {
                mount.invalidate()
                return
            }
            guard case .success(let receipt) = readiness else {
                let reason: String
                if case .failure(let failure) = readiness {
                    reason = failure.rawValue
                } else {
                    reason = "unknown-readiness-result"
                }
                DiagnosticsLog.log(
                    "engine",
                    "external engine fallback reason=\(reason) session=\(mount.identity.sessionID) "
                        + "-> on-device remux mount")
                mount.invalidate()
                self.bypassExternalEngine = true
                _ = self.loadFile(url, headers: headers, live: live,
                                  audioSidecar: audioSidecar, reusing: loadToken)
                return
            }
            guard VortXEngineHostPolicy.readinessReceiptMatches(
                expected: mount.identity,
                received: receipt.identity) else {
                DiagnosticsLog.log(
                    "engine",
                    "external engine fallback reason=stale-readiness-receipt "
                        + "expected=\(mount.identity.sessionID) received=\(receipt.identity.sessionID) "
                        + "-> on-device remux mount")
                mount.invalidate()
                self.bypassExternalEngine = true
                _ = self.loadFile(url, headers: headers, live: live,
                                  audioSidecar: audioSidecar, reusing: loadToken)
                return
            }
            mount.start()
            DiagnosticsLog.log(
                "engine",
                "external engine ready session=\(mount.identity.sessionID) init=true signaling=true "
                    + "-> attaching remote remux")
            self.attachRemoteRemux(mount, signalling: receipt.status,
                                   wantsPlainRemux: wantsPlainRemux,
                                   loadToken: loadToken, generation: generation)
        }
    }

    /// Build and attach the item for a hosted mount.
    ///
    /// This deliberately does NOT share the local branch's tail. The two differ in the one place that matters:
    /// on-device the panel switch is deferred to the remux server and fires when it serves the master, while
    /// here it fires BEFORE the item exists, which is the ordering Apple Tech Talk 503 actually asks for and
    /// which only a client that already knows the signalling can achieve. Folding them together would mean a
    /// conditional inside the shipped local path, which is the one path that must not move.
    private func attachRemoteRemux(_ mount: VortXRemoteRemuxMount,
                                   signalling: VortXEngineProtocol.SessionStatus,
                                   wantsPlainRemux: Bool,
                                   loadToken: PlayerLoadToken,
                                   generation: UInt64) {
        guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation) else {
            mount.invalidate()
            return
        }
        remuxRemoteMount = mount
        remuxRemoteOpeningGeneration = generation
        remuxRemoteItemGeneration = generation
        refreshRemuxSourceAudioTracks()
        let newItem = AVPlayerItem(asset: AVURLAsset(url: mount.playlistURL))
        newItem.preferredForwardBufferDuration =
            VortXRemuxForwardBufferPolicy.preferredDuration(
                mount: .remoteRemux,
                hasProducedFirstFrame: false)
        let output = preparePreviewOutput(for: newItem, dolbyVision: signalling.dolbyVision)
        #if os(tvOS)
        if !wantsPlainRemux, signalling.dolbyVision, signalling.frameRate > 0,
           signalling.width > 0, signalling.height > 0 {
            HDRDisplayMode.request(.dolbyVision, fps: signalling.frameRate,
                                   width: signalling.width, height: signalling.height, in: nil)
            DiagnosticsLog.log(
                "dv",
                "hosted remux confirmed DV -> requested Dolby Vision display mode pre-attach (fps=\(String(format: "%.3f", signalling.frameRate)) \(signalling.width)x\(signalling.height))")
        } else if !signalling.dolbyVision {
            // A hosted PLAIN or non-DV session must clear a previous title's criteria, exactly as the local
            // lane's else-branch does. Idempotent.
            HDRDisplayMode.reset(in: nil)
        }
        #endif
        player.automaticallyWaitsToMinimizeStalling =
            VortXRemuxForwardBufferPolicy.automaticallyWaitsToMinimizeStalling(
                mount: .remoteRemux)
        DiagnosticsLog.log(
            "avplayer",
            "external-remux mount host=\(mount.playlistURL.host ?? "?") retainsTimeline=\(mount.retainsFullTimeline) generation=\(generation)")
        VXProbe.log("dv", "remux mounted on an EXTERNAL engine host=\(mount.playlistURL.host ?? "?") seekAnywhere=\(mount.retainsFullTimeline)")
        attachPreparedItem(newItem, output: output, loadToken: loadToken, generation: generation)
    }

    /// The Mac went away mid-playback: lid closed, slept, quit, or dropped off Wi-Fi.
    ///
    /// Degrade to an on-device mount AT THE CURRENT POSITION rather than stalling. This reuses the resume-origin
    /// machinery the chrome already owns instead of inventing anything: `configureResumeOrigin` is the one-shot
    /// handoff a fresh remux reads to start part-way in. The user sees a rebuffer, which is the correct and
    /// honest outcome, and playback continues on the lane that never needed a Mac.
    private func handleExternalEngineLost(
        loadToken: PlayerLoadToken,
        openingGeneration: UInt64,
        emittingMount: VortXRemoteRemuxMount
    ) {
        guard let mount = remuxRemoteMount, let url = lastLoadURL else { return }
        guard VortXEngineHostPolicy.remoteCallbackIsCurrent(
            loadTokenMatches: activeLoadToken == loadToken,
            expectedOpeningGeneration: remuxRemoteOpeningGeneration,
            emittingOpeningGeneration: openingGeneration,
            itemGenerationMatches: remuxRemoteItemGeneration == itemGeneration,
            mountedIdentity: mount.identity,
            emittingIdentity: emittingMount.identity
        ), mount === emittingMount else {
            DiagnosticsLog.log(
                "engine",
                "ignored stale external engine loss callback "
                    + "mounted=\(mount.identity.sessionID) emitting=\(emittingMount.identity.sessionID) "
                    + "openingGeneration=\(openingGeneration) currentGeneration=\(itemGeneration)")
            return
        }
        // Snapshot before the remote item and its media-selection groups disappear. This is the same intent
        // audio and HDR remounts use, so host loss cannot rewind an older transaction or turn explicit Off
        // back into an automatic subtitle.
        let intent = capturePlaybackIntent(from: item)
        pendingPlaybackIntent = intent
        let resumeAt = intent.sourceSeconds
        DiagnosticsLog.log(
            "engine",
            "external engine lost mid-playback -> on-device remount at \(String(format: "%.1f", resumeAt))s")
        remuxRemoteMount = nil
        remuxRemoteOpeningGeneration = nil
        remuxRemoteItemGeneration = nil
        mount.invalidate()
        switch PlaybackIntentPolicy.hostLossAction(
            hasAudioReplacement: audioReplacement != nil
        ) {
        case .remountAudioReplacement:
            // A hosted B/C replacement still owns its original source playhead. Stay on the same logical
            // transaction so the local retry binds a newer generation instead of clearing the replacement.
            bypassExternalEngine = true
            mountCurrentAudioReplacement(reason: "hosted audio replacement failed over to device")
            return
        case .reloadLocalSameToken:
            break
        }
        configureResumeOrigin(seconds: resumeAt)
        configureAudioSourceForNextLoad(selectedRemuxAudioSourceIndex)
        bypassExternalEngine = true
        // Same logical load and one carried intent. `loadFile` assigns the new mount identity and item
        // generation, then the one restore point consumes only that exact binding.
        _ = loadFile(url, headers: lastLoadHeaders, live: lastLoadLive,
                     audioSidecar: nil, reusing: loadToken)
    }

    /// #147 reactive-net gate: should this item failure be retried through the PLAIN remux lane instead of
    /// demoting to libmpv? True only when ALL hold:
    ///  - the mount never produced playback (`!didStart`) and is a RAW mount (`!isRemuxMounted`: a failure on
    ///    an already-remuxed mount means the remux lane itself cannot serve this source, so demote honestly);
    ///  - one-shot per load (`!plainRemuxRetried`), non-DV (`!contentIsDolbyVision`: DV routing has its own
    ///    lane + repair paths, untouched), the plain lane is enabled and HLS delivery is not rolled back;
    ///  - the URL is one the remux can even attempt (`isPlainRemuxRetryCandidate`: not an AVPlayer-native
    ///    container, not loopback - the broad probe-and-fail-fast candidacy, correct here because AVPlayer
    ///    has already PROVEN it cannot demux these bytes);
    ///  - the failure is the specific CONTAINER-UNSUPPORTED signature (AVFoundation "Cannot Open",
    ///    fileFormatNotRecognized): a network / DRM / decode failure must demote as before, never re-spin
    ///    the same broken source through a remux.
    private func shouldRetryViaPlainRemux(error ns: NSError?) -> Bool {
        guard !didStart, !isRemuxMounted, !plainRemuxRetried, !contentIsDolbyVision else { return false }
        guard VortXRemuxHLSServer.deliveryEnabled, PlayerEngineRouter.plainRemuxEnabled() else { return false }
        guard let url = lastLoadURL, PlayerEngineRouter.isPlainRemuxRetryCandidate(url) else { return false }
        guard let ns, ns.domain == AVFoundationErrorDomain else { return false }
        return ns.code == AVError.Code.fileFormatNotRecognized.rawValue   // -11828, "Cannot Open"
    }

    private static func hdrFallbackTriggerError(_ error: NSError?) -> NSError? {
        guard let error else { return nil }
        if error.domain == "CoreMediaErrorDomain" { return error }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == "CoreMediaErrorDomain" {
            return underlying
        }
        return error
    }

    private func hdrFallbackAdmissionEvidence(for item: AVPlayerItem) -> DVPlaybackPolicy.HDRFallbackAdmissionEvidence {
        // A failure can arrive between the 250 ms observer ticks. Sample all existing display evidence on the
        // exact failed item at this irreversible edge, so a picture that already reached the layer, track, or
        // video output permanently closes the fallback gate before we inspect the error log.
        let seconds = item.currentTime().seconds
        _ = latchPlayableVideoFrame(atClock: seconds.isFinite ? seconds : 0)
        let errorLogEvents = item.errorLog()?.events.map {
            DVPlaybackPolicy.HDRFallbackErrorLogEvent(
                errorDomain: $0.errorDomain,
                errorStatusCode: $0.errorStatusCode,
                uri: $0.uri
            )
        } ?? []
        return DVPlaybackPolicy.HDRFallbackAdmissionEvidence(
            videoFrameEverProduced: videoFrameEverProduced
                || mountDVPictureProof.hasProof(for: playbackMountIdentity),
            errorLogEvents: errorLogEvents
        )
    }

    /// Replace a rejected DV item with one explicit HDR-only item on the same healthy remux mount. The logical
    /// load token and remux stay alive; exact-item generation advances so late callbacks from the DV item are
    /// ignored. The playhead, requested rate and current media selections are restored on the replacement.
    private func retryFreshHDRItemOnHealthyMount(
        error: NSError?,
        allowRemoteCapabilityRefresh: Bool = true,
        onUnavailable: @escaping @MainActor () -> Void
    ) -> Bool {
        guard !fatalErrorEmitted, nativeMediaAdmission?() != false else { return false }
        let trigger = Self.hdrFallbackTriggerError(error)
        let mountHealthy = remuxHLSServer?.isMountHealthy
            ?? remuxRemoteMount?.isMountHealthy ?? false
        let fallbackAvailable = remuxHLSServer?.supportsHDRFallback
            ?? remuxRemoteMount?.supportsHDRFallback ?? false
        guard let failedItem = item,
              player.currentItem === failedItem,
              let primaryURL = (failedItem.asset as? AVURLAsset)?.url,
              let primaryInitURL = DVPlaybackPolicy.primaryInitURL(from: primaryURL) else { return false }
        let admissionEvidence = hdrFallbackAdmissionEvidence(for: failedItem)
        guard DVPlaybackPolicy.shouldAttemptHDRFallback(
            dolbyVision: contentIsDolbyVision,
            remuxMounted: isRemuxMounted,
            mountHealthy: mountHealthy,
            // Validate every immutable gate first. A hosted capability may still be absent only because the
            // client's cached status predates init surgery, which is resolved below by one authoritative poll.
            fallbackAvailable: true,
            alreadyAttempted: hdrFallbackRetried,
            mountHasProducedDVPicture: mountDVPictureProof.hasProof(for: playbackMountIdentity),
            errorDomain: trigger?.domain,
            errorCode: trigger?.code ?? 0,
            evidence: admissionEvidence,
            primaryInitURL: primaryInitURL
        ) else {
            if contentIsDolbyVision,
               isRemuxMounted,
               mountHealthy,
               !hdrFallbackRetried,
               trigger?.domain == "CoreMediaErrorDomain",
               trigger?.code == -12927 {
                DiagnosticsLog.log(
                    "dv",
                    "refused HDR fallback for CoreMedia -12927: no pre-frame primary init.mp4 error-log proof frames=\(admissionEvidence.videoFrameEverProduced) events=\(admissionEvidence.errorLogEvents.count)")
            }
            return false
        }

        if !fallbackAvailable {
            guard allowRemoteCapabilityRefresh, let remote = remuxRemoteMount else { return false }
            if hdrFallbackCapabilityRefreshTask != nil { return true }
            guard player.currentItem === failedItem,
                  let loadToken = activeLoadToken else { return false }
            let failedGeneration = itemGeneration
            DiagnosticsLog.log(
                "dv",
                "hosted HDR recovery capability was stale or unavailable at -12927 -> bounded authoritative refresh")
            hdrFallbackCapabilityRefreshTask = Task { @MainActor [weak self] in
                let becameAvailable = await remote.awaitHDRFallbackCapability()
                guard let self, !Task.isCancelled,
                      self.pendingLoadIsCurrent(
                        loadToken: loadToken,
                        generation: failedGeneration),
                      self.item === failedItem,
                      self.player.currentItem === failedItem,
                      self.remuxRemoteMount === remote else { return }
                self.hdrFallbackCapabilityRefreshTask = nil
                guard !self.hdrFallbackRetried,
                      !self.fatalErrorEmitted else { return }
                guard becameAvailable else {
                    DiagnosticsLog.log(
                        "dv",
                        "hosted HDR recovery capability did not become authoritative -> original fatal path")
                    onUnavailable()
                    return
                }
                guard self.retryFreshHDRItemOnHealthyMount(
                    error: error,
                    allowRemoteCapabilityRefresh: false,
                    onUnavailable: onUnavailable) else {
                    DiagnosticsLog.log(
                        "dv",
                        "hosted HDR recovery capability refreshed but retry identity no longer qualified -> original fatal path")
                    onUnavailable()
                    return
                }
            }
            return true
        }

        hdrFallbackCapabilityRefreshTask?.cancel()
        hdrFallbackCapabilityRefreshTask = nil
        let currentItem = failedItem
        guard let fallbackURL = DVPlaybackPolicy.hdrFallbackMasterURL(from: primaryURL),
           let loadToken = activeLoadToken else { return false }
        if remountPendingSeekIfOutsideWindow() {
            return true
        }

        // Capture before groups and the current item are retired. If an audio replacement already owns an
        // intent, this refreshes that same value and preserves any newest choice made while groups were empty.
        var recoveryIntent = beginPlaybackRemountIntent(from: currentItem)
        if let pendingSeek { recoveryIntent.updateSourceSeconds(pendingSeek) }
        pendingPlaybackIntent = recoveryIntent
        hdrFallbackRetried = true
        usingHDRFallbackItem = true
        DiagnosticsLog.log(
            "dv",
            "healthy DV item rejected CoreMedia -12927 -> one fresh HDR-only item at \(fallbackURL.lastPathComponent), sourceTime=\(String(format: "%.3f", playbackPositionSeconds))s")
        VXProbe.log(
            "dv",
            "DV item -12927 on healthy mount -> ONE explicit HDR-only recovery item before demote")

        invalidateSeekRequests()
        teardownObservers()
        player.pause()
        isReady = false; didStart = false; pendingSeek = nil; fatalErrorEmitted = false
        videoFrameEverProduced = false; preferredPeakBitRatePinned = false
        forwardBufferCouplingFirstFrameUptime = nil
        audioOverBlackSince = 0; audioOverBlackFired = false
        stallEpisode.reset()
        audioGroup = nil; subGroup = nil; audioTracks = []; subTracks = []
        selectionTopologyGeneration = nil
        selectionRefreshState.reset()

        retireSubtitleAlignment(cause: .successor)
        let freshItem = AVPlayerItem(asset: AVURLAsset(url: fallbackURL))
        advanceContributionItemGeneration()
        midPlaybackRecoveryBudget.reset(for: playbackMountIdentity)
        lastMidPlaybackRecoveryProgress = nil
        midPlaybackRecoveryProgressGeneration = nil
        resetSurfaceStallEvidence()
        terminalLatch.reset(generation: itemGeneration)
        deferredTerminal.reset(generation: itemGeneration)
        if remuxRemoteMount != nil {
            remuxRemoteItemGeneration = itemGeneration
        }
        mountDVPictureProof.beginItem(
            mountIdentity: playbackMountIdentity,
            itemGeneration: itemGeneration)
        audioReplacement?.bind(to: itemGeneration)
        pendingPlaybackIntent?.bind(
            generation: itemGeneration,
            mountIdentity: playbackMountIdentity)
        item = freshItem
        freshItem.preferredForwardBufferDuration =
            VortXRemuxForwardBufferPolicy.preferredDuration(
                mount: forwardBufferMount,
                hasProducedFirstFrame: false)
        videoOutput = preparePreviewOutput(
            for: freshItem, dolbyVision: remuxHLSServer?.signaling?.dolbyVision == true
                || remuxRemoteMount?.carriesDolbyVision == true)

        #if os(tvOS)
        // A hosted server is a Mac, so it cannot switch the Apple TV panel when this master is requested.
        // The client already cached the host's classify result and applies the compatible base-layer mode
        // before attaching the fresh item. The local server performs the same request inside serveMaster.
        if let remote = remuxRemoteMount, remote.authoritativeFrameRate > 0,
           remote.videoWidth > 0, remote.videoHeight > 0 {
            let recoveryRange = DVPlaybackPolicy.hdrFallbackDisplayRange(videoRange: remote.videoRange)
            HDRDisplayMode.request(
                recoveryRange == .hlg ? .hlg : .hdr10,
                fps: remote.authoritativeFrameRate,
                width: remote.videoWidth,
                height: remote.videoHeight,
                in: nil)
        }
        #endif

        replaceContributionPlayerItem(with: freshItem)
        publishSubtitleContributionLoad(for: loadToken)
        armReplacementReadyDeadline(for: freshItem, loadToken: loadToken)
        observe(freshItem, loadToken: loadToken)
        if freshItem.status != .unknown { handleStatus(freshItem, loadToken: loadToken) }
        return true
    }

    /// AVPlayer can report item-end at the current edge of a still-growing HLS playlist. Replace only the item,
    /// never the healthy producer, and carry the same DV/HDR route, source playhead and media selections. One
    /// replacement is allowed until sustained playback proves recovery, so a stuck playlist cannot loop.
    private func retryFreshItemOnHealthyMount(reason: String,
                                               claimsPublishedTailRetry: Bool,
                                               finalizedReceipt: EventOwnedRecoveryReceipt? = nil) -> Bool {
        guard nativeMediaAdmission?() != false else { return false }
        // A completed producer can still have unplayed media. Only the exact deferred consumer receipt
        // and a retained, nonterminal playhead may admit this exception to the growing-mount requirement.
        let canResumeFinalized: Bool
        if let finalizedReceipt, let currentItem = item,
           eventReceiptStillOwnsCurrentItem(finalizedReceipt, item: currentItem),
           remuxHLSServer != nil {
            let bounds = mountedPlayerWindowBounds
            canResumeFinalized = VortXRemuxItemEndPolicy.canResumeFinalizedWindow(
                position: currentItem.currentTime().seconds,
                servedStart: bounds.servedStart, producedEdge: bounds.producedEdge)
        } else {
            canResumeFinalized = false
        }
        guard (!claimsPublishedTailRetry || !publishedTailRecoveryBudget.used),
              remuxHLSServer?.isMountHealthy == true || remuxRemoteMount?.isMountHealthy == true,
              let progress = remuxMountProgress,
              progress.initPublished,
              !progress.ended || canResumeFinalized,
              !progress.failed,
              let currentItem = item,
              player.currentItem === currentItem,
              let playlistURL = (currentItem.asset as? AVURLAsset)?.url,
              let loadToken = activeLoadToken else { return false }

        if remountPendingSeekIfOutsideWindow() { return true }
        pendingPlaybackIntent = beginPlaybackRemountIntent(from: currentItem)
        if claimsPublishedTailRetry { publishedTailRecoveryBudget.claim() }
        DiagnosticsLog.log(
            "avplayer",
            "healthy remux \(reason) -> same-mount item replacement "
                + "sourceTime=\(String(format: "%.3f", playbackPositionSeconds))s "
                + "segments=\(progress.segmentCount) bytes=\(progress.producedBytes)")

        invalidateSeekRequests()
        teardownObservers()
        player.pause()
        isReady = false; didStart = false; pendingSeek = nil; fatalErrorEmitted = false
        videoFrameEverProduced = false; preferredPeakBitRatePinned = false
        forwardBufferCouplingFirstFrameUptime = nil
        audioOverBlackSince = 0; audioOverBlackFired = false
        stallEpisode.reset()
        audioGroup = nil; subGroup = nil; audioTracks = []; subTracks = []
        selectionTopologyGeneration = nil
        selectionRefreshState.reset()
        disableExternalSubtitle(discardingCues: false)

        let freshItem = AVPlayerItem(asset: AVURLAsset(url: playlistURL))
        advanceContributionItemGeneration()
        mountDVPictureProof.beginItem(
            mountIdentity: playbackMountIdentity,
            itemGeneration: itemGeneration)
        midPlaybackRecoveryBudget.reset(for: playbackMountIdentity)
        lastMidPlaybackRecoveryProgress = nil
        midPlaybackRecoveryProgressGeneration = nil
        resetSurfaceStallEvidence()
        terminalLatch.reset(generation: itemGeneration)
        deferredTerminal.reset(generation: itemGeneration)
        deferredEventOwnedRecovery = nil
        if remuxRemoteMount != nil {
            remuxRemoteItemGeneration = itemGeneration
        }
        audioReplacement?.bind(to: itemGeneration)
        pendingPlaybackIntent?.bind(
            generation: itemGeneration,
            mountIdentity: playbackMountIdentity)
        item = freshItem
        freshItem.preferredForwardBufferDuration =
            VortXRemuxForwardBufferPolicy.preferredDuration(
                mount: forwardBufferMount,
                hasProducedFirstFrame: false)
        videoOutput = preparePreviewOutput(
            for: freshItem, dolbyVision: remuxHLSServer?.signaling?.dolbyVision == true
                || remuxRemoteMount?.carriesDolbyVision == true)
        replaceContributionPlayerItem(with: freshItem)
        publishSubtitleContributionLoad(for: loadToken)
        armReplacementReadyDeadline(for: freshItem, loadToken: loadToken)
        observe(freshItem, loadToken: loadToken)
        if freshItem.status != .unknown { handleStatus(freshItem, loadToken: loadToken) }
        return true
    }

    /// `-1008` and a premature item end begin at a *specific* item, load and remux mount. The later poll must
    /// prove that this exact owner remains mounted before it can consume a fresh-item budget.
    private func makeEventOwnedRecoveryReceipt(
        for eventItem: AVPlayerItem,
        loadToken: PlayerLoadToken,
        allowFinalized: Bool = false
    ) -> EventOwnedRecoveryReceipt? {
        guard activeLoadToken == loadToken,
              item === eventItem,
              player.currentItem === eventItem,
              remuxHLSServer?.isMountHealthy == true,
              let progress = remuxMountProgress,
              progress.initPublished,
              !progress.ended || allowFinalized,
              !progress.failed,
              let publishedURL = localRemuxPlaylistURL,
              let eventURL = (eventItem.asset as? AVURLAsset)?.url,
              eventURL == publishedURL else { return nil }
        return EventOwnedRecoveryReceipt(
            loadToken: loadToken,
            generation: itemGeneration,
            mountIdentity: playbackMountIdentity,
            seekRequestID: seekRequestGeneration,
            progress: progress)
    }

    private func eventReceiptStillOwnsCurrentItem(
        _ receipt: EventOwnedRecoveryReceipt,
        item eventItem: AVPlayerItem
    ) -> Bool {
        activeLoadToken == receipt.loadToken
            && item === eventItem
            && player.currentItem === eventItem
            && itemGeneration == receipt.generation
            && playbackMountIdentity == receipt.mountIdentity
            && seekRequestGeneration == receipt.seekRequestID
            && !fatalErrorEmitted
            && !terminalLatch.hasEmitted
            && localRemuxPlaylistURL == (eventItem.asset as? AVURLAsset)?.url
    }

    /// Producer completion does not finish the viewer's episode. An exact deferred consumer receipt may
    /// resume retained media on the same finalized playlist; only an actual tail position authorizes EOF.
    private func resumeFinalizedEvent(
        receipt: EventOwnedRecoveryReceipt,
        eventItem: AVPlayerItem,
        terminal: VortXPlaybackEndNotificationPolicy.Terminal,
        claimsPublishedTailRetry: Bool
    ) {
        guard playbackRequested, eventReceiptStillOwnsCurrentItem(receipt, item: eventItem) else { return }
        let bounds = mountedPlayerWindowBounds
        let position = eventItem.currentTime().seconds
        if VortXRemuxItemEndPolicy.canResumeFinalizedWindow(
            position: position, servedStart: bounds.servedStart, producedEdge: bounds.producedEdge) {
            if retryFreshItemOnHealthyMount(
                reason: "paused consumer resumed finalized playlist",
                claimsPublishedTailRetry: claimsPublishedTailRetry, finalizedReceipt: receipt) {
                emit(MPVProperty.pause, false)
                return
            }
        } else if VortXRemuxItemEndPolicy.isAtFinalizedEdge(
            position: position, producedEdge: bounds.producedEdge) {
            deliverTerminal(.eof, loadToken: receipt.loadToken, generation: receipt.generation)
            return
        }
        // An evicted/unreadable position or failed recovery is an error, never proof to skip the episode.
        deliverTerminal(terminal, loadToken: receipt.loadToken, generation: receipt.generation)
    }

    /// Wait through more than one segment-publication cadence. A new segment admits a same-mount item
    /// immediately; otherwise a byte-budget-parked producer may still use a rich existing HLS window at the
    /// bounded deadline. A genuinely starved or input-opening mount never spends a destructive replacement.
    private func pausedExpiryAdmitsImmediateReplacement(_ item: AVPlayerItem) -> Bool {
        guard let progress = remuxMountProgress, progress.initPublished, !progress.failed else { return false }
        let bounds = mountedPlayerWindowBounds
        let playerSeconds = item.currentTime().seconds
        return AVPlayerEventRecoveryPolicy.admitsFreshItem(
            producerAdvanced: false,
            inputOpenInFlight: progress.inputOpenInFlight,
            publishedAheadSeconds: playerSeconds.isFinite ? max(0, bounds.producedEdge - playerSeconds) : 0,
            publishedWindowSeconds: bounds.servedStart.map { max(0, bounds.producedEdge - $0) } ?? 0)
    }

    private func scheduleEventOwnedRecovery(
        receipt: EventOwnedRecoveryReceipt,
        eventItem: AVPlayerItem,
        terminal: VortXPlaybackEndNotificationPolicy.Terminal,
        reason: String,
        claimsPublishedTailRetry: Bool
    ) -> Bool {
        guard eventOwnedRecoveryTask == nil,
              eventReceiptStillOwnsCurrentItem(receipt, item: eventItem) else { return false }
        eventOwnedRecoveryTask = Task { @MainActor [weak self, weak eventItem] in
            guard let self else { return }
            let deadline = ProcessInfo.processInfo.systemUptime
                + AVPlayerEventRecoveryPolicy.observationWindowSeconds
            defer {
                // `loadFile`/`stop` clear this before a replacement can install another task. Do not erase a
                // newer item's task if this canceled callback wakes after that ownership transition.
                if self.activeLoadToken == receipt.loadToken,
                   self.itemGeneration == receipt.generation,
                   self.playbackMountIdentity == receipt.mountIdentity,
                   self.seekRequestGeneration == receipt.seekRequestID {
                    self.eventOwnedRecoveryTask = nil
                }
            }
            while !Task.isCancelled {
                guard let eventItem,
                      self.eventReceiptStillOwnsCurrentItem(receipt, item: eventItem),
                      let current = self.remuxMountProgress,
                      current.initPublished else { return }
                guard self.playbackRequested else {
                    self.deferredEventOwnedRecovery = DeferredEventOwnedRecovery(
                        receipt: receipt,
                        terminal: terminal,
                        reason: reason,
                        claimsPublishedTailRetry: claimsPublishedTailRetry)
                    return
                }
                if current.failed {
                    self.deliverTerminal(.error(self.remuxHLSServer?.terminalFailureReason
                        ?? VortXRemuxItemEndPolicy.producerFailedReason),
                        loadToken: receipt.loadToken, generation: receipt.generation)
                    return
                }
                if current.ended {
                    self.eventOwnedRecoveryTask = nil
                    self.resumeFinalizedEvent(receipt: receipt, eventItem: eventItem,
                        terminal: terminal, claimsPublishedTailRetry: claimsPublishedTailRetry)
                    return
                }
                let bounds = self.mountedPlayerWindowBounds
                let playerSeconds = eventItem.currentTime().seconds
                let publishedAhead = playerSeconds.isFinite
                    ? max(0, bounds.producedEdge - playerSeconds)
                    : 0
                let publishedWindow = bounds.servedStart.map {
                    max(0, bounds.producedEdge - $0)
                } ?? 0
                let playlistAdvanced = self.playlistAdvanced(current, after: receipt.progress)
                let timedOut = ProcessInfo.processInfo.systemUptime >= deadline
                // Keep the policy's input-open exclusion at the integration boundary. A new closed playlist
                // segment may admit immediately; byte activity inside an open segment cannot. The rich-window
                // fallback remains available only after the full bounded observation interval.
                let admitted = !current.inputOpenInFlight && (playlistAdvanced || (timedOut
                    && AVPlayerEventRecoveryPolicy.admitsFreshItem(
                        producerAdvanced: false,
                        inputOpenInFlight: current.inputOpenInFlight,
                        publishedAheadSeconds: publishedAhead,
                        publishedWindowSeconds: publishedWindow)))
                if admitted {
                    self.eventOwnedRecoveryTask = nil
                    guard self.playbackRequested,
                          self.eventReceiptStillOwnsCurrentItem(receipt, item: eventItem),
                          self.retryFreshItemOnHealthyMount(
                            reason: reason,
                            claimsPublishedTailRetry: claimsPublishedTailRetry) else {
                        self.deliverTerminal(terminal, loadToken: receipt.loadToken, generation: receipt.generation)
                        return
                    }
                    return
                }
                guard !timedOut else {
                    self.deliverTerminal(terminal, loadToken: receipt.loadToken, generation: receipt.generation)
                    return
                }
                try? await Task.sleep(for: AVPlayerEventRecoveryPolicy.observationPollInterval)
            }
        }
        return true
    }

    /// CoreMedia `-1008` is a consumer receipt, not proof that a fresh item is useful. Its event-local
    /// observation owns an exact snapshot, rather than borrowing the optional surface-watchdog baseline.
    private func scheduleCoreMediaResourceUnavailableRecovery(
        failedItem: AVPlayerItem,
        loadToken: PlayerLoadToken
    ) -> Bool {
        guard let receipt = makeEventOwnedRecoveryReceipt(for: failedItem, loadToken: loadToken) else {
            return false
        }
        if !playbackRequested {
            deferredEventOwnedRecovery = DeferredEventOwnedRecovery(
                receipt: receipt,
                terminal: .error(failedItem.error?.localizedDescription ?? "Playback failed"),
                reason: "CoreMedia resource-unavailable after event-owned corroboration",
                claimsPublishedTailRetry: false)
            return true
        }
        return scheduleEventOwnedRecovery(
            receipt: receipt,
            eventItem: failedItem,
            terminal: .error(failedItem.error?.localizedDescription ?? "Playback failed"),
            reason: "CoreMedia resource-unavailable after event-owned corroboration",
            claimsPublishedTailRetry: false)
    }

    private func playlistAdvanced(
        _ current: VortXMKVRemuxStream.MountProgress,
        after previous: VortXMKVRemuxStream.MountProgress
    ) -> Bool {
        AVPlayerEventRecoveryPolicy.playlistAdvanced(
            from: .init(
                producedBytes: previous.producedBytes,
                inputBytesRead: previous.inputBytesRead,
                segmentCount: previous.segmentCount,
                initPublished: previous.initPublished,
                signalingPublished: previous.signalingPublished),
            to: .init(
                producedBytes: current.producedBytes,
                inputBytesRead: current.inputBytesRead,
                segmentCount: current.segmentCount,
                initPublished: current.initPublished,
                signalingPublished: current.signalingPublished))
    }

    /// An item-end on a growing playlist is only a consumer edge. It receives the same exact event receipt as
    /// `-1008`, never a surface-watchdog baseline that may be absent during ordinary growing-tail playback.
    private func schedulePublishedTailRecovery(
        endedItem: AVPlayerItem,
        loadToken: PlayerLoadToken
    ) -> Bool {
        guard let receipt = makeEventOwnedRecoveryReceipt(for: endedItem, loadToken: loadToken) else {
            return false
        }
        if !playbackRequested {
            deferredEventOwnedRecovery = DeferredEventOwnedRecovery(
                receipt: receipt,
                terminal: .error(VortXRemuxItemEndPolicy.prematureEndReason),
                reason: "published-tail recovery after event-owned corroboration",
                claimsPublishedTailRetry: true)
            return true
        }
        return scheduleEventOwnedRecovery(
            receipt: receipt,
            eventItem: endedItem,
            terminal: .error(VortXRemuxItemEndPolicy.prematureEndReason),
            reason: "published-tail recovery after event-owned corroboration",
            claimsPublishedTailRetry: true)
    }

    private func refreshPendingIntentTransport() {
        if var intent = pendingPlaybackIntent {
            intent.updateTransport(
                playbackRequested: playbackRequested,
                requestedRate: requestedRate)
            pendingPlaybackIntent = intent
        }
        if var intent = pendingMediaSelectionIntent {
            intent.updateTransport(
                playbackRequested: playbackRequested,
                requestedRate: requestedRate)
            pendingMediaSelectionIntent = intent
        }
    }

    /// A choice made while AVFoundation is still discovering groups must reach both the replacement's
    /// position transaction and its later selection continuation.  The latter has already released transport,
    /// so refresh its source clock before carrying it into any future replacement.
    private func updatePendingSelectionIntent(
        _ update: (inout PlaybackIntentPolicy.Intent) -> Void
    ) {
        if var intent = pendingPlaybackIntent {
            update(&intent)
            pendingPlaybackIntent = intent
        }
        if var intent = pendingMediaSelectionIntent {
            intent.updateSourceSeconds(playbackPositionSeconds)
            intent.updateTransport(playbackRequested: playbackRequested, requestedRate: requestedRate)
            update(&intent)
            pendingMediaSelectionIntent = intent
        }
    }

    /// Promote a selection continuation only when a new item is actually being mounted.  Ordinary post-ready
    /// seeks keep acting on the live item; this prevents an old remount target from becoming authoritative.
    private func beginPlaybackRemountIntent(from currentItem: AVPlayerItem?) -> PlaybackIntentPolicy.Intent {
        let intent = capturePlaybackIntent(from: currentItem)
        pendingMediaSelectionIntent = nil
        pendingPlaybackIntent = intent
        return intent
    }

    /// A seek can arrive while hosted HDR capability is being refreshed on a failed item. Once the refresh
    /// completes, a target outside that mount's produced window must start a replacement remux rather than be
    /// clamped onto the old edge by the fresh HDR-only item.
    private func remountPendingSeekIfOutsideWindow() -> Bool {
        guard isRemuxMounted else { return false }
        let target = pendingSeek ?? pendingRequestedSourcePositionSeconds ?? playbackPositionSeconds
        let sourceDuration = remuxHLSServer?.sourceDurationSeconds
            ?? remuxRemoteMount?.sourceDurationSeconds ?? remuxLoader?.sourceDurationSeconds
        let mountedWindow = mountedPlayerWindowBounds
        switch RemuxResumePolicy.mountedSeekAction(
            sourceSeconds: target,
            origin: remuxTimelineOrigin,
            authoritativeSourceDurationSeconds: sourceDuration,
            playerDurationSeconds: item?.duration.seconds ?? 0,
            servedStartPlayerSeconds: mountedWindow.servedStart,
            producedEdgePlayerSeconds: mountedWindow.producedEdge,
            finalized: remuxHLSServer?.hasServedFinalVideoWindow(endingAt: mountedWindow.producedEdge) == true,
            restoringMountTarget: restoringSeekMountTarget) {
        case .seekPlayer:
            return false
        case .remountAtSource(let sourceSeconds):
            return remountForSeek(sourceSeconds: sourceSeconds)
        }
    }

    /// Apply only the controller's live committed transport. Remount snapshots restore playhead and media
    /// selections, but a snapshot must never replay transport captured before a later user action.
    private func applyCommittedTransport() {
        switch PlaybackIntentPolicy.committedTransportAction(
            playbackRequested: playbackRequested,
            requestedRate: requestedRate) {
        case .play(let rate):
            #if os(tvOS)
            guard !displayHold.isHolding else { return }
            #endif
            // Explicit play() then pin the rate. Direct mounts keep prompt-start behavior; remux mounts wait
            // only for their explicit bounded startup policy.
            player.play()
            player.rate = rate
        case .pause:
            player.pause()
        }
    }

    /// One line per transport call, carrying the committed intent, the requested rate, AVPlayer's own
    /// timeControlStatus and whether a replacement intent is outstanding. The Beta 13 remount was read from a
    /// device log in which play(), pause(), togglePause() and setSpeed() wrote NOTHING at all, so a press that
    /// reached the engine could not be told from one that never arrived. This is the receipt for the press.
    private func logTransport(_ call: String) {
        DiagnosticsLog.log(
            "avplayer",
            "\(call) playbackRequested=\(playbackRequested) requestedRate=\(requestedRate) "
                + "tcs=\(player.timeControlStatus.rawValue) pendingIntent=\(pendingPlaybackIntent != nil)")
    }

    func play() {
        playbackRequested = true
        #if os(tvOS)
        _ = displayHold.updateIntent(paused: false)
        #endif
        refreshPendingIntentTransport()
        if let loadToken = activeLoadToken,
           let deferred = deferredTerminal.consume(generation: itemGeneration) {
            // A paused item has already reached its terminal state. Deliver the exact receipt now rather than
            // issuing play() against an ended AVPlayerItem, which can restart or race the episode transition.
            deliverTerminal(deferred, loadToken: loadToken, generation: itemGeneration)
            logTransport("play -> delivered deferred terminal")
            return
        }
        if let deferred = deferredEventOwnedRecovery, let currentItem = item,
           !eventReceiptStillOwnsCurrentItem(deferred.receipt, item: currentItem) {
            deferredEventOwnedRecovery = nil
        }
        if let deferred = deferredEventOwnedRecovery,
           let currentItem = item,
           let loadToken = activeLoadToken {
            deferredEventOwnedRecovery = nil
            switch currentRemuxItemEndDecision() {
            case .contentEOF:
                resumeFinalizedEvent(receipt: deferred.receipt, eventItem: currentItem,
                    terminal: deferred.terminal, claimsPublishedTailRetry: deferred.claimsPublishedTailRetry)
            case .remuxFailure(let reason):
                deliverTerminal(.error(reason), loadToken: loadToken, generation: itemGeneration)
                logTransport("play -> deferred event became producer failure")
            case .recoverablePublishedTail:
                let ownsDeferred = deferred.receipt.loadToken == loadToken
                    && deferred.receipt.generation == itemGeneration
                    && deferred.receipt.mountIdentity == playbackMountIdentity
                // The expired playlist only advances once the playhead does, so the observation window
                // below can never see progress here; it would only delay a resume the window can serve.
                if ownsDeferred, deferred.reason == Self.pausedExpiryRecoveryReason,
                   pausedExpiryAdmitsImmediateReplacement(currentItem),
                   retryFreshItemOnHealthyMount(reason: deferred.reason,
                                                claimsPublishedTailRetry: deferred.claimsPublishedTailRetry) {
                    logTransport("play -> replaced paused-expired item without observation wait")
                    emit(MPVProperty.pause, false)
                    return
                }
                if ownsDeferred,
                   scheduleEventOwnedRecovery(
                    receipt: deferred.receipt,
                    eventItem: currentItem,
                    terminal: deferred.terminal,
                    reason: deferred.reason,
                    claimsPublishedTailRetry: deferred.claimsPublishedTailRetry) {
                    logTransport("play -> resumed deferred event-owned recovery observation")
                    // Recovery may wait at rate zero before replacing the item, so KVO cannot publish
                    // this Play intent. Keep the chrome/toggle state in sync with the ordinary Play path.
                    emit(MPVProperty.pause, false)
                    return
                }
                deliverTerminal(
                    deferred.terminal,
                    loadToken: loadToken,
                    generation: itemGeneration)
                logTransport("play -> deferred event recovery unavailable")
            }
            return
        }
        if pendingPlaybackIntent != nil {
            logTransport("play -> deferred until recovery restoration")
            emit(MPVProperty.pause, false)
            return
        }
        #if os(tvOS)
        if displayHold.isHolding {
            emit(MPVProperty.pause, false)
            return
        }
        #endif
        player.rate = requestedRate
        logTransport("play")
        // OPTIMISTIC TRANSPORT PUBLISH. The chrome's pause glyph hangs off this property, and its only other
        // producer is the timeControlStatus KVO -- which CANNOT fire during a remount, because the player is
        // already sitting at rate 0 / .paused and nothing changes for it to observe. A press then left the OSD
        // showing the opposite state for as long as the replacement took. Publish the committed intent here,
        // where the press is known. The KVO still reports genuine system-driven changes and is guarded (see
        // `observe`) so it can never contradict an outstanding intent mid-remount.
        emit(MPVProperty.pause, false)
    }
    func pause() {
        playbackRequested = false
        #if os(tvOS)
        _ = displayHold.updateIntent(paused: true)
        #endif
        bufferedWait.end()
        // A deliberate pause is an intent boundary, not a frozen-consumer receipt. Any later Play observes a
        // fresh surface interval and can never spend a recovery from before the pause.
        resetSurfaceStallEvidence()
        refreshPendingIntentTransport()
        player.pause()
        logTransport("pause")
        emit(MPVProperty.pause, true)   // see play(): the KVO cannot cover a press made during a remount
    }
    func togglePause() {
        logTransport("togglePause")
        #if os(tvOS)
        if let paused = displayHold.requestedPause {
            paused ? play() : pause()
            return
        }
        #endif
        playbackRequested ? pause() : play()
    }

    /// Replace a forward-only remux with one whose input begins at the requested source second. This is the
    /// actual seek operation when the current HLS item has not produced, or no longer retains, that point.
    @discardableResult
    private func remountForSeek(sourceSeconds: Double) -> Bool {
        guard nativeMediaAdmission?() != false, let loadToken = activeLoadToken,
              let url = lastLoadURL,
              (isRemuxMounted || pendingRemuxGeneration != nil || remuxSeekRemountTarget != nil),
              !lastLoadLive else { return false }

        let requestedTarget = sourceSeconds.isFinite ? max(0, sourceSeconds) : 0
        guard !RemuxResumePolicy.ownsSeekMount(restoringSeekMountTarget, target: requestedTarget) else {
            return false
        }
        let mountOrigin = RemuxResumePolicy.originRequest(resumeSeconds: requestedTarget)
        var intent = beginPlaybackRemountIntent(from: item)
        intent.updateSourceSeconds(requestedTarget)
        pendingPlaybackIntent = intent
        remuxSeekRemountTarget = requestedTarget
        pendingSeek = nil
        configureResumeOrigin(seconds: mountOrigin)
        configureAudioSourceForNextLoad(selectedRemuxAudioSourceIndex)
        DiagnosticsLog.log(
            "avplayer",
            "seek outside mounted window -> source target \(String(format: "%.3f", requestedTarget))s "
                + "mount origin \(String(format: "%.3f", mountOrigin))s")
        _ = loadFile(
            url,
            headers: lastLoadHeaders,
            live: lastLoadLive,
            audioSidecar: nil,
            reusing: loadToken)
        // SEEK FEEDBACK. A seek outside the mounted window is a whole replacement mount, and for its entire
        // duration (12.9s in the Beta 13 device log) the engine published NOTHING: the heartbeat still read
        // player=playing while the picture sat frozen on the pre-seek frame, so the wait looked like a hang.
        // Publish the buffering state the chrome already renders as its spinner; readyToPlay clears it.
        // Emitted AFTER loadFile on purpose: `emit` captures `itemGeneration` and the replacement bumps it, so
        // an emit issued before the call would be discarded by its own generation guard. Skipped when the load
        // already failed fast (the chrome is demoting; a spinner on a dead mount would be noise).
        if !fatalErrorEmitted {
            emit(MPVProperty.pausedForCache, true, loadToken: loadToken)
        }
        return true
    }

    func seek(to seconds: Double) {
        if multipartPlayback?.seek(seconds, on: self) == true { return }
        seek(to: seconds, recoveryTicket: nil)
    }

    /// Recovery uses this exact path rather than a raw AVPlayer seek, so local-HLS preparation, the
    /// completion deadline, request epoch, and actual-landing publication remain one transaction.
    private func seek(
        to seconds: Double,
        recoveryTicket: AVPlayerRecoverySettlementPolicy.RecoverySeekTicket?
    ) {
        guard seconds.isFinite else { return }
        if let recoveryTicket {
            guard recoverySeekSettlement.owns(recoveryTicket) else { return }
        } else {
            if !RemuxResumePolicy.ownsSeekMount(restoringSeekMountTarget, target: seconds) {
                restoringSeekMountTarget = nil
            }
            // A viewer seek is newer intent than a remount restore, even if the old AVFoundation completion
            // arrives later. `supersedeSeekRequest` below fences its native work and HLS receipt ownership.
            recoverySeekSettlement.supersede()
        }
        bufferedWait.end()
        let seekRequestID = supersedeSeekRequest()
        if let recoveryTicket,
           !recoverySeekSettlement.bind(requestID: seekRequestID, ticket: recoveryTicket) {
            return
        }
        eventOwnedRecoveryTask?.cancel()
        eventOwnedRecoveryTask = nil
        deferredEventOwnedRecovery = nil
        deferredTerminal.discardEOF(generation: itemGeneration)
        resetSurfaceStallEvidence()
        if var intent = pendingPlaybackIntent {
            intent.updateSourceSeconds(seconds)
            pendingPlaybackIntent = intent
        }
        if var intent = pendingMediaSelectionIntent {
            // Keep only the selection continuation current; the ready item below still receives this seek
            // directly and is never put back behind group discovery.
            intent.updateSourceSeconds(seconds)
            pendingMediaSelectionIntent = intent
        }
        // A hosted -12927 capability refresh intentionally keeps the failed item mounted for a bounded interval.
        // AVPlayer cannot honor a seek on that failed item, so preserve the newest source-time intent for the
        // replacement setup rather than sending it into a dead clock.
        if hdrFallbackCapabilityRefreshTask != nil {
            // The capability-refresh completion takes a fresh snapshot from the still-mounted failed item.
            // Keep this separate override so that snapshot cannot replace the user's newer requested time.
            pendingSeek = seconds
            return
        }
        // A paused growing-tail failure has a dead AVPlayerItem even though its producer is healthy.
        // A newer seek replaces that item at the requested source time instead of replaying the old
        // tail recovery on Play or asking AVFoundation to seek a failed item.
        if item?.status == .failed,
           case .recoverablePublishedTail = currentRemuxItemEndDecision(),
           remountForSeek(sourceSeconds: seconds) {
            return
        }
        // Before the item is playable, remember the target and apply it on ready (covers the chrome's
        // resume seek issued right after loadFile, which AVPlayer would otherwise drop).
        guard isReady else {
            if let remountTarget = remuxSeekRemountTarget {
                if RemuxResumePolicy.pendingMountNeedsRetarget(
                    requestedSourceSeconds: seconds,
                    mountedSourceRequestSeconds: remountTarget
                ) {
                    _ = remountForSeek(sourceSeconds: seconds)
                }
                // `remuxSeekRemountTarget` is the sole owner of this replacement transaction. Even when its
                // exact source target sanitizes to a different input origin, an equal repeat belongs to this
                // mount and must not fall through to the generic pending-generation comparison below.
                return
            }
            if pendingRemuxGeneration != nil,
               RemuxResumePolicy.pendingMountNeedsRetarget(
                requestedSourceSeconds: seconds,
                mountedSourceRequestSeconds: currentLoadResumeOrigin),
               remountForSeek(sourceSeconds: seconds) {
                return
            }
            if pendingPlaybackIntent == nil { pendingSeek = seconds }
            return
        }
        let dur = item?.duration.seconds ?? 0
        // FORWARD-ONLY REMUX: keep an in-item seek only when the current HLS window serves the target. Anything
        // before the origin, behind an evicted seekable range, or after the produced edge opens a fresh remux at
        // that source second. This single chokepoint covers the scrubber, D-pad nudges, system transport,
        // chapters, and skip actions without issuing AVPlayer seeks into bytes that do not exist.
        let clamped: Double
        if isRemuxMounted {
            let sourceDuration = remuxHLSServer?.sourceDurationSeconds
                ?? remuxRemoteMount?.sourceDurationSeconds ?? remuxLoader?.sourceDurationSeconds
            let mountedWindow = mountedPlayerWindowBounds
            switch RemuxResumePolicy.mountedSeekAction(
                sourceSeconds: seconds,
                origin: remuxTimelineOrigin,
                authoritativeSourceDurationSeconds: sourceDuration,
                playerDurationSeconds: dur,
                servedStartPlayerSeconds: mountedWindow.servedStart,
                producedEdgePlayerSeconds: mountedWindow.producedEdge,
                finalized: remuxHLSServer?.hasServedFinalVideoWindow(endingAt: mountedWindow.producedEdge) == true,
                restoringMountTarget: restoringSeekMountTarget) {
            case .seekPlayer(let playerSeconds):
                clamped = playerSeconds
            case .remountAtSource(let sourceSeconds):
                if remountForSeek(sourceSeconds: sourceSeconds) {
                    return
                }
                clamped = RemuxResumePolicy.playerSeek(
                    sourceSeconds: sourceSeconds,
                    origin: remuxTimelineOrigin,
                    authoritativeSourceDurationSeconds: sourceDuration,
                    playerDurationSeconds: dur,
                    producedEdgePlayerSeconds: mountedWindow.producedEdge)
            }
        } else {
            clamped = (dur.isFinite && dur > 1) ? min(max(seconds, 0), max(dur - 1, 0)) : max(seconds, 0)
        }
        // Pre-ready targets above have not issued an AVPlayer seek. Fence only the actual admission/
        // seek transaction, otherwise a deferred or already-satisfied target would suppress EOF forever.
        if let server = remuxHLSServer {
            guard registerSeekAdmission(
                requestID: seekRequestID,
                server: server
            ) else { return }
            seekEndBoundary.begin(requestID: seekRequestID)
            armSeekCompletionDeadline(requestID: seekRequestID, sourceSeconds: seconds)
            let seekGeneration = itemGeneration
            let seekLoadToken = activeLoadToken
            preparedSeekTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled,
                      self?.seekRequestGeneration == seekRequestID,
                      self?.itemGeneration == seekGeneration,
                      self?.activeLoadToken == seekLoadToken else {
                    self?.cancelSeekAdmission(
                        requestID: seekRequestID,
                        server: server
                    )
                    return
                }
                let admitted = await server.prepareForSeek(
                    playerSeconds: clamped,
                    requestID: seekRequestID
                )
                guard let self,
                      !Task.isCancelled,
                      self.seekRequestGeneration == seekRequestID,
                      self.itemGeneration == seekGeneration,
                      self.activeLoadToken == seekLoadToken else {
                    self?.cancelSeekAdmission(
                        requestID: seekRequestID,
                        server: server
                    )
                    return
                }
                if !admitted {
                    self.cancelSeekAdmission(
                        requestID: seekRequestID,
                        server: server
                    )
                    if self.remountForSeek(sourceSeconds: seconds) {
                        return
                    }
                }
                self.commitPlayerSeek(
                    playerSeconds: clamped,
                    sourceSeconds: seconds,
                    requestID: seekRequestID,
                    preparedServer: admitted ? server : nil
                )
                if self.seekRequestGeneration == seekRequestID {
                    self.preparedSeekTask = nil
                }
            }
            return
        }
        armSeekCompletionDeadline(requestID: seekRequestID, sourceSeconds: seconds)
        commitPlayerSeek(playerSeconds: clamped, sourceSeconds: seconds, requestID: seekRequestID)
    }

    private func commitPlayerSeek(
        playerSeconds clamped: Double,
        sourceSeconds: Double,
        requestID: UInt64,
        preparedServer: VortXRemuxHLSServer? = nil
    ) {
        seekEndBoundary.begin(requestID: requestID)
        nativeStartupClock.beginSeek(generation: itemGeneration, requestID: requestID)
        let seekItem = item
        let seekGeneration = itemGeneration
        let seekLoadToken = activeLoadToken
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600)) {
            [weak self, weak preparedServer] finished in
            Task { @MainActor in
                guard let self,
                      self.seekRequestGeneration == requestID,
                      self.itemGeneration == seekGeneration,
                      self.item === seekItem,
                      self.activeLoadToken == seekLoadToken else {
                    if let self, let preparedServer {
                        self.cancelSeekAdmission(
                            requestID: requestID,
                            server: preparedServer
                        )
                    } else {
                        preparedServer?.cancelPreparedSeek(requestID: requestID)
                    }
                    return
                }
                self.seekCompletionTimeoutTask?.cancel()
                self.seekCompletionTimeoutTask = nil
                let landing = self.player.currentTime().seconds
                guard finished, landing.isFinite else {
                    // An interrupted current seek is not a successful landing. Retire its ownership
                    // before cancelling native work, then recover the requested source position using
                    // the same bounded path as the deadline. Stale callbacks above cannot enter here.
                    let recoveryRepair = self.recoverySeekSettlement.fail(requestID: requestID)
                    self.invalidateSeekRequests()
                    seekItem?.cancelPendingSeeks()
                    DiagnosticsLog.log("avplayer", "seek completion interrupted: restoring requested target")
                    let repairSourceSeconds = recoveryRepair?.sourceSeconds ?? sourceSeconds
                    if self.retryMountedLanding(repairSourceSeconds) { return }
                    if !self.remountForSeek(sourceSeconds: repairSourceSeconds), let seekLoadToken {
                        self.emitUnfinishedSeekFailure(sourceSeconds: repairSourceSeconds, loadToken: seekLoadToken)
                    }
                    return
                }
                self.seekEndBoundary.finish(requestID: requestID)
                self.nativeStartupClock.finishSeek(generation: seekGeneration, requestID: requestID)
                self.seekDestination.finish(ownership: self.seekDestinationOwnership)
                _ = self.recoverySeekSettlement.finish(requestID: requestID)
                self.restoringSeekMountTarget = nil
                if let preparedServer {
                    self.completeSeekAdmission(
                        requestID: requestID,
                        server: preparedServer,
                        playerSeconds: landing
                    )
                }
                // A paused clock may not tick again. Keep the chrome and cue on the actual landing,
                // exactly like the producer lead ledger, not the optimistic requested position.
                self.publishSeekPosition(playerSeconds: landing, positionSettled: true)
            }
        }
        publishSeekPosition(playerSeconds: clamped, positionSettled: false)
    }

    /// Preserve the existing pre-ready raw-seek behavior and recovery deadlines, but keep its in-flight
    /// target out of native startup evidence. Logical load tokens can survive item replacement.
    private func seekBeforeStart(playerSeconds: Double, item: AVPlayerItem, loadToken: PlayerLoadToken) {
        let generation = itemGeneration
        let requestID = seekRequestGeneration
        // An AirPlay change can replace this movie before the native clock
        // reaches its resume point. Remux preroll uses a different timeline.
        let directMovie = mountedNextVideo != nil && !isRemuxMounted
        if directMovie {
            seekDestination.record(sourceSeconds: playerSeconds, ownership: seekDestinationOwnership)
        }
        nativeStartupClock.beginSeek(generation: generation, requestID: requestID)
        player.seek(to: CMTime(seconds: max(playerSeconds, 0), preferredTimescale: 600)) { [weak self] finished in
            Task { @MainActor in
                guard let self, finished,
                      self.itemGeneration == generation,
                      self.seekRequestGeneration == requestID,
                      self.owns(item, loadToken: loadToken) else { return }
                if directMovie { self.seekDestination.finish(ownership: self.seekDestinationOwnership) }
                self.nativeStartupClock.finishSeek(generation: generation, requestID: requestID)
            }
        }
    }

    private func publishSeekPosition(playerSeconds: Double, positionSettled: Bool) {
        let reported = RemuxResumePolicy.presented(
            playerSeconds: playerSeconds,
            origin: remuxTimelineOrigin)
        if let item, let loadToken = activeLoadToken,
           owns(item, loadToken: loadToken) {
            emit(
                MPVProperty.timePos,
                PlayerTimePositionEvent(seconds: reported, loadToken: loadToken,
                                        positionSettled: positionSettled),
                loadToken: loadToken, seekRequestID: seekRequestGeneration
            )
        }
        updateSubtitleOverlay(atClock: reported)   // re-check the cue now; the observer is only ~4 Hz
    }
    func seek(by seconds: Double) {
        if multipartPlayback?.seek(seconds, on: self, relative: true) == true { return }
        seek(to: playbackPositionSeconds + seconds)
    }

    func setSpeed(_ speed: Double) {
        requestedRate = Float(speed)
        refreshPendingIntentTransport()
        if player.timeControlStatus != .paused { player.rate = requestedRate }
        logTransport("setSpeed")
    }

    private lazy var replayInterstitials = AVPlayerInterstitialEventMonitor(primaryPlayer: player)
    var replayMediaEligible: Bool {
        guard let item, player.currentItem === item, item.status == .readyToPlay,
              isReady, !lastLoadLive, !fatalErrorEmitted, !terminalLatch.hasEmitted,
              nativeMediaAdmission?() != false, !player.isExternalPlaybackActive else { return false }
        let position = item.currentTime().seconds
        return replayInterstitials.currentEvent == nil && replayAllowsSeek(from: position, through: position)
    }

    func replayAllowsSeek(from start: Double, through end: Double) -> Bool {
        guard let item, player.currentItem === item else { return false }
        return AVReplayPolicy.covers(item.seekableTimeRanges, from: start, through: end, remux: isRemuxMounted)
    }

    var replayTransportReady: Bool {
        replayMediaEligible && pendingRequestedSourcePositionSeconds == nil && playbackStartEvidence.positionSettled
    }

    var replayStepItem: AVPlayerItem? {
        guard replayTransportReady, !playbackRequested, player.timeControlStatus == .paused,
              let item, item.presentationSize.width > 0 else { return nil }
        return item
    }

    var replayAudioMuted: Bool { player.isMuted }

    /// Live playback position in SOURCE seconds. A resumed remux adds its achieved timeline origin; an
    /// unreadable pre-first-sample clock reports that origin instead of zero, protecting stored progress.
    var playbackPositionSeconds: Double {
        if let source = recoveryPinnedSourceSeconds { return source }
        return RemuxResumePolicy.presented(
            playerSeconds: player.currentTime().seconds,
            origin: remuxTimelineOrigin)
    }

    /// Newest source destination owned by an in-flight seek or replacement. Chrome fallback reads this before stop(),
    /// because stop correctly clears every engine transaction and cannot be the point at which resume is derived.
    var pendingRequestedSourcePositionSeconds: Double? {
        guard activeLoadToken != nil else { return nil }
        if let target = seekDestination.target(ownership: seekDestinationOwnership) { return target }
        if let pendingSeek, pendingSeek.isFinite { return max(0, pendingSeek) }
        return pendingPlaybackIntent?.sourceSeconds
    }

    /// Prefer the remux classifier when available. A native item can also supply a proven
    /// profile from its active video track. Capture this evidence before retiring the load.
    var dolbyVisionFallbackInfo: DVPlaybackPolicy.DolbyVisionFallbackInfo {
        guard activeLoadToken != nil else { return .unknown }
        guard let signaling = remuxHLSServer?.signaling, signaling.dolbyVision else { return nativeDVFallbackInfo }
        if signaling.videoCodec.hasPrefix("dvh1.05.") {
            // Profile 5: IPT-only Dolby Vision, no HDR10-compatible base layer.
            return DVPlaybackPolicy.DolbyVisionFallbackInfo(profile: 5, baseLayerHDR10Compatible: false)
        }
        if let supplemental = signaling.supplementalCodec, supplemental.hasSuffix("/db1p") {
            // Profile 8.1 (or a converted Profile 7): db1p is the HDR10/PQ-compatible base-layer brand.
            return DVPlaybackPolicy.DolbyVisionFallbackInfo(profile: 8, baseLayerHDR10Compatible: true)
        }
        // HLG-compatible (8.4, db4h) or unknown compat id: no proven HDR10-safe fallback here. The real
        // gamma=="hlg" decoded-parameter branch in MPVMetalViewController.syncDisplayDynamicRange already
        // handles 8.4 correctly once mpv decodes; guessing here would only risk a wrong pre-probe tag.
        return .unknown
    }

    /// The authoritative source-timeline origin once a remux item is ready. nil distinguishes "not ready yet"
    /// from a ready remux whose input seek genuinely fell back to source second zero.
    var achievedRemuxTimelineOriginSeconds: Double? {
        guard isReady, isRemuxMounted else { return nil }
        return remuxTimelineOrigin
    }

    /// Live audio volume. AVPlayer.volume is a 0...1 gain; map the chrome's 0...100 scale onto it. Muting is
    /// separate (setMuted), so setting a level never un-mutes on its own.
    func setVolume(_ volume0to100: Double) {
        player.volume = Float(max(0, min(100, volume0to100)) / 100)
    }
    func setMuted(_ muted: Bool) { player.isMuted = muted }

    #if os(tvOS)
    private var supportsTVPictureInPicture: Bool {
        // A local file or an AVFoundation URL can stand alone. App remux
        // output (including rewritten Profile 7) is a different producer.
        guard !isRemuxMounted, TVPictureInPictureInput.supports(lastLoadURL),
              let asset = item?.asset as? AVURLAsset else { return false }
        // A verified movie uses its own byte gateway, independent of the
        // background-suspended streaming server. Never trust a local URL alone.
        return TVPictureInPictureInput.supports(asset.url)
            || mountedNextVideo?.ownsDirectMovie(source: lastLoadURL, transport: asset.url) == true
    }

    var tvPictureInPictureState: AVPlayerPictureInPictureState? {
        guard let item, player.currentItem === item, let playerLayer, playerLayer.player === player,
              let pipController, pipController.playerLayer === playerLayer,
              activeLoadToken != nil, nativeMediaAdmission?() != false, !fatalErrorEmitted, !terminalLatch.hasEmitted,
              supportsTVPictureInPicture,
              pipState.isActive || (isReady && playerLayer.isReadyForDisplay) else { return nil }
        return pipState
    }

    /// An AVPlayerLayer can move between direct and server-backed items.
    /// A new presentation may rebind but never starts automatically.
    func reconcileTVPictureInPicture() {
        if !supportsTVPictureInPicture {
            retireTVPictureInPicture()
        } else if pipController == nil, let playerLayer, playerLayer.player === player {
            installPictureInPictureController(on: playerLayer)
        }
    }

    func retireTVPictureInPicture() {
        if pipController != nil { resetPictureInPictureController(for: .presentationRetired) }
    }
    #endif

    #if !os(tvOS)
    var pictureInPictureGeneration: UInt64 { pipState.generation }

    func reconcileInlinePictureInPicture() {
        guard pipController == nil, let item, player.currentItem === item,
              let playerLayer, playerLayer.player === player, activeLoadToken != nil,
              nativeMediaAdmission?() != false, !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
        installPictureInPictureController(on: playerLayer)
    }

    func retireInlinePictureInPicture() {
        if pipController != nil { resetPictureInPictureController(for: .presentationRetired) }
    }
    #endif

    /// Start PiP only when the current controller says it is possible. The state latch suppresses a second
    /// request while AVKit is still deciding, so repeated taps cannot queue duplicate starts.
    @discardableResult
    func startPictureInPicture() -> Bool {
        #if os(tvOS)
        guard tvPictureInPictureState != nil else { return false }
        #else
        guard let item, player.currentItem === item, activeLoadToken != nil, !player.isExternalPlaybackActive,
              let playerLayer, playerLayer.player === player, playerLayer.isReadyForDisplay,
              pipController?.playerLayer === playerLayer, nativeMediaAdmission?() != false,
              !fatalErrorEmitted, !terminalLatch.hasEmitted, isReady else { return false }
        #endif
        guard let pictureInPictureController = pipController,
              let generation = pictureInPictureGeneration(for: pictureInPictureController) else { return false }
        refreshPictureInPictureState(for: pictureInPictureController, generation: generation)
        guard pictureInPictureGeneration(for: pictureInPictureController) == generation,
              pictureInPictureController.isPictureInPicturePossible,
              !pictureInPictureController.isPictureInPictureActive,
              case .start(let requestGeneration) = pipState.requestStart(),
              requestGeneration == generation else { return false }
        pictureInPictureController.startPictureInPicture()
        return true
    }

    /// Stop only the current active controller. Teardown uses the same controller-identity fence and never
    /// trusts a late `didStop` callback from a retired item.
    @discardableResult
    func stopPictureInPicture() -> Bool {
        guard let pictureInPictureController = pipController,
              let generation = pictureInPictureGeneration(for: pictureInPictureController) else { return false }
        refreshPictureInPictureState(for: pictureInPictureController, generation: generation)
        guard pictureInPictureGeneration(for: pictureInPictureController) == generation,
              pictureInPictureController.isPictureInPictureActive,
              case .stop(let requestGeneration) = pipState.requestStop(),
              requestGeneration == generation else { return false }
        pictureInPictureController.stopPictureInPicture()
        return true
    }

    func stop() {
        multipartPlayback?.close()
        multipartPlayback = nil
        invalidateSeekRequests()
        invalidateLoadToken()
        eventOwnedRecoveryTask?.cancel()
        eventOwnedRecoveryTask = nil
        discardPreparedRemuxForNextLoad(reason: "engine-stop")
        externalMountTask?.cancel()
        externalMountTask = nil
        resumeConfiguration.reset()
        currentLoadResumeOrigin = 0
        remuxTimelineOrigin = 0
        advanceContributionItemGeneration()
        mountDVPictureProof = DVPlaybackPolicy.MountDVPictureProof()
        terminalLatch.reset(generation: itemGeneration)
        deferredTerminal.reset(generation: itemGeneration)
        deferredEventOwnedRecovery = nil
        pendingRemuxGeneration = nil
        #if os(tvOS)
        nativePreAttachTask?.cancel()
        nativePreAttachTask = nil
        nativeDisplayCriteria = nil
        #endif
        hdrFallbackCapabilityRefreshTask?.cancel()
        hdrFallbackCapabilityRefreshTask = nil
        resetPictureInPictureController(for: .engineStop)
        teardownObservers()
        teardownRemux()
        #if os(tvOS)
        HDRDisplayMode.releaseDisplay(for: self, in: nil)
        #endif
        disableExternalSubtitle(discardingCues: true)   // full teardown: nothing survives the session
        player.pause()
        replaceContributionPlayerItem(with: nil)
        videoOutput = nil
        item = nil
        playbackRequested = false
        usingHDRFallbackItem = false
        pendingPlaybackIntent = nil
        pendingMediaSelectionIntent = nil
        remuxSeekRemountTarget = nil
        restoringSeekMountTarget = nil
        audioReplacement = nil
        remuxSourceAudioTracks = []
        remuxSourceSubtitleTracks = []
        selectionTopologyGeneration = nil
        selectedRemuxAudioSourceIndex = nil
        remuxPreferredAudioLanguages = nil
        remuxAudioRejectTerms = nil
        configuredAudioSourceIndex = nil
        hasConfiguredAudioSourceIndex = false
    }

    /// Retire this AVFoundation route for a same-source mpv fallback. The returned receipt stays valid after
    /// `stop()` clears references and acknowledges only when EVERY retiring input producer has unwound.
    func stopForMPVFallback() -> VortXRemuxQuiescenceReceipt {
        var receipts: [VortXRemuxQuiescenceReceipt] = []
        if let server = remuxHLSServer { receipts.append(server.quiescenceReceipt()) }
        if let loader = remuxLoader { receipts.append(loader.quiescenceReceipt()) }
        if let remote = remuxRemoteMount { receipts.append(remote.quiescenceReceipt()) }
        if let pendingRemote = externalMountTerminalRelay {
            receipts.append(VortXRemuxQuiescenceReceipt(terminal: pendingRemote))
        }
        if let prepared = configuredPreparedRemux { receipts.append(prepared.handle.quiescenceReceipt()) }
        let receipt = VortXRemuxQuiescenceReceipt.all(receipts)
        stop()
        return receipt
    }

    /// Tear down the DV-for-MKV remux session (stop the remux thread + the local HLS server / unblock any
    /// waiting loader request). Called before loading a new file and on stop(), so the remux never straddles
    /// two titles.
    private func teardownRemux() {
        remuxLoader?.invalidate()
        remuxLoader = nil
        remuxHLSServer?.invalidate()
        remuxHLSServer = nil
        mountedNextVideo?.retire()
        mountedNextVideo = nil
        remuxRemoteMount?.invalidate()
        remuxRemoteMount = nil
        remuxRemoteOpeningGeneration = nil
        remuxRemoteItemGeneration = nil
    }

    // MARK: Video sizing

    func setVideoSize(_ mode: String) {
        videoSizeMode = mode
        UserDefaults.standard.set(mode, forKey: "stremiox.videoSize")
        playerLayer?.videoGravity = Self.gravity(for: mode)
        syncSubtitleVideoInset()   // gravity change moves the picture: re-seat the external-cue overlay over it
    }

    #if os(iOS)
    private var zoomLegibleGeneration: UInt64?
    private(set) var zoomCaptionRevision: UInt64 = 0

    /// AVPlayerLayer scales any native legible output with the picture. The separate external
    /// subtitle overlay can stay visible at any zoom once native deselection has settled.
    var pictureZoomAllowed: Bool {
        guard let item = player.currentItem, zoomLegibleGeneration == itemGeneration,
              selectionTopologyGeneration == itemGeneration else { return false }
        guard let group = subGroup else { return true }
        return item.currentMediaSelection.selectedMediaOption(in: group) == nil
    }

    private func retireZoomForCaptionSelection() {
        zoomCaptionRevision &+= 1
        setPictureZoom(1)
    }

    func setPictureZoom(_ scale: CGFloat) {
        guard scale == 1 || pictureZoomAllowed,
              let layer = playerLayer, scale.isFinite, (1...3).contains(scale),
              layer.affineTransform().a != scale else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        CATransaction.commit()
        syncSubtitleVideoInset()
    }
    #endif

    /// Re-seat the external-subtitle overlay above the bottom of the actual picture. `videoRect` reflects the
    /// current gravity synchronously, so the letterbox bar height (host-bottom to picture-bottom) is exact here.
    /// The host view also calls this on layout; this call catches a gravity change that does not trigger a layout.
    private func syncSubtitleVideoInset() {
        guard let layer = playerLayer, let overlay = subtitleOverlay else { return }
        let video = layer.videoRect
        guard video.height > 0, layer.bounds.height > 0 else { return }
        let crop = video.height * (layer.affineTransform().d - 1) / 2
        overlay.setVideoBottomInset(max(0, layer.bounds.maxY - video.maxY - crop))
    }
    private static func gravity(for mode: String) -> AVLayerVideoGravity {
        switch mode {
        case "zoom", "fill": return .resizeAspectFill
        case "stretch":      return .resize
        default:             return .resizeAspect   // original: whole frame, keep aspect
        }
    }

    // MARK: Tracks / subtitles (embedded tracks via AVMediaSelection; external subs are a later step)

    /// Track id of the VortX-owned external overlay subtitle. Far above any AVMediaSelectionGroup option
    /// index (a group has a bounded number of options), so the two id spaces cannot
    /// collide and an id from either space routes unambiguously in `setSubtitleTrack`.
    static let externalSubtitleTrackID = 100_000

    func tracks(ofType type: String) -> [MPVTrack] {
        switch type {
        case "audio": return audioTracks
        case "sub":   return subTracks + externalSubtitleTracks()
        default:      return []
        }
    }

    /// The external overlay subtitle as a normal, selectable, tickable row - the same shape libmpv publishes
    /// once it has sub-added a file. Empty when no external subtitle is loaded, so a source with none keeps
    /// exactly its previous list.
    private func externalSubtitleTracks() -> [MPVTrack] {
        guard let label = externalSubLabel else { return [] }
        return [MPVTrack(id: Self.externalSubtitleTrackID, type: "sub",
                         title: label.title, lang: label.lang,
                         selected: externalSubActive, forced: false, isAddedSubtitle: true)]
    }

    private func refreshRemuxSourceAudioTracks() {
        let discovered = remuxHLSServer?.sourceAudioTracks
            ?? remuxRemoteMount?.sourceAudioTracks ?? []
        if !discovered.isEmpty {
            remuxSourceAudioTracks = discovered
            if let actual = remuxHLSServer?.selectedSourceAudioIndex
                ?? remuxRemoteMount?.selectedSourceAudioIndex {
                selectedRemuxAudioSourceIndex = actual
            }
            audioTracks = sourceAudioMPVTracks()
        }
        let subtitles = remuxHLSServer?.sourceSubtitleTracks
            ?? remuxRemoteMount?.sourceSubtitleTracks ?? []
        if !subtitles.isEmpty {
            remuxSourceSubtitleTracks = subtitles
        }
    }

    /// Poll independently of player-time progress so a pause cannot leave the picker on stale cue truth.
    private func startRemuxSubtitleInventoryRefresh(
        for item: AVPlayerItem,
        loadToken: PlayerLoadToken
    ) {
        guard isRemuxMounted else { return }
        remuxSubtitleInventoryRefreshTask?.cancel()
        remuxSubtitleInventoryRefreshTask = Task { @MainActor [weak self, weak item] in
            while let self, let item, !Task.isCancelled,
                  self.owns(item, loadToken: loadToken) {
                self.refreshRemuxSubtitleInventoryIfNeeded()
                try? await Task.sleep(for: Self.remuxSubtitleInventoryRefreshInterval)
            }
        }
    }

    /// Propagate a local-stream or remote-status cue-truth change into the cached picker rows. Source indices
    /// and order are immutable for one mount, so a status glitch cannot replace the established topology. Any
    /// same-topology value change republishes, including unavailable -> available recovery.
    private func refreshRemuxSubtitleInventoryIfNeeded() {
        let discovered = remuxHLSServer?.sourceSubtitleTracks
            ?? remuxRemoteMount?.sourceSubtitleTracks ?? []
        guard !discovered.isEmpty else { return }
        let cachedSourceIndices = remuxSourceSubtitleTracks.map(\.sourceIndex)
        let discoveredSourceIndices = discovered.map(\.sourceIndex)
        guard cachedSourceIndices.isEmpty || cachedSourceIndices == discoveredSourceIndices,
              discovered != remuxSourceSubtitleTracks else { return }
        remuxSourceSubtitleTracks = discovered
        publishSelectionTracks()
    }

    private func sourceSubtitleMPVTracks(item: AVPlayerItem) -> [MPVTrack] {
        let selectedRendition = subGroup.flatMap { Self.selectedIndex(in: $0, item: item) }
        return remuxSourceSubtitleTracks.map { source in
            let cleanTitle = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = cleanTitle.isEmpty
                ? "\(source.codec.uppercased()) | Source \(source.sourceIndex)"
                : "\(cleanTitle) | \(source.codec.uppercased()) | Source \(source.sourceIndex)"
            return MPVTrack(
                id: source.sourceIndex,
                type: "sub",
                title: title,
                lang: source.language,
                selected: !externalSubActive
                    && source.renditionIndex != nil
                    && source.renditionIndex == selectedRendition,
                forced: source.isForced,
                unavailableReason: source.unavailableReason, subtitleCodec: source.codec)
        }
    }

    private func nativeSubtitleIndex(forSourceID sourceID: Int) -> Int? {
        remuxSourceSubtitleTracks.first(where: {
            $0.sourceIndex == sourceID && $0.delivery == .webVTT
        })?.renditionIndex
    }

    private func selectedSourceSubtitleID(item: AVPlayerItem) -> Int? {
        guard let selectedRendition = subGroup.flatMap({
            Self.selectedIndex(in: $0, item: item)
        }) else { return nil }
        return remuxSourceSubtitleTracks.first(where: {
            $0.renditionIndex == selectedRendition
        })?.sourceIndex ?? selectedRendition
    }

    /// Capture the single remount-spanning intent immediately before a replacement begins.
    /// Once an intent exists, user transport, seek, audio, and subtitle actions mutate it at their own
    /// entrypoints. Passive recovery capture must therefore return it byte-for-byte: refreshing source time
    /// from a transient replacement-item clock can overwrite an explicit seek made while that item was
    /// loading. A newly created intent already snapshots the current playhead; passive recovery callers must
    /// not rewrite an existing one after capture.
    private func capturePlaybackIntent(from currentItem: AVPlayerItem?) -> PlaybackIntentPolicy.Intent {
        if let intent = pendingPlaybackIntent { return intent }
        let recoverySourceSeconds = pendingRequestedSourcePositionSeconds ?? playbackPositionSeconds
        if var intent = pendingMediaSelectionIntent {
            // Use a newer admitted seek, or the live clock once it settles, rather than the old
            // remount target retained by the selection continuation.
            intent.updateSourceSeconds(recoverySourceSeconds)
            intent.updateTransport(playbackRequested: playbackRequested, requestedRate: requestedRate)
            return intent
        }

        let subtitle: PlaybackIntentPolicy.SubtitleSelection
        if let replaySubtitle, replaySubtitle.revision == subtitleSelectionRevision,
           replaySelectedSubtitle < 0 || replaySelectedSubtitle == replaySubtitle.id {
            // A temporary caption must never become a remount's explicit selection.
            subtitle = .off
        } else if externalSubActive {
            subtitle = .external
        } else if let currentItem, subGroup != nil {
            subtitle = selectedSourceSubtitleID(item: currentItem).map {
                .embedded(sourceIndex: $0)
            } ?? .off
        } else {
            subtitle = .unresolved
        }
        let nativeAudio = currentItem.flatMap { current in
            audioGroup.flatMap { Self.selectedIndex(in: $0, item: current) }
        }
        return PlaybackIntentPolicy.Intent(
            sourceSeconds: recoverySourceSeconds,
            playbackRequested: playbackRequested,
            requestedRate: requestedRate,
            audioSelectionKnown: !remuxSourceAudioTracks.isEmpty || audioGroup != nil,
            audioSourceIndex: remuxSourceAudioTracks.isEmpty
                ? nil : selectedRemuxAudioSourceIndex,
            nativeAudioIndex: remuxSourceAudioTracks.isEmpty ? nativeAudio : nil,
            subtitle: subtitle)
    }

    /// Release the position half of a remount as soon as AVPlayer says this item is playable.  Group discovery
    /// is allowed to take arbitrarily long (or never finish for a malformed/remote asset), so it cannot own
    /// the playhead, remux target, or transport gate.  The copied continuation owns selections only.
    private func releasePendingPlaybackIntentAtReady(for _: AVPlayerItem) {
        guard var intent = pendingPlaybackIntent,
              let restore = intent.consume(
                generation: itemGeneration,
                mountIdentity: playbackMountIdentity
              ) else { return }

        var selectionIntent = PlaybackIntentPolicy.Intent(
            sourceSeconds: restore.sourceSeconds,
            playbackRequested: playbackRequested,
            requestedRate: requestedRate,
            audioSelectionKnown: restore.audioSelectionKnown,
            audioSourceIndex: restore.audioSourceIndex,
            nativeAudioIndex: restore.nativeAudioIndex,
            subtitle: restore.subtitle)
        selectionIntent.bind(generation: itemGeneration, mountIdentity: playbackMountIdentity)
        pendingMediaSelectionIntent = selectionIntent
        pendingPlaybackIntent = nil
        if let target = remuxSeekRemountTarget {
            restoringSeekMountTarget = target
            retriedMountedLanding = false
        }
        remuxSeekRemountTarget = nil

        // Input-seek admission may accept an origin slightly after the requested source timestamp. A recovery
        // seek to the old timestamp would then be outside this mounted forward-only HLS window and remount the
        // same input again. Normalize only this accepted-forward recovery edge; viewer seeks stay strict.
        let recoverySourceSeconds = AVPlayerRecoverySettlementPolicy.normalizedRecoverySourceSeconds(
            requestedSourceSeconds: restore.sourceSeconds,
            achievedOriginSeconds: remuxTimelineOrigin,
            acceptedForwardLandingTolerance: RemuxResumePolicy.forwardLandingToleranceSeconds)
        let recoveryTicket = recoverySeekSettlement.issue(
            sourceSeconds: recoverySourceSeconds,
            playbackRequested: playbackRequested,
            generation: itemGeneration,
            mountIdentity: playbackMountIdentity,
            revision: seekRequestGeneration &+ 1)
        seek(to: recoverySourceSeconds, recoveryTicket: recoveryTicket)
        DiagnosticsLog.log(
            "avplayer",
            "released recovery position through owned seek transaction generation=\(itemGeneration) mount=\(playbackMountIdentity) requestedSourceTime=\(String(format: "%.3f", restore.sourceSeconds)) seekSourceTime=\(String(format: "%.3f", recoverySourceSeconds)); selection restoration continues asynchronously")
    }

    private func sourceAudioMPVTracks() -> [MPVTrack] {
        let identityCounts = Dictionary(
            grouping: remuxSourceAudioTracks,
            by: {
                "\($0.language.lowercased())|\($0.title.lowercased())|\($0.codec.lowercased())|\($0.channels)"
            })
            .mapValues(\.count)
        return remuxSourceAudioTracks.map { source in
            let cleanTitle = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let codec = source.codec.uppercased()
            let delivery: String
            if source.delivery == .transcode {
                delivery = (source.outputCodec.map { " -> \($0.uppercased())" } ?? " -> E-AC3/AAC")
                    + (source.outputChannels.flatMap { $0 > 0 ? " \($0)ch" : nil } ?? "")
            } else {
                delivery = ""
            }
            let shape = "\(codec) \(source.channels)ch\(source.isAtmosJOC ? " Atmos" : "")\(delivery)"
            let identity = "\(source.language.lowercased())|\(source.title.lowercased())|\(source.codec.lowercased())|\(source.channels)"
            let stableSuffix = identityCounts[identity, default: 0] > 1
                ? " | Source \(source.sourceIndex)" : ""
            let title = (cleanTitle.isEmpty ? shape : "\(cleanTitle) | \(shape)") + stableSuffix
            return MPVTrack(
                id: source.sourceIndex,
                type: "audio",
                title: title,
                lang: source.language,
                selected: source.sourceIndex == selectedRemuxAudioSourceIndex)
        }
    }

    private func mountCurrentAudioReplacement(reason: String) {
        guard nativeMediaAdmission?() != false, let replacement = audioReplacement,
              let loadToken = activeLoadToken,
              let url = lastLoadURL else { return }
        selectedRemuxAudioSourceIndex = replacement.targetSourceIndex
        audioTracks = sourceAudioMPVTracks()
        configureResumeOrigin(seconds: replacement.sourceSeconds)
        DiagnosticsLog.log(
            "avplayer",
            "\(reason) source=\(replacement.targetSourceIndex.map(String.init) ?? "default") at \(String(format: "%.3f", replacement.sourceSeconds))s")
        _ = loadFile(
            url,
            headers: lastLoadHeaders,
            live: lastLoadLive,
            audioSidecar: nil,
            reusing: loadToken)
    }

    /// A source choice is secondary to the already working video session. Its first failed mount is therefore
    /// consumed here and replaced once with the previously working/default source at the original source
    /// playhead. A rollback failure returns false so the ordinary fatal path may act, and can never recurse.
    private func recoverAudioReplacementIfNeeded(generation: UInt64, reason: String) -> Bool {
        guard var replacement = audioReplacement else { return false }
        let action = replacement.failureAction(generation: generation)
        audioReplacement = replacement
        switch action {
        case .ignoreStale:
            DiagnosticsLog.log(
                "avplayer",
                "ignored stale audio replacement failure generation=\(generation) current=\(replacement.generation)")
            return true
        case .remountRollback(let sourceIndex, let sourceSeconds):
            selectedRemuxAudioSourceIndex = sourceIndex
            pendingPlaybackIntent?.selectSourceAudio(sourceIndex)
            fatalErrorEmitted = false
            DiagnosticsLog.log(
                "avplayer",
                "audio replacement failed (\(reason)) -> one rollback source=\(sourceIndex.map { String($0) } ?? "default") at \(String(format: "%.3f", sourceSeconds))s")
            mountCurrentAudioReplacement(reason: "audio replacement rollback")
            return true
        case .noFurtherRetry:
            return false
        }
    }

    func setAudioTrack(_ id: Int) {
        guard TrackSelector.shouldApplyAudioSelection(id, to: audioTracks) else { return }
        guard remuxSourceAudioTracks.contains(where: { $0.sourceIndex == id }) else {
            select(id, in: audioGroup)
            return
        }
        if var replacement = audioReplacement {
            guard replacement.targetSourceIndex != id else { return }
            replacement.retarget(to: id)
            audioReplacement = replacement
            var intent = beginPlaybackRemountIntent(from: item)
            intent.selectSourceAudio(id)
            pendingPlaybackIntent = intent
            mountCurrentAudioReplacement(reason: "audio replacement retargeted")
            return
        }
        guard isRemuxMounted,
              id != selectedRemuxAudioSourceIndex,
              let currentItem = item,
              activeLoadToken != nil,
              lastLoadURL != nil else { return }

        var intent = beginPlaybackRemountIntent(from: currentItem)
        intent.selectSourceAudio(id)
        pendingPlaybackIntent = intent
        audioReplacement = RemuxAudioReplacementPolicy.State(
            rollbackSourceIndex: selectedRemuxAudioSourceIndex,
            targetSourceIndex: id,
            sourceSeconds: intent.sourceSeconds)
        mountCurrentAudioReplacement(reason: "audio source selected")
    }

    // A native media-selection notification also retires alignment. Only the selection revision
    // identifies our own asynchronous switch, including a second pick of the very same track.
    private var replaySubtitle: (revision: UInt64, id: Int)?
    var replaySelectionRevision: UInt64 { subtitleSelectionRevision }
    var replaySelectedSubtitle: Int {
        if externalSubActive { return Self.externalSubtitleTrackID }
        guard let item else { return -1 }
        return selectedSourceSubtitleID(item: item) ?? -1
    }

    func replaySubtitleAvailable(_ id: Int) -> Bool {
        guard pendingPlaybackIntent == nil, pendingMediaSelectionIntent == nil, automaticSubtitleRequest == nil else {
            return false
        }
        if id == Self.externalSubtitleTrackID {
            return externalSubLabel != nil && subtitleRenderer.hasCues && externalSubtitlePermit?() != false
        }
        guard !isRemuxMounted, let asset = item?.asset as? AVURLAsset,
              AVReplayPolicy.localLegible(asset.url, restrictions: asset.referenceRestrictions),
              let group = subGroup, group.allowsEmptySelection, group.options.indices.contains(id) else { return false }
        return group.options[id].isPlayable
    }

    func applyReplaySubtitle(_ id: Int) {
        let temporary = id < 0 ? replaySubtitle?.id : id
        setSubtitleTrack(id)
        // A remount can also race the asynchronous Off operation.
        replaySubtitle = temporary.map { (subtitleSelectionRevision, $0) }
    }

    /// Selecting an embedded/HLS legible track (or turning subtitles Off) also turns OFF any external overlay
    /// sub, so the two never fight or double up. `id < 0` = Off, which the caller uses for the "Off" row.
    /// `externalSubtitleTrackID` re-selects the already-loaded external overlay (its cues stay parsed across a
    /// detour through an embedded track or Off), which is what makes the external row behave like every other
    /// row in the picker instead of being a one-way door.
    func setSubtitleTrack(_ id: Int) {
        retireSubtitleAlignment(cause: .successor)
        // This user decision supersedes any in-flight external file fetch for the same item.
        externalSubtitleRequestRevision &+= 1
        let nativeID: Int
        if let source = remuxSourceSubtitleTracks.first(where: { $0.sourceIndex == id }) {
            guard source.unavailableReason == nil,
                  let renditionIndex = source.renditionIndex else {
                DiagnosticsLog.log(
                    "avplayer",
                    "subtitle source \(id) unavailable: \(source.unavailableReason ?? "no text rendition")")
                publishTrackListIfTopologyReady()
                return
            }
            nativeID = renditionIndex
        } else {
            nativeID = id
        }
        if pendingPlaybackIntent != nil || pendingMediaSelectionIntent != nil {
            if id == Self.externalSubtitleTrackID {
                guard externalSubLabel != nil, subtitleRenderer.hasCues else { return }
                updatePendingSelectionIntent { $0.selectExternalSubtitle() }
                disableExternalSubtitle()
            } else if id < 0 {
                updatePendingSelectionIntent { $0.selectSubtitlesOff() }
                disableExternalSubtitle()
            } else {
                // The transaction carries the stable source identity. Group indices belong to one mount.
                updatePendingSelectionIntent { $0.selectEmbeddedSubtitle(sourceIndex: id) }
                disableExternalSubtitle()
            }
            publishTrackListIfTopologyReady()
            return
        }
        if id == Self.externalSubtitleTrackID {
            guard externalSubLabel != nil, subtitleRenderer.hasCues else { return }
            selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
            return
        }
        guard nativeID < 0 || subGroup?.options.indices.contains(nativeID) == true else { return }
        let option = nativeID < 0 ? nil : subGroup?.options[nativeID]
        selectNativeSubtitle(option, activatingExternalAfterSettlement: false)
    }

    /// Own every native legible selection through one generation-fenced, bounded settlement path. In
    /// particular, an external overlay is not activated until AVFoundation confirms that its native legible
    /// counterpart is actually off. That prevents a late HLS selection from rendering under the overlay.
    private func selectNativeSubtitle(
        _ requested: AVMediaSelectionOption?,
        activatingExternalAfterSettlement: Bool,
        preservingAutomaticRequest original: UInt64? = nil
    ) {
        if let original {
            guard automaticSubtitleRequestIsCurrent(original) else { return }
        } else { retireSubtitleAlignment(cause: .successor) }
        if activatingExternalAfterSettlement, externalSubtitlePermit?() == false { return }
        #if os(iOS)
        if requested != nil { retireZoomForCaptionSelection() }
        #endif
        invalidateNativeSubtitleOverlay()
        subtitleSelectionRevision &+= 1
        let revision = subtitleSelectionRevision
        if original != nil { automaticSubtitleRequest?.selectionRevision = revision }
        guard let group = subGroup, let item = player.currentItem else {
            // A missing cached group while topology is loading is not evidence that AVFoundation has no native
            // legible selection. Defer overlay activation until group loading has conclusively completed.
            if activatingExternalAfterSettlement {
                externalSubtitleSettlement.request(
                    generation: itemGeneration,
                    mountIdentity: playbackMountIdentity,
                    revision: revision)
            } else {
                externalSubtitleSettlement.clear()
            }
            if !activatingExternalAfterSettlement || selectionTopologyGeneration == itemGeneration {
                externalSubtitleSettlement.clear()
                setExternalSubtitleActive(activatingExternalAfterSettlement, preservingAutomaticRequest: original)
            } else {
                setExternalSubtitleActive(false, preservingAutomaticRequest: original)
            }
            publishSelectionTracks()
            return
        }
        let generation = itemGeneration
        let mountIdentity = playbackMountIdentity
        if activatingExternalAfterSettlement {
            externalSubtitleSettlement.request(
                generation: generation,
                mountIdentity: mountIdentity,
                revision: revision)
        } else {
            externalSubtitleSettlement.clear()
        }
        setExternalSubtitleActive(false, preservingAutomaticRequest: original)
        item.select(requested, in: group)
        refreshSelectionTracks(for: item)

        func settlesNow() -> Bool {
            guard original.map({ self.automaticSubtitleRequestIsCurrent($0) }) ?? true,
                  self.subtitleSelectionRevision == revision,
                  self.selectionContextIsCurrent(
                    item: item,
                    generation: generation,
                    mountIdentity: mountIdentity),
                  item.currentMediaSelection.selectedMediaOption(in: group) == requested else {
                return false
            }
            if activatingExternalAfterSettlement {
                guard self.externalSubtitleSettlement.consumeIfNativeDeselected(
                    generation: generation,
                    mountIdentity: mountIdentity,
                    revision: revision,
                    nativeDeselected: requested == nil) else { return false }
                self.setExternalSubtitleActive(true, preservingAutomaticRequest: original)
            }
            self.refreshSelectionTracks(for: item)
            return true
        }

        guard !settlesNow() else { return }
        DiagnosticsLog.log(
            "player",
            "subtitle selection not settled synchronously (group=\(group.options.count) options, requested=\(requested?.displayName ?? "off")); retrying")
        for delay in [0.3, 0.8, 1.6, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak item] in
                guard let self, let item,
                      original.map({ self.automaticSubtitleRequestIsCurrent($0) }) ?? true,
                      self.subtitleSelectionRevision == revision,
                      self.selectionContextIsCurrent(
                        item: item,
                        generation: generation,
                        mountIdentity: mountIdentity) else { return }
                guard item.currentMediaSelection.selectedMediaOption(in: group) != requested else {
                    if activatingExternalAfterSettlement {
                        guard self.externalSubtitleSettlement.consumeIfNativeDeselected(
                            generation: generation,
                            mountIdentity: mountIdentity,
                            revision: revision,
                            nativeDeselected: requested == nil) else { return }
                        self.setExternalSubtitleActive(true, preservingAutomaticRequest: original)
                    }
                    self.refreshSelectionTracks(for: item)
                    return
                }
                item.select(requested, in: group)
                self.refreshSelectionTracks(for: item)
            }
        }
    }

    private func setExternalSubtitleActive(_ active: Bool, preservingAutomaticRequest original: UInt64? = nil) {
        if let original {
            guard automaticSubtitleRequestIsCurrent(original) else { return }
            automaticSubtitleRequest?.rawSettled = active
        } else { retireSubtitleAlignment(cause: .successor) }
        if active, externalSubtitlePermit?() == false {
            externalSubtitleSettlement.clear()
            externalSubActive = false
            subtitleOverlay?.setText(nil)
            return
        }
        if active { invalidateNativeSubtitleOverlay() }
        externalSubActive = active
        guard active else {
            subtitleOverlay?.setText(nil)
            return
        }
        subtitleOverlay?.applyStyle()
        updateSubtitleOverlay(atClock: RemuxResumePolicy.presented(
            playerSeconds: player.currentTime().seconds, origin: remuxTimelineOrigin))
    }

    /// Select option `id` (its index in the group) on the current item, or deselect for mpv's -1 = off.
    ///
    /// The cached track views are refreshed on EVERY call, settled or not. AVFoundation applies an HLS
    /// rendition switch asynchronously (the item refetches the rendition's playlist first), so
    /// `currentMediaSelection` can still report the previous option on return; the pre-fix early return then
    /// left the cached rows carrying their OLD selected flags, and the chrome's re-read a quarter second later
    /// silently reverted the viewer's tick with the stream buffering behind it - the field report "I click it,
    /// the stream buffers and nothing changes". A short re-read publishes the settled state when it lands, and
    /// the system's own selection-change notification remains the authoritative backstop.
    private func select(_ id: Int, in group: AVMediaSelectionGroup?) {
        guard let group, let item = player.currentItem else { return }
        let requested: AVMediaSelectionOption?
        if id < 0 {
            requested = nil
        } else {
            guard id < group.options.count else { return }
            requested = group.options[id]
        }
        if group === audioGroup, !externalSubtitleSettlement.hasPendingIntent {
            audioCaptionSnapshot = .init(audio: id < 0 ? nil : id,
                subtitle: subGroup.flatMap { Self.selectedIndex(in: $0, item: item) }, group: subGroup.map(ObjectIdentifier.init),
                generation: itemGeneration, mount: playbackMountIdentity,
                revision: subtitleSelectionRevision, alignment: subtitleAlignmentGeneration)
        } else {
            audioCaptionSnapshot = nil
        }
        item.select(requested, in: group)
        refreshSelectionTracks(for: item)
        guard item.currentMediaSelection.selectedMediaOption(in: group) != requested else { return }
        DiagnosticsLog.log(
            "player",
            "media selection not settled synchronously (group=\(group.options.count) options, requested=\(requested?.displayName ?? "off")); re-reading")
        scheduleSelectionSettleRead(for: item)
    }

    /// Re-read AVPlayer's authoritative selection a few times over the next couple of seconds, so a rendition
    /// switch that settles after `select` returns still reaches the chrome even if the system notification is
    /// coalesced away. Cheap and bounded; each read publishes only on a real change.
    private func scheduleSelectionSettleRead(for item: AVPlayerItem) {
        for delay in [0.3, 0.8, 1.6, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item else { return }
                self.refreshSelectionTracks(for: item)
            }
        }
    }

    var readingCaptionText: String? {
        guard alignedSubtitlePublication?.isRevoked != true,
              externalSubActive ? externalSubtitlePermit?() != false : nativeSubtitleOverlayBridge != nil else { return nil }
        return subtitleOverlay?.readingCaptionText
    }

    /// The overlay host (in `AVPlayerEngineView`) installs its subtitle overlay here so the engine can push the
    /// active cue into it from the periodic time observer. Weak: the host view owns the overlay's lifetime.
    func attachSubtitleOverlay(_ overlay: SubtitleOverlayView) {
        subtitleOverlay = overlay
        overlay.setText(nil)
        alignedSubtitleClock = .init()
        if externalSubActive {
            overlay.applyStyle()
            updateSubtitleOverlay(atClock: RemuxResumePolicy.presented(
                playerSeconds: player.currentTime().seconds, origin: remuxTimelineOrigin))
        } else if let item = player.currentItem { refreshNativeSubtitleOverlay(for: item) }
    }

    private func invalidateNativeSubtitleOverlay() {
        let hadNativeOverlay = nativeSubtitleOverlayBridge != nil
        nativeSubtitleOverlayBridge?.invalidate()
        nativeSubtitleOverlayBridge = nil
        // Item replacement increments generation before observer teardown. Its stale callback guard must
        // reject old text, but teardown still owns clearing any last native cue from the shared view.
        if hadNativeOverlay, !externalSubActive { subtitleOverlay?.setText(nil) }
    }

    /// Only take over known text renditions. Bitmap/unknown native formats retain AVFoundation rendering.
    private func refreshNativeSubtitleOverlay(for item: AVPlayerItem) {
        guard player.currentItem === item, subtitleOverlay != nil, !externalSubActive,
              alignedSubtitlePublication?.isRevoked != true,
              AVNativeSubtitleOverlayBridge.canRenderInline(
                pipActive: isPictureInPictureActive,
                pipTransitioning: isPictureInPictureTransitioning,
                externalPlayback: player.isExternalPlaybackActive),
              let group = subGroup,
              let option = item.currentMediaSelection.selectedMediaOption(in: group) else {
            invalidateNativeSubtitleOverlay()
            return
        }
        let index = Self.selectedIndex(in: group, item: item)
        let remuxText = index.map { index in
            remuxSourceSubtitleTracks.contains { $0.renditionIndex == index && $0.delivery == .webVTT }
        } ?? false
        guard remuxText || option.mediaSubTypes.contains(where: { $0.uint32Value == kCMSubtitleFormatType_WebVTT }) else {
            invalidateNativeSubtitleOverlay()
            return
        }
        if nativeSubtitleOverlayBridge?.owns(item: item, option: option) == true { return }
        invalidateNativeSubtitleOverlay()
        subtitleOverlay?.applyStyle()
        let generation = itemGeneration
        nativeSubtitleOverlayBridge = AVNativeSubtitleOverlayBridge(item: item, option: option) { [weak self, weak item] text in
            guard let self, let item, self.player.currentItem === item,
                  self.itemGeneration == generation, !self.externalSubActive,
                  self.alignedSubtitlePublication?.isRevoked != true else { return }
            self.subtitleOverlay?.setText(text, followsControls: self.nativeSubtitleOverlayBridge?.followsControls == true)
        }
        DiagnosticsLog.log("avplayer", "WebVTT overlay attached: app-local subtitle appearance; native suppression waits for text")
    }

    /// Load an EXTERNAL srt/vtt subtitle (add-on or community-pooled) and render it ourselves over the
    /// AVPlayerLayer. AVFoundation cannot side-load or time-shift an external SRT, so we: download the file
    /// (reusing the shared subtitle cache/session + 12s timeout + one retry), parse it into timed cues, load
    /// them into the renderer, and drive the overlay from the player clock. Turning this on hides any
    /// AVPlayer-native legible track so subtitles never double up. `completion(true)` once cues are loaded.
    func addExternalSubtitle(url: String, title: String, lang: String,
                             timeout: TimeInterval, completion: ((Bool) -> Void)?) {
        retireSubtitleAlignment(cause: .successor)
        externalSubtitleRequestRevision &+= 1
        let requestRevision = externalSubtitleRequestRevision
        // Keep the current selection during I/O. A failed/empty subtitle must not erase a working native
        // track. The revision reserves this request's right to commit, not a claim that cues already exist.
        guard let remote = URL(string: url),
              let requestToken = activeLoadToken,
              let requestItem = item,
              owns(requestItem, loadToken: requestToken) else {
            completion?(false)
            return
        }
        let finish: @MainActor @Sendable (Bool) -> Void = { ok in completion?(ok) }
        SubtitleFileFetcher.fetch(remote, timeout: timeout) { [weak self] data in
            guard let data else {
                Task { @MainActor in finish(false) }
                return
            }
            Task { @MainActor in
                // A superseded fetch must not start parser work. Parsing is pure value work; keep it
                // off the main actor, then recheck the same item and selection revision before commit.
                guard let self,
                      self.owns(requestItem, loadToken: requestToken),
                      self.externalSubtitleRequestRevision == requestRevision else {
                    finish(false)
                    return
                }
                let cues = await Task.detached(priority: .utility) {
                    SubtitleCueRenderer.parse(data: data)
                }.value
                guard !cues.isEmpty else { finish(false); return }
                guard self.owns(requestItem, loadToken: requestToken),
                      self.externalSubtitleRequestRevision == requestRevision else {
                    finish(false)
                    return
                }
                self.externalSubtitlePermit = nil
                self.externalLocalSubtitleID = nil
                self.subtitleRenderer.load(cues: cues)
                self.externalSubLabel = (title: title, lang: lang)
                self.updatePendingSelectionIntent { $0.selectExternalSubtitle() }
                self.selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
                finish(true)
            }
        }
    }

    /// Stop rendering the external overlay subtitle. Native track selection is untouched, so the caller can
    /// then select an embedded track or leave subtitles Off.
    ///
    /// `discardingCues: false` (the selection path) KEEPS the parsed cues and the published row, exactly as
    /// libmpv keeps a sub-added file in its track list after you switch to Off: the viewer can come back to it
    /// from the picker. Dropping the row here instead would make an add-on subtitle a one-way door, because
    /// the chrome has already hidden that add-on's own row (it lives in `addedSubURLs`) on the promise that
    /// the subtitle re-appears in the ordinary track list. `discardingCues: true` is the title-change reset.
    private func disableExternalSubtitle(discardingCues: Bool = false) {
        retireSubtitleAlignment(cause: .successor)
        // Cancellation is required even when keeping parsed cues for a picker detour: a newer selection may
        // re-activate them, but delayed settlement work from the old one must never do so on its own.
        externalSubtitleSettlement.clear()
        externalSubtitleRequestRevision &+= 1
        subtitleSelectionRevision &+= 1
        externalSubActive = false
        subtitleOverlay?.setText(nil)
        guard discardingCues else { return }
        externalSubLabel = nil
        externalSubtitlePermit = nil
        externalLocalSubtitleID = nil
        subtitleRenderer.clear()
    }

    /// A local companion may lose its grant after successful raw settlement,
    /// including while paused. Remove only expired cues, preserving any newer pick.
    func withdrawExpiredDownloadSubtitle(load: PlayerLoadToken, file: URL) {
        guard activeLoadToken == load, externalLocalSubtitleID == file,
              externalSubtitlePermit?() == false else { return }
        if let request = automaticSubtitleRequest, !request.permitsUse() {
            retireSubtitleAlignment(revealRequestedFile: false, cause: .ownerRevoked)
        }
        if externalSubActive { subtitleOverlay?.setText(nil) }
        externalSubActive = false
        externalSubtitleSettlement.clear()
        externalSubLabel = nil
        externalSubtitlePermit = nil
        externalLocalSubtitleID = nil
        subtitleRenderer.clear()
        publishTrackListIfTopologyReady()
    }

    /// AVFoundation cannot time-shift native embedded/HLS legible renditions. Only the VortX-owned external
    /// cue renderer consumes `setSubDelay`, so the chrome must gate its Sync controls on this live capability.
    var subtitleDelayAvailable: Bool { externalSubActive }

    var subtitleAlignmentRevision: UInt64? { subtitleAlignmentGeneration }

    private func retireSubtitleAlignment(revealRequestedFile: Bool = true,
        cause: AVSubtitleRequestRetirementCause? = nil) {
        let resolvedCause: AVSubtitleRequestRetirementCause
        if let cause {
            resolvedCause = cause
        } else if let request = automaticSubtitleRequest,
                  request.kind == .explicitKeepCurrent, request.nativeCommitStarted,
                  let publication = request.publication {
            resolvedCause = publication.claimOwnerRevocationForDefaultRetirement()
                ? .ownerRevoked : .uncertainNativeCommit
        } else {
            resolvedCause = .successor
        }
        if let request = automaticSubtitleRequest, request.retirementCause == nil {
            request.retirementCause = resolvedCause
        }
        subtitleAlignmentGeneration &+= 1
        automaticSubtitleTask?.cancel()
        automaticSubtitleTask = nil
        automaticSubtitleRequest = nil
        let originalPublication = alignedSubtitlePublication
        let denyPendingSettlement = resolvedCause == .ownerRevoked
            || resolvedCause == .uncertainNativeCommit
            || resolvedCause == .cancelledNativeCommit
        let revokedFile = (externalSubActive || externalSubtitleSettlement.hasPendingIntent)
            && externalSubtitlePermit?() == false
        let reveal = revealRequestedFile && !denyPendingSettlement && !revokedFile
            && originalPublication?.isRevoked != true
        alignedSubtitlePublication = nil
        alignedSubtitlePresentation = nil
        alignedSubtitleSelection = nil
        alignedSubtitleClock = .init()
        if !reveal {
            // Owner revocation and uncertain/canceled native commits are not instructions to
            // reveal old raw cues. Deny pending settlement as well as corrected publication.
            externalSubtitleSettlement.clear()
            externalSubtitleRequestRevision &+= 1
            subtitleSelectionRevision &+= 1
            externalSubActive = false
            subtitleOverlay?.setText(nil)
            // The cleanup receipt follows the actual owning-actor clear, including deinit.
            originalPublication?.close()
            return
        }
        // A manual timing/visibility decision reveals the SAME retained ordinary requested file.
        // Retirement never mounts a file, selects a native row, changes Off, or adopts a new owner.
        if externalSubActive {
            subtitleOverlay?.setCue(subtitleRenderer.activeCue(atClock: RemuxResumePolicy.presented(
                playerSeconds: player.currentTime().seconds, origin: remuxTimelineOrigin)))
        }
        originalPublication?.close()
    }

    func cancelAutomaticSubtitleAlignment(ifRequestGeneration original: UInt64) {
        guard let request = automaticSubtitleRequest, request.generation == original else { return }
        let cause: AVSubtitleRequestRetirementCause = request.kind == .explicitKeepCurrent
            && request.nativeCommitStarted ? .cancelledNativeCommit : .successor
        retireSubtitleAlignment(revealRequestedFile: cause != .cancelledNativeCommit, cause: cause)
    }

    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection? { alignedSubtitleSelection }

    private func automaticSubtitleRequestIsCurrent(_ generation: UInt64) -> Bool {
        guard let original = automaticSubtitleRequest, original.generation == generation else { return false }
        return ownsAutomaticSubtitle(original)
    }

    private func ownsAutomaticSubtitle(_ original: AutomaticSubtitleRequest) -> Bool {
        original.permitsUse() && automaticSubtitleRequest === original && subtitleAlignmentGeneration == original.generation
            && externalSubtitleRequestRevision == original.requestRevision
            && itemGeneration == original.itemGeneration && playbackMountIdentity == original.mountIdentity
            && owns(original.item, loadToken: original.load)
            && original.publication === alignedSubtitlePublication
            && alignedSubtitlePublication?.isRevoked != true
    }

    /// Normal AVKit add-on selection remains one download and one ordinary raw mount. When a genuine
    /// original selected local text reference exists, a bounded actual reader/query prepares corrected
    /// presentation. Unsupported/low-confidence cases keep that requested raw file. No arbitrary source
    /// URL, media-option ordinal, ambient post-await generation or lossy reparse grants alignment.
    func selectExternalSubtitleAutomatically(url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        guard let remote = URL(string: url) else { completion(.failed); return nil }
        return selectAutomaticExternalSubtitle(remote: remote, url: url, title: title, lang: lang,
            owner: owner, localSource: nil, completion: completion)
    }

    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        guard source.permitsUse(), activeLoadToken == expectedLoad,
              subtitleAlignmentRevision == expectedRevision else { completion(.superseded); return nil }
        return selectAutomaticExternalSubtitle(remote: source.identityURL,
            url: source.identityURL.absoluteString, title: title, lang: lang,
            owner: owner, localSource: source, completion: completion)
    }

    /// Explicit keep-current alignment consumes only the already guarded bytes. AV can offer this
    /// action only while one genuine local embedded text track is selected and capturable.
    func alignLocalExternalSubtitle(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerSubtitleAlignmentResult) -> Void
    ) -> UInt64? {
        guard source.permitsUse(), activeLoadToken == expectedLoad,
              subtitleAlignmentRevision == expectedRevision,
              let originalItem = item, let originalLoad = activeLoadToken,
              owns(originalItem, loadToken: originalLoad) else {
            completion(.superseded)
            return nil
        }
        guard #available(iOS 26.0, tvOS 26.0, macOS 26.0, *),
              source.format == "srt", source.data.count <= 1_024 * 1_024,
              !lastLoadLive, !isRemuxMounted, remuxTimelineOrigin == 0,
              subtitleRenderer.offset == 0, !externalSubActive,
              !externalSubtitleSettlement.hasPendingIntent,
              selectionTopologyGeneration == itemGeneration,
              let group = subGroup,
              let selectedOption = originalItem.currentMediaSelection.selectedMediaOption(in: group),
              let reference = AVKitSubtitleReferenceCapture.capture(item: originalItem) else {
            completion(.unavailable)
            return nil
        }

        // A fresh request supersedes stale work without touching the selected native subtitle. The
        // retained reference and selected option belong to this exact item and are never recaptured.
        retireSubtitleAlignment(cause: .successor)
        externalSubtitleRequestRevision &+= 1
        let request = AutomaticSubtitleRequest(generation: subtitleAlignmentGeneration,
            requestRevision: externalSubtitleRequestRevision, item: originalItem, load: originalLoad,
            itemGeneration: itemGeneration, mountIdentity: playbackMountIdentity, owner: owner,
            kind: .explicitKeepCurrent,
            permitsUse: source.permitsUse)
        automaticSubtitleRequest = request
        // The task and its main-actor callbacks capture this witness, never the non-Sendable AVFoundation
        // objects themselves: Xcode 26's region checker rejects those inside the task.
        let selection = NativeSubtitleSelectionWitness(item: originalItem, group: group, option: selectedOption)
        automaticSubtitleTask = Task { @MainActor [weak self] in
            guard let self else {
                completion(.superseded)
                return
            }
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }
            let timings: [SubtitleReferenceNativeQuery.Timing]
            do {
                timings = try await reference.read { [weak self] in
                    guard let self else { return false }
                    return self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                        && selection.isUnchanged
                }
            } catch {
                let current = self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                    && selection.isUnchanged
                self.finishExplicitSubtitlePreparation(request)
                completion(current ? .unavailable : .superseded)
                return
            }
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled,
                  selection.isUnchanged else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }
            let job = UUID()
            let result = await Task.detached(priority: .utility) {
                () -> (SubtitleReferencePresentation.Prepared?, [SubtitleCue]) in
                guard let file = SubtitleReferenceNativeQuery.align(externalSRT: source.data,
                    reference: timings, originalJob: job).file,
                      let prepared = try? SubtitleReferencePresentation.prepare(file) else {
                    return (nil, [])
                }
                return (prepared, SubtitleCueRenderer.parse(data: source.data))
            }.value
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled,
                  selection.isUnchanged else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }
            guard let prepared = result.0, !result.1.isEmpty else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.unmatched)
                return
            }
            do {
                try await reference.validateAfterPreparation { [weak self] in
                    guard let self else { return false }
                    return self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                        && selection.isUnchanged
                }
            } catch {
                let current = self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                    && selection.isUnchanged
                self.finishExplicitSubtitlePreparation(request)
                completion(current ? .unavailable : .superseded)
                return
            }
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled,
                  source.permitsUse(), self.player.currentItem === originalItem,
                  selection.isUnchanged,
                  !self.externalSubActive else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }

            guard let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }
            let publication = AVKitSubtitleAlignmentPublication { [weak self] original in
                guard let self, self.alignedSubtitlePublication === original else { return }
                self.alignedSubtitlePublication = nil
                self.retireSubtitleAlignment(revealRequestedFile: false, cause: .ownerRevoked)
            }
            guard let registration = CredentialPublicationOutbox.registerSubtitleRenderer(effect,
                revoke: { publication.revoke() }), publication.install(registration),
                  self.ownsAutomaticSubtitle(request), !publication.isRevoked else {
                CredentialPublicationOutbox.endSubtitleEffect(effect)
                publication.close()
                self.finishExplicitSubtitlePreparation(request)
                completion(.superseded)
                return
            }
            request.publication = publication
            self.alignedSubtitlePublication = publication

            // This is the first mutation of the current subtitle selection. A pending/native
            // acknowledgement is owned by the same request and cannot publish after retirement.
            request.nativeCommitStarted = true
            self.externalSubtitlePermit = request.permitsUse
            self.externalLocalSubtitleID = source.identityURL
            self.subtitleRenderer.load(cues: result.1)
            self.externalSubLabel = (title: title, lang: lang)
            self.updatePendingSelectionIntent { $0.selectExternalSubtitle() }
            self.selectNativeSubtitle(nil, activatingExternalAfterSettlement: true,
                preservingAutomaticRequest: request.generation)
            CredentialPublicationOutbox.endSubtitleEffect(effect)

            let settled = await self.awaitExplicitNativeSubtitleSettlement(request)
            guard settled, self.ownsAutomaticSubtitle(request), !Task.isCancelled,
                  request.rawSettled, self.externalSubActive,
                  selection.isCleared else {
                self.failExplicitSubtitleAfterNativeChange(request, completion: completion)
                return
            }
            guard let finalEffect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                self.failExplicitSubtitleAfterNativeChange(request, completion: completion)
                return
            }
            guard self.ownsAutomaticSubtitle(request), !publication.isRevoked else {
                CredentialPublicationOutbox.endSubtitleEffect(finalEffect)
                self.failExplicitSubtitleAfterNativeChange(request, completion: completion)
                return
            }
            self.alignedSubtitlePresentation = prepared
            self.alignedSubtitleSelection = .init(url: source.identityURL.absoluteString,
                title: title, lang: lang)
            self.alignedSubtitleClock = .init()
            self.updateSubtitleOverlay(atClock: RemuxResumePolicy.presented(
                playerSeconds: self.player.currentTime().seconds, origin: self.remuxTimelineOrigin))
            CredentialPublicationOutbox.endSubtitleEffect(finalEffect)
            guard !publication.isRevoked, self.ownsAutomaticSubtitle(request) else {
                self.failExplicitSubtitleAfterNativeChange(request, completion: completion)
                return
            }
            self.automaticSubtitleTask = nil
            completion(.aligned)
        }
        return request.generation
    }

    /// Attempt-capable only: this exact AV item has a capturable local embedded text reference. The
    /// protected/self-contained/format checks belong to its asynchronous reader; the explicit request
    /// retains the actual owner and source permission checks before preparation and publication.
    var automaticSubtitleAlignmentAvailable: Bool {
        guard #available(iOS 26.0, tvOS 26.0, macOS 26.0, *),
              !lastLoadLive, !isRemuxMounted, remuxTimelineOrigin == 0,
              subtitleRenderer.offset == 0, !externalSubActive,
              !externalSubtitleSettlement.hasPendingIntent,
              selectionTopologyGeneration == itemGeneration,
              let current = item, let load = activeLoadToken,
              owns(current, loadToken: load), let group = subGroup,
              current.currentMediaSelection.selectedMediaOption(in: group) != nil else { return false }
        return AVKitSubtitleReferenceCapture.capture(item: current) != nil
    }

    private func selectAutomaticExternalSubtitle(remote: URL, url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner?, localSource: PlayerLocalSubtitleSource?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        guard let originalItem = item, let originalLoad = activeLoadToken,
              owns(originalItem, loadToken: originalLoad) else { completion(.superseded); return nil }
        retireSubtitleAlignment(cause: .successor)
        externalSubtitleRequestRevision &+= 1
        var permitsUse: @Sendable () -> Bool = { true }
        if let localSource { permitsUse = localSource.permitsUse }
        let request = AutomaticSubtitleRequest(generation: subtitleAlignmentGeneration,
            requestRevision: externalSubtitleRequestRevision, item: originalItem, load: originalLoad,
            itemGeneration: itemGeneration, mountIdentity: playbackMountIdentity, owner: owner,
            permitsUse: permitsUse)
        automaticSubtitleRequest = request
        // Capture while the real native row is selected. Our subsequent raw mount is expected to
        // deselect it. Off, HLS/remux, protected/nonlocal and unsupported text stay ordinary selection.
        // Guest/legacy contexts keep their established ordinary subtitle selection. Without an
        // actual native owner they cannot acquire a reference, score, or publish corrected output.
        let reference = owner != nil && !lastLoadLive && !isRemuxMounted && !externalSubActive
            && remuxTimelineOrigin == 0 && subtitleRenderer.offset == 0
            && selectionTopologyGeneration == itemGeneration
            && subGroup.map({ originalItem.currentMediaSelection.selectedMediaOption(in: $0) != nil }) == true
            ? AVKitSubtitleReferenceCapture.capture(item: originalItem) : nil
        automaticSubtitleTask = Task { @MainActor [weak self] in
            let data: Data?
            if let localSource { data = localSource.data }
            else {
                data = await withCheckedContinuation { continuation in
                    SubtitleFileFetcher.fetch(remote, timeout: 12) { continuation.resume(returning: $0) }
                }
            }
            guard let self else { completion(.superseded); return }
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled else {
                completion(.superseded); return
            }
            guard let data else { self.finishAutomaticSubtitle(request); completion(.failed); return }
            let cues = await Task.detached(priority: .utility) { SubtitleCueRenderer.parse(data: data) }.value
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled else {
                completion(.superseded); return
            }
            guard !cues.isEmpty else { self.finishAutomaticSubtitle(request); completion(.failed); return }
            var mountEffect: CredentialPublicationOutbox.SubtitleEffectLease?
            if let owner {
                guard let admitted = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                    self.finishAutomaticSubtitle(request); completion(.superseded); return
                }
                mountEffect = admitted
                let publication = AVKitSubtitleAlignmentPublication { [weak self] original in
                    guard let self, self.alignedSubtitlePublication === original else { return }
                    self.alignedSubtitlePublication = nil
                    self.retireSubtitleAlignment(revealRequestedFile: false, cause: .ownerRevoked)
                }
                guard let registration = CredentialPublicationOutbox.registerSubtitleRenderer(admitted,
                    revoke: { publication.revoke() }), publication.install(registration),
                    self.ownsAutomaticSubtitle(request), !publication.isRevoked else {
                    CredentialPublicationOutbox.endSubtitleEffect(admitted)
                    publication.close(); self.finishAutomaticSubtitle(request); completion(.superseded); return
                }
                request.publication = publication
                self.alignedSubtitlePublication = publication
            }
            // Owner-bearing selection registers pending raw acknowledgement before leaving its
            // effect. Owner-nil ordinary selection keeps the existing item/load/revision guards;
            // no native owner or account grant is invented for that compatibility path.
            self.externalSubtitlePermit = request.permitsUse
            self.externalLocalSubtitleID = localSource?.identityURL
            self.subtitleRenderer.load(cues: cues)
            self.externalSubLabel = (title: title, lang: lang)
            self.updatePendingSelectionIntent { $0.selectExternalSubtitle() }
            self.selectNativeSubtitle(nil, activatingExternalAfterSettlement: true,
                preservingAutomaticRequest: request.generation)
            if let mountEffect { CredentialPublicationOutbox.endSubtitleEffect(mountEffect) }
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled else {
                completion(.superseded); return
            }
            let mounted = await self.awaitAutomaticRawSettlement(request)
            guard mounted.succeeded else {
                self.finishAutomaticSubtitle(request); completion(mounted); return
            }
            guard let reference, let owner, data.count <= 1_024 * 1_024 else {
                self.finishAutomaticSubtitle(request); completion(.selectedWithoutAlignment); return
            }
            let timings: [SubtitleReferenceNativeQuery.Timing]
            do {
                timings = try await reference.read { [weak self] in
                    self?.ownsAutomaticSubtitle(request) == true && !Task.isCancelled
                }
            } catch {
                let current = self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                self.finishAutomaticSubtitle(request)
                completion(current ? .selectedWithoutAlignment : .superseded)
                return
            }
            let job = UUID()
            let prepared = await Task.detached(priority: .utility) { () -> SubtitleReferencePresentation.Prepared? in
                guard let file = SubtitleReferenceNativeQuery.align(externalSRT: data,
                    reference: timings, originalJob: job).file else { return SubtitleReferencePresentation.Prepared?.none }
                return try? SubtitleReferencePresentation.prepare(file)
            }.value
            guard self.ownsAutomaticSubtitle(request), !Task.isCancelled else {
                completion(.superseded); return
            }
            guard let prepared else {
                self.finishAutomaticSubtitle(request); completion(.selectedWithoutAlignment); return
            }
            do {
                try await reference.validateAfterPreparation { [weak self] in
                    self?.ownsAutomaticSubtitle(request) == true && !Task.isCancelled
                }
            } catch {
                let current = self.ownsAutomaticSubtitle(request) && !Task.isCancelled
                self.finishAutomaticSubtitle(request)
                completion(current ? .selectedWithoutAlignment : .superseded)
                return
            }
            // The same confirmed raw-mount receipt remains current after every suspension.
            guard request.rawSettled, self.externalSubActive,
                  request.selectionRevision == self.subtitleSelectionRevision,
                  self.subGroup.map({ originalItem.currentMediaSelection.selectedMediaOption(in: $0) == nil }) ?? true else {
                self.finishAutomaticSubtitle(request); completion(.selectedWithoutAlignment); return
            }
            guard let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                self.finishAutomaticSubtitle(request); completion(.superseded); return
            }
            guard let publication = request.publication,
                  self.alignedSubtitlePublication === publication,
                  self.ownsAutomaticSubtitle(request),
                  !publication.isRevoked, !Task.isCancelled else {
                CredentialPublicationOutbox.endSubtitleEffect(effect)
                if self.automaticSubtitleRequest === request {
                    self.retireSubtitleAlignment(revealRequestedFile: false, cause: .successor)
                }
                completion(.superseded); return
            }
            self.alignedSubtitlePresentation = prepared
            self.alignedSubtitleSelection = .init(url: url, title: title, lang: lang)
            self.alignedSubtitleClock = .init()
            self.updateSubtitleOverlay(atClock: RemuxResumePolicy.presented(
                playerSeconds: self.player.currentTime().seconds, origin: self.remuxTimelineOrigin))
            CredentialPublicationOutbox.endSubtitleEffect(effect)
            guard !publication.isRevoked, self.ownsAutomaticSubtitle(request) else {
                publication.close(); completion(.superseded); return
            }
            self.automaticSubtitleTask = nil
            completion(.aligned)
        }
        return request.generation
    }

    private func awaitExplicitNativeSubtitleSettlement(_ request: AutomaticSubtitleRequest) async -> Bool {
        guard request.kind == .explicitKeepCurrent else { return false }
        for _ in 0..<32 {
            guard ownsAutomaticSubtitle(request), !Task.isCancelled else { return false }
            if request.rawSettled, externalSubActive,
               request.selectionRevision == subtitleSelectionRevision,
               subGroup.map({ request.item.currentMediaSelection.selectedMediaOption(in: $0) == nil }) ?? true {
                return true
            }
            do { try await Task.sleep(nanoseconds: 125_000_000) }
            catch { return false }
        }
        return ownsAutomaticSubtitle(request) && !Task.isCancelled
            && request.rawSettled && externalSubActive
            && request.selectionRevision == subtitleSelectionRevision
            && (subGroup.map({ request.item.currentMediaSelection.selectedMediaOption(in: $0) == nil }) ?? true)
    }

    /// Once native selection has begun, an uncertain acknowledgement requires a stop. Retire only
    /// this original request; a newer user subtitle choice owns all later effects and presentation.
    private func failExplicitSubtitleAfterNativeChange(_ request: AutomaticSubtitleRequest,
        completion: (PlayerSubtitleAlignmentResult) -> Void) {
        if request.nativeCommitStarted, request.retirementCause == nil,
           request.publication?.claimOwnerRevocationForDefaultRetirement() == true {
            request.retirementCause = .ownerRevoked
        }
        if let cause = request.retirementCause {
            switch cause {
            case .ownerRevoked, .uncertainNativeCommit, .cancelledNativeCommit:
                completion(request.nativeCommitStarted ? .needsStop : .superseded)
            case .successor, .engineTeardown:
                completion(.superseded)
            }
            return
        }
        guard automaticSubtitleRequest === request else {
            completion(request.nativeCommitStarted ? .needsStop : .superseded)
            return
        }
        guard request.nativeCommitStarted else {
            completion(.superseded)
            return
        }
        retireSubtitleAlignment(revealRequestedFile: false, cause: .uncertainNativeCommit)
        completion(.needsStop)
    }

    /// Release only this explicit pre-commit attempt. It has not changed native selection, so cleanup
    /// leaves the current subtitle, overlay and native reference untouched.
    private func finishExplicitSubtitlePreparation(_ request: AutomaticSubtitleRequest) {
        guard automaticSubtitleRequest === request, !request.nativeCommitStarted else { return }
        automaticSubtitleTask = nil
        automaticSubtitleRequest = nil
        subtitleAlignmentGeneration &+= 1
        externalSubtitleRequestRevision &+= 1
        if let publication = request.publication {
            if alignedSubtitlePublication === publication {
                alignedSubtitlePublication = nil
                alignedSubtitlePresentation = nil
                alignedSubtitleSelection = nil
                alignedSubtitleClock = .init()
            }
            publication.close()
        }
    }

    private func awaitAutomaticRawSettlement(_ request: AutomaticSubtitleRequest) async
        -> PlayerExternalSubtitleSelectionResult {
        guard request.kind == .automaticSelection else { return .needsStop }
        for _ in 0..<32 {
            guard ownsAutomaticSubtitle(request), !Task.isCancelled else { return .superseded }
            if request.rawSettled, externalSubActive,
               request.selectionRevision == subtitleSelectionRevision,
               subGroup.map({ request.item.currentMediaSelection.selectedMediaOption(in: $0) == nil }) ?? true {
                return .selectedWithoutAlignment
            }
            do { try await Task.sleep(nanoseconds: 125_000_000) }
            catch { return .superseded }
        }
        guard ownsAutomaticSubtitle(request), !Task.isCancelled else { return .superseded }
        // A failed request must not activate after its UI was told selection failed. This retires
        // only this original pending acknowledgement; it never restores a different native track.
        retireSubtitleAlignment(revealRequestedFile: false, cause: .successor)
        return .failed
    }

    private func finishAutomaticSubtitle(_ request: AutomaticSubtitleRequest) {
        guard automaticSubtitleRequest === request else { return }
        automaticSubtitleTask = nil
        // Keep the exact request until its already-issued raw settlement completes or a new user
        // decision retires it. This does not start/retry an alignment or adopt another generation.
    }

    /// Manual subtitle sync in seconds (positive = subtitles appear LATER, matching libmpv `sub-delay`). Applied
    /// as the renderer's offset, so the change is live: the next overlay update uses the new offset immediately.
    func setSubDelay(_ seconds: Double) {
        retireSubtitleAlignment(cause: .successor)
        subtitleRenderer.offset = seconds
        if externalSubActive {
            updateSubtitleOverlay(atClock: RemuxResumePolicy.presented(
                playerSeconds: player.currentTime().seconds, origin: remuxTimelineOrigin))
        }
    }
    /// No-op: AVFoundation exposes no audio-track time offset (unlike libmpv `audio-delay`). The chrome hides
    /// the audio-sync rows when this engine is active, so this is never reached from the UI on the AVPlayer path.
    func setAudioDelay(_ seconds: Double) {}
    /// Re-apply the user's subtitle appearance (size / colour / background). The VortX-owned external-cue
    /// overlay gets full styling; AVPlayer-NATIVE (embedded / HLS legible) tracks get best-effort styling via
    /// `AVTextStyleRule` (coarser than libass, but honours the same size / colour / background choices).
    func applySubtitleStyle() {
        if alignedSubtitlePublication?.isRevoked == true { subtitleOverlay?.setText(nil) }
        else { subtitleOverlay?.applyStyle() }
        applyEmbeddedSubtitleTextStyle()
        if let item = player.currentItem { refreshNativeSubtitleOverlay(for: item) }
    }

    /// Best-effort styling for AVPlayer-native subtitle tracks (P5, #76). AVFoundation exposes only a coarse
    /// text-markup surface via `AVTextStyleRule`, far short of libass, and
    /// only for text-based legible tracks, so this is honest best-effort, not full parity. Reads the SAME
    /// `SubtitleStyle` keys the libmpv path uses. Fail-soft: a nil rule just leaves the system default styling.
    private func applyEmbeddedSubtitleTextStyle() {
        guard let item = player.currentItem else { return }
        var attrs = AVEmbeddedSubtitleBackground.attributes(style: SubtitleStyle.backgroundId)
        let look = SubtitleStyle.activeLook
        if var fg = Self.argbComponents(fromHex: look.rgb) {
            fg[0] = look.textAlpha
            attrs[kCMTextMarkupAttribute_ForegroundColorARGB as String] = fg
        }
        if look.adjustments.bold { attrs[kCMTextMarkupAttribute_BoldStyle as String] = true }
        // The native position is the centre of the first line. Leave automatic placement untouched
        // on reset, and allow room for a second line when moving captions above the controls.
        let position = look.adjustments.position(in: subtitleViewport)
        if position != .bottom {
            let key = kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection as String
            attrs[key] = position == .top ? 12.0 : 62.0
        }
        if look.background == "outline", look.adjustments.edge != .automatic {
            let edge = look.adjustments.edge == .strong ? kCMTextMarkupCharacterEdgeStyle_Uniform : kCMTextMarkupCharacterEdgeStyle_None
            attrs[kCMTextMarkupAttribute_CharacterEdgeStyle as String] = edge
        }
        if look.boxAlpha > 0, var box = Self.argbComponents(fromHex: look.boxRGB) {
            box[0] = look.boxAlpha
            attrs[kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String] = box
        }
        // Named base sizes (40 / 55 / 72 / 92 libass px on a ~720 canvas) mapped to a percentage of video
        // height: Medium ~= 5%, scaling linearly, so the Smaller/Larger steps visibly change AVPlayer subs too.
        let pct = max(2.0, min(12.0, Double(SubtitleStyle.fontSize) / 11.0))
        attrs[kCMTextMarkupAttribute_BaseFontSizePercentageRelativeToVideoHeight as String] = pct
        item.textStyleRules = AVTextStyleRule(textMarkupAttributes: attrs).map { [$0] }
    }

    /// Parse a `#RRGGBB` hex string into the [alpha, red, green, blue] 0...1 component array
    /// `kCMTextMarkupAttribute_ForegroundColorARGB` expects (opaque alpha). nil on a malformed string.
    private static func argbComponents(fromHex hex: String) -> [Double]? {
        let s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        return [1.0, r, g, b]
    }

    /// The current external-subtitle delay in seconds, so the sync-capture path can pool the learned offset.
    func currentSubDelaySeconds() -> Double { subtitleRenderer.offset }

    /// Push the cue that should be visible at player clock time `clock` into the overlay (nil hides it). No-op
    /// when no external sub is loaded, so native/embedded subtitle selection is never disturbed.
    private func updateSubtitleOverlay(atClock clock: Double) {
        guard externalSubActive else { return }
        guard alignedSubtitlePublication?.isRevoked != true else {
            subtitleOverlay?.setText(nil)
            return
        }
        if let prepared = alignedSubtitlePresentation,
           let publication = alignedSubtitlePublication, !publication.isRevoked {
            let update = alignedSubtitleClock.sample(prepared, mediaSeconds: clock,
                manualDelaySeconds: subtitleRenderer.offset)
            if update.changed { subtitleOverlay?.setPreparedPresentation(update.presentation) }
            return
        }
        subtitleOverlay?.setCue(subtitleRenderer.activeCue(atClock: clock))
    }

    // MARK: Chapters / media info

    /// Asset chapter markers, populated async once the item is ready (see `loadChapters`). Empty until then
    /// and for assets that carry none, so the Chapters panel simply shows nothing.
    func chapters() -> [MPVChapter] { loadedChapters }

    /// Encoded video height (so the chrome's metadata line can label "4K" / "1080p") and the active audio
    /// codec name. Height comes from the item's presentation size (its decoded frame dimensions); the codec
    /// from the selected audible option's media format. Both are best-effort and empty before the item loads.
    func mediaSummary() -> (width: Int, height: Int, audioCodec: String, audioChannels: Int) {
        let size = item?.presentationSize ?? .zero
        return (
            width: Int(size.width),
            height: Int(size.height),
            audioCodec: selectedAudioCodec(),
            audioChannels: selectedAudioChannels())
    }

    /// Source/decoded format facts, not a launch filename or the display's supported modes.
    func playbackMetadataFacts() -> PlaybackMetadataFacts {
        guard let currentItem = player.currentItem, item === currentItem,
              activeLoadToken != nil else { return PlaybackMetadataFacts() }
        let selected = tracks(ofType: "audio").first { $0.selected && $0.isSelectable }
        let currentSelection = audioGroup.flatMap {
            currentItem.currentMediaSelection.selectedMediaOption(in: $0)
        }
        let sourceBacked = !remuxSourceAudioTracks.isEmpty
        let audioIDBefore = sourceBacked ? selectedRemuxAudioSourceIndex : currentSelection.flatMap { option in
            audioGroup?.options.firstIndex(of: option)
        }
        let summary = mediaSummary()
        let finalSelection = audioGroup.flatMap {
            currentItem.currentMediaSelection.selectedMediaOption(in: $0)
        }
        let audioIDAfter = sourceBacked ? selectedRemuxAudioSourceIndex : finalSelection.flatMap { option in
            audioGroup?.options.firstIndex(of: option)
        }
        let audioCurrent = PlaybackMetadataFacts.audioSelectionMatches(
            selectedRowID: selected?.id, beforeID: audioIDBefore, afterID: audioIDAfter)
        let owned = badgeMetadataItem === currentItem && badgeMetadataSelection === currentSelection
        let audioCacheOwned = owned && currentSelection === finalSelection
        return PlaybackMetadataFacts(
            width: summary.width, height: summary.height,
            dynamicRange: owned ? badgeVideoRange : .unknown,
            audioSelected: audioCurrent, audioLanguage: audioCurrent ? (selected?.lang ?? "") : "",
            audioCodec: audioCurrent ? summary.audioCodec : "",
            audioChannels: !audioCurrent ? 0 : (summary.audioChannels > 0
                ? summary.audioChannels : (audioCacheOwned ? badgeNativeAudioChannels : 0)))
    }

    private func retireBadgeMetadata() {
        badgeMetadataTask?.cancel(); badgeMetadataTask = nil
        if badgeMetadataRevision < UInt64.max { badgeMetadataRevision += 1 }
        badgeMetadataAttempted = false; badgeMetadataItem = nil; badgeMetadataSelection = nil
        badgeVideoRange = .unknown; badgeNativeAudioChannels = 0
        infoFormat = .init()
        infoNativeProfile = nil
    }

    /// Owned KVO events invalidate both successful and unavailable samples. No self-published retry loop.
    private func badgeMetadataDidChange(_ item: AVPlayerItem, loadToken: PlayerLoadToken) {
        guard owns(item, loadToken: loadToken) else { return }
        retireBadgeMetadata()
        publishTrackListIfTopologyReady()
    }

    /// One metadata attempt per actual item/selection/revision. No timer or transport-clock polling.
    private func refreshBadgeMetadataIfNeeded(_ item: AVPlayerItem) {
        guard player.currentItem === item, let loadToken = activeLoadToken,
              badgeMetadataRevision < UInt64.max else { return }
        let selection = audioGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        if badgeMetadataItem === item, badgeMetadataSelection === selection,
           badgeMetadataAttempted || badgeMetadataTask != nil { return }
        retireBadgeMetadata()
        guard badgeMetadataRevision < UInt64.max else { return }
        let revision = badgeMetadataRevision
        let sourceAudioIndex = selectedRemuxAudioSourceIndex
        badgeMetadataItem = item; badgeMetadataSelection = selection
        badgeMetadataAttempted = true
        // These remux fields come from the admitted parsed stream/signaling, not contentIsDolbyVision.
        if isRemuxMounted {
            let range = DVPlaybackPolicy.remuxDisplayRange(
                dolbyVision: remuxHLSServer?.signaling?.dolbyVision
                    ?? remuxRemoteMount?.carriesDolbyVision ?? false,
                hdrFallback: usingHDRFallbackItem,
                videoRange: remuxHLSServer?.signaling?.displayVideoRange ?? remuxRemoteMount?.videoRange)
            switch range {
            case .dolbyVision: badgeVideoRange = .dolbyVision
            case .hdr10: badgeVideoRange = .pq
            case .hlg: badgeVideoRange = .hlg
            case .sdr: badgeVideoRange = .sdr
            }
        }
        badgeMetadataTask = Task { @MainActor [weak self, weak item] in
            guard let self, let item else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.player.currentItem === item
                    && self.activeLoadToken == loadToken
                    && self.badgeMetadataRevision == revision
                    && self.badgeMetadataItem === item
                    && self.badgeMetadataSelection === selection
                    && self.audioGroup.flatMap({ item.currentMediaSelection.selectedMediaOption(in: $0) }) === selection
                    && self.selectedRemuxAudioSourceIndex == sourceAudioIndex
            }
            var info = AVPlaybackInfo.Format(sourceAudioIndex: sourceAudioIndex)
            var nativeProfile: Int?
            var range = self.badgeVideoRange
            let enabledVideo = item.tracks.filter {
                $0.isEnabled && $0.assetTrack?.mediaType == .video
            }.compactMap { $0.assetTrack }
            // Multiple enabled alternate video tracks are ambiguous; never badge the first asset track.
            let video = enabledVideo.count == 1 ? enabledVideo : []
            guard current() else { return }
            for track in video {
                let formats = (try? await track.load(.formatDescriptions)) ?? []
                guard current() else { return }
                info.readVideo(formats)
                info.frameRate = (try? await track.load(.nominalFrameRate)).map(Double.init)
                guard current() else { return }
                let ranges = Set(formats.map { format -> String in
                    let codec = CMFormatDescriptionGetMediaSubType(format)
                    let atoms = CMFormatDescriptionGetExtension(
                        format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                        as? [String: Any]
                    if !self.isRemuxMounted, formats.count == 1,
                       let config = DVPlaybackPolicy.NativeDVConfiguration(
                           dvcC: atoms?["dvcC"] as? Data, dvvC: atoms?["dvvC"] as? Data),
                       config.hasRPU, config.hasBaseLayer {
                        nativeProfile = config.profile
                    }
                    if codec == 0x64766831 || codec == 0x64766865
                        || atoms?["dvvC"] != nil || atoms?["dvcC"] != nil || atoms?["dvwC"] != nil {
                        return PlaybackMetadataFacts.DynamicRange.dolbyVision.rawValue
                    }
                    let transfer = CMFormatDescriptionGetExtension(
                        format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                    if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                        return PlaybackMetadataFacts.DynamicRange.pq.rawValue
                    }
                    if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                        return PlaybackMetadataFacts.DynamicRange.hlg.rawValue
                    }
                    return PlaybackMetadataFacts.DynamicRange.unknown.rawValue
                })
                if !self.isRemuxMounted, !formats.isEmpty, self.videoOutput == nil {
                    self.videoOutput = self.preparePreviewOutput(
                        for: item,
                        dolbyVision: ranges.contains(PlaybackMetadataFacts.DynamicRange.dolbyVision.rawValue),
                        verifiedNativeFormat: true)
                }
                if ranges.count == 1, let observed = ranges.first {
                    let base = PlaybackMetadataFacts.DynamicRange(rawValue: observed) ?? .unknown
                    #if os(tvOS) || os(iOS)
                    // HDR eligibility alone does not distinguish DV from HDR10-only displays.
                    let supportsDV = range == .dolbyVision && AVPlayer.availableHDRModes.contains(.dolbyVision)
                    #else
                    let supportsDV = range == .dolbyVision && DVDisplaySupport.isCapable
                    #endif
                    // A fallback master excludes the DV variant even when the init still carries a DV atom.
                    if !self.usingHDRFallbackItem {
                        range = PlaybackMetadataFacts.avRange(observed: base, mounted: range,
                                                             supportsDolbyVision: supportsDV)
                    }
                } else if !formats.isEmpty {
                    range = .unknown // Mixed format descriptions are not proof of a currently selected range.
                }
                break // Do not turn an unselected alternate video track into the active badge.
            }
            // An enabled, single audio item track is an actual selection. Ambiguity stays unknown.
            let audio = item.tracks.filter { $0.isEnabled && $0.assetTrack?.mediaType == .audio }
            var channels = 0
            if audio.count == 1, let track = audio.first?.assetTrack {
                let formats = (try? await track.load(.formatDescriptions)) ?? []
                guard current() else { return }
                info.readAudio(formats)
                let counts = Set(formats.map {
                    CMAudioFormatDescriptionGetStreamBasicDescription($0).map { Int($0.pointee.mChannelsPerFrame) } ?? 0
                })
                if counts.count == 1, let count = counts.first, (1...64).contains(count) { channels = count }
            }
            guard current() else { return }
            // A default SDR display request does not prove the stream is SDR.
            if range != .unknown, range != .sdr { info.range = range }
            self.infoFormat = info
            self.infoNativeProfile = nativeProfile
            self.badgeVideoRange = range; self.badgeNativeAudioChannels = channels
            self.badgeMetadataTask = nil
            // Through the topology gate: readyToPlay starts this load before the audio and subtitle groups
            // exist, and no track list may publish until both have loaded. A load that finishes first is
            // carried by the gate's own publication once the groups are in (its refresh returns early).
            self.publishTrackListIfTopologyReady()
        }
    }

    /// Video frame rate for the community-subtitle release fingerprint (Gap 8). The libmpv engine reads the
    /// container-declared fps; AVFoundation surfaces the same via the video track's `nominalFrameRate`, loaded
    /// asynchronously at readyToPlay (see `loadContainerFrameRate`) and cached here. 0 until it resolves (and
    /// for an HLS asset, which reports no AVAssetTrack objects), which the fingerprint tolerates and rebuilds.
    func containerFrameRate() -> Double { containerFPS }

    /// A readout cannot latch the first-frame receipt or advance the recovery state.
    private var meterPositionSettled: Bool {
        recoveryPinnedSourceSeconds == nil && !seekEndBoundary.isPending &&
            !nativeStartupClock.isSeekPending(generation: itemGeneration)
    }

    /// Current-item evidence is available even for local assets with no access log.
    func playbackStats() -> [(String, String)] {
        playbackStats(readMeter: nil)
    }

    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] {
        guard let owner = activeLoadToken, let item, player.currentItem === item,
              nativeMediaAdmission?() != false else { return [] }
        var rows = [("Player", "AVPlayer")]
        func add(_ name: String, _ value: String?) {
            if let value { rows.append((name, value)) }
        }
        let selection = audioGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        let current = badgeMetadataItem === item && badgeMetadataSelection === selection
            && infoFormat.sourceAudioIndex == selectedRemuxAudioSourceIndex
        let format = current ? infoFormat : AVPlaybackInfo.Format()
        let signaling = remuxHLSServer?.signaling
        add("Container", PlaybackInfo.container(signaling?.sourceContainer))
        if remuxHLSServer != nil || remuxRemoteMount != nil { add("Video path", "AVPlayer · HLS remux") }
        else if isRemuxMounted { add("Video path", "fMP4") }
        if let width = Int(exactly: item.presentationSize.width), let height = Int(exactly: item.presentationSize.height) {
            add("Resolution", PlaybackInfo.resolution(width, height))
        }
        let signaledCodec = signaling?.videoCodec.split(separator: ".").first.map(String.init)
        add("Video codec", PlaybackInfo.videoCodec(format.videoCodec ?? signaledCodec))
        add("Frame rate", PlaybackInfo.fps(format.frameRate) ?? PlaybackInfo.fps(signaling?.fps)
            ?? PlaybackInfo.fps(remuxRemoteMount?.authoritativeFrameRate))
        let playingRates = item.tracks.filter { $0.isEnabled && $0.currentVideoFrameRate > 0 }
        if playingRates.count == 1 {
            add("Measured FPS", PlaybackInfo.fps(Double(playingRates[0].currentVideoFrameRate)))
        }
        // A Profile 7 source can be served as 8.1 and then fall back to only its HDR base.
        let nativeProfile = !isRemuxMounted && format.range == .dolbyVision ? infoNativeProfile : nil
        let profile = (signaling?.sourceDolbyVisionProfile ?? nativeProfile).flatMap {
            (1...10).contains($0) ? $0 : nil
        }
        let carriesDV = signaling?.dolbyVision ?? remuxRemoteMount?.carriesDolbyVision ?? false
        let inputRange = profile != nil || carriesDV ? "dolbyVision" : signaling?.sourceTransfer ?? format.range.rawValue
        add("Input range", PlaybackInfo.range(inputRange))
        add("Dolby Vision profile", profile.map(String.init))
        if isRemuxMounted {
            let delivered: String?
            if usingHDRFallbackItem {
                let base = signaling?.videoRange ?? remuxRemoteMount?.videoRange
                delivered = base?.utf8.count == 3 && base?.uppercased() == "HLG" ? "HLG" : "PQ"
            } else if format.range != .unknown {
                delivered = format.range.rawValue
            } else {
                delivered = carriesDV ? "dolbyVision" : signaling?.sourceTransfer
            }
            add("Renderer range", PlaybackInfo.range(delivered))
        }
        if let selectedRemuxAudioSourceIndex,
           let source = remuxSourceAudioTracks.first(where: { $0.sourceIndex == selectedRemuxAudioSourceIndex }) {
            if source.delivery == .transcode {
                let input = [PlaybackInfo.audioCodec(source.codec),
                             PlaybackInfo.audioFormat(channels: source.channels, rate: nil)].compactMap { $0 }
                if !input.isEmpty { add("Source audio", input.joined(separator: " · ")) }
                add("Delivery", String(localized: "Transcoded for AVPlayer"))
            } else if source.delivery == .streamCopy {
                add("Delivery", String(localized: "Stream copy to AVPlayer"))
            }
            let produced = source.outputCodec ?? (source.delivery == .transcode ? nil : source.codec)
            add("Audio codec", PlaybackInfo.audioCodec(format.audioCodec ?? produced))
            add("Audio format", PlaybackInfo.audioFormat(channels: format.channels ?? source.activeChannels,
                layout: format.layout, rate: format.sampleRate))
        } else if audioGroup == nil || selection != nil {
            let subtypes = selection?.mediaSubTypes ?? []
            let selected = subtypes.count == 1 ? AVPlaybackInfo.fourCC(subtypes[0].uint32Value) : nil
            add("Audio codec", PlaybackInfo.audioCodec(format.audioCodec ?? selected))
            add("Audio format", PlaybackInfo.audioFormat(channels: format.channels,
                layout: format.layout, rate: format.sampleRate))
        }
        let events = item.accessLog()?.events ?? []
        add("Indicated bitrate", PlaybackInfo.bitrate(events.last?.indicatedBitrate))
        if readMeter == nil { add("Transfer rate", PlaybackInfo.bitrate(events.last?.observedBitrate)) }
        let dropped = AVPlaybackInfo.sum(events.map(\.numberOfDroppedVideoFrames))
        if let dropped { add("Dropped", "\(dropped) total") }
        if let count = AVPlaybackInfo.sum(events.map(\.numberOfStalls)) { add("Stalls", String(count)) }
        let now = item.currentTime().seconds
        let ranges = item.loadedTimeRanges.map {
            let range = $0.timeRangeValue
            return (range.start.seconds, range.end.seconds)
        }
        if let readMeter {
            if meterPositionSettled, pendingRequestedSourcePositionSeconds == nil {
                let span = PlaybackMeterInput.bounds(at: now, ranges: ranges)
                let sourceSpan = span.flatMap { range -> ClosedRange<Double>? in
                    let start = range.lowerBound + remuxTimelineOrigin, end = range.upperBound + remuxTimelineOrigin
                    return start.isFinite && end.isFinite && start < end ? start...end : nil
                }
                readMeter(.init(path: isRemuxMounted ? .remux : .direct, revision: seekRequestGeneration,
                                running: playbackRequested, ahead: span.map { $0.upperBound - now }, cached: sourceSpan,
                                bytes: PlaybackMeterInput.totalBytes(events.map(\.numberOfBytesTransferred)), dropped: dropped,
                                activeTransferMbps: events.last.map { $0.observedBitrate / 1e6 }))
            }
        } else {
            add("Buffer", PlaybackInfo.buffer(AVPlaybackInfo.bufferAhead(at: now, ranges: ranges)))
        }
        if player.rate.isFinite, player.rate > 0, player.rate != 1 { add("Speed", "\(player.rate.formatted())×") }
        if player.isExternalPlaybackActive { add("Output route", String(localized: "External playback")) }
        guard owner == activeLoadToken, player.currentItem === item, nativeMediaAdmission?() != false else { return [] }
        return rows
    }

    /// The codec four-char-code of the selected audible option, lowercased to read like the libmpv codec
    /// names the metadata line already shows (e.g. "ec-3", "aac"). Empty when nothing is resolvable yet.
    private func selectedAudioCodec() -> String {
        if let selectedRemuxAudioSourceIndex,
           let source = remuxSourceAudioTracks.first(where: {
               $0.sourceIndex == selectedRemuxAudioSourceIndex
           }) {
            return source.activeCodec.lowercased()
        }
        guard let item = player.currentItem, let group = audioGroup,
              let option = item.currentMediaSelection.selectedMediaOption(in: group),
              let format = option.mediaSubTypes.first else { return "" }
        // mediaSubTypes is [NSNumber] of FourCharCodes; a FourCharCode is four ASCII bytes (high byte first).
        let code = format.uint32Value
        var chars = ""
        for shift in [24, 16, 8, 0] {
            let byte = UInt8(truncatingIfNeeded: code >> UInt32(shift))
            if byte > 32 { chars.append(Character(UnicodeScalar(byte))) }
        }
        return chars.lowercased()
    }

    /// Produced primary channel count for the selected remux row. A prior host that identifies a transcode but
    /// omits outputChannels stays unknown (0), while a fully legacy stream-copy row safely falls back to source.
    private func selectedAudioChannels() -> Int {
        guard let selectedRemuxAudioSourceIndex,
              let source = remuxSourceAudioTracks.first(where: {
                  $0.sourceIndex == selectedRemuxAudioSourceIndex
              }) else { return 0 }
        return source.activeChannels ?? 0
    }

    /// Load asset chapter markers off the main thread, then cache them and re-emit track-list so the chrome
    /// re-pulls `chapters()`. Cheap (a metadata read), and a no-chapter asset just yields []. Mirrors the
    /// async pattern of `loadSelectionGroups`.
    private func loadChapters() {
        guard let item = player.currentItem else { return }
        // DV remux lane (Gap 3): the served fMP4/HLS carries no chapter metadata, but the remux stream read the
        // source MKV's libav chapter list at open (same window as the source duration, which is already ready
        // here). Pull those directly; `loadChapterMetadataGroups` on the local HLS playlist would return none.
        if isRemuxMounted {
            let remuxChapters = remuxHLSServer?.chapters
                ?? remuxRemoteMount?.chapters ?? remuxLoader?.chapters ?? []
            if !remuxChapters.isEmpty {
                loadedChapters = remuxChapters
                    .map { MPVChapter(title: $0.title, start: $0.start) }
                    .sorted { $0.start < $1.start }
                publishTrackListIfTopologyReady()
            }
            return
        }
        let asset = item.asset
        Task { @MainActor in
            let locale = Locale.current
            let groups = (try? await asset.loadChapterMetadataGroups(
                bestMatchingPreferredLanguages: locale.language.languageCode.map { [$0.identifier] } ?? [])) ?? []
            guard player.currentItem === item else { return }   // a newer file loaded meanwhile
            var chapters: [MPVChapter] = []
            for group in groups {
                let start = group.timeRange.start.seconds
                guard start.isFinite else { continue }
                let titleItem = group.items.first { $0.commonKey == .commonKeyTitle }
                let title = (try? await titleItem?.load(.stringValue)) ?? nil
                chapters.append(MPVChapter(title: title ?? "", start: start))
            }
            guard player.currentItem === item else { return }
            loadedChapters = chapters.sorted { $0.start < $1.start }
            if !loadedChapters.isEmpty { publishTrackListIfTopologyReady() }
        }
    }

    /// HDR/DV metadata chip (Gap 7). The chrome lights its "HDR" chip off `MPVProperty.videoParamsSigPeak > 1.0`
    /// (a libmpv-only signal); AVPlayer exposes no sig-peak, so the chip never lit on the AVPlayer lane. Emit an
    /// equivalent > 1.0 peak when the content is HDR: DV is HDR by definition (`contentIsDolbyVision`), and a
    /// native HDR10 / HLG track is detected from its video format description's transfer function. SDR content
    /// emits nothing, so the chip correctly stays off. Any value > 1.0 works; 4.0 is a representative peak.
    private func emitDynamicRange(_ item: AVPlayerItem) {
        if contentIsDolbyVision {
            emit(MPVProperty.videoParamsSigPeak, 4.0)
            return
        }
        // Native (non-HLS) HDR10 / HLG: probe the video track transfer function off the main thread, then emit.
        // An HLS asset reports no AVAssetTrack objects, so this is a no-op there (its HDR chip stays off; the
        // access-log playbackStats still describe the stream). Identity-guarded like loadChapters.
        let asset = item.asset
        Task { @MainActor in
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard player.currentItem === item else { return }
            for track in tracks {
                let descs = (try? await track.load(.formatDescriptions)) ?? []
                guard player.currentItem === item else { return }
                for desc in descs {
                    guard let tf = CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else { continue }
                    if tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                        || tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                        self.emit(MPVProperty.videoParamsSigPeak, 4.0)
                        return
                    }
                }
            }
        }
    }

    /// Load the video track's nominal frame rate off the main thread and cache it for `containerFrameRate()`
    /// (Gap 8), using the non-deprecated async `load(.nominalFrameRate)`. No-op for HLS (no AVAssetTrack
    /// objects) and identity-guarded like loadChapters, so a later load never sees a stale value.
    private func loadContainerFrameRate(_ item: AVPlayerItem,
                                        loadToken: PlayerLoadToken,
                                        generation: UInt64) {
        let asset = item.asset
        Task { @MainActor in
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
                  player.currentItem === item else { return }
            for track in tracks {
                let fps = (try? await track.load(.nominalFrameRate)) ?? 0
                guard pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
                      player.currentItem === item else { return }
                if fps > 0 {
                    containerFPS = Double(fps)
                    #if os(tvOS)
                    // The ready callback may run before AVFoundation finishes this async property load.
                    // Reuse the same classifier/range/size request once the owned value arrives; the
                    // load-token + exact-item fence prevents a retired item from touching the display.
                    reassertRemuxDisplayMode(
                        for: item, loadToken: loadToken, generation: generation)
                    #endif
                    return
                }
            }
        }
    }

    #if os(tvOS)
    /// Reassert the existing remux display policy after AVFoundation's async frame-rate property resolves.
    /// This keeps the original classified-first, asset-fallback ordering without using the deprecated
    /// synchronous AVAssetTrack.nominalFrameRate accessor. A classified rate remains usable immediately;
    /// an asset-only rate is applied on this callback once its exact current load is known.
    private func reassertRemuxDisplayMode(for item: AVPlayerItem,
                                          loadToken: PlayerLoadToken,
                                          generation: UInt64) {
        guard isReady, isRemuxMounted,
              pendingLoadIsCurrent(loadToken: loadToken, generation: generation),
              self.item === item,
              player.currentItem === item else { return }
        let size = item.presentationSize
        let assetFPS = containerFPS
        let classifiedFPS = remuxHLSServer?.authoritativeFrameRate
            ?? remuxRemoteMount?.authoritativeFrameRate ?? 0
        if let fps = DVPlaybackPolicy.frameRate(
            classified: classifiedFPS, assetTrack: assetFPS) {
            let videoRange = remuxHLSServer?.signaling?.displayVideoRange
                ?? remuxRemoteMount?.videoRange
            let range = DVPlaybackPolicy.remuxDisplayRange(
                dolbyVision: remuxHLSServer?.signaling?.dolbyVision
                    ?? remuxRemoteMount?.carriesDolbyVision ?? false,
                hdrFallback: usingHDRFallbackItem, videoRange: videoRange)
            let requestedRange: ContentDynamicRange
            switch range {
            case .dolbyVision: requestedRange = .dolbyVision
            case .hdr10: requestedRange = .hdr10
            case .hlg: requestedRange = .hlg
            case .sdr: requestedRange = .sdr
            }
            HDRDisplayMode.request(requestedRange, fps: fps,
                                   width: Int(size.width), height: Int(size.height), in: nil)
            VXProbe.log(
                "dv",
                "AVPlayer ready -> re-asserted \(requestedRange.rawValue) display mode fps=\(fps) \(Int(size.width))x\(Int(size.height)) remux=\(isRemuxMounted)")
        } else {
            VXProbe.log(
                "dv",
                "AVPlayer ready -> display mode deferred: frame rate unknown \(Int(size.width))x\(Int(size.height)) remux=\(isRemuxMounted)")
        }
    }
    #endif

    // MARK: Decode / audio routing (AVFoundation-managed; no-ops on this engine)

    func setHardwareDecoding(_ on: Bool) {}
    var hardwareDecoding: Bool { true }
    func setAudioOutputMode(_ mode: AudioOutputMode) {}

    // MARK: Trickplay / HDR

    private func previewOutputForCurrentItem() -> AVPlayerItemVideoOutput? {
        guard let output = videoOutput, let item, player.currentItem === item,
              let token = activeLoadToken, pendingLoadIsCurrent(loadToken: token, generation: itemGeneration),
              !fatalErrorEmitted, !terminalLatch.hasEmitted else { return nil }
        return output
    }

    func captureFrameJPEGData(maxWidth: CGFloat, completion: @escaping (Data?) -> Void) {
        guard let output = previewOutputForCurrentItem() else {
            captureRemuxKeyframe(maxWidth: maxWidth, completion: completion)
            return
        }
        let time = player.currentTime()
        // Protected (FairPlay) or not-yet-rendered frames return nil here; fail soft (skip this capture tick).
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else {
            completion(nil); return
        }
        // CIImage retains this acquired frame as an immutable, lazy image graph.
        // Only SDK-Sendable CIImage/CIContext cross the utility queue; no raw
        // CVPixelBuffer, caller closure, or controller is transferred.
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let ctx = captureContext
        let delivery = AVPlayerFrameCaptureCompletion(completion)
        DispatchQueue.global(qos: .utility).async {
            let data = Self.encodeJPEG(from: image, maxWidth: maxWidth, context: ctx)
            DispatchQueue.main.async { delivery.deliver(data) }
        }
    }

    /// Decode one base picture outside AVPlayer from the local mux's closed
    /// segment. Native and hosted streams without local bytes use saved previews.
    private func captureRemuxKeyframe(maxWidth: CGFloat, completion: @escaping (Data?) -> Void) {
        let generation = itemGeneration
        let seconds = player.currentTime().seconds
        guard !keyframeCaptureInFlight, let server = remuxHLSServer, let token = activeLoadToken,
              pendingLoadIsCurrent(loadToken: token, generation: generation),
              let item, player.currentItem === item, !fatalErrorEmitted, !terminalLatch.hasEmitted,
              !player.isOutputObscuredDueToInsufficientExternalProtection, hasProducedPlayableVideoFrame,
              !seekEndBoundary.isPending, seconds.isFinite else { completion(nil); return }
        keyframeCaptureInFlight = true
        let context = captureContext
        let delivery = AVPlayerFrameCaptureCompletion(completion)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data: Data? = autoreleasepool {
                guard let frame = server.previewKeyframe(at: seconds),
                      let image = RemuxPreviewDecoder.image(configuration: frame.configuration, sample: frame.sample)
                else { return nil }
                return Self.encodeJPEG(from: image, maxWidth: maxWidth, context: context)
            }
            DispatchQueue.main.async { [weak self] in
                self?.keyframeCaptureInFlight = false
                guard let self, self.remuxHLSServer === server,
                      self.pendingLoadIsCurrent(loadToken: token, generation: generation),
                      let current = self.item, self.player.currentItem === current,
                      !self.player.isOutputObscuredDueToInsufficientExternalProtection,
                      !self.fatalErrorEmitted, !self.terminalLatch.hasEmitted else { delivery.deliver(nil); return }
                delivery.deliver(data)
            }
        }
    }

    /// Render the acquired image to an SDR thumbnail without changing the player's output settings.
    nonisolated private static func encodeJPEG(from ci: CIImage, maxWidth: CGFloat, context: CIContext) -> Data? {
        let width = ci.extent.width
        guard width > 0, ci.extent.height > 0 else { return nil }
        let scale = min(1, maxWidth / width)
        let image = scale < 1 ? ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ci
        guard let cg = context.createCGImage(image, from: image.extent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality as String: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
    /// AVPlayerLayer negotiates HDR/DV with the display itself, so there is no app-driven HDR toggle here.
    var hdrAvailable: Bool { false }

    func setOrientation(landscape: Bool) {}   // the hosting view controller drives device orientation

    // MARK: Rendering hand-off + PiP

    /// The AVPlayerLayer host calls this once its layer exists, so video gravity + PiP bind to the live layer.
    func attachLayer(_ layer: AVPlayerLayer) {
        if let previousLayer = playerLayer, previousLayer !== layer {
            resetPictureInPictureController(for: .layerReplacement)
        }
        playerLayer = layer
        layer.videoGravity = Self.gravity(for: videoSizeMode)
        installPictureInPictureController(on: layer)
    }

    private func installPictureInPictureController(on layer: AVPlayerLayer) {
        guard pipController == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            pipState.attach(supported: false, possible: false, active: false)
            publishPictureInPictureState()
            return
        }
        guard let pictureInPictureController = AVPictureInPictureController(playerLayer: layer) else {
            pipState.attach(supported: false, possible: false, active: false)
            publishPictureInPictureState()
            return
        }
        let callback = AVPlayerPiPDelegateBridge(controllerID: ObjectIdentifier(pictureInPictureController)) { [weak self] event in
            self?.receivePictureInPictureEvent(event)
        }
        pipDelegate = callback
        pictureInPictureController.delegate = callback
        // Only an explicit, admitted player action can start PiP. Background audio has its own policy.
        #if os(iOS)
        pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = false
        #endif
        pipController = pictureInPictureController
        let generation = pipState.attach(
            supported: true,
            possible: pictureInPictureController.isPictureInPicturePossible,
            active: pictureInPictureController.isPictureInPictureActive)
        callback.activate(generation: generation)
        publishPictureInPictureState()
        guard pictureInPictureGeneration(for: pictureInPictureController) == generation else { return }
        observePictureInPicture(pictureInPictureController, generation: generation, callback: callback)
    }

    /// Retire callbacks before stopping the presentation so a late AVKit event cannot revive it.
    private func resetPictureInPictureController(for event: AVPlayerPictureInPictureOwnershipEvent) {
        guard event.invalidatesController else { return }
        let retiredController = pipController
        let retiredDelegate = pipDelegate
        retiredDelegate?.retire()
        #if os(tvOS)
        let stopping = pipState.transition == .stopping
        #else
        let shouldStop = retiredController?.isPictureInPictureActive == true || pipState.isTransitioning
        #endif
        pipObservations.forEach { $0.invalidate() }
        pipObservations.removeAll()
        retiredController?.delegate = nil
        pipDelegate = nil
        pipController = nil
        pipState.invalidate()
        publishPictureInPictureState()
        #if os(tvOS)
        retiredController?.retireTVPictureInPicture(stopping: stopping)
        #else
        if shouldStop { retiredController?.stopPictureInPicture() }
        #endif
    }

    private func publishPictureInPictureState() {
        isPictureInPicturePossible = pipState.isAvailable
        isPictureInPictureActive = pipState.isActive
        pictureInPictureTransition = pipState.transition
        // PiP owns the AVPlayerLayer, not our sibling overlay. Restore native captions for the whole
        // transition; reattach inline styling after stop or failed start using the current item's selection.
        if let item = player.currentItem { refreshNativeSubtitleOverlay(for: item) }
    }

    private func pictureInPictureGeneration(
        for pictureInPictureController: AVPictureInPictureController
    ) -> UInt64? {
        guard pipController === pictureInPictureController, pipState.isSupported else { return nil }
        return pipState.generation
    }

    private func refreshPictureInPictureState(
        for pictureInPictureController: AVPictureInPictureController,
        generation: UInt64
    ) {
        guard pipController === pictureInPictureController,
              pipState.observe(
                possible: pictureInPictureController.isPictureInPicturePossible,
                active: pictureInPictureController.isPictureInPictureActive,
                generation: generation) else { return }
        publishPictureInPictureState()
    }

    private func observePictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController,
        generation: UInt64,
        callback: AVPlayerPiPDelegateBridge
    ) {
        let possible = pictureInPictureController.observe(
            \.isPictureInPicturePossible,
            options: [.initial, .new]) { [weak callback] observedController, _ in
                callback?.observe(observedController, generation: generation)
            }
        let active = pictureInPictureController.observe(
            \.isPictureInPictureActive,
            options: [.initial, .new]) { [weak callback] observedController, _ in
                callback?.observe(observedController, generation: generation)
            }
        pipObservations.append(contentsOf: [possible, active])
    }

    // MARK: Observation -> MPVProperty events

    private func owns(_ item: AVPlayerItem, loadToken: PlayerLoadToken) -> Bool {
        PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: loadToken,
            activeToken: activeLoadToken,
            capturedItemIsCurrent: self.item === item && player.currentItem === item
        )
    }

    private func observe(_ item: AVPlayerItem, loadToken: PlayerLoadToken) {
        #if os(iOS)
        // The mounted item, including any remux or local cache, decides its
        // route policy before playback starts. A URL hint can be misleading.
        AVPlayerAudioSession.activateForMovie(airPlayVideo: player.allowsExternalPlayback)
        #endif
        #if os(iOS) || os(tvOS)
        if mountedNextVideo != nil, !isRemuxMounted, let source = lastLoadURL,
           AirPlayVideoPolicy.permits(source, headers: lastLoadHeaders) {
            movieRouteObservation = NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .sink { [weak self, weak item] _ in
                    Task { @MainActor [weak self, weak item] in
                        guard let item else { return }
                        self?.reconcileMovieOutput(item, loadToken: loadToken)
                    }
                }
        }
        #endif
        #if os(tvOS)
        if owns(item, loadToken: loadToken) { reconcileTVPictureInPicture() }
        #else
        if owns(item, loadToken: loadToken) { reconcileInlinePictureInPicture() }
        #endif
        let observedGeneration = itemGeneration
        nativeStartupClock.reset(generation: observedGeneration)
        pictureProbe = VXProbe.enabled ? PlaybackPictureProbe() : nil
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor in self?.handleStatus(observedItem, loadToken: loadToken) }
        })
        observations.append(item.observe(\.tracks, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in self?.badgeMetadataDidChange(observedItem, loadToken: loadToken) }
        })
        observations.append(item.observe(\.presentationSize, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in self?.badgeMetadataDidChange(observedItem, loadToken: loadToken) }
        })
        observations.append(item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor in
                guard let self, self.owns(observedItem, loadToken: loadToken) else { return }
                self.emit(
                    MPVProperty.pausedForCache, observedItem.isPlaybackBufferEmpty,
                    loadToken: loadToken
                )
            }
        })
        observations.append(item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor in
                guard let self, observedItem.isPlaybackLikelyToKeepUp,
                      self.owns(observedItem, loadToken: loadToken) else { return }
                self.emit(MPVProperty.pausedForCache, false, loadToken: loadToken)
            }
        })
        observations.append(player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.owns(item, loadToken: loadToken) else { return }
                self.refreshNativeSubtitleOverlay(for: item)
            }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.owns(item, loadToken: loadToken) else { return }
                // Diagnostic: a player stuck at .waitingToPlayAtSpecifiedRate (1) with a buffering wait-reason
                // is the "mounts but never plays" signature; logging the reason pinpoints it in one test.
                DiagnosticsLog.log("avplayer", "timeControlStatus=\(player.timeControlStatus.rawValue) waitReason=\(player.reasonForWaitingToPlay?.rawValue ?? "none")")
                #if os(tvOS)
                if self.displayHold.isHolding {
                    if player.timeControlStatus != .paused { player.pause() }
                    return
                }
                #endif
                // AUTO-RESUME GUARD. The DV / remux lane is served to AVPlayer as a LIVE, indefinite-duration
                // HLS (a sliding window with no EXT-X-ENDLIST) with automaticallyWaitsToMinimizeStalling on, and
                // AVFoundation does not honor an indefinite user pause on a live item: after roughly a forward-
                // buffer window it leaves .paused on its own to track the growing edge, and nothing else re-
                // pauses it, so a deliberately paused title silently resumes about a minute later. `playbackRequested`
                // is the user's committed transport intent, false ONLY when the viewer (or an explicit Now Playing
                // pause) asked to stop; when it is false a departure from .paused was never requested, so re-assert
                // the pause. This can only ever CANCEL an unrequested resume: a genuine play() sets
                // playbackRequested = true BEFORE it moves the rate, so an intended resume - and the ordinary
                // .waitingToPlayAtSpecifiedRate buffering that precedes intended playback - is never touched.
                // Return before the state emit so the chrome never flashes a buffering / playing blip: the pause
                // settles and this observer re-fires at .paused, republishing the already-correct paused state.
                if !self.playbackRequested, player.timeControlStatus != .paused {
                    player.pause()
                    DiagnosticsLog.log("avplayer", "re-asserted user pause: AVPlayer left .paused (tcs=\(player.timeControlStatus.rawValue) waitReason=\(player.reasonForWaitingToPlay?.rawValue ?? "none")) while transport intent was paused")
                    return
                }
                // Mirror the transport state + buffering wait into the probe so the heartbeat is meaningful
                // on the AVPlayer path (DV / HLS). waitingToPlayAtSpecifiedRate is AVPlayer's "buffering".
                let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let stateText = player.timeControlStatus == .paused ? "paused"
                    : (waiting ? "buffering" : "playing")
                VXProbeState.shared.setPlayer(state: stateText, engine: "avplayer", buffering: waiting)
                // Progress-proven stall telemetry (root-cause report section 2): a start fires only on the
                // idle -> waiting edge, and a wait-reason change (buffering-rate -> minimize-stalls etc.)
                // updates the SAME episode without a second start. `.paused`/`.playing` never end it here -
                // only proven media-clock progress does, in the periodic time observer below.
                if waiting {
                    let baseline = player.currentTime().seconds
                    if self.videoFrameEverProduced, !self.lastLoadLive, self.playbackRequested,
                       !self.seekEndBoundary.isPending, self.recoveryPinnedSourceSeconds == nil {
                        self.bufferedWait.begin(generation: observedGeneration, position: baseline,
                                                now: ProcessInfo.processInfo.systemUptime)
                    }
                    switch self.stallEpisode.enteredWaiting(
                        reason: player.reasonForWaitingToPlay,
                        position: baseline.isFinite ? baseline : 0
                    ) {
                    case .started:
                        VXProbe.event("player", "stall start")
                    case .reasonChanged, .none, .ended:
                        break
                    }
                } else {
                    self.bufferedWait.end()
                }
                self.emit(
                    MPVProperty.pausedForCache, waiting,
                    loadToken: loadToken
                )
                // The KVO is no longer the sole producer of the pause state: play()/pause() publish the
                // committed intent optimistically so the OSD flips on the press. Echoing the raw status while
                // a replacement is in flight would FIGHT that emit, because a remounting player legitimately
                // sits at rate 0 / .paused while the user's intent is PLAYING, and the glyph would flick back.
                // Publish the observed status only when it AGREES with the committed intent, or when no
                // replacement is outstanding (the steady state, where the status IS the truth: a system pause,
                // an interruption, or an end-of-item stop). The two producers can therefore never oscillate.
                let observedPaused = player.timeControlStatus == .paused
                let replacementInFlight =
                    self.pendingPlaybackIntent != nil || self.remuxSeekRemountTarget != nil
                if !replacementInFlight || observedPaused == !self.playbackRequested {
                    self.emit(
                        MPVProperty.pause, observedPaused,
                        loadToken: loadToken
                    )
                }
            }
        })
        // ~4 Hz, matching the libmpv controller's coalesced time-pos cadence. Delivered on .main, so it runs
        // synchronously on the main actor (no extra Task hop that could fire after teardown nils the observer).
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.timeObserver != nil,
                      self.owns(item, loadToken: loadToken) else { return }
                // Cheap, every tick: the play head (scrubber smoothness) and the subtitle overlay clock. These
                // must stay at the full 0.25s cadence or the progress bar and external subs visibly lag.
                let pinnedPosition = self.recoveryPinnedSourceSeconds
                let position = pinnedPosition ?? RemuxResumePolicy.presented(
                    playerSeconds: time.seconds,
                    origin: self.remuxTimelineOrigin)
                let positionSettled = pinnedPosition == nil && !self.seekEndBoundary.isPending
                    && !self.nativeStartupClock.isSeekPending(generation: observedGeneration)
                self.nativeStartupClock.observe(
                    generation: observedGeneration, playerSeconds: time.seconds,
                    transportRunning: self.playbackRequested && self.player.timeControlStatus == .playing,
                    positionSettled: positionSettled)
                if let probe = self.pictureProbe, positionSettled,
                   probe.take(at: DispatchTime.now().uptimeNanoseconds, ready: self.playerLayer?.isReadyForDisplay == true) {
                    let enabled = VXProbe.enabled
                    if probe.finished || !enabled { self.pictureProbe = nil }
                    if enabled {
                        let fields = PlaybackPictureProbe.display(
                            metadata: item.appliesPerFrameHDRDisplayMetadata, view: self.subtitleOverlay)
                        let outputs = item.outputs.compactMap { $0 as? AVPlayerItemVideoOutput }
                        let pixelFormat = outputs.isEmpty ? "none" : (outputs.first === self.videoOutput ? "BGRA" : "unknown")
                        let picture = "\(fields) outputs=\(outputs.count)/\(pixelFormat)"
                        if probe.changed(picture) {
                            VXProbe.log("avplayer", "stage=picture \(picture)")
                        }
                    }
                }
                self.emit(
                    MPVProperty.timePos,
                    PlayerTimePositionEvent(seconds: position, loadToken: loadToken,
                                            positionSettled: positionSettled),
                    loadToken: loadToken, seekRequestID: self.seekRequestGeneration
                )
                self.updateSubtitleOverlay(atClock: position)   // sync external-sub overlay to source time
                // The new item's temporary clock is not watched/startup/recovery progress. Do not feed it
                // into budget rearming, stall evidence or the producer's retained-window accounting.
                guard pinnedPosition == nil else { return }
                let clock = ProcessInfo.processInfo.systemUptime
                // Proven-progress stall-episode end (root-cause report section 2): the raw AVPlayer clock, in
                // the SAME seconds space the KVO handler above baselined the episode against. `.paused`/
                // `.playing` transitions never end the episode on their own; only actual forward movement of
                // this clock does.
                if case .ended = self.stallEpisode.mediaAdvanced(to: time.seconds) {
                    self.bufferedWait.end()
                    VXProbe.event("player", "stall end")
                }
                if self.midPlaybackRecoveryBudget.recordMediaPosition(
                    time.seconds,
                    mountIdentity: self.playbackMountIdentity,
                    now: clock
                ) {
                    self.resetSurfaceStallEvidence()
                }
                self.recordMidPlaybackRecoveryProgressSnapshot()
                // Gate the two EXPENSIVE side effects (the NSLock probe write and the loadedTimeRanges scan)
                // behind the same PerformanceMode-scaled interval the libmpv path uses (0.5s reduced, else
                // 0.25s), so a constrained device is not doing an unconditional lock + O(ranges) loop 4x/sec.
                self.pinPreferredPeakBitRateAfterFirstFrame(item, atClock: time.seconds)
                if self.publishedTailRecoveryBudget.observe(
                    position: time.seconds,
                    eligible: self.videoFrameEverProduced && self.playbackRequested
                        && self.player.timeControlStatus == .playing
                        && self.pendingPlaybackIntent == nil && !self.seekEndBoundary.isPending) {
                    DiagnosticsLog.log("avplayer", "published-tail retry rearmed after sustained restored playback")
                }
                // Diag-6 coupling retry (branch review finding 2): the first frame can beat the server's
                // bitrate sample, so keep the bounded retry schedule ticking here until it lands or gives
                // up. The call is a no-op once finished, and the generation check inside discards stale
                // schedules after a remount.
                self.applyForwardBufferCouplingIfDue()
                // AUDIO-OVER-BLACK probe (native DV lane only). Two boolean guards once latched/off-route,
                // so the non-DV steady state pays nothing (see checkAudioOverBlackWatchdog).
                self.checkAudioOverBlackWatchdog(clock: clock, position: time.seconds)
                let minInterval = PerformanceMode.reduced ? 0.5 : 0.25
                // Push the play head (and duration when known) into the probe, throttled.
                if clock - self.lastProbeEmit >= minInterval {
                    self.lastProbeEmit = clock
                    // A10-iii: on a remux mount item.duration is only the LOCAL served playlist window (e.g.
                    // 1305s), not the true source, so feed the probe the retained full source duration so the
                    // heartbeat's pos/dur reflects the real title. Keep item.duration for genuine partial/live HLS.
                    let sourceDuration: Double? = self.isRemuxMounted
                        ? (self.remuxHLSServer?.sourceDurationSeconds
                            ?? self.remuxRemoteMount?.sourceDurationSeconds
                            ?? self.remuxLoader?.sourceDurationSeconds)
                        : nil
                    let dur = sourceDuration ?? (self.item?.duration.seconds ?? 0)
                    VXProbeState.shared.setPlayer(pos: position.isFinite ? Int(position) : 0,
                                                  dur: dur.isFinite && dur > 0 ? Int(dur) : nil,
                                                  engine: "avplayer")
                }
                // YouTube-style buffered-ahead edge: the end of the loaded range that CONTAINS the playhead
                // (AVPlayer reports one or more loaded ranges). Emitting the same key libmpv uses lets the
                // scrubber render the grey band identically on both engines. Fail-soft: no matching range -> 0.
                // Throttled to match libmpv, which already caps demuxerCacheTime at 0.5s.
                if clock - self.lastCacheEmit >= minInterval, let item = self.item {
                    self.lastCacheEmit = clock
                    let now = time.seconds
                    var aheadEdge = 0.0
                    for value in item.loadedTimeRanges {
                        let r = value.timeRangeValue
                        let start = r.start.seconds, end = (r.start + r.duration).seconds
                        guard start.isFinite, end.isFinite else { continue }
                        if now >= start - 1 && now <= end { aheadEdge = max(aheadEdge, end) }
                    }
                    if aheadEdge > 0 {
                        self.emit(
                            MPVProperty.demuxerCacheTime,
                            RemuxResumePolicy.presented(
                                playerSeconds: aheadEdge,
                                origin: self.remuxTimelineOrigin),
                            loadToken: loadToken)
                    }
                }
            }
        }
        // Producer/consumption receipts run on their own serial queue, including the retained-window
        // accounting refresh after a seek. The observer captures the exact server and seek epoch, so queued
        // old samples cannot overwrite a new seek and no stream/spool work enters the main UI observer.
        installPlayheadReceiptObserver()
        NotificationCenter.default.addObserver(self, selector: #selector(didPlayToEnd(_:)),
                                               name: .AVPlayerItemDidPlayToEndTime, object: item)
        NotificationCenter.default.addObserver(self, selector: #selector(failedToEnd(_:)),
                                               name: .AVPlayerItemFailedToPlayToEndTime, object: item)
        NotificationCenter.default.addObserver(self, selector: #selector(mediaSelectionDidChange(_:)),
                                               name: AVPlayerItem.mediaSelectionDidChangeNotification,
                                               object: item)
        startRemuxSubtitleInventoryRefresh(for: item, loadToken: loadToken)
        #if canImport(UIKit)
        // Jetsam relief (mirrors MPVMetalViewController.shedForMemoryPressure): a paused AVPlayer keeps
        // filling its forward buffer at its own discretion, and a 4K / DV-remux HLS stream buffers
        // hundreds of MB; on tvOS the pause also lets the screensaver (its own 4K pipeline) start on
        // top, and jetsam reaps this app. The memory warning is the system's last call before that;
        // respond by capping the item's forward buffer so AVFoundation trims instead of being killed.
        // Registered per-load because teardownObservers() drops every observer on this object.
        NotificationCenter.default.addObserver(self, selector: #selector(handleMemoryWarningNote),
                                               name: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil)
        #endif
    }

    // The AVPlayerItem observers registered above. AVPlayerItem documents that its notifications may be posted
    // on another thread than the one that registered. This class is @MainActor, so a main-actor selector's @objc
    // thunk would trap on such a post before the handler ran (the hazard behind the 0.5.8 build 303 crash).
    // Each selector is a nonisolated entry that hands the note to its main-actor handler: at once on the main
    // thread, where these notes arrive today, so their order is unchanged; through the main queue otherwise.
    @objc private nonisolated func didPlayToEnd(_ note: Notification) {
        MainActorNotificationDelivery.deliver(note) { [weak self] (note: Notification) -> Void in
            self?.handleDidPlayToEnd(note)
        }
    }

    @objc private nonisolated func failedToEnd(_ note: Notification) {
        MainActorNotificationDelivery.deliver(note) { [weak self] (note: Notification) -> Void in
            self?.handleFailedToEnd(note)
        }
    }

    @objc private nonisolated func mediaSelectionDidChange(_ note: Notification) {
        MainActorNotificationDelivery.deliver(note) { [weak self] (note: Notification) -> Void in
            self?.handleMediaSelectionDidChange(note)
        }
    }

    #if canImport(UIKit)
    /// System memory warning: lower the current item's forward buffer to its phase cap (default 0 = "system
    /// decides", which on a high-bitrate stream is far too generous for a jetsam-bound app). Never increase an
    /// explicit smaller duration: that would undo the startup tester precisely while the system asks for relief.
    /// Sticky for the rest of this item; the next loadFile mints a fresh item with its phase's normal value.
    @objc private func handleMemoryWarningNote() {
        guard let item,
              let replacement = VortXRemuxForwardBufferPolicy.memoryWarningReplacementDuration(
                  currentDuration: item.preferredForwardBufferDuration,
                  mount: forwardBufferMount,
                  hasProducedFirstFrame: videoFrameEverProduced) else { return }
        item.preferredForwardBufferDuration = replacement
        DiagnosticsLog.log(
            "avplayer",
            "memory warning: preferredForwardBufferDuration capped to \(Int(replacement))s")
    }
    #endif

    private func handleRemuxStartupTimeout(_ timedOutServer: VortXRemuxHLSServer,
                                           loadToken: PlayerLoadToken) {
        guard remuxHLSServer === timedOutServer,
              activeLoadToken == loadToken,
              !isReady,
              !fatalErrorEmitted,
              !terminalLatch.hasEmitted else { return }
        if recoverAudioReplacementIfNeeded(
            generation: itemGeneration,
            reason: "local remux startup timeout") {
            return
        }
        guard claimTerminalAndRetireContribution(generation: itemGeneration) else { return }
        fatalErrorEmitted = true
        DiagnosticsLog.log(
            "dv", "HLS mount-to-ready deadline expired -> endFileError demote")
        emit(
            MPVProperty.endFileError,
            "HLS remux did not become ready within 30 seconds",
            loadToken: loadToken)
    }

    private func handleStatus(_ item: AVPlayerItem, loadToken: PlayerLoadToken) {
        guard owns(item, loadToken: loadToken), !fatalErrorEmitted else { return }
        switch item.status {
        case .readyToPlay:
            let readyContinuation = AVPlayerRecoverySettlementPolicy.ReadyContinuationOwnership(
                generation: itemGeneration,
                mountIdentity: playbackMountIdentity)
            // A recovery item reuses a mount that already crossed its one-time ready edge. Calling the local
            // deadline transition again returns false by design and would strand the fresh item before play.
            remuxRemoteMount?.markEngineReady()
            if let server = remuxHLSServer {
                let accepted = server.markEngineReady()
                if !DVPlaybackPolicy.acceptsRemuxReady(
                    transitionAccepted: accepted,
                    mountAlreadyReady: server.hasMarkedEngineReady,
                    recoveryItem: usingHDRFallbackItem || pendingReplacementSourceSeconds != nil) {
                    return
                }
            }
            replacementReadyDeadlineTask?.cancel()
            replacementReadyDeadlineTask = nil
            isReady = true
            // Clear the seek-remount spinner (see remountForSeek). The replacement is playable, so whatever
            // wait it advertised is over; an item that is still genuinely starved re-raises this from its own
            // buffer observers on the very next callback.
            emit(MPVProperty.pausedForCache, false, loadToken: loadToken)
            // F3: the engine has a decodable first frame. Widen the remux producer lead from the reduced
            // pre-ready value to the full lead now that the pre-first-frame co-resident window (when a demote
            // may re-open the same 4K stream on libmpv) is past. No-op on a non-remux item.
            remuxLoader?.markEngineReady()
            // Latch the achieved base-video origin before reporting any position or resolving a pending seek.
            // The input seek may land on an earlier keyframe, so this authoritative value can differ slightly
            // from the requested origin. Zero keeps the entire mapping path an identity for ordinary loads.
            if let origin = remuxHLSServer?.timelineOriginSeconds
                ?? remuxRemoteMount?.timelineOriginSeconds, origin > 0 {
                remuxTimelineOrigin = origin
                DiagnosticsLog.log(
                    "dv",
                    "remux timeline origin \(Int(origin))s: player clock 0 is source \(Int(origin))s")
            }
            let dur = item.duration.seconds
            var seekable = dur.isFinite && dur > 0   // an indefinite duration is a live stream
            var emittedDuration = dur
            // DV-REMUX SOURCE DURATION: AVPlayer's duration is measured from player second zero, while every
            // chrome clock is in source seconds. Prefer the demuxer's authoritative source duration whether
            // AVPlayer reports finite or indefinite. If the demuxer cannot provide one and AVPlayer is finite,
            // add the achieved origin to recover a source-timeline duration. Non-remux values remain untouched.
            if isRemuxMounted {
                let authoritativeDuration = remuxHLSServer?.sourceDurationSeconds
                    ?? remuxRemoteMount?.sourceDurationSeconds
                    ?? remuxLoader?.sourceDurationSeconds
                emittedDuration = RemuxResumePolicy.reportedDuration(
                    playerDurationSeconds: dur,
                    origin: remuxTimelineOrigin,
                    authoritativeSourceDurationSeconds: authoritativeDuration,
                    isRemuxMounted: true)
                seekable = emittedDuration.isFinite && emittedDuration > 0
                if let authoritativeDuration,
                   authoritativeDuration.isFinite, authoritativeDuration > 0 {
                    DiagnosticsLog.log(
                        "dv",
                        "authoritative remux source duration \(Int(authoritativeDuration))s (player duration \(Int(dur.isFinite ? dur : 0))s)")
                } else if dur.isFinite, dur > 0 {
                    DiagnosticsLog.log(
                        "dv",
                        "mapped remux source duration \(Int(emittedDuration))s (origin \(Int(remuxTimelineOrigin))s + player duration \(Int(dur))s)")
                }
            }
            if seekable { emit(MPVProperty.duration, emittedDuration, loadToken: loadToken) }
            emit(MPVProperty.seekable, seekable, loadToken: loadToken)
            refreshRemuxSourceAudioTracks()
            loadChapters()                     // async; re-emits track-list if the asset has chapter markers
            emitDynamicRange(item)             // Existing playback/capture behavior remains unchanged.
            refreshBadgeMetadataIfNeeded(item)
            loadContainerFrameRate(
                item, loadToken: loadToken, generation: itemGeneration
            )                                      // Gap 8: cache the video track fps for the subtitle fingerprint
            if let target = pendingSeek, seekable {
                pendingSeek = nil
                // A remux resume is fulfilled by opening the INPUT at its origin, not by seeking AVPlayer into
                // bytes that have not been produced. A keyframe landing exactly on the target is already
                // satisfied; one within one GOP hides its own preroll with ONE local seek (root-cause report
                // section 7 - decode needs those extra reference frames, but the viewer must never see them);
                // anything farther ahead remains unreachable on the forward-only mount and is safely dropped.
                if isRemuxMounted {
                    switch RemuxResumePolicy.preStartSeek(
                        target: target,
                        origin: remuxTimelineOrigin) {
                    case .satisfied:
                        DiagnosticsLog.log(
                            "dv",
                            "pre-start seek to \(Int(target))s already satisfied by remux origin \(Int(remuxTimelineOrigin))s")
                    case .hidePreroll(let playerSeconds):
                        // `playerSeconds` is already the local-clock destination. The helper keeps the SAME
                        // CMTime construction for direct and preroll seeks; reusing the source `target` here
                        // would seek to the wrong clock on every resumed remux mount.
                        seekBeforeStart(playerSeconds: playerSeconds, item: item, loadToken: loadToken)
                        DiagnosticsLog.log(
                            "dv",
                            "pre-start seek to \(Int(target))s: hiding \(String(format: "%.3f", playerSeconds))s of keyframe preroll from remux origin \(Int(remuxTimelineOrigin))s")
                    case .unreachable(let ahead):
                        DiagnosticsLog.log(
                            "dv",
                            "dropped pre-start seek to \(Int(target))s: \(Int(ahead))s past remux origin \(Int(remuxTimelineOrigin))s")
                    }
                } else {
                    seekBeforeStart(playerSeconds: target, item: item, loadToken: loadToken)
                }
            }
            // Consume and clear the remount transaction before kicking off unbounded group discovery.  This
            // makes the ready item authoritative for all later seek/play/pause calls even if the asset never
            // returns an audible or legible group.
            releasePendingPlaybackIntentAtReady(for: item)
            // Recovery can synchronously remount when its target is outside the current served HLS window.
            // Do not let this old ready callback publish topology or `didStart` into that replacement: its own
            // ready callback must remain the sole owner of those observations.
            guard readyContinuation.isCurrent(
                generation: itemGeneration,
                mountIdentity: playbackMountIdentity),
                  self.item === item,
                  player.currentItem === item,
                  owns(item, loadToken: loadToken) else { return }
            // Publish audio and subtitle topology together after both media-selection groups resolve. An
            // audio-only publication would consume the chrome's one-shot automatic selection before the
            // subtitle rows exist.
            loadSelectionGroups()
            if !didStart {
                didStart = true
                applyCommittedTransport()
                DiagnosticsLog.log(
                    "avplayer",
                    "readyToPlay transport playbackRequested=\(playbackRequested) requestedRate=\(requestedRate) tcs=\(player.timeControlStatus.rawValue) waitReason=\(player.reasonForWaitingToPlay?.rawValue ?? "none")")
                // Variant-pick observability: each item has exactly one video variant. The path identifies
                // whether this is the primary DV item or the explicit HDR-only recovery item.
                let indicatedBitrate = item.accessLog()?.events.last?.indicatedBitrate ?? -1
                DiagnosticsLog.log(
                    "avplayer",
                    "readyToPlay variant: mode=\(usingHDRFallbackItem ? "hdr-recovery" : "primary") eligibleForHDRPlayback=\(AVPlayer.eligibleForHDRPlayback) indicatedBitrate=\(Int(indicatedBitrate))")
                let host = (item.asset as? AVURLAsset)?.url.host ?? "?"
                VXProbeState.shared.setPlayer(state: "playing", source: host, engine: "avplayer")
                VXProbe.event("player", "ready \(host)")
                #if os(tvOS)
                // TRUE DOLBY VISION: the remux lane re-asserts its classifier-derived request now that the
                // item has real size/rate. Native DV never constructs such a request: it only reapplies the
                // exact AVAsset.preferredDisplayCriteria object loaded and applied before attach, which covers
                // a replaced display manager without inventing metadata. reset() on stop returns the default.
                if isRemuxMounted {
                    reassertRemuxDisplayMode(
                        for: item, loadToken: loadToken, generation: itemGeneration)
                } else if contentIsDolbyVision, let nativeDisplayCriteria {
                    let reapplied = HDRDisplayMode.applyNativePreferredCriteria(nativeDisplayCriteria, in: nil)
                    VXProbe.log(
                        "dv", "AVPlayer ready -> re-applied same asset-owned native display criteria accepted=\(reapplied)")
                } else if contentIsDolbyVision {
                    VXProbe.log(
                        "dv", "AVPlayer ready -> native criteria unavailable after fail-soft preflight; no criterion constructed")
                }
                #endif
                // Native movie labels can omit DV. Probe the already attached asset, never
                // the source URL, and keep ordinary live streams out of this movie repair.
                let nativeMovie = !lastLoadLive && lastLoadURL.map {
                    PlayerEngineRouter.isAVPlayerContainer($0) && !PlayerEngineRouter.isHLS($0)
                } == true
                if isRemuxMounted || contentIsDolbyVision || nativeMovie {
                    logDVVideoTrackDiagnostics(item)
                }
                // An output change during initial loading predates the ready item.
                reconcileMovieOutput(item, loadToken: loadToken)
            }
        case .failed:
            // Identity guard (#76 rework): a status Task enqueued for the OLD item can deliver after the
            // healthy-mount retry swapped in a fresh item and reset fatalErrorEmitted; acting on it would
            // re-emit endFileError and insta-demote the retry. Only the CURRENT item's failure may demote.
            guard item === self.item, !terminalLatch.hasEmitted else { break }
            let ns = item.error as NSError?
            let underlying = (ns?.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain)#\($0.code)" } ?? "none"
            DiagnosticsLog.log("avplayer", "item FAILED: \(ns?.localizedDescription ?? "?") domain=\(ns?.domain ?? "?") code=\(ns?.code ?? 0) underlying=\(underlying)")
            // #143: the HLS stack's REAL reason lives only in the item's error log (the NSError carries a
            // bare CoreMedia code like -12927 with no comment). Dump the last few events so the next device
            // export names the exact resource + CoreMedia's own errorComment. Fail-soft, bounded.
            if let events = item.errorLog()?.events, !events.isEmpty {
                for ev in events.suffix(4) {
                    let uri = ev.uri.flatMap { URL(string: $0)?.lastPathComponent ?? $0 } ?? "?"
                    DiagnosticsLog.log("avplayer", "errorLog: \(ev.errorDomain)#\(ev.errorStatusCode) uri=\(uri) comment=\(ev.errorComment ?? "none")")
                }
            }
            VXProbe.event("player", "failed \(ns?.localizedDescription ?? "?")")
            let isMidPlaybackCoreMediaResourceUnavailable = videoFrameEverProduced
                && ns?.code == NSURLErrorResourceUnavailable
                && underlying.hasPrefix("CoreMediaErrorDomain")
            // AVFoundation may mark a live HLS item failed after the viewer explicitly paused it. Do not let
            // that background status transition replace the item or demote engines: the end-notification paths
            // already defer their exact terminal receipts until the next explicit Play. A healthy remux tail is
            // special because its current playlist can be replaced once more media is published; preserve that
            // one-shot recovery edge for play(), while real producer and direct-item failures remain deferred
            // error receipts for this exact generation.
            if !playbackRequested {
                switch currentRemuxItemEndDecision() {
                case .recoverablePublishedTail:
                    // KVO and failed-to-end may both report the same paused item. A second callback must
                    // not install a terminal error that play() would consume ahead of this healthy recovery.
                    if let deferred = deferredEventOwnedRecovery,
                       eventReceiptStillOwnsCurrentItem(deferred.receipt, item: item) { return }
                    deferredEventOwnedRecovery = nil
                    guard let receipt = makeEventOwnedRecoveryReceipt(for: item, loadToken: loadToken) else {
                        let reason = ns?.localizedDescription ?? "item failed"
                        guard deferredTerminal.capture(.error(reason), generation: itemGeneration) else { return }
                        DiagnosticsLog.log("avplayer", "deferred uncorroborated status failure while paused generation=\(itemGeneration)")
                        return
                    }
                    let terminal = VortXPlaybackEndNotificationPolicy.Terminal.error(
                        isMidPlaybackCoreMediaResourceUnavailable
                            ? (ns?.localizedDescription ?? "Playback failed")
                            : VortXRemuxItemEndPolicy.prematureEndReason)
                    deferredEventOwnedRecovery = DeferredEventOwnedRecovery(
                        receipt: receipt,
                        terminal: terminal,
                        reason: isMidPlaybackCoreMediaResourceUnavailable
                            ? "CoreMedia resource-unavailable after event-owned corroboration"
                            : "published-tail recovery after event-owned corroboration",
                        claimsPublishedTailRetry: !isMidPlaybackCoreMediaResourceUnavailable)
                    DiagnosticsLog.log("avplayer", "deferred event-owned status recovery while committed transport intent is paused generation=\(itemGeneration)")
                case .remuxFailure(let reason):
                    guard deferredTerminal.capture(.error(reason), generation: itemGeneration) else { return }
                    DiagnosticsLog.log(
                        "avplayer",
                        "deferred producer status failure while committed transport intent is paused generation=\(itemGeneration)")
                case .contentEOF:
                    let reason = ns?.localizedDescription ?? "item failed"
                    guard deferredTerminal.capture(.error(reason), generation: itemGeneration) else { return }
                    DiagnosticsLog.log(
                        "avplayer",
                        "deferred item status failure while committed transport intent is paused generation=\(itemGeneration)")
                }
                return
            }
            // #147 reactive net: a RAW (non-remux) mount that failed because AVFoundation cannot demux the
            // container ("Cannot Open" - the raw-MKV signature, since AVFoundation has no Matroska demuxer)
            // gets ONE retry through the PLAIN remux lane BEFORE the libmpv demote, so an MKV the proactive
            // gate could not name (an extensionless debrid link) still keeps AVPlayer + Picture in Picture.
            // Tightly gated (see shouldRetryViaPlainRemux): pre-start only, raw mounts only, non-DV only,
            // the specific container-unsupported error code only, a remux-attemptable URL only, one-shot.
            // Worst case the remux classify fails fast and the SAME demote runs a few seconds later.
            if shouldRetryViaPlainRemux(error: ns), let failedURL = lastLoadURL {
                plainRemuxRetried = true
                forcePlainRemux = true
                DiagnosticsLog.log("avplayer", "raw mount failed container-unsupported (code=\(ns?.code ?? 0)) -> ONE plain-remux retry before any libmpv demote (#147)")
                VXProbe.log("dv", "AVPlayer raw mount container-unsupported -> plain-remux retry host=\(failedURL.host ?? "?")")
                loadFile(
                    failedURL, headers: lastLoadHeaders, live: lastLoadLive,
                    audioSidecar: nil, reusing: loadToken
                )
                return
            }
            // Soft retry (Beta 26 workstream B4b, diag F2/F4 family): a MID-PLAY resource-unavailable
            // failure surfaced through CoreMedia (-1008 over CoreMediaErrorDomain) is usually the local
            // playlist window briefly outliving its producer, not dead source bytes. The demote below
            // reopens the SAME url through libmpv regardless, so ONE same-engine playlist reload carrying
            // the playhead is strictly cheaper and keeps native DV alive when it succeeds. One-shot per
            // load; a pre-start -1008 (no frame ever) still falls through to the demote ladder unchanged.
            if isMidPlaybackCoreMediaResourceUnavailable,
               !coreMediaReloadRetried {
                coreMediaReloadRetried = true
                let interruptedPosition = player.currentTime().seconds
                if scheduleCoreMediaResourceUnavailableRecovery(
                    failedItem: item,
                    loadToken: loadToken) {
                    DiagnosticsLog.log("avplayer", "mid-play resource-unavailable over CoreMedia -> awaiting event-owned producer advance at \(Int(interruptedPosition))s")
                    VXProbe.log("avplayer", "CoreMedia -1008 mid-play -> event-owned recovery observation")
                    return
                }
                DiagnosticsLog.log("avplayer", "mid-play CoreMedia -1008 lacked healthy local-HLS ownership proof -> terminal/source-hop path")
            }
            if recoverAudioReplacementIfNeeded(
                generation: itemGeneration,
                reason: ns?.localizedDescription ?? "item failed") {
                return
            }
            let finishFailure: @MainActor () -> Void = { [weak self, weak item] in
                guard let self, let item,
                      self.owns(item, loadToken: loadToken),
                      !self.fatalErrorEmitted else { return }
                let terminalMessage = self.remuxHLSServer?.terminalFailureReason
                    ?? item.error?.localizedDescription
                    ?? "Playback failed"
                // [dv] the demotion edge: the AVPlayer item failed and the chrome will fall back to libmpv
                // HDR10. For a DV source this is the tail of the [dv] trail.
                VXProbe.log(
                    "dv",
                    "AVPlayer item .failed -> terminal recovery: \(terminalMessage)")
                guard self.claimTerminalAndRetireContribution(generation: self.itemGeneration) else { return }
                self.fatalErrorEmitted = true
                self.emit(
                    MPVProperty.endFileError,
                    terminalMessage,
                    loadToken: loadToken
                )
            }
            if retryFreshHDRItemOnHealthyMount(
                error: ns,
                onUnavailable: finishFailure) {
                return
            }
            finishFailure()
        default:
            break
        }
    }

    /// A native MP4 may carry Dolby Vision even when its release label omits it. Only one
    /// unambiguous, enabled video track on the exact current item can authorize a repair.
    private func logDVVideoTrackDiagnostics(_ item: AVPlayerItem) {
        guard let token = activeLoadToken else { return }
        let generation = itemGeneration
        let asset = item.asset
        Task { @MainActor in
            @MainActor func current() -> Bool {
                pendingLoadIsCurrent(loadToken: token, generation: generation)
                    && self.item === item && player.currentItem === item
                    && !fatalErrorEmitted && !terminalLatch.hasEmitted
            }
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard current() else { return }
            if tracks.isEmpty {
                // Neutral: an HLS asset (every healthy remux play) reports no AVAssetTrack objects here, so this
                // is NOT an error and NOTHING keys logic off it. The native-lane repair below reads real tracks.
                DiagnosticsLog.log("dv", "item reports no track objects (normal for HLS)")
                return
            }
            for track in tracks {
                let descs = (try? await track.load(.formatDescriptions)) ?? []
                let natural = (try? await track.load(.naturalSize)) ?? .zero
                let enabled = (try? await track.load(.isEnabled)) ?? false
                guard current() else { return }
                let activeVideo = item.tracks.filter {
                    $0.isEnabled && $0.assetTrack?.mediaType == .video
                }
                let selected = enabled && descs.count == 1 && activeVideo.count == 1
                    && activeVideo.first?.assetTrack?.trackID == track.trackID
                if descs.isEmpty {
                    DiagnosticsLog.log("dv", "video track id=\(track.trackID) has NO format description natural=\(Int(natural.width))x\(Int(natural.height)) enabled=\(enabled)")
                    continue
                }
                for desc in descs {
                    let sub = CMFormatDescriptionGetMediaSubType(desc)
                    var fourcc = ""
                    for shift in [24, 16, 8, 0] {
                        let byte = UInt8(truncatingIfNeeded: sub >> UInt32(shift))
                        fourcc.append(byte >= 32 && byte < 127 ? Character(UnicodeScalar(byte)) : "?")
                    }
                    let dims = CMVideoFormatDescriptionGetDimensions(desc)
                    let atoms = CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                        as? [String: Any] ?? [:]
                    let configuration = DVPlaybackPolicy.NativeDVConfiguration(
                        dvcC: atoms["dvcC"] as? Data, dvvC: atoms["dvvC"] as? Data)
                    let transfer = CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                    let range: String
                    if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                        range = "PQ"
                    } else if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                        range = "HLG"
                    } else {
                        range = transfer == nil ? "unknown" : "other"
                    }
                    let facts = configuration.map {
                        "profile=\($0.profile) level=\($0.level) compatibility=\($0.compatibilityID) "
                            + "bl=\($0.hasBaseLayer) el=\($0.hasEnhancementLayer) rpu=\($0.hasRPU)"
                    } ?? "profile=unknown"
                    DiagnosticsLog.log("dv", "video track id=\(track.trackID) fourcc=\(fourcc) coded=\(dims.width)x\(dims.height) natural=\(Int(natural.width))x\(Int(natural.height)) enabled=\(enabled) selected=\(selected) atoms=[\(atoms.keys.sorted().joined(separator: ","))] transfer=\(range) \(facts)")
                    guard selected, !isRemuxMounted, !incompatibleEntryHandled, current() else { continue }
                    nativeDVFallbackInfo = configuration?.fallbackInfo ?? .unknown
                    if DVPlaybackPolicy.nativeDVRequiresRemux(
                        sampleEntry: fourcc, configuration: configuration, contentIsDolbyVision: contentIsDolbyVision) {
                        contentIsDolbyVision = true
                        incompatibleEntryHandled = true
                        repairIncompatibleDVSampleEntry(fourcc)
                        return
                    }
                }
            }
        }
    }

    /// Re-open the same native movie through the existing sample-entry repair or P7 converter.
    /// The transport switch still governs whether a remux can begin.
    @MainActor
    private func repairIncompatibleDVSampleEntry(_ fourcc: String) {
        guard let url = lastLoadURL, let loadToken = activeLoadToken else { return }
        if VortXRemuxHLSServer.deliveryEnabled,
           PlayerEngineRouter.dvRemuxEngaged(dvDisplayCapable: DVDisplaySupport.isCapable) {
            DiagnosticsLog.log("dv", "native DV \(fourcc) requires compatible sample entry or profile conversion -> remux")
            VXProbe.log("dv", "native DV \(fourcc) -> remux re-mount (hvc1/dvh1 repair)")
            loadFile(
                url, headers: lastLoadHeaders, live: lastLoadLive,
                audioSidecar: nil, reusing: loadToken
            )
        } else {
            guard !fatalErrorEmitted else { return }
            guard claimTerminalAndRetireContribution(generation: itemGeneration) else { return }
            fatalErrorEmitted = true
            DiagnosticsLog.log("dv", "native DV \(fourcc) requires repair but remux is off -> player fallback")
            VXProbe.log("dv", "native DV \(fourcc) -> player fallback (remux lane off)")
            emit(
                MPVProperty.endFileError,
                "Dolby Vision sample entry not decodable (\(fourcc))",
                loadToken: loadToken
            )
        }
    }

    /// AUDIO-OVER-BLACK watchdog (#76 residual). On the NATIVE DV lane (a DV-flagged MP4/MOV/HLS routed to
    /// AVPlayer; NOT the remux lane, whose VortXMKVRemuxStream classify guards already fail fast), some files
    /// reach readyToPlay, play their Atmos audio, and never produce a picture (ozdek's Case C: the
    /// diagnostics above name the refused carriage, but playback used to sit on black forever). The audio
    /// clock advances timePos, so the chrome's start watchdog disarms on the first tick (hasStartedPlaying)
    /// and nothing else ever intervenes. Detect it HERE, where the frame evidence lives, and emit the SAME
    /// one-shot endFileError the .failed / remux-mount-failure paths use, so the chrome demotes to libmpv in
    /// place and the viewer gets a real picture (honest HDR10 + decoded audio) instead of black-with-Atmos.
    ///
    /// Fires only when ALL of these hold for a sustained `audioOverBlackWindowSeconds` window:
    ///  - the route is the native DV lane: `contentIsDolbyVision && !isRemuxMounted`. This lane cannot mount
    ///    an intentional audio-only asset (the router only DV-flags video streams), so the "audio-only file"
    ///    false positive is excluded by the route condition itself.
    ///  - the item started (`didStart`) and the transport is actually running (`.playing` with an advancing
    ///    clock); a pause or a buffering stall RESETS the window rather than counting toward it.
    ///  - NO video frame was EVER produced for this item: `videoFrameEverProduced` latches permanently on the
    ///    first frame seen by ANY signal in `hasProducedPicture` (layer readiness, live frame rate, frame
    ///    tap), so a session that ever showed a picture can never demote through this path (a mid-play video
    ///    freeze is the stall watchdog's job, not ours). The fire edge additionally re-checks
    ///    `playerLayer.isReadyForDisplay` and stands down if the layer holds a displayable frame.
    /// The demote log carries the presentationSize evidence. NOTE presentationSize is corroborating output
    /// only, not a veto: ozdek's file misreported 3840x2160 as a NON-zero 1280x720 while producing nothing,
    /// so a zero-size check alone would miss the confirmed case.
    private func checkAudioOverBlackWatchdog(clock: TimeInterval, position: Double) {
        guard !audioOverBlackFired, !videoFrameEverProduced else { return }
        guard contentIsDolbyVision, !isRemuxMounted, didStart else { return }
        guard position > 0, player.timeControlStatus == .playing else {
            audioOverBlackSince = 0   // not advancing: never count paused/buffering time toward the window
            return
        }
        if latchPlayableVideoFrame(atClock: position) {
            audioOverBlackSince = 0
            return
        }
        if audioOverBlackSince == 0 { audioOverBlackSince = clock; return }
        guard clock - audioOverBlackSince >= audioOverBlackWindowSeconds else { return }
        // IRREVERSIBLE edge, so corroborate ONE more time against Apple's own layer signal right before the
        // call: AVPlayerLayer.isReadyForDisplay is the documented "this layer has a displayable frame". The
        // per-tick proxies can false-NEGATIVE (currentVideoFrameRate needs a stabilization run; the video
        // output is poll-based and can be delivery-suspended), and a false demote is expensive (true DV +
        // Atmos lost for the whole title), so the demote may only fire while the layer itself reports NO
        // displayable frame, or no layer is attached at all.
        if playerLayer?.isReadyForDisplay == true {
            _ = latchPlayableVideoFrame(atClock: position)
            audioOverBlackSince = 0
            return
        }
        audioOverBlackFired = true
        // Respect an earlier fatal FIRST, before any logging: a genuine item .failed can land inside the
        // window, and the [dv] trail is triage-critical, so the watchdog must never log a demote claim for
        // a fallback that .failed actually caused.
        guard !fatalErrorEmitted else { return }
        guard claimTerminalAndRetireContribution(generation: itemGeneration) else { return }
        fatalErrorEmitted = true
        let size = item?.presentationSize ?? .zero
        DiagnosticsLog.log("dv", "audio-over-black watchdog: \(Int(audioOverBlackWindowSeconds))s of advancing clock with ZERO video frames (presentationSize=\(Int(size.width))x\(Int(size.height)) pos=\(Int(position))s) -> endFileError demote to libmpv HDR10")
        VXProbe.log("dv", "audio-over-black demote: no frame in \(Int(audioOverBlackWindowSeconds))s presentationSize=\(Int(size.width))x\(Int(size.height))")
        emit(MPVProperty.endFileError, "Dolby Vision video produced no picture (audio over a black screen)")
    }

    /// Whether the CURRENT item has demonstrably rendered a video frame. Three independent signals, any one
    /// latches the watchdog off for the rest of the item:
    ///  1. `AVPlayerLayer.isReadyForDisplay` -- Apple's documented "the layer has a frame to show". Checked
    ///     first (authoritative and cheapest); nil when no layer host has attached yet, so it can never
    ///     latch on absence alone.
    ///  2. Any AVPlayerItemTrack reporting `currentVideoFrameRate > 0` -- the render pipeline's own live
    ///     frame-rate report, which is 0.0 for audio tracks and for a video track producing nothing.
    ///  3. The trickplay frame tap (`videoOutput`) holding a decoded pixel buffer for the current clock.
    ///     Last because AVFoundation may suspend an unpolled output's delivery (a false NEGATIVE, never
    ///     a false positive) -- all three signals only ever err toward "keep waiting", not toward demoting.
    private func hasProducedPicture(atClock seconds: Double) -> Bool {
        guard !player.isOutputObscuredDueToInsufficientExternalProtection else { return false }
        // During video AirPlay the local layer may be blank by design. Require
        // the exact ready item and a running external video clock.
        if player.isExternalPlaybackActive, player.allowsExternalPlayback,
           let item, player.currentItem === item, item.status == .readyToPlay,
           player.timeControlStatus == .playing, seconds > 0,
           nativeStartupClock.hasAdvanced(generation: itemGeneration) { return true }
        if playerLayer?.isReadyForDisplay == true { return true }
        if let tracks = item?.tracks, tracks.contains(where: { $0.currentVideoFrameRate > 0 }) { return true }
        if let output = videoOutput, item?.outputs.contains(where: { $0 === output }) == true,
           output.hasNewPixelBuffer(forItemTime: CMTime(seconds: seconds, preferredTimescale: 600)) {
            return true
        }
        return false
    }

    /// Once the primary remux item has produced a picture, pin AVFoundation to the bandwidth declared by that
    /// proven DV variant. The one-variant master already removes the old HDR ABR leg; this is a second guard
    /// against a later selector reinterpretation. Hosted mounts receive the same value over the optional status
    /// field, while older hosts safely leave the preference unset.
    private func pinPreferredPeakBitRateAfterFirstFrame(_ item: AVPlayerItem, atClock seconds: Double) {
        let producedPicture = latchPlayableVideoFrame(atClock: seconds)
        let signalingDolbyVision: Bool
        if let localSignaling = remuxHLSServer?.signaling {
            signalingDolbyVision = localSignaling.dolbyVision
        } else {
            // A hosted DV session always reports PQ or HLG. Plain remux status intentionally carries nil.
            signalingDolbyVision = remuxRemoteMount?.videoRange != nil
        }
        guard !preferredPeakBitRatePinned,
              DVPlaybackPolicy.shouldPinPreferredPeakBitRate(
                  isRemuxMounted: isRemuxMounted,
                  usingHDRFallbackItem: usingHDRFallbackItem,
                  contentIsDolbyVision: contentIsDolbyVision,
                  signalingDolbyVision: signalingDolbyVision),
              producedPicture else { return }
        let declared = remuxHLSServer?.signaling?.bandwidth
            ?? remuxRemoteMount?.declaredBandwidth ?? 0
        guard declared > 0 else { return }
        item.preferredPeakBitRate = Double(declared)
        preferredPeakBitRatePinned = true
        DiagnosticsLog.log(
            "dv",
            "first frame produced -> preferredPeakBitRate pinned to declared DV bandwidth \(declared)")
    }

    private func handleDidPlayToEnd(_ note: Notification) {
        guard let endedItem = note.object as? AVPlayerItem,
              let loadToken = activeLoadToken,
              owns(endedItem, loadToken: loadToken) else { return }
        let terminal: VortXPlaybackEndNotificationPolicy.Terminal
        switch currentRemuxItemEndDecision() {
        case .contentEOF:
            guard !seekEndBoundary.isPending else { return }
            terminal = .eof
        case .recoverablePublishedTail:
            guard !seekEndBoundary.isPending else { return }
            guard !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
            if !playbackRequested {
                guard deferredEventOwnedRecovery == nil,
                      schedulePublishedTailRecovery(endedItem: endedItem, loadToken: loadToken) else { return }
                DiagnosticsLog.log(
                    "avplayer",
                    "deferred healthy published-tail recovery while committed transport intent is paused generation=\(itemGeneration)")
                return
            }
            guard schedulePublishedTailRecovery(endedItem: endedItem, loadToken: loadToken) else {
                terminal = .error(VortXRemuxItemEndPolicy.prematureEndReason)
                break
            }
            return
        case .remuxFailure(let reason):
            guard !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
            if playbackRequested, recoverAudioReplacementIfNeeded(
                generation: itemGeneration,
                reason: reason) {
                return
            }
            terminal = .error(reason)
        }
        if !playbackRequested {
            guard deferredTerminal.capture(terminal, generation: itemGeneration) else { return }
            DiagnosticsLog.log(
                "avplayer",
                "deferred item-end terminal while committed transport intent is paused generation=\(itemGeneration) terminal=\(String(describing: terminal))")
            return
        }
        deliverTerminal(terminal, loadToken: loadToken, generation: itemGeneration)
    }

    private func currentRemuxItemEndDecision() -> VortXRemuxItemEndPolicy.Decision {
        let remuxTerminal: (ended: Bool, failureReason: String?)?
        if let server = remuxHLSServer {
            remuxTerminal = (server.hasReachedEndOfStream, server.terminalFailureReason)
        } else if let remote = remuxRemoteMount {
            let progress = remote.mountProgress
            remuxTerminal = (
                progress.ended,
                progress.failed ? VortXRemuxItemEndPolicy.producerFailedReason : nil)
        } else if let loader = remuxLoader {
            let progress = loader.mountProgress
            remuxTerminal = (
                progress.ended,
                progress.failed ? VortXRemuxItemEndPolicy.producerFailedReason : nil)
        } else {
            remuxTerminal = nil
        }
        return VortXRemuxItemEndPolicy.classify(
            isRemux: remuxTerminal != nil,
            producerEnded: remuxTerminal?.ended ?? true,
            producerFailureReason: remuxTerminal?.failureReason
        )
    }

    /// Emits one terminal chrome event only while the exact item generation is still current. A paused
    /// terminal receipt reaches this method solely from `play()`, never from AVFoundation's background event.
    private func deliverTerminal(_ terminal: VortXPlaybackEndNotificationPolicy.Terminal,
                                 loadToken: PlayerLoadToken,
                                 generation: UInt64) {
        guard generation == itemGeneration,
              claimTerminalAndRetireContribution(generation: generation) else { return }
        switch terminal {
        case .eof:
            VXProbe.event("player", "endfile eof")
            emit(MPVProperty.endFileEof, nil, loadToken: loadToken)
        case .error(let reason):
            fatalErrorEmitted = true
            DiagnosticsLog.log(
                "dv",
                "AVPlayer item reached a terminal failure -> endFileError: \(reason)")
            VXProbe.event("player", "endfile error \(reason)")
            emit(MPVProperty.endFileError, reason, loadToken: loadToken)
        }
    }
    private func handleFailedToEnd(_ note: Notification) {
        guard !fatalErrorEmitted,
              !terminalLatch.hasEmitted,
              let failedItem = note.object as? AVPlayerItem,
              let loadToken = activeLoadToken,
              owns(failedItem, loadToken: loadToken) else { return }
        // A queued old-tail notification cannot fail a new seek on a still-healthy remux item.
        // Actual failed items and concrete producer failures remain observable.
        if seekEndBoundary.isPending,
           failedItem.status != .failed,
           case .recoverablePublishedTail = currentRemuxItemEndDecision() {
            return
        }
        let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        let message = err?.localizedDescription ?? "Playback failed"
        if !playbackRequested {
            switch currentRemuxItemEndDecision() {
            case .recoverablePublishedTail:
                if let deferred = deferredEventOwnedRecovery,
                   eventReceiptStillOwnsCurrentItem(deferred.receipt, item: failedItem) { return }
                deferredEventOwnedRecovery = nil
                if let receipt = makeEventOwnedRecoveryReceipt(for: failedItem, loadToken: loadToken) {
                    deferredEventOwnedRecovery = DeferredEventOwnedRecovery(
                        receipt: receipt, terminal: .error(message),
                        reason: Self.pausedExpiryRecoveryReason,
                        claimsPublishedTailRetry: true)
                    let ns = err as NSError?
                    let underlying = ns?.userInfo[NSUnderlyingErrorKey] as? NSError
                    DiagnosticsLog.log("avplayer", "deferred event-owned failed-to-end recovery while paused generation=\(itemGeneration) code=\(ns?.code ?? 0) underlying=\(underlying?.code ?? 0) segments=\(receipt.progress.segmentCount) ended=\(receipt.progress.ended)")
                    return
                }
            case .remuxFailure(let reason):
                guard deferredTerminal.capture(.error(reason), generation: itemGeneration) else { return }
                return
            case .contentEOF:
                break
            }
            guard deferredTerminal.capture(.error(message), generation: itemGeneration) else { return }
            DiagnosticsLog.log(
                "avplayer",
                "deferred failed-to-end terminal while committed transport intent is paused generation=\(itemGeneration)")
            return
        }
        if recoverAudioReplacementIfNeeded(
            generation: itemGeneration,
            reason: message) {
            return
        }
        let finishFailure: @MainActor () -> Void = { [weak self, weak failedItem] in
            guard let self, let failedItem,
                  self.owns(failedItem, loadToken: loadToken),
                  !self.fatalErrorEmitted else { return }
            let terminalMessage = self.remuxHLSServer?.terminalFailureReason ?? message
            guard self.claimTerminalAndRetireContribution(generation: self.itemGeneration) else { return }
            self.fatalErrorEmitted = true
            VXProbe.event("player", "endfile error \(terminalMessage)")
            self.emit(
                MPVProperty.endFileError,
                terminalMessage,
                loadToken: loadToken
            )
        }
        if retryFreshHDRItemOnHealthyMount(
            error: (err as NSError?) ?? (failedItem.error as NSError?),
            onUnavailable: finishFailure) {
            return
        }
        finishFailure()
    }

    private func emit(_ name: String, _ data: Any?, loadToken: PlayerLoadToken? = nil,
                      seekRequestID: UInt64? = nil) {
        guard let capturedToken = loadToken ?? activeLoadToken,
              capturedToken == activeLoadToken else { return }
        let capturedItemGeneration = itemGeneration
        // Never call the chrome synchronously from `loadFile`. A mount can fail while the caller is still
        // inside that method, before it has stored the returned token in its pending transaction. Queueing
        // every event preserves the atomic contract: return/register first, callbacks second.
        DispatchQueue.main.async { [weak self] in
            guard let self, capturedToken == self.activeLoadToken,
                  capturedItemGeneration == self.itemGeneration,
                  seekRequestID == nil || seekRequestID == self.seekRequestGeneration else { return }
            self.playDelegate?.propertyChange(
                propertyName: name, data: data, loadToken: capturedToken
            )
        }
    }

    /// Exact ownership check for an async media-selection operation. A logical load token can survive HDR
    /// recovery, so item object identity, item generation, and source-mount identity must all still agree.
    private func selectionContextIsCurrent(
        item: AVPlayerItem,
        generation: UInt64,
        mountIdentity: UInt64
    ) -> Bool {
        player.currentItem === item
            && self.item === item
            && itemGeneration == generation
            && playbackMountIdentity == mountIdentity
    }

    /// AVFoundation applies HLS media selection asynchronously. The source-audio row represents the URI-less
    /// primary rendition in the remux master, so do not publish that row as selected until AVFoundation's
    /// authoritative currentMediaSelection agrees. Retries are bounded to three seconds total. Returning false
    /// is fail-soft: the caller discards source-level identities and publishes the native HLS options actually
    /// selected by AVFoundation.
    private func alignSourceBackedPrimaryAudio(
        _ primary: AVMediaSelectionOption,
        in group: AVMediaSelectionGroup,
        item: AVPlayerItem,
        generation: UInt64,
        mountIdentity: UInt64
    ) async -> Bool {
        guard selectionContextIsCurrent(
            item: item,
            generation: generation,
            mountIdentity: mountIdentity
        ) else { return false }

        item.select(primary, in: group)
        let settleDelays: [Duration] = [
            .milliseconds(200),
            .milliseconds(800),
            .seconds(2),
        ]
        for (attempt, delay) in settleDelays.enumerated() {
            if item.currentMediaSelection.selectedMediaOption(in: group) == primary {
                return true
            }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled,
                  selectionContextIsCurrent(
                    item: item,
                    generation: generation,
                    mountIdentity: mountIdentity
                  ) else { return false }
            if item.currentMediaSelection.selectedMediaOption(in: group) == primary {
                return true
            }
            if attempt < settleDelays.count - 1 {
                item.select(primary, in: group)
            }
        }
        return false
    }

    /// Load the audio + subtitle selection groups off the asset (async, non-deprecated), cache them as
    /// [MPVTrack] (option index = id; mpv's -1 = off), then re-emit track-list so the chrome re-pulls.
    private func loadSelectionGroups() {
        guard let item = player.currentItem,
              let selectionLoadToken = activeLoadToken else { return }
        let asset = item.asset
        let selectionGeneration = itemGeneration
        let selectionMountIdentity = playbackMountIdentity
        Task { @MainActor in
            let ag = try? await asset.loadMediaSelectionGroup(for: .audible)
            guard player.currentItem === item,
                  self.item === item,
                  itemGeneration == selectionGeneration,
                  playbackMountIdentity == selectionMountIdentity else { return }
            #if os(iOS)
            let sg: AVMediaSelectionGroup?
            let legibleResolved: Bool
            do {
                sg = try await asset.loadMediaSelectionGroup(for: .legible)
                legibleResolved = true
            } catch {
                sg = nil
                legibleResolved = false
            }
            #else
            let sg = try? await asset.loadMediaSelectionGroup(for: .legible)
            #endif
            guard player.currentItem === item,
                  self.item === item,
                  itemGeneration == selectionGeneration,
                  playbackMountIdentity == selectionMountIdentity else { return }
            audioGroup = ag
            subGroup = sg
            #if os(iOS)
            zoomLegibleGeneration = legibleResolved ? selectionGeneration : nil
            if !pictureZoomAllowed { retireZoomForCaptionSelection() }
            #endif
            // VortX owns track selection from here on (TrackSelector runs on the first track-list publication
            // and the picker drives every later change), so stop AVFoundation re-applying its OWN automatic
            // criteria on top. Apple's contract for `select(_:in:)` is exactly this: an app that selects
            // explicitly must clear this flag, otherwise the framework re-asserts its automatic choice at the
            // next selection opportunity and silently reverts the app's pick. Left at its default `true`,
            // that is a live fight on the remux lane, whose master carries DEFAULT=YES / AUTOSELECT rows:
            // an explicit deselect could come back on (subtitles rendering while the picker says Off) and an
            // explicit pick could be undone right after the rendition finished buffering ("I click it, the
            // stream buffers and nothing changes"). Clearing the flag deselects nothing, so whatever is
            // already playing keeps playing; it only stops future automatic overrides. Applied HERE rather
            // than before the item mounts on purpose: the framework's initial automatic pick still happens, so
            // a source whose TrackSelector run picks no audio keeps the audible track it has today. The remux
            // source topology is the exception below: VortX must explicitly keep its selected source row and
            // audible in-band rendition aligned.
            player.appliesMediaSelectionCriteriaAutomatically = false
            // An external subtitle fetch can finish while the legible group is still loading. The group then
            // arrives after the immediate deselect above could do anything, so explicitly deselect it now.
            // This intentionally runs only for the overlay-active state: native-only selection keeps the
            // framework's current legible choice untouched.
            if externalSubActive || externalSubtitleSettlement.hasPendingIntent {
                selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
            }
            let sourceBackedAudio = !remuxSourceAudioTracks.isEmpty
            let selectedSourcePublished = selectedRemuxAudioSourceIndex.map { selected in
                remuxSourceAudioTracks.contains(where: { $0.sourceIndex == selected })
            } ?? false
            var hasNativePrimaryOption = false
            var primaryAligned = false
            if sourceBackedAudio {
                if let group = ag,
                   let inBandPrimary = group.defaultOption ?? group.options.first {
                    hasNativePrimaryOption = true
                    // Await alignment before taking the intent snapshot. Nothing may suspend after that
                    // snapshot because every user action must either update the consumed intent or act on the
                    // settled item, never race a stale local copy across an await.
                    primaryAligned = await alignSourceBackedPrimaryAudio(
                        inBandPrimary,
                        in: group,
                        item: item,
                        generation: selectionGeneration,
                        mountIdentity: selectionMountIdentity)
                    guard selectionContextIsCurrent(
                        item: item,
                        generation: selectionGeneration,
                        mountIdentity: selectionMountIdentity
                    ) else { return }
                }
            }
            let sourcePrimaryReady = RemuxAudioReplacementPolicy.sourcePrimaryIsReady(
                hasNativePrimaryOption: hasNativePrimaryOption,
                nativePrimaryAligned: primaryAligned,
                selectedSourcePublished: selectedSourcePublished)
            if sourceBackedAudio {
                DiagnosticsLog.log(
                    "avplayer",
                    "source audio topology count=\(remuxSourceAudioTracks.count) selected=\(selectedRemuxAudioSourceIndex.map(String.init) ?? "none") nativePrimary=\(hasNativePrimaryOption) aligned=\(primaryAligned) ready=\(sourcePrimaryReady)")
            }
            if audioReplacement != nil {
                if sourcePrimaryReady,
                   audioReplacement?.markReady(generation: selectionGeneration) == true {
                    DiagnosticsLog.log(
                        "avplayer",
                        "audio replacement generation \(selectionGeneration) reached source ready source=\(selectedRemuxAudioSourceIndex.map { String($0) } ?? "default")")
                } else {
                    let reason = selectedSourcePublished
                        ? "audio replacement native primary selection did not settle"
                        : "audio replacement selected source was not published"
                    if recoverAudioReplacementIfNeeded(
                        generation: selectionGeneration,
                        reason: reason) {
                        return
                    }
                    guard owns(item, loadToken: selectionLoadToken),
                          selectionContextIsCurrent(
                            item: item,
                            generation: selectionGeneration,
                            mountIdentity: selectionMountIdentity
                          ),
                          !fatalErrorEmitted else { return }
                    guard claimTerminalAndRetireContribution(generation: itemGeneration) else { return }
                    fatalErrorEmitted = true
                    DiagnosticsLog.log(
                        "avplayer",
                        "\(reason) after rollback -> endFileError")
                    emit(
                        MPVProperty.endFileError,
                        reason,
                        loadToken: selectionLoadToken)
                    return
                }
            } else if sourceBackedAudio && !sourcePrimaryReady {
                // An initial mount has no prior working source to roll back to. Keep playback alive, but do
                // not claim that a source-level row is selected without either the remuxer's authoritative
                // selected source or exact alignment of the native primary option. Keep the full inventory
                // visible so the viewer can still choose any source track and start an owned replacement.
                DiagnosticsLog.log(
                    "avplayer",
                    "source audio primary was not ready; retaining \(remuxSourceAudioTracks.count) source rows with no selected claim")
                selectedRemuxAudioSourceIndex = nil
            }
            // Position and transport were consumed at ready. This continuation applies media choices only.
            let intentSnapshot = pendingMediaSelectionIntent
            let replacementReady = audioReplacement.map {
                $0.isReady(generation: selectionGeneration)
            } ?? true
            var ownedIntent = intentSnapshot
            let restore = replacementReady
                ? ownedIntent?.consume(
                    generation: selectionGeneration,
                    mountIdentity: selectionMountIdentity)
                : nil
            if let restore {
                if restore.audioSelectionKnown,
                   remuxSourceAudioTracks.isEmpty,
                   restore.audioSourceIndex == nil,
                   let group = ag {
                    let option = restore.nativeAudioIndex.flatMap { index in
                        group.options.indices.contains(index) ? group.options[index] : nil
                    }
                    item.select(option, in: group)
                }
                switch restore.subtitle {
                case .external:
                    selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
                case .off:
                    selectNativeSubtitle(nil, activatingExternalAfterSettlement: false)
                case .embedded(let sourceIndex):
                    if let group = sg {
                        let index = nativeSubtitleIndex(forSourceID: sourceIndex) ?? sourceIndex
                        let option = group.options.indices.contains(index)
                            ? group.options[index] : nil
                        selectNativeSubtitle(option, activatingExternalAfterSettlement: false)
                    } else {
                        setExternalSubtitleActive(false)
                    }
                case .unresolved:
                    break
                }

                // Transport is live controller state. The playhead was restored at ready and must not be
                // rewound here after a later live seek.
                applyCommittedTransport()
                pendingMediaSelectionIntent = nil
                audioReplacement = nil
                DiagnosticsLog.log(
                    "avplayer",
                    "media selection restored once generation=\(selectionGeneration) mount=\(selectionMountIdentity) sourceTime=\(String(format: "%.3f", restore.sourceSeconds)) audio=\(restore.audioSourceIndex.map(String.init) ?? restore.nativeAudioIndex.map(String.init) ?? "default") subtitle=\(String(describing: restore.subtitle)) committedPlaybackRequested=\(playbackRequested) committedRate=\(requestedRate)")
            } else if pendingMediaSelectionIntent != nil {
                // A live mount always restores here: `replacementReady` is true by this point (the audio
                // replacement block above either marks the transaction ready or returns), and loadFile / the
                // recovery remount rebind the intent to every mount's generation and identity, so `consume`
                // matches and lands exactly once for the current mount. The only way to reach this branch is a
                // stale selection pass whose generation the guards above already rejected; keep the unconsumed
                // local copy so nothing is lost, but there is no restore to retry.
                pendingMediaSelectionIntent = ownedIntent
            }
            // A selection notification may arrive before the groups finish loading and publish an empty
            // snapshot. Open the generation gate only after both groups and restoration are complete, then
            // force the newly available option topology to publish once even when both are Off.
            selectionTopologyGeneration = selectionGeneration
            selectionRefreshState.reset()
            if externalSubtitleSettlement.hasPendingIntent {
                // No legible group was ultimately published. It is now safe to activate the external overlay:
                // this is the resolved-nil case, not the earlier asynchronous group-loading window.
                selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
            }
            refreshSelectionTracks(for: item)
            applyEmbeddedSubtitleTextStyle()   // P5: style native legible tracks from the start (best-effort)
        }
    }

    /// Rebuild cached selected flags from AVPlayer's authoritative currentMediaSelection. Called after every
    /// explicit selection, from the bounded settle re-read, and from AVPlayer's system-driven
    /// selection-change notification.
    ///
    /// The VortX-owned external overlay subtitle participates in the SAME "which row is ticked" identity, so
    /// turning it on or off publishes a new track list even when no AVMediaSelectionGroup index moved. Without
    /// that, an add-on subtitle could start rendering while the picker still showed Off ticked (the build 191
    /// field report) because nothing in the group had changed.
    private func refreshSelectionTracks(for item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        refreshNativeSubtitleOverlay(for: item)
        let audioID = remuxSourceAudioTracks.isEmpty
            ? audioGroup.flatMap { Self.selectedIndex(in: $0, item: item) }
            : selectedRemuxAudioSourceIndex
        let nativeSubtitleID = subGroup.flatMap { Self.selectedIndex(in: $0, item: item) }
        let sourceSubtitleID = nativeSubtitleID.flatMap { renditionIndex in
            remuxSourceSubtitleTracks.first(where: {
                $0.renditionIndex == renditionIndex
            })?.sourceIndex
        }
        let subtitleID = externalSubActive
            ? Self.externalSubtitleTrackID
            : (sourceSubtitleID ?? nativeSubtitleID)
        audioTracks = remuxSourceAudioTracks.isEmpty
            ? (audioGroup.map { Self.mpvTracks(from: $0, type: "audio", item: item) } ?? [])
            : sourceAudioMPVTracks()
        subTracks = remuxSourceSubtitleTracks.isEmpty
            ? (subGroup.map { Self.mpvTracks(from: $0, type: "sub", item: item) } ?? [])
            : sourceSubtitleMPVTracks(item: item)
        if selectionRefreshState.update(audio: audioID, subtitle: subtitleID) {
            publishTrackListIfTopologyReady()
        }
    }

    private func publishTrackListIfTopologyReady() {
        guard selectionTopologyGeneration == itemGeneration else { return }
        if let item = player.currentItem { refreshBadgeMetadataIfNeeded(item) }
        emit(MPVProperty.trackList, nil)
    }

    /// Force one track-list publication from the engine's current state. Used by the external-subtitle paths,
    /// whose change is invisible to the group-index snapshot the incremental refresh compares against.
    private func publishSelectionTracks() {
        guard let item = player.currentItem else { return }
        selectionRefreshState.reset()
        refreshSelectionTracks(for: item)
    }

    private static func selectedIndex(in group: AVMediaSelectionGroup, item: AVPlayerItem) -> Int? {
        guard let selected = item.currentMediaSelection.selectedMediaOption(in: group) else { return nil }
        return group.options.firstIndex(of: selected)
    }

    private static func mpvTracks(from group: AVMediaSelectionGroup, type: String, item: AVPlayerItem) -> [MPVTrack] {
        let selectedIndex = selectedIndex(in: group, item: item)
        let flags = DVPlaybackPolicy.selectedFlags(optionCount: group.options.count, selectedIndex: selectedIndex)
        return group.options.enumerated().map { idx, opt in
            MPVTrack(id: idx, type: type, title: opt.displayName,
                     lang: opt.extendedLanguageTag ?? "", selected: flags[idx],
                     forced: opt.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                     unavailableReason: opt.isPlayable ? nil : String(localized: "This track cannot play on this device."),
                     hearingImpaired: opt.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility)
                        || opt.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility),
                     original: opt.hasMediaCharacteristic(.isOriginalContent),
                     subtitleCodec: type == "sub" ? SubtitleTrackInspection.codec(opt.mediaSubTypes) : nil)
        }
    }

    private func handleMediaSelectionDidChange(_ note: Notification) {
        guard let changedItem = note.object as? AVPlayerItem,
              changedItem === player.currentItem,
              selectionTopologyGeneration == itemGeneration,
              let loadToken = activeLoadToken,
              owns(changedItem, loadToken: loadToken) else { return }
        #if os(iOS)
        if !pictureZoomAllowed { retireZoomForCaptionSelection() }
        #endif
        let snapshot = audioCaptionSnapshot
        audioCaptionSnapshot = nil
        if let snapshot, let audioGroup, !externalSubtitleSettlement.hasPendingIntent,
           !externalSubActive || snapshot.subtitle == nil,
           nativeMediaAdmission?() != false, externalSubtitlePermit?() != false,
           alignedSubtitlePublication?.isRevoked != true,
           snapshot.matches(audio: Self.selectedIndex(in: audioGroup, item: changedItem),
                            subtitle: subGroup.flatMap { Self.selectedIndex(in: $0, item: changedItem) },
                            group: subGroup.map(ObjectIdentifier.init),
                            generation: itemGeneration, mount: playbackMountIdentity,
                            revision: subtitleSelectionRevision, alignment: subtitleAlignmentGeneration) {
            // Refresh audio facts without retiring the current caption's timing or source permission.
            retireBadgeMetadata()
            refreshSelectionTracks(for: changedItem)
            publishTrackListIfTopologyReady()
            return
        }
        // A notification from our exact ordinary raw-mount deselection is expected. It must not
        // manufacture a new automatic request, nor cancel its own captured original reference.
        // Different legible selection, item, revision or user/manual intent still retires immediately.
        if let original = automaticSubtitleRequest, ownsAutomaticSubtitle(original),
           original.selectionRevision == subtitleSelectionRevision,
           let group = subGroup,
           changedItem.currentMediaSelection.selectedMediaOption(in: group) == nil {
            if externalSubtitleSettlement.consumeIfNativeDeselected(generation: itemGeneration,
                mountIdentity: playbackMountIdentity, revision: subtitleSelectionRevision,
                nativeDeselected: true) {
                setExternalSubtitleActive(true, preservingAutomaticRequest: original.generation)
                refreshSelectionTracks(for: changedItem)
                publishTrackListIfTopologyReady()
                return
            }
            if original.rawSettled && externalSubActive {
                refreshSelectionTracks(for: changedItem)
                publishTrackListIfTopologyReady()
                return
            }
        }
        // System media-selection changes can leave and return to the same subtitle without a picker call.
        retireSubtitleAlignment()
        retireBadgeMetadata()
        defer {
            if owns(changedItem, loadToken: loadToken) { publishTrackListIfTopologyReady() }
        }
        if let group = subGroup,
           externalSubtitleSettlement.consumeIfNativeDeselected(
                generation: itemGeneration,
                mountIdentity: playbackMountIdentity,
                revision: subtitleSelectionRevision,
                nativeDeselected: changedItem.currentMediaSelection.selectedMediaOption(in: group) == nil) {
            // The final retry may have issued its last `select(nil)` before AVFoundation settles. Retaining an
            // identity-owned intent lets this authoritative notification activate the renderer once, without
            // waiting for another arbitrary retry or rendering while native captions are still selected.
            setExternalSubtitleActive(true)
            refreshSelectionTracks(for: changedItem)
            return
        }
        if externalSubActive,
           let group = subGroup,
           changedItem.currentMediaSelection.selectedMediaOption(in: group) != nil {
            // A system-driven HLS/legible selection must not render behind VortX's external overlay. Route it
            // through the same bounded, generation-fenced path as user selection and recovery restoration.
            selectNativeSubtitle(nil, activatingExternalAfterSettlement: true)
            return
        }
        refreshSelectionTracks(for: changedItem)
    }

    /// A replacement cannot wait forever on a mount whose one-time startup deadline already completed.
    /// Preserve its source intent for outer fallback; timeout is an error, never EOF/episode completion.
    private func armReplacementReadyDeadline(for replacement: AVPlayerItem, loadToken: PlayerLoadToken) {
        replacementReadyDeadlineTask?.cancel()
        let generation = itemGeneration
        let mountIdentity = playbackMountIdentity
        replacementReadyDeadlineTask = Task { @MainActor [weak self, weak replacement] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) }
            catch { return }
            guard let self, let replacement, !Task.isCancelled,
                  self.itemGeneration == generation,
                  self.playbackMountIdentity == mountIdentity,
                  self.owns(replacement, loadToken: loadToken),
                  !self.isReady, !self.fatalErrorEmitted,
                  self.pendingReplacementSourceSeconds != nil else { return }
            self.replacementReadyDeadlineTask = nil
            self.deliverTerminal(.error("Playback could not resume. Please retry this source."),
                                 loadToken: loadToken, generation: generation)
        }
    }

    private func teardownObservers() {
        bufferedWait.end()
        audioCaptionSnapshot = nil
        movieRouteObservation = nil
        replacementReadyDeadlineTask?.cancel()
        replacementReadyDeadlineTask = nil
        retireBadgeMetadata()
        nativeStartupClock.reset(generation: nil)
        externalSubtitleSettlement.clear()
        invalidateNativeSubtitleOverlay()
        remuxSubtitleInventoryRefreshTask?.cancel()
        remuxSubtitleInventoryRefreshTask = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let playheadObserver { player.removeTimeObserver(playheadObserver) }
        playheadObserver = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        NotificationCenter.default.removeObserver(self)
    }

    /// Rebinding after seek completion/cancellation rejects callbacks queued by the outgoing observer.
    /// It is independent of the UI observer: no new KVO subscriptions or item replacement is needed.
    private func installPlayheadReceiptObserver() {
        if let playheadObserver { player.removeTimeObserver(playheadObserver) }
        playheadObserver = nil
        guard timeObserver != nil, recoveryPinnedSourceSeconds == nil,
              let server = remuxHLSServer else { return }
        let epoch = server.playbackReceiptEpoch
        playheadObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: playheadQueue
        ) { [weak server] time in
            server?.reportPlaybackPosition(playerSeconds: time.seconds, receiptEpoch: epoch)
        }
    }

    isolated deinit {
        retireSubtitleContributionLoad()
        // stop() is the normal teardown; this is a safety net if the engine is released without it.
        retireSubtitleAlignment(revealRequestedFile: false, cause: .engineTeardown)
        pipDelegate?.retire()
        replacementReadyDeadlineTask?.cancel()
        coldLocalRemuxPreparation?.cancel()
        coldLocalRemuxMountTask?.cancel()
        remuxSubtitleInventoryRefreshTask?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let playheadObserver { player.removeTimeObserver(playheadObserver) }
        observations.forEach { $0.invalidate() }
        pipObservations.forEach { $0.invalidate() }
        pipController?.delegate = nil
        NotificationCenter.default.removeObserver(self)   // matches teardownObservers(): drop AVPlayerItem note observers before dealloc
        remuxLoader?.invalidate()
        remuxHLSServer?.invalidate()
        mountedNextVideo?.retire()
        configuredPreparedRemux?.handle.abandon(reason: "engine-deinit")
    }
}

extension AVPlayerEngineController {
    private func receivePictureInPictureEvent(_ event: AVPlayerPiPDelegateBridge.Event) {
        guard let controller = pipController,
              ObjectIdentifier(controller) == event.controllerID,
              let generation = pictureInPictureGeneration(for: controller),
              generation == event.generation else { return }
        switch event.kind {
        case .willStart:
            guard pipState.willStart(generation: generation) else { return }
        case .didStart(let possible, let active):
            guard pipState.didStart(possible: possible, active: active, generation: generation) else { return }
        case .failedToStart(let description):
            guard pipState.failStart(generation: generation) else { return }
            publishPictureInPictureState()
            DiagnosticsLog.log("avplayer", "PiP start failed: \(description)")
            return
        case .willStop:
            guard pipState.willStop(generation: generation) else { return }
        case .didStop(let possible, let active):
            guard pipState.didStop(possible: possible, active: active, generation: generation) else { return }
        case .observed(let possible, let active):
            guard pipState.observe(possible: possible, active: active, generation: generation) else { return }
        }
        publishPictureInPictureState()
    }
}

/// The native subtitle selection an explicit alignment request started from. Main-actor isolated, so it is
/// Sendable: the request's task and callbacks capture it instead of the AVFoundation objects it holds.
@MainActor
private final class NativeSubtitleSelectionWitness {
    private let item: AVPlayerItem
    private let group: AVMediaSelectionGroup
    private let option: AVMediaSelectionOption

    init(item: AVPlayerItem, group: AVMediaSelectionGroup, option: AVMediaSelectionOption) {
        self.item = item
        self.group = group
        self.option = option
    }

    /// The item still shows the subtitle option the request started from.
    var isUnchanged: Bool { item.currentMediaSelection.selectedMediaOption(in: group) == option }
    /// The item's native subtitle is off.
    var isCleared: Bool { item.currentMediaSelection.selectedMediaOption(in: group) == nil }
}

#if os(tvOS)
extension AVPlayerEngineController: TVDisplayPlaybackParticipant {
    func holdForDisplaySwitch(until settled: @escaping @MainActor () -> Bool) {
        // An already-mounted item can be paused or waiting for ready
        // when the display goes black. Gate any Play during that interval.
        guard !lastLoadLive, !displayHold.isHolding,
              let item, let owner = activeLoadToken, owns(item, loadToken: owner),
              nativeMediaAdmission?() != false, !fatalErrorEmitted, !terminalLatch.hasEmitted else { return }
        let generation = itemGeneration
        // Interruption and PiP pauses are observed without changing the
        // app's last command. Leave an already-paused ready item alone
        // unless Play arrives while black. Pre-ready rate zero is normal.
        let alreadyPaused = didStart && player.timeControlStatus == .paused
        displayHold.begin(paused: !playbackRequested || alreadyPaused, until: settled) { [weak self, weak item] paused in
            guard !paused, let self, let item, self.owns(item, loadToken: owner),
                  self.itemGeneration == generation, self.nativeMediaAdmission?() != false,
                  self.didStart, self.playbackRequested, !self.fatalErrorEmitted,
                  !self.terminalLatch.hasEmitted else { return }
            // Re-evaluate any outstanding restore or terminal work, and use
            // the most recent explicit Play/Pause and rate.
            self.play()
        }
        if player.timeControlStatus != .paused { player.pause() }
    }
}
#endif

extension AVPlayerEngineController: PlexMultipartDecoder {
    func loadPlexPart(_ url: URL, origin: Double) -> PlayerLoadToken {
        configureResumeOrigin(seconds: origin)
        return loadFile(url, headers: nil, live: false, audioSidecar: nil, reusing: nil)
    }
}

#endif
