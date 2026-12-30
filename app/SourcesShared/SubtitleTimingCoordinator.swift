import Combine
import Foundation

// The subtitle timing coordinator (design section 7, tasks A5 to A7). It owns the state machine, the saved
// hand timings, the mount ledger and the per-mount bookkeeping, and turns the machine's effects into player
// calls strictly in order: an effect starts only after the one before it has completed (design 5.3). Prepared
// timing files (the engine's corrected file, the frame rate fix) are written off the main actor and mounted
// through the ledger, one file per subtitle and base per load (design 5.7). It also runs the two hand tools
// (design S3): the line picker and the ear bar, whose results take the normal hand path. The two player
// surfaces stay wiring: each builds one effect handler (`SubtitleTimingPlayerPort`) for its current player,
// hands every subtitle mount, community seed, viewer step and playback pause or seek to the coordinator, and
// reads the Timing page and the tools from it.
//
// Foundation and Combine only; the player is reached through the port, so the coordinator is tested against a
// fake player (app/Tests/SubtitleTimingCoordinatorTests.swift).

@MainActor
final class SubtitleTimingCoordinator: ObservableObject {
    private typealias C = SubtitleTimingContract

    /// The Timing page's first status line.
    @Published private(set) var status: String
    /// The notice on screen, cleared after `NOTICE_SECONDS`; the newest replaces an older one.
    @Published private(set) var notice: SubtitleTimingNotice?
    @Published private(set) var state: SubtitleTimingState = .original(.none)
    /// The line picker while "Match a line I heard" is open (design S3).
    @Published private(set) var linePicker: SubtitleLinePicker?
    /// The ear bar while "Sync a spoken line" is open (design S3).
    @Published private(set) var earTool: SubtitleEarTool?
    /// The subtitles accepted in this load, by their own attempt or by the quiet check (design S4).
    @Published private(set) var fits: Set<String> = []

    /// A debounced hand timing is written this long after the last step (one write per burst of presses).
    static let saveDelaySeconds: Double = 1
    /// The rows this build can act on. The frame rate fix needs a player that mounts prepared files, and the
    /// line tool needs the pick's own cues.
    private static let actionableRows: Set<SubtitleTimingRow> = Set([.backToAutomatic, .removeHand, .useOriginal,
                                                                     .line, .tap, .ratio] + SubtitleTimingRow.steps)

    private let settingOn: @MainActor () -> Bool
    private let communityGate: @MainActor () -> Bool
    /// Saved hand timings and their debounced writes (design 5.9).
    private let saves: SubtitleTimingSaves
    private let timer: SubtitleTimingTimer
    private let worker: SubtitleTimingWorker
    private let lineWorker: SubtitleTimingLineWorker
    private let clock: SubtitleTimingClock
    private let emptyLedger: SubtitleMountLedger
    private let candidateCheck: SubtitleCandidateCheck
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
        let viewerData: (@MainActor () -> Data?)?
        let language: String?
        let candidates: SubtitleCandidateProvider?
        var rawOnScreen = false
        var correctedFile: Data?
    }

    private struct LiveAttempt: Equatable {
        let number: Int
        let url: String
    }

    /// One event's effects. When the player does not confirm a delay reset, the machine's answer to
    /// `delayResetFailed` replaces everything queued behind that reset in the same list (rule 1b).
    private struct Batch {
        var effects: [SubtitleTimingEffect]
        /// The machine's list number when this list reset the delay; only that open list is answered.
        var resetList: Int?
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

    private var mounting: Mounting?
    private var liveAttempt: LiveAttempt?
    private var batches: [Batch] = []
    private var waiting: Waiting?
    private var pumping = false
    private var ticket = 0
    private var noticeTicket = 0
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
    /// Advances whenever a line list in flight is no longer wanted.
    private var lineTicket = 0
    /// The timing the line list was read for; another one reads it again.
    private var lineListState: SubtitleTimingState?
    /// A seek since the player last paused: a pause before it is no anchor for the line tool.
    private var seekedSincePause = false

    struct DriftOffer: Equatable {
        let id = UUID()
        let ratio: SubtitleFrameRatio
        let tenths: Int64
        var detail: String { ratio.label + " · " + SubtitleTimingMath.delayText(tenths: tenths) + " s" }
    }

    private var driftAnchor: SubtitleAnchor?
    @Published private(set) var driftOffer: DriftOffer?

    var acceptsDrift: Bool {
        scope != nil && profile?.isEmpty == false && player != nil && waiting == nil
            && mounting?.rawOnScreen == true && machine.toolStart?.base == .original
            && machine.activeMount?.subtitleKey == mounting?.subtitleKey && page().rows.contains(.ratio)
    }

    func forgetDrift() {
        driftAnchor = nil
        if driftOffer != nil { driftOffer = nil }
    }

    func applyDrift(_ id: UUID) {
        guard let offer = driftOffer, offer.id == id, acceptsDrift, linePicker == nil, earTool == nil else { return }
        ratioListOpen = false
        send(.chooseRatio(offer.ratio, anchoredTenths: offer.tenths))
    }

    init(settingOn: @escaping @MainActor () -> Bool = { true },
         communityGate: @escaping @MainActor () -> Bool = { true },
         defaults: UserDefaults = .standard,
         timer: @escaping SubtitleTimingTimer = SubtitleTimingCoordinator.sleepingTimer,
         worker: @escaping SubtitleTimingWorker = SubtitleTimingCoordinator.detachedWorker,
         lineWorker: @escaping SubtitleTimingLineWorker = SubtitleTimingCoordinator.detachedLineWorker,
         clock: @escaping SubtitleTimingClock = SubtitleTimingCoordinator.uptimeClock,
         ledger: SubtitleMountLedger = SubtitleMountLedger(), candidates: SubtitleCandidateCheck? = nil) {
        self.settingOn = settingOn
        self.communityGate = communityGate
        saves = SubtitleTimingSaves(defaults: defaults, timer: timer)
        self.timer = timer
        self.worker = worker
        self.lineWorker = lineWorker
        self.clock = clock
        self.emptyLedger = ledger
        self.ledger = ledger
        candidateCheck = candidates ?? SubtitleCandidateCheck()
        machine = SubtitleTimingMachine(context: SubtitleTimingContext(
            settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: false, postsCommunity: false))
        status = machine.statusText
        Self.removeLeftoverLocalFiles()
    }

    // MARK: - Surface calls

    /// Uses `port` for the player from now on. A different player drops work in flight on the old one.
    func bind(_ port: SubtitleTimingPlayerPort, player: AnyObject?) {
        self.port = port
        let id = player.map(ObjectIdentifier.init)
        guard id != self.player else { return }
        self.player = id
        forgetDrift()
        closeTools()
        dropWorkInFlight()
        startLedger()
        mounting?.rawOnScreen = false
        publish()
    }

    /// A new load (rule 6): late work of the previous one never lands, and the next mount starts afresh.
    /// `resetsDelay` writes the new load's delay to 0 now, as a replacement did before this coordinator.
    func didLoad(scope: SubtitleTimingScope?, profile: String?, resetsDelay: Bool) {
        saves.flush()
        removeLocalFiles()
        startLedger()
        limitShown = false
        if !fits.isEmpty { fits = [] }
        self.scope = scope
        self.profile = profile
        mounting = nil
        ratioListOpen = false
        closeTools()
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
    /// both the fix is not offered and a saved one cannot be restored. `language` and `candidates` (the other
    /// subtitles of that language) let a fair noFit run the quiet check (design S4).
    func didMount(subtitleKey: String, kind: SubtitleMountKind, url: String?, eligible: Bool = true,
                  mount: SubtitleTimingMountAction?, onMounted: (@MainActor () -> Void)? = nil,
                  prepare: SubtitleTimingPreparedMountAction? = nil, cues: SubtitleTimingCueSource? = nil,
                  language: String? = nil, candidates: SubtitleCandidateProvider? = nil,
                  viewerData: (@MainActor () -> Data?)? = nil) {
        saves.flush()
        ratioListOpen = false
        closeTools()
        mounting = Mounting(subtitleKey: subtitleKey, url: url, action: mount, onMounted: onMounted,
                            prepare: prepare, cues: cues, viewerData: kind == .file ? viewerData : nil,
                            language: language, candidates: candidates)
        let record = saves.record(scope: scope, profile: profile, subtitleKey: subtitleKey)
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
            if let current = mounting, current.url == url { judge(verdict, current) }
        }
    }

    /// Design S4: marks the pick when its own attempt was accepted and, after a fair noFit, checks other
    /// subtitles of its language quietly. Only marks and diagnostic lines ever come of it.
    private func judge(_ verdict: SubtitleTimingVerdict, _ current: Mounting) {
        let mark: @MainActor @Sendable ([String]) -> Void = { [weak self] keys in self?.fits.formUnion(keys) }
        candidateCheck.judge(verdict, subtitleKey: current.subtitleKey, language: current.language,
                             state: machine.state, settingOn: settingOn(), reference: port.retainedReference(),
                             candidates: current.candidates, mark: mark)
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
        closeTools()
        send(.subtitleOff)
    }

    /// A choice from the frame rate list: a ratio, or nil for Off (rule 4). The list closes.
    func chooseRatio(_ ratio: SubtitleFrameRatio?) {
        ratioListOpen = false
        send(.chooseRatio(ratio))
    }

    /// Writes a debounced hand timing now (backgrounding).
    func flush() {
        saves.flush()
    }

    /// The player closed: the debounced hand timing is written, work still in flight never lands, and the
    /// load's subtitle files leave the device (design S6: a viewer's own file is not kept after the title).
    func endPlayback() {
        forgetDrift()
        saves.flush()
        dropWorkInFlight()
        removeLocalFiles()
    }

    /// Writes a prepared subtitle to a private temporary file, for a player that mounts local files only. The
    /// files of a load are removed when the next load starts or the player closes; the text never leaves the
    /// device.
    func makeLocalFile(_ data: Data, format: String) -> URL? {
        guard let file = Self.writeLocalFile(data, format: format) else { return nil }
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

    /// Only a manual file mount supplies this reader. Its plain copy is for preview, never export.
    var viewerCueFile: (key: String, data: Data)? {
        guard let pick = mounting, viewerCueOffset(pick.subtitleKey) != nil, let data = pick.viewerData?() else {
            return nil
        }
        return (pick.subtitleKey, data)
    }

    /// A delayed community post must still belong to the exact subtitle the viewer adjusted.
    var communityTimingKey: String? {
        guard let mount = machine.activeMount, mount.kind != .file,
              mount.subtitleKey == mounting?.subtitleKey else { return nil }
        return mount.subtitleKey
    }

    /// A preview may adjust only the same unmodified viewer file on the original timing base.
    /// The presenting player separately checks that its own transfer is still the selected track.
    func viewerCueOffset(_ key: String) -> Int64? {
        guard waiting == nil, linePicker == nil, earTool == nil, mounting?.subtitleKey == key,
              machine.activeMount?.kind == .file, machine.activeMount?.subtitleKey == key,
              let start = machine.toolStart, start.base == .original, page().rows.contains(.stepEarlierFine)
        else { return nil }
        return start.tenths
    }

    func applyViewerCueOffset(_ key: String, from original: Int64, to adjusted: Int64) -> Bool {
        guard original != adjusted, adjusted.magnitude <= UInt64(C.HAND_MAX_ABS_S * 10),
              viewerCueOffset(key) == original else { return false }
        nudge(Double(adjusted - original) / 10)
        return viewerCueOffset(key) == adjusted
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
        let hasCues = mounting?.cues != nil
        let rows = machine.rows(settingOn: settingOn(), delayAvailable: delay, externalActive: external)
            .filter { Self.actionableRows.contains($0) && ($0 != .ratio || prepares) && ($0 != .line || hasCues) }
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

    /// A viewer's own file (design S6): N_FILE_ADDED once it is on screen, or its refusal. Other copy is ignored.
    func viewerFileNotice(_ copy: SubtitleTimingContract.Copy) {
        guard [C.N_FILE_ADDED, C.N_FILE_UNREADABLE, C.N_FILE_TOO_BIG].contains(copy) else { return }
        show(SubtitleTimingLine(copy))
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

    // MARK: - Hand tools (design S3)

    /// "Match a line I heard". Opened while paused with no seek since the pause, the paused position is the
    /// anchor; otherwise the picker waits for the viewer's own pause and computes nothing from this moment.
    func openLineTool(paused: Bool, positionMs: Int64) {
        guard page().rows.contains(.line) else { return }
        earTool = nil
        ratioListOpen = false
        let playback: SubtitleLineTool.Playback = paused && !seekedSincePause ? .paused : .playing
        linePicker = SubtitleLinePicker(tool: SubtitleLineTool(opened: playback, positionMs: positionMs))
        readLines()
    }

    /// "Sync a spoken line": two buttons on touch and pointer, one Mark control on a remote.
    func openEarTool(form: SubtitleEarTool.Form, paused: Bool) {
        guard page().rows.contains(.tap) else { return }
        closeTools()
        earTool = SubtitleEarTool(form: form, paused: paused)
    }

    /// Closes one tool with no change.
    func closeTool(_ tool: SubtitleTimingTool) {
        if tool == .ear { earTool = nil; return }
        lineTicket &+= 1
        linePicker = nil
    }

    /// The player paused at `positionMs`. `byTool` when the line tool's own Pause control, or the remote's
    /// play and pause key while the tool waits, made it: only then does a pick resume playback. Between the ear
    /// tool's presses a pause cancels them.
    func playbackPaused(atMs positionMs: Int64, byTool: Bool) {
        seekedSincePause = false
        linePicker?.paused(atMs: positionMs, byTool: byTool)
        if let outcome = earTool?.playbackPaused() { earFinished(outcome) }
    }

    /// Playback went on: the line tool waits for a new pause.
    func playbackResumed() {
        linePicker?.played()
        earTool?.playbackResumed()
    }

    /// A seek drops the line tool's anchor and cancels the ear tool's presses.
    func playbackSeeked() {
        seekedSincePause = true
        linePicker?.seeked()
        interruptEarMeasurement()
    }

    func moveLineFocus(_ step: Int) { linePicker?.moveFocus(step) }

    func revealLines(earlier: Bool) { linePicker?.reveal(earlier: earlier) }

    /// A remote's search of the line picker: it lists the matching lines and the remote moves only through
    /// them. Touch and pointer keep their search in the view and pick from `listing(query:)`.
    func searchLines(_ text: String) { linePicker?.search(text) }

    func compareLine(_ index: Int, from presentation: UUID) {
        guard linePicker?.presentation == presentation, lineListState == machine.state, !seekedSincePause,
              linePicker?.list?.subtitleKey == mounting?.subtitleKey, page().rows.contains(.line) else { return }
        if let refusal = linePicker?.compare(index) { finishTool(.line, .refused(refusal)) }
    }

    func focusComparison(_ id: UUID, apply: Bool) { linePicker?.focusComparison(id, apply: apply) }

    @discardableResult
    func finishComparison(_ id: UUID, apply: Bool) -> Bool {
        guard let preview = linePicker?.comparison, preview.id == id else { return false }
        linePicker?.cancelComparison(id)
        guard apply, !seekedSincePause, lineListState == machine.state, page().rows.contains(.line),
              linePicker?.list?.subtitleKey == mounting?.subtitleKey else { return false }
        // Only Apply is evidence. Scrolling, selecting, cancelling or inspecting a
        // comparison must never seed an adjustment on another track or release.
        let previous = driftAnchor
        let cue = linePicker?.list?.cues[preview.index]
        let heard = linePicker?.tool.anchor?.pausedAtMs
        let original = acceptsDrift
        let resumes = pickLine(preview.index, measured: original)
        if original, acceptsDrift, let cue, let heard, heard >= C.LINE_REACTION_MS {
            let match = SubtitleAnchor(videoMs: heard - C.LINE_REACTION_MS, cueMs: cue.startMs)
            driftAnchor = match
            if let previous, let fit = SubtitleTimingMath.measuredDrift(previous, match) {
                driftOffer = DriftOffer(ratio: fit.ratio, tenths: fit.tenths)
            }
        }
        return resumes
    }

    /// Picks line `index` of the picker. A change or a refusal closes the picker; true when playback resumes
    /// (the tool's own control made the pause).
    @discardableResult
    func pickLine(_ index: Int, measured: Bool = false) -> Bool {
        guard linePicker?.comparison == nil, let outcome = linePicker?.pick(index) else { return false }
        closeTool(.line)
        finishTool(.line, outcome, measured: measured)
        return outcome.resumes
    }

    func earPress(_ control: SubtitleEarTool.Control, positionMs: Int64) {
        guard waiting == nil, var tool = earTool else { return }
        let outcome = tool.press(control, atMs: positionMs, currentHandSeconds: toolHandSeconds, uptimeMs: clock())
        earTool = tool
        if let outcome { earFinished(outcome) }
    }

    /// The answer to "Which came first?" after the remote's two marks.
    func earAnswer(_ answer: SubtitleEarTool.Answer) {
        guard var tool = earTool, let outcome = tool.answer(answer, currentHandSeconds: toolHandSeconds) else { return }
        earTool = tool
        earFinished(outcome)
    }

    func moveEarAnswer(_ step: Int) { earTool?.moveAnswerFocus(step) }

    private var toolHandSeconds: Double {
        machine.toolStart.map { Double($0.tenths) / 10 } ?? 0
    }

    private func closeTools() {
        [SubtitleTimingTool.line, .ear].forEach(closeTool)
    }

    /// A correction can arrive inside the effect pump. Announce the reset without submitting another event.
    private func interruptEarMeasurement() {
        if case .refused(let refusal)? = earTool?.interrupted() {
            show(SubtitleTimingLine(refusal.copy))
        }
    }

    /// Presses too far apart keep the bar open for another try; any other result closes it.
    private func earFinished(_ outcome: SubtitleToolOutcome) {
        if outcome != .refused(.tapsApart) { closeTool(.ear) }
        finishTool(.ear, outcome)
    }

    /// Confirmed line measurements are local to this mounted file. Other tools
    /// retain their existing hand timing and contribution rules.
    private func finishTool(_ tool: SubtitleTimingTool, _ outcome: SubtitleToolOutcome, measured: Bool = false) {
        switch outcome {
        case .changed(_, let delta, _): send(.toolDelta(tool, deltaSeconds: delta, measured: measured))
        case .refused(let refusal): send(.toolRefused(refusal))
        }
    }

    /// Reads the lines of the file a tool change applies to, off the main actor, for the open picker. The
    /// picker shows no list until they arrive; the anchor it holds is kept.
    private func readLines() {
        lineTicket &+= 1
        guard let picker = linePicker else { return }
        linePicker = SubtitleLinePicker(tool: picker.tool, query: picker.query)
        lineListState = machine.state
        guard let current = mounting, let start = machine.toolStart, let read = lineReader(start.base, for: current) else {
            linePicker?.listArrived(SubtitleLineList(subtitleKey: mounting?.subtitleKey ?? "", cues: [], handSeconds: 0))
            return
        }
        let ticket = lineTicket
        let list: SubtitleTimingCueSource = { SubtitleLineIndex.build(read) }
        let key = current.subtitleKey
        let hand = Double(start.tenths) / 10
        let done: @MainActor @Sendable ([SubtitleTimedCue]?) -> Void = { [weak self] cues in
            guard let self, self.lineTicket == ticket else { return }
            self.linePicker?.listArrived(SubtitleLineList(subtitleKey: key, cues: cues ?? [], handSeconds: hand))
        }
        lineWorker(list, done)
    }

    /// Read the same timed lines as the picker, only for a still-admitted local file.
    /// The caller binds playback to this exact mount and reads cues off the main actor.
    var voiceSource: (key: String, base: SubtitleMountBase, offsetMs: Int64, read: SubtitleTimingCueSource)? {
        guard waiting == nil, linePicker == nil, earTool == nil, let pick = mounting,
              pick.viewerData?() != nil, machine.activeMount?.kind == .file,
              machine.activeMount?.subtitleKey == pick.subtitleKey, let start = machine.toolStart,
              let original = pick.cues, let read = lineReader(start.base, for: pick) else { return nil }
        if start.base == .engineCorrected {
            let verified: SubtitleTimingCueSource = {
                guard let local = original(), let corrected = read(),
                      local.elementsEqual(corrected, by: { $0.text == $1.text }) else { return nil }
                return corrected
            }
            return (pick.subtitleKey, start.base, start.tenths * 100, verified)
        }
        return (pick.subtitleKey, start.base, start.tenths * 100, read)
    }

    /// The cues of the pick's file on `base`: its own file, the same retimed by a frame ratio, or the engine's
    /// corrected file.
    private func lineReader(_ base: SubtitleMountBase, for current: Mounting) -> SubtitleTimingCueSource? {
        switch base {
        case .original:
            return current.cues
        case .ratio(let ratio):
            guard let cues = current.cues else { return nil }
            let read: SubtitleTimingCueSource = { cues().flatMap { SubtitleTimingMath.retimed($0, by: ratio) } }
            return read
        case .engineCorrected:
            guard let file = current.correctedFile else { return nil }
            let read: SubtitleTimingCueSource = { SubtitleLineIndex.plainSRT(file) }
            return read
        }
    }

    // MARK: - Events to effects

    private func send(_ event: SubtitleTimingEvent, extra: [SubtitleTimingEffect] = []) {
        refreshContext(for: event)
        let before = machine
        let effects = machine.apply(event) + extra
        switch event {
        case .load, .mount, .subtitleOff: forgetDrift(); supersede()
        default:
            if SubtitleCandidateCheck.isTimingChange(event) {
                forgetDrift()
                candidateCheck.cancel()
            }
        }
        if !effects.isEmpty {
            var batch = Batch(effects: effects, resetList: resetList(of: effects))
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
        if !effects.isEmpty { batches.insert(Batch(effects: effects, resetList: resetList(of: effects)), at: 0) }
    }

    /// The list a reset failure of these effects answers: the machine's open list when it just reset the delay.
    /// The load boundary's own reset is the coordinator's, never the machine's, and has none.
    private func resetList(of effects: [SubtitleTimingEffect]) -> Int? {
        effects.contains(.resetDelay) ? machine.openResetList : nil
    }

    private func refreshContext(for event: SubtitleTimingEvent) {
        let kind: SubtitleMountKind
        if case .mount(let mount) = event { kind = mount.kind } else { kind = machine.activeMount?.kind ?? .embedded }
        // A community shift can wait for a later add-on, but it must never retime a personal file.
        machine.context = SubtitleTimingContext(settingOn: settingOn(), communityGate: kind != .file && communityGate(),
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
        candidateCheck.cancel()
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
                batches.removeFirst()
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
            guard let current = mounting, current.subtitleKey == subtitleKey, let action = current.action else { return }
            launch(action, url: current.url, attempt: attempt, standalone: true)
        case .showNotice(let line):
            show(line)
        case .save(let subtitleKey, let record):
            saves.save(record, scope: scope, profile: profile, subtitleKey: subtitleKey, after: Self.saveDelaySeconds)
        case .forget(let subtitleKey):
            saves.save(nil, scope: scope, profile: profile, subtitleKey: subtitleKey, after: Self.saveDelaySeconds)
            saves.flush()
        case .postCommunity(let seconds):
            port.postCommunity(seconds)
        }
    }

    /// Mounts the original file once per mount. An attempt that follows in the same list rides on the mount
    /// (the player mounts, reports, then aligns); a reset the player did not confirm has already removed it.
    private func mountRaw(_ subtitleKey: String) {
        guard let current = mounting, current.subtitleKey == subtitleKey, !current.rawOnScreen,
              let action = current.action else { return }
        var attempt: Int?
        if case .startAttempt(let key, let number)? = batches.first?.effects.first, key == subtitleKey {
            batches[0].effects.removeFirst()
            attempt = number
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
        if !confirmed { resetFailed() }
        pump()
    }

    /// Rule 1b: the player did not confirm the zero write of the list now running. While the machine still holds
    /// that list open, its answer replaces everything queued behind the reset: no attempt starts and nothing
    /// writes, saves or posts a timing on an unknown delay. A later event that already closed the list keeps
    /// its mount and only its attempt is dropped; when that event changed nothing and the machine still waits
    /// for the attempt, the attempt ends as one this player cannot run.
    private func resetFailed() {
        guard !batches.isEmpty else { return }
        guard let list = batches[0].resetList, list == machine.openResetList else {
            let rest = batches[0].effects
            var dropped: Int?
            batches[0].effects = rest.filter {
                guard case .startAttempt(_, let number) = $0 else { return true }
                dropped = number
                return false
            }
            if let dropped, machine.state == .checking, machine.pendingAttempt == dropped {
                let ended: SubtitleTimingEvent = .verdict(attempt: dropped, .playerCannot)
                refreshContext(for: ended)
                batches[0].effects += machine.apply(ended)
            }
            return
        }
        refreshContext(for: .delayResetFailed)
        batches[0] = Batch(effects: machine.apply(.delayResetFailed))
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
    /// and counts as engine unavailable, so the status says the subtitle could not be checked (design 5.5,
    /// decision 10, the same outcome Android reports).
    private func budgetExpired(_ attempt: Int) {
        guard liveAttempt?.number == attempt, machine.state == .checking else { return }
        liveAttempt = nil
        port.cancelAttempt()
        if case .mount(_, _, let waitingAttempt, _)? = waiting, waitingAttempt == attempt { waiting = nil }
        send(.verdict(attempt: attempt, .engineUnavailable))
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
        if state != machine.state {
            interruptEarMeasurement()
            state = machine.state
        }
        // The file or the hand value under the open line picker moved: its lines are read again.
        if linePicker != nil, lineListState != machine.state { readLines() }
        let line = page().lines.first?.text ?? machine.statusText
        if status != line { status = line }
    }
}
