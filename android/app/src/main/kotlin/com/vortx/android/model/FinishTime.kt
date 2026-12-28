package com.vortx.android.model

/** Local presentation snapshot. A changed profile, mount or playback revision invalidates all rows at once. */
class FinishTimes<K> internal constructor(
    private val rows: Map<K, FinishTime>,
    private val retained: () -> Boolean,
) {
    internal fun current(): Map<K, FinishTime> = if (retained()) rows else emptyMap()
}

internal data class FinishTime(
    val remainingMs: Long,
    val episode: PreferredEpisode? = null,
    val runtimeMs: Long = remainingMs,
) {
    val minutes get() = (remainingMs + 59_999) / 60_000
}
