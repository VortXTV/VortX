package com.vortx.android.player

/** Missing/sentinel metadata expresses no cross-file language preference. */
internal fun playbackAudioLanguage(value: String?): String? {
    val raw = value?.trim()?.lowercase()?.substringBefore('-')?.substringBefore('_') ?: return null
    if (!isKnownAudioLanguage(raw)) return null
    // The shared ISO map knows e.g. Javanese (jav → jv). A two-letter prefix could select Japanese instead.
    return com.vortx.android.singularity.LanguageIndexClient.foldLanguage(raw)
}

/** User intent across files; engine-local track identifiers are deliberately not retained. */
data class PlaybackAudioIntent(val language: String?, val role: Role) {
    enum class Role { MAIN, COMMENTARY, DESCRIPTION, HEARING_IMPAIRED }

    fun matchingTracks(tracks: List<PlayerTrack>): List<PlayerTrack> {
        val preferred = playbackAudioLanguage(language) ?: return emptyList()
        return tracks.filter { playbackAudioLanguage(it.lang) == preferred && roleOf(it) == role }
    }

    companion object {
        fun fromTrack(track: PlayerTrack): PlaybackAudioIntent =
            PlaybackAudioIntent(playbackAudioLanguage(track.lang), roleOf(track))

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
