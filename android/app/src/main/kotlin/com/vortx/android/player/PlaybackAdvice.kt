package com.vortx.android.player

internal fun playbackAdviceAllowed(owner: Boolean, kids: Boolean, readOnly: Boolean) =
    owner && !kids && !readOnly

/** Closed list of local overrides. A saved value can only identify an eligible earlier preference. */
internal enum class PlaybackAdjustment(val target: String, private vararg val previous: String) {
    FRAME("original", "fill", "stretch"),
    OUTPUT("auto", "surround", "passthrough"),
    BUFFER("fast", "balanced", "stall"),
    BACKGROUND("false", "true");

    fun accepts(original: String?) = original != null && original in previous
    fun applies(original: String?, saved: String?) = accepts(original) && saved == original
}

/** An immutable preview. Even returning to the same profile does not renew an outstanding action. */
internal data class PlaybackAdvice(
    val visit: Any,
    val settings: Map<PlaybackAdjustment, String>,
    private val saved: Map<PlaybackAdjustment, String>,
    val lowRam: Boolean,
    val tuning: Boolean,
    val builtIn: Boolean,
    val stereoHint: Boolean,
) {
    val active = saved.filter { (field, value) -> field.applies(settings[field], value) }.keys
    val offered = PlaybackAdjustment.entries.filterTo(linkedSetOf()) { field ->
        field !in active && field.accepts(settings[field]) && when (field) {
            PlaybackAdjustment.BUFFER -> lowRam && tuning
            PlaybackAdjustment.OUTPUT -> builtIn && stereoHint
            PlaybackAdjustment.FRAME, PlaybackAdjustment.BACKGROUND -> true
        }
    }

    fun applyTo(current: PlaybackAdvice?, selected: Set<PlaybackAdjustment>): Map<PlaybackAdjustment, String>? {
        if (this != current || selected.isEmpty() || !offered.containsAll(selected)) return null
        return settings.filterKeys { it in active || it in selected }
    }

    fun undoFrom(current: PlaybackAdvice?, field: PlaybackAdjustment): Map<PlaybackAdjustment, String>? {
        if (this != current || field !in active) return null
        return settings.filterKeys { it in active && it != field }
    }
}

/** Only describe listed families. Never infer a hardware path, a profile or smooth decoding. */
internal fun playbackDecoderFamilies(mimeTypes: List<String>): List<String> {
    val advertised = mimeTypes.mapTo(mutableSetOf()) { it.lowercase() }
    return listOf("video/avc" to "H.264", "video/hevc" to "HEVC", "video/av01" to "AV1",
        "video/x-vnd.on2.vp9" to "VP9", "video/dolby-vision" to "Dolby Vision")
        .mapNotNull { (type, name) -> name.takeIf { type in advertised } }
}
