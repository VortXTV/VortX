import Foundation

/// A caller-requested fresh VOD must not commit an unrequested, multi-second first position.
/// This is deliberately not a resume watchdog: only an explicit zero origin is eligible, only
/// the first positive tick can spend the correction, and a viewer/resume seek retires it.
struct FreshPlaybackOriginPolicy<Token: Equatable> {
    enum Decision: Equatable { case forward, suppress, correct, recovered }
    private enum Phase: Sendable { case inactive, firstPositive, awaitingCommand, awaitingSeek, awaitingOrigin, failed }
    private var owner: Token?
    private var phase = Phase.inactive
    static var openingTolerance: Double { 1 }

    mutating func begin(owner: Token, requestedOrigin: Double?, live: Bool, preview: Bool) {
        self.owner = owner
        phase = requestedOrigin == 0 && !live && !preview ? .firstPositive : .inactive
    }

    mutating func observe(position: Double, owner: Token) -> Decision {
        guard self.owner == owner else { return .suppress }
        guard position.isFinite, position >= 0 else { return .suppress }
        switch phase {
        case .inactive: return .forward
        case .firstPositive:
            // A paused/initial zero is not proof that the first *playing* frame starts at zero.
            guard position > 0 else { return .forward }
            if position <= Self.openingTolerance {
                phase = .inactive
                return .forward
            }
            phase = .awaitingCommand
            return .correct
        case .awaitingOrigin:
            guard position <= Self.openingTolerance else { return .suppress }
            phase = .inactive
            return .recovered
        case .awaitingCommand, .awaitingSeek, .failed: return .suppress
        }
    }

    mutating func admitCorrection(owner: Token) -> Bool {
        guard self.owner == owner, phase == .awaitingCommand else { return false }
        phase = .awaitingSeek
        return true
    }

    mutating func observedSeek(owner: Token) {
        guard self.owner == owner, phase == .awaitingSeek else { return }
        phase = .awaitingOrigin
    }

    mutating func supersede() { phase = .inactive }

    mutating func failCorrection(owner: Token) -> Bool {
        guard self.owner == owner else { return false }
        switch phase {
        case .awaitingCommand, .awaitingSeek, .awaitingOrigin:
            phase = .failed
            return true
        default: return false
        }
    }

    func hasFailed(owner: Token) -> Bool { self.owner == owner && phase == .failed }
}

/// Only the mpv event queue samples byte progress. A demuxer may read ahead, so even
/// a positive observation can only corroborate an EOF with moving playback.
struct EpisodeFileTail<Token: Equatable & Sendable>: Sendable {
    private var owner: Token?
    private var duration: Double = 0
    private var last: (seconds: Double, at: TimeInterval, reached: Bool, cacheEnd: Double)?
    private var failed = false

    mutating func observeDuration(_ seconds: Double, owner: Token) {
        if self.owner != owner {
            self.owner = owner
            last = nil
            failed = false
        }
        duration = seconds.isFinite && seconds > 0 ? seconds : 0
    }

    mutating func recordFailure(owner: Token) {
        if self.owner == owner { failed = true }
    }

    func wantsSample(owner: Token, seconds: Double, now: TimeInterval) -> Bool {
        self.owner == owner && !failed && duration >= 600 && seconds >= duration - 45 && seconds < duration
            && now - (last?.at ?? -.infinity) >= 1
    }

    mutating func sample(owner: Token, seconds: Double, now: TimeInterval, position: Int?, size: Int?, cacheEnd: Double?) {
        guard wantsSample(owner: owner, seconds: seconds, now: now) else { return }
        // Never use bytes from a different load, or the demuxer's read-ahead as proof
        // that the viewer reached the end of the playable portion.
        guard let size, size > 0, let position, (0...size).contains(position),
              let cacheEnd, cacheEnd.isFinite, cacheEnd > 0 else {
            last = (seconds, now, false, 0)
            return
        }
        last = (seconds, now, size - position <= size / 1_000, cacheEnd)
    }

    func reached(owner: Token, at position: Double, now: TimeInterval) -> Bool {
        guard self.owner == owner, !failed, let last, (0...2.5).contains(now - last.at),
              (0...5).contains(position - last.seconds) else { return false }
        return last.reached && abs(position - last.cacheEnd) <= 2
    }
}

/// A decoder EOF is not necessarily content completion: a truncated HTTP/torrent response can end cleanly
/// after one frame. Only load-owned media telemetry is evidence here, never UI scrub/resume targets or CW
/// persistence floors. Keep live and unknown-duration semantics unchanged and tolerate a small final tail.
struct PlaybackCompletionEvidence<Token: Equatable> {
    enum Decision: Equatable {
        case allowCompletion
        case ignore
        case premature(position: Double, duration: Double)
    }

    private(set) var owner: Token?
    private var mountGeneration: UInt64 = 0
    private var position: Double?
    private var settledPosition: Double?
    private var duration: Double?
    private var rejectedEOF = false
    private var endSeek: (time: TimeInterval, duration: Double, byViewer: Bool)?
    private var advancedWithoutLanding = false
    private var tailMotion: (start: TimeInterval, latest: TimeInterval)?

    // AVPlayer can replace its physical item while retaining a logical load token. Evidence and the
    // duplicate-EOF latch must never survive that replacement. mpv mints a fresh token on every reload.
    mutating func begin(owner: Token, mountGeneration: UInt64) {
        guard self.owner != owner || self.mountGeneration != mountGeneration else { return }
        self.owner = owner
        self.mountGeneration = mountGeneration
        position = nil
        settledPosition = nil
        duration = nil
        rejectedEOF = false
        advancedWithoutLanding = false
        endSeek = nil
        tailMotion = nil
    }

    mutating func recordPosition(_ seconds: Double, owner: Token, transportSettled: Bool = true,
                                 at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard self.owner == owner, seconds.isFinite, seconds >= 0 else { return }
        // An optimistic thumb update is not a landing. Once a physical clock arrives
        // its position decides whether this was a real end or a truncated source.
        if transportSettled { endSeek = nil }
        let previous = settledPosition
        // An unconfirmed target must not replace the last clock used for recovery.
        if endSeek == nil { position = seconds }
        settledPosition = transportSettled ? seconds : nil
        guard transportSettled, let duration, duration >= 600, seconds >= duration - 45,
              seconds < duration, now.isFinite else { tailMotion = nil; return }
        // A jump, pause or stall must earn a new stretch of moving playback.
        if let previous, let motion = tailMotion {
            let elapsed = now - motion.latest, delta = seconds - previous
            if delta == 0 { return }
            if elapsed > 0, elapsed <= 2, delta >= elapsed * 0.2, delta <= 4 * elapsed + 0.1 {
                tailMotion = (motion.start, now)
                return
            }
        }
        tailMotion = (now, now)
    }

    /// A jump can deliver EOF before the first post-seek time sample. Remember only a
    /// viewer command or fired closing skip to the end of this mount.
    mutating func noteSeek(to target: Double, reason: String, owner: Token?,
                           at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let owner, self.owner == owner else { return }
        endSeek = nil
        guard !rejectedEOF, let duration, now.isFinite, target.isFinite, target > 0,
              reason == "relative" || reason == "scrub" || reason == "system-seek"
                || reason == "chapter" || reason == "automatic-credits"
                || reason == "skip" || reason.hasPrefix("skip-") else { return }
        // tvOS intentionally clamps a long scrub five seconds before the end.
        let margin: Double = reason == "scrub" && duration > 30 ? 5 : 1
        if target >= duration - margin { endSeek = (now, duration, reason != "automatic-credits") }
    }

    /// Call only for a real EOF. A jump permits navigation or a clean exit,
    /// never a position write, watched mark or second transition.
    mutating func takeEndSeek(owner: Token, protectedUntil: Double, now: TimeInterval) -> Bool {
        // A seek into the last frames can buffer before EOF without another time sample.
        // A settled position, another command or a different mount retires it immediately.
        guard self.owner == owner, !rejectedEOF, let endSeek, let duration,
              (0...60).contains(now - endSeek.time), abs(duration - endSeek.duration) <= 1,
              // A protected or still unknown scene stops the app's own skip, never the viewer's.
              endSeek.byViewer || duration >= protectedUntil else { return false }
        rejectedEOF = true
        advancedWithoutLanding = true
        self.endSeek = nil
        return true
    }

    /// Exiting or changing episodes can flush progress after EOF. Until the
    /// mount changes, the requested position is not a watch receipt.
    func holdsEndSeekProgress(owner: Token?) -> Bool {
        guard let owner, owner == self.owner else { return false }
        return endSeek != nil || advancedWithoutLanding
    }

    /// The caller has verified the committed episode, a real EOF, allowed autoplay and a
    /// released successor. Consume only a slightly short end. Do not credit a completion.
    mutating func takeClosingEpisode(owner: Token, protectedUntil: Double, fileTail: Bool,
                                     now: TimeInterval) -> Bool {
        guard self.owner == owner, !rejectedEOF, let duration, let position = settledPosition,
              duration >= 600, position >= protectedUntil, fileTail,
              duration - position <= min(30, duration * 0.02),
              duration - position > min(30, duration * 0.01),
              let motion = tailMotion, (0...2).contains(now - motion.latest),
              motion.latest - motion.start >= 1 else { return false }
        rejectedEOF = true
        return true
    }

    mutating func invalidateSettledPosition(owner: Token) {
        guard self.owner == owner else { return }
        settledPosition = nil
        tailMotion = nil
    }

    func settledProgress(owner: Token) -> (position: Double, duration: Double)? {
        guard self.owner == owner, !rejectedEOF, let settledPosition, let duration else { return nil }
        return (settledPosition, duration)
    }

    mutating func recordDuration(_ seconds: Double, owner: Token) {
        // mpv can clear duration while retiring a file. That must not erase its last valid duration.
        guard self.owner == owner, seconds.isFinite, seconds > 0 else { return }
        duration = seconds
    }

    func observedDuration(owner: Token?, mountGeneration: UInt64? = nil) -> Double? {
        guard let owner, self.owner == owner,
              mountGeneration.map({ self.mountGeneration == $0 }) ?? true else { return nil }
        return duration
    }

    mutating func consumeEOF(owner: Token, isLive: Bool, isTrailer: Bool,
                             knownDurationFallback: Double? = nil, protectedUntil: Double = 0,
                             decoderEOF: Bool = true, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Decision {
        guard self.owner == owner, !rejectedEOF else { return .ignore }
        // A same-source reopen can end before its duration notification arrives. Only a caller's
        // exact owned finite source receipt may provide this fallback; a current duration wins.
        let finiteFallback = knownDurationFallback.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        guard !isLive, let duration = duration ?? finiteFallback else { return .allowCompletion }
        // Without a successor the same seek can end playback once, with the same
        // history hold. Decide before testing the tail, even if it was already close.
        if endSeek != nil {
            if decoderEOF, !isTrailer, takeEndSeek(owner: owner, protectedUntil: protectedUntil, now: now) {
                return .allowCompletion
            }
            rejectedEOF = true
            return .premature(position: position ?? 0, duration: duration)
        }
        // A short source inside the usual tail can still cut off a scene. Allow only the decoder's
        // final tick margin until that scene ends, including a story with no declared end.
        guard let position = position ?? (isTrailer || protectedUntil > 0 ? 0 : nil) else { return .allowCompletion }
        // Only the full player uses this guard. A truncated trailer can report a clean EOF
        // when its last buffered packet drains. Keep only the final decoder tick margin.
        let tailTolerance = isTrailer || position < protectedUntil ? 2 : min(30, max(2, duration * 0.01))
        guard position < duration - tailTolerance else { return .allowCompletion }
        rejectedEOF = true
        return .premature(position: position, duration: duration)
    }
}

/// Some online sources serve a short, playable error video for a catalog title. The decoder's
/// duration can prove that the file ended, but only matching title metadata can vouch for a short.
enum ShortTitlePlaybackPolicy {
    static func allowsAutomaticHistory(
        durationSeconds: Double?,
        expectedRuntimeSeconds: @autoclosure () -> Double?,
        isOnlineTitle: Bool
    ) -> Bool {
        guard isOnlineTitle else { return true }
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return false }
        guard durationSeconds <= 60 else { return true }
        guard let expected = expectedRuntimeSeconds(), expected.isFinite, expected > 0 else { return false }
        // Allow imprecise minute-scale metadata for actual shorts.
        return durationSeconds >= expected / 2 && expected >= durationSeconds / 2
    }
}

/// A monotonic clock whose value stops only for an explicit viewer pause. Engine startup can report
/// `pause=true` before the viewer ever presses Pause; that observation must not disable failure deadlines.
struct PlaybackActiveTimeClock {
    private var pausedAt: Double?
    private var totalPaused = 0.0
    var isPaused: Bool { pausedAt != nil }

    mutating func setPaused(_ paused: Bool, now: Double) {
        guard now.isFinite else { return }
        if paused {
            if pausedAt == nil { pausedAt = now }
        } else if let start = pausedAt {
            totalPaused += max(0, now - start)
            pausedAt = nil
        }
    }

    func value(at now: Double) -> Double {
        (pausedAt ?? now) - totalPaused
    }
}

/// The idle timer is process-wide. A disappearing old player may release only its own presentation,
/// never a newer player's lease (SwiftUI can overlap disappear/appear during request replacement).
struct PlaybackIdleTimerLease<Owner: Equatable> {
    private var owner: Owner?
    mutating func claim(_ owner: Owner) { self.owner = owner }
    func owns(_ owner: Owner) -> Bool { self.owner == owner }
    mutating func release(_ owner: Owner) -> Bool {
        guard owns(owner) else { return false }
        self.owner = nil
        return true
    }
}

/// The runtime options that `MPVMetalViewController.configureLiveMode` changes before issuing a
/// `loadfile` command. A rejected command must put the still-playing source back exactly where it was;
/// in particular, `demuxer-max-back-bytes` may already be reduced by a real memory shed and must not be
/// reconstructed from the normal VOD profile.
struct MPVPlaybackProfileSnapshot<Value> {
    let configuredLiveMode: Bool
    private let values: [(name: String, value: Value)]

    init?(configuredLiveMode: Bool, read: (String) -> Value?) {
        self.configuredLiveMode = configuredLiveMode
        var values: [(name: String, value: Value)] = []
        for name in ["demuxer-readahead-secs", "demuxer-max-back-bytes", "demuxer-lavf-o",
                     "stream-lavf-o", "cache-pause-initial", "cache-pause-wait"] {
            // A failed native read does not imply that a write would also fail. Refuse preparation before
            // any profile mutation if even one prior value cannot be restored.
            guard let value = read(name) else { return nil }
            values.append((name, value))
        }
        self.values = values
    }

    func restore(using set: (String, Value) -> Void) {
        for (name, value) in values { set(name, value) }
    }
}

/// Exact ownership for work that resolves an episode before a player command has been admitted.
/// The owner includes every mutable selector that can supersede an in-flight resolve.
struct EpisodeResolutionOwner: Equatable, Sendable {
    let episodeGeneration: Int
    let sourceGeneration: Int
    let videoID: String
}

enum EpisodeResolutionDeadlinePolicy {
    enum Decision: Equatable {
        case ignore
        case keepWaiting
        case timeOut
    }

    /// A deadline may fail only the exact, still-unadmitted attempt that armed it.
    static func decision(
        captured: EpisodeResolutionOwner,
        current: EpisodeResolutionOwner?,
        pendingVideoID: String?,
        admitted: Bool,
        exited: Bool
    ) -> Decision {
        guard !exited, captured == current, pendingVideoID == captured.videoID else {
            return .ignore
        }
        return admitted ? .ignore : .timeOut
    }
}

enum EpisodeTrickplayIdentityPolicy {
    /// A physical source change does not change episode identity. Only the successful first-frame
    /// commit of a parked episode advance may re-key the episode-scoped trickplay stores.
    static func shouldRekey(committedPendingAdvance: Bool) -> Bool {
        committedPendingAdvance
    }
}

/// Small generation gate used by asynchronous TMDB to IMDb identity resolution. A result may
/// publish only while the exact local-cache identity that requested it is still current.
struct TrickplayIdentityGeneration: Equatable, Sendable {
    private(set) var value: UInt64 = 0

    mutating func advance() -> UInt64 {
        value &+= 1
        return value
    }

    func accepts(_ captured: UInt64) -> Bool {
        captured == value
    }
}

enum DeferredResumePolicy {
    static let maximumPollCount = 240

    enum Decision: Equatable {
        case wait
        case seek(to: Double)
        case clear
    }

    /// A source switch may publish its duration later than the first polling tick. Keep waiting while both
    /// duration views are unknown, prefer the surface's committed value when present, and use the engine's
    /// direct property only as the durationless-event fallback. Local NNTP starvation recovery opts into
    /// the exact opening-seconds target; ordinary launches/switches retain the five-second cutoff.
    static func decision(
        targetSeconds: Double,
        observedDurationSeconds: Double,
        engineDurationSeconds: Double,
        deadlineReached: Bool,
        allowShortResume: Bool = false
    ) -> Decision {
        guard !deadlineReached,
              targetSeconds.isFinite,
              targetSeconds > (allowShortResume ? 0 : 5) else { return .clear }
        let duration: Double
        if observedDurationSeconds.isFinite, observedDurationSeconds > 0 {
            duration = observedDurationSeconds
        } else if engineDurationSeconds.isFinite, engineDurationSeconds > 0 {
            duration = engineDurationSeconds
        } else {
            return .wait
        }
        return duration > targetSeconds + 5 ? .seek(to: targetSeconds) : .clear
    }
}

/// User input edits an outstanding logical resume, not the engine's still-zero playhead.
/// Before first frame, retain the cold-pipeline deferral; once warm, replace with an absolute seek.
enum InitialResumeUserIntentPolicy {
    static func target(applied: Bool, ownsRequest: Bool, requested: Double, launch: Double) -> Double? {
        guard !applied else { return nil }
        let value = ownsRequest ? requested : launch
        return value.isFinite && value >= 0 ? value : nil
    }
}

enum DeferredResumeUserSeekPolicy {
    enum Intent {
        case relative(Double), absolute(Double)

        var isRelative: Bool { if case .relative = self { true } else { false } }

        /// After EOF the viewer can move back into the file before choosing the same row.
        func leavesEnd(duration: Double, position: Double) -> Bool {
            switch self {
            case .relative(let delta):
                return delta.isFinite && delta < 0
            case .absolute(let target):
                let end = duration.isFinite && duration > 0 ? duration : position
                return target.isFinite && target >= 0 && end.isFinite && target < end
            }
        }
    }
    enum Decision: Equatable {
        case normal
        case ignore
        case deferred(Double)
        case absolute(Double)
        case startAtBeginning
    }

    static func decision(
        intent: Intent,
        pendingTarget: Double?,
        unsettledTarget: Double?,
        firstFrameRendered: Bool,
        duration: Double
    ) -> Decision {
        let value: Double
        switch intent { case .relative(let v), .absolute(let v): value = v }
        guard value.isFinite else { return .ignore }
        let logicalTarget = !firstFrameRendered ? pendingTarget : unsettledTarget
        guard let logicalTarget, logicalTarget.isFinite, logicalTarget >= 0 else { return .normal }
        let requested: Double
        switch intent {
        case .relative: requested = logicalTarget + value
        case .absolute: requested = value
        }
        guard requested.isFinite else { return .ignore }
        let target = duration.isFinite && duration > 0
            ? min(max(0, requested), max(0, duration - 1)) : max(0, requested)
        if !firstFrameRendered {
            return target == 0 ? .startAtBeginning : .deferred(target)
        }
        return .absolute(target)
    }
}

enum DeferredResumeFloorPolicy {
    /// Arm the persistence fence synchronously with the deferred seek. A low first-frame or exit callback can
    /// otherwise overwrite the saved resume before the next polling tick observes a usable duration.
    static func armedFloor(targetSeconds: Double, allowShortResume: Bool = false) -> Double? {
        guard targetSeconds.isFinite, targetSeconds > (allowShortResume ? 0 : 5) else { return nil }
        return targetSeconds
    }

    /// Issuing a seek is not proof that the engine reached it. Keep the floor through wait and seek outcomes,
    /// and clear it only when the target is explicitly abandoned.
    static func floorAfterDecision(
        currentFloor: Double?,
        targetSeconds: Double,
        decision: DeferredResumePolicy.Decision
    ) -> Double? {
        guard currentFloor == targetSeconds else { return currentFloor }
        if decision == .clear { return nil }
        return currentFloor
    }

    /// A provenance-gated player tick at or beyond the floor is the first authoritative proof that the seek
    /// landed. Until then every lower progress value remains fenced from persistence.
    static func floorAfterAcceptedPlayback(
        currentFloor: Double?,
        positionSeconds: Double
    ) -> Double? {
        guard let currentFloor,
              positionSeconds.isFinite,
              positionSeconds >= currentFloor else { return currentFloor }
        return nil
    }

    static func allowsPersistence(positionSeconds: Double, currentFloor: Double?) -> Bool {
        guard positionSeconds.isFinite else { return false }
        guard let currentFloor else { return true }
        return positionSeconds >= currentFloor
    }
}

/// Captured at raw event dequeue and revalidated before main-thread delivery. mpv exposes the requested
/// last_seek_pts while seeking; that timestamp alone is not a successfully resumed frame.
struct MPVSeekSettlementEvidence: Equatable, Sendable {
    let generation: UInt64
    let settled: Bool
    let attributed: Bool
    init(generation: UInt64, settled: Bool, attributed: Bool = true) {
        self.generation = generation
        self.settled = settled
        self.attributed = attributed
    }
}

/// Numeric/Boolean native evidence only. Never retain a path, header, decoder log, or URL here.
/// Missing native properties remain unknown; a synthetic target-shaped time-pos is not landing proof.
struct MPVSeekNativeSnapshot: Sendable {
    let position: Double?
    let seeking: Bool?
    let eof: Bool?
    let paused: Bool?
    let pausedForCache: Bool?
    let cacheDuration: Double?
    let cacheEnd: Double?
    let demuxSeeking: Double?
    let lowLevelSeeks: Int?
    let forwardBytes: Int?
    let softwareDecoder: Bool?

    var receipt: String {
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "unknown" }
            return String(format: "%.3f", value)
        }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "unknown" }
        return "pos=\(number(position)) seeking=\(flag(seeking)) eof=\(flag(eof))"
            + " paused=\(flag(paused)) cachePaused=\(flag(pausedForCache))"
            + " cacheSec=\(number(cacheDuration)) cacheEnd=\(number(cacheEnd))"
            + " demuxSeeking=\(number(demuxSeeking)) lowLevelSeeks=\(lowLevelSeeks.map(String.init) ?? "unknown")"
            + " fwBytes=\(forwardBytes.map(String.init) ?? "unknown") software=\(flag(softwareDecoder))"
    }
}

/// The target belongs to an accepted resume command, not to UI time or a saved-position floor.
struct MPVResumeSeekTicket<Owner: Equatable> {
    let owner: Owner
    let generation: UInt64
    let target: Double
}

enum MPVResumeSeekRecoveryPolicy {
    /// Called at the existing active-playback deadline. Preserve the accepted destination on a
    /// different source; never replace an in-progress absolute seek with the opening-frame clock.
    static func target<Owner: Equatable>(
        ticket: MPVResumeSeekTicket<Owner>, activeOwner: Owner?, evidence: MPVSeekSettlementEvidence,
        playbackRequested: Bool, nativePaused: Bool?, nativeSeeking: Bool?, nativeEOF: Bool?,
        confirmedPosition: Double, landingTolerance: Double
    ) -> Double? {
        guard activeOwner == ticket.owner, evidence.generation == ticket.generation,
              playbackRequested, nativePaused == false, nativeSeeking != nil, nativeEOF == false,
              ticket.target.isFinite, ticket.target > 0,
              confirmedPosition.isFinite, confirmedPosition >= 0,
              landingTolerance.isFinite, landingTolerance >= 0 else { return nil }
        if evidence.settled, abs(confirmedPosition - ticket.target) <= landingTolerance { return nil }
        return ticket.target
    }
}

/// The controller serializes command admission and raw event dequeue under one lock. Native events
/// have no command ID: overlapping seeks can settle physically without proving command attribution.
/// A subsequent command establishes a fresh boundary. A drained-queue native read at the latest
/// absolute destination can also confirm landing without attributing any previously queued event.
struct MPVSeekSettlementPolicy<Owner: Equatable> {
    enum Phase: Equatable, Sendable { case awaitingSeek, seekObserved, settled }
    struct Attempt: Equatable {
        let owner: Owner
        let generation: UInt64
        var phase: Phase
        var ambiguous: Bool
    }
    private(set) var owner: Owner?
    private(set) var current: Attempt?
    private(set) var lastAcceptedCommandGeneration: UInt64?
    private var nextGeneration: UInt64 = 0
    private var admission: Attempt?

    private mutating func next() -> UInt64 {
        precondition(nextGeneration < UInt64.max)
        nextGeneration += 1
        return nextGeneration
    }

    /// Only accepted source replacement/invalidation resets; rejected loads retain prior evidence.
    mutating func reset(owner: Owner?) {
        _ = next()
        self.owner = owner
        current = nil
        admission = nil
        lastAcceptedCommandGeneration = nil
    }

    /// Register before mpv_command while raw dequeue is excluded by the controller's same lock.
    mutating func beginIssue(owner: Owner, seeking: Bool?) -> UInt64? {
        guard self.owner == owner, admission == nil else { return nil }
        let generation = next()
        // A fresh load reports seeking during initial decoder startup. That is not a previous
        // command; cold paused recovery must still be able to establish its first seek boundary.
        let ambiguous = current.map { $0.phase != .settled || seeking != false } ?? false
        admission = Attempt(owner: owner, generation: generation, phase: .awaitingSeek,
                            ambiguous: ambiguous)
        return generation
    }

    /// Rejection leaves the previously accepted attempt intact.
    mutating func completeIssue(_ generation: UInt64, accepted: Bool) {
        guard let candidate = admission, candidate.generation == generation else { return }
        admission = nil
        if accepted {
            current = candidate
            lastAcceptedCommandGeneration = candidate.generation
        }
    }

    mutating func observeSeek(owner: Owner) {
        guard self.owner == owner else { return }
        if var attempt = current, attempt.phase == .awaitingSeek {
            attempt.phase = .seekObserved
            current = attempt
        } else {
            // Track changes and internal mpv refreshes can seek without an app command.
            let ambiguous = current.map { $0.ambiguous || $0.phase != .settled } ?? false
            current = Attempt(owner: owner, generation: next(), phase: .seekObserved,
                              ambiguous: ambiguous)
        }
    }

    mutating func observeRestart(owner: Owner, seeking: Bool?, eofReached: Bool?) {
        guard self.owner == owner, seeking == false, eofReached == false,
              var attempt = current, attempt.phase == .seekObserved else { return }
        attempt.phase = .settled
        current = attempt
    }

    /// Call only after MPV_EVENT_NONE, with fresh native properties sampled under the same
    /// lock as command admission/dequeue. Two accepted scrubs may produce two SEEK events,
    /// advancing the transport generation beyond the last command. Preserve both identities:
    /// a later native refresh is not a new viewer command, and a later command invalidates this
    /// witness even when its target happens to be equal. Optimistic seeking time-pos never qualifies.
    mutating func confirmDrainedRestart(
        owner: Owner, commandGeneration: UInt64, target: Double, position: Double?,
        seeking: Bool?, eofReached: Bool?
    ) -> MPVSeekSettlementEvidence? {
        guard self.owner == owner, admission == nil,
              lastAcceptedCommandGeneration == commandGeneration,
              var attempt = current, attempt.owner == owner,
              attempt.phase == .settled, attempt.ambiguous,
              seeking == false, eofReached == false,
              target.isFinite, target >= 0,
              let position, position.isFinite, position >= 0,
              abs(position - target) <= 0.5 else { return nil }
        attempt.ambiguous = false
        current = attempt
        return evidence(owner: owner, seeking: seeking, eofReached: eofReached)
    }

    func evidence(owner: Owner, seeking: Bool?, eofReached: Bool?) -> MPVSeekSettlementEvidence {
        MPVSeekSettlementEvidence(
            generation: current?.generation ?? nextGeneration,
            settled: self.owner == owner && admission == nil && seeking == false && eofReached == false
                && (current.map { $0.phase == .settled } ?? true),
            attributed: current.map { !$0.ambiguous } ?? true)
    }

    func accepts(_ evidence: MPVSeekSettlementEvidence, owner: Owner) -> Bool {
        self.owner == owner && admission == nil
            && evidence.generation == (current?.generation ?? nextGeneration)
    }

    /// Events dequeued after overlapping commands have the current generation, but cannot
    /// prove which command produced them. They must not mutate the newer EOF/recovery intent.
    func acceptsAttributedEvent(_ evidence: MPVSeekSettlementEvidence, owner: Owner) -> Bool {
        evidence.attributed && accepts(evidence, owner: owner)
    }

    /// Deadline authority belongs to the accepted command, while native refresh SEEKs have
    /// their own transport generations. Preserve the command ticket across those refreshes;
    /// only an accepted newer command/source/stop retires it. This never certifies landing.
    func evidenceForLatestCommand(owner: Owner, generation: UInt64,
                                  seeking: Bool?, eofReached: Bool?) -> MPVSeekSettlementEvidence? {
        guard self.owner == owner, admission == nil,
              lastAcceptedCommandGeneration == generation else { return nil }
        let transport = evidence(owner: owner, seeking: seeking, eofReached: eofReached)
        return .init(generation: generation, settled: transport.settled && transport.attributed,
                     attributed: transport.attributed)
    }

    var needsNativeWitness: Bool {
        current.map { $0.phase != .settled || $0.ambiguous } ?? false
    }

    var needsDrainedRestartConfirmation: Bool {
        current.map { $0.phase == .settled && $0.ambiguous } ?? false
    }
}

/// A zero or unsettled time-pos can use up the scrubber's first 250–500 ms interval.
/// Allow one advancing, settled opening sample through that interval, never a seek or replay.
struct MPVInitialPositionGate<Owner: Equatable & Sendable>: Sendable {
    private var owner: Owner?
    private var highWater: Double = 0

    mutating func begin(owner: Owner?) {
        self.owner = owner
        highWater = 0
    }

    /// Call for ordinary samples and restart publications, even when already due.
    mutating func take(owner: Owner, seconds: Double, evidence: MPVSeekSettlementEvidence?,
                       transport: MPVSeekSettlementPolicy<Owner>) -> Bool {
        guard self.owner == owner, let evidence, transport.accepts(evidence, owner: owner) else { return false }
        guard transport.current == nil, evidence.attributed else {
            self.owner = nil
            return false
        }
        guard seconds.isFinite, seconds > highWater else { return false }
        highWater = seconds
        guard evidence.settled else { return false }
        self.owner = nil
        return seconds <= FreshPlaybackOriginPolicy<Owner>.openingTolerance
    }
}

/// The next-episode prefetch keeps the playing file open at its end (keep-open=always), so mpv sends no END_FILE
/// for it. When no frame is left on screen there (a skip landed past what a truncated source can still serve),
/// mpv seeks to the end by itself and time-pos reads the duration, though playback never got there. Without
/// keep-open the same end is END_FILE and that seek never happens. While the file is kept open, a sample of a seek
/// the app did not issue is therefore not delivered while it is unsettled, nor when it reads the end of the file:
/// mpv can resume from its cache in the same instant, so that seek may already look settled when its sample is
/// read. Neither progress nor the premature-end guard (`PlaybackCompletionEvidence`, issue 223) may read it. The
/// app's own seek targets and every other sample are delivered as before.
enum MPVKeptOpenPositionPolicy {
    /// Well inside the premature-end guard's smallest tail tolerance (2 s), so a natural end still completes.
    static let endWindowSeconds = 0.5

    static func delivers(keptOpen: Bool, evidence: MPVSeekSettlementEvidence, lastCommandGeneration: UInt64?,
                         position: Double, duration: Double?) -> Bool {
        guard keptOpen, evidence.generation != lastCommandGeneration else { return true }
        guard evidence.settled else { return false }
        guard let duration, duration.isFinite, duration > 0, position.isFinite else { return true }
        return position < duration - endWindowSeconds
    }
}

/// A deferred resume seek is optimistic until a settled engine sample proves it landed. When its bounded watchdog gives
/// up, presentation must return to the proven engine position, but persistence retains the requested floor:
/// one source's failed seek must not erase an otherwise valid Continue Watching position.
enum DeferredResumeSeekReconciliationPolicy {
    struct Abandonment: Equatable, Sendable {
        let presentationSeconds: Double
        let persistenceFloorSeconds: Double
        // A stalled open has not tried this destination. A seek that failed after a frame has.
        var untriedOnCopy: Double? = nil
    }
    struct OwnedAbandonment<Owner: Equatable>: Equatable {
        let owner: Owner
        let decision: Abandonment
    }

    enum Engine: Equatable { case avPlayer, libmpv }

    struct MediaIdentity: Equatable {
        let libraryID: String
        let videoID: String
    }

    /// A different source can retire its decoder-owned abandonment while the same episode still needs
    /// persistence protection. This media-owned value has NO authority to choose a playback destination.
    struct RetiredPersistenceFloor: Equatable {
        let media: MediaIdentity
        let seconds: Double
    }

    static func recoveryEligibleFloor(
        currentFloor: Double?, retirement: RetiredPersistenceFloor?, currentMedia: MediaIdentity?
    ) -> Double? {
        guard let currentFloor, let retirement, retirement.media == currentMedia,
              currentFloor <= retirement.seconds else { return currentFloor }
        return nil
    }

    static func persistenceFloorForSourceReplacement(
        currentFloor: Double?, previousMedia: MediaIdentity?, nextMedia: MediaIdentity?
    ) -> Double? {
        guard let previousMedia, previousMedia == nextMedia else { return nil }
        return currentFloor
    }

    static func retirementAfterMediaAdmission(
        current: RetiredPersistenceFloor?, admittedMedia: MediaIdentity?
    ) -> RetiredPersistenceFloor? {
        guard current?.media == admittedMedia else { return nil }
        return current
    }

    /// Initial SwiftUI surface loads bypass the caller's ordinary load gateway. A retirement may cross
    /// that boundary only for the exact media/source transaction and the requested replacement engine.
    struct SurfaceContext: Equatable {
        let episodeGeneration: Int
        let sourceGeneration: Int
        let resumeGeneration: Int
        let libraryID: String?
        let videoID: String?
        let sourceURL: URL
        let headers: [String: String]?
        let isLive: Bool
        let engine: Engine
    }

    struct SurfaceTransfer<Owner: Equatable> {
        let retiring: OwnedAbandonment<Owner>
        let context: SurfaceContext
    }

    /// Refused admission changes nothing. Only an explicitly same-source retry can carry the retired
    /// target to its replacement; a different source/episode receives no such recovery authority.
    static func afterAdmission<Owner: Equatable>(
        current: OwnedAbandonment<Owner>?, retiringOwner: Owner?, acceptedOwner: Owner?,
        preservingSourceChain: Bool, recoveryOriginSeconds: Double
    ) -> OwnedAbandonment<Owner>? {
        guard let acceptedOwner else { return current }
        guard preservingSourceChain, let current, current.owner == retiringOwner else { return nil }
        let origin = recoveryOriginSeconds.isFinite && recoveryOriginSeconds >= 0
            ? recoveryOriginSeconds : current.decision.presentationSeconds
        return .init(owner: acceptedOwner, decision: .init(
            presentationSeconds: origin,
            persistenceFloorSeconds: current.decision.persistenceFloorSeconds,
            untriedOnCopy: current.decision.untriedOnCopy
        ))
    }

    static func surfaceTransfer<Owner: Equatable>(
        current: OwnedAbandonment<Owner>?, retiringOwner: Owner?,
        context: SurfaceContext, recoveryOriginSeconds: Double
    ) -> SurfaceTransfer<Owner>? {
        guard let retiringOwner,
              let rebound = afterAdmission(current: current, retiringOwner: retiringOwner,
                  acceptedOwner: retiringOwner, preservingSourceChain: true,
                  recoveryOriginSeconds: recoveryOriginSeconds) else { return nil }
        return .init(retiring: rebound, context: context)
    }

    /// Consume once on any first exact-token callback (including an error), or a proven mount receipt.
    /// A later receipt is a no-op: it must not reset position telemetry already produced by that mount.
    static func consumeSurfaceTransfer<Owner: Equatable>(
        pending: inout SurfaceTransfer<Owner>?, observedOwner: Owner, activeOwner: Owner?,
        context: SurfaceContext
    ) -> OwnedAbandonment<Owner>? {
        guard let transfer = pending, observedOwner == activeOwner,
              observedOwner != transfer.retiring.owner, context == transfer.context else { return nil }
        pending = nil
        return .init(owner: observedOwner, decision: transfer.retiring.decision)
    }

    static func confirmedPosition<Owner: Equatable>(
        seconds: Double, positionOwner: Owner?, currentOwner: Owner?,
        positionMountGeneration: UInt64, currentMountGeneration: UInt64
    ) -> Double {
        guard let currentOwner, positionOwner == currentOwner,
              positionMountGeneration == currentMountGeneration,
              seconds.isFinite, seconds >= 0 else { return .nan }
        return seconds
    }

    /// An intentional seek retires this owner's abandoned automatic target, including its floor's
    /// eligibility as a future retry target. A stale marker cannot erase another mount's saved floor.
    static func floorAfterUserSeek<Owner: Equatable>(
        currentFloor: Double?, abandonment: OwnedAbandonment<Owner>?, currentOwner: Owner?
    ) -> Double? {
        guard let abandonment, abandonment.owner == currentOwner else { return currentFloor }
        return nil
    }

    /// Satisfying a replacement's low logical origin does not satisfy the older saved resume. Retain
    /// that owner's anti-regression floor until a real tick reaches it or the viewer chooses a seek.
    static func floorAfterAutomaticResume<Owner: Equatable>(
        currentFloor: Double?, abandonment: OwnedAbandonment<Owner>?, currentOwner: Owner?,
        proposedFloor: Double?, retirement: RetiredPersistenceFloor? = nil, currentMedia: MediaIdentity? = nil
    ) -> Double? {
        let loadFloor = abandonment.flatMap { $0.owner == currentOwner ? $0.decision.persistenceFloorSeconds : nil }
        let mediaFloor = retirement.flatMap { $0.media == currentMedia ? $0.seconds : nil }
        guard loadFloor != nil || mediaFloor != nil else { return proposedFloor }
        return max(currentFloor ?? 0, proposedFloor ?? 0, loadFloor ?? 0, mediaFloor ?? 0)
    }

    /// A failed resume floor is persistence evidence, never a same-source reload origin. Keep an
    /// explicit, load-owned abandonment through same-source replacements so the UI cannot re-arm it.
    static func recoveryOrigin(
        presentationSeconds: Double,
        confirmedPositionSeconds: Double,
        abandonment: Abandonment?,
        abandonmentOwnerIsCurrent: Bool
    ) -> Double {
        guard abandonmentOwnerIsCurrent, let abandonment else { return presentationSeconds }
        if confirmedPositionSeconds.isFinite, confirmedPositionSeconds >= 0 {
            return confirmedPositionSeconds
        }
        return abandonment.presentationSeconds
    }

    /// Returns a reconciliation only for a finite, trustworthy engine position that is still materially below
    /// the requested target. A near-target tick is proof the seek landed; an absent/invalid raw position is not
    /// evidence strong enough to replace the UI or persistence state.
    static func abandonment(
        targetSeconds: Double,
        actualPositionSeconds: Double,
        landingToleranceSeconds: Double,
        watchdogStillOwnsGeneration: Bool
    ) -> Abandonment? {
        guard watchdogStillOwnsGeneration,
              targetSeconds.isFinite,
              actualPositionSeconds.isFinite,
              actualPositionSeconds >= 0,
              landingToleranceSeconds.isFinite,
              landingToleranceSeconds >= 0,
              targetSeconds - actualPositionSeconds > landingToleranceSeconds else {
            return nil
        }
        return Abandonment(
            presentationSeconds: actualPositionSeconds,
            persistenceFloorSeconds: targetSeconds
        )
    }
}

/// A transient startup `seekable=false` is not enough to reject VOD resume. Once a frame exists,
/// however, a non-seekable mpv mount cannot fulfill an absolute saved offset. AVPlayer remuxes use
/// logical source origins even when their current HLS window is forward-only, so stay exempt here.
enum DecoderResumeSeekabilityPolicy {
    static func permitsSeek(avPlayerActive: Bool, firstFrameRendered: Bool, runtimeSeekable: Bool) -> Bool {
        avPlayerActive || !firstFrameRendered || runtimeSeekable
    }
}

enum RetryResumeTargetPolicy {
    /// Select the requested origin only when its attempt has a provable owner. A native terminal failure
    /// retires the exact active token before presenting Retry, so that one recorded retirement remains valid
    /// while the engine has no active token. A newer active token always wins and rejects the retired owner.
    static func ownedRequestedResume<Owner: Equatable>(
        activeOwner: Owner?,
        attemptOwner: Owner?,
        terminalRetiredOwner: Owner?,
        requestedResumeSeconds: Double
    ) -> Double? {
        guard let attemptOwner else { return nil }
        if let activeOwner {
            guard activeOwner == attemptOwner else { return nil }
        } else {
            guard terminalRetiredOwner == attemptOwner else { return nil }
        }
        return requestedResumeSeconds
    }

    /// The requested start of the episode the player owns, for a retry or surface with no owned request. A
    /// loading advance owns its own start, a committed advance keeps its start, and only the episode the viewer
    /// opened uses the launch resume (2026-12-13: E16 opened at 865 s, and an ownership gap on E17 would have
    /// resumed E17 at 865 s).
    static func episodeOrigin(
        pendingAdvanceResume: Double?,
        committedAdvanceResume: Double?,
        launchResume: Double
    ) -> Double {
        pendingAdvanceResume ?? committedAdvanceResume ?? launchResume
    }

    /// A pre-first-frame retry belongs to the active load's requested origin, not necessarily the immutable
    /// launch resume. Source hops and pending episode loads can each carry a different requested origin.
    static func target(
        isLive: Bool,
        hasStartedPlaying: Bool,
        currentTimeSeconds: Double,
        activeRequestedResumeSeconds: Double?,
        fallbackResumeSeconds: Double,
        persistenceFloorSeconds: Double?
    ) -> Double {
        guard !isLive else { return 0 }
        let requested: Double
        if hasStartedPlaying {
            requested = sanitized(currentTimeSeconds)
        } else if let activeRequestedResumeSeconds,
                  activeRequestedResumeSeconds.isFinite {
            requested = sanitized(activeRequestedResumeSeconds)
        } else {
            requested = sanitized(fallbackResumeSeconds)
        }
        return max(requested, sanitized(persistenceFloorSeconds ?? 0))
    }

    private static func sanitized(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        return max(0, seconds)
    }
}

/// One logical deferred seek owns one generation, even when a replacement asks for the same second. This
/// prevents an older polling task from becoming valid again merely because the target value was reused.
struct DeferredResumeAttempt: Equatable, Sendable {
    struct Ticket: Equatable, Sendable {
        fileprivate let generation: UInt64
        let targetSeconds: Double
    }

    private(set) var generation: UInt64 = 0
    private(set) var targetSeconds: Double?

    mutating func begin(targetSeconds: Double) -> Ticket {
        generation &+= 1
        let sanitized = targetSeconds.isFinite ? max(0, targetSeconds) : 0
        self.targetSeconds = sanitized
        return Ticket(generation: generation, targetSeconds: sanitized)
    }

    mutating func invalidate() {
        generation &+= 1
        targetSeconds = nil
    }

    func owns(_ ticket: Ticket) -> Bool {
        generation == ticket.generation && targetSeconds == ticket.targetSeconds
    }

    @discardableResult
    mutating func complete(_ ticket: Ticket) -> Bool {
        guard owns(ticket) else { return false }
        targetSeconds = nil
        return true
    }
}

enum IssuedPendingEpisodeReentryPolicy {
    /// An issued, non-terminal replacement still owns the active player token until first frame. Preserve it
    /// before a newer episode resolve starts so a timeout can restore that exact pending identity.
    static func shouldPreserve(issued: Bool, terminal: Bool) -> Bool {
        issued && !terminal
    }

    /// A rejected replacement cannot turn an incoming file back into the outgoing episode.
    /// Keep its identity for Retry without treating it as a live load.
    static func canRetryMountedFile(issued: Bool, hasToken: Bool, pendingURL: URL?, mountedURL: URL?) -> Bool {
        guard issued, hasToken, let pendingURL else { return false }
        return pendingURL == mountedURL
    }
}

enum EpisodicAssetSanityPolicy {
    static let incompleteEvidenceGraceSeconds: Double = 5

    struct Evidence: Equatable {
        let isLibMPV: Bool
        let season: Int?
        let episode: Int?
        let isLive: Bool
        let isTrailer: Bool
        let claimedResolutionRank: Int
        let actualWidth: Int
        let actualHeight: Int
        let framesPerSecond: Double
        let durationSeconds: Double
        let trackListObserved: Bool
        let audioTrackCount: Int
        let expectedRuntimeSeconds: Double?
    }

    enum Verdict: Equatable {
        case wait
        case accept
        case reject
    }

    enum Recovery: Equatable {
        case hop(originalResumeSeconds: Double)
        case showMismatch
    }

    /// Reject only the narrow preview-shaped false asset confirmed in diagnostic 13. Every unknown
    /// or counterexample is fail-open for playback and fail-closed for rejection.
    static func verdict(for evidence: Evidence) -> Verdict {
        // A5b: a stream far shorter than its expected runtime is a wrong or placeholder asset, whether it is a
        // movie or an episode and at any frame rate. This catches the decoy the preview shape below misses: a
        // movie has no episode number (so the episodic guard fails open) and an 18fps 8s clip is not the
        // <=1.5fps preview shape. Reuse the same runtime heuristic (expected known and long, observed at or
        // under a quarter of it). Only decide on a settled duration (a track list has been observed) so an
        // early zero-duration tick never rejects; otherwise fall through and keep the prior fail-open behavior.
        if evidence.isLibMPV, !evidence.isLive, !evidence.isTrailer,
           evidence.trackListObserved,
           evidence.durationSeconds.isFinite, evidence.durationSeconds > 0,
           let expected = evidence.expectedRuntimeSeconds, expected.isFinite, expected >= 600,
           evidence.durationSeconds <= expected * 0.25 {
            return .reject
        }
        guard evidence.isLibMPV,
              let season = evidence.season, season >= 0,
              let episode = evidence.episode, episode > 0,
              !evidence.isLive, !evidence.isTrailer,
              evidence.claimedResolutionRank >= 1080 else {
            return .accept
        }

        guard evidence.actualWidth > 0, evidence.actualHeight > 0,
              evidence.framesPerSecond.isFinite, evidence.framesPerSecond > 0,
              evidence.durationSeconds.isFinite, evidence.durationSeconds > 0,
              evidence.trackListObserved else {
            return .wait
        }

        let longEdge = max(evidence.actualWidth, evidence.actualHeight)
        let shortEdge = min(evidence.actualWidth, evidence.actualHeight)
        guard longEdge <= 1280, shortEdge <= 720,
              evidence.framesPerSecond <= 1.5,
              evidence.durationSeconds <= 180,
              evidence.audioTrackCount == 0 else {
            return .accept
        }

        if let expected = evidence.expectedRuntimeSeconds, expected.isFinite, expected > 0 {
            guard expected >= 600, evidence.durationSeconds <= expected * 0.25 else {
                return .accept
            }
        }
        return .reject
    }

    /// The decoded quality floor guards the binge only: an automatic pick for an episode the player itself
    /// advanced to (a prepared next episode, the end-of-episode advance, Next or the episode list in the
    /// player). A viewer's own source pick, a Continue Watching resume and a fresh start from outside the
    /// player (Watch Now, Random Episode, Up Next on Home) are exempt.
    static func gatesDecodedQuality(explicitPick: Bool, resume: Bool, inPlayerAdvance: Bool) -> Bool {
        !explicitPick && !resume && inPlayerAdvance
    }

    /// Use the actual decoded picture. Normalize the marketing 4K rank and allow
    /// a small crop while rejecting even a one-tier drop on an automatic pick.
    static func qualityVerdict(evidence: Evidence, floor: Int?, automatic: Bool,
                               minimumHeight: Int? = nil, sameRelease: Bool = false) -> Verdict {
        guard automatic, !evidence.isLive, !evidence.isTrailer else { return .accept }
        if let minimumHeight, minimumHeight > 0 {
            // Encoders can vary the crop by a few lines even across the same 4K
            // release (3840x1744 vs 3840x1740). Keep the independent tier check.
            let tier = floor == 4000 ? 2160 : (floor ?? 0)
            let croppedInTier = minimumHeight < tier && widthClass(evidence.actualWidth) == tier
            // Two episodes in one verified release can use different aspect ratios.
            // A full-width scope frame must still resolve to the watched picture tier.
            let sameTier = sameRelease && tier >= 720 && widthClass(evidence.actualWidth) == tier
                && evidence.actualHeight >= tier * 3 / 5
            let allowance = croppedInTier ? min(16, minimumHeight / 100) : 0
            guard evidence.actualWidth > 0, sameTier || evidence.actualHeight >= minimumHeight - allowance
            else { return .reject }
        }
        guard let floor, floor > 0, evidence.actualWidth > 0, evidence.actualHeight > 0 else { return .accept }
        let lines = decodedResolutionClass(width: evidence.actualWidth, height: evidence.actualHeight)
        return lines + lines / 20 < (floor == 4000 ? 2160 : floor) ? .reject : .accept
    }

    /// The outgoing decoded frame sets the next episode's floor, even when the
    /// add-on omitted a label. Do not store partial or unknown video dimensions.
    static func decodedFloor(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let lines = decodedResolutionClass(width: width, height: height)
        let adjusted = lines + lines / 20
        return [2160, 1440, 1080, 720, 576, 540, 480, 360, 240].first { adjusted >= $0 }
    }

    /// The decoded picture's line class: the larger of its class by width and its height, so a 1920x800 scope
    /// file and a 1440x1080 4:3 file both count as 1080. Width buckets: 3200 and wider is 2160, 1800 and wider
    /// is 1080, 1200 and wider is 720. There is no 1440 width bucket: a 2560x1080 ultrawide release is 1080,
    /// and only a real 1440-line picture reaches 1440. Narrower frames are classed by height alone.
    static func decodedResolutionClass(width: Int, height: Int) -> Int {
        max(widthClass(width), height)
    }

    private static func widthClass(_ width: Int) -> Int {
        switch width {
        case 3200...: return 2160
        case 1800...: return 1080
        case 1200...: return 720
        default: return 0
        }
    }

    /// The resolution rungs, in lockstep with `StreamRanking.resolutionTierStep` (kept here so this policy
    /// compiles alone): 4K and 2160 are 4, 1440 and 1080 are 3, 720 is 2, 480 to 719 is 1, below is 0.
    static func qualityStep(_ lines: Int) -> Int {
        switch lines {
        case 2160...: return 4
        case 1080...: return 3
        case 720...: return 2
        case 480...: return 1
        default: return 0
        }
    }

    static func recovery(
        explicitPick: Bool,
        continueWatching: Bool,
        hasAlternative: Bool,
        originalResumeSeconds: Double
    ) -> Recovery {
        if hasAlternative, !explicitPick || continueWatching {
            return .hop(originalResumeSeconds: max(0, originalResumeSeconds))
        }
        return .showMismatch
    }

    /// Duration-derived shared keys and release fingerprints may publish only for the exact load whose sanity
    /// verdict is accepted. This keeps a rejected preview's short runtime out of the real episode's stores.
    static func canPublishDurationSideEffects<Token: Equatable>(
        callbackOwner: Token?,
        acceptedOwner: Token?,
        durationSeconds: Double
    ) -> Bool {
        guard let callbackOwner, callbackOwner == acceptedOwner else { return false }
        return durationSeconds.isFinite && durationSeconds > 0
    }

    /// EOF may close an incomplete-evidence window only after the exact load has rendered a
    /// first frame. A zero-frame EOF is a load failure, never successful playback completion.
    static func canAcceptIncompleteEvidenceAtEOF<Token: Equatable>(
        callbackOwner: Token,
        deferredFirstFrameOwner: Token?,
        hasStartedPlaying: Bool
    ) -> Bool {
        hasStartedPlaying && callbackOwner == deferredFirstFrameOwner
    }
}

/// One logical load owns one terminal sanity verdict. Missing evidence can be re-evaluated, while a
/// stale callback and any callback after a terminal verdict are inert.
struct EpisodicAssetSanityAttempt<Token: Equatable> {
    enum Evaluation: Equatable {
        case stale
        case waiting
        case accepted
        case rejected
        case settled(EpisodicAssetSanityPolicy.Verdict)
    }

    private(set) var owner: Token?
    private(set) var verdict: EpisodicAssetSanityPolicy.Verdict?

    mutating func begin(owner: Token) {
        guard self.owner != owner else { return }
        self.owner = owner
        verdict = nil
    }

    mutating func invalidate() {
        owner = nil
        verdict = nil
    }

    mutating func evaluate(
        owner callbackOwner: Token,
        evidence: EpisodicAssetSanityPolicy.Evidence,
        awaitingPicture: Bool = false
    ) -> Evaluation {
        guard callbackOwner == owner else { return .stale }
        if let verdict { return .settled(verdict) }
        switch EpisodicAssetSanityPolicy.verdict(for: evidence) {
        case .wait:
            return .waiting
        case .accept:
            // The first time-position callback can precede the decoder dimensions, particularly
            // on AVPlayer. Keep the exact load pending until telemetry or the existing grace timer.
            if awaitingPicture && !evidence.isTrailer && !evidence.isLive &&
                (evidence.actualWidth <= 0 || evidence.actualHeight <= 0) { return .waiting }
            verdict = .accept
            return .accepted
        case .reject:
            verdict = .reject
            return .rejected
        }
    }

    /// A bounded observation window may fail open only for the exact current load. A later callback
    /// cannot reverse that terminal acceptance into a rejection.
    mutating func acceptIncompleteEvidence(owner callbackOwner: Token) -> Evaluation {
        guard callbackOwner == owner else { return .stale }
        if let verdict { return .settled(verdict) }
        verdict = .accept
        return .accepted
    }

    func isAccepted(owner callbackOwner: Token?) -> Bool {
        guard let callbackOwner else { return false }
        return callbackOwner == owner && verdict == .accept
    }

    func isRejected(owner callbackOwner: Token?) -> Bool {
        guard let callbackOwner else { return false }
        return callbackOwner == owner && verdict == .reject
    }
}

// These policies cross the native event/UI boundary only as locked value snapshots.
extension FreshPlaybackOriginPolicy: Sendable where Token: Sendable {}
extension MPVResumeSeekTicket: Sendable where Owner: Sendable {}
extension MPVSeekSettlementPolicy: Sendable where Owner: Sendable {}
extension MPVSeekSettlementPolicy.Attempt: Sendable where Owner: Sendable {}
