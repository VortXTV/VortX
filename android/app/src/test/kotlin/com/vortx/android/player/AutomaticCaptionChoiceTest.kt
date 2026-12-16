package com.vortx.android.player

import org.junit.Assert.*
import org.junit.Test

class AutomaticCaptionChoiceTest {
    private fun offer(language: String, name: String) =
        AddonSubtitle(name, "https://example.invalid/private", language, "Private", name)

    private val offers = listOf(offer("zh-Hans", "First"), offer("zh-Hant", "Part.Forced"),
        offer("zh-Hant", "Full"), offer("zh-Hant", "Dialogue.SDH"), offer("en", "English"))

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
    }
}
