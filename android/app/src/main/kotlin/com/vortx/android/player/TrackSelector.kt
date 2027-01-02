package com.vortx.android.player

import com.vortx.android.R
import com.vortx.android.model.RegionalTrackPreferences
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferences.AudioRole
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioTrackFidelity

/**
 * Picks the audio and subtitle track to auto-select from the available tracks and the user's
 * preferences. Pure and side-effect free (so it is unit-testable), and engine-agnostic: it operates on
 * the chrome's own [PlayerTrack] list, so ONE selector serves both libmpv and ExoPlayer.
 *
 * Language order comes first. Optional track roles and the file default narrow the same-language
 * candidates before output channel matching. Explicit viewer selections bypass this policy.
 */
object TrackSelector {

    /**
     * The audio and subtitle track ids to select. A [subtitleId] of `-1` means "subtitles off"; a `null`
     * [audioId] means "leave the engine's default" (neither the user's chain nor the English fallback
     * matched, so the container/first-track default the engine already chose is kept).
     */
    data class Selection(val audioId: Int?, val subtitleId: Int?, val audioReason: Int, val subtitleReason: Int)

    /**
     * The audio and subtitle track to auto-select. Mirrors Apple `TrackSelector.select`.
     *
     * No track matching the user's language chain (#76, ozdek's report) does NOT leave the pick to the
     * engine default: unpicked, both engines defer to the container's default/first audio track, which on
     * multi-language European releases is frequently the local dub, so a Turkish-only preference played
     * French. It falls back to English, the original language of the overwhelming majority of the catalog.
     * The subtitle policy keys off the CHAIN match, not the fallback: English-fallback audio counts as
     * foreign-language content, so full subtitles in the user's language still auto-enable.
     */
    fun select(
        audio: List<PlayerTrack>,
        subtitles: List<PlayerTrack>,
        preferences: TrackPreferences,
        matchAudioSub: Boolean = false,
        route: AudioRoute? = null,
    ): Selection {
        // "Match audio to subtitle languages" (Apple `matchAudioSub`): the audio pick follows the SUBTITLE
        // language chain, so a viewer who set a subtitle language also gets audio in that language. Default
        // OFF keeps the independent audio chain and every existing call site unchanged.
        val audioChain = if (matchAudioSub) preferences.subtitleLanguages else preferences.audioLanguages
        val candidates = audioCandidates(audio, preferences).filterNot { isRejected(it, preferences.rejectTerms) }
        val matches = candidates.openingMatches(audioChain, preferences)
        val preferred = if (!matchAudioSub && preferences.regional.audio == RegionalTrackPreferences.ORIGINAL)
            matches.filter { it.markedOriginal }.ifEmpty { matches } else matches
        val chainPick = preferred.firstOrNull()
        var eligible = preferred.ifEmpty { candidates.bestLanguage(listOf("en")) }
        val first = eligible.firstOrNull()
        var audioReason = when {
            first == null -> R.string.track_reason_player
            chainPick == null -> R.string.track_reason_english
            matchAudioSub -> R.string.track_reason_linked
            else -> R.string.track_reason_language
        }
        var picked = first
        if (first != null && (preferences.audioRole != AudioRole.ANY || preferences.preferDefaultAudio)) {
            val role = when (preferences.audioRole) {
                AudioRole.ANY -> emptyList()
                AudioRole.DESCRIPTION -> eligible.filter { it.disposition.described }
                AudioRole.HEARING_IMPAIRED -> eligible.filter { it.disposition.hearingImpaired }
            }
            if (role.isNotEmpty()) {
                eligible = role
                audioReason = if (preferences.audioRole == AudioRole.DESCRIPTION)
                    R.string.track_reason_description else R.string.track_reason_hearing
            }
            if (preferences.preferDefaultAudio) {
                val defaults = eligible.filter { it.disposition.containerDefault }
                if (defaults.isNotEmpty() && defaults.size < eligible.size) {
                    eligible = defaults
                    audioReason = R.string.track_reason_default
                }
            }
            picked = eligible.first()
        }
        val id = if (route == null) picked?.id else
            AudioTrackFidelity.refine(eligible, picked?.id, preferences.rejectTerms, route)
        if (id != picked?.id) audioReason = R.string.track_reason_route

        val sameLanguage = playingAudioMatches(audio, preferences)
        val usePreferredPolicy = if (preferences.followsAudio) sameLanguage == true
            else viewerAudio(chainPick, audioChain, preferences)
        val subtitle = selectSubtitle(subtitles, preferences, usePreferredPolicy)
        val subtitleReason = when {
            usePreferredPolicy && preferences.forcedPolicy == TrackPreferences.ForcedPolicy.OFF -> R.string.track_reason_off
            usePreferredPolicy && preferences.forcedPolicy == TrackPreferences.ForcedPolicy.FORCED ->
                if (sameLanguage == true) R.string.track_reason_same_audio else R.string.track_reason_forced
            subtitle == SUBTITLE_OFF -> R.string.track_reason_unmatched
            preferences.preferSdh && subtitles.any { it.id == subtitle && it.accessibleCaption && !it.forced } ->
                R.string.track_reason_sdh
            sameLanguage == false -> R.string.track_reason_foreign
            else -> R.string.track_reason_language
        }
        return Selection(id, subtitle, audioReason, subtitleReason)
    }

    private fun List<PlayerTrack>.openingMatches(chain: List<String>, preferences: TrackPreferences) =
        preferences.episodeAudio?.matchingTracks(this).orEmpty().ifEmpty { bestLanguage(chain) }

    private fun viewerAudio(pick: PlayerTrack?, chain: List<String>, preferences: TrackPreferences): Boolean =
        pick != null && (preferences.episodeAudio == null || listOf(pick).bestLanguage(chain).isNotEmpty())

    private fun audioCandidates(audio: List<PlayerTrack>, preferences: TrackPreferences): List<PlayerTrack> =
        if (preferences.audioRole == AudioRole.ANY && !preferences.preferDefaultAudio) audio
        else audio.filterNot { it.disposition.commentary }

    private val TrackPreferences.followsAudio: Boolean
        get() = followPlayingAudio && forcedPolicy == TrackPreferences.ForcedPolicy.FORCED

    /** Unknown, ambiguous or still-changing engine selection cannot justify hiding a caption. */
    internal fun playingAudioMatches(audio: List<PlayerTrack>, preferences: TrackPreferences): Boolean? {
        if (!preferences.followsAudio) return null
        val playing = playbackAudioLanguage(audio.singleOrNull { it.selected }?.lang) ?: return null
        val wanted = playbackAudioLanguage(preferences.subtitleLanguages.firstOrNull()) ?: return null
        return playing == wanted
    }

    /** A single unlabelled selection still releases a previous language match. During a transition
     * with zero or several selected rows, wait for the engine to settle instead of flipping visibility. */
    internal fun suppressFullCaptions(audio: List<PlayerTrack>, preferences: TrackPreferences): Boolean? {
        if (!preferences.followsAudio || audio.singleOrNull { it.selected } == null) return null
        return playingAudioMatches(audio, preferences) == true
    }

    /**
     * Whether the chrome should fall back to an EXTERNAL (add-on) subtitle for this load: the user's
     * preferences wanted FULL subtitles but no embedded track matched the language chain. Mirrors
     * [selectSubtitle]'s policy exactly, so the add-on fallback never fires when the user asked for
     * subtitles off / forced-only while their preferred audio is present, and never fires when an embedded
     * track already satisfies the chain (the embedded auto-select handles that case).
     */
    fun wantsExternalSubtitle(
        audio: List<PlayerTrack>,
        subtitles: List<PlayerTrack>,
        preferences: TrackPreferences,
        preferAddonSubtitles: Boolean = false,
        matchAudioSub: Boolean = false,
    ): Boolean {
        val audioChain = if (matchAudioSub) preferences.subtitleLanguages else preferences.audioLanguages
        val gotPreferredAudio = if (preferences.followsAudio) playingAudioMatches(audio, preferences) == true
            else {
                val candidates = audioCandidates(audio, preferences).filterNot { isRejected(it, preferences.rejectTerms) }
                viewerAudio(candidates.openingMatches(audioChain, preferences).firstOrNull(), audioChain, preferences)
            }
        // With preferred audio present, only the "always" policy shows full subtitles; off/forced-only must
        // not trigger a full external sub. Foreign-language content (no preferred audio) always wants them.
        if (gotPreferredAudio && preferences.forcedPolicy != TrackPreferences.ForcedPolicy.ALWAYS) return false
        return preferAddonSubtitles || preferredCaption(subtitles, preferences, allowForcedFallback = false) == null
    }

    /**
     * An explicit C press uses the saved language order independently of automatic Off/Forced policy.
     * Return [SUBTITLE_OFF] if the first available preferred language is already on the primary
     * slot, an id to select, or null to keep the current selection. mpv identifies the primary
     * slot separately because its secondary track is also marked selected.
     */
    internal fun preferredSubtitleShortcut(
        subtitles: List<PlayerTrack>,
        preferences: TrackPreferences,
        primarySubtitleId: Int?,
        secondarySubtitleId: Int,
    ): Int? {
        val primary = if (primarySubtitleId == null) {
            subtitles.singleOrNull { it.selected }
        } else {
            subtitles.firstOrNull { it.id == primarySubtitleId }
        }
        val selectable = subtitles.filterNot { it.id == secondarySubtitleId }
        val desired = preferences.subtitleLanguages.mapNotNull(RegionalTrackLanguage::parse)
        val best = preferredCaption(selectable, preferences)
        val current = desired.priority(primary?.regionalLanguage())
        if (current != RegionalTrackLanguage.NO_MATCH && current <= desired.priority(best?.regionalLanguage())) return SUBTITLE_OFF
        return best?.id
    }

    private fun firstMatch(tracks: List<PlayerTrack>, languages: List<String>, reject: List<String>) =
        tracks.filterNot { isRejected(it, reject) }.bestLanguage(languages).firstOrNull()

    /** The episode's heard language seeds automatic opening, never a live preference press. */
    internal fun preferredAudioId(tracks: List<PlayerTrack>, preferences: TrackPreferences): Int? =
        select(tracks, emptyList(), preferences.copy(episodeAudio = null)).audioId

    /** A caption-sheet press follows the current settings, without replaying an earlier episode's audio request. */
    internal fun subtitlePolicyId(
        audio: List<PlayerTrack>, subtitles: List<PlayerTrack>, preferences: TrackPreferences, linked: Boolean,
    ): Int? = select(audio, subtitles, preferences.copy(episodeAudio = null), linked).subtitleId?.takeIf { it >= 0 }

    internal fun preferredCaption(
        tracks: List<PlayerTrack>, preferences: TrackPreferences,
        languages: List<String> = preferences.subtitleLanguages,
        allowForcedFallback: Boolean = true,
    ): PlayerTrack? {
        val prefer = preferences.preferSdh
        val avoid = preferences.regional.avoidSdh
        val available = tracks.filterNot { it.disposition.commentary }
        val withoutSdh = preferences.rejectTerms.filterNot { it.equals("sdh", ignoreCase = true) }
        val best = available.filterNot {
            it.forced || forcedLabel.containsMatchIn(it.title) ||
                isRejected(it, if ((prefer || avoid) && it.accessibleCaption) withoutSdh else preferences.rejectTerms)
        }.bestLanguage(languages)
        best.firstOrNull()?.let { first ->
            if (prefer || avoid) {
                val variant = first.regionalLanguage()
                return best.firstOrNull { it.accessibleCaption == prefer && it.regionalLanguage() == variant } ?: first
            }
            return first
        }
        // A signs-only track is still useful. Keep the existing external lookup policy for automatic mode.
        if (!allowForcedFallback && (prefer || avoid || preferences.followsAudio || preferences.episodeAudio != null)) return null
        return firstMatch(available, languages, preferences.rejectTerms)
    }

    private val forcedLabel = Regex("""(?:^|[^\p{L}\p{N}])forced(?:$|[^\p{L}\p{N}])""", RegexOption.IGNORE_CASE)

    /** The subtitle track id to select, or `-1` for "off". Mirrors Apple `selectSubtitle`. */
    private fun selectSubtitle(
        subs: List<PlayerTrack>,
        preferences: TrackPreferences,
        gotPreferredAudio: Boolean,
    ): Int {
        if (subs.isEmpty()) return SUBTITLE_OFF
        // Foreign-language content (no preferred audio matched): show full subtitles so you can follow.
        if (!gotPreferredAudio) {
            return preferredCaption(subs, preferences)?.id ?: SUBTITLE_OFF
        }
        return when (preferences.forcedPolicy) {
            TrackPreferences.ForcedPolicy.OFF -> SUBTITLE_OFF
            TrackPreferences.ForcedPolicy.ALWAYS ->
                preferredCaption(subs, preferences)?.id ?: SUBTITLE_OFF
            TrackPreferences.ForcedPolicy.FORCED -> selectForcedSubtitle(subs, preferences)
        }
    }

    /**
     * Match by the container's FORCED disposition flag FIRST: real forced tracks are flagged
     * (AV_DISPOSITION_FORCED / mpv track-list `forced` / ExoPlayer SELECTION_FLAG_FORCED), not labelled
     * "forced" in the title, so the old title-only match never fired for them. Prefer a forced track in a
     * preferred subtitle language, then ANY forced track (forced subs are meant to show regardless of
     * language), then fall back to the legacy title-contains-"forced" heuristic for the rare container that
     * only labels forced in its title. Off if nothing qualifies. Mirrors Apple's `.forced` branch.
     */
    private fun selectForcedSubtitle(subs: List<PlayerTrack>, preferences: TrackPreferences): Int {
        val available = subs.filterNot { it.disposition.commentary || isRejected(it, preferences.rejectTerms) }
        val forced = available.filter { it.forced }
        forced.bestLanguage(preferences.subtitleLanguages).firstOrNull()?.let { return it.id }
        // Unknown or foreign forced tracks keep their ordinary fallback. Never substitute a
        // known incompatible script for the same language after its preference was checked.
        val requested = preferences.subtitleLanguages.mapNotNull(RegionalTrackLanguage::parse)
        forced.firstOrNull { row ->
            val language = row.regionalLanguage()
            language == null || requested.none { it.base == language.base }
        }?.let { return it.id }
        available.filter { forcedLabel.containsMatchIn(it.title) }.bestLanguage(preferences.subtitleLanguages)
            .firstOrNull()?.let { return it.id }
        return SUBTITLE_OFF
    }

    internal fun isRejected(track: PlayerTrack, reject: List<String>): Boolean {
        val title = track.title.lowercase()
        return reject.any { it.isNotEmpty() &&
            (title.contains(it.lowercase()) || track.disposition.commentary && it.equals("commentary", true)) }
    }

    /** Language match, tolerant of 2- vs 3-letter ISO codes (en/eng) and region suffixes (en-US). */
    fun matches(a: String?, b: String?): Boolean {
        val ca = RegionalTrackLanguage.parse(a) ?: return false
        return ca.base == RegionalTrackLanguage.parse(b)?.base
    }

    /**
     * Limit external subtitle rows to the preferred language chain when the opt-in setting is enabled.
     * Unknown-language rows stay visible so incomplete add-on metadata can never hide every option.
     * Embedded tracks never pass through this helper and are therefore never removed.
     */
    fun <T> keepingPreferredSubtitleLanguages(
        items: List<T>,
        enabled: Boolean,
        preferredLanguages: List<String>,
        language: (T) -> String,
    ): List<T> {
        if (!enabled || preferredLanguages.isEmpty()) return items
        return items.filter { item ->
            val raw = language(item).trim().lowercase()
            raw.isEmpty() || raw == "und" || raw == "unknown" ||
                preferredLanguages.any { matches(raw, it) }
        }
    }

    /** Reduce a language code to a canonical 2-letter form (eng -> en, en-US -> en, ja -> ja). */
    fun canonical(code: String?): String {
        val base = code?.lowercase()?.substringBefore('-') ?: ""
        if (base.length == 3) alpha3to2[base]?.let { return it }
        return base.take(2)
    }

    /** The table's 2-letter form of a 3-letter [code] (fre -> fr, pob -> pt), or null when the table has no entry. */
    internal fun twoLetterFromTable(code: String): String? = alpha3to2[code]

    /** Subtitle sentinel: no track selected (subtitles off). */
    const val SUBTITLE_OFF = -1

    /**
     * 3-letter codes whose 2-letter form is NOT their first two letters, in both ISO 639-2/T and /B
     * spellings (Matroska muxers write the B codes: "rum", "slo", "per", ...), plus the legacy
     * OpenSubtitles codes add-ons still send ("pob" = Brazilian Portuguese, "scc"/"scr" = Serbian/
     * Croatian). Without an entry the take(2) fallback can cross languages entirely: "est" (Estonian) would
     * match an "es" (Spanish) preference and "rum" (Romanian) a "ru" (Russian) one. Byte-for-byte the Apple
     * `alpha3to2` table so both platforms canonicalize identically.
     */
    private val alpha3to2: Map<String, String> = mapOf(
        "eng" to "en", "spa" to "es", "fra" to "fr", "fre" to "fr", "deu" to "de", "ger" to "de",
        "ita" to "it", "por" to "pt", "rus" to "ru", "jpn" to "ja", "kor" to "ko", "zho" to "zh",
        "chi" to "zh", "ara" to "ar", "hin" to "hi", "nld" to "nl", "dut" to "nl", "swe" to "sv",
        "nor" to "no", "dan" to "da", "fin" to "fi", "pol" to "pl", "tur" to "tr", "tha" to "th",
        "vie" to "vi", "ind" to "id", "heb" to "he", "ell" to "el", "gre" to "el", "ces" to "cs", "cze" to "cs",
        "ron" to "ro", "rum" to "ro", "bul" to "bg", "slk" to "sk", "slo" to "sk", "fas" to "fa",
        "per" to "fa", "est" to "et", "lav" to "lv", "lit" to "lt", "isl" to "is", "ice" to "is",
        "mkd" to "mk", "mac" to "mk", "sqi" to "sq", "alb" to "sq", "hye" to "hy", "arm" to "hy",
        "kat" to "ka", "geo" to "ka", "eus" to "eu", "baq" to "eu", "cym" to "cy", "wel" to "cy",
        "msa" to "ms", "may" to "ms", "ben" to "bn", "mal" to "ml", "mar" to "mr", "kan" to "kn",
        "mya" to "my", "bur" to "my", "khm" to "km", "lao" to "lo", "kaz" to "kk", "bos" to "bs",
        "mlt" to "mt", "gle" to "ga", "fil" to "tl", "tgl" to "tl", "pob" to "pt", "scc" to "sr", "scr" to "hr",
    )
}
