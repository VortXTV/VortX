package com.vortx.android.player

import com.vortx.android.model.TrackPreferences
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import com.vortx.android.sources.SeriesSubtitleChoice
import com.vortx.android.sources.SeriesSubtitleMemory
import org.junit.Assert.*
import org.junit.Test

class RegionalTrackTest {
    private fun prefs(language: String) = TrackPreferences(listOf(language), listOf(language),
        TrackPreferences.ForcedPolicy.ALWAYS, listOf("commentary", "sdh"))

    @Test fun exactVariantWinsBeforeRolesAndChannelLayoutOnEitherRenderer() {
        val routes = listOf(null, AudioRoute(AudioRouteKind.HDMI, 8), AudioRoute(AudioRouteKind.SPEAKER, 2))
        for ((preferred, variant, other) in listOf(
            Triple("pt-BR", "pob", "pt-PT"), Triple("en-GB", "eng_GB", "en-US"),
            Triple("es-419", "spa-419", "es-ES"), Triple("zh-Hant", "chi_Hant", "zh-Hans"),
            Triple("sr-Latn", "srp-Latn", "sr-Cyrl"), Triple("fr-CA", "fre-CA", "fr-FR"),
        )) {
            val wrong = PlayerTrack(2, "Main", other, channels = 8, disposition = TrackDisposition(containerDefault = true))
            val base = PlayerTrack(3, "Main", preferred.substringBefore('-'), channels = 2)
            val exact = PlayerTrack(9, "Main", variant, channels = 6)
            for (rows in listOf(listOf(wrong, base, exact), listOf(exact, base, wrong))) for (route in routes) {
                val selection = TrackSelector.select(rows, rows, prefs(preferred).copy(preferDefaultAudio = true), route = route)
                assertEquals(preferred, 9, selection.audioId)
                assertEquals(preferred, 9, selection.subtitleId)
            }
        }
    }

    @Test fun alignedScriptThenNeutralThenExplicitBackupBeforeAnUnreadableScript() {
        val tracks = listOf(PlayerTrack(1, "English", "en"), PlayerTrack(2, "Simplified", "zh-Hans"),
            PlayerTrack(3, "Chinese", "zh"), PlayerTrack(4, "Traditional", "zho-Hant-HK"))
        val choices = prefs("zh-Hant-TW").copy(subtitleLanguages = listOf("zh-Hant-TW", "en"))
        for ((index, expected) in listOf(1, 1, 3, 4).withIndex()) {
            assertEquals(expected, TrackSelector.select(emptyList(), tracks.take(index + 1), choices).subtitleId)
        }
        val inherited = choices.copy(subtitleLanguages = listOf("zh-Hant", "zh", "en"))
        assertEquals(1, TrackSelector.preferredCaption(tracks.take(2), inherited)?.id)
        assertEquals(1, TrackSelector.preferredSubtitleShortcut(tracks.take(2), inherited, null, -1))
        assertNull(TrackSelector.preferredCaption(tracks.slice(1..1), inherited))
        val dialects = listOf(PlayerTrack(5, "English", "en"), PlayerTrack(6, "Portuguese", "pt-PT"))
        assertEquals(6, TrackSelector.preferredCaption(dialects, choices, listOf("pt-br", "en"))?.id)
    }

    @Test fun preferredShortcutSwitchesVariantWithoutStealingSecondaryThenTogglesOff() {
        val rows = listOf(PlayerTrack(11, "American", "en-US", selected = true),
            PlayerTrack(12, "Secondary", "eng_GB", selected = true), PlayerTrack(13, "British", "en-GB"))
        assertEquals(13, TrackSelector.preferredSubtitleShortcut(rows, prefs("en-GB"), 11, 12))
        assertEquals(TrackSelector.SUBTITLE_OFF, TrackSelector.preferredSubtitleShortcut(rows, prefs("en-GB"), 13, 12))
    }

    @Test fun onlyBoundedConsistentLabelsRefineNeutralTags() {
        val neutral = PlayerTrack(1, "Portuguese", "por")
        val variant = PlayerTrack(2, "Portuguese (Brazil)", "por")
        fun choose(row: PlayerTrack) = TrackSelector.select(listOf(neutral, row), emptyList(), prefs("pt-BR")).audioId
        assertEquals(2, choose(variant))
        assertEquals(1, choose(variant.copy(lang = "pt-PT")))
        assertEquals(1, choose(variant.copy(title = "Movie.pt-BR.2026.mkv")))
        assertEquals(1, choose(variant.copy(title = "Brazilian Portuguese", lang = "de")))
        assertFalse(TrackSelector.matches("jav", "ja"))
        assertFalse(TrackSelector.matches("tat", "ta"))
        assertFalse(TrackSelector.matches("unknown", "und"))
    }

    @Test fun forcedAndRememberedPicksRetainTheActualVariant() {
        val rows = listOf(PlayerTrack(1, "Signs", "en-US", forced = true),
            PlayerTrack(9, "Signs", "eng_GB", forced = true))
        val choices = prefs("en-GB").copy(forcedPolicy = TrackPreferences.ForcedPolicy.FORCED)
        assertEquals(9, TrackSelector.select(rows, rows, choices).subtitleId)
        val language = SeriesSubtitleMemory.canonicalLanguage("eng_GB")
        val choice = SeriesSubtitleChoice(true, language, SeriesSubtitleChoice.Kind.EMBEDDED, true, 0.0)
        assertEquals(9, SeriesSubtitleContinuity.decide(emptyList(), rows, prefs("fr"), choice).track)
        assertEquals(listOf(9), PlaybackAudioIntent.fromTrack(rows.last()).matchingTracks(rows).map { it.id })
    }

    @Test fun addOnFallbackCarriesTheExactOriginalOfferAndAliases() {
        val rows = listOf("pt-PT", "pt", "pob").map { AddonSubtitle(it, "https://fixture.invalid/a", it, "Fixture", "Dialogue") }
        val first = AutomaticCaptionChoice.firstLanguageMatch(rows, listOf("pt-BR"))
        assertSame(rows.last(), first)
        assertSame(rows.last(), AutomaticCaptionChoice.choose(rows, requireNotNull(first), "pt-BR", false, emptyList()) {
            """{"kind":"subtitles","selected":{"track_index":0}}"""
        })
    }

    @Test fun validBcpExtensionsAndExplicitBoundedLabelsNeverGuessFromAFileOrANegation() {
        assertEquals("zh-hant-tw", RegionalTrackLanguage.parse("zh-Hant-TW-u-ca-chinese")?.tag)
        assertEquals("de-de", RegionalTrackLanguage.parse("de-DE-1996")?.tag)
        assertEquals("pt-br", RegionalTrackLanguage.read("por", "Portuguese [pt-BR]")?.tag)
        assertEquals("pt", RegionalTrackLanguage.read("por", "release.mkv [pt-BR]")?.tag)
        for (invalid in listOf("unknown", "und", "zxx", "mul", "xx-?", "pt-BR-token=secret", "pob-PT")) {
            assertNull(invalid, RegionalTrackLanguage.parse(invalid))
        }
        for (invalid in listOf("non-SDH", "Not hearing impaired", "SDH off", "SDHextra", "non CC")) {
            assertFalse(invalid, isSdhLabel(invalid))
        }
    }

    @Test fun carryTheExactVariantSeparatelyFromTheBaseUsedForSourceAdmission() {
        val choice = PlaybackAudioIntent.fromTrack(PlayerTrack(1, "Main", "est_EE"))
        assertEquals("et", choice.language)
        val next = listOf(PlayerTrack(4, "Main", "et"), PlayerTrack(8, "Main", "et-EE"))
        assertEquals(listOf(8), choice.matchingTracks(next).map { it.id })
    }
}
