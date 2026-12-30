import Foundation

// Executable contract for the typed subtitle reference outcome and the player timing seam (design 5.5 and the
// seam note, task A4). The real adapter runs against scripted engine replies through its `resolve` parameter;
// the engine itself is a double that cannot answer, so nothing reaches a native runtime. Every outcome is then
// carried through the verdict and the state machine to prove that only a typed rejection against a full
// reference can end in `noFit`. Pure Foundation, run under a network-denying sandbox by
// scripts/test-subtitle-timing-engine-seam.sh. The twin of the Android K4 outcome tests.

private typealias Query = SubtitleReferenceNativeQuery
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

// MARK: - Fixtures

private let job = UUID(uuidString: "6F1C2E8A-3B4D-4E5F-8A9B-0C1D2E3F4A5B")!

private func srtText(_ count: Int, startMs: Int64 = 10_000) -> String {
    var cues: [SubtitleTimedCue] = []
    for index in 0..<count {
        let start = startMs + Int64(index) * 4_000
        cues.append(SubtitleTimedCue(startMs: start, endMs: start + 2_000, text: "Line \(index + 1)"))
    }
    return String(decoding: SubtitleTimingMath.srt(cues) ?? Data(), as: UTF8.self)
}

private func sentCues(_ count: Int, startMs: Int64 = 10_000) -> [SubtitleTimedCue] {
    (0..<count).map { index in
        let start = startMs + Int64(index) * 4_000
        return SubtitleTimedCue(startMs: start, endMs: start + 2_000, text: "Line \(index + 1)")
    }
}

private func reference(_ count: Int) -> [Query.Timing] {
    (0..<count).map { index in
        let start = UInt64(12_000 + index * 4_000)
        return Query.Timing(startMs: start, endMs: start + 1_500)
    }
}

/// The recorded engine reply for a pair that does not match (task A0, engine pin 2ea2e0f).
private let recordedRejection = #"{"kind":"subtitle_reference","result":{"reason":"low_confidence","status":"rejected","version":1}}"#

private func rejection(_ reason: String, job echo: String? = nil, version: Int = 1, kind: String = "subtitle_reference") -> String {
    let echo = echo.map { #","originalJob":"\#($0)""# } ?? ""
    return #"{"kind":"\#(kind)","result":{"reason":"\#(reason)","status":"rejected","version":\#(version)\#(echo)}}"#
}

private struct AlignedShape {
    var offsetMs: Int64 = 2_000
    var driftPpm: Int32 = 0
    var matched = 9
    var total = 10
    var confidence: Int?
    var medianResidualMs = 40
    var workUsed = 1_000
    var cueCount = 10
    var correctedCueCount: Int?
    var measuredShift = 2_000
    var job: String = "6F1C2E8A-3B4D-4E5F-8A9B-0C1D2E3F4A5B"

    var reply: String {
        let confidence = confidence ?? matched * 1000 / max(total, 1)
        var cues: [String] = []
        let count = correctedCueCount ?? cueCount
        for index in 0..<cueCount {
            let start = index < count ? 10_000 + index * 4_000 + measuredShift : 3_600_000 + (index - count) * 4_000
            cues.append(#"{"startMs":\#(start),"endMs":\#(start + 2_000),"text":"Line \#(index + 1)"}"#)
        }
        return #"{"kind":"subtitle_reference","result":{"version":1,"status":"aligned","coveragePolicy":"verified_windows_v1","originalJob":"\#(job)","#
            + #""correctedCueCount":\#(count),"correction":{"offsetMs":\#(offsetMs),"driftPpm":\#(driftPpm),"confidence":\#(confidence),"#
            + #""matched":\#(matched),"total":\#(total)},"medianResidualMs":\#(medianResidualMs),"#
            + #""workUsed":\#(workUsed),"cues":[\#(cues.joined(separator: ","))]}}"#
    }
}

private struct EngineDown: Error {}

private final class QueryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var queries: [String] = []
    func record(_ query: String) { lock.lock(); queries.append(query); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return queries }
}

private func align(_ srt: Data, _ timings: [Query.Timing], language: String? = "en", forced: Bool? = false,
                   reply: @escaping @Sendable (String) throws -> String) -> Query.Outcome {
    Query.align(externalSRT: srt, reference: timings, originalJob: job, referenceLanguage: language,
                referenceForced: forced, resolve: reply)
}

private func outcomeName(_ outcome: Query.Outcome) -> String {
    switch outcome {
    case .aligned(_, let facts): "aligned(\(facts.cueCount))"
    case .rejected(let facts): "rejected(\(facts.cueCount))"
    case .invalidInput: "invalidInput"
    case .engineUnavailable: "engineUnavailable"
    }
}

private func isEngineUnavailable(_ outcome: Query.Outcome) -> Bool {
    if case .engineUnavailable = outcome { return true }
    return false
}

private func isInvalidInput(_ outcome: Query.Outcome) -> Bool {
    if case .invalidInput = outcome { return true }
    return false
}

private func rejectedFacts(_ outcome: Query.Outcome) -> SubtitleReferenceFacts? {
    if case .rejected(let facts) = outcome { return facts }
    return nil
}

private let libmpv = SubtitleTimingContext(settingOn: true, communityGate: true, playerCanCheck: true,
                                           delayAvailable: true, postsCommunity: true)

/// One fresh machine: a new load, an add-on subtitle with no saved record (reset, raw mount, attempt 1), then
/// the verdict. Returns the effects of the verdict step and the state after it.
private func throughMachine(_ verdict: SubtitleTimingVerdict)
    -> (mountEffects: [SubtitleTimingEffect], effects: [SubtitleTimingEffect], state: SubtitleTimingState) {
    var machine = SubtitleTimingMachine(context: libmpv)
    _ = machine.apply(.load)
    let mount = SubtitleTimingMount(subtitleKey: "addon:seam", kind: .addon, eligible: true, record: nil)
    let mountEffects = machine.apply(.mount(mount))
    let effects = machine.apply(.verdict(attempt: 1, verdict.attemptResult))
    return (mountEffects, effects, machine.state)
}

private func startsAttempt(_ effects: [SubtitleTimingEffect]) -> Bool {
    effects.contains { if case .startAttempt = $0 { return true }; return false }
}

// MARK: - Tests

@main enum SubtitleTimingEngineSeamContractTests {
    @MainActor static func main() {
        let srt = Data(srtText(10).utf8)
        let full = reference(C.NO_FIT_MIN_REFERENCE_CUES)
        let thin = reference(20)

        var outcomes: [(String, Query.Outcome)] = []

        group("engine that did not answer gives engineUnavailable") {
            let errorKind = align(srt, full) { _ in #"{"kind":"error","result":{"message":"unknown query kind"}}"# }
            let thrown = align(srt, full) { _ in throw EngineDown() }
            let undecodable = align(srt, full) { _ in "not json" }
            let oversized = align(srt, full) { _ in String(repeating: " ", count: 16 * 1024 * 1024 + 1) }
            check("error kind: \(outcomeName(errorKind))", isEngineUnavailable(errorKind))
            check("thrown resolver: \(outcomeName(thrown))", isEngineUnavailable(thrown))
            check("undecodable reply: \(outcomeName(undecodable))", isEngineUnavailable(undecodable))
            check("reply past its size bound: \(outcomeName(oversized))", isEngineUnavailable(oversized))
            outcomes += [("error kind", errorKind), ("thrown", thrown), ("undecodable", undecodable)]
        }

        group("input the adapter refuses gives invalidInput and never asks") {
            let recorder = QueryRecorder()
            let nonUTF8 = align(Data([0xFF, 0xFE, 0xFD, 0x00, 0xC3]), full) { query in
                recorder.record(query); return recordedRejection
            }
            let seven = align(srt, reference(7)) { query in recorder.record(query); return recordedRejection }
            let empty = align(Data(), full) { query in recorder.record(query); return recordedRejection }
            let backward = align(srt, reference(10) + [Query.Timing(startMs: 9_000, endMs: 9_500)]) { query in
                recorder.record(query); return recordedRejection
            }
            let pastWindow = align(srt, reference(9) + [Query.Timing(startMs: 1_079_000, endMs: 1_080_001)]) { query in
                recorder.record(query); return recordedRejection
            }
            check("non UTF-8 input: \(outcomeName(nonUTF8))", isInvalidInput(nonUTF8))
            check("7 reference cues: \(outcomeName(seven))", isInvalidInput(seven))
            check("empty input: \(outcomeName(empty))", isInvalidInput(empty))
            check("reference out of order: \(outcomeName(backward))", isInvalidInput(backward))
            check("reference past the window: \(outcomeName(pastWindow))", isInvalidInput(pastWindow))
            check("a refused input never reaches the engine", recorder.all.isEmpty)
            outcomes += [("non UTF-8", nonUTF8), ("seven cues", seven)]
        }

        group("the recorded non-aligned reply gives rejected with the reference facts") {
            let rejected40 = align(srt, full, language: "en", forced: false) { _ in recordedRejection }
            let rejected20 = align(srt, thin, language: nil, forced: nil) { _ in recordedRejection }
            check("40 cues: \(outcomeName(rejected40))",
                  rejectedFacts(rejected40) == SubtitleReferenceFacts(cueCount: 40, language: "en", forced: false))
            check("20 cues: \(outcomeName(rejected20))",
                  rejectedFacts(rejected20) == SubtitleReferenceFacts(cueCount: 20, language: nil, forced: nil))
            let echoed = align(srt, full) { _ in rejection("low_confidence", job: job.uuidString) }
            check("a rejection that echoes the job id: \(outcomeName(echoed))", rejectedFacts(echoed)?.cueCount == 40)
            outcomes += [("rejected 40", rejected40), ("rejected 20", rejected20)]
        }

        group("an aligned reply failing one bound gives rejected") {
            var shapes: [(String, AlignedShape)] = []
            var offset = AlignedShape(); offset.offsetMs = 120_001; shapes.append(("offset", offset))
            var drift = AlignedShape(); drift.driftPpm = -50_001; shapes.append(("rate", drift))
            var low = AlignedShape(); low.matched = 6; low.total = 10; shapes.append(("confidence", low))
            var mismatch = AlignedShape(); mismatch.confidence = 950; shapes.append(("confidence arithmetic", mismatch))
            var residual = AlignedShape(); residual.medianResidualMs = 151; shapes.append(("residual", residual))
            var work = AlignedShape(); work.workUsed = 40_000_001; shapes.append(("work", work))
            var noCues = AlignedShape(); noCues.cueCount = 0; shapes.append(("cue count", noCues))
            for (name, shape) in shapes {
                let reply = shape.reply
                let outcome = align(srt, full) { _ in reply }
                check("\(name): \(outcomeName(outcome))", rejectedFacts(outcome)?.cueCount == 40)
                outcomes.append(("aligned failing \(name)", outcome))
            }
        }

        group("a legacy or different projection cannot replace the original file") {
            let shape = AlignedShape().reply
            let legacy = shape.replacingOccurrences(of: #""coveragePolicy":"verified_windows_v1","#, with: "")
            let other = shape.replacingOccurrences(of: "verified_windows_v1", with: "whole_file")
            let count = #""correctedCueCount":10,"#
            let missing = shape.replacingOccurrences(of: count, with: "")
            let empty = shape.replacingOccurrences(of: count, with: #""correctedCueCount":0,"#)
            let tooMany = shape.replacingOccurrences(of: count, with: #""correctedCueCount":11,"#)
            for reply in [legacy, other, missing, empty, tooMany] {
                let outcome = align(srt, full) { _ in reply }
                check("missing or unexpected coverage is unavailable", isEngineUnavailable(outcome))
            }
        }

        group("unmodified later cues cannot dilute a large opening shift or turn it into drift") {
            let sent = sentCues(24) + sentCues(30, startMs: 3_600_000)
            let data = SubtitleTimingMath.srt(sent) ?? Data()
            for shift in [8_000, -8_000, 5_000, 25, 0] {
                var shape = AlignedShape()
                shape.cueCount = sent.count
                shape.correctedCueCount = 24
                shape.measuredShift = shift  // deliberately different from the engine's offset
                let reply = shape.reply
                let outcome = align(data, reference(24)) { _ in reply }
                let verdict = SubtitleTimingVerdict(outcome, sent: sent)
                guard case .corrected(let summary, _, _) = verdict else {
                    check("partial reply decoded", false); continue
                }
                check("measured \(shift) ms from the covered cues", summary.shiftMs == Int64(shift)
                      && summary.ratePpm == 0 && !summary.foldable)
                let run = throughMachine(verdict)
                if abs(shift) > 5_000 {
                    check("thin evidence restores the original", run.state == .original(.noReference)
                          && run.effects == [.reselect(SubtitleMountID(subtitleKey: "addon:seam", base: .original))])
                } else {
                    check("a small partial correction keeps its own file", run.state == .corrected(
                        source: .reference, shiftMs: Int64(shift), foldable: false))
                }
            }
        }

        group("a good aligned reply gives aligned with the returned cues") {
            let reply = AlignedShape().reply
            let outcome = align(srt, full, language: "de", forced: true) { _ in reply }
            guard case .aligned(let file, let facts) = outcome else {
                check("aligned: \(outcomeName(outcome))", false); return
            }
            check("facts", facts == SubtitleReferenceFacts(cueCount: 40, language: "de", forced: true))
            check("file", file.originalJob == job && file.cues.count == 10 && file.offsetMs == 2_000
                  && file.confidence == 900 && !file.srt.isEmpty)
            check("outcome.file", outcome.file?.cues == file.cues)
            let verdict = SubtitleTimingVerdict(outcome, sent: sentCues(10))
            guard case .corrected(let summary, let corrected, let verdictFacts) = verdict else {
                check("verdict corrected", false); return
            }
            check("measured shift", summary.shiftMs == 2_000 && summary.ratePpm == 0 && summary.foldable)
            check("corrected file is the engine output", corrected == file.srt && verdictFacts == facts)
            let unmatched = SubtitleTimingVerdict(outcome, sent: sentCues(9))
            if case .corrected(let fallback, _, _) = unmatched {
                check("unequal cue counts carry no number and never fold (design 5.5: never the engine's own numbers)",
                      fallback.shiftMs == 0 && fallback.ratePpm == 0 && fallback.spreadMs == 0 && !fallback.foldable)
            } else {
                check("unequal cue counts still correct", false)
            }
        }

        group("an unmeasured correction never shows a number, whatever drift the engine reports") {
            // The engine's own offset and drift are not measured by the app. With rates 1 to 149 ppm they once
            // reached the plain "corrected: {d} s" notice with an unmeasured number.
            for drift: Int32 in [0, 1, 75, 149, 150, -1, -149] {
                var shape = AlignedShape(); shape.driftPpm = drift; shape.offsetMs = 2_000
                let reply = shape.reply
                let outcome = align(srt, full) { _ in reply }
                for sent in [sentCues(9), sentCues(11), []] {
                    let run = throughMachine(SubtitleTimingVerdict(outcome, sent: sent))
                    let label = "drift \(drift) ppm, \(sent.count) sent cues"
                    check("\(label): corrected without a number, \(run.state)", run.state == .correctedRate(shiftMs: 0))
                    check("\(label): only the no-number notice",
                          run.effects == [.showNotice(SubtitleTimingLine(C.N_CORRECTED_RATE))])
                    check("\(label): no notice text holds a digit", run.effects.allSatisfy {
                        guard case .showNotice(let line) = $0 else { return true }
                        return line.id != C.N_CORRECTED.id && !line.text.contains(where: \.isNumber)
                    })
                }
                let thinOutcome = align(srt, thin) { _ in reply }
                if case .aligned = thinOutcome {
                    let run = throughMachine(SubtitleTimingVerdict(thinOutcome, sent: sentCues(9)))
                    check("drift \(drift) ppm: an unmeasured shift against a thin reference fails closed, \(run.state)",
                          run.state == .original(.noReference))
                } else {
                    check("drift \(drift) ppm: thin reference aligns: \(outcomeName(thinOutcome))", false)
                }
            }
        }

        group("engine reasons fail closed: only a confident mismatch is a rejection") {
            let inputReasons = ["payload_limit", "invalid_payload", "external_file_limit", "unsupported_or_repaired_file",
                                "invalid_external_cues", "too_many_cues", "invalid_retimed_cues", "invalid_options",
                                "invalid_cues", "time_range"]
            for reason in inputReasons {
                let reply = rejection(reason)
                let outcome = align(srt, full) { _ in reply }
                check("\(reason): \(outcomeName(outcome))", isInvalidInput(outcome))
            }
            for reason in ["insufficient_evidence", "ambiguous", "work_limit", "arithmetic", "something_new"] {
                let reply = rejection(reason)
                let outcome = align(srt, full) { _ in reply }
                check("\(reason): \(outcomeName(outcome))", isEngineUnavailable(outcome))
                outcomes.append((reason, outcome))
            }
            let otherJob = rejection("low_confidence", job: UUID().uuidString)
            let wrongJob = align(srt, full) { _ in otherJob }
            check("a rejection for another job: \(outcomeName(wrongJob))", isEngineUnavailable(wrongJob))
            let v2 = rejection("low_confidence", version: 2)
            let version2 = align(srt, full) { _ in v2 }
            check("version 2: \(outcomeName(version2))", isEngineUnavailable(version2))
            let noReason = #"{"kind":"subtitle_reference","result":{"status":"rejected","version":1}}"#
            let missing = align(srt, full) { _ in noReason }
            check("a rejection with no reason: \(outcomeName(missing))", isEngineUnavailable(missing))
            let unknownStatus = #"{"kind":"subtitle_reference","result":{"status":"pending","version":1}}"#
            let pending = align(srt, full) { _ in unknownStatus }
            check("an unknown status: \(outcomeName(pending))", isEngineUnavailable(pending))
            let partial = #"{"kind":"subtitle_reference","result":{"status":"aligned","version":1,"originalJob":"\#(job.uuidString)"}}"#
            let brokenAligned = align(srt, full) { _ in partial }
            check("an aligned status that does not decode: \(outcomeName(brokenAligned))", isEngineUnavailable(brokenAligned))
            var other = AlignedShape(); other.job = UUID().uuidString
            let otherReply = other.reply
            let alignedOtherJob = align(srt, full) { _ in otherReply }
            check("an aligned reply for another job: \(outcomeName(alignedOtherJob))", isEngineUnavailable(alignedOtherJob))
        }

        group("the query carries no reference language or forced flag") {
            let recorder = QueryRecorder()
            _ = align(srt, full, language: "fr", forced: true) { query in recorder.record(query); return recordedRejection }
            let sent = recorder.all
            check("one query", sent.count == 1)
            check("request opts into verified windows", sent.first?.contains("verified_windows_v1") == true)
            check("no language or forced field on the wire",
                  sent.allSatisfy { !$0.contains("fr") && !$0.contains("forced") && !$0.contains("language") })
        }

        group("only rejected with a full reference leads to noFit, and none starts a candidate check") {
            for (name, outcome) in outcomes {
                let verdict = SubtitleTimingVerdict(outcome, sent: sentCues(10))
                let run = throughMachine(verdict)
                let expectNoFit: Bool
                if case .rejected(let facts) = outcome { expectNoFit = facts.cueCount >= C.NO_FIT_MIN_REFERENCE_CUES }
                else { expectNoFit = false }
                check("\(name) mount starts the attempt after the reset",
                      run.mountEffects.firstIndex(of: .resetDelay).map { reset in
                          run.mountEffects.firstIndex(where: { if case .startAttempt = $0 { return true }; return false })
                              .map { reset < $0 } ?? false
                      } ?? false)
                check("\(name) -> \(run.state)", (run.state == .noFit) == expectNoFit)
                check("\(name) starts no further check", !startsAttempt(run.effects))
                if expectNoFit { check("\(name) noFit has no effects", run.effects.isEmpty) }
                else { check("\(name) ends untimed", { if case .original = run.state { return true }; return false }()) }
            }
            check("rejected(20) is original(noReference)",
                  throughMachine(.rejected(SubtitleReferenceFacts(cueCount: 20, language: nil, forced: nil))).state
                    == .original(.noReference))
            check("invalidInput is original(notEligible)", throughMachine(SubtitleTimingVerdict(.invalidInput, sent: []))
                    .state == .original(.notEligible))
            check("engineUnavailable is original(engineUnavailable)",
                  throughMachine(SubtitleTimingVerdict(.engineUnavailable, sent: [])).state == .original(.engineUnavailable))
        }

        group("verdicts map one to one onto the machine results") {
            let facts = SubtitleReferenceFacts(cueCount: 41, language: "en", forced: false)
            let summary = SubtitleCorrectionSummary(shiftMs: 1_500, ratePpm: 0, spreadMs: 0, foldable: true, confidence: 900)
            check("corrected", SubtitleTimingVerdict.corrected(summary, correctedSRT: Data("x".utf8), facts).attemptResult
                  == .corrected(summary, referenceCues: 41))
            check("rejected", SubtitleTimingVerdict.rejected(facts).attemptResult == .rejected(referenceCues: 41))
            check("noReference", SubtitleTimingVerdict.noReference.attemptResult == .noReference)
            check("playerCannot", SubtitleTimingVerdict.playerCannot.attemptResult == .playerCannot)
            check("engineUnavailable", SubtitleTimingVerdict.engineUnavailable.attemptResult == .engineUnavailable)
            check("notEligible", SubtitleTimingVerdict.notEligible.attemptResult == .notEligible)
        }

        group("mounted subtitles wait only for transient player state") {
            typealias Failure = SubtitleReferenceProbeFailure
            for state in [Failure.notReady, .primaryPending] {
                let waits = (0...8).compactMap { state.waitMilliseconds(after: $0) }
                check("finite short retry for \(state)", waits.count == 3 && waits.reduce(0, +) <= 1500)
                check("a cancelled or unowned request cannot retry",
                      state.waitMilliseconds(after: -1) == nil && state.waitMilliseconds(after: .max) == nil)
            }
            for state in [Failure.noEmbeddedTrack, .unsupported, .invalidResponse, .readRejected, .readUnconfirmed,
                          .readTerminated, .extractionFailed] {
                check("no second read for \(state)", state.waitMilliseconds(after: 0) == nil)
            }
            check("absent player support is distinct from missing subtitles", Failure.unsupported.verdict == .playerCannot)
            check("a settled empty inventory has no reference", Failure.noEmbeddedTrack.verdict == .noReference)
            for state in [Failure.notReady, .primaryPending, .invalidResponse, .readRejected,
                          .readUnconfirmed, .readTerminated, .extractionFailed] {
                check("unconfirmed reference is not absent", state.verdict == .engineUnavailable)
            }
        }

        group("a player reports a correction only once it is drawn, and nothing for a replaced attempt") {
            let facts = SubtitleReferenceFacts(cueCount: 41, language: nil, forced: nil)
            let summary = SubtitleCorrectionSummary(shiftMs: 900, ratePpm: 0, spreadMs: 0, foldable: true, confidence: 800)
            let corrected = SubtitleTimingVerdict.corrected(summary, correctedSRT: Data("1".utf8), facts)
            typealias V = SubtitleTimingVerdict
            check("applied correction", V.reported(recorded: corrected, end: .applied) == corrected)
            check("applied without a correction reports nothing", V.reported(recorded: .rejected(facts), end: .applied) == nil)
            check("found but not drawn", V.reported(recorded: corrected, end: .ended) == .playerCannot)
            check("a rejection ends as recorded", V.reported(recorded: .rejected(facts), end: .ended) == .rejected(facts))
            check("no verdict cannot prove a missing track", V.reported(recorded: nil, end: .ended) == .engineUnavailable)
            check("engine unavailable ends as recorded",
                  V.reported(recorded: .engineUnavailable, end: .ended) == .engineUnavailable)
            for recorded in [Optional(corrected), .rejected(facts), .engineUnavailable, nil] {
                check("superseded reports nothing", V.reported(recorded: recorded, end: .superseded) == nil)
                check("a stop is playerCannot", V.reported(recorded: recorded, end: .stopped) == .playerCannot)
            }
        }

        group("mounted precedes the verdict and one verdict is sent per request generation") {
            var gate = SubtitleTimingEventGate()
            check("a verdict before any mount is dropped", gate.verdict(url: "a", request: 1, .noReference) == nil)
            check("mounted is sent", gate.mounted(url: "a", request: 1) == .mounted(url: "a"))
            check("a verdict for another url is dropped", gate.verdict(url: "b", request: 1, .noReference) == nil)
            check("a verdict for an older request is dropped", gate.verdict(url: "a", request: 0, .noReference) == nil)
            check("the first verdict is sent",
                  gate.verdict(url: "a", request: 1, .engineUnavailable) == .verdict(url: "a", .engineUnavailable))
            check("a second verdict for the same request is dropped",
                  gate.verdict(url: "a", request: 1, .noReference) == nil)
            check("a newer mount is sent", gate.mounted(url: "b", request: 2) == .mounted(url: "b"))
            check("the late verdict of the older request is dropped",
                  gate.verdict(url: "a", request: 1, .noReference) == nil)
            check("an older mount after a newer one is dropped", gate.mounted(url: "a", request: 1) == nil)
            check("the newer request gets its verdict", gate.verdict(url: "b", request: 2, .notEligible)
                  == .verdict(url: "b", .notEligible))
            gate.reset()
            check("after a new load the old request is gone", gate.verdict(url: "b", request: 2, .noReference) == nil)
        }

        group("the reference snapshot is cleared on a new load token") {
            let snapshot = PlayerSubtitleReferenceSnapshot(kind: .embedded,
                windowEndMs: Query.referenceWindowEndMs, timings: full,
                facts: SubtitleReferenceFacts(cueCount: full.count, language: "en", forced: false))
            check("snapshot facts count the timings", snapshot.facts.cueCount == snapshot.timings.count)
            var retention = SubtitleReferenceRetention<Int>()
            retention.retain(snapshot, for: 1)
            check("nothing is kept before its load is current", retention.snapshot(for: 1) == nil)
            retention.load(1)
            retention.retain(snapshot, for: 1)
            check("retained for its load", retention.snapshot(for: 1) == snapshot)
            retention.load(1)
            check("the same load token keeps it", retention.snapshot(for: 1) == snapshot)
            check("never served to another load", retention.snapshot(for: 2) == nil)
            retention.load(2)
            check("cleared by a new load token", retention.snapshot(for: 1) == nil && retention.snapshot(for: 2) == nil)
            retention.retain(snapshot, for: 1)
            check("a late snapshot of an older load is not kept", retention.snapshot(for: 1) == nil
                  && retention.snapshot(for: 2) == nil)
            retention.retain(snapshot, for: 2)
            retention.load(nil)
            check("cleared when the load ends", retention.snapshot(for: 2) == nil)
        }

        group("the variant filter hides every ledger track") {
            struct Row: Equatable { let id: Int; let title: String }
            var ledger = SubtitleMountLedger()
            let rows = (1...8).map { Row(id: $0, title: "track \($0)") }
            check("an empty ledger hides nothing", ledger.hidingMountedTracks(rows, trackID: \.id) == rows)
            ledger.record(id: 5, for: SubtitleMountID(subtitleKey: "addon:a", base: .original), bytes: 10)
            ledger.record(id: 6, for: SubtitleMountID(subtitleKey: "addon:a", base: .engineCorrected), bytes: 10)
            ledger.record(id: 7, for: SubtitleMountID(subtitleKey: "addon:a", base: .ratio(.r25_23976)), bytes: 10)
            let shown = ledger.hidingMountedTracks(rows, trackID: \.id)
            check("every mounted track is hidden", shown.map(\.id) == [1, 2, 3, 4, 8])
            check("the embedded and other tracks stay in order", shown.first == rows.first && shown.last == rows.last)
        }

        group("a raw file an attempt mounted is offered again for its own load and URL only") {
            var mounts = SubtitleOriginalMounts<Int, String>()
            check("nothing is kept at first", mounts.reusable(url: "a", load: 1) == nil)
            mounts.keep("track 3", url: "a", load: 1)
            mounts.keep("track 4", url: "b", load: 1)
            check("the mount of a is offered again", mounts.reusable(url: "a", load: 1) == "track 3")
            check("each URL keeps its own mount", mounts.reusable(url: "b", load: 1) == "track 4")
            check("another URL is not offered", mounts.reusable(url: "c", load: 1) == nil)
            check("another load is not offered", mounts.reusable(url: "a", load: 2) == nil)
            mounts.keep("track 9", url: "a", load: 2)
            check("a mount of a new load forgets the old load", mounts.reusable(url: "b", load: 1) == nil
                  && mounts.reusable(url: "b", load: 2) == nil && mounts.reusable(url: "a", load: 2) == "track 9")
            mounts.reset()
            check("a reset forgets everything", mounts.reusable(url: "a", load: 2) == nil)
            // Back to automatic pressed twice: the engine adds the raw file once and selects it again after.
            var adds = 0
            var attempts: [String] = []
            for _ in 0..<3 {
                if let kept = mounts.reusable(url: "a", load: 5) {
                    attempts.append(kept)
                } else {
                    adds += 1
                    mounts.keep("track \(adds)", url: "a", load: 5)
                    attempts.append("track \(adds)")
                }
            }
            check("three attempts on one file add it once", adds == 1 && attempts == ["track 1", "track 1", "track 1"])
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
