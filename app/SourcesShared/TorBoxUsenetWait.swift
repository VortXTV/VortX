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
        /// How long a wait rides out failed looks (no connection, a busy or failing TorBox) before it stops looking.
        let offlineGrace: Duration

        init(early: Duration, earlyCount: Int, later: Duration, offlineGrace: Duration = .seconds(60)) {
            self.early = early
            self.earlyCount = earlyCount
            self.later = later
            self.offlineGrace = offlineGrace
        }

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
        /// The wait ended without a verdict from TorBox: it was never asked, the connection failed before TorBox
        /// held a job, the account changed, or the play was cancelled. A screen forgets a wait still showing.
        case ended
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

/// Live TorBox usenet waits for the detail screens, by account and release. A source row shows the progress while
/// the viewer waits, then the wait's final word: ready to play, still preparing, stopped or failed. A final word
/// stays until the row plays or clears it, so a viewer who comes back to the page still sees it. Back stops the
/// looks, so a job that finishes after Back is not announced here; selecting the source again finds it ready on
/// TorBox and plays at once. Each wait belongs to the account that began it (`currentOwner()` in DebridKeys): no
/// other account sees it, and a wait under another account, a sign-out or a TorBox key change forgets the rest.
/// Process memory only: never persisted, synced or logged.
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

    @Published private var statuses: [String: Status] = [:]
    private var owners: [String: String] = [:]
    private var tokens: [String: TorBoxUsenetWaitToken] = [:]
    private var applied: [ObjectIdentifier: Int] = [:]
    // A resolver can end its row before the page has accepted its answer. Keep that ticket cancellable through
    // resume lookup, including a key change or replacement by a tap on another page.
    private var starting = Set<String>()

    init() {}

    /// The release's status for `owner`, nil when that account has no wait for it.
    func status(_ key: String, owner: String) -> Status? {
        owners[key] == owner ? statuses[key] : nil
    }

    func isWaiting(_ key: String, owner: String) -> Bool {
        if case .waiting = status(key, owner: owner) { return true }
        return false
    }

    /// Every release `owner` has a row for, so a page can announce each new stage.
    func statuses(owner: String) -> [String: Status] {
        statuses.filter { owners[$0.key] == owner }
    }

    /// True while `token` is the wait the board holds for `key`: a replaced or forgotten wait is not.
    func holds(_ key: String, token: TorBoxUsenetWaitToken) -> Bool { tokens[key] === token }

    /// Starts waiting for one release on `owner`'s behalf and returns the wait to hand to the resolver. A wait
    /// already running for the same release is replaced: one wait per release on this device. One account uses a
    /// device at a time, so a wait under another account forgets the earlier account's waits.
    func begin(_ key: String, owner: String, limit: Duration = TorBoxUsenetWait.standardLimit,
               schedule: TorBoxUsenetWait.Schedule = .standard, forPlayback: Bool = false) -> TorBoxUsenetWait {
        owners.filter { $0.value != owner }.keys.forEach(forget)
        forget(key)
        let token = TorBoxUsenetWaitToken()
        tokens[key] = token
        owners[key] = owner
        if forPlayback { starting.insert(key) }
        statuses[key] = .waiting(nil)
        let order = UpdateOrder()
        return TorBoxUsenetWait(token: token, limit: limit, schedule: schedule) { [weak self] update in
            guard let sequence = order.next(for: update) else { return }
            Task { @MainActor [weak self] in self?.apply(update, key: key, token: token, sequence: sequence) }
        }
    }

    /// Back or Stop can still cancel a pending play after the row settles. Keep a Ready offer and the TorBox job.
    func stop(_ key: String, owner: String) {
        guard owners[key] == owner, let token = tokens[key] else { return }
        let waiting = isWaiting(key, owner: owner)
        guard waiting || starting.contains(key) else { return }
        token.stop()
        if waiting { statuses[key] = .stopped }
    }

    /// Release the page's claim without cancelling a successful answer. A final offer stays unless it played.
    func settle(_ key: String, token: TorBoxUsenetWaitToken, played: Bool) {
        guard holds(key, token: token) else { return }
        starting.remove(key)
        if played || statuses[key] == nil { remove(key) }
    }

    /// Forget a release once it played or the viewer dismissed its offer. A running wait is stopped first.
    func clear(_ key: String, owner: String) {
        guard owners[key] == owner else { return }
        forget(key)
    }

    /// Sign-out, an account switch or a TorBox key change: stop and forget every wait.
    func clearAll() {
        Set(owners.keys).union(tokens.keys).forEach(forget)
    }

    /// Applies one update from the current, unstopped wait for `key`, in the order the wait sent them. Only a
    /// waiting row moves on: a final word stays, and a wait that ended without one is forgotten.
    func apply(_ update: TorBoxUsenetWait.Update, key: String, token: TorBoxUsenetWaitToken, sequence: Int) {
        guard tokens[key] === token, !token.isStopped,
              sequence > applied[ObjectIdentifier(token), default: 0] else { return }
        applied[ObjectIdentifier(token)] = sequence
        guard case .waiting = statuses[key] else { return }
        switch update {
        case .progress(let progress): statuses[key] = .waiting(progress)
        case .ready: statuses[key] = .ready
        case .stillPreparing(let progress): statuses[key] = .stillPreparing(progress)
        case .failed: statuses[key] = .failed
        case .ended:
            // A successful own-provider answer ends the TorBox row without a TorBox verdict.
            if starting.contains(key) { statuses[key] = nil } else { remove(key) }
        }
    }

    private func forget(_ key: String) {
        let token = tokens[key]
        remove(key)
        token?.stop()
    }

    private func remove(_ key: String) {
        starting.remove(key)
        if let token = tokens.removeValue(forKey: key) {
            applied[ObjectIdentifier(token)] = nil
        }
        owners[key] = nil
        statuses[key] = nil
    }

    /// Numbers a wait's updates as it sends them, so a late hop to the main actor cannot undo a newer one. An end
    /// after the wait's final word adds nothing and is dropped here, so it can never overtake that word.
    private final class UpdateOrder: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        private var settled = false
        func next(for update: TorBoxUsenetWait.Update) -> Int? {
            lock.withLock {
                switch update {
                case .progress: break
                case .ended: if settled { return nil }; settled = true
                case .ready, .stillPreparing, .failed: settled = true
                }
                last += 1
                return last
            }
        }
    }
}
