package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingContract.ANCHOR_MIN_GAP_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.CUE_TIMELINE_MAX_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.FOLD_MAX_SPREAD_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.HAND_MAX_ABS_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.LINE_REACTION_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.LINE_WINDOW_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.RATE_NEGLIGIBLE_PPM
import com.vortx.android.player.subtitles.SubtitleTimingContract.RATIO_SNAP_PPM
import com.vortx.android.player.subtitles.SubtitleTimingContract.TWO_TAP_MAX_GAP_S
import kotlin.math.abs
import kotlin.math.sign

/** One subtitle line with its text, in milliseconds of the file as the app holds it. */
data class TimedCue(val startMs: Long, val endMs: Long, val text: String)

/**
 * What a reference correction did, measured by the app from the cues it sent and the cues that came back
 * (design 5.1), never from the engine's own offset and drift figures. When the two lists cannot be paired
 * nothing is measured: [measured] is false, the summary carries no number and never folds, and only
 * [confidence] carries meaning.
 */
data class SubtitleCorrectionSummary(
    val shiftMs: Long,
    val ratePpm: Int,
    val spreadMs: Long,
    val foldable: Boolean,
    val confidence: Int,
    val measured: Boolean = true,
) {
    init {
        require(measured || (shiftMs == 0L && ratePpm == 0 && spreadMs == 0L && !foldable)) {
            "An unmeasured correction carries no number"
        }
    }

    companion object {
        /** A correction the app could not measure (design decision 2): no shift, no rate, never folded. */
        fun unmeasured(confidence: Int) = SubtitleCorrectionSummary(0, 0, 0, foldable = false, confidence = confidence, measured = false)
    }
}

/**
 * Pure subtitle timing arithmetic shared by every player: the two hand tools, the two-anchor frame rate
 * check, cue retiming, plain SRT output, the observed correction and the line tool window. Each function
 * follows the conventions block of scripts/tests/fixtures/subtitle-timing-vectors.json, which the Apple
 * and web apps replay too. Hand values are whole tenths of a second; nothing here touches a player.
 */
object SubtitleTimingMath {
    /** A line tool anchor: when the line started in the video and its start in the original file. */
    data class Anchor(val videoMs: Long, val cueMs: Long)

    enum class HandRefusal(val noticeId: String) { TOO_FAR("N_TOO_FAR"), TAPS_APART("N_TAPS_APART") }

    sealed interface HandResult {
        data class Accepted(val tenths: Long) : HandResult {
            val handSeconds: Double get() = tenths / 10.0
        }
        data class Refused(val reason: HandRefusal) : HandResult
    }

    /** Index range [start, end) of the listed lines and the line to focus, or null for an empty list. */
    data class LineWindow(val start: Int, val end: Int, val nearest: Int?)

    private const val HAND_BOUND_TENTHS = HAND_MAX_ABS_S * 10

    // Far past any value the hand state can hold; refusing it keeps the tenths arithmetic from saturating.
    private const val UNREACHABLE_HAND_S = 1e9

    /** Milliseconds to tenths, rounding half up toward positive infinity (-150 ms is -0.1 s). */
    fun toTenths(ms: Long): Long = Math.floorDiv(ms + 50, 100L)

    /** Seconds to tenths, rounding half up like toTenths. */
    fun tenthsOf(seconds: Double): Long = Math.round(seconds * 10)

    /** The {d} text: a sign (plus for zero), whole seconds, one decimal, ASCII only. */
    fun formatTenths(tenths: Long): String {
        val size = abs(tenths)
        return "${if (tenths >= 0) "+" else "-"}${size / 10}.${size % 10}"
    }

    /** Line tool: the viewer paused at [pausedAtMs] as the line shown at [cueShownStartMs] started. */
    fun lineAnchorHandResult(pausedAtMs: Long, cueShownStartMs: Long, currentHandSeconds: Double): HandResult =
        withinHandBound(currentHandSeconds, pausedAtMs - LINE_REACTION_MS - cueShownStartMs)

    fun lineAnchorHand(pausedAtMs: Long, cueShownStartMs: Long, currentHandSeconds: Double): Double? =
        (lineAnchorHandResult(pausedAtMs, cueShownStartMs, currentHandSeconds) as? HandResult.Accepted)?.handSeconds

    /** Ear tool: the line was heard at [heardAtMs] and its subtitle seen at [seenAtMs]; reaction time cancels. */
    fun earHandResult(heardAtMs: Long, seenAtMs: Long, currentHandSeconds: Double): HandResult {
        val gapMs = heardAtMs - seenAtMs
        if (abs(gapMs) > TWO_TAP_MAX_GAP_S * 1000) return HandResult.Refused(HandRefusal.TAPS_APART)
        return withinHandBound(currentHandSeconds, gapMs)
    }

    fun earHand(heardAtMs: Long, seenAtMs: Long, currentHandSeconds: Double): Double? =
        (earHandResult(heardAtMs, seenAtMs, currentHandSeconds) as? HandResult.Accepted)?.handSeconds

    private fun withinHandBound(currentHandSeconds: Double, deltaMs: Long): HandResult {
        if (!currentHandSeconds.isFinite() || abs(currentHandSeconds) > UNREACHABLE_HAND_S) {
            return HandResult.Refused(HandRefusal.TOO_FAR)
        }
        val tenths = tenthsOf(currentHandSeconds) + toTenths(deltaMs)
        return if (abs(tenths) > HAND_BOUND_TENTHS) HandResult.Refused(HandRefusal.TOO_FAR) else HandResult.Accepted(tenths)
    }

    /**
     * The table ratio two anchors at least ANCHOR_MIN_GAP_S apart point to, or null. "No ratio" competes as
     * a candidate at 0 ppm and wins a tie, so a drift-free pair never snaps to 24 or 23.976 fps.
     */
    fun ratio(first: Anchor, second: Anchor): SubtitleFrameRatio? {
        val videoGap = second.videoMs - first.videoMs
        val cueGap = second.cueMs - first.cueMs
        if (abs(videoGap) < ANCHOR_MIN_GAP_S * 1000 || cueGap == 0L || videoGap.sign != cueGap.sign) return null
        val measuredPpm = (videoGap.toDouble() / cueGap - 1.0) * 1e6
        var best: SubtitleFrameRatio? = null
        var bestDistance = abs(measuredPpm)
        for (candidate in SubtitleFrameRatio.entries) {
            val distance = abs(measuredPpm - candidate.ppm)
            if (distance < bestDistance) {
                best = candidate
                bestDistance = distance
            }
        }
        return best?.takeIf { bestDistance <= RATIO_SNAP_PPM }
    }

    /**
     * Every cue multiplied by [ratio] with one mapping for both edges, so touching cues keep touching. Null
     * when a cue is invalid or a retimed cue would end past CUE_TIMELINE_MAX_MS; the viewer's choice is then
     * refused and nothing changes.
     */
    fun retimed(cues: List<TimedCue>, ratio: SubtitleFrameRatio): List<TimedCue>? {
        val out = ArrayList<TimedCue>(cues.size)
        for (cue in cues) {
            if (cue.startMs < 0 || cue.endMs <= cue.startMs || cue.endMs > CUE_TIMELINE_MAX_MS * 2) return null
            val startMs = cue.startMs * ratio.numerator / ratio.denominator
            val endMs = maxOf(cue.endMs * ratio.numerator / ratio.denominator, startMs + 1)
            if (endMs > CUE_TIMELINE_MAX_MS) return null
            out.add(TimedCue(startMs, endMs, cue.text))
        }
        return out
    }

    /** Plain UTF-8 SRT with LF line ends, or null for an empty list or any cue outside the timeline. */
    fun srt(cues: List<TimedCue>): ByteArray? {
        if (cues.isEmpty()) return null
        val out = StringBuilder()
        cues.forEachIndexed { index, cue ->
            if (cue.startMs < 0 || cue.endMs <= cue.startMs || cue.endMs > CUE_TIMELINE_MAX_MS) return null
            out.append(index + 1).append('\n')
                .append(timestamp(cue.startMs)).append(" --> ").append(timestamp(cue.endMs)).append('\n')
                .append(cue.text).append("\n\n")
        }
        return out.toString().toByteArray(Charsets.UTF_8)
    }

    private fun timestamp(ms: Long): String =
        "${(ms / 3_600_000).toString().padStart(2, '0')}:${(ms / 60_000 % 60).toString().padStart(2, '0')}:" +
            "${(ms / 1000 % 60).toString().padStart(2, '0')},${(ms % 1000).toString().padStart(3, '0')}"

    /**
     * Pair [sent] and [returned] by index. Measure the lower median shift and rate over the corrected
     * prefix only. A hand delay affects every cue, so only whole-file corrections can be folded.
     */
    internal fun observedCorrection(
        sent: List<TimedCue>,
        returned: List<SubtitleReferenceQuery.RetimedCue>,
        confidence: Int,
        correctedCueCount: Int = sent.size,
    ): SubtitleCorrectionSummary {
        val inTimeline = sent.all { it.startMs in 0..CUE_TIMELINE_MAX_MS } && returned.all { it.startMs in 0..CUE_TIMELINE_MAX_MS }
        if (correctedCueCount !in 1..sent.size || sent.size != returned.size || !inTimeline) {
            return SubtitleCorrectionSummary.unmeasured(confidence)
        }
        val shifts = sent.indices.map { returned[it].startMs - sent[it].startMs }
        if (shifts.subList(correctedCueCount, shifts.size).any { it != 0L }) {
            return SubtitleCorrectionSummary.unmeasured(confidence)
        }
        val last = correctedCueCount - 1
        val shiftMs = shifts.subList(0, correctedCueCount).sorted()[last / 2]
        val span = sent[last].startMs - sent.first().startMs
        val ratePpm = if (span == 0L) 0L else {
            // floor(change x 1e6 / span + 1/2) in exact integers; every time is inside the timeline, so no overflow.
            val change = (returned[last].startMs - returned.first().startMs) - span
            Math.floorDiv(change * 2_000_000 + span, span * 2)
        }
        val rate = ratePpm.coerceIn(-Int.MAX_VALUE.toLong(), Int.MAX_VALUE.toLong()).toInt()
        val spreadMs = shifts.maxOf { abs(it - shiftMs) }
        val foldable = correctedCueCount == sent.size && abs(rate) < RATE_NEGLIGIBLE_PPM && spreadMs <= FOLD_MAX_SPREAD_MS
        return SubtitleCorrectionSummary(shiftMs, rate, spreadMs, foldable, confidence)
    }

    /**
     * The line tool list around [aroundShownMs]: every line whose shown start (start plus the hand value) is
     * within LINE_WINDOW_S, and the line nearest to the pause less the reaction allowance (earlier on a tie).
     */
    fun lineWindow(cues: List<TimedCue>, aroundShownMs: Long, handSeconds: Double): LineWindow {
        val handMs = if (handSeconds.isFinite()) tenthsOf(handSeconds) * 100 else 0L
        val target = aroundShownMs - LINE_REACTION_MS
        var start = -1
        var end = 0
        var nearest: Int? = null
        var nearestDistance = Long.MAX_VALUE
        for ((index, cue) in cues.withIndex()) {
            val shown = cue.startMs + handMs
            if (abs(shown - aroundShownMs) <= LINE_WINDOW_S * 1000) {
                if (start < 0) start = index
                end = index + 1
            }
            val distance = abs(shown - target)
            if (distance < nearestDistance) {
                nearest = index
                nearestDistance = distance
            }
        }
        return LineWindow(if (start < 0) 0 else start, end, nearest)
    }
}
