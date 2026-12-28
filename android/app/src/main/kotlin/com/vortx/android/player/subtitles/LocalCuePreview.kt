package com.vortx.android.player.subtitles

import kotlin.math.abs

/** Only a direct import from an admitted local document can carry this evidence. */
internal enum class LocalCueInput(val encoding: String?) {
    UTF8("UTF-8"), UTF16LE("UTF-16LE"), UTF16BE("UTF-16BE"), UNCERTAIN(null), INCOMPLETE(null),
}

internal data class CueWindow(val startMs: Long) {
    val endMs get() = startMs + LENGTH_MS

    fun x(timeMs: Long, width: Float): Float =
        (timeMs.coerceIn(startMs, endMs) - startMs).toFloat() / LENGTH_MS * width

    companion object { const val LENGTH_MS = 10_000L }
}

/** A proposed SRT offset, independent of playback corrections. No file bytes or text in saved state. */
internal class CueDraft private constructor(
    private val cues: List<TimedCue>, val index: Int, val offsetMs: Long,
    private val maxOffset: Long, private val history: List<Long>,
) {
    val startMs get() = cues[index].startMs + offsetMs
    val endMs get() = cues[index].endMs + offsetMs
    val canUndo get() = history.isNotEmpty()
    val canAdvance get() = offsetMs + STEP <= maxOffset
    val canRetreat get() = offsetMs - STEP >= -MAX_SHIFT && cues.first().startMs + offsetMs >= STEP

    // Anchor on the unmodified cue. The first nudge must never move the ruler or change the audio window.
    val window get() = CueWindow((cues[index].startMs / 1000 * 1000 - 4_000 + offsetMs / 4_000 * 4_000).coerceAtLeast(0))

    fun nudge(direction: Int): CueDraft {
        if (direction == -1 && canRetreat || direction == 1 && canAdvance) return edit(offsetMs + direction * STEP)
        return this
    }

    private fun edit(next: Long) = CueDraft(cues, index, next, maxOffset, history.takeLast(31) + offsetMs)
    fun undo() = if (!canUndo) this else CueDraft(cues, index, history.last(), maxOffset, history.dropLast(1))
    fun reset() = if (offsetMs == 0L) this else edit(0)
    fun move(direction: Int) = select((index + direction.coerceIn(-1, 1)).coerceIn(cues.indices))
    private fun select(next: Int) = CueDraft(cues, next, offsetMs, maxOffset, history)

    fun near(positionMs: Long): CueDraft {
        val at = positionMs.coerceIn(0, SubtitleReferencePresentationCore.maximumEndMs) - offsetMs
        val active = cues.indexOfLast { at in it.startMs until it.endMs }
        return select(if (active >= 0) active else cues.indices.minBy { abs(cues[it].startMs - at) })
    }

    companion object {
        const val STEP = 100L
        const val MAX_SHIFT = SubtitleTimingContract.HAND_MAX_ABS_S * 1000

        fun open(cues: List<TimedCue>, positionMs: Long): CueDraft {
            val maxOffset = minOf(MAX_SHIFT, SubtitleReferencePresentationCore.maximumEndMs - cues.maxOf { it.endMs })
            return CueDraft(cues, 0, 0, maxOffset, emptyList()).near(positionMs)
        }
    }
}
