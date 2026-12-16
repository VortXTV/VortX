package com.vortx.android.skip

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Read-only timestamp identity. It never becomes a tracking, history or submission key. */
@ConsistentCopyVisibility
data class MountedSkipIdentity private constructor(
    val metaId: String,
    val videoId: String,
    val season: Int?,
    val episode: Int?,
) {
    internal suspend fun loadIfCurrent(
        current: () -> Boolean,
        read: suspend (MountedSkipIdentity) -> List<SegmentCandidate>,
    ): List<SegmentCandidate>? {
        currentCoroutineContext().ensureActive()
        if (!current()) return null
        val result = read(this)
        currentCoroutineContext().ensureActive()
        return result.takeIf { current() }
    }

    companion object {
        /** A saved item cannot use the original catalogue row to verify an opaque video id. */
        internal fun create(
            type: String, title: String, videoId: String, season: Int?, episode: Int?, saved: Boolean,
        ): MountedSkipIdentity? {
            val prefix = if (type == "movie") "tmdb:movie:" else "tmdb:tv:"
            fun catalogueKey(value: String) =
                if (value.startsWith(prefix)) "tmdb:" + value.removePrefix(prefix) else value
            val id = SkipTimestampService.title(catalogueKey(title), season, episode) ?: return null
            val video = catalogueKey(videoId)
            val anime = AniSkipService.supports(id)
            when (type) {
                "movie" -> if (anime || season != null || episode != null || video != id) return null
                "series" -> {
                    if (episode == null || episode !in 1..10000 || video.isBlank()) return null
                    if (season == null && !anime || season != null && season !in 0..1000) return null
                    val opaque = !saved && season != null && ':' !in video && !video.startsWith("tt")
                    if (!opaque && (video == id || SkipTimestampService.title(video, season, episode) != id)) return null
                }
                else -> return null
            }
            return MountedSkipIdentity(id, videoId, season, episode)
        }
    }
}
