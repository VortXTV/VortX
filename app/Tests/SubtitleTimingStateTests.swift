import Foundation

// Executable contract for the subtitle timing state machine and the mount ledger (design 5.2 to 5.4, 5.7
// and 5.10, task A2). Replays the shared transition, timing page and mount ledger vectors in order and
// checks the protection rules on every replayed step: H1 (no automatic event moves a hand timing), H2 (no
// automatic event saves or posts; a folded, ratio, automatic or own-file value is never posted), H5 and H6
// (the delay is reset before every non-hand mount and before every attempt). Pure Foundation: no player,
// network, saved data or engine. Called from SubtitleTimingMathTests.main (scripts/test-subtitle-timing-core.sh).

private typealias C = SubtitleTimingContract

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: @autoclosure () -> String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name())")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixture shapes

private struct SummaryFixture: Decodable {
    let shiftMs: Int64
    let ratePpm: Int32
    let spreadMs: Int64
    let foldable: Bool
    let confidence: UInt16
    var summary: SubtitleCorrectionSummary {
        SubtitleCorrectionSummary(shiftMs: shiftMs, ratePpm: ratePpm, spreadMs: spreadMs, foldable: foldable,
                                  confidence: confidence)
    }
}

private struct ContextFixture: Decodable {
    let settingOn: Bool
    let communityGate: Bool
    let playerCanCheck: Bool
    let delayAvailable: Bool
    let postsCommunity: Bool
    var context: SubtitleTimingContext {
        SubtitleTimingContext(settingOn: settingOn, communityGate: communityGate, playerCanCheck: playerCanCheck,
                              delayAvailable: delayAvailable, postsCommunity: postsCommunity)
    }
}

private struct EventFixture: Decodable {
    let type: String
    let subtitleKey: String?
    let kind: String?
    let eligible: Bool?
    let record: SubtitleTimingRecord?
    let attempt: Int?
    let verdict: String?
    let referenceCues: Int?
    let summary: SummaryFixture?
    let ms: Int64?
    let deltaSeconds: Double?
    let tool: String?
    let reason: String?
    let ratioId: String?
}

private struct EffectFixture: Decodable {
    let effect: String
    let subtitleKey: String?
    let seconds: Double?
    let attempt: Int?
    let base: String?
    let id: String?
    let d: String?
    let text: String?
    let record: SubtitleTimingRecord?
}

private struct StateFixture: Decodable {
    let kind: String
    let reason: String?
    let source: String?
    let shiftMs: Int64?
    let foldable: Bool?
    let handSeconds: Double?
    let baseKind: String?
    let ratioId: String?
    let baseShiftMs: Int64?
    let folded: Bool?
}

private struct StepFixture: Decodable {
    let event: EventFixture
    let effects: [EffectFixture]
    let state: StateFixture
    let status: String
    let statusText: String
}

private struct TransitionVector: Decodable {
    let id: String
    let covers: [String]
    let context: ContextFixture
    let steps: [StepFixture]
}

private struct PageExpectation: Decodable {
    let statusRows: [String]
    let rows: [String]
}

private struct PageVector: Decodable {
    let id: String
    let state: StateFixture
    let settingOn: Bool
    let delayAvailable: Bool
    let externalActive: Bool
    let expected: PageExpectation
}

/// A ledger expectation is an object, or a bare Bool for isVariant.
private struct LedgerExpectation: Decodable {
    let decision: String?
    let trackId: Int?
    let subtitleKey: String?
    let base: String?
    let flag: Bool?

    private enum Keys: String, CodingKey { case decision, trackId, subtitleKey, base }

    init(from decoder: any Decoder) throws {
        if let flag = try? decoder.singleValueContainer().decode(Bool.self) {
            self.flag = flag
            decision = nil
            trackId = nil
            subtitleKey = nil
            base = nil
            return
        }
        let container = try decoder.container(keyedBy: Keys.self)
        flag = nil
        decision = try container.decodeIfPresent(String.self, forKey: .decision)
        trackId = try container.decodeIfPresent(Int.self, forKey: .trackId)
        subtitleKey = try container.decodeIfPresent(String.self, forKey: .subtitleKey)
        base = try container.decodeIfPresent(String.self, forKey: .base)
    }
}

private struct LedgerOp: Decodable {
    let op: String
    let subtitleKey: String?
    let base: String?
    let bytes: Int?
    let trackId: Int?
    let expect: LedgerExpectation?
}

private struct LedgerVector: Decodable {
    let id: String
    let platform: String
    let maxFiles: Int
    let maxBytes: Int
    let ops: [LedgerOp]
}

private struct StateVectorsFile: Decodable {
    let transitions: [TransitionVector]
    let timingPage: [PageVector]
    let mountLedger: [LedgerVector]
    let requiredCoverage: [String]
}

private struct RecordPersistence: Decodable {
    let recordFields: [String]
    let baseKinds: [String]
}

private struct StateContractFile: Decodable {
    let persistence: RecordPersistence
}

// MARK: - Canonical descriptions (the same text for the machine's output and the fixture's expectation)

private func milliseconds(_ seconds: Double?) -> String {
    guard let seconds, seconds.isFinite, abs(seconds) < 1e12 else { return "nonFinite" }
    return String(Int64((seconds * 1000).rounded()))
}

private func describe(hand: Double?, base: String?, ratio: String?, shift: Int64?, folded: Bool?) -> String {
    "\(milliseconds(hand))ms,\(base ?? "?"),\(ratio ?? "nil"),\(shift.map(String.init) ?? "?"),\(folded.map(String.init) ?? "?")"
}

private func describe(_ record: SubtitleTimingRecord?) -> String {
    guard let record else { return "noRecord" }
    return describe(hand: record.handSeconds, base: record.baseKind.rawValue, ratio: record.ratioId,
                    shift: record.baseShiftMs, folded: record.folded)
}

private func describe(_ state: SubtitleTimingState) -> String {
    switch state {
    case .original(let reason): "original(\(reason.rawValue))"
    case .checking: "checking"
    case .corrected(.reference, let shift, let foldable): "corrected(reference,\(shift),\(foldable))"
    case .corrected(.community, let shift, let foldable): "corrected(community,\(shift)\(foldable ? "" : ",notFoldable"))"
    case .correctedRate(let shift): "correctedRate(\(shift))"
    case .hand(let record): "hand(\(describe(record)))"
    case .noFit: "noFit"
    }
}

private func describe(_ fixture: StateFixture) -> String {
    let shift = fixture.shiftMs.map(String.init) ?? "?"
    switch fixture.kind {
    case "original": return "original(\(fixture.reason ?? "?"))"
    case "corrected" where fixture.source == "community":
        return "corrected(community,\(shift)\(fixture.foldable == false ? ",notFoldable" : ""))"
    case "corrected": return "corrected(\(fixture.source ?? "?"),\(shift),\(fixture.foldable.map(String.init) ?? "?"))"
    case "correctedRate": return "correctedRate(\(shift))"
    case "hand":
        return "hand(\(describe(hand: fixture.handSeconds, base: fixture.baseKind, ratio: fixture.ratioId, shift: fixture.baseShiftMs, folded: fixture.folded)))"
    default: return fixture.kind
    }
}

private func describe(_ effect: SubtitleTimingEffect) -> String {
    switch effect {
    case .cancelAttempt: "cancelAttempt"
    case .resetDelay: "resetDelay"
    case .applyDelay(let seconds): "applyDelay(\(milliseconds(seconds)))"
    case .mountRaw(let key): "mountRaw(\(key))"
    case .mountPrepared(let key, let base): "mountPrepared(\(key),\(base.mountBase.token))"
    case .reselect(let mount): "reselect(\(mount.subtitleKey),\(mount.base.token))"
    case .startAttempt(let key, let attempt): "startAttempt(\(key),\(attempt))"
    case .showNotice(let notice): "showNotice(\(notice.id),\(notice.d ?? "-"),\(notice.text))"
    case .save(let key, let record): "save(\(key),\(describe(record)))"
    case .forget(let key): "forget(\(key))"
    case .postCommunity(let seconds): "postCommunity(\(milliseconds(seconds)))"
    }
}

private func describe(_ fixture: EffectFixture) -> String {
    let key = fixture.subtitleKey ?? "?"
    switch fixture.effect {
    case "applyDelay", "postCommunity": return "\(fixture.effect)(\(milliseconds(fixture.seconds)))"
    case "mountRaw", "forget": return "\(fixture.effect)(\(key))"
    case "mountPrepared", "reselect": return "\(fixture.effect)(\(key),\(fixture.base ?? "?"))"
    case "startAttempt": return "startAttempt(\(key),\(fixture.attempt.map(String.init) ?? "?"))"
    case "showNotice": return "showNotice(\(fixture.id ?? "?"),\(fixture.d ?? "-"),\(fixture.text ?? "?"))"
    case "save": return "save(\(key),\(describe(fixture.record)))"
    default: return fixture.effect
    }
}

// MARK: - Fixture to machine input

private func makeEvent(_ fixture: EventFixture) -> SubtitleTimingEvent? {
    switch fixture.type {
    case "load": return .load
    case "subtitleOff": return .subtitleOff
    case "delayResetFailed": return .delayResetFailed
    case "useOriginal": return .useOriginal
    case "backToAutomatic": return .backToAutomatic
    case "mount":
        guard let key = fixture.subtitleKey, let kind = fixture.kind.flatMap(SubtitleMountKind.init(rawValue:)),
              let eligible = fixture.eligible else { return nil }
        return .mount(SubtitleTimingMount(subtitleKey: key, kind: kind, eligible: eligible, record: fixture.record))
    case "verdict":
        guard let attempt = fixture.attempt, let result = makeResult(fixture) else { return nil }
        return .verdict(attempt: attempt, result)
    case "communityShift": return fixture.ms.map { .communityShift(ms: $0) }
    case "step": return fixture.deltaSeconds.map { .step(deltaSeconds: $0) }
    case "toolDelta":
        guard let tool = fixture.tool.flatMap(SubtitleTimingTool.init(rawValue:)), let delta = fixture.deltaSeconds else {
            return nil
        }
        return .toolDelta(tool, deltaSeconds: delta)
    case "toolRefused":
        switch fixture.reason {
        case "N_TAPS_APART": return .toolRefused(.tapsApart)
        case "N_TOO_FAR": return .toolRefused(.tooFar)
        default: return nil
        }
    case "chooseRatio":
        guard let id = fixture.ratioId else { return .chooseRatio(nil) }
        return SubtitleFrameRatio(rawValue: id).map { .chooseRatio($0) }
    default: return nil
    }
}

private func makeResult(_ fixture: EventFixture) -> SubtitleAttemptResult? {
    switch fixture.verdict {
    case "corrected":
        guard let summary = fixture.summary, let cues = fixture.referenceCues else { return nil }
        return .corrected(summary.summary, referenceCues: cues)
    case "rejected": return fixture.referenceCues.map { .rejected(referenceCues: $0) }
    case "noReference": return .noReference
    case "playerCannot": return .playerCannot
    case "engineUnavailable": return .engineUnavailable
    case "notEligible": return .notEligible
    default: return nil
    }
}

private func makeState(_ fixture: StateFixture) -> SubtitleTimingState? {
    switch fixture.kind {
    case "original": return fixture.reason.flatMap(SubtitleOriginalReason.init(rawValue:)).map { .original($0) }
    case "checking": return .checking
    case "noFit": return .noFit
    case "correctedRate": return fixture.shiftMs.map { .correctedRate(shiftMs: $0) }
    case "corrected":
        guard let source = fixture.source.flatMap(SubtitleCorrectionSource.init(rawValue:)), let shift = fixture.shiftMs else {
            return nil
        }
        return .corrected(source: source, shiftMs: shift, foldable: fixture.foldable ?? (source == .community))
    case "hand":
        guard let hand = fixture.handSeconds, let base = fixture.baseKind.flatMap(SubtitleTimingRecord.BaseKind.init(rawValue:)),
              let shift = fixture.baseShiftMs, let folded = fixture.folded else { return nil }
        return .hand(SubtitleTimingRecord(handSeconds: hand, baseKind: base, ratioId: fixture.ratioId, baseShiftMs: shift,
                                          folded: folded))
    default: return nil
    }
}

private func makeBase(_ token: String?) -> SubtitleMountBase? { token.flatMap(SubtitleMountBase.init(token:)) }

// MARK: - Effect and state predicates

private func isProtected(_ state: SubtitleTimingState) -> Bool {
    switch state {
    case .hand, .original(.restoreFailed): true
    default: false
    }
}

private func isHand(_ state: SubtitleTimingState) -> Bool {
    if case .hand = state { return true }
    return false
}

private func isAutomatic(_ event: SubtitleTimingEvent) -> Bool {
    switch event {
    case .load, .mount, .verdict, .delayResetFailed, .communityShift, .subtitleOff: true
    default: false
    }
}

private func isSaveOrPost(_ effect: SubtitleTimingEffect) -> Bool {
    switch effect {
    case .save, .postCommunity: true
    default: false
    }
}

private func isMountOrAttempt(_ effect: SubtitleTimingEffect) -> Bool {
    switch effect {
    case .mountRaw, .startAttempt: true
    default: false
    }
}

private func isStartAttempt(_ effect: SubtitleTimingEffect) -> Bool {
    if case .startAttempt = effect { return true }
    return false
}

private func isRejectedWithFullReference(_ event: SubtitleTimingEvent) -> Bool {
    if case .verdict(_, .rejected(let cues)) = event { return cues >= C.NO_FIT_MIN_REFERENCE_CUES }
    return false
}

private let appleLibmpv = SubtitleTimingContext(settingOn: true, communityGate: true, playerCanCheck: true,
                                                delayAvailable: true, postsCommunity: true)

// MARK: - Runner

enum SubtitleTimingStateTests {
    /// Replays the state machine, timing page and mount ledger vectors; returns this file's check counts.
    @MainActor static func run(vectorsData: Data, contractData: Data) throws -> (checks: Int, failures: Int) {
        let vectors = try JSONDecoder().decode(StateVectorsFile.self, from: vectorsData)
        let contract = try JSONDecoder().decode(StateContractFile.self, from: contractData)

        group("saved record shape mirrors the shared contract") { checkRecordShape(contract.persistence) }
        group("transition vectors replay in order with H1, H2, H5 and H6 held") {
            check("transition vectors are present", !vectors.transitions.isEmpty)
            vectors.transitions.forEach(replay)
        }
        group("every required transition is covered") {
            let covered = Set(vectors.transitions.flatMap(\.covers))
            let missing = Set(vectors.requiredCoverage).subtracting(covered).sorted()
            check("required coverage is covered (missing: \(missing))", missing.isEmpty)
        }
        group("timing page vectors") { vectors.timingPage.forEach(checkPage) }
        group("status lines and rows use contract copy") { checkCopyUse() }
        group("mount ledger vectors (any and apple)") {
            let apple = vectors.mountLedger.filter { $0.platform == "any" || $0.platform == "apple" }
            check("an Apple limit vector exists", apple.contains { $0.platform == "apple" })
            apple.forEach(replayLedger)
        }
        group("mount ledger defaults are the Apple player limits") { checkLedgerDefaults(vectors.mountLedger) }
        group("mount bases round trip their tokens") { checkBaseTokens() }
        group("a hand value is never cleared for its own subtitle") { checkHandKeptForItsSubtitle() }
        group("saved records that cannot be restored fail closed") { checkUnrestorableRecords() }
        group("viewer events outside their states change nothing") { checkIgnoredViewerEvents() }
        group("community shifts outside the bound are ignored") { checkCommunityBounds() }
        group("an unmeasured correction is never shown as a number") { checkUnmeasuredCorrection() }
        group("mount ledger refuses invalid sizes") { checkLedgerEdges() }
        return (checks, failures)
    }

    // MARK: Record shape

    @MainActor private static func checkRecordShape(_ persistence: RecordPersistence) {
        let record = SubtitleTimingRecord(handSeconds: 1.5, baseKind: .ratio, ratioId: "r25_24", baseShiftMs: 1200,
                                          folded: true)
        let encoded = (try? JSONEncoder().encode(record)) ?? Data()
        let keys = Set(((try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] ?? [:]).keys)
        let shared = Set(persistence.recordFields).subtracting(["updated"])
        check("record fields \(keys.sorted()) are the shared fields without the clock \(shared.sorted())", keys == shared)
        check("record base kinds", SubtitleTimingRecord.BaseKind.allCases.map(\.rawValue) == persistence.baseKinds)
        check("record round trips", (try? JSONDecoder().decode(SubtitleTimingRecord.self, from: encoded)) == record)
    }

    // MARK: Transitions

    /// The list a reset failure answers (vectors conventions.stateMachine): opened by a list with resetDelay,
    /// kept across a community shift and a verdict that is not accepted, closed by anything else.
    private struct ResetOpener {
        let event: SubtitleTimingEvent
        let before: SubtitleTimingState
        let rest: [SubtitleTimingEffect]
    }

    @MainActor private static func replay(_ vector: TransitionVector) {
        var machine = SubtitleTimingMachine(context: vector.context.context)
        var open: ResetOpener?
        for (index, step) in vector.steps.enumerated() {
            let label = "\(vector.id) step \(index + 1) \(step.event.type)"
            guard let event = makeEvent(step.event) else {
                check("\(label) is a known event", false)
                return
            }
            let before = machine.state
            var accepted = false
            if case .verdict(let attempt, _) = event { accepted = before == .checking && attempt == machine.pendingAttempt }
            let effects = machine.apply(event)
            if event == .delayResetFailed {
                checkResetFailure(label, open: open, before: before, after: machine.state, effects: effects,
                                  attempt: machine.pendingAttempt)
            }
            var keepsOpen = false
            if case .communityShift = event { keepsOpen = true }
            if case .verdict = event, !accepted { keepsOpen = true }
            if !keepsOpen { open = nil }
            if let reset = effects.firstIndex(of: .resetDelay) {
                open = ResetOpener(event: event, before: before, rest: Array(effects[(reset + 1)...]))
            }
            let actual = effects.map(describe)
            let expected = step.effects.map(describe)
            check("\(label) effects \(actual) == \(expected)", actual == expected)
            check("\(label) state \(describe(machine.state)) == \(describe(step.state))",
                  describe(machine.state) == describe(step.state))
            check("\(label) status \(machine.status.id) == \(step.status)", machine.status.id == step.status)
            check("\(label) status text \"\(machine.statusText)\"", machine.statusText == step.statusText)
            checkProtection(label, event: event, before: before, after: machine.state, effects: effects,
                            kind: machine.activeMount?.kind)
        }
    }

    @MainActor private static func checkProtection(_ label: String, event: SubtitleTimingEvent, before: SubtitleTimingState,
                                                   after: SubtitleTimingState, effects: [SubtitleTimingEffect],
                                                   kind: SubtitleMountKind?) {
        if isAutomatic(event) {
            check("\(label) H2: an automatic event saves and posts nothing", !effects.contains(where: isSaveOrPost))
        }
        switch event {
        // A reset failure answers the viewer's or the mount's own list (checked in checkResetFailure).
        case .verdict, .communityShift:
            if isProtected(before) {
                check("\(label) H1: an automatic event leaves a hand timing alone", effects.isEmpty && after == before)
            }
        default: break
        }
        for (index, effect) in effects.enumerated() {
            guard case .postCommunity(let seconds) = effect else { continue }
            var posted = false
            if index > 0, case .save(_, let record) = effects[index - 1] {
                posted = record.baseKind == .none && !record.folded && record.handSeconds == seconds
            }
            check("\(label) H2: only a plain hand value on the original file is posted", posted && kind != .file)
        }
        if case .mount = event, !isHand(after) {
            let reset = effects.firstIndex(of: .resetDelay)
            let later = effects.indices.filter { isMountOrAttempt(effects[$0]) }
            check("\(label) H6: the delay is reset before the mount and the attempt",
                  reset != nil && later.allSatisfy { $0 > (reset ?? Int.max) })
        }
        if let start = effects.firstIndex(where: isStartAttempt) {
            check("\(label) H5: the delay is reset before an attempt starts", effects[..<start].contains(.resetDelay))
        }
        if case .noFit = after, before != .noFit {
            check("\(label) only a rejection against a full reference is a no fit", isRejectedWithFullReference(event))
        }
    }

    /// Rule 1b for every list that resets the delay: an unconfirmed zero write never leaves an attempt running and
    /// never writes or saves a timing of its own. "Use original timing" is undone; a failed restore keeps its rows
    /// (H1); otherwise the subtitle ends in original(playerCannot), or in a community shift that replaced the
    /// unknown delay. With no such list open it changes nothing.
    @MainActor private static func checkResetFailure(_ label: String, open: ResetOpener?, before: SubtitleTimingState,
                                                     after: SubtitleTimingState, effects: [SubtitleTimingEffect],
                                                     attempt: Int?) {
        guard let open else {
            check("\(label) a stale reset failure changes nothing", effects.isEmpty && after == before)
            return
        }
        let ownWork = effects.contains {
            switch $0 {
            case .startAttempt, .save, .forget, .resetDelay: true
            default: false
            }
        }
        check("\(label) a reset failure starts, saves and resets nothing", !ownWork && attempt == nil)
        let mounts = effects.filter {
            switch $0 {
            case .mountRaw, .reselect, .mountPrepared: true
            default: false
            }
        }
        check("\(label) a reset failure mounts only what its list was about to mount",
              mounts.allSatisfy(open.rest.contains))
        if open.event == .useOriginal {
            check("\(label) Use original timing is undone", effects.isEmpty && after == open.before)
        } else if before == .original(.restoreFailed) {
            let writes = effects.contains {
                switch $0 {
                case .applyDelay: true
                default: false
                }
            }
            check("\(label) a failed restore keeps its rows", after == before && !writes)
        } else {
            var community = false
            if case .corrected(.community, _, _) = after { community = true }
            check("\(label) a reset failure ends in original(playerCannot)", after == .original(.playerCannot) || community)
        }
    }

    // MARK: Timing page

    @MainActor private static func checkPage(_ vector: PageVector) {
        guard let state = makeState(vector.state) else {
            check("\(vector.id) state decodes", false)
            return
        }
        let status = SubtitleTimingMachine.statusRows(for: state, delayAvailable: vector.delayAvailable,
                                                      externalActive: vector.externalActive).map(\.id)
        let rows = SubtitleTimingMachine.rows(for: state, settingOn: vector.settingOn, delayAvailable: vector.delayAvailable,
                                              externalActive: vector.externalActive).map(\.rawValue)
        check("\(vector.id) status rows \(status) == \(vector.expected.statusRows)", status == vector.expected.statusRows)
        check("\(vector.id) rows \(rows) == \(vector.expected.rows)", rows == vector.expected.rows)
    }

    @MainActor private static func checkCopyUse() {
        for row in SubtitleTimingRow.allCases {
            check("\(row.rawValue) is contract copy", row.copy.id == row.rawValue
                  && C.allCopy.contains(row.copy) && [.row, .stepLabel].contains(row.copy.role))
        }
        let steps: [SubtitleTimingRow: Double] = [
            .stepEarlierCoarse: -C.HAND_STEP_COARSE_S, .stepLaterCoarse: C.HAND_STEP_COARSE_S,
            .stepEarlierFine: -C.HAND_STEP_FINE_S, .stepLaterFine: C.HAND_STEP_FINE_S,
        ]
        for row in SubtitleTimingRow.allCases {
            check("\(row.rawValue) step size", row.stepSeconds == steps[row])
        }
        let states: [SubtitleTimingState] = [
            .original(.none), .original(.settingOff), .original(.noReference), .original(.playerCannot),
            .original(.engineUnavailable), .original(.notEligible), .original(.restoreFailed), .checking, .noFit,
            .corrected(source: .reference, shiftMs: -299, foldable: true),
            .corrected(source: .reference, shiftMs: 120_000, foldable: false),
            .corrected(source: .community, shiftMs: -120_000, foldable: true), .correctedRate(shiftMs: 0),
            .hand(SubtitleTimingRecord(handSeconds: -120, baseKind: .ratio, ratioId: "r23976_25", baseShiftMs: 0, folded: false)),
            .hand(SubtitleTimingRecord(handSeconds: 120, baseKind: .automatic, ratioId: nil, baseShiftMs: 430, folded: false)),
            .hand(SubtitleTimingRecord(handSeconds: 0, baseKind: .none, ratioId: nil, baseShiftMs: 1200, folded: true)),
        ]
        for state in states {
            let line = SubtitleTimingMachine.statusLine(for: state)
            check("\(describe(state)) status is a status line", line.copy.role == .status && C.allCopy.contains(line.copy))
            check("\(describe(state)) status fits", line.text.unicodeScalars.count <= C.STATUS_MAX_CHARS)
            check("\(describe(state)) status is filled", !line.text.contains("{"))
        }
        check("a small negative correction is in time",
              SubtitleTimingMachine.statusLine(for: states[9]).id == C.ST_IN_TIME.id)
    }

    // MARK: Mount ledger

    @MainActor private static func replayLedger(_ vector: LedgerVector) {
        var ledger = SubtitleMountLedger(maxFiles: vector.maxFiles, maxBytes: vector.maxBytes)
        for (index, op) in vector.ops.enumerated() {
            let label = "\(vector.id) op \(index + 1) \(op.op)"
            switch op.op {
            case "request":
                guard let key = op.subtitleKey, let base = makeBase(op.base), let bytes = op.bytes else {
                    check("\(label) decodes", false)
                    continue
                }
                let decision = ledger.request(subtitleKey: key, base: base, bytes: bytes)
                let expected: SubtitleMountDecision? = switch op.expect?.decision {
                case "add": .add
                case "full": .full
                case "reselect": op.expect?.trackId.map { .reselect(trackID: $0) }
                default: nil
                }
                check("\(label) \(decision) == \(String(describing: expected))", decision == expected)
            case "record":
                guard let key = op.subtitleKey, let base = makeBase(op.base), let track = op.trackId, let bytes = op.bytes else {
                    check("\(label) decodes", false)
                    continue
                }
                ledger.record(id: track, for: SubtitleMountID(subtitleKey: key, base: base), bytes: bytes)
            case "active":
                let expected = op.expect.flatMap { expect in
                    makeBase(expect.base).flatMap { base in expect.subtitleKey.map { SubtitleMountID(subtitleKey: $0, base: base) } }
                }
                check("\(label) \(String(describing: ledger.active))", expected != nil && ledger.active == expected)
            case "isVariant":
                check("\(label) track \(op.trackId ?? -1)", op.trackId.map(ledger.isVariant(trackID:)) == op.expect?.flag)
            default:
                check("\(label) is a known ledger op", false)
            }
        }
    }

    @MainActor private static func checkLedgerDefaults(_ vectors: [LedgerVector]) {
        let ledger = SubtitleMountLedger()
        check("default file limit", ledger.maxFiles == SubtitleMountLedger.appleMaxFiles && ledger.maxFiles == 128)
        check("default byte limit", ledger.maxBytes == SubtitleMountLedger.appleMaxBytes && ledger.maxBytes == 32 * 1024 * 1024)
        check("the Apple limit vector uses the Apple limits", vectors.filter { $0.platform == "apple" }.allSatisfy {
            $0.maxFiles == SubtitleMountLedger.appleMaxFiles && $0.maxBytes == SubtitleMountLedger.appleMaxBytes
        })
        let path = "app/Sources/Player/MPVMetalViewController.swift"
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            check("\(path) is readable from the repository root", false)
            return
        }
        check("the libmpv player keeps the same file limit",
              source.contains("maximumAutomaticSubtitleFileCount = \(SubtitleMountLedger.appleMaxFiles)"))
        check("the libmpv player keeps the same byte limit",
              source.contains("maximumAutomaticSubtitleRetainedBytes = 32 * 1024 * 1024"))
    }

    @MainActor private static func checkBaseTokens() {
        var bases: [SubtitleMountBase] = [.original, .engineCorrected]
        bases += SubtitleFrameRatio.allCases.map { .ratio($0) }
        check("eight bases per subtitle", bases.count == C.MOUNT_BASES_PER_SUBTITLE)
        for base in bases {
            check("\(base.token) round trips", SubtitleMountBase(token: base.token) == base)
        }
        check("ratio token", SubtitleMountBase.ratio(.r25_24).token == "ratio:r25_24")
        check("unknown tokens are refused", SubtitleMountBase(token: "ratio:r30_25") == nil
              && SubtitleMountBase(token: "ratio:") == nil && SubtitleMountBase(token: "corrected") == nil)
        check("prepared bases", SubtitlePreparedBase.engineCorrected.mountBase == .engineCorrected
              && SubtitlePreparedBase.ratio(.r24_25).mountBase == .ratio(.r24_25))
    }

    @MainActor private static func checkLedgerEdges() {
        var ledger = SubtitleMountLedger(maxFiles: 4, maxBytes: 1000)
        check("negative bytes are refused", ledger.request(subtitleKey: "addon:A", base: .original, bytes: -1) == .full)
        check("overflowing bytes are refused", ledger.request(subtitleKey: "addon:A", base: .original, bytes: Int.max) == .full)
        check("nothing is a variant before a mount", !ledger.isVariant(trackID: 1) && ledger.active == nil)
        check("a file at the byte bound is admitted", ledger.request(subtitleKey: "addon:A", base: .original, bytes: 1000) == .add)
        ledger.record(id: 7, for: SubtitleMountID(subtitleKey: "addon:A", base: .original), bytes: 1000)
        check("a recorded pair is active and a variant", ledger.active == SubtitleMountID(subtitleKey: "addon:A", base: .original)
              && ledger.isVariant(trackID: 7))
        check("a refused request leaves the active pair",
              ledger.request(subtitleKey: "addon:B", base: .original, bytes: 1) == .full
              && ledger.active == SubtitleMountID(subtitleKey: "addon:A", base: .original))
    }

    // MARK: Hand protection (Apple twin of the Android invariant)

    @MainActor private static func checkHandKeptForItsSubtitle() {
        let record = SubtitleTimingRecord(handSeconds: 2, baseKind: .none, ratioId: nil, baseShiftMs: 0, folded: false)
        let a = SubtitleTimingMount(subtitleKey: "addon:A", kind: .addon, eligible: true, record: record)
        let b = SubtitleTimingMount(subtitleKey: "addon:B", kind: .addon, eligible: true, record: nil)
        let contexts: [(String, SubtitleTimingContext)] = [
            ("libmpv", appleLibmpv),
            ("setting off", SubtitleTimingContext(settingOn: false, communityGate: true, playerCanCheck: true,
                                                  delayAvailable: true, postsCommunity: true)),
            ("player cannot check", SubtitleTimingContext(settingOn: true, communityGate: true, playerCanCheck: false,
                                                          delayAvailable: true, postsCommunity: false)),
        ]
        let summary = SubtitleCorrectionSummary(shiftMs: 1500, ratePpm: 0, spreadMs: 0, foldable: true, confidence: 920)
        let automatic: [SubtitleTimingEvent] = [
            .verdict(attempt: 1, .corrected(summary, referenceCues: 200)), .verdict(attempt: 0, .rejected(referenceCues: 300)),
            .communityShift(ms: 1200), .delayResetFailed, .verdict(attempt: 1, .engineUnavailable),
        ]
        let restore: [SubtitleTimingEffect] = [.cancelAttempt, .mountRaw(subtitleKey: "addon:A"), .applyDelay(2)]
        for (name, context) in contexts {
            var machine = SubtitleTimingMachine(context: context)
            check("\(name): the record is applied without a reset", machine.apply(.mount(a)) == restore)
            for event in automatic {
                check("\(name): \(event) changes nothing", machine.apply(event).isEmpty && machine.state == .hand(record))
            }
            _ = machine.apply(.mount(b))
            check("\(name): back on its own subtitle the value is applied again", machine.apply(.mount(a)) == restore)
            check("\(name): and kept", machine.state == .hand(record))
        }
    }

    // MARK: Fail-closed inputs outside the shared vectors

    @MainActor private static func checkUnrestorableRecords() {
        func record(_ hand: Double, _ base: SubtitleTimingRecord.BaseKind, _ ratio: String? = nil) -> SubtitleTimingRecord {
            SubtitleTimingRecord(handSeconds: hand, baseKind: base, ratioId: ratio, baseShiftMs: 0, folded: false)
        }
        let failed: SubtitleTimingEffect = .showNotice(SubtitleTimingLine(C.N_RESTORE_FAILED))
        let cases: [(String, SubtitleMountKind, SubtitleTimingRecord, SubtitleTimingContext)] = [
            ("a value that is not a number", .addon, record(.nan, .none), appleLibmpv),
            ("a value past the hand bound", .pool, record(120.1, .none), appleLibmpv),
            ("an unknown ratio", .addon, record(0.5, .ratio, "r30_25"), appleLibmpv),
            ("a ratio without an id", .addon, record(0.5, .ratio), appleLibmpv),
            ("a ratio on an embedded track", .embedded, record(0.5, .ratio, "r25_24"), appleLibmpv),
            ("a delay on a player without one", .file, record(0.5, .none), SubtitleTimingContext(settingOn: true,
                communityGate: true, playerCanCheck: true, delayAvailable: false, postsCommunity: true)),
        ]
        for (name, kind, saved, context) in cases {
            var machine = SubtitleTimingMachine(context: context)
            let key = kind == .embedded ? "embedded:eng.t1" : "addon:A"
            let effects = machine.apply(.mount(SubtitleTimingMount(subtitleKey: key, kind: kind, eligible: true, record: saved)))
            var expected: [SubtitleTimingEffect] = [.cancelAttempt, .resetDelay]
            if kind != .embedded { expected.append(.mountRaw(subtitleKey: key)) }
            expected.append(failed)
            check("\(name) is not restored: \(effects.map(describe))", effects == expected)
            check("\(name) leaves restoreFailed", machine.state == .original(.restoreFailed))
        }
        var machine = SubtitleTimingMachine(context: SubtitleTimingContext(settingOn: true, communityGate: true,
            playerCanCheck: true, delayAvailable: false, postsCommunity: true))
        let zero = record(0, .none)
        check("an explicit zero needs no delay to be restored",
              machine.apply(.mount(SubtitleTimingMount(subtitleKey: "addon:A", kind: .addon, eligible: true, record: zero)))
              == [.cancelAttempt, .mountRaw(subtitleKey: "addon:A"), .applyDelay(0)] && machine.state == .hand(zero))
        check("no step without a delay", machine.apply(.step(deltaSeconds: 0.5)).isEmpty && machine.state == .hand(zero))
    }

    @MainActor private static func checkIgnoredViewerEvents() {
        var idle = SubtitleTimingMachine(context: appleLibmpv)
        let viewer: [SubtitleTimingEvent] = [
            .step(deltaSeconds: 0.5), .toolDelta(.line, deltaSeconds: 1), .chooseRatio(.r25_24), .chooseRatio(nil),
            .useOriginal, .backToAutomatic, .delayResetFailed,
        ]
        for event in viewer {
            check("with no subtitle \(event) changes nothing", idle.apply(event).isEmpty && idle.state == .original(.none))
        }
        var machine = SubtitleTimingMachine(context: appleLibmpv)
        _ = machine.apply(.mount(SubtitleTimingMount(subtitleKey: "addon:A", kind: .addon, eligible: true, record: nil)))
        _ = machine.apply(.verdict(attempt: 1, .noReference))
        check("use original outside a correction changes nothing", machine.apply(.useOriginal).isEmpty)
        check("back to automatic outside a hand timing changes nothing", machine.apply(.backToAutomatic).isEmpty)
        check("Off with no ratio changes nothing", machine.apply(.chooseRatio(nil)).isEmpty)
        check("a step that is not a number changes nothing", machine.apply(.step(deltaSeconds: .nan)).isEmpty
              && machine.state == .original(.noReference))
        _ = machine.apply(.chooseRatio(.r24_25))
        check("choosing the ratio in use again changes nothing", machine.apply(.chooseRatio(.r24_25)).isEmpty)
        var embedded = SubtitleTimingMachine(context: appleLibmpv)
        _ = embedded.apply(.mount(SubtitleTimingMount(subtitleKey: "embedded:eng.t1", kind: .embedded, eligible: false,
                                                      record: nil)))
        check("no frame rate fix for an embedded track", embedded.apply(.chooseRatio(.r25_24)).isEmpty
              && embedded.state == .original(.notEligible))
    }

    @MainActor private static func checkCommunityBounds() {
        var machine = SubtitleTimingMachine(context: SubtitleTimingContext(settingOn: true, communityGate: true,
            playerCanCheck: false, delayAvailable: true, postsCommunity: false))
        _ = machine.apply(.mount(SubtitleTimingMount(subtitleKey: "pool:p1", kind: .pool, eligible: true, record: nil)))
        check("a zero shift is ignored", machine.apply(.communityShift(ms: 0)).isEmpty)
        check("a shift past the hand bound is ignored", machine.apply(.communityShift(ms: 120_001)).isEmpty
              && machine.state == .original(.playerCannot))
        check("a shift at the bound is applied", machine.apply(.communityShift(ms: -120_000)).first == .applyDelay(-120))
        var noDelay = SubtitleTimingMachine(context: SubtitleTimingContext(settingOn: true, communityGate: true,
            playerCanCheck: false, delayAvailable: false, postsCommunity: false))
        _ = noDelay.apply(.mount(SubtitleTimingMount(subtitleKey: "pool:p1", kind: .pool, eligible: true, record: nil)))
        check("no community shift without a delay", noDelay.apply(.communityShift(ms: 1200)).isEmpty)
    }

    @MainActor private static func checkUnmeasuredCorrection() {
        let unmeasured = SubtitleCorrectionSummary(shiftMs: 0, ratePpm: 0, spreadMs: 0, foldable: false, confidence: 900)
        let mount = SubtitleTimingMount(subtitleKey: "addon:A", kind: .addon, eligible: true, record: nil)
        var thin = SubtitleTimingMachine(context: appleLibmpv)
        _ = thin.apply(.mount(mount))
        let dropped = thin.apply(.verdict(attempt: 1, .corrected(unmeasured, referenceCues: 39)))
        check("against a thin reference it is dropped",
              dropped == [.reselect(SubtitleMountID(subtitleKey: "addon:A", base: .original))]
              && thin.state == .original(.noReference))
        var full = SubtitleTimingMachine(context: appleLibmpv)
        _ = full.apply(.mount(mount))
        let kept = full.apply(.verdict(attempt: 1, .corrected(unmeasured, referenceCues: 40)))
        check("against a full reference it is kept without a number",
              kept == [.showNotice(SubtitleTimingLine(C.N_CORRECTED_RATE))] && full.state == .correctedRate(shiftMs: 0))
        check("and a step keeps the engine file",
              full.apply(.step(deltaSeconds: 0.1)).first == .mountPrepared(subtitleKey: "addon:A", .engineCorrected))
    }
}
