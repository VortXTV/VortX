package com.vortx.android.ui

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Where the title language chips sit on the phone and TV detail pages, and how TalkBack and the remote meet them.
 * Apple shows the same row ("Also available in") on iPhone, iPad, Mac and Apple TV: display only, never a focus
 * stop, each chip named by its language.
 */
class TitleLanguageChipsWiringContractTest {
    @Test fun `the phone detail page shows the row after the credits and keeps the episode jump right`() {
        val phone = source("ui/screens/DetailScreen.kt")
        assertTrue(phone.contains("rememberTitleLanguageChips("))
        assertTrue(phone.contains("limit = TITLE_LANGUAGE_CHIPS_PHONE_LIMIT"))
        val credits = phone.indexOf("CreditsSection(\n")
        val row = phone.indexOf("TitleLanguageChipRow(")
        val downloads = phone.indexOf("if (unlistedDownloads.isNotEmpty())")
        assertTrue("credits, then languages, then downloads", credits in 0 until row && row < downloads)
        // The episode jump scrolls to an item index, so a row above the episodes must be counted.
        val railIndex = phone.substringAfter("val railItemIndex = 3 +").substringBefore("LaunchedEffect(episodeBrowseAnchor")
        assertTrue(railIndex.contains("(if (titleLanguageChips.isNotEmpty()) 1 else 0)"))
    }

    @Test fun `the phone trailer dubs no longer share the title row's heading`() {
        val phone = source("ui/screens/DetailScreen.kt")
        assertTrue(phone.contains("stringResource(R.string.trailer_languages_heading)"))
        assertFalse(phone.contains("text = \"Also available in\""))
    }

    @Test fun `the TV detail page shows the row beneath the hero facts`() {
        val tv = source("ui/tv/TvDetailScreen.kt")
        assertTrue(tv.contains("rememberTitleLanguageChips("))
        assertTrue(tv.contains("limit = TITLE_LANGUAGE_CHIPS_TV_LIMIT"))
        val financials = tv.indexOf("TvFinancialsLine(")
        val row = tv.indexOf("TitleLanguageChipRow(")
        val seasons = tv.indexOf("RandomEpisodePickControls(")
        assertTrue("financials, then languages, then the series controls", financials in 0 until row && row < seasons)
        assertTrue(tv.substring(row, minOf(tv.length, row + 300)).contains("tv = true"))
    }

    @Test fun `the row is display only and TalkBack reads it as one`() {
        val row = source("ui/components/TitleLanguageChips.kt")
        assertTrue(row.contains("clearAndSetSemantics"))
        assertTrue(row.contains("R.string.title_languages_spoken"))
        assertTrue(row.contains("maxItemsInEachRow = TV_CHIPS_PER_ROW"))
        assertTrue(row.contains("const val TITLE_LANGUAGE_CHIPS_PHONE_LIMIT = 24"))
        assertTrue(row.contains("const val TITLE_LANGUAGE_CHIPS_TV_LIMIT = 8"))
        for (interactive in listOf("focusable", "clickable", "onClick")) {
            assertFalse("the row has no $interactive", row.contains(interactive))
        }
        assertFalse("the row uses no button chip", Regex("\\bChip\\(").containsMatchIn(row))
    }

    @Test fun `a same-size source replacement restarts the settled language lookup on phone and TV`() {
        for (page in listOf("ui/screens/DetailScreen.kt", "ui/tv/TvDetailScreen.kt")) {
            val call = source(page).substringAfter("rememberTitleLanguageChips(").substringBefore("limit =")
            assertTrue(page, call.contains("groups = (streamsState as? UiState.Success)?.data"))
        }
        val row = source("ui/components/TitleLanguageChips.kt")
        // A new episode can replace one stream with another after the previous lookup has finished.
        val effect = "LaunchedEffect(contentKey, witnesses, sources, returns, limit)"
        assertTrue("equal-size replacements must restart the effect", row.contains(effect))
        assertTrue(row.substringBefore(effect).contains("val sources = groups.orEmpty()"))
        val lookup = row.substringAfter(effect).substringBefore("return chips")
        val settle = lookup.indexOf("delay(SOURCE_SETTLE_MS)")
        val claims = lookup.indexOf("TitleLanguageObservations.claims(sources)")
        assertTrue("read the keyed sources after settling", settle >= 0 && claims > settle)
        assertTrue("publish only after the cancellable lookup returns", lookup.indexOf("chips = outcome.chips") > claims)
    }

    @Test fun `the row's decisions are the tested ones`() {
        val row = source("ui/components/TitleLanguageChips.kt")
        // The witnesses are asked only behind the feature flag, through the tested helper.
        assertTrue(row.contains("TitleLanguageRow.witnesses(\n                enabled = LanguageIndexClient.isEnabled,"))
        // Every source the page has listed for the title, kept per title, so a reload never empties the row.
        assertTrue(row.contains("remember(contentKey) { TitleLanguageRow.SeenSources() }"))
        assertTrue(row.contains("seenSources.add(TitleLanguageObservations.claims(sources))"))
        assertTrue(row.contains("TitleLanguageRow.outcome(observed, known, RemoteConfig.current().langIndexMinSeen, limit)"))
        // The contribution is the outcome's, sent on the app's scope; the page never sends one itself.
        assertTrue(row.contains("LanguageIndexClient.contributeLater(appContext, key, told.audio, told.sub, told.provenance)"))
        assertFalse(row.contains("LanguageIndexClient.contribute("))
    }

    @Test fun `the words`() {
        val strings = source("../../../../res/values/strings_title_languages.xml")
        assertEquals("Also available in", string(strings, "title_languages_heading"))
        assertEquals("Also available in: %1\$s", string(strings, "title_languages_spoken"))
        assertEquals("Trailer also in", string(strings, "trailer_languages_heading"))
    }

    @Test fun `no long dashes in the new files`() {
        val files = listOf(
            "ui/components/TitleLanguageChips.kt",
            "singularity/LanguageIndexClient.kt",
            "singularity/TitleLanguageObservations.kt",
            "singularity/TitleLanguageRow.kt",
            "catalog/SpokenLanguagesClient.kt",
            "../../../../res/values/strings_title_languages.xml",
        )
        for (file in files) {
            val text = source(file)
            assertFalse("$file has an em dash", text.contains('\u2014'))
            assertFalse("$file has an en dash", text.contains('\u2013'))
        }
    }

    private fun string(xml: String, name: String): String? =
        Regex("<string name=\"$name\">(.*?)</string>").find(xml)?.groupValues?.get(1)

    private fun source(relative: String): String = listOf(
        File("src/main/kotlin/com/vortx/android/$relative"),
        File("app/src/main/kotlin/com/vortx/android/$relative"),
        File("android/app/src/main/kotlin/com/vortx/android/$relative"),
    ).firstOrNull(File::isFile)?.readText() ?: error("Could not locate $relative from ${File(".").absolutePath}")
}
