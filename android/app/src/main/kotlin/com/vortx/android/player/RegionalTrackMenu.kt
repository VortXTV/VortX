package com.vortx.android.player

import android.content.Context
import com.vortx.android.R
import com.vortx.android.model.LanguagePriority
import com.vortx.android.model.Playable
import com.vortx.android.model.RegionalTrackPreferences
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.appliesToAnime
import java.util.Locale

/** A TV preference edits the active profile, including its separate anime lists when enabled. */
internal fun TrackPreferences.preferredLanguage(playable: Playable, captions: Boolean): String {
    val anime = regional.appliesToAnime(playable)
    val special = if (captions) regional.animeCaptions else regional.animeAudio
    val common = if (captions) regional.captions else regional.audio
    val shared = if (captions) subtitleLanguages else audioLanguages
    return special.takeIf { anime && it.isNotBlank() } ?: common.ifBlank { shared.firstOrNull().orEmpty() }
}

internal fun TrackPreferences.withPreferredLanguage(
    playable: Playable, captions: Boolean, code: String, local: Boolean,
): TrackPreferences {
    if (!local) {
        return if (captions) copy(subtitleLanguages = LanguagePriority.normalized(listOf(code) + subtitleLanguages))
            else copy(audioLanguages = LanguagePriority.normalized(listOf(code) + audioLanguages))
    }
    val anime = regional.appliesToAnime(playable)
    return copy(regional = when {
        captions && anime -> regional.copy(animeCaptions = code)
        captions -> regional.copy(captions = code)
        anime -> regional.copy(animeAudio = code)
        else -> regional.copy(audio = code)
    })
}

internal fun TrackPreferences.withSubtitlePolicy(playable: Playable, policy: TrackPreferences.ForcedPolicy) =
    copy(forcedPolicy = policy, regional = if (regional.appliesToAnime(playable) && policy != TrackPreferences.ForcedPolicy.ALWAYS)
        regional.copy(animeFull = false) else regional)

internal fun Context.trackLanguageMenu(local: Boolean, current: String): List<Pair<String, String>> {
    if (!local) return TrackPreferences.commonLanguages
    return listOf(RegionalTrackPreferences.ORIGINAL to getString(R.string.track_region_original)) +
        regionalLanguageChoices(resources.configuration.locales[0], current)
}

internal fun Context.trackLanguageName(code: String): String =
    if (code == RegionalTrackPreferences.ORIGINAL) getString(R.string.track_region_original)
    else Locale.forLanguageTag(code).getDisplayName(resources.configuration.locales[0]).ifBlank { code.uppercase() }

internal fun Context.trackLanguageDetail(track: PlayerTrack, original: String?, caption: Boolean): String {
    val tag = track.regionalLanguage()
    val declared = RegionalTrackLanguage.parse(original)
    return buildList {
        if (tag != null && tag.tag != tag.base) add(trackLanguageName(tag.tag))
        if (track.disposition.original != false && declared != null && declared.rank(tag) <= 1)
            add(getString(R.string.track_region_original))
        if (caption && !track.disposition.sdh && track.accessibleCaption) add(getString(R.string.track_tag_sdh))
    }.joinToString(" · ")
}
