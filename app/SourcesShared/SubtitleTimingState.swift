import Foundation

// The subtitle timing state machine and the mount ledger (design 5.2 to 5.4 and 5.7). Pure Foundation
// value types: no player, engine, network or saved-data access, so the same rules can be replayed against
// the shared vectors (scripts/tests/fixtures/subtitle-timing-vectors.json) and the player files only turn
// the returned effects into player calls, in order.

// MARK: - Inputs

/// What the settings, the remote gate and the active player allow for one load.
struct SubtitleTimingContext: Hashable, Sendable {
    /// "Automatic subtitle timing" (SETTING_NATIVE_KEY).
    let settingOn: Bool
    /// The remote `subtitleSync` gate; it can only further stop the community shift.
    let communityGate: Bool
    /// The player can run a reference attempt for an external subtitle.
    let playerCanCheck: Bool
    /// The player can draw the active subtitle with a hand delay.
    let delayAvailable: Bool
    /// This platform posts plain hand values to the community pool (Apple does, behind its consent gate).
    let postsCommunity: Bool
}

enum SubtitleMountKind: String, Hashable, Sendable {
    case addon, pool, file, embedded

    /// An app-mounted file the app holds the bytes of; an embedded track is selected, never mounted.
    var isExternal: Bool { self != .embedded }
}

/// One subtitle selection, as the coordinator knows it at mount time.
struct SubtitleTimingMount: Hashable, Sendable {
    /// `addon:`, `pool:`, `file:` or `embedded:` key (SubtitleTimingContract key prefixes).
    let subtitleKey: String
    let kind: SubtitleMountKind
    /// The converted file fits the engine input; an embedded track never does.
    let eligible: Bool
    /// The saved hand record for this release and subtitle key, if one exists.
    let record: SubtitleTimingRecord?
    /// The player can mount prepared files for this subtitle (the frame rate fix); without them a saved ratio
    /// cannot be shown and the fix is not offered.
    var preparesFiles = true
}

/// A saved hand timing (design 5.9). The memory layer adds its own clock when it stores the record.
struct SubtitleTimingRecord: Codable, Hashable, Sendable {
    enum BaseKind: String, Codable, Hashable, Sendable, CaseIterable {
        case none, ratio, automatic
    }

    /// The viewer's delay in seconds on the 0.1 s grid; positive is later.
    let handSeconds: Double
    let baseKind: BaseKind
    /// The frame ratio id when `baseKind` is `ratio`.
    let ratioId: String?
    /// The automatic or community shift the hand value was folded from or sits on, in milliseconds.
    let baseShiftMs: Int64
    /// True when the value includes an automatic or community shift; such a value is never posted.
    let folded: Bool

    var ratio: SubtitleFrameRatio? { ratioId.flatMap(SubtitleFrameRatio.init(rawValue:)) }

    /// The hand value on the grid, or nil when it is not a finite number.
    var handTenths: Int64? { SubtitleTimingMath.tenths(fromSeconds: handSeconds) }
}

/// What a finished automatic attempt reports to the machine. The coordinator maps the engine adapter's
/// outcome onto this and measures the correction itself (`SubtitleTimingMath.observedCorrection`).
enum SubtitleAttemptResult: Hashable, Sendable {
    case corrected(SubtitleCorrectionSummary, referenceCues: Int)
    case rejected(referenceCues: Int)
    case noReference
    case playerCannot
    case engineUnavailable
    case notEligible
}

enum SubtitleTimingTool: String, Hashable, Sendable {
    case line, ear
}

enum SubtitleToolRefusal: Hashable, Sendable {
    case tapsApart, tooFar

    var copy: SubtitleTimingContract.Copy {
        switch self {
        case .tapsApart: SubtitleTimingContract.N_TAPS_APART
        case .tooFar: SubtitleTimingContract.N_TOO_FAR
        }
    }
}

enum SubtitleTimingEvent: Hashable, Sendable {
    /// A new load (title, episode or source): cancels everything and forgets the community shift.
    case load
    case mount(SubtitleTimingMount)
    case verdict(attempt: Int, SubtitleAttemptResult)
    /// A `resetDelay` effect was not confirmed. The coordinator sends this as soon as the player answers, and
    /// the machine's effects replace everything queued behind that reset in the same list (rule 1b).
    case delayResetFailed
    case communityShift(ms: Int64)
    case step(deltaSeconds: Double)
    case toolDelta(SubtitleTimingTool, deltaSeconds: Double, measured: Bool = false)
    case toolRefused(SubtitleToolRefusal)
    /// A frame rate choice; nil is "Off".
    case chooseRatio(SubtitleFrameRatio?, anchoredTenths: Int64? = nil)
    case useOriginal
    case backToAutomatic
    case subtitleOff
}

// MARK: - State

enum SubtitleOriginalReason: String, Hashable, Sendable {
    case none, settingOff, noReference, playerCannot, engineUnavailable, notEligible, restoreFailed

    var statusCopy: SubtitleTimingContract.Copy {
        switch self {
        case .none: SubtitleTimingContract.ST_ORIGINAL
        case .settingOff: SubtitleTimingContract.ST_ORIGINAL_OFF
        case .noReference: SubtitleTimingContract.ST_ORIGINAL_NOREF
        case .notEligible: SubtitleTimingContract.ST_ORIGINAL_INELIGIBLE
        case .playerCannot: SubtitleTimingContract.ST_ORIGINAL_PLAYER
        case .engineUnavailable: SubtitleTimingContract.ST_ORIGINAL_UNCHECKED
        case .restoreFailed: SubtitleTimingContract.ST_RESTORE_FAILED
        }
    }
}

enum SubtitleCorrectionSource: String, Hashable, Sendable {
    case reference, community
}

enum SubtitleTimingState: Hashable, Sendable {
    case original(SubtitleOriginalReason)
    case checking
    /// A plain automatic shift. A community shift is always foldable.
    case corrected(source: SubtitleCorrectionSource, shiftMs: Int64, foldable: Bool)
    case correctedRate(shiftMs: Int64)
    case hand(SubtitleTimingRecord)
    /// Internal only: a typed rejection against a full reference. Shown as a neutral untimed line.
    case noFit
}

// MARK: - Effects

/// The file a subtitle is shown from. Token form: `original`, `engineCorrected`, `ratio:<id>`.
enum SubtitleMountBase: Hashable, Sendable {
    case original, engineCorrected, ratio(SubtitleFrameRatio)

    private static let ratioPrefix = "ratio:"

    var token: String {
        switch self {
        case .original: "original"
        case .engineCorrected: "engineCorrected"
        case .ratio(let ratio): Self.ratioPrefix + ratio.rawValue
        }
    }

    init?(token: String) {
        switch token {
        case "original": self = .original
        case "engineCorrected": self = .engineCorrected
        default:
            guard token.hasPrefix(Self.ratioPrefix),
                  let ratio = SubtitleFrameRatio(rawValue: String(token.dropFirst(Self.ratioPrefix.count))) else { return nil }
            self = .ratio(ratio)
        }
    }
}

/// A base the app builds a file for before mounting it.
enum SubtitlePreparedBase: Hashable, Sendable {
    case engineCorrected, ratio(SubtitleFrameRatio)

    var mountBase: SubtitleMountBase {
        switch self {
        case .engineCorrected: .engineCorrected
        case .ratio(let ratio): .ratio(ratio)
        }
    }
}

/// One mounted file: a subtitle key and the base it was built from.
struct SubtitleMountID: Hashable, Sendable {
    let subtitleKey: String
    let base: SubtitleMountBase
}

/// A contract string with its `{d}` and `{label}` values: a notice or a status line.
struct SubtitleTimingLine: Hashable, Sendable {
    let copy: SubtitleTimingContract.Copy
    let d: String?
    let label: String?

    init(_ copy: SubtitleTimingContract.Copy, d: String? = nil, label: String? = nil) {
        self.copy = copy
        self.d = d
        self.label = label
    }

    var id: String { copy.id }
    var text: String { copy.filled(d: d, label: label) }
}

typealias SubtitleTimingNotice = SubtitleTimingLine

/// Effects run in order; a later effect starts only after the one before it completed.
enum SubtitleTimingEffect: Hashable, Sendable {
    case cancelAttempt
    /// Write the player delay to exactly 0 and wait for the player to confirm it.
    case resetDelay
    case applyDelay(Double)
    case mountRaw(subtitleKey: String)
    case mountPrepared(subtitleKey: String, SubtitlePreparedBase)
    case reselect(SubtitleMountID)
    case startAttempt(subtitleKey: String, attempt: Int)
    case showNotice(SubtitleTimingNotice)
    case save(subtitleKey: String, SubtitleTimingRecord)
    case forget(subtitleKey: String)
    /// Behind the existing consent and remote gates; never for a folded, ratio, automatic or own-file value.
    case postCommunity(Double)
}

/// Timing page rows after the status line; the raw value is the contract copy id.
enum SubtitleTimingRow: String, Hashable, Sendable, CaseIterable {
    case backToAutomatic = "R_BACK_AUTO"
    case removeHand = "R_REMOVE_HAND"
    case useOriginal = "R_USE_ORIGINAL"
    case stepEarlierCoarse = "R_STEP_EARLIER_COARSE"
    case stepLaterCoarse = "R_STEP_LATER_COARSE"
    case stepEarlierFine = "R_STEP_EARLIER_FINE"
    case stepLaterFine = "R_STEP_LATER_FINE"
    case line = "R_LINE"
    case tap = "R_TAP"
    case ratio = "R_RATIO"

    var copy: SubtitleTimingContract.Copy {
        switch self {
        case .backToAutomatic: SubtitleTimingContract.R_BACK_AUTO
        case .removeHand: SubtitleTimingContract.R_REMOVE_HAND
        case .useOriginal: SubtitleTimingContract.R_USE_ORIGINAL
        case .stepEarlierCoarse: SubtitleTimingContract.R_STEP_EARLIER_COARSE
        case .stepLaterCoarse: SubtitleTimingContract.R_STEP_LATER_COARSE
        case .stepEarlierFine: SubtitleTimingContract.R_STEP_EARLIER_FINE
        case .stepLaterFine: SubtitleTimingContract.R_STEP_LATER_FINE
        case .line: SubtitleTimingContract.R_LINE
        case .tap: SubtitleTimingContract.R_TAP
        case .ratio: SubtitleTimingContract.R_RATIO
        }
    }

    /// The delay change of a step row, nil for every other row.
    var stepSeconds: Double? {
        switch self {
        case .stepEarlierCoarse: -SubtitleTimingContract.HAND_STEP_COARSE_S
        case .stepLaterCoarse: SubtitleTimingContract.HAND_STEP_COARSE_S
        case .stepEarlierFine: -SubtitleTimingContract.HAND_STEP_FINE_S
        case .stepLaterFine: SubtitleTimingContract.HAND_STEP_FINE_S
        default: nil
        }
    }

    static let steps: [SubtitleTimingRow] = [.stepEarlierCoarse, .stepLaterCoarse, .stepEarlierFine, .stepLaterFine]
}

// MARK: - Machine

/// The timing of one mounted subtitle on one load (design 5.3). `apply` returns the ordered effects of an
/// event; automatic events never save, post or change a hand timing (H1, H2), and every non-hand mount and
/// every attempt starts from a confirmed zero delay (H5, H6).
struct SubtitleTimingMachine: Sendable {
    private typealias C = SubtitleTimingContract
    private typealias Effects = [SubtitleTimingEffect]

    private static let handBoundTenths = Int64((C.HAND_MAX_ABS_S * 10).rounded())
    private static let handBoundMs = Int64((C.HAND_MAX_ABS_S * 1000).rounded())
    /// The only states a community shift may change (rule 3).
    private static let communityReasons: Set<SubtitleOriginalReason> = [.noReference, .playerCannot, .engineUnavailable]

    var context: SubtitleTimingContext
    private(set) var state: SubtitleTimingState = .original(.none)
    private(set) var activeMount: SubtitleTimingMount?
    private var liveAttempt: Int?
    private var lastAttempt = 0
    private var communityShiftMs: Int64?
    private var communityShown = false
    // A release fingerprint can collide across edits. A measured rate and every
    // value derived from it (including Ratio Off) belong to this mount alone.
    private var measuredOnThisMount = false
    /// The attempt or result in progress was asked for by "Back to automatic timing".
    private var automaticRequested = false

    /// The list whose zero write a reset failure answers (rule 1b): what followed its `resetDelay`, the state
    /// before it when it was "Use original timing", and whether it was "Back to automatic timing".
    private struct OpenReset: Sendable {
        let list: Int
        let rest: [SubtitleTimingEffect]
        let undo: SubtitleTimingState?
        let fromBack: Bool
    }

    private var openReset: OpenReset?
    private var lastResetList = 0

    init(context: SubtitleTimingContext) {
        self.context = context
    }

    /// The attempt this machine is waiting for, if any. A coordinator that undoes a change made during
    /// `checking` after the attempt was cancelled ends that attempt with it.
    var pendingAttempt: Int? { liveAttempt }

    /// The effect list whose zero write `delayResetFailed` still answers, counted from 1 per machine. A player
    /// that confirms a reset later than the next event arrives fails only this list; an older list is stale.
    var openResetList: Int? {
        // Swift 6.3.3's optimized copy propagation can extend the OpenReset borrow past the
        // mutation in resetFailed(). Keep the borrow here so the caller sees only the list ID.
        @inline(never) get { openReset?.list }
    }

    mutating func apply(_ event: SubtitleTimingEvent) -> [SubtitleTimingEffect] {
        if event == .delayResetFailed { return delayResetFailed() }
        if !keepsOpenReset(event) { openReset = nil }
        let before = state
        let effects = dispatch(event)
        if let reset = effects.firstIndex(of: .resetDelay) {
            lastResetList += 1
            openReset = OpenReset(list: lastResetList, rest: Array(effects[(reset + 1)...]),
                                  undo: event == .useOriginal ? before : nil, fromBack: event == .backToAutomatic)
        }
        return effects
    }

    /// A community shift, or a verdict that is not accepted, may arrive while the zero write waits; any other
    /// event starts a new list, and a later reset failure no longer belongs to the old one.
    private func keepsOpenReset(_ event: SubtitleTimingEvent) -> Bool {
        switch event {
        case .communityShift: true
        case .verdict(let attempt, _): !(state == .checking && attempt == liveAttempt && activeMount != nil)
        default: false
        }
    }

    private mutating func dispatch(_ event: SubtitleTimingEvent) -> [SubtitleTimingEffect] {
        switch event {
        case .load: return endSubtitle(newLoad: true)
        case .subtitleOff: return endSubtitle(newLoad: false)
        case .mount(let mount): return selected(mount)
        case .verdict(let attempt, let result): return verdict(attempt: attempt, result)
        case .delayResetFailed: return delayResetFailed()
        case .communityShift(let ms): return communityShift(ms)
        case .step(let delta): return viewerChange(deltaSeconds: delta, tool: nil)
        case .toolDelta(let tool, let delta, let measured):
            return viewerChange(deltaSeconds: delta, tool: tool, measured: measured)
        case .toolRefused(let refusal): return [.showNotice(SubtitleTimingLine(refusal.copy))]
        case .chooseRatio(let ratio, let offset): return chooseRatio(ratio, anchoredTenths: offset)
        case .useOriginal: return useOriginal()
        case .backToAutomatic: return backToAutomatic()
        }
    }

    // MARK: Rule 6 and rule 1 (mount)

    private mutating func endSubtitle(newLoad: Bool) -> Effects {
        state = .original(.none)
        activeMount = nil
        measuredOnThisMount = false
        liveAttempt = nil
        automaticRequested = false
        if newLoad {
            communityShiftMs = nil
            communityShown = false
        }
        return [.cancelAttempt]
    }

    private mutating func selected(_ mount: SubtitleTimingMount) -> Effects {
        activeMount = mount
        measuredOnThisMount = false
        liveAttempt = nil
        automaticRequested = false
        var effects: Effects = [.cancelAttempt]
        let raw: Effects = mount.kind.isExternal ? [.mountRaw(subtitleKey: mount.subtitleKey)] : []
        guard let saved = mount.record else {
            return effects + [.resetDelay] + raw + attemptOrOriginal()
        }
        guard let record = restorable(saved, mount: mount) else {
            state = .original(.restoreFailed)
            return effects + [.resetDelay] + raw + [.showNotice(SubtitleTimingLine(C.N_RESTORE_FAILED))]
        }
        if let ratio = record.ratio, record.baseKind == .ratio {
            effects.append(.mountPrepared(subtitleKey: mount.subtitleKey, .ratio(ratio)))
        } else {
            effects += raw
        }
        state = .hand(record)
        return effects + [.applyDelay(record.handSeconds)]
    }

    /// The saved record on the grid when this load can show it, nil when it cannot (H3: a base
    /// `automatic` is never rebuilt; an unknown ratio, a ratio on an embedded track or on a player without
    /// prepared files, a value off the hand bound, or a nonzero value on a player with no delay cannot be shown
    /// either).
    private func restorable(_ record: SubtitleTimingRecord, mount: SubtitleTimingMount) -> SubtitleTimingRecord? {
        guard let tenths = record.handTenths, tenths.magnitude <= UInt64(Self.handBoundTenths),
              tenths == 0 || context.delayAvailable else { return nil }
        switch record.baseKind {
        case .automatic: return nil
        case .ratio:
            guard mount.kind.isExternal, mount.preparesFiles, record.ratio != nil else { return nil }
        case .none: break
        }
        return Self.record(tenths: tenths, base: record.baseKind, ratioId: record.baseKind == .ratio ? record.ratioId : nil,
                           shiftMs: record.baseShiftMs, folded: record.folded)
    }

    /// Starts an attempt for the active subtitle, or settles on `original` with the first reason that applies.
    private mutating func attemptOrOriginal() -> Effects {
        guard let mount = activeMount else { return [] }
        if !context.settingOn { return enterOriginal(.settingOff) }
        if !context.playerCanCheck { return enterOriginal(.playerCannot) }
        if !mount.eligible || !mount.kind.isExternal { return enterOriginal(.notEligible) }
        lastAttempt += 1
        liveAttempt = lastAttempt
        state = .checking
        return [.startAttempt(subtitleKey: mount.subtitleKey, attempt: lastAttempt)]
    }

    /// Enters `original(reason)`, then applies a waiting community shift (rule 3); an original result asked
    /// for by "Back to automatic timing" otherwise says so with N_NO_AUTO.
    private mutating func enterOriginal(_ reason: SubtitleOriginalReason) -> Effects {
        state = .original(reason)
        let requested = automaticRequested
        automaticRequested = false
        if let community = applyCommunityShiftIfAllowed() { return community }
        return requested ? [.showNotice(SubtitleTimingLine(C.N_NO_AUTO))] : []
    }

    // MARK: Rule 2 (verdict)

    private mutating func verdict(attempt: Int, _ result: SubtitleAttemptResult) -> Effects {
        guard state == .checking, attempt == liveAttempt, let mount = activeMount else { return [] }
        liveAttempt = nil
        switch result {
        case .corrected(let summary, let cues): return corrected(summary, referenceCues: cues, mount: mount)
        case .rejected(let cues) where cues >= C.NO_FIT_MIN_REFERENCE_CUES:
            automaticRequested = false
            state = .noFit
            return []
        case .rejected, .noReference: return enterOriginal(.noReference)
        case .playerCannot: return enterOriginal(.playerCannot)
        case .engineUnavailable: return enterOriginal(.engineUnavailable)
        case .notEligible: return enterOriginal(.notEligible)
        }
    }

    private mutating func corrected(_ summary: SubtitleCorrectionSummary, referenceCues: Int,
                                    mount: SubtitleTimingMount) -> Effects {
        let unmeasured = Self.isUnmeasured(summary)
        if Self.thinReferenceDrops(summary, referenceCues: referenceCues) {
            let original = SubtitleMountID(subtitleKey: mount.subtitleKey, base: .original)
            return [.reselect(original)] + enterOriginal(.noReference)
        }
        automaticRequested = false
        if unmeasured || Int(summary.ratePpm.magnitude) >= C.RATE_NEGLIGIBLE_PPM {
            state = .correctedRate(shiftMs: summary.shiftMs)
            return [.showNotice(SubtitleTimingLine(C.N_CORRECTED_RATE))]
        }
        state = .corrected(source: .reference, shiftMs: summary.shiftMs, foldable: summary.foldable)
        guard summary.shiftMs.magnitude >= UInt64(C.NOTICE_MIN_SHIFT_MS) else { return [] }
        return [.showNotice(SubtitleTimingLine(C.N_CORRECTED, d: Self.delayText(ms: summary.shiftMs)))]
    }

    /// An unmeasured summary (unpaired cue lists) has an unknown shift: the thin-reference bar treats it as large,
    /// and it is never shown with a number.
    private static func isUnmeasured(_ summary: SubtitleCorrectionSummary) -> Bool {
        !summary.partial && !summary.foldable && summary.ratePpm == 0 && summary.spreadMs == 0
    }

    /// The thin-reference bar (design 5.5): a large shift measured against fewer than NO_FIT_MIN_REFERENCE_CUES
    /// timings is dropped. Also read by the S4 diagnostics.
    static func thinReferenceDrops(_ summary: SubtitleCorrectionSummary, referenceCues: Int) -> Bool {
        let large = isUnmeasured(summary) || summary.shiftMs.magnitude > UInt64(C.AUTO_LARGE_SHIFT_MS)
        return large && referenceCues < C.NO_FIT_MIN_REFERENCE_CUES
    }

    /// Rule 1b: the zero write of the open list was not confirmed. The answer replaces what followed the reset:
    /// no attempt runs and nothing queued behind the reset writes or saves a timing; the subtitle is still
    /// mounted. "Use original timing" is undone (nothing ran, the corrected file stays). A failed restore keeps
    /// its rows (H1), and a state that already says this player cannot check, or a community shift that wrote a
    /// known value over the unknown one, runs the rest as listed. Anything else ends in original(playerCannot).
    private mutating func delayResetFailed() -> Effects {
        guard let open = openReset else { return [] }
        openReset = nil
        if let before = open.undo {
            state = before
            return []
        }
        switch state {
        case .original(.playerCannot), .original(.restoreFailed), .corrected(.community, _, _): return open.rest
        default: break
        }
        liveAttempt = nil
        let mounts = open.rest.filter {
            switch $0 {
            case .mountRaw, .reselect: true
            default: false
            }
        }
        automaticRequested = open.fromBack && context.settingOn
        return mounts + enterOriginal(.playerCannot)
    }

    // MARK: Rule 3 (community shift)

    private mutating func communityShift(_ ms: Int64) -> Effects {
        guard !communityShown, ms != 0, ms.magnitude <= UInt64(Self.handBoundMs) else { return [] }
        communityShiftMs = ms
        return applyCommunityShiftIfAllowed() ?? []
    }

    /// Shows the remembered community shift once per load, only from the three `original` reasons of rule 3
    /// and only when the setting, the remote gate and a player delay allow it.
    private mutating func applyCommunityShiftIfAllowed() -> Effects? {
        guard case .original(let reason) = state, Self.communityReasons.contains(reason),
              context.settingOn, context.communityGate, context.delayAvailable,
              !communityShown, let shift = communityShiftMs else { return nil }
        communityShown = true
        state = .corrected(source: .community, shiftMs: shift, foldable: true)
        return [.applyDelay(Double(shift) / 1000),
                .showNotice(SubtitleTimingLine(C.N_COMMUNITY, d: Self.delayText(ms: shift)))]
    }

    // MARK: Rule 4 (viewer changes)

    /// Where a hand change starts from: the effects that put the right file on screen first, the starting
    /// hand value and the base it keeps.
    private struct HandStart {
        let prefix: [SubtitleTimingEffect]
        let tenths: Int64
        let base: SubtitleTimingRecord.BaseKind
        let ratioId: String?
        let shiftMs: Int64
        let folded: Bool

        static let plain = HandStart(prefix: [], tenths: 0, base: .none, ratioId: nil, shiftMs: 0, folded: false)
    }

    private func handStart(for mount: SubtitleTimingMount) -> HandStart? {
        switch state {
        case .original, .noFit: return .plain
        case .checking: return HandStart(prefix: [.cancelAttempt], tenths: 0, base: .none, ratioId: nil, shiftMs: 0, folded: false)
        case .hand(let record):
            return record.handTenths.map {
                HandStart(prefix: [], tenths: $0, base: record.baseKind, ratioId: record.ratioId, shiftMs: record.baseShiftMs,
                          folded: record.folded)
            }
        case .corrected(.community, let shift, _):
            return HandStart(prefix: [], tenths: SubtitleTimingMath.tenths(fromMs: shift), base: .none, ratioId: nil,
                             shiftMs: shift, folded: true)
        case .corrected(.reference, let shift, true):
            let original = SubtitleMountID(subtitleKey: mount.subtitleKey, base: .original)
            return HandStart(prefix: [.reselect(original)], tenths: SubtitleTimingMath.tenths(fromMs: shift), base: .none,
                             ratioId: nil, shiftMs: shift, folded: true)
        case .corrected(.reference, let shift, false), .correctedRate(let shift):
            return HandStart(prefix: [.mountPrepared(subtitleKey: mount.subtitleKey, .engineCorrected)], tenths: 0,
                             base: .automatic, ratioId: nil, shiftMs: shift, folded: false)
        }
    }

    /// What the hand tools work against (design S3): the file a tool change applies to and the hand value it
    /// starts from, on the grid. The line tool lists that file's lines shifted by that value. Nil with nothing
    /// on screen or no player delay.
    var toolStart: (base: SubtitleMountBase, tenths: Int64)? {
        guard let mount = activeMount, context.delayAvailable, let start = handStart(for: mount) else { return nil }
        switch start.base {
        case .none: return (.original, start.tenths)
        case .automatic: return (.engineCorrected, start.tenths)
        case .ratio: return start.ratioId.flatMap(SubtitleFrameRatio.init(rawValue:)).map { (.ratio($0), start.tenths) }
        }
    }

    private mutating func viewerChange(deltaSeconds: Double, tool: SubtitleTimingTool?, measured: Bool = false) -> Effects {
        guard let mount = activeMount, context.delayAvailable,
              let delta = SubtitleTimingMath.tenths(fromSeconds: deltaSeconds),
              let start = handStart(for: mount) else { return [] }
        let (sum, overflow) = start.tenths.addingReportingOverflow(delta)
        guard !overflow, sum.magnitude <= UInt64(Self.handBoundTenths) else {
            return tool == nil ? [] : [.showNotice(SubtitleTimingLine(C.N_TOO_FAR))]
        }
        if measured && tool == .line { measuredOnThisMount = true }
        let record = Self.record(tenths: sum, base: start.base, ratioId: start.ratioId, shiftMs: start.shiftMs,
                                 folded: start.folded)
        enterHand(record)
        var effects = start.prefix + [.applyDelay(record.handSeconds)] + persist(record, for: mount, posting: true)
        if tool != nil {
            effects.append(.showNotice(SubtitleTimingLine(C.N_HAND, d: SubtitleTimingMath.delayText(tenths: sum))))
        }
        return effects
    }

    private mutating func chooseRatio(_ ratio: SubtitleFrameRatio?, anchoredTenths: Int64?) -> Effects {
        guard let mount = activeMount, mount.kind.isExternal, mount.preparesFiles else { return [] }
        guard let ratio else { return ratioOff(mount) }
        if case .hand(let current) = state, current.baseKind == .ratio, current.ratio == ratio { return [] }
        guard let start = ratioStart(for: mount) else { return [] }
        if let anchoredTenths {
            guard context.delayAvailable, toolStart?.base == .original,
                  anchoredTenths.magnitude <= UInt64(Self.handBoundTenths) else { return [] }
            measuredOnThisMount = true
        }
        let record = Self.record(tenths: anchoredTenths ?? start.tenths, base: .ratio, ratioId: ratio.rawValue,
                                 shiftMs: anchoredTenths == nil ? start.shiftMs : 0,
                                 folded: anchoredTenths == nil && start.folded)
        enterHand(record)
        return start.prefix + [.mountPrepared(subtitleKey: mount.subtitleKey, .ratio(ratio)), .applyDelay(record.handSeconds)]
            + persist(record, for: mount, posting: false)
    }

    /// A ratio retimes the original file, so an engine correction is not carried over; a hand value and a
    /// folded plain shift are.
    private func ratioStart(for mount: SubtitleTimingMount) -> HandStart? {
        switch state {
        case .corrected(.reference, _, false), .correctedRate: return .plain
        case .hand(let record) where record.baseKind == .automatic:
            return record.handTenths.map {
                HandStart(prefix: [], tenths: $0, base: .ratio, ratioId: nil, shiftMs: 0, folded: false)
            }
        default:
            return handStart(for: mount).map {
                HandStart(prefix: $0.prefix.filter { $0 == .cancelAttempt }, tenths: $0.tenths, base: .ratio,
                          ratioId: nil, shiftMs: $0.shiftMs, folded: $0.folded)
            }
        }
    }

    /// "Off" in the frame rate list: back to the original file with the same hand value, saved but not
    /// posted, since the value was set against the retimed file.
    private mutating func ratioOff(_ mount: SubtitleTimingMount) -> Effects {
        guard case .hand(let current) = state, current.baseKind == .ratio, let tenths = current.handTenths else { return [] }
        let record = Self.record(tenths: tenths, base: .none, ratioId: nil, shiftMs: current.baseShiftMs,
                                 folded: current.folded)
        enterHand(record)
        return [.reselect(SubtitleMountID(subtitleKey: mount.subtitleKey, base: .original)),
                .applyDelay(record.handSeconds)] + persist(record, for: mount, posting: false)
    }

    /// "Use original timing" from an automatic state: an explicit, protected zero on the original file.
    private mutating func useOriginal() -> Effects {
        guard let mount = activeMount else { return [] }
        switch state {
        case .corrected, .correctedRate: break
        default: return []
        }
        let record = Self.record(tenths: 0, base: .none, ratioId: nil, shiftMs: 0, folded: false)
        enterHand(record)
        let reselect: Effects = mount.kind.isExternal
            ? [.reselect(SubtitleMountID(subtitleKey: mount.subtitleKey, base: .original))] : []
        return [.resetDelay] + reselect + persist(record, for: mount, posting: true)
    }

    private mutating func enterHand(_ record: SubtitleTimingRecord) {
        liveAttempt = nil
        automaticRequested = false
        state = .hand(record)
    }

    /// Saves ordinary hand changes; posts only a plain value on the original file (H2, design 5.9).
    private func persist(_ record: SubtitleTimingRecord, for mount: SubtitleTimingMount, posting: Bool) -> Effects {
        guard !measuredOnThisMount else { return [] }
        let posts = posting && context.postsCommunity && mount.kind != .file && record.baseKind == .none && !record.folded
        let save: SubtitleTimingEffect = .save(subtitleKey: mount.subtitleKey, record)
        return posts ? [save, .postCommunity(record.handSeconds)] : [save]
    }

    // MARK: Rule 5 (back to automatic)

    private mutating func backToAutomatic() -> Effects {
        guard let mount = activeMount else { return [] }
        switch state {
        case .hand, .original(.restoreFailed): break
        default: return []
        }
        var effects: Effects = [.forget(subtitleKey: mount.subtitleKey), .resetDelay]
        if mount.kind.isExternal {
            effects.append(.reselect(SubtitleMountID(subtitleKey: mount.subtitleKey, base: .original)))
        }
        automaticRequested = context.settingOn
        return effects + attemptOrOriginal()
    }

    // MARK: Helpers

    private static func record(tenths: Int64, base: SubtitleTimingRecord.BaseKind, ratioId: String?, shiftMs: Int64,
                               folded: Bool) -> SubtitleTimingRecord {
        SubtitleTimingRecord(handSeconds: Double(tenths) / 10, baseKind: base, ratioId: ratioId, baseShiftMs: shiftMs,
                             folded: folded)
    }

    private static func delayText(ms: Int64) -> String {
        SubtitleTimingMath.delayText(tenths: SubtitleTimingMath.tenths(fromMs: ms))
    }
}

// MARK: - Timing page

extension SubtitleTimingMachine {
    var status: SubtitleTimingLine { Self.statusLine(for: state) }
    var statusText: String { status.text }

    func statusRows(delayAvailable: Bool, externalActive: Bool) -> [SubtitleTimingLine] {
        Self.statusRows(for: state, delayAvailable: delayAvailable, externalActive: externalActive)
    }

    func rows(settingOn: Bool, delayAvailable: Bool, externalActive: Bool) -> [SubtitleTimingRow] {
        Self.rows(for: state, settingOn: settingOn, delayAvailable: delayAvailable, externalActive: externalActive)
    }

    static func statusLine(for state: SubtitleTimingState) -> SubtitleTimingLine {
        typealias C = SubtitleTimingContract
        switch state {
        case .original(let reason): return SubtitleTimingLine(reason.statusCopy)
        case .checking: return SubtitleTimingLine(C.ST_CHECKING)
        case .noFit: return SubtitleTimingLine(C.ST_ORIGINAL_NOMATCH)
        case .correctedRate: return SubtitleTimingLine(C.ST_CORRECTED_RATE)
        case .corrected(.community, let shift, _): return SubtitleTimingLine(C.ST_COMMUNITY, d: delayText(ms: shift))
        case .corrected(.reference, let shift, _):
            guard shift.magnitude >= UInt64(C.NOTICE_MIN_SHIFT_MS) else { return SubtitleTimingLine(C.ST_IN_TIME) }
            return SubtitleTimingLine(C.ST_CORRECTED, d: delayText(ms: shift))
        case .hand(let record): return handLine(record)
        }
    }

    private static func handLine(_ record: SubtitleTimingRecord) -> SubtitleTimingLine {
        typealias C = SubtitleTimingContract
        let tenths = record.handTenths ?? 0
        let d = SubtitleTimingMath.delayText(tenths: tenths)
        switch record.baseKind {
        case .automatic: return SubtitleTimingLine(C.ST_HAND_ON_AUTO, d: d)
        case .ratio:
            guard let ratio = record.ratio else { return SubtitleTimingLine(C.ST_HAND, d: d) }
            return SubtitleTimingLine(C.ST_HAND_RATIO, d: d, label: ratio.label)
        case .none:
            return tenths == 0 ? SubtitleTimingLine(C.ST_HAND_ORIGINAL) : SubtitleTimingLine(C.ST_HAND, d: d)
        }
    }

    /// An embedded track on a player with no hand delay has fixed timing; otherwise the state's line.
    static func statusRows(for state: SubtitleTimingState, delayAvailable: Bool,
                           externalActive: Bool) -> [SubtitleTimingLine] {
        guard delayAvailable || externalActive else {
            return [SubtitleTimingLine(SubtitleTimingContract.ST_FIXED), SubtitleTimingLine(SubtitleTimingContract.ST_FIXED_HINT)]
        }
        return [statusLine(for: state)]
    }

    static func rows(for state: SubtitleTimingState, settingOn: Bool, delayAvailable: Bool,
                     externalActive: Bool) -> [SubtitleTimingRow] {
        guard delayAvailable || externalActive else { return [] }
        var rows: [SubtitleTimingRow] = []
        switch state {
        case .hand, .original(.restoreFailed): rows.append(settingOn ? .backToAutomatic : .removeHand)
        case .corrected, .correctedRate: rows.append(.useOriginal)
        case .original, .checking, .noFit: break
        }
        if delayAvailable { rows += SubtitleTimingRow.steps }
        if delayAvailable && externalActive { rows.append(.line) }
        if delayAvailable { rows.append(.tap) }
        if externalActive { rows.append(.ratio) }
        return rows
    }
}

// MARK: - Mount ledger

enum SubtitleMountDecision: Hashable, Sendable {
    /// The pair is already mounted in this load: select its track, add nothing.
    case reselect(trackID: Int)
    /// Mount a new file, then `record` its track id once the player reports it.
    case add
    /// The file or byte budget is spent: nothing is mounted and the active subtitle stays (N_SUB_LIMIT).
    case full
}

/// One mounted file per (subtitle key, base) per load (design 5.7). Players release files only at
/// teardown, so a pair already mounted is reselected and never added again, and app-mounted tracks are
/// recognised as variants so they never add rows to the subtitle list.
struct SubtitleMountLedger: Sendable {
    /// The Apple libmpv player limits (`MPVMetalViewController` automatic subtitle file reservation).
    static let appleMaxFiles = 128
    static let appleMaxBytes = 32 * 1024 * 1024

    let maxFiles: Int
    let maxBytes: Int
    private(set) var active: SubtitleMountID?
    private var tracks: [SubtitleMountID: Int] = [:]
    private var variantTracks: Set<Int> = []
    private var fileCount = 0
    private var byteCount = 0

    init(maxFiles: Int = appleMaxFiles, maxBytes: Int = appleMaxBytes) {
        self.maxFiles = maxFiles
        self.maxBytes = maxBytes
    }

    mutating func request(subtitleKey: String, base: SubtitleMountBase, bytes: Int) -> SubtitleMountDecision {
        let mount = SubtitleMountID(subtitleKey: subtitleKey, base: base)
        if let track = tracks[mount] {
            active = mount
            return .reselect(trackID: track)
        }
        let (total, overflow) = byteCount.addingReportingOverflow(bytes)
        guard bytes >= 0, !overflow, total <= maxBytes, fileCount < maxFiles else { return .full }
        return .add
    }

    /// Called after a successful mount with the player's track id; the pair becomes active. A failed mount
    /// is never recorded, so it never counts against the limits.
    mutating func record(id trackID: Int, for mount: SubtitleMountID, bytes: Int) {
        tracks[mount] = trackID
        variantTracks.insert(trackID)
        fileCount += 1
        let (total, overflow) = byteCount.addingReportingOverflow(max(0, bytes))
        byteCount = overflow ? Int.max : total
        active = mount
    }

    /// True for every app-mounted track, original base included.
    func isVariant(trackID: Int) -> Bool { variantTracks.contains(trackID) }
}
