package com.vortx.android.skip

import kotlin.math.ceil

/** The offset gates the manual action. A matching automatic countdown keeps its own Cancel action. */
internal data class SkipPrompt(val segment: SkipSegment, val manual: Boolean, val remainingSeconds: Int?) {
    fun selectsCancel(focused: Boolean) = remainingSeconds != null && (!manual || focused)
}

internal fun IntroPromptTiming.presentedAt(
    segments: List<SkipSegment>, positionMs: Long, decision: AutoSkipCountdownDecision,
): SkipPrompt? {
    val manual = at(segments, positionMs)?.takeIf { it.promptVisible }
    if (manual == null && decision !is AutoSkipCountdownDecision.Prompt) return null
    val segment = manual ?: SkipSegments.activeAt(segments, positionMs) ?: return null
    val remaining = (decision as? AutoSkipCountdownDecision.Prompt)
        ?.takeIf { !segment.serverPrompt && !segment.manualOnly && segment.automatic != false && !leads(segment, positionMs) &&
            it.segment == AutoSkipSegmentKey(segment) }
        ?.let { ceil(it.remainingSeconds).toInt().coerceAtLeast(1) }
    if (manual == null && remaining == null) return null
    return SkipPrompt(segment, manual != null, remaining)
}
