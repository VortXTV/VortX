import SwiftUI

/// The idle clock can start before sound is authorized. Keep the actual audio
/// signal separate for consumers that need to know whether playback is audible.
struct TrailerBackdropMovingKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

/// Another trailer follows this one, so a page that has given its controls up does not flash them in between.
struct TrailerContinuesKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

/// A brief decoder wait can retain the title without claiming that audio is playing.
struct TrailerBackdropBufferingHoldKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

struct TrailerExpandedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

struct TrailerBackdropPlayingKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

/// An opted-in preview may open its audio track while muted. Only the visible,
/// moving hero can request sound. A failed activation is distinct from a mute.
struct TrailerPreviewAudio {
    enum Output: String {
        case disabled, customMute, prepared, sessionPending, muted, noOutput, retrySidecar, sidecarRejected, ready
    }

    static func mayReveal(visible: Bool, allowed: Bool, volume: Double?, covered: Bool) -> Bool {
        guard visible, allowed, !covered, let volume else { return false }
        return volume.isFinite && volume > 0
    }

    static func output(muted: Bool?, volume: Double?, driver: String?, rate: Int?) -> Output {
        guard muted == false, let volume, volume.isFinite, volume > 0 else { return .muted }
        guard let driver, !["", "null", "pcm"].contains(driver), (rate ?? 0) > 0 else { return .noOutput }
        return .ready
    }

    private(set) var volumeLimit = 100.0
    private(set) var customTrack = false
    private var customRate = false
    private(set) var requested = false
    private var retryPending = false
    private var retries = 0
    private var retriedSidecar = false
    var permitted: Bool { volumeLimit > 0 }

    init(options: [(key: String, value: String)] = []) {
        for (key, value) in options {
            let value = value.lowercased()
            switch key.lowercased() {
            case "mute" where !["no", "false", "0"].contains(value),
                 "no-audio" where !["no", "false", "0"].contains(value),
                 "ao" where value == "null" || value == "pcm":
                volumeLimit = 0
            case "volume":
                if let level = Double(value), level.isFinite { volumeLimit = min(volumeLimit, max(0, level)) }
            case "audio", "aid":
                if ["no", "false", "off", "0"].contains(value) { volumeLimit = 0 }
                if value != "auto" { customTrack = true }
            case "audio-samplerate": customRate = true
            default: break
            }
        }
    }

    func routeRate(_ rate: Double) -> Int? {
        guard !customRate, rate.isFinite, (8000...384000).contains(rate) else { return nil }
        return Int(rate.rounded())
    }

    mutating func requestSound(_ enabled: Bool) {
        requested = enabled && permitted
        retryPending = false
        retries = 0
    }

    mutating func activationFailed() {
        retryPending = requested
    }

    /// The engine may run a request that was sent without waiting after a later one. So only one mute is on its way
    /// at a time, and sound waits until the engine has answered it.
    private var muteReply: UInt64?
    private var mutes: UInt64 = 0
    var mutePending: Bool { muteReply != nil }
    var mayUnmute: Bool { requested && !mutePending }

    /// The number for a new mute, or nil while one is still on its way.
    mutating func beginMute() -> UInt64? {
        guard muteReply == nil else { return nil }
        mutes += 1
        muteReply = mutes
        return mutes
    }

    mutating func muteRefused() { muteReply = nil }

    mutating func muteFinished(_ reply: UInt64) -> Bool {
        guard muteReply == reply else { return false }
        muteReply = nil
        return true
    }

    mutating func takeSidecarRetry(hasTrack: Bool) -> Bool {
        guard requested, !customTrack, !hasTrack, !retriedSidecar else { return false }
        retriedSidecar = true
        return true
    }

    /// Called at most once per second from advancing video, never by a timer.
    mutating func takeActivationRetry() -> Bool {
        guard requested, retryPending, retries < 2 else { return false }
        retryPending = false
        retries += 1
        return true
    }
}

/// Only an already-revealed trailer may keep its presentation while it refills.
/// A cache-ready notification alone does not establish that a picture has returned.
struct TrailerBufferingGrace<Owner: Equatable> {
    struct Ticket: Equatable {
        let owner: Owner
        let expires: ContinuousClock.Instant
        let holdsRotation: Bool
    }

    private(set) var ticket: Ticket?
    private var cachePausedOwner: Owner?

    func isCachePaused(_ owner: Owner) -> Bool { cachePausedOwner == owner }

    mutating func cachePauseChanged(_ paused: Bool, owner: Owner, revealed: Bool, audible: Bool,
                                    now: ContinuousClock.Instant = .now) {
        if paused {
            if let ticket, ticket.owner != owner { self.ticket = nil }
            guard cachePausedOwner != owner else { return }
            cachePausedOwner = owner
            // Repeated buffer cycles without a rendered frame cannot extend the original wait.
            if revealed, ticket?.owner != owner {
                ticket = Ticket(owner: owner, expires: now + .seconds(6), holdsRotation: audible)
            }
        } else if cachePausedOwner == owner {
            cachePausedOwner = nil
        }
    }

    mutating func rendered(owner: Owner) {
        if ticket?.owner == owner, !isCachePaused(owner) { ticket = nil }
    }

    mutating func expire(_ expected: Ticket, owner: Owner, now: ContinuousClock.Instant = .now) -> Bool {
        guard expected.owner == owner, ticket == expected, now >= expected.expires else { return false }
        ticket = nil
        return true
    }
}

/// Owned by the presentation, never by an individual decoder mount. A second
/// failure ends automatic recovery even if the replacement got its first frame.
struct TrailerRenditionRecovery {
    struct Retry: Equatable {
        let url: URL
        let position: Double
    }

    private(set) var attempted = false

    mutating func take(current: URL, alternate: URL?, position: Double) -> Retry? {
        guard !attempted, position.isFinite, position >= 0, let alternate,
              alternate != current, alternate.scheme == "https" else { return nil }
        attempted = true
        return Retry(url: alternate, position: position)
    }
}

/// A fresh pair for the trailer on screen. Some addresses refuse everything after about a minute, so the
/// lookup starts while the clip plays and its answer is usually ready when the picture stops.
@MainActor final class TrailerReplacement {
    /// Both legs of one answer. They are only ever replaced together.
    struct Pair: Equatable, Sendable {
        let video: URL
        let audio: URL?
    }
    typealias Find = @MainActor (URL) async -> Pair?
    /// What an answer did with the clip it was asked about.
    enum Outcome { case kept, over }

    private(set) var mounted: Pair?
    private var source: URL?
    private var lookups: [Task<Pair?, Never>] = []
    private var deadline: DispatchWorkItem?
    /// The picture still plays while this question is open, so nobody waits for its answer.
    private var quiet = false
    /// A clip that only went slow: its clock, and how many pictures it had drawn. No count means that nothing
    /// was open or on screen yet.
    struct Standstill {
        let seconds: Double
        let drawables: UInt64?
    }
    /// Nil after a failure the clip cannot come back from.
    private var slowAt: Standstill?
    /// Gives up the address of the clip in question. Set until the clip has played on or is over.
    private var giveUp: (@MainActor () -> Void)?
    /// The clip closed for good while the question was open. Only its replacement can go on, also when the viewer
    /// paused meanwhile. Stands until the next question.
    private(set) var isLost = false
    /// The viewer is waiting for an answer, so a second failure of the same clip has nothing to add.
    var isAnswering: Bool { deadline != nil && !quiet }

    func audio(for video: URL) -> URL? { mounted?.video == video ? mounted?.audio : nil }

    func mount(_ pair: Pair) { mounted = pair }

    /// Once per clip, while it plays. The result waits here until the clip fails, if it ever does.
    func prepare(for video: URL, find: @escaping Find) {
        guard source != video else { return }
        cancel()
        source = video
        lookups = [Task { await find(video) }]
    }

    /// Answers exactly once, within the limit, or never after `cancel`. A quiet question gives way when the
    /// viewer has to wait after all, and its lookup is then used for that. `giveUp` runs once, unless the clip
    /// moves again or `then` keeps it: a clip that was slow or silent for a moment can be played from its
    /// address again, one that closed, was replaced or was left standing still can not.
    func answer(after video: URL, within limit: TimeInterval = 12, slowAt: Standstill? = nil, quietly: Bool = false,
                find: @escaping Find, giveUp: @escaping @MainActor () -> Void = {},
                then: @escaping @MainActor (Pair?) -> Outcome) {
        guard deadline == nil || (quiet && !quietly) else { return }
        if source != video { cancel() }
        deadline?.cancel()
        source = video
        self.slowAt = slowAt
        self.giveUp = giveUp
        isLost = false
        quiet = quietly
        let early = lookups.last
        let lookup = Task { () -> Pair? in
            if let ready = await early?.value { return ready }
            return Task.isCancelled ? nil : await find(video)
        }
        lookups.append(lookup)
        // On the main queue, because a suspended task can resume seconds late while a launch is busy.
        let expiry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.finish(nil, then) }
        }
        deadline = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: expiry)
        Task { [weak self] in
            let pair = await lookup.value
            guard let self, self.deadline === expiry else { return }
            self.finish(pair, then)
        }
    }

    private func finish(_ pair: Pair?, _ then: @MainActor (Pair?) -> Outcome) {
        let giveUp = giveUp
        self.giveUp = nil   // the answer decides, also when it starts the next lookup
        cancel()
        if then(pair) == .over { giveUp?() }
    }

    private func endClip() {
        giveUp?()
        giveUp = nil
    }

    /// The slow clip has now failed. It cannot move again, and the open question is asked for good.
    func lose() {
        guard isAnswering else { return }
        slowAt = nil
        isLost = true
        endClip()
    }

    /// A clip that was only slow moves again, by itself or because the viewer sought. It keeps its place, and
    /// the lookup goes on in case it stops once more. Its separate sound can run on under a frozen picture, so
    /// the clock alone decides only while no picture can be seen (`drawables` is nil).
    func movedOn(to seconds: Double, drawables: UInt64?) -> Bool {
        guard isAnswering, let slowAt, abs(seconds - slowAt.seconds) >= 0.5,
              drawables == nil || drawables != slowAt.drawables ?? 0 else { return false }
        deadline?.cancel()
        deadline = nil
        self.slowAt = nil
        giveUp = nil
        return true
    }

    /// Also when the viewer leaves. A clip that was still standing then has not come back.
    func cancel() {
        endClip()
        deadline?.cancel()
        deadline = nil
        quiet = false
        slowAt = nil
        for lookup in lookups { lookup.cancel() }
        lookups = []
        source = nil
    }
}

@MainActor
final class TrailerVideoProgress<Owner: Equatable> {
    enum Action { case waiting, moving, recover, stop }

    private var owner: Owner?
    private var last: (time: Double, position: Double, count: UInt64)?
    private var baseline: (time: Double, position: Double)?
    private var picturePosition: Double?
    private var lastMovingAt: Double?
    private var reached: Double?
    private var recovered = false
    private var finished = false
    private var soundSampleAt: Double?
    private var silentSamples = 0

    /// Fed about once a second while the picture moves. A few seconds in a row are a failure, not a seek or a
    /// route change. Asks for help twice at most.
    func soundIsGone(_ missing: Bool) -> Bool {
        silentSamples = missing ? silentSamples + 1 : 0
        return silentSamples == 4 || silentSamples == 24
    }

    /// The audio sidecar can run past the last picture before an unexpected EOF.
    /// Rewind only a continuous, visible interval on this exact load and sample.
    func resumePosition(owner: Owner, at seconds: Double) -> Double {
        guard self.owner == owner, last?.position == seconds, let picturePosition,
              seconds - picturePosition >= 1 else { return seconds }
        return picturePosition
    }

    /// Where the clip was last seen moving. Kept through a cache pause, which clears the sample itself.
    func reachedPosition(owner: Owner) -> Double? { self.owner == owner ? reached : nil }

    /// A cache pause breaks the continuity of video observations without spending the recovery budget.
    func interrupted(owner: Owner) {
        if self.owner == owner {
            last = nil
            lastMovingAt = nil
        }
    }

    /// Only a rendered, advancing picture can extend a visible preview. Use the same
    /// two-second continuity allowance as observe, even if mpv stops sending events.
    func previewTimeRemaining(owner: Owner, uptime: Double) -> Double? {
        guard self.owner == owner, let lastMovingAt else { return nil }
        return max(0, lastMovingAt + 2 - uptime)
    }

    /// One sleeping task per revealed preview, independent of full-player recovery.
    /// Rendering updates the deadline without publishing state or spawning work per frame.
    func waitForPreviewStall(owner: Owner) async -> Bool {
        while !Task.isCancelled,
              let remaining = previewTimeRemaining(owner: owner, uptime: ProcessInfo.processInfo.systemUptime) {
            if remaining == 0 { return true }
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return false }
        }
        return false
    }

    /// Probe late sidecar readiness and audio-session changes without polling on every frame.
    func shouldSampleSound(at uptime: Double) -> Bool {
        if let soundSampleAt, uptime - soundSampleAt < 1 { return false }
        soundSampleAt = uptime
        return true
    }

    func observe(owner: Owner, seconds: Double, drawables: UInt64,
                 uptime: Double, active: Bool) -> Action {
        if self.owner != owner {
            self.owner = owner
            soundSampleAt = nil
            silentSamples = 0
            lastMovingAt = nil
            reached = nil
            last = nil
            recovered = false
            finished = false
        }
        guard active, !finished, seconds.isFinite, seconds >= 0, uptime.isFinite else {
            last = nil
            return .waiting
        }
        defer { last = (uptime, seconds, drawables) }
        // A pause, menu, seek or missing observation interval cannot count as frozen video.
        guard let last, let baseline, uptime > last.time, uptime - last.time <= 2,
              seconds > last.position, seconds - last.position <= 3 else {
            self.baseline = (uptime, seconds)
            picturePosition = seconds
            return .waiting
        }
        if drawables != last.count {
            self.baseline = (uptime, seconds)
            picturePosition = seconds
            lastMovingAt = uptime
            reached = seconds
            return .moving
        }
        guard uptime - baseline.time >= 6, seconds - baseline.position >= 3 else { return .waiting }
        self.baseline = (uptime, seconds)
        if recovered {
            finished = true
            return .stop
        }
        recovered = true
        return .recover
    }
}

/// A clip that is refused after its first minute goes to the YouTube app before the player opens. The words are
/// those of the log line.
enum TrailerOpening: String {
    /// Plays as any other clip.
    case whole
    /// No such app is installed. The part there is plays, and the player then closes as after a finished clip.
    case firstMinute = "first-minute"
    case handedOver = "app"
    case abandoned

    var plays: Bool { self == .whole || self == .firstMinute }

    @MainActor static func choose(stopsEarly: @MainActor () async -> Bool, openApp: @MainActor () async -> Bool,
                                  current: @MainActor () -> Bool) async -> Self {
        let isRefused = await stopsEarly()
        guard current() else { return .abandoned }
        guard isRefused else { return .whole }
        if await openApp() { return .handedOver }
        return current() ? .firstMinute : .abandoned
    }
}
