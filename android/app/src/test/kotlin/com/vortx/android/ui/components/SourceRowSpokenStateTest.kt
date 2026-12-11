package com.vortx.android.ui.components

import com.vortx.android.engine.StreamRanking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * What TalkBack says about a phone source row. The row's semantics replace its badge texts, so the release label
 * ("Unavailable" or "Played fine") must be in the spoken state, and a known-dead row must never be called available.
 */
class SourceRowSpokenStateTest {
    private val dead = StreamRanking.RELEASE_DEAD_LABEL
    private val played = StreamRanking.RELEASE_PLAYED_LABEL

    @Test fun `a known-dead row is announced as unavailable on the viewer's providers`() {
        val spoken = sourceRowStateDescription(enabled = true, cached = false, pinned = false, release = dead)
        assertEquals("Unavailable on your providers", spoken)
    }

    @Test fun `a row that played is announced as played fine`() {
        assertEquals("Played fine", sourceRowStateDescription(enabled = true, cached = false, pinned = false, release = played))
    }

    @Test fun `the release joins the row's other state`() {
        assertEquals("Pinned, unavailable on your providers",
            sourceRowStateDescription(enabled = true, cached = false, pinned = true, release = dead))
        assertEquals("Cached, played fine", sourceRowStateDescription(enabled = true, cached = true, pinned = false, release = played))
        val waiting = sourceRowStateDescription(enabled = false, cached = false, pinned = false, release = dead)
        assertEquals("Waiting for another source to start, unavailable on your providers", waiting)
    }

    @Test fun `rows with nothing remembered keep their state`() {
        assertEquals("Available", sourceRowStateDescription(enabled = true, cached = false, pinned = false, release = null))
        assertEquals("Cached", sourceRowStateDescription(enabled = true, cached = true, pinned = false, release = null))
        assertEquals("Pinned", sourceRowStateDescription(enabled = true, cached = false, pinned = true, release = null))
        assertEquals("Waiting for another source to start",
            sourceRowStateDescription(enabled = false, cached = false, pinned = false, release = null))
    }

    @Test fun `the ranker's labels are the ones the row speaks`() {
        assertEquals("Unavailable", dead)
        assertEquals("Played fine", played)
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `the phone row's semantics speak the release`() {
        val row = read("src/main/kotlin/com/vortx/android/ui/components/SourceRow.kt")
        assertTrue(row.contains("stateDescription = sourceRowStateDescription(enabled, cached, pinned, release)"))
        assertTrue("no other spoken state is left in the row", Regex("""stateDescription = """).findAll(row).count() == 1)
    }

    @Test fun `the TV row speaks the release in the phone row's words`() {
        assertEquals("Unavailable on your providers", sourceRowSpokenRelease(dead))
        assertEquals("Played fine", sourceRowSpokenRelease(played))
        val tv = read("src/main/kotlin/com/vortx/android/ui/tv/TvSourceList.kt")
        val row = tv.substringAfter("private fun TvSourceDepthRow(").substringBefore("DropdownMenu(")
        assertTrue(row.contains("release?.let(::sourceRowSpokenRelease)"))
        assertTrue(row.contains("stateDescription = spokenState"))
    }
}
