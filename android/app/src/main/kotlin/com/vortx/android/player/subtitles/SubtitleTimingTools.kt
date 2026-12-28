package com.vortx.android.player.subtitles

import android.os.Looper
import com.vortx.android.player.subtitles.SubtitleTimingContract.HAND_MAX_ABS_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.LINE_LIST_MAX_CUES
import kotlin.math.abs
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

// The two hand tools of design S3 as pure state, and the line list the line tool reads (task K7). The host
// feeds them playback events and turns their results into machine events; nothing here touches a player.

/**
 * "Match a line I heard". [anchorMs] is the position the viewer paused at, or null while the tool waits for a
 * pause. [pausedByTool] says the tool's own Pause control (or the play and pause key while it waits) made it.
 */
data class SubtitleLineTool(val anchorMs: Long?, val pausedByTool: Boolean) {
    enum class PausedBy { TOOL_CONTROL, VIEWER }

    sealed interface Event {
        data class Pause(val positionMs: Long, val by: PausedBy) : Event
        data object Play : Event
        data class Seek(val positionMs: Long) : Event
    }

    sealed interface Pick {
        /** The new hand value; playback resumes only when the tool's own control made the pause. */
        data class Accepted(val tenths: Long, val resumes: Boolean) : Pick

        data class Refused(val reason: SubtitleTimingMath.HandRefusal) : Pick
    }

    /** A frame rate fix two matched lines measure, and the hand value that lines the second one up under it. */
    data class RatioFix(val ratio: SubtitleFrameRatio, val tenths: Long)

    val waiting: Boolean get() = anchorMs == null

    /** A pause anchors; playing again or a seek drops the anchor and the tool waits for a new pause. */
    fun step(event: Event): SubtitleLineTool = when (event) {
        is Event.Pause -> SubtitleLineTool(event.positionMs.coerceAtLeast(0L), event.by == PausedBy.TOOL_CONTROL)
        Event.Play, is Event.Seek -> WAITING
    }

    /** The picked line's result, or null (no change) while there is no anchor. */
    fun pick(cueShownStartMs: Long, currentHandSeconds: Double): Pick? {
        val anchor = anchorMs ?: return null
        return when (val result = SubtitleTimingMath.lineAnchorHandResult(anchor, cueShownStartMs, currentHandSeconds)) {
            is SubtitleTimingMath.HandResult.Accepted -> Pick.Accepted(result.tenths, pausedByTool)
            is SubtitleTimingMath.HandResult.Refused -> Pick.Refused(result.reason)
        }
    }

    companion object {
        val WAITING = SubtitleLineTool(anchorMs = null, pausedByTool = false)

        /**
         * Opened while paused (with no seek since the pause) the paused position is the anchor. Opened while
         * playing nothing is computed from the open moment: the tool waits and never pauses on its own.
         */
        fun open(paused: Boolean, positionMs: Long): SubtitleLineTool =
            if (paused && positionMs >= 0L) SubtitleLineTool(positionMs, pausedByTool = false) else WAITING

        /**
         * Two matched lines (design S2): when they measure a table ratio other than [current], that ratio and the
         * hand value that puts [here]'s line on its video moment under it. Null when the anchors are too close,
         * measure no table ratio, measure the one in effect, or the hand value would be past the bound.
         */
        fun ratioFix(previous: SubtitleTimingMath.Anchor, here: SubtitleTimingMath.Anchor, current: SubtitleFrameRatio?): RatioFix? {
            val marks = listOf(previous, here)
            if (marks.any { it.videoMs !in 0..SubtitleTimingContract.CUE_TIMELINE_MAX_MS ||
                    it.cueMs !in 0 until SubtitleTimingContract.CUE_TIMELINE_MAX_MS }) return null
            val ratio = SubtitleTimingMath.ratio(previous, here)?.takeIf { it != current } ?: return null
            val retimed = SubtitleTimingMath.retimed(marks.map { TimedCue(it.cueMs, it.cueMs + 1, "") }, ratio)
                ?: return null
            val tenths = SubtitleTimingMath.toTenths(here.videoMs - retimed.last().startMs)
            if (abs(tenths) > HAND_MAX_ABS_S * 10) return null
            // Test the quantised delay and actual file timestamps, not just the nominal rate.
            for (index in marks.indices) {
                val corrected = retimed[index].startMs + tenths * 100
                if (abs(marks[index].videoMs - corrected) > SubtitleTimingContract.ALIGN_MAX_MEDIAN_RESIDUAL_MS)
                    return null
            }
            return RatioFix(ratio, tenths)
        }
    }
}

/**
 * "Time it by ear". Touch: "I hear it" and "I see it", once each in either order. Remote: one Mark control
 * pressed twice, then "Which came first?". A result, accepted or refused, starts the tool over. A seek or a pause
 * between the two presses refuses with N_TAPS_APART; once both moments are marked they no longer matter.
 */
sealed interface SubtitleEarTool {
    enum class Form { TOUCH, REMOTE }

    enum class Control { HEAR, SEE, MARK }

    enum class First { SOUND, SUBTITLE }

    sealed interface Event {
        data class Press(val control: Control, val atMs: Long) : Event
        data class Answer(val first: First) : Event
        data object Seek : Event
        data object Pause : Event
    }

    data class Step(val tool: SubtitleEarTool, val result: SubtitleTimingMath.HandResult?)

    val form: Form

    /** One moment is marked and the other is not yet. */
    val halfway: Boolean

    data class Touch(val heardAtMs: Long? = null, val seenAtMs: Long? = null) : SubtitleEarTool {
        override val form: Form get() = Form.TOUCH
        override val halfway: Boolean get() = (heardAtMs == null) != (seenAtMs == null)
    }

    data class Remote(val marksMs: List<Long> = emptyList()) : SubtitleEarTool {
        override val form: Form get() = Form.REMOTE
        override val halfway: Boolean get() = marksMs.size == 1

        /** Both moments are marked: the bar asks which came first. */
        val asking: Boolean get() = marksMs.size == 2
    }

    fun step(event: Event, currentHandSeconds: Double): Step {
        if (event is Event.Seek || event is Event.Pause) {
            return if (halfway) finish(SubtitleTimingMath.HandResult.Refused(SubtitleTimingMath.HandRefusal.TAPS_APART)) else Step(this, null)
        }
        return when (this) {
            is Touch -> touch(event, currentHandSeconds)
            is Remote -> remote(event, currentHandSeconds)
        }
    }

    private fun finish(result: SubtitleTimingMath.HandResult) = Step(open(form), result)

    private fun Touch.touch(event: Event, currentHandSeconds: Double): Step {
        if (event !is Event.Press || event.control == Control.MARK) return Step(this, null)
        val next = if (event.control == Control.HEAR) copy(heardAtMs = event.atMs) else copy(seenAtMs = event.atMs)
        val heard = next.heardAtMs ?: return Step(next, null)
        val seen = next.seenAtMs ?: return Step(next, null)
        return finish(SubtitleTimingMath.earHandResult(heard, seen, currentHandSeconds))
    }

    private fun Remote.remote(event: Event, currentHandSeconds: Double): Step = when (event) {
        is Event.Press -> when {
            event.control != Control.MARK || asking -> Step(this, null)
            marksMs.size == 1 && abs(event.atMs - marksMs[0]) > SubtitleTimingContract.TWO_TAP_MAX_GAP_S * 1000 ->
                finish(SubtitleTimingMath.HandResult.Refused(SubtitleTimingMath.HandRefusal.TAPS_APART))
            else -> Step(Remote(marksMs + event.atMs), null)
        }
        is Event.Answer -> if (!asking) Step(this, null) else {
            val (first, second) = marksMs
            // The sound came first: the first mark is the heard moment.
            finish(if (event.first == First.SOUND) {
                SubtitleTimingMath.earHandResult(first, second, currentHandSeconds)
            } else {
                SubtitleTimingMath.earHandResult(second, first, currentHandSeconds)
            })
        }
        Event.Seek, Event.Pause -> Step(this, null)
    }

    companion object {
        fun open(form: Form): SubtitleEarTool = when (form) {
            Form.TOUCH -> Touch()
            Form.REMOTE -> Remote()
        }
    }
}

/** The line tool's list: the active subtitle's kept lines, read once off the main thread, and the part shown. */
object SubtitleLineIndex {
    /**
     * Runs [read] (which reads the kept bytes and parses them) on [dispatcher] and keeps at most
     * LINE_LIST_MAX_CUES lines. Null when there is nothing to read, or when the work would run on the main
     * thread: parsing never runs there (design 4, Threads).
     */
    suspend fun build(
        dispatcher: CoroutineDispatcher = Dispatchers.Default,
        onMainThread: () -> Boolean = ::onMainThread,
        read: suspend () -> List<TimedCue>?,
    ): List<TimedCue>? = withContext(dispatcher) {
        if (onMainThread()) return@withContext null
        val cues = read() ?: return@withContext null
        if (cues.size > LINE_LIST_MAX_CUES) cues.subList(0, LINE_LIST_MAX_CUES).toList() else cues
    }

    /**
     * The lines listed around a pause at [aroundShownMs]: those within LINE_WINDOW_S, or the nearest line alone
     * when none is, never more than LINE_LIST_MAX_CUES; and the line to focus.
     */
    fun window(cues: List<TimedCue>, aroundShownMs: Long, handSeconds: Double): SubtitleTimingMath.LineWindow {
        val range = SubtitleTimingMath.lineWindow(cues, aroundShownMs, handSeconds)
        // Set only when no line is within the window: the nearest line, listed alone.
        val lonelyAt = range.nearest?.takeIf { range.start == range.end }
        val start = lonelyAt ?: range.start
        val end = minOf(if (lonelyAt != null) start + 1 else range.end, start + LINE_LIST_MAX_CUES)
        return SubtitleTimingMath.LineWindow(start, end, range.nearest)
    }

    /** The app's main thread; false where there is none (the JVM unit tests). */
    fun onMainThread(): Boolean = Looper.getMainLooper()?.thread === Thread.currentThread()
}
