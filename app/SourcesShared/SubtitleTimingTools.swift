import Foundation

// The two hand timing tools (design S3, task A7), as pure values the coordinator drives and the player
// surfaces draw. "Match a line I heard" anchors on a pause the viewer makes, never on the moment the tool
// opened; "Sync a spoken line" takes two presses on the same line. Both hand back a change for the normal hand
// path or a refusal; neither reads the clock, the player or the network.

/// What a hand tool gives back: a new hand value (with the change from the current one and, for the line
/// tool, whether playback resumes), or a refusal the viewer sees as a notice.
enum SubtitleToolOutcome: Hashable, Sendable {
    case changed(handSeconds: Double, deltaSeconds: Double, resumes: Bool)
    case refused(SubtitleToolRefusal)

    /// A change that resumes playback (the line tool's own control made the pause).
    var resumes: Bool {
        if case .changed(_, _, true) = self { return true }
        return false
    }

    /// The change from `current` to `hand`, both on the 0.1 s grid; a refusal when either is off the clock.
    fileprivate static func change(from current: Double, to hand: Double?, resumes: Bool) -> SubtitleToolOutcome {
        guard let hand, let before = SubtitleTimingMath.tenths(fromSeconds: current),
              let after = SubtitleTimingMath.tenths(fromSeconds: hand) else { return .refused(.tooFar) }
        return .changed(handSeconds: hand, deltaSeconds: Double(after - before) / 10, resumes: resumes)
    }
}

// MARK: - Line index

/// The active subtitle's lines for the line tool: read off the main thread only, in time order, capped.
enum SubtitleLineIndex {
    private static let windowMs = Int64((SubtitleTimingContract.LINE_WINDOW_S * 1000).rounded())

    /// Reads cues with `read` and returns them in time order (equal starts keep their file order), at most
    /// `LINE_LIST_MAX_CUES`. Nil on the main thread, where nothing is read, and when `read` fails.
    static func build(_ read: () -> [SubtitleTimedCue]?) -> [SubtitleTimedCue]? {
        guard !Thread.isMainThread, let cues = read() else { return nil }
        let ordered = cues.enumerated().sorted {
            $0.element.startMs != $1.element.startMs ? $0.element.startMs < $1.element.startMs : $0.offset < $1.offset
        }
        return ordered.prefix(SubtitleTimingContract.LINE_LIST_MAX_CUES).map(\.element)
    }

    /// The lines whose shown start (`startMs` plus the hand value on the grid) is within `LINE_WINDOW_S` of
    /// `aroundShownMs`, as one range; empty when none is, or when the hand value is off the clock.
    static func window(_ cues: [SubtitleTimedCue], aroundShownMs: Int64, handSeconds: Double) -> Range<Int> {
        guard let shift = shiftMs(handSeconds) else { return 0..<0 }
        var start: Int?
        var end = 0
        for (index, cue) in cues.enumerated() {
            guard let shown = shownStart(cue, shift), distance(shown, aroundShownMs) <= UInt64(windowMs) else { continue }
            if start == nil { start = index }
            end = index + 1
        }
        return start.map { $0..<end } ?? 0..<0
    }

    /// The line whose shown start is closest to `aroundShownMs` less `LINE_REACTION_MS`; the earlier one on a
    /// tie. Nil for an empty list or a hand value off the clock.
    static func nearest(_ cues: [SubtitleTimedCue], aroundShownMs: Int64, handSeconds: Double) -> Int? {
        guard let shift = shiftMs(handSeconds) else { return nil }
        let (target, overflow) = aroundShownMs.subtractingReportingOverflow(SubtitleTimingContract.LINE_REACTION_MS)
        guard !overflow else { return nil }
        var best: (index: Int, distance: UInt64)?
        for (index, cue) in cues.enumerated() {
            guard let shown = shownStart(cue, shift) else { continue }
            let gap = distance(shown, target)
            if best.map({ gap < $0.distance }) ?? true { best = (index, gap) }
        }
        return best?.index
    }

    /// Reads the plain SRT the app and the engine write (an index line, a timing line, the text, a blank
    /// line). Nil for anything else, for no cue at all, and on the main thread.
    static func plainSRT(_ data: Data) -> [SubtitleTimedCue]? {
        guard !Thread.isMainThread, let text = String(data: data, encoding: .utf8) else { return nil }
        var cues: [SubtitleTimedCue] = []
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let first = lines.first {
            guard !first.isEmpty else {
                lines = lines.dropFirst()
                continue
            }
            guard first.allSatisfy(\.isASCII), Int(first) != nil, lines.count >= 3,
                  let times = timing(lines[lines.startIndex + 1]) else { return nil }
            let body = lines.dropFirst(2).prefix { !$0.isEmpty }
            guard !body.isEmpty, times.end > times.start else { return nil }
            cues.append(SubtitleTimedCue(startMs: times.start, endMs: times.end, text: body.joined(separator: "\n")))
            lines = lines.dropFirst(2 + body.count)
            guard cues.count < SubtitleTimingContract.LINE_LIST_MAX_CUES else { break }
        }
        return cues.isEmpty ? nil : cues
    }

    private static func shiftMs(_ handSeconds: Double) -> Int64? {
        SubtitleTimingMath.tenths(fromSeconds: handSeconds).map { $0 * 100 }
    }

    private static func shownStart(_ cue: SubtitleTimedCue, _ shift: Int64) -> Int64? {
        let (shown, overflow) = cue.startMs.addingReportingOverflow(shift)
        return overflow ? nil : shown
    }

    /// `|a - b|` without overflow.
    private static func distance(_ a: Int64, _ b: Int64) -> UInt64 {
        a >= b ? UInt64(bitPattern: a &- b) : UInt64(bitPattern: b &- a)
    }

    /// "HH:MM:SS,mmm --> HH:MM:SS,mmm" in milliseconds.
    static func timing(_ line: Substring) -> (start: Int64, end: Int64)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == "-->", let start = stamp(parts[0]), let end = stamp(parts[2]) else { return nil }
        return (start, end)
    }

    private static func stamp(_ text: Substring) -> Int64? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 3, let seconds = fields.last?.split(separator: ",", omittingEmptySubsequences: false),
              seconds.count == 2, seconds[1].count == 3, fields[1].count == 2, seconds[0].count == 2,
              fields[0].count >= 2, fields[0].count <= 3,
              let hours = digits(fields[0]), let minutes = digits(fields[1]), let whole = digits(seconds[0]),
              let millis = digits(seconds[1]), minutes < 60, whole < 60 else { return nil }
        let total = ((hours * 60 + minutes) * 60 + whole) * 1000 + millis
        return total <= SubtitleTimingContract.CUE_TIMELINE_MAX_MS ? total : nil
    }

    private static func digits(_ text: Substring) -> Int64? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(text)
    }
}

// MARK: - Line tool

/// Where the line tool anchors: the position the viewer paused at, the seek generation it was taken in, and
/// whether the tool's own Pause control (or the remote key while it waited) made the pause.
struct SubtitleLineAnchor: Hashable, Sendable {
    let pausedAtMs: Int64
    let seekGeneration: Int
    let pausedByTool: Bool
}

/// "Match a line I heard": the anchor is a pause the viewer makes, never the moment the tool opened. A seek
/// drops it, and so does playing on.
struct SubtitleLineTool: Hashable, Sendable {
    enum Playback: Hashable, Sendable {
        case paused, playing
    }

    private(set) var anchor: SubtitleLineAnchor?
    private(set) var seekGeneration = 0

    /// Opened while paused, the paused position anchors at once; opened while playing, nothing is computed
    /// until the viewer pauses.
    init(opened playback: Playback, positionMs: Int64) {
        if playback == .paused { anchor = Self.anchor(at: positionMs, generation: 0, byTool: false) }
    }

    var waitsForPause: Bool { anchor == nil }

    /// The player paused. A pause while already anchored changes nothing, so the player's own echo of a pause
    /// the tool asked for keeps the tool's mark.
    mutating func paused(atMs positionMs: Int64, byTool: Bool) {
        guard anchor == nil else { return }
        anchor = Self.anchor(at: positionMs, generation: seekGeneration, byTool: byTool)
    }

    mutating func played() {
        anchor = nil
    }

    mutating func seeked() {
        anchor = nil
        seekGeneration &+= 1
    }

    /// Picks a line shown from `cueShownStartMs`: `hand + (pause - LINE_REACTION_MS - shown)` on the grid.
    /// No anchor: no change. Beyond the hand bound: refused.
    func pick(cueShownStartMs: Int64, currentHandSeconds: Double) -> SubtitleToolOutcome? {
        guard let anchor else { return nil }
        let hand = SubtitleTimingMath.lineAnchorHand(pausedAtMs: anchor.pausedAtMs, cueShownStartMs: cueShownStartMs,
                                                     currentHandSeconds: currentHandSeconds)
        return .change(from: currentHandSeconds, to: hand, resumes: anchor.pausedByTool)
    }

    private static func anchor(at positionMs: Int64, generation: Int, byTool: Bool) -> SubtitleLineAnchor? {
        positionMs >= 0 ? SubtitleLineAnchor(pausedAtMs: positionMs, seekGeneration: generation, pausedByTool: byTool) : nil
    }
}

// MARK: - Line search

/// What the line picker lists: the lines in order, by their index in the file, and the one in focus.
struct SubtitleLineListing: Hashable, Sendable {
    let lines: [Int]
    let focus: Int?
}

/// The line picker's search (design S3): a line is listed when its words hold the words typed, whatever their
/// case, accents, apostrophes and punctuation. Every app follows the same rules (the shared lineSearchKey and
/// lineSearch vectors), so one search lists the same lines everywhere.
enum SubtitleLineSearch {
    /// Dropped before anything else, so "don't", "don\u{2019}t" and "dont" are the same word.
    private static let apostrophes: Set<Unicode.Scalar> = ["\u{27}", "\u{2018}", "\u{2019}", "\u{2BC}", "\u{60}", "\u{B4}",
                                                           "\u{FF07}"]

    /// The text a search compares: no apostrophes, lower case, compatibility decomposed with every combining
    /// mark removed, final sigma as sigma, and each run of anything that is neither a letter nor a number as one
    /// space, trimmed.
    static func key(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.lazy.filter { !apostrophes.contains($0) })
        let decomposed = String(kept).lowercased().decomposedStringWithCompatibilityMapping
        var key = String.UnicodeScalarView()
        var gap = false
        for scalar in decomposed.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                continue
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                if gap, !key.isEmpty { key.append(" ") }
                gap = false
                key.append(scalar == "\u{3C2}" ? "\u{3C3}" : scalar)
            default:
                gap = true
            }
        }
        return String(key)
    }

    /// Whether `query` searches at all: one with no letter or number lists every line.
    static func searches(_ query: String) -> Bool {
        !key(query).isEmpty
    }

    /// The listed lines whose key holds the key of `query`, in order, and the line to focus: `selected` while it
    /// is listed, else the listed line nearest to it (the earlier on a tie), else the first. Every line, and
    /// `selected` as it is, for a query that does not search.
    static func filter(_ lines: [(index: Int, text: String)], query: String, selected: Int?) -> SubtitleLineListing {
        let wanted = Array(key(query).unicodeScalars)
        guard !wanted.isEmpty else { return SubtitleLineListing(lines: lines.map(\.index), focus: selected) }
        let matches = lines.filter { holds(Array(key($0.text).unicodeScalars), wanted) }.map(\.index)
        return SubtitleLineListing(lines: matches, focus: nearest(in: matches, to: selected))
    }

    private static func nearest(in lines: [Int], to selected: Int?) -> Int? {
        guard let selected else { return lines.first }
        var best: Int?
        for index in lines {
            let gap = (index - selected).magnitude
            if best.map({ gap < ($0 - selected).magnitude }) ?? true { best = index }
        }
        return best
    }

    /// `part` inside `text`, scalar by scalar: a search never depends on how letters group into characters.
    private static func holds(_ text: [Unicode.Scalar], _ part: [Unicode.Scalar]) -> Bool {
        guard part.count <= text.count else { return false }
        for start in 0...(text.count - part.count) where text[start..<(start + part.count)].elementsEqual(part) {
            return true
        }
        return false
    }
}

/// The lines the picker lists: the file on screen, and the hand value the player applies on top of it.
struct SubtitleLineList: Hashable, Sendable {
    let subtitleKey: String
    let cues: [SubtitleTimedCue]
    let handSeconds: Double
}

/// Both rows describe the same cue on the selected timing base. No player or storage write is
/// needed to compare them, so cancelling also keeps an existing correction or frame-rate adjustment.
struct SubtitleLineComparison: Hashable, Sendable {
    let id = UUID()
    let index: Int
    let text: String
    let currentMs: Int64
    let adjustedMs: Int64
    var applyFocused = false

    static var title: String { NSLocalizedString("Compare timing", comment: "Compare one subtitle line") }
    static var cancelTitle: String { NSLocalizedString("Cancel", comment: "Keep current subtitle timing") }
    static var applyTitle: String { NSLocalizedString("Apply", comment: "Use adjusted subtitle timing") }
    var currentText: String { NSLocalizedString("Current", comment: "Current subtitle start") + "  " + Self.time(currentMs) }
    var adjustedText: String { NSLocalizedString("Adjusted", comment: "Proposed subtitle start") + "  " + Self.time(adjustedMs) }

    static func time(_ ms: Int64) -> String {
        let n = ms.magnitude
        return (ms < 0 ? "−" : "") + String(format: "%02llu:%02llu:%02llu.%03llu",
                                           n / 3_600_000, n / 60_000 % 60, n / 1000 % 60, n % 1000)
    }
}

/// The line picker: the line tool plus the list it shows once anchored. The window of `LINE_WINDOW_S` each
/// side of the pause shows first, with the nearest line focused; the rest comes into view by scrolling. A
/// search lists only the shown lines that match it; the line the viewer was on is kept, so clearing the search
/// goes back to it.
struct SubtitleLinePicker: Hashable, Sendable {
    /// Lines added at an edge of the shown range when the viewer scrolls to it.
    static let revealStep = 40

    private(set) var tool: SubtitleLineTool
    private(set) var list: SubtitleLineList?
    private(set) var shown: Range<Int> = 0..<0
    private(set) var focus: Int?
    private(set) var presentation = UUID()
    private(set) var comparison: SubtitleLineComparison?
    /// The search a remote typed. Touch and pointer surfaces keep their own and ask `listing(query:)`.
    private(set) var query: String
    /// The viewer's own line: the nearest at the pause, then wherever the remote moved. While a search hides
    /// it, the focus is on the match nearest to it.
    private var chosen: Int?

    init(tool: SubtitleLineTool, query: String = "") {
        self.tool = tool
        self.query = query
    }

    /// The shown lines `query` lists, and the one to focus: the viewer's own line while it is listed.
    func listing(query: String) -> SubtitleLineListing {
        guard let list else { return SubtitleLineListing(lines: [], focus: nil) }
        let lines = shown.map { (index: $0, text: list.cues[$0].text) }
        return SubtitleLineSearch.filter(lines, query: query, selected: chosen)
    }

    /// What the picker lists for its own search.
    var listing: SubtitleLineListing { listing(query: query) }

    /// A remote's search: the focus goes to the listed line nearest the viewer's own.
    mutating func search(_ text: String) {
        guard comparison == nil else { return }
        query = text
        focus = listing.focus
    }

    var waitsForPause: Bool { tool.waitsForPause }

    mutating func listArrived(_ list: SubtitleLineList) {
        invalidateComparison()
        self.list = list
        place()
    }

    mutating func paused(atMs positionMs: Int64, byTool: Bool) {
        tool.paused(atMs: positionMs, byTool: byTool)
        place()
    }

    mutating func played() {
        invalidateComparison()
        tool.played()
        place()
    }

    mutating func seeked() {
        invalidateComparison()
        tool.seeked()
        place()
    }

    /// Moves the focus by `step` lines within the list, showing the line it lands on; during a search, by
    /// `step` listed lines, never onto a line the search hides.
    mutating func moveFocus(_ step: Int) {
        guard comparison == nil else { return }
        guard let current = focus, let count = list?.cues.count, count > 0 else { return }
        if SubtitleLineSearch.searches(query) {
            let lines = listing.lines
            guard let at = lines.firstIndex(of: current) else { return }
            let (sum, overflow) = at.addingReportingOverflow(step)
            let next = lines[overflow ? (step < 0 ? 0 : lines.count - 1) : min(max(sum, 0), lines.count - 1)]
            focus = next
            chosen = next
            return
        }
        let (sum, overflow) = current.addingReportingOverflow(step)
        let next = overflow ? (step < 0 ? 0 : count - 1) : min(max(sum, 0), count - 1)
        focus = next
        chosen = next
        shown = min(shown.lowerBound, next)..<max(shown.upperBound, next + 1)
    }

    /// Shows up to `revealStep` more lines before (`earlier`) or after the shown range.
    mutating func reveal(earlier: Bool) {
        guard focus != nil, let count = list?.cues.count else { return }
        shown = earlier
            ? max(0, shown.lowerBound - Self.revealStep)..<shown.upperBound
            : shown.lowerBound..<min(count, shown.upperBound + Self.revealStep)
    }

    /// Picks line `index` of the list. No anchor, no list or an index outside it: no change.
    func pick(_ index: Int) -> SubtitleToolOutcome? {
        guard let list, list.cues.indices.contains(index), let shift = SubtitleTimingMath.tenths(fromSeconds: list.handSeconds)
        else { return nil }
        let (shown, overflow) = list.cues[index].startMs.addingReportingOverflow(shift * 100)
        guard !overflow else { return tool.waitsForPause ? nil : .refused(.tooFar) }
        return tool.pick(cueShownStartMs: shown, currentHandSeconds: list.handSeconds)
    }

    private mutating func invalidateComparison() {
        comparison = nil
        presentation = UUID()
    }

    /// Only a currently listed row can open a comparison. The original tap never commits a change.
    mutating func compare(_ index: Int) -> SubtitleToolRefusal? {
        guard comparison == nil, let list, shown.contains(index), list.cues.indices.contains(index),
              !list.cues[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let outcome = pick(index) else { return nil }
        if case .refused(let refusal) = outcome { return refusal }
        guard case .changed(let seconds, _, _) = outcome,
              let current = SubtitleTimingMath.tenths(fromSeconds: list.handSeconds),
              let adjusted = SubtitleTimingMath.tenths(fromSeconds: seconds) else { return .tooFar }
        let cue = list.cues[index]
        let (before, overflow) = cue.startMs.addingReportingOverflow(current * 100)
        let (after, late) = cue.startMs.addingReportingOverflow(adjusted * 100)
        guard !overflow, !late else { return .tooFar }
        comparison = SubtitleLineComparison(index: index, text: cue.text, currentMs: before, adjustedMs: after)
        return nil
    }

    mutating func focusComparison(_ id: UUID, apply: Bool) {
        if comparison?.id == id { comparison?.applyFocused = apply }
    }

    mutating func cancelComparison(_ id: UUID) {
        if comparison?.id == id { comparison = nil }
    }

    /// The window around the anchor with the nearest line focused; with no line near the pause, the nearest
    /// line alone. Nothing while waiting for a pause or for the list. A search stays, and focuses its match
    /// nearest that line.
    private mutating func place() {
        guard let anchor = tool.anchor, let list,
              let nearest = SubtitleLineIndex.nearest(list.cues, aroundShownMs: anchor.pausedAtMs,
                                                      handSeconds: list.handSeconds) else {
            shown = 0..<0
            focus = nil
            chosen = nil
            return
        }
        let window = SubtitleLineIndex.window(list.cues, aroundShownMs: anchor.pausedAtMs, handSeconds: list.handSeconds)
        shown = min(window.isEmpty ? nearest : window.lowerBound, nearest)..<max(window.upperBound, nearest + 1)
        chosen = nearest
        focus = listing.focus
    }
}

// MARK: - Ear tool

/// Match one spoken line to its subtitle. Touch identifies each event directly. A remote or keyboard
/// records two moments, then asks which happened first. The adjustment is `hand + (heard - seen)`.
struct SubtitleEarTool: Hashable, Sendable {
    enum Form: Hashable, Sendable {
        case touch, remote
    }

    enum Control: Hashable, Sendable {
        case hear, see, mark
    }

    enum Answer: Hashable, Sendable {
        case sound, subtitle
    }

    private typealias C = SubtitleTimingContract
    private(set) var form: Form
    private(set) var isPaused: Bool
    private(set) var heardAtMs: Int64?
    private(set) var seenAtMs: Int64?
    private(set) var marksMs: [Int64] = []
    private var firstPressUptimeMs: Int64?
    private(set) var focusedAnswer: Answer = .sound

    init(form: Form, paused: Bool = false) {
        self.form = form
        isPaused = paused
    }

    var prompt: SubtitleTimingContract.Copy {
        if awaitsAnswer { return C.T_EAR_QUESTION }
        if isPaused { return C.T_EAR_PROMPT_PAUSED }
        if form == .remote { return isHalfway ? C.T_EAR_PROMPT_AGAIN : C.T_EAR_PROMPT_REMOTE }
        if heardAtMs != nil { return C.T_EAR_PROMPT_SEE }
        if seenAtMs != nil { return C.T_EAR_PROMPT_HEAR }
        return C.T_EAR_PROMPT_TOUCH
    }

    var markLabel: SubtitleTimingContract.Copy {
        isHalfway ? C.T_EAR_MARK_AGAIN : C.T_EAR_MARK
    }

    /// The virtual tvOS buttons follow the physical remote, including a distinct identity for each mark.
    var focusedControl: SubtitleTimingContract.Copy {
        if awaitsAnswer { return focusedAnswer == .sound ? C.T_EAR_SOUND : C.T_EAR_SUBTITLE }
        return isPaused ? C.T_EAR_PLAY : markLabel
    }

    var remoteControls: [SubtitleTimingContract.Copy] {
        awaitsAnswer ? [C.T_EAR_SOUND, C.T_EAR_SUBTITLE] : [focusedControl]
    }

    /// One press made, the other still to come.
    var isHalfway: Bool {
        form == .touch ? (heardAtMs == nil) != (seenAtMs == nil) : marksMs.count == 1
    }

    /// Both marks made on a remote: the bar asks which came first.
    var awaitsAnswer: Bool { form == .remote && marksMs.count == 2 }

    /// Measure the shift on the video timeline. Uptime only bounds how long the same line can be pending.
    mutating func press(_ control: Control, atMs: Int64, currentHandSeconds: Double,
                        uptimeMs: Int64? = nil) -> SubtitleToolOutcome? {
        guard !isPaused, !awaitsAnswer else { return nil }
        switch (form, control) {
        case (.touch, .mark):
            guard !isHalfway else { return nil }
            form = .remote
        case (.touch, .hear): guard heardAtMs == nil else { return nil }
        case (.touch, .see): guard seenAtMs == nil else { return nil }
        case (.remote, .mark): break
        case (.remote, .hear), (.remote, .see): return nil
        }
        let now = uptimeMs ?? atMs
        if let first = firstPressUptimeMs, let previous = marksMs.first ?? seenAtMs ?? heardAtMs {
            guard atMs > previous, now >= first,
                  !SubtitleTimingMath.earTapsTooFarApart(heardAtMs: now, seenAtMs: first),
                  !SubtitleTimingMath.earTapsTooFarApart(heardAtMs: atMs, seenAtMs: previous)
            else { return finish(.refused(.tapsApart)) }
        } else {
            firstPressUptimeMs = now
        }
        switch control {
        case .hear: heardAtMs = atMs
        case .see: seenAtMs = atMs
        case .mark:
            marksMs.append(atMs)
            return nil
        }
        guard let heard = heardAtMs, let seen = seenAtMs else { return nil }
        return finish(Self.outcome(heard: heard, seen: seen, current: currentHandSeconds))
    }

    /// The answer to "Which came first?" after both marks.
    mutating func answer(_ first: Answer, currentHandSeconds: Double) -> SubtitleToolOutcome? {
        guard awaitsAnswer else { return nil }
        let (heard, seen) = first == .sound ? (marksMs[0], marksMs[1]) : (marksMs[1], marksMs[0])
        return finish(Self.outcome(heard: heard, seen: seen, current: currentHandSeconds))
    }

    /// Left and Right only change focus while the choices are visible.
    mutating func moveAnswerFocus(_ step: Int) {
        guard awaitsAnswer, step != 0 else { return }
        focusedAnswer = step < 0 ? .sound : .subtitle
    }

    /// A pause cannot separate the two marks. A completed measurement can still be answered while paused.
    mutating func playbackPaused() -> SubtitleToolOutcome? {
        isPaused = true
        return isHalfway ? finish(.refused(.tapsApart)) : nil
    }

    mutating func playbackResumed() { isPaused = false }

    /// A seek or a replacement timing invalidates the question as well as a single mark.
    mutating func interrupted() -> SubtitleToolOutcome? {
        guard isHalfway || awaitsAnswer else { return nil }
        return finish(.refused(.tapsApart))
    }

    private mutating func finish(_ outcome: SubtitleToolOutcome) -> SubtitleToolOutcome {
        self = SubtitleEarTool(form: form, paused: isPaused)
        return outcome
    }

    private static func outcome(heard: Int64, seen: Int64, current: Double) -> SubtitleToolOutcome {
        guard !SubtitleTimingMath.earTapsTooFarApart(heardAtMs: heard, seenAtMs: seen) else { return .refused(.tapsApart) }
        let hand = SubtitleTimingMath.earHand(heardAtMs: heard, seenAtMs: seen, currentHandSeconds: current)
        return .change(from: current, to: hand, resumes: false)
    }
}
