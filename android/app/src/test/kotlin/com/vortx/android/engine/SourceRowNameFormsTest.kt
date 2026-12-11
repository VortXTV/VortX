package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Release name forms the shared fixture does not carry yet: an AAC pill only for the audio token, never for a
 * word such as Isaac, and the WEB class for WEBHD and WEBCap without reading a title word such as Webster.
 */
class SourceRowNameFormsTest {
    private fun source(name: String) = StreamSource(id = name, addon = "Fixture", title = name)

    @Test
    fun `aac inside a word is not an audio pill`() {
        val isaac = source("Isaac.2024.1080p.WEB-DL.x264-GRP")
        assertFalse(StreamRanking.flavorTags(isaac).toString(), "AAC" in StreamRanking.flavorTags(isaac))
        assertEquals(emptyList<String>(), StreamRanking.rowFacts(isaac).pills)
    }

    @Test
    fun `the aac audio token still reads with or without a channel layout`() {
        assertTrue("AAC" in StreamRanking.flavorTags(source("Movie.2024.1080p.WEB-DL.AAC2.0.H.264-GRP")))
        assertEquals(listOf("AAC 5.1"), StreamRanking.rowFacts(source("Movie.2024.1080p.WEB-DL.AAC5.1.H.264-GRP")).pills)
        assertTrue("AAC" in StreamRanking.flavorTags(source("Movie.2024.1080p.WEB.HE-AAC.x264-GRP")))
        assertTrue("AAC" in StreamRanking.flavorTags(source("Movie.2024.720p.WEBRip.x264.FRENCH.AAC-SKIFF")))
    }

    @Test
    fun `webhd and webcap read the WEB class`() {
        for (name in listOf("Movie.2024.1080p.WEBHD.x264-GRP", "Movie.2024.720p.WEBCap.x264-GRP")) {
            val tags = StreamRanking.flavorTags(source(name))
            assertTrue("$name: $tags", "WEB" in tags)
            assertTrue(name, StreamRanking.watchLabel(source(name)).endsWith(" · WEB"))
        }
    }

    @Test
    fun `a title word that starts with web is not the WEB class`() {
        val tags = StreamRanking.flavorTags(source("Webster 2024 720p HDTV x264"))
        assertFalse(tags.toString(), "WEB" in tags)
    }
}
