import Foundation

/// One subtitle cue with its own times in milliseconds, as the app's parsers produce it.
struct SubtitleTimedCue: Hashable, Sendable {
    let startMs: Int64
    let endMs: Int64
    let text: String
}

extension SubtitleTimedCue {
    /// A parsed cue in seconds, put on the millisecond grid the prepared native file uses (start rounded down,
    /// end rounded up). Nil off the clock, before zero, empty, or past the cue timeline.
    init?(startSeconds: Double, endSeconds: Double, text: String) {
        guard startSeconds.isFinite, endSeconds.isFinite, startSeconds >= 0, endSeconds > startSeconds,
              endSeconds * 1000 <= Double(SubtitleTimingContract.CUE_TIMELINE_MAX_MS) else { return nil }
        let start = Int64((startSeconds * 1000).rounded(.down))
        let end = Int64((endSeconds * 1000).rounded(.up))
        guard end > start else { return nil }
        self.init(startMs: start, endMs: end, text: text)
    }
}

/// A line tool anchor: when the line started in the video, and its start in the original file.
struct SubtitleAnchor: Hashable, Sendable {
    let videoMs: Int64
    let cueMs: Int64
}

/// The correction the app measured by comparing the cues it sent with the cues the engine returned.
/// When the two lists cannot be paired (different counts, empty, or a time past the timeline) only
/// `foldable` (false) and `confidence` carry meaning; the measured fields are zero and must not be shown.
struct SubtitleCorrectionSummary: Hashable, Sendable {
    let shiftMs: Int64
    let ratePpm: Int32
    let spreadMs: Int64
    let foldable: Bool
    let confidence: UInt16
    /// A partial correction can be measured even when every observed shift is zero.
    var partial = false
}

/// Pure timing arithmetic shared by the hand tools, the frame rate fix and the automatic path.
/// Foundation only, no player or engine access, safe off the main thread. Every result that would
/// leave its bound, and every input that would overflow, returns nil instead of trapping.
enum SubtitleTimingMath {
    private typealias Contract = SubtitleTimingContract

    private static let handBoundTenths = Int64((Contract.HAND_MAX_ABS_S * 10).rounded())
    private static let twoTapMaxGapMs = Int64((Contract.TWO_TAP_MAX_GAP_S * 1000).rounded())
    private static let anchorMinGapMs = Int64((Contract.ANCHOR_MIN_GAP_S * 1000).rounded())
    private static let timeline: ClosedRange<Int64> = 0...Contract.CUE_TIMELINE_MAX_MS

    // MARK: - The 0.1 s grid

    /// `floor((ms + 50) / 100)` with a mathematical floor: half a tenth rounds up, toward positive
    /// infinity, so -150 ms is -0.1 s and -151 ms is -0.2 s.
    static func tenths(fromMs ms: Int64) -> Int64 {
        let quotient = ms / 100
        let remainder = ms % 100
        let floorQuotient = remainder < 0 ? quotient - 1 : quotient
        let floorRemainder = remainder < 0 ? remainder + 100 : remainder
        return floorRemainder >= 50 ? floorQuotient + 1 : floorQuotient
    }

    /// A seconds value on the grid, rounding half up; nil when it is not finite or too large to hold.
    static func tenths(fromSeconds seconds: Double) -> Int64? {
        guard seconds.isFinite else { return nil }
        let scaled = (seconds * 10 + 0.5).rounded(.down)
        guard abs(scaled) < 1e15 else { return nil }
        return Int64(scaled)
    }

    /// The `{d}` text of a tenths value: "+" for zero and above, "-" below, then one decimal.
    static func delayText(tenths: Int64) -> String {
        let size = tenths.magnitude
        return "\(tenths >= 0 ? "+" : "-")\(size / 10).\(size % 10)"
    }

    // MARK: - Hand tools

    /// Match a line I heard: the viewer paused at `pausedAtMs` as the line whose shown start is
    /// `cueShownStartMs` began. Nil when the new hand value would pass the hand bound.
    static func lineAnchorHand(pausedAtMs: Int64, cueShownStartMs: Int64, currentHandSeconds: Double) -> Double? {
        let (heard, early) = pausedAtMs.subtractingReportingOverflow(Contract.LINE_REACTION_MS)
        let (delta, late) = heard.subtractingReportingOverflow(cueShownStartMs)
        guard !early, !late else { return nil }
        return handSeconds(current: currentHandSeconds, plusTenths: tenths(fromMs: delta))
    }

    /// True when the two ear tool presses are further apart than the tool accepts; a gap equal to
    /// the limit is kept.
    static func earTapsTooFarApart(heardAtMs: Int64, seenAtMs: Int64) -> Bool {
        let (gap, overflow) = heardAtMs.subtractingReportingOverflow(seenAtMs)
        return overflow || gap.magnitude > UInt64(twoTapMaxGapMs)
    }

    /// Time it by ear: the line was heard at `heardAtMs` and its subtitle seen at `seenAtMs`; the
    /// reaction time is in both presses and cancels. Nil when the presses are too far apart
    /// (`earTapsTooFarApart`) or the new hand value would pass the hand bound.
    static func earHand(heardAtMs: Int64, seenAtMs: Int64, currentHandSeconds: Double) -> Double? {
        guard !earTapsTooFarApart(heardAtMs: heardAtMs, seenAtMs: seenAtMs) else { return nil }
        return handSeconds(current: currentHandSeconds, plusTenths: tenths(fromMs: heardAtMs - seenAtMs))
    }

    private static func handSeconds(current: Double, plusTenths delta: Int64) -> Double? {
        guard let currentTenths = tenths(fromSeconds: current) else { return nil }
        let (sum, overflow) = currentTenths.addingReportingOverflow(delta)
        guard !overflow, sum.magnitude <= UInt64(handBoundTenths) else { return nil }
        return Double(sum) / 10
    }

    // MARK: - Frame rate

    /// The table ratio two line tool anchors measure, or nil. The anchors must be at least
    /// ANCHOR_MIN_GAP_S apart and run the same way in the video and the file. "No ratio" is a
    /// candidate too and wins a tie, so a drift-free pair never snaps to a neighbouring ratio.
    static func ratio(firstAnchor: SubtitleAnchor, secondAnchor: SubtitleAnchor) -> SubtitleFrameRatio? {
        let times = [firstAnchor.videoMs, firstAnchor.cueMs, secondAnchor.videoMs, secondAnchor.cueMs]
        guard times.allSatisfy({ timeline.contains($0) }) else { return nil }
        let videoGap = secondAnchor.videoMs - firstAnchor.videoMs
        let cueGap = secondAnchor.cueMs - firstAnchor.cueMs
        guard videoGap.magnitude >= UInt64(anchorMinGapMs), cueGap != 0, (videoGap > 0) == (cueGap > 0) else {
            return nil
        }
        let measuredPpm = (Double(videoGap) / Double(cueGap) - 1) * 1e6
        var best: SubtitleFrameRatio?
        var bestDistance = abs(measuredPpm)
        for candidate in SubtitleFrameRatio.allCases {
            let distance = abs(measuredPpm - candidate.ratePpm)
            if distance < bestDistance {
                best = candidate
                bestDistance = distance
            }
        }
        return bestDistance <= Double(Contract.RATIO_SNAP_PPM) ? best : nil
    }

    /// A known rate must explain both viewer matches to within a quarter second.
    /// Fit the intercept on the retimed file's actual rounding grid. Carrying the
    /// last plain hand value into this file would count the drift twice.
    static func measuredDrift(_ first: SubtitleAnchor, _ second: SubtitleAnchor)
        -> (ratio: SubtitleFrameRatio, tenths: Int64)? {
        guard let ratio = ratio(firstAnchor: first, secondAnchor: second),
              let a = scaled(first.cueMs, by: ratio), let b = scaled(second.cueMs, by: ratio),
              abs((second.videoMs - first.videoMs) - (second.cueMs - first.cueMs)) >= 750 else { return nil }
        let firstShift = first.videoMs - a, secondShift = second.videoMs - b
        guard abs(firstShift - secondShift) <= 250 else { return nil }
        let offset = tenths(fromMs: (firstShift + secondShift) / 2)
        guard abs(offset) <= handBoundTenths else { return nil }
        return (ratio, offset)
    }

    /// Every cue multiplied by `ratio`, one mapping for both edges so cues that touch keep touching.
    /// Text, order and count are unchanged. Nil when an input cue is invalid or a retimed cue ends
    /// past the parser timeline.
    static func retimed(_ cues: [SubtitleTimedCue], by ratio: SubtitleFrameRatio) -> [SubtitleTimedCue]? {
        var result: [SubtitleTimedCue] = []
        result.reserveCapacity(cues.count)
        for cue in cues {
            guard cue.startMs >= 0, cue.endMs > cue.startMs,
                  let start = scaled(cue.startMs, by: ratio), let scaledEnd = scaled(cue.endMs, by: ratio) else {
                return nil
            }
            let end = max(scaledEnd, start + 1)
            guard end <= Contract.CUE_TIMELINE_MAX_MS else { return nil }
            result.append(SubtitleTimedCue(startMs: start, endMs: end, text: cue.text))
        }
        return result
    }

    /// `floor(value x numerator / denominator)` for a value that is not negative.
    private static func scaled(_ value: Int64, by ratio: SubtitleFrameRatio) -> Int64? {
        let (product, overflow) = value.multipliedReportingOverflow(by: ratio.numerator)
        return overflow ? nil : product / ratio.denominator
    }

    // MARK: - Plain SRT

    /// Plain SRT, UTF-8 with LF line ends, numbered from 1. Nil for an empty list or any cue that
    /// starts before zero, does not end after it starts, or ends past the parser timeline.
    static func srt(_ cues: [SubtitleTimedCue]) -> Data? {
        guard !cues.isEmpty else { return nil }
        var text = ""
        for (index, cue) in cues.enumerated() {
            guard cue.startMs >= 0, cue.endMs > cue.startMs, cue.endMs <= Contract.CUE_TIMELINE_MAX_MS else {
                return nil
            }
            text += "\(index + 1)\n\(timestamp(cue.startMs)) --> \(timestamp(cue.endMs))\n\(cue.text)\n\n"
        }
        return Data(text.utf8)
    }

    private static func timestamp(_ ms: Int64) -> String {
        "\(padded(ms / 3_600_000, 2)):\(padded(ms / 60_000 % 60, 2)):\(padded(ms / 1000 % 60, 2)),\(padded(ms % 1000, 3))"
    }

    private static func padded(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    // MARK: - Observed correction

    /// What the engine actually did, measured from the cues sent and the cues returned, paired by
    /// index. Measure the lower median shift and rate over the corrected prefix only. A hand
    /// delay changes the entire file, so only a correction covering all cues can be folded.
    static func observedCorrection(
        sent: [SubtitleTimedCue],
        returned: [SubtitleReferenceNativeQuery.RetimedCue],
        confidence: UInt16,
        correctedCueCount: Int? = nil
    ) -> SubtitleCorrectionSummary {
        let unmeasured = SubtitleCorrectionSummary(shiftMs: 0, ratePpm: 0, spreadMs: 0, foldable: false,
                                                   confidence: confidence)
        let count = correctedCueCount ?? sent.count
        guard count > 0, count <= sent.count, sent.count == returned.count else { return unmeasured }
        var returnedStarts: [Int64] = []
        returnedStarts.reserveCapacity(returned.count)
        for (cue, back) in zip(sent, returned) {
            guard timeline.contains(cue.startMs), back.startMs <= UInt64(Contract.CUE_TIMELINE_MAX_MS) else {
                return unmeasured
            }
            returnedStarts.append(Int64(back.startMs))
        }
        let shifts = zip(sent, returnedStarts).map { cue, start in start - cue.startMs }
        guard shifts.dropFirst(count).allSatisfy({ $0 == 0 }) else { return unmeasured }
        let shiftMs = shifts.prefix(count).sorted()[(count - 1) / 2]
        let last = count - 1
        let span = sent[last].startMs - sent[0].startMs
        let ratePpm: Int32
        if span == 0 {
            ratePpm = 0
        } else {
            let returnedSpan = returnedStarts[last] - returnedStarts[0]
            let rate = (Double(returnedSpan - span) * 1e6 / Double(span) + 0.5).rounded(.down)
            ratePpm = Int32(min(max(rate, Double(Int32.min)), Double(Int32.max)))
        }
        let spreadMs = Int64(shifts.map { ($0 - shiftMs).magnitude }.max() ?? 0)
        let partial = count < sent.count
        let foldable = !partial && Int(ratePpm.magnitude) < Contract.RATE_NEGLIGIBLE_PPM
            && spreadMs <= Contract.FOLD_MAX_SPREAD_MS
        return SubtitleCorrectionSummary(shiftMs: shiftMs, ratePpm: ratePpm, spreadMs: spreadMs, foldable: foldable,
                                         confidence: confidence, partial: partial)
    }
}
