import Combine
import CryptoKit
import Foundation

// The subtitle timing coordinator (design section 7, task A5). It owns the state machine, the saved hand
// timings and the per-mount bookkeeping, and turns the machine's effects into player calls strictly in order:
// an effect starts only after the one before it has completed (design 5.3). The two player surfaces stay
// wiring: each builds one effect handler (`SubtitleTimingPlayerPort`) for its current player, hands every
// subtitle mount, community seed and viewer step to the coordinator, and reads the Timing page from it.
//
// Foundation and Combine only; the player is reached through the port, so the coordinator is tested against a
// fake player (app/Tests/SubtitleTimingCoordinatorTests.swift).

/// A player's answer to one effect that takes time: true once done as asked.
typealias SubtitleTimingDone = @MainActor @Sendable (Bool) -> Void

/// Puts one subtitle's original file on screen. With an attempt number the player also starts the automatic
/// attempt for it (libmpv mounts the raw file, reports it mounted, then aligns); with nil it never aligns. The
/// action calls `done` with false when the file could not be mounted, and may call it with true when it was.
typealias SubtitleTimingMountAction = @MainActor (_ attempt: Int?, _ done: @escaping SubtitleTimingDone) -> Void

/// Runs `fire` once after `seconds`. Injected so tests decide when time passes.
typealias SubtitleTimingTimer = @MainActor (_ seconds: Double, _ fire: @escaping @MainActor @Sendable () -> Void) -> Void

/// The player calls the coordinator makes. A surface builds one for its current player; it is the only place
/// that surface writes the player's subtitle delay.
struct SubtitleTimingPlayerPort {
    /// The player runs the automatic attempt and reports its mounted and verdict events.
    var canCheck: Bool
    /// The player may post a plain hand value to the community pool (still behind the pool's own gates).
    var postsCommunity: Bool
    /// Whether the player has a subtitle delay for a subtitle of this kind.
    var delayAvailable: @MainActor (SubtitleMountKind) -> Bool
    var cancelAttempt: @MainActor () -> Void
    /// Writes the delay to exactly 0 and reports whether the player confirmed it.
    var resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void
    var applyDelay: @MainActor (Double) -> Void
    /// Selects again a file already mounted for this subtitle in this load; false when the player has none.
    var reselect: @MainActor (SubtitleMountID) -> Bool
    var postCommunity: @MainActor (Double) -> Void

    /// No player: nothing can be shown, so nothing is written, every reset fails and nothing is posted.
    static var detached: SubtitleTimingPlayerPort {
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { _ in false }
        let cancelAttempt: @MainActor () -> Void = {}
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { done in done(false) }
        let applyDelay: @MainActor (Double) -> Void = { _ in }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { _ in false }
        let postCommunity: @MainActor (Double) -> Void = { _ in }
        return SubtitleTimingPlayerPort(canCheck: false, postsCommunity: false, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, postCommunity: postCommunity)
    }
}

/// Holds a player completion so a `@Sendable` main-actor callback can finish it.
@MainActor
final class SubtitleTimingCompletion<Value> {
    private let body: (Value) -> Void

    init(_ body: @escaping (Value) -> Void) {
        self.body = body
    }

    func run(_ value: Value) {
        body(value)
    }
}

@MainActor
final class SubtitleTimingCoordinator: ObservableObject {
    private typealias C = SubtitleTimingContract

    /// The Timing page's first status line.
    @Published private(set) var status: String
    /// The notice on screen, cleared after `NOTICE_SECONDS`; the newest replaces an older one.
    @Published private(set) var notice: SubtitleTimingNotice?
    @Published private(set) var state: SubtitleTimingState = .original(.none)

    /// A debounced hand timing is written this long after the last step (one write per burst of presses).
    static let saveDelaySeconds: Double = 1
    /// The rows this build can act on. The line tool, the ear tool and the frame rate fix arrive with their tasks.
    private static let actionableRows: Set<SubtitleTimingRow> = Set([.backToAutomatic, .removeHand, .useOriginal]
        + SubtitleTimingRow.steps)
    nonisolated private static let keyCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_.")
    nonisolated private static let languageCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")

    static let sleepingTimer: SubtitleTimingTimer = { seconds, fire in
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            fire()
        }
    }

    private let settingOn: @MainActor () -> Bool
    private let communityGate: @MainActor () -> Bool
    private let defaults: UserDefaults
    private let timer: SubtitleTimingTimer
    private var machine: SubtitleTimingMachine
    private var port = SubtitleTimingPlayerPort.detached
    private var player: ObjectIdentifier?
    private var scope: SubtitleTimingScope?
    private var profile: String?

    /// The subtitle the machine's current mount belongs to, and how to put its file on screen.
    private struct Mounting {
        let subtitleKey: String
        let url: String?
        let action: SubtitleTimingMountAction?
        let onMounted: (@MainActor () -> Void)?
        var rawOnScreen = false
    }

    private struct LiveAttempt: Equatable {
        let number: Int
        let url: String
    }

    /// One event's effects. A delay reset the player did not confirm skips the attempt that follows it in the
    /// same list; the machine then hears `delayResetFailed` once the list has run (rule 1b).
    private struct Batch {
        var effects: [SubtitleTimingEffect]
        var resetFailed = false
    }

    private enum Waiting {
        case reset(ticket: Int)
        case mount(ticket: Int, url: String?, attempt: Int?, standalone: Bool)
    }

    private struct PendingSave {
        let key: SubtitleTimingKey
        let profile: String
        let record: SubtitleTimingRecord?
    }

    private var mounting: Mounting?
    private var liveAttempt: LiveAttempt?
    private var batches: [Batch] = []
    private var waiting: Waiting?
    private var pumping = false
    private var ticket = 0
    private var noticeTicket = 0
    private var saveTicket = 0
    private var pendingSave: PendingSave?
    /// Prepared subtitle files written for the current load; removed when the next load starts.
    private var localFiles: [URL] = []

    init(settingOn: @escaping @MainActor () -> Bool = { true },
         communityGate: @escaping @MainActor () -> Bool = { true },
         defaults: UserDefaults = .standard,
         timer: @escaping SubtitleTimingTimer = SubtitleTimingCoordinator.sleepingTimer) {
        self.settingOn = settingOn
        self.communityGate = communityGate
        self.defaults = defaults
        self.timer = timer
        machine = SubtitleTimingMachine(context: SubtitleTimingContext(
            settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: false, postsCommunity: false))
        status = machine.statusText
    }

    // MARK: - Surface calls

    /// Uses `port` for the player from now on. A different player drops work in flight on the old one.
    func bind(_ port: SubtitleTimingPlayerPort, player: AnyObject?) {
        self.port = port
        let id = player.map(ObjectIdentifier.init)
        guard id != self.player else { return }
        self.player = id
        dropWorkInFlight()
        mounting?.rawOnScreen = false
        publish()
    }

    /// A new load (rule 6): late work of the previous one never lands, and the next mount starts afresh.
    /// `resetsDelay` writes the new load's delay to 0 now, as a replacement did before this coordinator.
    func didLoad(scope: SubtitleTimingScope?, profile: String?, resetsDelay: Bool) {
        flushSave()
        removeLocalFiles()
        self.scope = scope
        self.profile = profile
        mounting = nil
        send(.load, extra: resetsDelay ? [.resetDelay] : [])
    }

    /// A late identity fill: sets the scope and profile once when the load had none, changing no timing.
    func updateScope(_ scope: SubtitleTimingScope?, profile: String?) {
        if self.scope == nil { self.scope = scope }
        if self.profile == nil { self.profile = profile }
    }

    /// A subtitle was picked and its file is ready (rule 1). `url` names it in the player's events; `mount`
    /// puts it on screen; `onMounted` runs once the file is on screen (the list releases its loading row).
    func didMount(subtitleKey: String, kind: SubtitleMountKind, url: String?, eligible: Bool = true,
                  mount: SubtitleTimingMountAction?, onMounted: (@MainActor () -> Void)? = nil) {
        flushSave()
        mounting = Mounting(subtitleKey: subtitleKey, url: url, action: mount, onMounted: onMounted)
        let record = savedRecord(for: subtitleKey)
        send(.mount(SubtitleTimingMount(subtitleKey: subtitleKey, kind: kind, eligible: eligible, record: record)))
    }

    /// The player's mounted and verdict events. Events of another file or of a superseded attempt change nothing.
    func didReceive(_ event: PlayerSubtitleTimingEvent) {
        switch event {
        case .mounted(let url):
            guard case .mount(let current, let waitingURL, _, _)? = waiting, waitingURL == url else { return }
            mountFinished(true, ticket: current)
        case .verdict(let url, let verdict):
            guard let live = liveAttempt, live.url == url else { return }
            liveAttempt = nil
            send(.verdict(attempt: live.number, verdict.attemptResult))
        }
    }

    /// The community-learned shift for this release (rule 3): held while checking, ignored elsewhere.
    func communityShiftArrived(ms: Int) {
        send(.communityShift(ms: Int64(ms)))
    }

    /// A viewer step in seconds (rule 4).
    func nudge(_ delta: Double) {
        send(.step(deltaSeconds: delta))
    }

    /// "Back to automatic timing", or "Remove my timing" when the setting is off (rule 5).
    func useAutomatic() {
        send(.backToAutomatic)
    }

    /// "Use original timing" from an automatic state (rule 4).
    func useOriginal() {
        send(.useOriginal)
    }

    /// Subtitles off, or the subtitle left the screen (rule 6).
    func subtitleEnded() {
        mounting = nil
        send(.subtitleOff)
    }

    /// Writes a debounced hand timing now (teardown, backgrounding).
    func flush() {
        flushSave()
    }

    /// Writes a prepared subtitle to a private temporary file, for a player that mounts local files only. The
    /// files of a load are removed when the next load starts; the text never leaves the device.
    func makeLocalFile(_ data: Data, format: String) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vortx-subtitle-timing", isDirectory: true)
        let suffix = ["srt", "vtt", "ass"].contains(format) ? format : "srt"
        let file = directory.appendingPathComponent(UUID().uuidString + "." + suffix)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            return nil
        }
        localFiles.append(file)
        return file
    }

    private func removeLocalFiles() {
        for file in localFiles { try? FileManager.default.removeItem(at: file) }
        localFiles.removeAll()
    }

    // MARK: - Timing page

    /// The hand value the step rows show.
    var handSeconds: Double {
        if case .hand(let record) = machine.state { return record.handSeconds }
        return 0
    }

    /// The Timing page: its status lines (drawn as status rows, never as headers) and the rows this build acts
    /// on. Nothing on screen: the status line only.
    func page() -> (lines: [SubtitleTimingLine], rows: [SubtitleTimingRow]) {
        let kind = machine.activeMount?.kind
        let delay = port.delayAvailable(kind ?? .embedded)
        let external = kind?.isExternal ?? false
        let lines = machine.statusRows(delayAvailable: delay, externalActive: external)
        guard kind != nil else { return (lines, []) }
        let rows = machine.rows(settingOn: settingOn(), delayAvailable: delay, externalActive: external)
            .filter { Self.actionableRows.contains($0) }
        return (lines, rows)
    }

    /// The detail a row shows: the current hand value on the step rows.
    func detail(for row: SubtitleTimingRow) -> String {
        guard row.stepSeconds != nil else { return row.copy.detail ?? "" }
        return String(format: "%+.1fs", handSeconds)
    }

    func perform(_ row: SubtitleTimingRow) {
        switch row {
        case .backToAutomatic, .removeHand: useAutomatic()
        case .useOriginal: useOriginal()
        default:
            if let step = row.stepSeconds { nudge(step) }
        }
    }

    // MARK: - Subtitle keys (design 5.9)

    /// An add-on file: a hash of its URL. The raw URL is never stored.
    nonisolated static func addonKey(url: String) -> String {
        C.SUBTITLE_KEY_ADDON_PREFIX + digest(url)
    }

    /// A community file: its pool id, or a hash of it when the id is not a plain identifier.
    nonisolated static func poolKey(id: String) -> String {
        let plain = !id.isEmpty && id.utf8.count <= 64 && id.unicodeScalars.allSatisfy { keyCharacters.contains($0) }
        return C.SUBTITLE_KEY_POOL_PREFIX + (plain ? id : digest(id))
    }

    /// An embedded track: its language and a hash of its title.
    nonisolated static func embeddedKey(language: String, title: String) -> String {
        let scalars = language.lowercased().unicodeScalars.filter { languageCharacters.contains($0) }.prefix(16)
        let code = String(String.UnicodeScalarView(scalars))
        return C.SUBTITLE_KEY_EMBEDDED_PREFIX + (code.isEmpty ? "und" : code) + ":" + digest(title)
    }

    nonisolated private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Events to effects

    private func send(_ event: SubtitleTimingEvent, extra: [SubtitleTimingEffect] = []) {
        refreshContext(for: event)
        let effects = machine.apply(event) + extra
        switch event {
        case .load, .mount, .subtitleOff: supersede()
        default: break
        }
        if !effects.isEmpty { batches.append(Batch(effects: effects)) }
        pump()
        publish()
    }

    /// An event the coordinator raises itself while effects run; its effects run next.
    private func followUp(_ event: SubtitleTimingEvent) {
        refreshContext(for: event)
        let effects = machine.apply(event)
        if !effects.isEmpty { batches.insert(Batch(effects: effects), at: 0) }
    }

    private func refreshContext(for event: SubtitleTimingEvent) {
        let kind: SubtitleMountKind
        if case .mount(let mount) = event { kind = mount.kind } else { kind = machine.activeMount?.kind ?? .embedded }
        machine.context = SubtitleTimingContext(settingOn: settingOn(), communityGate: communityGate(),
                                                playerCanCheck: port.canCheck, delayAvailable: port.delayAvailable(kind),
                                                postsCommunity: port.postsCommunity)
    }

    /// Rule 6: the previous subtitle's work that has not run is dropped. Saved timings and posts already
    /// decided are kept and run first.
    private func supersede() {
        let kept = batches.flatMap(\.effects).filter {
            switch $0 {
            case .save, .forget, .postCommunity: true
            default: false
            }
        }
        dropWorkInFlight()
        if !kept.isEmpty { batches = [Batch(effects: kept)] }
    }

    private func dropWorkInFlight() {
        batches.removeAll()
        waiting = nil
        ticket &+= 1
        liveAttempt = nil
    }

    private func nextTicket() -> Int {
        ticket &+= 1
        return ticket
    }

    /// Runs effects in order until one has to wait for the player.
    private func pump() {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while waiting == nil, !batches.isEmpty {
            guard !batches[0].effects.isEmpty else {
                let finished = batches.removeFirst()
                if finished.resetFailed { followUp(.delayResetFailed) }
                continue
            }
            run(batches[0].effects.removeFirst())
        }
        publish()
    }

    private func run(_ effect: SubtitleTimingEffect) {
        switch effect {
        case .cancelAttempt:
            liveAttempt = nil
            port.cancelAttempt()
        case .resetDelay:
            let current = nextTicket()
            waiting = .reset(ticket: current)
            port.resetDelay { [weak self] confirmed in self?.resetFinished(confirmed, ticket: current) }
        case .applyDelay(let seconds):
            port.applyDelay(seconds)
        case .mountRaw(let subtitleKey):
            mountRaw(subtitleKey)
        case .mountPrepared:
            // Prepared mounts (engine corrected, frame rate) arrive with task A6; until then the following delay
            // write is shown on the original file, as before this wave.
            break
        case .reselect(let id):
            _ = port.reselect(id)
        case .startAttempt(let subtitleKey, let attempt):
            guard batches.first?.resetFailed != true else { return }
            guard let current = mounting, current.subtitleKey == subtitleKey, let action = current.action else { return }
            launch(action, url: current.url, attempt: attempt, standalone: true)
        case .showNotice(let line):
            show(line)
        case .save(let subtitleKey, let record):
            save(record, subtitleKey: subtitleKey)
        case .forget(let subtitleKey):
            save(nil, subtitleKey: subtitleKey)
            flushSave()
        case .postCommunity(let seconds):
            port.postCommunity(seconds)
        }
    }

    /// Mounts the original file once per mount. An attempt that follows in the same list rides on the mount
    /// (the player mounts, reports, then aligns), unless the delay reset before it was not confirmed.
    private func mountRaw(_ subtitleKey: String) {
        guard let current = mounting, current.subtitleKey == subtitleKey, !current.rawOnScreen,
              let action = current.action else { return }
        var attempt: Int?
        if case .startAttempt(let key, let number)? = batches.first?.effects.first, key == subtitleKey {
            batches[0].effects.removeFirst()
            if !batches[0].resetFailed { attempt = number }
        }
        launch(action, url: current.url, attempt: attempt, standalone: false)
    }

    private func launch(_ action: SubtitleTimingMountAction, url: String?, attempt: Int?, standalone: Bool) {
        let current = nextTicket()
        waiting = .mount(ticket: current, url: url, attempt: attempt, standalone: standalone)
        if let attempt, let url {
            liveAttempt = LiveAttempt(number: attempt, url: url)
            timer(C.ATTEMPT_BUDGET_S) { [weak self] in self?.budgetExpired(attempt) }
        }
        action(attempt) { [weak self] mounted in self?.mountFinished(mounted, ticket: current) }
    }

    private func resetFinished(_ confirmed: Bool, ticket finished: Int) {
        guard case .reset(let current)? = waiting, current == finished else { return }
        waiting = nil
        if !confirmed, !batches.isEmpty { batches[0].resetFailed = true }
        pump()
    }

    private func mountFinished(_ mounted: Bool, ticket finished: Int) {
        guard case .mount(let current, _, let attempt, let standalone)? = waiting, current == finished else { return }
        waiting = nil
        if mounted {
            mounting?.rawOnScreen = true
            mounting?.onMounted?()
        } else if standalone, let attempt {
            // The original file is still on screen; the attempt itself never ran.
            if liveAttempt?.number == attempt { liveAttempt = nil }
            followUp(.verdict(attempt: attempt, .engineUnavailable))
        } else {
            // The file never reached the screen, so nothing else of this mount applies.
            liveAttempt = nil
            if !batches.isEmpty { batches[0] = Batch(effects: []) }
            mounting = nil
            followUp(.subtitleOff)
        }
        pump()
    }

    /// `ATTEMPT_BUDGET_S` from mount to verdict, on every player (design 5.7): an expired attempt is cancelled
    /// and counts as no reference.
    private func budgetExpired(_ attempt: Int) {
        guard liveAttempt?.number == attempt, machine.state == .checking else { return }
        liveAttempt = nil
        port.cancelAttempt()
        if case .mount(_, _, let waitingAttempt, _)? = waiting, waitingAttempt == attempt { waiting = nil }
        send(.verdict(attempt: attempt, .noReference))
    }

    private func show(_ line: SubtitleTimingNotice) {
        notice = line
        noticeTicket &+= 1
        let current = noticeTicket
        timer(C.NOTICE_SECONDS) { [weak self] in
            guard let self, self.noticeTicket == current else { return }
            self.notice = nil
        }
    }

    private func publish() {
        if state != machine.state { state = machine.state }
        let line = page().lines.first?.text ?? machine.statusText
        if status != line { status = line }
    }

    // MARK: - Saved hand timings

    private func savedRecord(for subtitleKey: String) -> SubtitleTimingRecord? {
        guard let scope, let profile, let key = SubtitleTimingKey(scope: scope, subtitleKey: subtitleKey) else { return nil }
        return SubtitleTimingMemory.record(for: key, profile: profile, defaults: defaults)
            ?? SubtitleTimingMemory.adoptLegacy(scope: scope, into: key, profile: profile, defaults: defaults)
    }

    private func save(_ record: SubtitleTimingRecord?, subtitleKey: String) {
        guard let scope, let profile, let key = SubtitleTimingKey(scope: scope, subtitleKey: subtitleKey) else { return }
        if let pending = pendingSave, pending.key != key || pending.profile != profile { flushSave() }
        pendingSave = PendingSave(key: key, profile: profile, record: record)
        saveTicket &+= 1
        let current = saveTicket
        timer(Self.saveDelaySeconds) { [weak self] in
            guard let self, self.saveTicket == current else { return }
            self.flushSave()
        }
    }

    private func flushSave() {
        guard let pending = pendingSave else { return }
        pendingSave = nil
        SubtitleTimingMemory.save(pending.record, for: pending.key, profile: pending.profile, defaults: defaults)
    }
}
