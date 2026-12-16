package com.vortx.android.player

import com.vortx.android.model.TrackPreferences
import org.junit.Assert.*
import org.junit.Test

class AutomaticCaptionChoiceTest {
    private fun offer(language: String, name: String) =
        AddonSubtitle(name, "https://example.invalid/private", language, "Private", name)

    private val offers = listOf(offer("zh-Hans", "First"), offer("zh-Hant", "Part.Forced"),
        offer("zh-Hant", "Full"), offer("zh-Hant", "Dialogue.SDH"), offer("en", "English"))

    @Test fun onlyForcedSignsCanAdmitAlreadyListedDialogueWithoutEnablingThePool() {
        val audio = listOf(PlayerTrack(2, "Audio", "en", selected = true))
        val signs = listOf(PlayerTrack(1, "Signs", "eng", forced = true))
        val policy = TrackPreferences(listOf("en"), listOf("en", "fr"), TrackPreferences.ForcedPolicy.ALWAYS,
            listOf("commentary"))
        val standard = SeriesSubtitleContinuity.External.Policy
        val languages = requireNotNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, signs, policy))
        val files = listOf(offer("eng", "English_FORCED"), offer("en", "Commentary"), offer("fr", "Dialogue"))
        assertSame(files.last(), AutomaticCaptionChoice.choose(files, files.first(), languages, false, policy.rejectTerms) {
            """{"kind":"subtitles","selected":{"track_index":0}}"""
        })
        assertFalse(TrackSelector.wantsExternalSubtitle(audio, signs, policy))
        assertNotNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio,
            listOf(PlayerTrack(1, "English_FORCED", "en")), policy))
        for (tracks in listOf(emptyList(), listOf(PlayerTrack(1, "Unforced", "en")),
            listOf(PlayerTrack(1, "Signs", "de", forced = true)), signs + PlayerTrack(3, "Dialogue", "fr"))) {
            assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, tracks, policy))
        }
        for (memory in listOf(SeriesSubtitleContinuity.External.None, SeriesSubtitleContinuity.External.Language("en"))) {
            assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(memory, audio, signs, policy))
        }
        for (mode in listOf(TrackPreferences.ForcedPolicy.OFF, TrackPreferences.ForcedPolicy.FORCED)) {
            assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, signs, policy.copy(forcedPolicy = mode)))
        }
    }

    @Test fun installedDialogueFollowsTheAudioPolicyEvenWhenTheAudioChainUsesEnglishAsFallback() {
        val audio = listOf(PlayerTrack(2, "English", "eng", selected = true))
        val signs = listOf(PlayerTrack(1, "Signs", "tur", forced = true))
        val standard = SeriesSubtitleContinuity.External.Policy
        val languages = listOf("tr")
        for (mode in listOf(TrackPreferences.ForcedPolicy.OFF, TrackPreferences.ForcedPolicy.FORCED)) {
            val policy = TrackPreferences(languages, languages, mode, emptyList())
            assertEquals(languages, SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, signs, policy))
            assertFalse(TrackSelector.wantsExternalSubtitle(audio, signs, policy))
            assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(SeriesSubtitleContinuity.External.None,
                audio, signs, policy))
            val linked = policy.copy(audioLanguages = listOf("en"))
            assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, signs, linked))
            assertEquals(languages, SeriesSubtitleContinuity.installedDialogueLanguages(standard, audio, signs, linked,
                matchAudioSub = true))
        }
        val playing = TrackPreferences(languages, languages, TrackPreferences.ForcedPolicy.FORCED, emptyList(),
            followPlayingAudio = true)
        val switched = audio + PlayerTrack(3, "Turkish", "tr")
        assertEquals(languages, SeriesSubtitleContinuity.installedDialogueLanguages(standard, switched, signs, playing))
        assertNull(SeriesSubtitleContinuity.installedDialogueLanguages(standard,
            switched.map { it.copy(selected = it.lang == "tr") }, signs, playing))
    }

    @Test fun recognizedAliasesKeepTheirExactLanguageWithoutGuessingFromTheFirstTwoLetters() {
        for ((three, two) in listOf("tam" to "ta", "tel" to "te", "guj" to "gu", "jav" to "jv", "eng" to "en")) {
            val row = offer(three, "Full")
            assertSame(three, row, AutomaticCaptionChoice.firstLanguageMatch(listOf(row), listOf(two)))
            assertSame(three, row, AutomaticCaptionChoice.choose(listOf(row), row, two, false, emptyList()))
        }
        for (three in listOf("jav", "tat", "taz", "und")) {
            val row = offer(three, "Full")
            assertNull(AutomaticCaptionChoice.firstLanguageMatch(listOf(row), listOf(three.take(2))))
            assertNull(AutomaticCaptionChoice.choose(listOf(row), row, three.take(2), false, emptyList()))
        }
    }

    @Test fun aForcedRowCannotChooseTheRegionOrRemoveOtherFullDialogue() {
        val list = listOf(offer("en-US", "Forced"), offer("eng_GB", "Full"), offer("en-CA", "Alternative"))
        assertEquals(list[1], AutomaticCaptionChoice.pick(list, "en", false, emptyList()) { query ->
            assertFalse(query.contains("en-us"))
            assertFalse(query.contains("en-ca"))
            """{"kind":"subtitles","selected":{"track_index":0}}"""
        })
        val malformed = listOf(offer("en", "x".repeat(513)), offers.last())
        assertEquals(offers.last(), AutomaticCaptionChoice.pick(malformed, "en", false, emptyList()) {
            """{"kind":"subtitles","selected":{"track_index":0}}"""
        })
    }

    @Test fun explicitExclusionsAndRendererOrderSurviveConflictingAdvice() {
        val list = listOf(offer("en", "Full"), offer("en", "CC"), offer("en", "Full 2"))
        assertEquals(list[0], AutomaticCaptionChoice.choose(list, list[0], "en", true, listOf("cc")) {
            """{"kind":"subtitles","selected":{"track_index":1}}"""
        })
        assertNull(AutomaticCaptionChoice.pick(list, "en", true, emptyList()) {
            """{"kind":"subtitles","selected":{"track_index":0}}"""
        })
        assertNull(AutomaticCaptionChoice.pick(list, "en", false, emptyList()) {
            """{"kind":"subtitles","selected":{"track_index":2}}"""
        })
    }

    @Test fun enabledFallbackCannotRestoreARejectedForcedOrMismatchedRow() {
        val wrong = offers.take(2)
        val selected = AutomaticCaptionChoice.choose(wrong, wrong.first(), "zh-Hant", false, emptyList()) {
            error("no full dialogue")
        }
        assertNull(selected)
        for (row in listOf(offers[0], offers[1], offers[3])) {
            assertNull(AutomaticCaptionChoice.choose(offers, row, "zh-Hant", false, listOf("sdh")) { "{}" })
        }
        assertEquals(offers[2], AutomaticCaptionChoice.choose(offers, offers[2], "zh-Hant", false, emptyList()) { "{}" })
        assertEquals(offers[2], AutomaticCaptionChoice.choose(listOf(offers[2]), offers[2], "zh-Hant", false, emptyList()) {
            error("a single eligible track does not need ranking")
        })
    }

    @Test fun explicitScriptAndAccessibleDialogueWinOnlyWithinTheEligibleLanguage() {
        val selected = AutomaticCaptionChoice.pick(offers, "zh-Hant", true, listOf("sdh")) { query ->
            assertFalse(query.contains("Private"))
            assertFalse(query.contains("https"))
            assertFalse(query.contains("First"))
            assertFalse(query.contains("zh-hans"))
            assertFalse(query.contains("English"))
            assertTrue(query.contains("\"hearingImpaired\":true"))
            """{"kind":"subtitles","selected":{"track_index":2}}"""
        }
        assertEquals(offers[3], selected)
    }

    @Test fun untrustedOrUnavailableChoiceNeverInventsAnotherTrack() {
        for (index in listOf("0", "true", "1.1", "\"1\"", "-1", "3", "null")) {
            assertNull(AutomaticCaptionChoice.pick(offers, "zh-Hant", false, emptyList()) {
                """{"kind":"subtitles","selected":{"track_index":$index}}"""
            })
        }
        for (reply in listOf("{}", "null", "not-json", "x".repeat(8193),
            """{"kind":"other","selected":{"track_index":1}}""",
            """{"kind":"subtitles","selected":{"track_index":1}}{}""")) {
            assertNull(AutomaticCaptionChoice.pick(offers, "zh-Hant", false, emptyList()) { reply })
        }
        assertNull(AutomaticCaptionChoice.pick(offers, "zh-Hant", false, emptyList()) { throw UnsatisfiedLinkError() })
        assertNull(AutomaticCaptionChoice.pick(offers, "zh-CN", false, emptyList()) { error("unsupported script") })
        assertNull(AutomaticCaptionChoice.pick(List(129) { offers[3] }, "zh-Hant", true, emptyList()) { error("oversized") })
        assertNull(AutomaticCaptionChoice.pick(offers, "https://private", true, emptyList()) { error("invalid language") })
    }

    @Test fun availableNativeChoicePreservesTheRequestedScriptAndSdh() {
        org.junit.Assume.assumeTrue(System.getenv("VORTX_JNI_SYNC") == "1")
        assertEquals(offers[3], AutomaticCaptionChoice.pick(offers, "zh-Hant", true, listOf("sdh")))
        assertEquals(offers[2], AutomaticCaptionChoice.pick(offers, "zh-Hant", false, listOf("sdh")))
        val backup = offers.take(2) + offers.last()
        assertSame(offers.last(), AutomaticCaptionChoice.choose(backup, backup.first(),
            listOf("zh-Hant", "en"), false, emptyList()))
    }
}
