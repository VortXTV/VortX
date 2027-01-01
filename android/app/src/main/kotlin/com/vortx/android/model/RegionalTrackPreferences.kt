package com.vortx.android.model

import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.isLocalFilePlayback
import com.vortx.android.player.requiredPlaybackAudio
import com.vortx.android.player.RegionalTrackLanguage
import com.vortx.android.player.markedOriginal
import com.vortx.android.player.regionalLanguage
import org.json.JSONObject

/** Local to the confirmed viewer. Empty means use the ordinary language list. */
data class RegionalTrackPreferences(
    val audio: String = "",
    val captions: String = "",
    val anime: Boolean = false,
    val animeAudio: String = "ja",
    val animeCaptions: String = "en",
    val animeFull: Boolean = false,
    val avoidSdh: Boolean = false,
) {
    internal fun store(target: MutableSet<String>) {
        if (audio.isNotEmpty()) target.add("audio:$audio")
        if (captions.isNotEmpty()) target.add("captions:$captions")
        if (anime) target.add("anime")
        if (animeAudio != "ja") target.add("animeAudio:$animeAudio")
        if (animeCaptions != "en") target.add("animeCaptions:$animeCaptions")
        if (animeFull) target.add("animeFull")
        if (avoidSdh) target.add("avoidSdh")
    }

    companion object {
        const val ORIGINAL = "original"
        internal fun read(saved: Set<String>): RegionalTrackPreferences {
            fun pick(field: String, fallback: String = ""): String {
                val raw = saved.singleOrNull { it.startsWith("$field:") }?.substringAfter(':') ?: return fallback
                return if (raw == ORIGINAL || raw.isEmpty()) raw else RegionalTrackLanguage.parse(raw)?.tag ?: fallback
            }
            return RegionalTrackPreferences(pick("audio"), pick("captions"), "anime" in saved, pick("animeAudio", "ja"),
                pick("animeCaptions", "en"), "animeFull" in saved, "avoidSdh" in saved && "sdh" !in saved)
        }
    }
}

/** These hints belong only to the selected title. No filename, country or generic animation inference. */
data class TrackTitleFacts(val anime: Boolean = false, val original: String? = null) {
    companion object {
        private val animeId = Regex("""(?:kitsu|anilist|mal|anidb):[1-9][0-9]{0,11}""", RegexOption.IGNORE_CASE)
        internal fun identified(id: String?) = id != null && animeId.matches(id)

        internal fun from(meta: JSONObject, genres: List<String>): TrackTitleFacts {
            val languages = listOf("originalLanguage", "original_language").mapNotNull {
                RegionalTrackLanguage.parse(meta.opt(it) as? String)?.tag
            }.distinct()
            val anime = identified(meta.opt("id") as? String) || (meta.opt("type") as? String).equals("anime", true) ||
                genres.any { it.trim().equals("anime", true) }
            return TrackTitleFacts(anime, languages.singleOrNull())
        }
    }
}

internal data class TitleTrackPreferences(val preferences: TrackPreferences, val matchAudioSub: Boolean)

internal fun RegionalTrackPreferences.appliesToAnime(playable: Playable): Boolean =
    anime && !playable.isLive && !playable.isTrailer &&
        (playable.trackFacts?.anime == true || TrackTitleFacts.identified(playable.playbackContext?.contentId))

internal fun Playable.originalTrackLanguage(audio: List<PlayerTrack>): String? {
    if (isLive || isTrailer) return null
    return trackFacts?.original ?: audio.filter { it.markedOriginal }
        .map { it.regionalLanguage()?.tag }.distinct().singleOrNull()
}

internal fun TrackPreferences.forTitle(
    playable: Playable, linked: Boolean, audio: List<PlayerTrack> = emptyList(),
): TitleTrackPreferences {
    val anime = regional.appliesToAnime(playable)
    fun resolve(code: String): String? =
        if (code == RegionalTrackPreferences.ORIGINAL) playable.originalTrackLanguage(audio) else code.takeIf { it.isNotEmpty() }
    fun chain(animeCode: String, general: String, fallback: List<String>) =
        (listOfNotNull(if (anime) resolve(animeCode) else null, resolve(general)) + fallback).distinct()
    val separateAudio = anime && resolve(regional.animeAudio) != null
    val selected = copy(
        regional = if (separateAudio) regional.copy(audio = regional.animeAudio) else regional,
        audioLanguages = chain(regional.animeAudio, regional.audio, audioLanguages),
        episodeAudio = playable.requiredPlaybackAudio(isLocalFilePlayback(playable))?.takeIf {
            (playable.mediaRef?.isSeries == true || playable.playbackContext?.isSeriesEpisode == true) &&
                playable.privateSession == null &&
                it.role == PlaybackAudioIntent.Role.MAIN && it.language != null
        },
        subtitleLanguages = chain(regional.animeCaptions, regional.captions, subtitleLanguages),
        forcedPolicy = if (anime && regional.animeFull) TrackPreferences.ForcedPolicy.ALWAYS else forcedPolicy,
    )
    return TitleTrackPreferences(selected, linked && !separateAudio)
}
