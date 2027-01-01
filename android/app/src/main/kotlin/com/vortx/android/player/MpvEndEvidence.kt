package com.vortx.android.player

internal fun episodeClosingWindowMs(durationMs: Long) = minOf(30_000L, durationMs / 50)

/**
 * The two fields of mpv's `demuxer-cache-state` node, as mpv prints it, that the handoff reads: `eof`, and the
 * earliest `start` in `seekable-ranges`. mpv sends no top-level seekable start.
 */
internal object MpvDemuxerCacheState {
    private val eofField = Regex("\"eof\"\\s*:\\s*true")
    private val seekableRanges = Regex("\"seekable-ranges\"\\s*:\\s*\\[([^\\]]*)]")
    private val rangeStart = Regex("\"start\"\\s*:\\s*(-?\\d{1,12}(?:\\.\\d{1,12})?(?:[eE][+-]?\\d{1,3})?)")

    fun atEof(cacheState: String?): Boolean = cacheState != null && eofField.containsMatchIn(cacheState)

    fun seekableStart(cacheState: String?): Double? {
        val ranges = cacheState?.let { seekableRanges.find(it)?.groupValues?.get(1) } ?: return null
        return rangeStart.findAll(ranges).mapNotNull { it.groupValues[1].toDoubleOrNull() }.minOrNull()
    }
}
