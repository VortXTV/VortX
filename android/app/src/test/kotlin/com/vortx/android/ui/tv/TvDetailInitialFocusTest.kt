package com.vortx.android.ui.tv

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class TvDetailInitialFocusTest {
    @Test
    fun `loading targets enabled secondary action and never steals focus when Watch enables`() {
        val focus = TvDetailInitialFocus()

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.record(requestSucceeded = true)

        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `failed loading request permits exactly one Watch retry`() {
        val focus = TvDetailInitialFocus()

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.record(requestSucceeded = false)
        assertNull(focus.next(watchEnabled = false))
        assertEquals(TvDetailFocusTarget.WATCH, focus.next(watchEnabled = true))
        focus.record(requestSucceeded = false)
        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `Compose wiring attaches fallback to first secondary action and keys retry to Watch state`() {
        val source = readSource()

        assertTrue(focusWiringIsConnected(source))

        val disconnected = source.replace(
            "modifier = saveModifier",
            "modifier = Modifier",
        )
        assertFalse(focusWiringIsConnected(disconnected))
    }

    @Test
    fun `a page a link opened moves to Watch once it is ready while the loading stand-in still holds focus`() {
        val focus = TvDetailInitialFocus(preferWatch = true)

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.record(requestSucceeded = true)
        assertNull(focus.next(watchEnabled = false))

        assertEquals(TvDetailFocusTarget.WATCH, focus.next(watchEnabled = true))
        focus.record(requestSucceeded = true)
        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `a page a link opened never takes focus back once the viewer has pressed a key`() {
        val focus = TvDetailInitialFocus(preferWatch = true)

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.record(requestSucceeded = true)
        focus.viewerActed()

        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `a key pressed before the stand-in lands also keeps focus where the viewer put it`() {
        val focus = TvDetailInitialFocus(preferWatch = true)

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.viewerActed()
        focus.record(requestSucceeded = true)

        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `a page a link opened with Watch already ready focuses Watch first`() {
        val focus = TvDetailInitialFocus(preferWatch = true)

        assertEquals(TvDetailFocusTarget.WATCH, focus.next(watchEnabled = true))
        focus.record(requestSucceeded = true)
        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `key presses on an ordinary page change nothing`() {
        val focus = TvDetailInitialFocus()

        assertEquals(TvDetailFocusTarget.SECONDARY_ACTION, focus.next(watchEnabled = false))
        focus.record(requestSucceeded = true)
        focus.viewerActed()
        assertNull(focus.next(watchEnabled = true))
    }

    @Test
    fun `Compose wiring tells the focus policy about a link and about the viewer's keys`() {
        val source = readSource()

        assertTrue(source.contains("focusWatchWhenReady: Boolean = false,"))
        assertTrue(source.contains("focusWatchWhenReady = focusWatchWhenReady,"))
        assertTrue(source.contains("val initialFocus = remember(detail.id) { TvDetailInitialFocus(preferWatch = focusWatchWhenReady) }"))
        assertTrue("only a key press counts, never a stray release",
            source.contains(".onPreviewKeyEvent { if (it.type == KeyEventType.KeyDown) initialFocus.viewerActed(); false }"))
    }

    private fun focusWiringIsConnected(source: String): Boolean =
        source.contains("val trailerModifier = if (hasTrailer) Modifier.focusRequester(secondaryFocus) else Modifier") &&
            source.contains("val saveModifier = if (hasTrailer) Modifier else Modifier.focusRequester(secondaryFocus)") &&
            source.contains("modifier = trailerModifier") &&
            source.contains("modifier = saveModifier") &&
            source.contains("LaunchedEffect(detail.id, watchEnabled, selectedEpisodeId)") &&
            source.contains("initialFocus.next(watchEnabled)")

    private fun readSource(): String {
        val candidates = listOf(
            File("src/main/kotlin/com/vortx/android/ui/tv/TvDetailScreen.kt"),
            File("app/src/main/kotlin/com/vortx/android/ui/tv/TvDetailScreen.kt"),
            File("android/app/src/main/kotlin/com/vortx/android/ui/tv/TvDetailScreen.kt"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate TvDetailScreen.kt from ${File(".").absolutePath}")
    }
}
