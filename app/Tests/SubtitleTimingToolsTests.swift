import Foundation

// Executable contract for the two hand timing tools (design S3, task A7): the line tool's anchor (a pause the
// viewer makes, dropped by a seek), the ear tool's presses in its touch and remote forms, the line list window
// and its nearest line, and the line index (built off the main thread only, in time order, capped). Replays the
// shared lineTool, earTool, lineWindow, lineSearchKey and lineSearch vectors. Pure Foundation: no player, network,
// saved data or engine.
// Called from SubtitleTimingMathTests.main (scripts/test-subtitle-timing-core.sh).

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

private struct ToolCue: Decodable {
    let startMs: Int64
    let endMs: Int64
    let text: String
    var timed: SubtitleTimedCue { SubtitleTimedCue(startMs: startMs, endMs: endMs, text: text) }
}

private struct ToolEvent: Decodable {
    let type: String
    let playback: String?
    let positionMs: Int64?
    let by: String?
    let cueShownStartMs: Int64?
    let control: String?
    let atMs: Int64?
    let first: String?
}

private struct ToolExpected: Decodable {
    let handSeconds: Double?
    let resumes: Bool?
    let noChange: Bool?
    let refused: String?
}

private struct LineToolVector: Decodable {
    let id: String
    let initialHandSeconds: Double
    let events: [ToolEvent]
    let expected: ToolExpected
}

private struct EarToolVector: Decodable {
    let id: String
    let form: String
    let initialHandSeconds: Double
    let events: [ToolEvent]
    let expected: ToolExpected
}

private struct WindowExpected: Decodable {
    let start: Int
    let end: Int
    let nearest: Int?
}

private struct LineWindowVector: Decodable {
    let id: String
    let cues: [ToolCue]
    let aroundShownMs: Int64
    let handSeconds: Double
    let expected: WindowExpected
}

private struct LineSearchKeyVector: Decodable {
    let id: String
    let text: String
    let key: String
}

private struct ListedLine: Decodable {
    let index: Int
    let text: String
}

private struct LineSearchExpected: Decodable, Equatable {
    let matches: [Int]
    let focus: Int?
}

private struct LineSearchVector: Decodable {
    let id: String
    let lines: [ListedLine]
    let query: String
    let selected: Int?
    let expected: LineSearchExpected
}

private struct ToolVectorsFile: Decodable {
    let lineTool: [LineToolVector]
    let earTool: [EarToolVector]
    let lineWindow: [LineWindowVector]
    let lineSearchKey: [LineSearchKeyVector]
    let lineSearch: [LineSearchVector]
}

// MARK: - Helpers

private func nearly(_ actual: Double, _ expected: Double) -> Bool { abs(actual - expected) <= 1e-6 }

private func refusal(_ id: String?) -> SubtitleToolRefusal? {
    switch id {
    case "N_TOO_FAR": .tooFar
    case "N_TAPS_APART": .tapsApart
    default: nil
    }
}

/// Holds a result handed back from another thread; the semaphore orders the write before the read.
private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}

/// Runs `body` on a thread that is not the main thread and hands back its result. A synchronous dispatch
/// could run the block on the calling (main) thread, so this waits on an asynchronous one.
private func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        box.value = body()
        done.signal()
    }
    done.wait()
    return box.value!
}

/// Whether an outcome is what a vector expects: a change to `handSeconds` (and, for the line tool, whether
/// playback resumes), no change, or a refusal with the named notice.
private func matches(_ outcome: SubtitleToolOutcome?, _ expected: ToolExpected, initialHand: Double,
                     checksResumes: Bool) -> Bool {
    if expected.noChange == true { return outcome == nil }
    if let refused = refusal(expected.refused) {
        guard case .refused(let actual)? = outcome else { return false }
        return actual == refused
    }
    guard let hand = expected.handSeconds, case .changed(let actual, let delta, let resumes)? = outcome else {
        return false
    }
    let resumesMatch = !checksResumes || resumes == (expected.resumes ?? false)
    return nearly(actual, hand) && nearly(initialHand + delta, hand) && resumesMatch
}

enum SubtitleTimingToolsTests {
    /// Replays the line tool, ear tool and line window vectors; returns this file's check counts.
    @MainActor static func run(vectorsData: Data) throws -> (checks: Int, failures: Int) {
        let vectors = try JSONDecoder().decode(ToolVectorsFile.self, from: vectorsData)

        group("line tool vectors") {
            check("line tool vectors are present", !vectors.lineTool.isEmpty)
            vectors.lineTool.forEach(replayLineTool)
        }
        group("ear tool vectors") {
            check("ear tool vectors are present", !vectors.earTool.isEmpty)
            check("both ear tool forms are covered", Set(vectors.earTool.map(\.form)) == ["touch", "remote"])
            vectors.earTool.forEach(replayEarTool)
        }
        group("line window vectors") {
            check("line window vectors are present", !vectors.lineWindow.isEmpty)
            vectors.lineWindow.forEach(replayLineWindow)
        }
        group("line search key vectors") {
            check("line search key vectors are present", !vectors.lineSearchKey.isEmpty)
            for vector in vectors.lineSearchKey {
                check("\(vector.id)", SubtitleLineSearch.key(vector.text) == vector.key)
            }
        }
        group("line search vectors") {
            check("line search vectors are present", !vectors.lineSearch.isEmpty)
            vectors.lineSearch.forEach(replayLineSearch)
        }
        group("the line tool computes nothing from the moment it was opened") { checkLineToolOpenMoment() }
        group("the ear tool starts over after every result and ignores stray presses") { checkEarToolEdges() }
        group("the line index is built off the main thread only") { checkLineIndexThread() }
        group("the line index is in time order and capped") { checkLineIndexBounds() }
        group("the engine's corrected file reads back as its cues") { checkPlainSRT() }
        group("the line picker shows the window around the pause and scrolls for the rest") { checkLinePicker() }
        group("the line search lists the matching lines and keeps the viewer's line") { checkLinePickerSearch() }
        return (checks, failures)
    }

    // MARK: - Vectors

    @MainActor private static func replayLineTool(_ vector: LineToolVector) {
        guard let open = vector.events.first, open.type == "open", let position = open.positionMs,
              let playback = open.playback else {
            check("\(vector.id) starts with an open event", false)
            return
        }
        var tool = SubtitleLineTool(opened: playback == "paused" ? .paused : .playing, positionMs: position)
        var outcome: SubtitleToolOutcome?
        var picked = false
        for event in vector.events.dropFirst() {
            switch event.type {
            case "pause": tool.paused(atMs: event.positionMs ?? -1, byTool: event.by == "toolControl")
            case "play": tool.played()
            case "seek": tool.seeked()
            case "pick":
                picked = true
                outcome = tool.pick(cueShownStartMs: event.cueShownStartMs ?? 0,
                                    currentHandSeconds: vector.initialHandSeconds)
            default: check("\(vector.id) uses a known event (\(event.type))", false)
            }
        }
        check("\(vector.id) picks a line", picked)
        check("\(vector.id)", matches(outcome, vector.expected, initialHand: vector.initialHandSeconds, checksResumes: true))
    }

    @MainActor private static func replayLineSearch(_ vector: LineSearchVector) {
        let found = SubtitleLineSearch.filter(vector.lines.map { ($0.index, $0.text) }, query: vector.query,
                                              selected: vector.selected)
        check("\(vector.id)", LineSearchExpected(matches: found.lines, focus: found.focus) == vector.expected)
    }

    @MainActor private static func replayEarTool(_ vector: EarToolVector) {
        var tool = SubtitleEarTool(form: vector.form == "remote" ? .remote : .touch)
        var outcome: SubtitleToolOutcome?
        for event in vector.events {
            var step: SubtitleToolOutcome?
            switch event.type {
            case "press":
                let control: SubtitleEarTool.Control
                switch event.control {
                case "hear": control = .hear
                case "see": control = .see
                default: control = .mark
                }
                step = tool.press(control, atMs: event.atMs ?? 0, currentHandSeconds: vector.initialHandSeconds)
            case "answer":
                step = tool.answer(event.first == "sound" ? .sound : .subtitle,
                                   currentHandSeconds: vector.initialHandSeconds)
            case "seek": step = tool.interrupted()
            case "pause": step = tool.playbackPaused()
            case "play": tool.playbackResumed()
            default:
                check("\(vector.id) uses a known event (\(event.type))", false)
            }
            if let step { outcome = step }
        }
        check("\(vector.id)", matches(outcome, vector.expected, initialHand: vector.initialHandSeconds, checksResumes: false))
    }

    @MainActor private static func replayLineWindow(_ vector: LineWindowVector) {
        let cues = vector.cues.map(\.timed)
        let window = SubtitleLineIndex.window(cues, aroundShownMs: vector.aroundShownMs, handSeconds: vector.handSeconds)
        check("\(vector.id) window", window == vector.expected.start..<vector.expected.end)
        let nearest = SubtitleLineIndex.nearest(cues, aroundShownMs: vector.aroundShownMs,
                                                handSeconds: vector.handSeconds)
        check("\(vector.id) nearest", nearest == vector.expected.nearest)
    }

    // MARK: - Line tool

    @MainActor private static func checkLineToolOpenMoment() {
        var playing = SubtitleLineTool(opened: .playing, positionMs: 605_000)
        check("opened while playing waits for a pause", playing.anchor == nil && playing.waitsForPause)
        check("a pick before any pause changes nothing",
              playing.pick(cueShownStartMs: 600_000, currentHandSeconds: 0) == nil)
        playing.paused(atMs: 610_000, byTool: false)
        check("the viewer's own pause anchors", playing.anchor?.pausedAtMs == 610_000 && playing.anchor?.pausedByTool == false)
        check("a pause the viewer made never resumes playback",
              playing.pick(cueShownStartMs: 609_000, currentHandSeconds: 0)
                == .changed(handSeconds: 0.8, deltaSeconds: 0.8, resumes: false))
        let generation = playing.anchor?.seekGeneration
        playing.seeked()
        check("a seek drops the anchor and moves the seek generation",
              playing.anchor == nil && playing.seekGeneration != generation)
        playing.paused(atMs: 700_000, byTool: true)
        check("the next pause anchors at the new position with the new generation",
              playing.anchor == SubtitleLineAnchor(pausedAtMs: 700_000, seekGeneration: playing.seekGeneration,
                                                   pausedByTool: true))
        playing.played()
        check("playing again drops the anchor", playing.anchor == nil)
        var bad = SubtitleLineTool(opened: .paused, positionMs: -5)
        check("a position before zero never anchors", bad.anchor == nil)
        bad.paused(atMs: -1, byTool: true)
        check("a pause before zero never anchors", bad.anchor == nil)
        let overflow = SubtitleLineTool(opened: .paused, positionMs: 0)
        check("an overflowing pick is refused, not trapped",
              overflow.pick(cueShownStartMs: Int64.max, currentHandSeconds: 0) == .refused(.tooFar))
    }

    // MARK: - Ear tool

    @MainActor private static func checkEarToolEdges() {
        var touch = SubtitleEarTool(form: .touch)
        check("a fresh tool has nothing marked", !touch.isHalfway && !touch.awaitsAnswer)
        check("a pause before either press refuses nothing", touch.playbackPaused() == nil)
        check("a seek while paused cannot enable marks", touch.interrupted() == nil && touch.isPaused)
        check("keyboard and pointer events cannot mark paused playback",
              touch.press(.mark, atMs: 100, currentHandSeconds: 0) == nil &&
              touch.press(.see, atMs: 200, currentHandSeconds: 0) == nil && !touch.isHalfway && touch.form == .touch)
        touch.playbackResumed()
        check("one press waits for the other", touch.press(.hear, atMs: 1000, currentHandSeconds: 0) == nil)
        check("a duplicate tap cannot move the first mark", touch.press(.hear, atMs: 1500, currentHandSeconds: 0) == nil
              && touch.heardAtMs == 1000)
        check("the other press gives the result",
              touch.press(.see, atMs: 2000, currentHandSeconds: 0) == .changed(handSeconds: -1, deltaSeconds: -1, resumes: false))
        check("a result starts the tool over", touch == SubtitleEarTool(form: .touch))

        var remote = SubtitleEarTool(form: .remote)
        check("an answer before two marks does nothing", remote.answer(.sound, currentHandSeconds: 0) == nil)
        _ = remote.press(.mark, atMs: 5000, currentHandSeconds: 0)
        _ = remote.press(.mark, atMs: 5300, currentHandSeconds: 0)
        check("two marks ask which came first", remote.awaitsAnswer && !remote.isHalfway)
        check("a third mark is ignored while the question is open",
              remote.press(.mark, atMs: 5400, currentHandSeconds: 0) == nil && remote.awaitsAnswer)
        check("pausing after both marks keeps the measured pair without resuming",
              remote.playbackPaused() == nil && remote.awaitsAnswer && remote.prompt == C.T_EAR_QUESTION)
        check("the default answer focus is the sound", remote.focusedAnswer == .sound)
        remote.moveAnswerFocus(1)
        check("focus moves to the subtitle", remote.focusedAnswer == .subtitle)
        remote.moveAnswerFocus(1)
        check("focus stays on the last choice", remote.focusedAnswer == .subtitle)
        check("the subtitle first means the subtitle is early",
              remote.answer(.subtitle, currentHandSeconds: 0) == .changed(handSeconds: 0.3, deltaSeconds: 0.3, resumes: false))

        var mixed = SubtitleEarTool(form: .touch)
        check("a keyboard mark on the touch bar switches to the one control",
              mixed.press(.mark, atMs: 100, currentHandSeconds: 0) == nil && mixed.form == .remote)
        var started = SubtitleEarTool(form: .touch)
        _ = started.press(.hear, atMs: 100, currentHandSeconds: 0)
        check("a mark after a touch press is ignored", started.press(.mark, atMs: 200, currentHandSeconds: 0) == nil
              && started.form == .touch && started.isHalfway)
        var buttons = SubtitleEarTool(form: .remote)
        check("the remote form ignores the touch buttons",
              buttons.press(.hear, atMs: 100, currentHandSeconds: 0) == nil && !buttons.isHalfway)
        var gap = SubtitleEarTool(form: .remote)
        _ = gap.press(.mark, atMs: 0, currentHandSeconds: 0)
        check("a gap equal to the limit is kept",
              gap.press(.mark, atMs: Int64(C.TWO_TAP_MAX_GAP_S * 1000), currentHandSeconds: 0) == nil && gap.awaitsAnswer)
    }

    // MARK: - Line index

    @MainActor private static func checkLineIndexThread() {
        let cues = [SubtitleTimedCue(startMs: 1000, endMs: 2000, text: "a")]
        var readOnMain = false
        let onMain = SubtitleLineIndex.build {
            readOnMain = true
            return cues
        }
        check("on the main thread the index refuses", onMain == nil)
        check("on the main thread nothing is parsed", !readOnMain)
        let away = offMain { SubtitleLineIndex.build { cues } }
        check("off the main thread the index is built", away == cues)
        check("an unreadable file has no index", offMain { SubtitleLineIndex.build { nil } } == nil)
        check("an empty file has an empty index", offMain { SubtitleLineIndex.build { [] } } == [])
        check("the corrected file is never parsed on the main thread",
              SubtitleLineIndex.plainSRT(SubtitleTimingMath.srt(cues) ?? Data()) == nil)
    }

    @MainActor private static func checkLineIndexBounds() {
        let count = C.LINE_LIST_MAX_CUES + 5
        let many: [SubtitleTimedCue] = (0..<count).reversed().map {
            SubtitleTimedCue(startMs: Int64($0) * 1000, endMs: Int64($0) * 1000 + 500, text: "line \($0)")
        }
        let built = offMain { SubtitleLineIndex.build { many } } ?? []
        check("the index holds at most LINE_LIST_MAX_CUES lines", built.count == C.LINE_LIST_MAX_CUES)
        check("the index is in time order", zip(built, built.dropFirst()).allSatisfy { $0.startMs <= $1.startMs })
        check("the index keeps the earliest lines", built.first?.startMs == 0
              && built.last?.startMs == Int64(C.LINE_LIST_MAX_CUES - 1) * 1000)
        let ties = [SubtitleTimedCue(startMs: 5, endMs: 9, text: "b"), SubtitleTimedCue(startMs: 5, endMs: 7, text: "a")]
        check("equal starts keep their file order", offMain { SubtitleLineIndex.build { ties } } == ties)
        check("an empty list has an empty window", SubtitleLineIndex.window([], aroundShownMs: 0, handSeconds: 0) == 0..<0)
        check("an empty list has no nearest line", SubtitleLineIndex.nearest([], aroundShownMs: 0, handSeconds: 0) == nil)
        let one = [SubtitleTimedCue(startMs: 10_000_000, endMs: 10_001_000, text: "far")]
        check("a line far from the pause is outside the window",
              SubtitleLineIndex.window(one, aroundShownMs: 0, handSeconds: 0) == 0..<0)
        check("a line far from the pause is still the nearest",
              SubtitleLineIndex.nearest(one, aroundShownMs: 0, handSeconds: 0) == 0)
        check("a hand value off the clock has no window",
              SubtitleLineIndex.window(one, aroundShownMs: 10_000_000, handSeconds: .nan) == 0..<0
              && SubtitleLineIndex.nearest(one, aroundShownMs: 10_000_000, handSeconds: .nan) == nil)
        let window = SubtitleLineIndex.window(many.reversed(), aroundShownMs: 6_000_000, handSeconds: 0)
        check("a window of a capped list stays inside it", window.lowerBound >= 0 && window.upperBound <= count)
    }

    @MainActor private static func checkPlainSRT() {
        let cues = [SubtitleTimedCue(startMs: 0, endMs: 1500, text: "first\nsecond line"),
                    SubtitleTimedCue(startMs: 3_600_001, endMs: 3_601_000, text: "an hour in"),
                    SubtitleTimedCue(startMs: 3_601_000, endMs: 3_602_000, text: "12")]
        let file = SubtitleTimingMath.srt(cues) ?? Data()
        check("the app's plain SRT reads back exactly", offMain { SubtitleLineIndex.plainSRT(file) } == cues)
        check("a file that is not plain SRT is refused",
              offMain { SubtitleLineIndex.plainSRT(Data("WEBVTT\n\n00:01.000 --> 00:02.000\nx\n".utf8)) } == nil)
        check("an empty file is refused", offMain { SubtitleLineIndex.plainSRT(Data()) } == nil)
        check("bytes that are not text are refused", offMain { SubtitleLineIndex.plainSRT(Data([0xFF, 0xFE, 0x00])) } == nil)
        check("a cue that ends before it starts is refused", offMain {
            SubtitleLineIndex.plainSRT(Data("1\n00:00:02,000 --> 00:00:01,000\nx\n\n".utf8))
        } == nil)
    }

    // MARK: - Line picker

    @MainActor private static func checkLinePicker() {
        let cues: [SubtitleTimedCue] = (0..<40).map {
            SubtitleTimedCue(startMs: Int64($0) * 10_000, endMs: Int64($0) * 10_000 + 2000, text: "line \($0)")
        }
        let list = SubtitleLineList(subtitleKey: "addon:a", cues: cues, handSeconds: 0.5)
        var picker = SubtitleLinePicker(tool: SubtitleLineTool(opened: .playing, positionMs: 100_000))
        check("opened while playing shows no list", picker.shown.isEmpty && picker.focus == nil && picker.waitsForPause)
        picker.listArrived(list)
        check("the list alone shows nothing before a pause", picker.shown.isEmpty && picker.focus == nil)
        check("a pick before a pause changes nothing", picker.pick(3) == nil)
        picker.paused(atMs: 200_750, byTool: true)
        let window = SubtitleLineIndex.window(cues, aroundShownMs: 200_750, handSeconds: 0.5)
        check("the pause shows the window around it", picker.shown == window && !window.isEmpty)
        check("the nearest line is focused",
              picker.focus == SubtitleLineIndex.nearest(cues, aroundShownMs: 200_750, handSeconds: 0.5))
        check("the line at the pause less the allowance is the nearest", picker.focus == 20)
        let top = picker.shown.lowerBound
        picker.moveFocus(top - (picker.focus ?? 0))
        check("focus reaches the first shown line", picker.focus == top && picker.shown.lowerBound == top)
        picker.moveFocus(-1)
        check("moving past the edge shows one more line", picker.focus == top - 1 && picker.shown.lowerBound == top - 1)
        picker.reveal(earlier: true)
        check("revealing earlier lines adds a page", picker.shown.lowerBound == max(0, top - 1 - SubtitleLinePicker.revealStep))
        picker.reveal(earlier: false)
        picker.moveFocus(10_000)
        check("focus stops at the last line", picker.focus == cues.count - 1 && picker.shown.upperBound == cues.count)
        // The line at 200000 is shown at 200500; the pause at 200750 less 250 ms puts it exactly in time.
        check("picking the nearest line resumes a pause the tool made",
              picker.pick(20) == .changed(handSeconds: 0.5, deltaSeconds: 0, resumes: true))
        check("a line outside the list is not picked", picker.pick(cues.count) == nil && picker.pick(-1) == nil)
        picker.seeked()
        check("a seek hides the list and waits for a new pause", picker.shown.isEmpty && picker.focus == nil
              && picker.waitsForPause && picker.pick(20) == nil)
        var empty = SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 5000))
        empty.listArrived(SubtitleLineList(subtitleKey: "addon:a", cues: [], handSeconds: 0))
        check("an empty list shows nothing and focuses nothing", empty.shown.isEmpty && empty.focus == nil)
        var far = SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 5_000_000))
        far.listArrived(list)
        check("with no line near the pause the nearest one is shown",
              far.shown == (cues.count - 1)..<cues.count && far.focus == cues.count - 1)
    }

    /// The remote and the touch search work on the same picker: a search lists the matching lines of the shown
    /// range, the remote moves only through them, and clearing the search returns to the viewer's own line.
    @MainActor private static func checkLinePickerSearch() {
        let words = ["Where are you going?", "Don\u{2019}t go to the caf\u{E9}.", "Fine.", "Go on then.", "Stay here.",
                     "I said go!", "Quiet now."]
        let cues: [SubtitleTimedCue] = words.enumerated().map { index, text in
            SubtitleTimedCue(startMs: Int64(index) * 10_000, endMs: Int64(index) * 10_000 + 2000, text: text)
        }
        let list = SubtitleLineList(subtitleKey: "addon:a", cues: cues, handSeconds: 0)
        var picker = SubtitleLinePicker(tool: SubtitleLineTool(opened: .paused, positionMs: 40_250))
        picker.listArrived(list)
        check("with no search every shown line is listed", picker.listing.lines == Array(picker.shown)
              && picker.query.isEmpty && picker.listing.focus == picker.focus)
        check("the nearest line is the viewer's line", picker.focus == 4)
        check("a search on the touch surface leaves the picker alone",
              picker.listing(query: "go").lines == [0, 1, 3, 5] && picker.listing(query: "go").focus == 3
              && picker.focus == 4)
        picker.search("GO")
        check("a remote search lists the matches and focuses the one nearest the viewer's line",
              picker.query == "GO" && picker.listing.lines == [0, 1, 3, 5] && picker.focus == 3)
        picker.moveFocus(1)
        check("the remote moves to the next match, never to a hidden line", picker.focus == 5)
        picker.moveFocus(1)
        check("the remote stops at the last match", picker.focus == 5)
        picker.moveFocus(-10)
        check("the remote stops at the first match", picker.focus == 0)
        picker.search("go!")
        check("a search that still matches the line in focus keeps it", picker.focus == 0)
        picker.search("nobody")
        check("a search with no match lists nothing and focuses nothing",
              picker.listing.lines.isEmpty && picker.focus == nil && picker.pick(0) != nil)
        picker.moveFocus(1)
        check("the remote cannot move with nothing listed", picker.focus == nil)
        picker.search("")
        check("clearing the search returns to the viewer's own line", picker.focus == 0
              && picker.listing.lines == Array(picker.shown))
        picker.search("caf\u{E9}")
        picker.paused(atMs: 40_250, byTool: false)
        picker.played()
        picker.paused(atMs: 60_250, byTool: false)
        check("a new pause keeps the search and focuses its match nearest the new line",
              picker.query == "caf\u{E9}" && picker.listing.lines == [1] && picker.focus == 1)
        picker.reveal(earlier: true)
        check("revealing more lines keeps the search", picker.listing.lines == [1])
        let carried = SubtitleLinePicker(tool: picker.tool, query: picker.query)
        check("a picker rebuilt for a new list keeps the search", carried.query == "caf\u{E9}" && carried.focus == nil)
    }
}
