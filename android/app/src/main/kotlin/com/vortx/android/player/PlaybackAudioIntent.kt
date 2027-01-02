package com.vortx.android.player

/** Missing/sentinel metadata expresses no cross-file language preference. */
internal fun playbackAudioLanguage(value: String?): String? {
    val raw = value?.trim()?.lowercase()?.substringBefore('-')?.substringBefore('_') ?: return null
    if (!isKnownAudioLanguage(raw)) return null
    // The shared ISO map knows e.g. Javanese (jav → jv). A two-letter prefix could select Japanese instead.
    return com.vortx.android.singularity.LanguageIndexClient.foldLanguage(raw)
}

/** User intent across files; engine-local track identifiers are deliberately not retained. */
data class PlaybackAudioIntent(
    val language: String?,
    val role: Role,
    val variant: String? = null,
    /** One automatic handoff whose next file has no independently proven audio label. */
    @Transient internal val requireDecodedMain: Boolean = false,
    /** A verified episode may use another internal main track when this preference is unavailable. */
    @Transient internal val allowOtherMain: Boolean = false,
    /** An exact retry follows the playing dub for this episode only. */
    @Transient internal val seriesLanguage: String? = null,
) {
    enum class Role { MAIN, COMMENTARY, DESCRIPTION, HEARING_IMPAIRED }

    internal val mayUseOtherMain get() = requireDecodedMain && allowOtherMain && role == Role.MAIN

    fun matchingTracks(tracks: List<PlayerTrack>): List<PlayerTrack> {
        val preferred = playbackAudioLanguage(language) ?: return emptyList()
        return tracks.filter { playbackAudioLanguage(it.lang) == preferred && roleOf(it) == role }
            .bestLanguage(listOf(variant ?: language ?: preferred))
    }

    companion object {
        fun fromTrack(track: PlayerTrack): PlaybackAudioIntent {
            val base = playbackAudioLanguage(track.lang)
            val variant = track.regionalLanguage()?.takeIf { it.base == base && it.tag != base }?.tag
            return PlaybackAudioIntent(base, roleOf(track), variant)
        }

        private fun roleOf(track: PlayerTrack): Role {
            val title = track.title.lowercase()
            return when {
                track.disposition.commentary || "commentary" in title -> Role.COMMENTARY
                track.disposition.described -> Role.DESCRIPTION
                track.disposition.hearingImpaired -> Role.HEARING_IMPAIRED
                "description" in title || "descriptive" in title || "narration" in title -> Role.DESCRIPTION
                else -> Role.MAIN
            }
        }
    }
}
