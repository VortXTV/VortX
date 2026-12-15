package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class StreamScoreIdentityTest {
    private val stream = StreamSource("reused", "Catalog", "Show S01E01 1080p WEB-DL English")
    private val prefs = SourcePrefsSnapshot.DEFAULT

    private fun verify(before: StreamSource, after: StreamSource, setting: SourcePrefsSnapshot = prefs) {
        StreamRanking.invalidateCaches()
        val cold = StreamRanking.score(after, setting)
        StreamRanking.invalidateCaches()
        val previous = StreamRanking.score(before, setting)
        assertNotEquals("the example must affect the score", cold, previous)
        assertEquals("stale result for a reused add-on ID", cold, StreamRanking.score(after, setting))
        assertEquals(previous, StreamRanking.score(before, setting))
    }

    @Test fun sameHandleCanChangeQualityOrFilename() {
        verify(stream, stream.copy(title = "Show S01E02 720p HDTV English"))
        verify(stream, stream.copy(filename = "Show.S01E02.1080p.Remux.mkv"))
        verify(stream, stream.copy(description = "1080p BluRay"))
        verify(stream, stream.copy(quality = "TrueHD Atmos"))
    }

    @Test fun sameHandleCanChangeDeliveryAndCacheStatus() {
        val direct = stream.copy(url = "https://video.invalid/show")
        verify(stream, direct)
        verify(direct, direct.copy(infoHash = "a".repeat(40)))
        verify(stream, stream.copy(isTorrent = true))
        verify(stream, stream.copy(isMediaServer = true))
        verify(stream, stream.copy(nzbUrl = "https://news.invalid/show"))
    }

    @Test fun rowBoundariesAffectWhichWordsAreAudioTags() {
        val first = stream.copy(title = "Addon 1080p French", description = "Show 2026 1080p WEB-DL")
        val second = stream.copy(title = "Addon 1080p", description = "French Show 2026 1080p WEB-DL")
        assertEquals(StreamRanking.signature(first), StreamRanking.signature(second))
        verify(first, second, prefs.copy(audioLanguages = listOf("en")))
    }

    @Test fun preferencesContainingDelimitersStayDistinct() {
        val combined = prefs.copy(preferTerms = listOf("show,english"))
        val separate = prefs.copy(preferTerms = listOf("show", "english"))
        assertNotEquals(combined.cacheTag, separate.cacheTag)
        assertNotEquals(prefs.copy(includeTerms = listOf("x|y"), preferTerms = listOf("z")).cacheTag,
            prefs.copy(includeTerms = listOf("x"), preferTerms = listOf("y|z")).cacheTag)
        assertEquals(combined.cacheTag, combined.copy().cacheTag)
        StreamRanking.invalidateCaches()
        val before = StreamRanking.score(stream, combined)
        assertEquals(before + 2_500, StreamRanking.score(stream, separate))
    }

    @Test fun sameHandleCanChangeAudioAndKeepPreferencesSeparate() {
        val english = prefs.copy(audioLanguages = listOf("en"))
        val foreign = stream.copy(title = "Show S01E02 1080p WEB-DL French")
        verify(stream, foreign, english)
        val french = prefs.copy(audioLanguages = listOf("fr"))
        assertNotEquals(StreamRanking.score(foreign, english), StreamRanking.score(foreign, french))
    }
}
