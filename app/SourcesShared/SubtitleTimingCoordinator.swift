import Combine
import CryptoKit
import Foundation

// The subtitle timing coordinator (design section 7, tasks A5 and A6). It owns the state machine, the saved
// hand timings, the mount ledger and the per-mount bookkeeping, and turns the machine's effects into player
// calls strictly in order: an effect starts only after the one before it has completed (design 5.3). Prepared
// timing files (the engine's corrected file, the frame rate fix) are written off the main actor and mounted
// through the ledger, one file per subtitle and base per load (design 5.7). The two player surfaces stay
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

/// The player's answer to a prepared mount: the mounted track id, or nil when it refused the file.
typealias SubtitleTimingTrackDone = @MainActor @Sendable (Int?) -> Void

/// Mounts and selects a prepared timing file of the current pick (its engine corrected file or a frame rate
/// fix) as `id`, never aligning it. The surface keeps the pick's own fences; a refusal answers nil.
typealias SubtitleTimingPreparedMountAction = @MainActor (_ file: URL, _ id: SubtitleMountID,
                                                          _ done: @escaping SubtitleTimingTrackDone) -> Void

/// The current pick's cues, read from its own file, for the frame rate fix. Runs off the main actor; nil when
/// the file cannot be read or the pick no longer owns its bytes.
typealias SubtitleTimingCueSource = @Sendable () -> [SubtitleTimedCue]?

/// A prepared timing file written for the current load.
struct SubtitleTimingPreparedFile: Sendable {
    let url: URL
    let bytes: Int
}

/// Runs `work` off the main actor and hands its result back on it. Injected so tests decide when work runs.
typealias SubtitleTimingWorker = @MainActor (_ work: @escaping @Sendable () -> SubtitleTimingPreparedFile?,
                                             _ done: @escaping @MainActor @Sendable (SubtitleTimingPreparedFile?) -> Void) -> Void

/// One row of the frame rate list under R_RATIO: Off or one ratio.
struct SubtitleTimingRatioChoice: Hashable, Sendable {
    let ratio: SubtitleFrameRatio?
    let label: String
    let selected: Bool

    /// A stable row id: R_RATIO_OFF, or R_RATIO and the ratio.
    var id: String {
        guard let ratio else { return SubtitleTimingContract.R_RATIO_OFF.id }
        return SubtitleTimingContract.R_RATIO.id + "." + ratio.rawValue
    }
}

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
    /// The automatic path's raw file of `url` is on screen: the player keeps its track as `id` (the pick's
    /// original) so a later return from a prepared file selects it again.
    var adoptOriginal: @MainActor (_ url: String, _ id: SubtitleMountID) -> Void
    var postCommunity: @MainActor (Double) -> Void

    /// No player: nothing can be shown, so nothing is written, every reset fails and nothing is posted.
    static var detached: SubtitleTimingPlayerPort {
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { _ in false }
        let cancelAttempt: @MainActor () -> Void = {}
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { done in done(false) }
        let applyDelay: @MainActor (Double) -> Void = { _ in }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { _ in false }
        let adoptOriginal: @MainActor (String, SubtitleMountID) -> Void = { _, _ in }
        let postCommunity: @MainActor (Double) -> Void = { _ in }
        return SubtitleTimingPlayerPort(canCheck: false, postsCommunity: false, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, adoptOriginal: adoptOriginal, postCommunity: postCommunity)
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
    /// The rows this build can act on. The line tool and the ear tool arrive with their tasks; the frame rate
    /// fix needs a player that mounts prepared files.
    private static let actionableRows: Set<SubtitleTimingRow> = Set([.backToAutomatic, .removeHand, .useOriginal,
                                                                     .ratio] + SubtitleTimingRow.steps)
    nonisolated private static let keyCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_.")
    nonisolated private static let languageCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")

    static let sleepingTimer: SubtitleTimingTimer = { seconds, fire in
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            fire()
        }
    }

    /// Parsing, retiming and writing a prepared file never run on the main actor (design 5.7).
    static let detachedWorker: SubtitleTimingWorker = { work, done in
        Task.detached(priority: .userInitiated) {
            let file = work()
            await MainActor.run { done(file) }
        }
    }

    private let settingOn: @MainActor () -> Bool
    private let communityGate: @MainActor () -> Bool
    private let defaults: UserDefaults
    private let timer: SubtitleTimingTimer
    private let worker: SubtitleTimingWorker
    private let emptyLedger: SubtitleMountLedger
    private var machine: SubtitleTimingMachine
    private var port = SubtitleTimingPlayerPort.detached
    private var player: ObjectIdentifier?
    private var scope: SubtitleTimingScope?
    private var profile: String?

    /// The subtitle the machine's current mount belongs to, how to put its file and its prepared timing files
    /// on screen, and the engine's corrected file for it once a verdict brought one.
    private struct Mounting {
        let subtitleKey: String
        let url: String?
        let action: SubtitleTimingMountAction?
        let onMounted: (@MainActor () -> Void)?
        let prepare: SubtitleTimingPreparedMountAction?
        let cues: SubtitleTimingCueSource?
        var rawOnScreen = false
        var correctedFile: Data?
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
        /// The machine before a viewer change, put back when the change's prepared file cannot be shown.
        var undo: SubtitleTimingMachine?
        /// The pick of a mount event, offered again without prepared files when its saved ratio cannot be shown.
        var restoring: SubtitleTimingMount?
    }

    private enum Waiting {
        case reset(ticket: Int)
        case mount(ticket: Int, url: String?, attempt: Int?, standalone: Bool)
        case prepared(ticket: Int)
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
    /// One mounted prepared file per (subtitle, base) in this load (design 5.7).
    private var ledger: SubtitleMountLedger
    /// N_SUB_LIMIT is said once per load.
    private var limitShown = false
    /// The frame rate list under R_RATIO is open.
    private var ratioListOpen = false
    /// Advances with every load and player, so a track mounted for an older one is never recorded.
    private var loadGeneration = 0

    init(settingOn: @escaping @MainActor () -> Bool = { true },
         communityGate: @escaping @MainActor () -> Bool = { true },
         defaults: UserDefaults = .standard,
         timer: @escaping SubtitleTimingTimer = SubtitleTimingCoordinator.sleepingTimer,
         worker: @escaping SubtitleTimingWorker = SubtitleTimingCoordinator.detachedWorker,
         ledger: SubtitleMountLedger = SubtitleMountLedger()) {
        self.settingOn = settingOn
        self.communityGate = communityGate
        self.defaults = defaults
        self.timer = timer
        self.worker = worker
        self.emptyLedger = ledger
        self.ledger = ledger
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
        startLedger()
        mounting?.rawOnScreen = false
        publish()
    }

    /// A new load (rule 6): late work of the previous one never lands, and the next mount starts afresh.
    /// `resetsDelay` writes the new load's delay to 0 now, as a replacement did before this coordinator.
    func didLoad(scope: SubtitleTimingScope?, profile: String?, resetsDelay: Bool) {
        flushSave()
        removeLocalFiles()
        startLedger()
        limitShown = false
        self.scope = scope
        self.profile = profile
        mounting = nil
        ratioListOpen = false
        send(.load, extra: resetsDelay ? [.resetDelay] : [])
    }

    /// The player releases its files only at teardown, so the ledger lives as long as one load on one player.
    private func startLedger() {
        ledger = emptyLedger
        loadGeneration &+= 1
    }

    /// A late identity fill: sets the scope and profile once when the load had none, changing no timing.
    func updateScope(_ scope: SubtitleTimingScope?, profile: String?) {
        if self.scope == nil { self.scope = scope }
        if self.profile == nil { self.profile = profile }
    }

    /// A subtitle was picked and its file is ready (rule 1). `url` names it in the player's events; `mount`
    /// puts it on screen; `onMounted` runs once the file is on screen (the list releases its loading row).
    /// `prepare` mounts its prepared timing files and `cues` reads its cues for the frame rate fix; without
    /// both the fix is not offered and a saved one cannot be restored.
    func didMount(subtitleKey: String, kind: SubtitleMountKind, url: String?, eligible: Bool = true,
                  mount: SubtitleTimingMountAction?, onMounted: (@MainActor () -> Void)? = nil,
                  prepare: SubtitleTimingPreparedMountAction? = nil, cues: SubtitleTimingCueSource? = nil) {
        flushSave()
        ratioListOpen = false
        mounting = Mounting(subtitleKey: subtitleKey, url: url, action: mount, onMounted: onMounted,
                            prepare: prepare, cues: cues)
        let record = savedRecord(for: subtitleKey)
        var timingMount = SubtitleTimingMount(subtitleKey: subtitleKey, kind: kind, eligible: eligible, record: record)
        timingMount.preparesFiles = prepare != nil && cues != nil
        send(.mount(timingMount))
    }

    /// The player's mounted and verdict events. Events of another file or of a superseded attempt change nothing.
    func didReceive(_ event: PlayerSubtitleTimingEvent) {
        switch event {
        case .mounted(let url):
            if let current = mounting, current.url == url {
                port.adoptOriginal(url, SubtitleMountID(subtitleKey: current.subtitleKey, base: .original))
            }
            guard case .mount(let current, let waitingURL, _, _)? = waiting, waitingURL == url else { return }
            mountFinished(true, ticket: current)
        case .verdict(let url, let verdict):
            guard let live = liveAttempt, live.url == url else { return }
            liveAttempt = nil
            // The engine's corrected file is what a later hand change on a correction it cannot fold mounts.
            if case .corrected(_, let file, _) = verdict, mounting?.url == url { mounting?.correctedFile = file }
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
        ratioListOpen = false
        send(.subtitleOff)
    }

    /// A choice from the frame rate list: a ratio, or nil for Off (rule 4). The list closes.
    func chooseRatio(_ ratio: SubtitleFrameRatio?) {
        ratioListOpen = false
        send(.chooseRatio(ratio))
    }

    /// Writes a debounced hand timing now (teardown, backgrounding).
    func flush() {
        flushSave()
    }

    /// Writes a prepared subtitle to a private temporary file, for a player that mounts local files only. The
    /// files of a load are removed when the next load starts; the text never leaves the device.
    func makeLocalFile(_ data: Data, format: String) -> URL? {
        guard let file = Self.writeLocalFile(data, format: format) else { return nil }
        localFiles.append(file)
        return file
    }

    nonisolated private static func writeLocalFile(_ data: Data, format: String) -> URL? {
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
        return file
    }

    nonisolated private static func writePreparedFile(_ data: Data) -> SubtitleTimingPreparedFile? {
        guard !data.isEmpty, let url = writeLocalFile(data, format: "srt") else { return nil }
        return SubtitleTimingPreparedFile(url: url, bytes: data.count)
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
        let prepares = machine.activeMount?.preparesFiles ?? false
        let rows = machine.rows(settingOn: settingOn(), delayAvailable: delay, externalActive: external)
            .filter { Self.actionableRows.contains($0) && ($0 != .ratio || prepares) }
        return (lines, rows)
    }

    /// The frame rate list under R_RATIO while it is open: Off, then the six ratios, the active one selected.
    func ratioChoices() -> [SubtitleTimingRatioChoice] {
        guard ratioListOpen, page().rows.contains(.ratio) else { return [] }
        var active: SubtitleFrameRatio?
        if case .hand(let record) = machine.state, record.baseKind == .ratio { active = record.ratio }
        let off = SubtitleTimingRatioChoice(ratio: nil, label: C.R_RATIO_OFF.text, selected: active == nil)
        return [off] + SubtitleFrameRatio.allCases.map {
            SubtitleTimingRatioChoice(ratio: $0, label: $0.label, selected: $0 == active)
        }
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
        case .ratio: ratioListOpen.toggle()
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
        let before = machine
        let effects = machine.apply(event) + extra
        switch event {
        case .load, .mount, .subtitleOff: supersede()
        default: break
        }
        if !effects.isEmpty {
            var batch = Batch(effects: effects)
            switch event {
            case .step, .toolDelta, .chooseRatio: batch.undo = before
            case .mount(let mount): batch.restoring = mount
            default: break
            }
            batches.append(batch)
        }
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
        case .mountPrepared(let subtitleKey, let base):
            mountPrepared(subtitleKey, base: base)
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

    /// Puts a prepared timing file of the current pick on screen through the ledger (design 5.7): a file
    /// already mounted in this load is selected again, a new one is written off the main actor and then
    /// mounted. The pick's own file goes first, once, so its mount runs the pick's own bookkeeping. The effects
    /// after this one (the delay write) wait until the player has the file on screen.
    private func mountPrepared(_ subtitleKey: String, base: SubtitlePreparedBase) {
        guard let current = mounting, current.subtitleKey == subtitleKey else {
            // The pick this change was for has left the screen.
            if !batches.isEmpty { batches[0].effects.removeAll() }
            return
        }
        if !current.rawOnScreen, let action = current.action {
            batches[0].effects.insert(.mountPrepared(subtitleKey: subtitleKey, base), at: 0)
            launch(action, url: current.url, attempt: nil, standalone: false)
            return
        }
        let id = SubtitleMountID(subtitleKey: subtitleKey, base: base.mountBase)
        switch ledger.request(subtitleKey: subtitleKey, base: id.base, bytes: 0) {
        case .reselect:
            if !port.reselect(id) { preparedFailed(full: false) }
        case .full:
            preparedFailed(full: true)
        case .add:
            guard current.prepare != nil, let build = preparedFileBuilder(base, for: current) else {
                preparedFailed(full: false)
                return
            }
            let ticket = nextTicket()
            let generation = loadGeneration
            waiting = .prepared(ticket: ticket)
            let written: @MainActor @Sendable (SubtitleTimingPreparedFile?) -> Void = { [weak self] file in
                self?.preparedFileWritten(file, id: id, ticket: ticket, generation: generation)
            }
            worker(build, written)
        }
    }

    /// The work that writes a prepared file: the verdict's corrected file as it came, or the pick's own cues
    /// retimed by a frame ratio. Nil when there is nothing to write.
    private func preparedFileBuilder(_ base: SubtitlePreparedBase,
                                     for current: Mounting) -> (@Sendable () -> SubtitleTimingPreparedFile?)? {
        switch base {
        case .engineCorrected:
            guard let data = current.correctedFile else { return nil }
            let build: @Sendable () -> SubtitleTimingPreparedFile? = { Self.writePreparedFile(data) }
            return build
        case .ratio(let ratio):
            guard let cues = current.cues else { return nil }
            let build: @Sendable () -> SubtitleTimingPreparedFile? = {
                guard let original = cues(), let retimed = SubtitleTimingMath.retimed(original, by: ratio),
                      let data = SubtitleTimingMath.srt(retimed) else { return nil }
                return Self.writePreparedFile(data)
            }
            return build
        }
    }

    private func preparedFileWritten(_ file: SubtitleTimingPreparedFile?, id: SubtitleMountID, ticket finished: Int,
                                     generation: Int) {
        guard case .prepared(let current)? = waiting, current == finished else {
            // A newer pick, load or player superseded this file: it is never mounted.
            if let file { try? FileManager.default.removeItem(at: file.url) }
            return
        }
        guard let file else {
            waiting = nil
            preparedFailed(full: false)
            pump()
            return
        }
        localFiles.append(file.url)
        let decision = ledger.request(subtitleKey: id.subtitleKey, base: id.base, bytes: file.bytes)
        guard decision == .add, let prepare = mounting?.prepare else {
            waiting = nil
            // Only the file's own size can fill the ledger here; nothing else changed since the first ask.
            preparedFailed(full: decision == .full)
            pump()
            return
        }
        let mounted: SubtitleTimingTrackDone = { [weak self] track in
            self?.preparedMounted(track, id: id, bytes: file.bytes, ticket: finished, generation: generation)
        }
        prepare(file.url, id, mounted)
    }

    private func preparedMounted(_ track: Int?, id: SubtitleMountID, bytes: Int, ticket finished: Int, generation: Int) {
        // A file the player mounted stays until the load ends, so the ledger keeps it even when a newer pick
        // superseded the change that asked for it.
        if let track, generation == loadGeneration { ledger.record(id: track, for: id, bytes: bytes) }
        guard case .prepared(let current)? = waiting, current == finished else { return }
        waiting = nil
        // Past the pick's own fences, a player refuses a prepared file when its subtitle file budget is spent.
        if track == nil { preparedFailed(full: true) }
        pump()
    }

    /// A prepared file that cannot be shown (design 5.7): the change that asked for it does not happen, and a
    /// spent budget is said once per load.
    private func preparedFailed(full: Bool) {
        if full, !limitShown {
            limitShown = true
            show(SubtitleTimingLine(C.N_SUB_LIMIT))
        }
        guard !batches.isEmpty else { return }
        let failed = batches.removeFirst()
        if let undo = failed.undo {
            // A viewer change: the subtitle and its timing stay exactly as they were. Changes queued after it
            // were made from the state it left, so they go with it.
            batches.removeAll()
            machine = undo
            if undo.state == .checking, let attempt = undo.pendingAttempt {
                // The change cancelled the attempt on its way; that attempt ends unchecked.
                followUp(.verdict(attempt: attempt, .engineUnavailable))
            }
        } else if var mount = failed.restoring {
            // A saved frame rate fix this load cannot show: a restore failure on the pick's own file (H3).
            batches.removeAll()
            mount.preparesFiles = false
            followUp(.mount(mount))
        }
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
