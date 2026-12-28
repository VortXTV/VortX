package com.vortx.android.player

import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferences
import com.vortx.android.sources.SeriesSubtitleChoice

/**
 * The primary subtitle decision taken once per load, when the track list first arrives (before the forward
 * cache has filled). The viewer's remembered choice for the series wins over the global policy (an explicit
 * Off stays off even under "always"); with no memory the policy runs exactly as before. Pure; the Android port
 * of Apple `SeriesSubtitleContinuity.swift`.
 */
object SeriesSubtitleContinuity {
    enum class Source(val label: String) { SERIES_MEMORY("series-memory"), POLICY("policy") }

    sealed interface External {
        /** No series memory: the add-on/community auto path keeps today's preference policy. */
        data object Policy : External
        /** Never auto-load an external subtitle for this load. */
        data object None : External
        /** Load an add-on or community subtitle in exactly this language, even where the policy would veto it. */
        data class Language(val code: String) : External
    }

    /**
     * [track] is the embedded track to hold selected, or [TrackSelector.SUBTITLE_OFF] to leave the engine's
     * current selection. libmpv keeps [track] selected but hidden when [visible] is false, so a later On flips
     * only visibility; engines without that switch select Off instead.
     */
    data class Decision(val track: Int, val visible: Boolean, val external: External, val source: Source,
                        val reason: Int = R.string.track_reason_series, val forcedInstallation: String? = null)

    fun decide(
        audio: List<PlayerTrack>,
        subtitles: List<PlayerTrack>,
        preferences: TrackPreferences,
        memory: SeriesSubtitleChoice?,
        preferAddonSubtitles: Boolean = false,
        matchAudioSub: Boolean = false,
    ): Decision {
        val chainCandidate = TrackSelector.preferredCaption(subtitles.filterNot { it.forced }, preferences)
        val selection = TrackSelector.select(audio, subtitles, preferences, matchAudioSub)
        val policy = selection.subtitleId ?: TrackSelector.SUBTITLE_OFF
        if (memory == null) {
            return Decision(if (policy >= 0) policy else chainCandidate?.id ?: TrackSelector.SUBTITLE_OFF,
                policy >= 0, External.Policy, Source.POLICY, selection.subtitleReason)
        }
        if (memory.enabled && memory.kind == SeriesSubtitleChoice.Kind.ADDON && memory.forced) {
            // This applies only to existing installed results. Never substitute dialogue or request a pool search.
            return Decision(TrackSelector.SUBTITLE_OFF, false, External.None, Source.SERIES_MEMORY,
                forcedInstallation = memory.forcedInstallation.takeIf { memory.language != null })
        }
        val remembered = memory.language?.let { rememberedTrack(subtitles, it, memory.forced, preferences) }
        if (!memory.enabled) {
            return Decision((remembered ?: chainCandidate)?.id ?: TrackSelector.SUBTITLE_OFF, false, External.None,
                Source.SERIES_MEMORY)
        }
        val language = memory.language
        if (language == null) {
            // An untagged track was chosen: keep subtitles on with the best track this file offers.
            val fallback = subtitles.firstOrNull { !it.forced && !TrackSelector.isRejected(it, preferences.rejectTerms) }
            val track = if (policy >= 0) policy else (chainCandidate ?: fallback)?.id ?: TrackSelector.SUBTITLE_OFF
            return Decision(track, track >= 0, External.None, Source.SERIES_MEMORY)
        }
        if (remembered != null) {
            // An explicit add-on/community pick keeps preferring that source when the viewer prefers add-ons:
            // the embedded track shows now and the external one replaces it when the list arrives.
            val external = if (preferAddonSubtitles && !memory.forced && memory.kind != SeriesSubtitleChoice.Kind.EMBEDDED)
                External.Language(language) else External.None
            return Decision(remembered.id, true, external, Source.SERIES_MEMORY)
        }
        // The remembered language is not embedded in this release: fetch it from an add-on or the community pool.
        // An embedded forced pick stays embedded-only.
        return Decision(chainCandidate?.id ?: TrackSelector.SUBTITLE_OFF, false,
            if (memory.forced) External.None else External.Language(language), Source.SERIES_MEMORY)
    }

    /** The external auto path's languages for this load, or null when it must not run at all. */
    fun externalLanguages(external: External, policyWants: () -> Boolean, policyLanguages: List<String>): List<String>? =
        when (external) {
            External.None -> null
            is External.Language -> listOf(external.code)
            External.Policy -> if (policyWants()) policyLanguages else null
        }

    /** Only a previously listed add-on may fill this gap. Never use this to request community captions. */
    internal fun installedDialogueLanguages(
        external: External, audio: List<PlayerTrack>, subtitles: List<PlayerTrack>, preferences: TrackPreferences,
        matchAudioSub: Boolean = false,
    ): List<String>? {
        // Evaluate the existing audio policy without treating a signs-only track as dialogue.
        if (external != External.Policy ||
            !TrackSelector.wantsExternalSubtitle(audio, emptyList(), preferences, matchAudioSub = matchAudioSub)) return null
        val matches = subtitles.filter { track ->
            !TrackSelector.isRejected(track, preferences.rejectTerms) &&
                preferences.subtitleLanguages.any { TrackSelector.matches(track.lang, it) }
        }
        return preferences.subtitleLanguages.takeIf {
            matches.isNotEmpty() && matches.all { it.forced || forcedLabel.containsMatchIn(it.title) }
        }
    }

    private val forcedLabel = Regex("(?:^|[^\\p{L}\\p{N}])forced(?:$|[^\\p{L}\\p{N}])", RegexOption.IGNORE_CASE)

    /** A track of the remembered kind in the remembered language; the only such track is used even if rejected. */
    private fun rememberedTrack(tracks: List<PlayerTrack>, language: String, forced: Boolean,
                                preferences: TrackPreferences): PlayerTrack? {
        val sameKind = tracks.filter { track ->
            val isForced = track.forced || track.title.lowercase().contains("forced")
            isForced == forced
        }
        val preferred = sameKind.bestLanguage(listOf(language))
        if (!forced) TrackSelector.preferredCaption(preferred, preferences, listOf(language))?.let { return it }
        return preferred.firstOrNull { !TrackSelector.isRejected(it, preferences.rejectTerms) } ?: preferred.firstOrNull()
    }
}

/** The show identity that keys per-series memory (the same id source memory uses); null for a movie. */
fun seriesSubtitleKey(playable: Playable): String? {
    if (playable.privateSession != null) return null
    playable.playbackContext?.takeIf { it.type == "series" }?.contentId?.takeIf { it.isNotBlank() }?.let { return it }
    val ref = playable.mediaRef?.takeIf { it.isSeries } ?: return null
    return ref.imdb?.takeIf { it.isNotBlank() } ?: ref.tmdb?.let { "tmdb:$it" }
}
