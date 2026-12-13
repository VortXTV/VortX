import Combine
import CryptoKit
import Foundation

// MARK: - TorBox usenet wait

/// One look at a TorBox usenet job while a viewer waits for it: what TorBox is doing, how far along it is and how
/// long TorBox expects it to take. Values TorBox leaves out stay nil, so a screen shows only what is known.
struct TorBoxUsenetProgress: Sendable, Equatable {
    enum Stage: String, Sendable, Equatable {
        /// Waiting for a TorBox slot, fetching the NZB, or paused.
        case queued
        case downloading
        /// Verifying, repairing, extracting or listing the files.
        case finishing
        case ready
        case failed
    }

    /// A week: TorBox reports a huge ETA when it cannot tell, which no screen should show.
    static let longestUsefulETA = 7 * 24 * 60 * 60

    let stage: Stage
    /// From 0 to 1, when TorBox reports it.
    let fraction: Double?
    /// Seconds TorBox expects the job to take, when it gives a usable value.
    let secondsRemaining: Int?

    var percent: Int? { fraction.map { Int(($0 * 100).rounded(.down)) } }

    init(stage: Stage, fraction: Double?, secondsRemaining: Int?) {
        self.stage = stage
        self.fraction = fraction.flatMap { $0.isFinite ? Swift.min(1, Swift.max(0, $0)) : nil }
        self.secondsRemaining = secondsRemaining.flatMap { (1...Self.longestUsefulETA).contains($0) ? $0 : nil }
    }

    /// Reads TorBox's `download_state`, `progress` (0 to 1) and `eta` (seconds). `ready` is the resolver's own
    /// verdict: finished, present and with files listed.
    static func observe(state: String?, progress: Double?, eta: Double?, ready: Bool) -> TorBoxUsenetProgress {
        if ready { return TorBoxUsenetProgress(stage: .ready, fraction: 1, secondsRemaining: nil) }
        let seconds = eta.flatMap { $0.isFinite && abs($0) < Double(Int32.max) ? Int($0.rounded()) : nil }
        return TorBoxUsenetProgress(stage: stage(state, progress: progress), fraction: progress, secondsRemaining: seconds)
    }

    /// True for the states TorBox never leaves: every `failed (<reason>)`, missing articles, and a removed job.
    static func isTerminalFailure(_ state: String?) -> Bool {
        guard let state = normalized(state) else { return false }
        return state.hasPrefix("failed") || ["error", "cancelled", "missing", "reported missing", "expired"].contains(state)
    }

    private static func stage(_ state: String?, progress: Double?) -> Stage {
        if isTerminalFailure(state) { return .failed }
        switch normalized(state) {
        case "queued", "fetching", "paused", "pending", "metadl", "checkingresumedata": return .queued
        case "downloading": return .downloading
        case "verifying", "repairing", "extracting", "processing", "uploading", "moving", "completed", "cached":
            return .finishing
        default:
            return (progress ?? 0) > 0 ? .downloading : .queued
        }
    }

    private static func normalized(_ state: String?) -> String? {
        let value = state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return value.isEmpty ? nil : value
    }
}

/// Back on the detail page: stops one viewer's wait without touching the TorBox job, which keeps downloading in
/// the account so the next play of the same release continues it.
final class TorBoxUsenetWaitToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    init() {}

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let pending: [@Sendable () -> Void] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            defer { handlers.removeAll() }
            return Array(handlers.values)
        }
        pending.forEach { $0() }
    }

    /// Runs `handler` once when the wait is stopped, at once when it already is. The returned id removes it.
    @discardableResult
    func onStop(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        let runNow: Bool = lock.withLock {
            if stopped { return true }
            handlers[id] = handler
            return false
        }
        if runNow { handler(); return nil }
        return id
    }

    func removeHandler(_ id: UUID?) {
        guard let id else { return }
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }
}

/// How a play waits for an uncached TorBox NZB instead of giving up after half a minute. Unattended picks never
/// pass one, so automatic play, next episode and recovery keep their short bounded check.
struct TorBoxUsenetWait: Sendable {
    /// The owner's choice: wait up to ten minutes. TorBox keeps the job after that.
    static let standardLimit: Duration = .seconds(600)

    /// Back while waiting, once TorBox holds the job. No host, link or account detail, like every NZB message.
    static let stoppedMessage =
        "Stopped waiting. TorBox carries on preparing this NZB in your account, so select this source again later to play it."
    /// Back before TorBox held a job (the viewer's own providers were still trying, or nothing was sent yet), so
    /// nothing carries on.
    static let stoppedBeforeJobMessage = "Stopped waiting."
    /// The wait limit passed.
    static let stillPreparingMessage =
        "TorBox is still preparing this NZB. It carries on in your account, so select this source again later to play it without starting over."

    /// Quick looks first, so a job that is nearly done plays at once, then TorBox's own update pace (it refreshes
    /// live usenet jobs every five seconds).
    struct Schedule: Sendable, Equatable {
        let early: Duration
        let earlyCount: Int
        let later: Duration

        static let standard = Schedule(early: .seconds(3), earlyCount: 10, later: .seconds(5))

        /// The pause before the next look, after `observations` looks.
        func pause(after observations: Int) -> Duration {
            observations < max(1, earlyCount) ? early : later
        }
    }

    enum Update: Sendable, Equatable {
        /// What TorBox reported on its latest look.
        case progress(TorBoxUsenetProgress)
        /// The ready callback: the play link is ready, once per wait.
        case ready
        /// The limit passed. TorBox keeps going; the last progress is attached when there was one.
        case stillPreparing(TorBoxUsenetProgress?)
        /// TorBox could not finish the download.
        case failed
    }

    let token: TorBoxUsenetWaitToken
    let limit: Duration
    let schedule: Schedule
    let onUpdate: @Sendable (Update) -> Void

    init(token: TorBoxUsenetWaitToken = TorBoxUsenetWaitToken(), limit: Duration = Self.standardLimit,
         schedule: Schedule = .standard, onUpdate: @escaping @Sendable (Update) -> Void) {
        self.token = token
        self.limit = limit
        self.schedule = schedule
        self.onUpdate = onUpdate
    }

    /// The release a wait belongs to: the NZB's own hash when the source carried one, else the md5 of its link
    /// (TorBox's usenet key). The same key as the resolver's job ledger.
    static func key(nzbURL: String, knownHash: String?) -> String {
        if let knownHash { return knownHash.lowercased() }
        return Insecure.MD5.hash(data: Data(nzbURL.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Live TorBox usenet waits for the detail screens, by release. A source row shows the progress, and offers to
/// play once the job is ready, even after the viewer left the page and came back. Process memory only: never
/// persisted, synced or logged.
@MainActor final class TorBoxUsenetWaitBoard: ObservableObject {
    static let shared = TorBoxUsenetWaitBoard()

    enum Status: Sendable, Equatable {
        /// Waiting, with TorBox's latest progress once it has reported.
        case waiting(TorBoxUsenetProgress?)
        /// Ready: offer "Ready, play now".
        case ready
        /// The wait limit passed; TorBox keeps going.
        case stillPreparing(TorBoxUsenetProgress?)
        /// The viewer stopped waiting; TorBox keeps going.
        case stopped
        /// TorBox could not finish the download.
        case failed
    }

    @Published private(set) var statuses: [String: Status] = [:]
    private var tokens: [String: TorBoxUsenetWaitToken] = [:]
    private var applied: [ObjectIdentifier: Int] = [:]

    init() {}

    func status(_ key: String) -> Status? { statuses[key] }

    func isWaiting(_ key: String) -> Bool {
        if case .waiting = statuses[key] { return true }
        return false
    }

    /// Starts waiting for one release and returns the wait to hand to the resolver. A wait already running for the
    /// same release is replaced: one wait per release on this device.
    func begin(_ key: String, limit: Duration = TorBoxUsenetWait.standardLimit,
               schedule: TorBoxUsenetWait.Schedule = .standard) -> TorBoxUsenetWait {
        if let earlier = tokens[key] {
            applied[ObjectIdentifier(earlier)] = nil
            earlier.stop()
        }
        let token = TorBoxUsenetWaitToken()
        tokens[key] = token
        statuses[key] = .waiting(nil)
        let order = UpdateOrder()
        return TorBoxUsenetWait(token: token, limit: limit, schedule: schedule) { [weak self] update in
            let sequence = order.next()
            Task { @MainActor [weak self] in self?.apply(update, key: key, token: token, sequence: sequence) }
        }
    }

    /// Back: stop waiting for this release. TorBox keeps the job.
    func stop(_ key: String) {
        guard let token = tokens[key] else { return }
        token.stop()
        statuses[key] = .stopped
    }

    /// Forget a release once it played or the viewer dismissed its offer. A running wait is stopped first.
    func clear(_ key: String) {
        if let token = tokens.removeValue(forKey: key) {
            applied[ObjectIdentifier(token)] = nil
            token.stop()
        }
        statuses[key] = nil
    }

    /// Applies one update from the current, unstopped wait for `key`, in the order the wait sent them.
    func apply(_ update: TorBoxUsenetWait.Update, key: String, token: TorBoxUsenetWaitToken, sequence: Int) {
        guard tokens[key] === token, !token.isStopped,
              sequence > applied[ObjectIdentifier(token), default: 0] else { return }
        applied[ObjectIdentifier(token)] = sequence
        switch update {
        case .progress(let progress): statuses[key] = .waiting(progress)
        case .ready: statuses[key] = .ready
        case .stillPreparing(let progress): statuses[key] = .stillPreparing(progress)
        case .failed: statuses[key] = .failed
        }
    }

    /// Numbers a wait's updates as it sends them, so a late hop to the main actor cannot undo a newer one.
    private final class UpdateOrder: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        func next() -> Int { lock.withLock { last += 1; return last } }
    }
}
