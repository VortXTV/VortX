package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Label

// Media3 has no dedicated hearing-impaired audio bit. Only accept a complete role label or tag.
// "HI" also names a language, and enhanced dialogue, commentary and caption flags mean other things.
private val hearingRole = Regex(
    """(?:audio for (?:the )?)?(?:hearing[- ]impaired|hard[- ]of[- ]hearing)(?: audio)?""", RegexOption.IGNORE_CASE,
)

private fun explicitlyLabelled(value: String?): Boolean {
    if (value == null || value.length !in 1..256) return false
    val title = value.trim()
    val term = when {
        title.endsWith(']') -> title.substringAfterLast('[', "").dropLast(1)
        title.endsWith(')') -> title.substringAfterLast('(', "").dropLast(1)
        else -> title.substringAfterLast(" - ").substringAfterLast(" · ").substringAfterLast(':')
    }
    return hearingRole.matches(term.trim())
}

internal fun TrackDisposition.withHearingLabel(
    type: Int, support: Int, label: String?, labels: List<Label>,
): TrackDisposition {
    if (type != C.TRACK_TYPE_AUDIO || support != C.FORMAT_HANDLED) return this
    if (explicitlyLabelled(label)) return copy(hearingImpaired = true)
    for (index in 0 until minOf(labels.size, 16)) {
        val alternative = labels[index].value
        if (alternative != label && explicitlyLabelled(alternative)) return copy(hearingImpaired = true)
    }
    return this
}
