package com.vortx.android.deeplink

import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType

/**
 * The title page visit a VortX link opened: the shell's route [generation] for [link]'s title. The shell keeps it
 * for that visit only, so the page can take the link's time and, on Android TV, put focus on Watch.
 */
internal data class VortXLinkRoute(val link: VortXDeepLink, val generation: Long) {
    fun isFor(type: MediaType, id: String, generation: Long): Boolean =
        link.type == type && link.id == id && this.generation == generation
}

/**
 * The time a VortX link names, offered by the title page it opened as the start of the linked movie, or of the
 * linked episode only. Play stays the viewer's tap: nothing here starts playback. The offer stands until the title's
 * own saved progress moves from what the page first loaded with (the viewer played from here, or another device
 * did), so a later Resume goes back to where the viewer stopped rather than to the link's time, and a source that
 * failed to start keeps the link's time for the next try. Main thread only.
 */
internal class VortXLinkStart private constructor(
    private val seconds: Int,
    private val season: Int?,
    private val episode: Int?,
) {
    /** A title's saved progress as the page sees it. */
    data class Progress(val videoId: String?, val offsetMs: Long, val timesWatched: Int, val flaggedWatched: Int)

    private var settled = false
    private var baseline: Progress? = null

    /** Records the progress the page first loaded with. Later calls change nothing. */
    fun settle(progress: Progress?) {
        if (settled) return
        settled = true
        baseline = progress
    }

    /**
     * The start in milliseconds when Play would start the linked movie, or the linked episode ([targetSeason] and
     * [targetEpisode] are what Play would start), while [progress] is still the progress the page first loaded with.
     */
    fun startMs(targetSeason: Int?, targetEpisode: Int?, progress: Progress?): Long? {
        if (season != null && (targetSeason != season || targetEpisode != episode)) return null
        settle(progress)
        return if (progress == baseline) seconds * MILLIS_PER_SECOND else null
    }

    companion object {
        private const val MILLIS_PER_SECOND = 1_000L

        /** The offer for [link], or null when it names no time, or a series time with no episode. */
        fun of(link: VortXDeepLink): VortXLinkStart? {
            val seconds = link.startSeconds?.takeIf { it in 1..VortXDeepLinks.MAX_SECONDS } ?: return null
            return when (link.type) {
                MediaType.SERIES -> {
                    val season = link.season ?: return null
                    val episode = link.episode ?: return null
                    VortXLinkStart(seconds, season, episode)
                }
                else -> VortXLinkStart(seconds, null, null)
            }
        }

        fun progressOf(item: LibraryItemInfo?): Progress? =
            item?.let { Progress(it.videoId, it.timeOffsetMs, it.timesWatched, it.flaggedWatched) }
    }
}
