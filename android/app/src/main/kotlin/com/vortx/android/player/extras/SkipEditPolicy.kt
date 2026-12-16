package com.vortx.android.player.extras

import kotlin.math.roundToInt

/**
 * Pure decisions for the in-player skip-segment editor (the "contribute a skip time" affordance), the
 * Android port of Apple `app/SourcesShared/SkipEditPolicy.swift`. No player or Android types, so the rules
 * are the real ones a test could call.
 *
 * The editor is offered on EVERY engine (libmpv AND the Dolby Vision / ExoPlayer lane): contribution is
 * never gated to one engine. The single property that decides visibility is CONTENT liveness (a live-TV /
 * IPTV feed has no fixed episode timeline to submit against), NOT the player's reported duration or
 * seekability, and a submittable IMDb id (the skip worker keys off `imdb:S:E`).
 */
object SkipEditPolicy {

    private val TT_ID = Regex("tt[0-9]{7,8}")

    /** IMDb `tt#######` shape: only an IMDb id has something to submit against (add-on / kitsu / tmdb ids
     * have no key). */
    fun isSubmittableContentId(contentId: String): Boolean = TT_ID.matches(contentId)

    /** Whether to OFFER the skip editor for the current title: not live content, and a submittable id. */
    fun canEdit(isLiveContent: Boolean, contentId: String): Boolean =
        !isLiveContent && isSubmittableContentId(contentId)

    /**
     * The `duration_ms` to attach to a submission: the player's duration when finite and positive, else the
     * title's synthesized runtime, else null (the worker bounds the span itself). Mirrors Apple
     * `submissionDurationMs`.
     */
    fun submissionDurationMs(playerDurationSeconds: Double, fallbackRuntimeSeconds: Double?): Int? {
        if (playerDurationSeconds.isFinite() && playerDurationSeconds > 0) {
            return (playerDurationSeconds * 1000).takeIf { it <= Int.MAX_VALUE }?.roundToInt()
        }
        val runtime = fallbackRuntimeSeconds
        if (runtime != null && runtime.isFinite() && runtime > 0) {
            return (runtime * 1000).takeIf { it <= Int.MAX_VALUE }?.roundToInt()
        }
        return null
    }

    /** A missing coordinate on an episode must never turn the submission into a movie edit. */
    data class Submission(
        val isSeries: Boolean,
        val imdbId: String,
        val season: Int?,
        val episode: Int?,
        val kind: String,
        val startMs: Long,
        val endMs: Long,
        val durationMs: Long?,
        val videoId: String?,
    ) {
        // The mounted ID is evidence for this edit only. It never goes into the request body.
        private fun matchesVideo(): Boolean {
            if (videoId.isNullOrBlank()) return false
            if (!isSeries) return videoId == imdbId
            if (videoId == "$imdbId:$season:$episode") return true
            // Ordinary add-on episodes may have opaque IDs. A special always needs an exact key.
            return season != null && season > 0 && ':' !in videoId && !videoId.startsWith("tt", ignoreCase = true)
        }

        val issue: String?
            get() = when {
                !isSubmittableContentId(imdbId) || kind !in listOf("intro", "recap", "outro", "preview") ->
                    "Unavailable for this title."
                isSeries && (season == null || season !in 0..1000 || episode == null || episode !in 1..100000) ->
                    "Check the season and episode."
                (!isSeries && (season != null || episode != null)) || !matchesVideo() -> "Check the title and episode."
                !isSeries && kind == "recap" -> "Recaps require an episode."
                startMs < 0 || endMs <= startMs || endMs > Int.MAX_VALUE -> "Check the start and end times."
                durationMs != null && (endMs > durationMs || durationMs > Int.MAX_VALUE) -> "Check the stream duration."
                else -> null
            }

        val compatible: Boolean
            get() {
                val maximum = if (kind == "intro" || kind == "recap") 300_000L else 900_000L
                return issue == null && endMs - startMs in 5_000L..maximum
            }
    }
}
