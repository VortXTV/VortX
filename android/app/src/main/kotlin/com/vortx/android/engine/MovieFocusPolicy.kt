package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.sources.CanonicalContentIdentity
import kotlinx.coroutines.delay

/** Consume one physical navigation event. Initial, programmatic and restored focus do not count. */
internal class MovieFocusMovement {
    private var directedAt: Long? = null
    fun direction(now: Long) { directedAt = now }
    fun take(now: Long): Boolean {
        val time = directedAt ?: return false
        directedAt = null
        return now - time in 0L..350L
    }
}

internal fun MetaItem.canFocusMovie() = type == MediaType.MOVIE && !serverTitleOnly &&
    progress == null && resumeSeconds == null && continueWatchingActivityAtMillis == null &&
    !inferredEditorialType && preferredEpisode == null && continueWatchingPermit == null &&
    continueWatchingAdmission == null && continueWatchingUnavailableMessage == null &&
    CanonicalContentIdentity.imdb(id) != null && id.any { it in '1'..'9' }

internal suspend fun settledMovieFocus(current: () -> Boolean): Boolean {
    if (!current()) return false
    delay(MOVIE_FOCUS_DWELL_MS)
    return current()
}

internal fun movieFocusAllowed(enabled: Boolean, foreground: Boolean, interactive: Boolean,
    powerSaver: Boolean, dataSaver: Boolean, unmetered: Boolean, localNetwork: Boolean,
    cellular: Boolean, validated: Boolean): Boolean = enabled && foreground && interactive &&
        !powerSaver && !dataSaver && unmetered && localNetwork && !cellular && validated
