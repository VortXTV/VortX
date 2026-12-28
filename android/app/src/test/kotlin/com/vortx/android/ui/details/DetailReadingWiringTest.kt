package com.vortx.android.ui.details

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.*
import org.junit.Test

class DetailReadingWiringTest {
    private val main = listOf("src/main", "app/src/main", "android/app/src/main").map(::File).first { it.isDirectory }
    private fun ui(file: String) = File(main, "kotlin/com/vortx/android/ui/$file.kt").readText()

    @Test fun disposedReaderCannotReopenOrCommitFromAStaleCallback() {
        var writes = 0
        val page = DetailPage(DetailPreferences(), { true }) { _, _ -> writes++; true }
        assertTrue(page.editable)
        page.retire()
        assertFalse(page.current())
        assertFalse(page.editable)
        assertFalse(page.save(DetailPreferences(hideText = true)))
        assertEquals(0, writes)
    }

    @Test fun detailAndEpisodeReadersShareSpoilerAndRoutingRulesOnPhoneAndTv() {
        val phone = ui("screens/DetailScreen")
        val tv = ui("tv/TvDetailScreen")
        for (host in listOf(phone, tv)) {
            assertTrue("title reader", "DetailReadingControl(" in host)
            assertTrue("local preference binding", "rememberDetailPage(" in host)
            assertTrue("artwork choice", ".artwork(" in host)
            assertTrue("section ordering", ".sections" in host)
            assertTrue("cast protection", ".showCredits(" in host)
        }
        for (host in listOf(phone, ui("tv/TvDetailSections"))) {
            assertTrue("episode reader", "EpisodeReadingControl(" in host)
            assertTrue("synopsis filter", "hideSynopsis =" in host)
            assertTrue("rating scope", ".readingScores(" in host)
        }
        val dialog = ui("details/DetailReadingControls")
        for (action in listOf("selectEpisode(", "playBest(", "setVideoWatched(", "AsyncImage(", "openExternal", "getJson("))
            assertFalse("reader must not dispatch $action", action in dialog)
        for (host in listOf(phone, ui("tv/TvDetailRails"))) assertTrue("RelatedPages(" in host)
    }

    @Test fun translatedLabelsPreserveFormatAndDeclareBothSpoilerChoices() {
        fun labels(language: String): Map<String, String> {
            val xml = DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(File(main, "res/values$language/strings_detail_reading.xml")).getElementsByTagName("string")
            return (0 until xml.length).associate {
                val node = xml.item(it)
                node.attributes.getNamedItem("name").nodeValue to node.textContent
            }
        }
        val en = labels("")
        val ru = labels("-ru")
        assertEquals(en.keys, ru.keys)
        for ((key, label) in en) {
            val slots = Regex("""%[1-9][$][ds]""")
            assertTrue(label.isNotBlank() && ru.getValue(key).isNotBlank())
            assertEquals(slots.findAll(label).map { it.value }.sorted().toList(),
                slots.findAll(ru.getValue(key)).map { it.value }.sorted().toList())
        }
        assertEquals("Hide synopses", en["detail_read_hide_text"])
        assertEquals("Hide cast and guests", en["detail_read_hide_cast"])
    }
}
