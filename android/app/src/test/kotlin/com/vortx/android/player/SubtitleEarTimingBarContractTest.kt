package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * "Time it by ear" has its own surface (design S3, task K7): a compact bar at the top of the picture, never a
 * row of the selection sheet, with nothing over the picture or the subtitle. Compose UI tests do not run in this
 * unit suite, so the layout contract is read from the source, as the other chrome contracts are.
 */
class SubtitleEarTimingBarContractTest {
    private val bar = source("SubtitleEarTimingBar.kt")
    private val chrome = source("PlayerChrome.kt")

    @Test fun theBarIsHostedOnceOverThePictureAndNeverInsideTheSelectionSheet() {
        val calls = Regex("""\bSubtitleEarTimingBar\(""").findAll(chrome).map { it.range.first }.toList()
        assertEquals("the chrome hosts the bar exactly once", 1, calls.size)
        val call = calls.single()
        val sheetStart = chrome.indexOf("private fun ControlSelectionSheet(")
        val sheetEnd = chrome.indexOf("\n}\n", sheetStart)
        assertTrue(sheetStart in 0 until sheetEnd)
        assertFalse("not inside ControlSelectionSheet", call in sheetStart..sheetEnd)
        val sheets = chrome.indexOf("when (openSheet) {")
        assertTrue("drawn beside the notice, before any selection sheet", call in 0 until sheets)
        assertFalse("never one of the sheet's rows", Regex("""SheetOption\([^)]*SubtitleEarTimingBar""").containsMatchIn(chrome))
    }

    @Test fun theBarIsAlignedToTheTopOfThePicture() {
        val call = chrome.indexOf("SubtitleEarTimingBar(")
        val site = chrome.substring(call, chrome.indexOf("\n        )\n", call))
        assertTrue("aligned to the top", site.contains("Alignment.TopCenter"))
        assertFalse(site.contains("Alignment.BottomCenter") || site.contains("Alignment.Center)"))
    }

    @Test fun theBarDeclaresNoLayerOverThePicture() {
        val code = withoutComments(bar)
        listOf("fillMaxSize", "fillMaxHeight", "Color.Black.copy", ".background(", "scrim", "Dialog(", "Popup(").forEach { token ->
            assertFalse("the bar declares no $token", code.contains(token, ignoreCase = true))
        }
        assertFalse("no full-picture tap catcher", Regex("""clickable\(onClick = onClose\)""").containsMatchIn(code))
    }

    @Test fun onARemoteTheBarHasOneFocusableControlThenTheOrderQuestion() {
        val remote = body(bar, "private fun RemoteMarkStep(")
        assertEquals("one Mark control on a remote", 1, Regex("""\bBarButton\(""").findAll(remote).count())
        assertTrue(remote.contains("R.string.subtitle_timing_t_ear_mark"))
        assertEquals(1, Regex("""\.focusRequester\(""").findAll(remote).count())
        val question = body(bar, "private fun RemoteQuestion(")
        assertTrue(question.contains("R.string.subtitle_timing_t_ear_question"))
        assertTrue(question.contains("R.string.subtitle_timing_t_ear_sound"))
        assertTrue(question.contains("R.string.subtitle_timing_t_ear_subtitle"))
        val touch = body(bar, "private fun TouchStep(")
        assertEquals("two buttons on touch", 2, Regex("""\bBarButton\(""").findAll(touch).count())
        assertTrue(touch.contains("R.string.subtitle_timing_t_ear_hear") && touch.contains("R.string.subtitle_timing_t_ear_see"))
    }

    @Test fun theRemoteExplainsTheSecondPressOnTheSameFocusedButton() {
        val remote = body(bar, "private fun RemoteMarkStep(")
        assertTrue(remote.contains("bar.marks == 1"))
        assertTrue(remote.contains("R.string.subtitle_timing_t_ear_prompt_again"))
        assertTrue(remote.contains("R.string.subtitle_timing_t_ear_mark_again"))
        assertTrue(remote.contains("LaunchedEffect(Unit)"))
        assertFalse("the next press is still needed", remote.contains("done = bar.marks > 0"))
    }

    @Test fun pausedPlaybackOffersPlayBeforeANewTimingMark() {
        assertTrue("the two recorded positions can still be answered", bar.contains("paused && !bar.asking"))
        assertTrue(bar.contains("R.string.subtitle_timing_t_ear_play"))
        assertTrue(bar.contains("R.string.subtitle_timing_t_ear_prompt_paused"))
        val touch = body(bar, "private fun TouchStep(")
        assertTrue(touch.contains("bar.heard -> R.string.subtitle_timing_t_ear_prompt_see"))
        assertTrue(touch.contains("bar.seen -> R.string.subtitle_timing_t_ear_prompt_hear"))
        assertTrue("bind the paused state to the actual player", chrome.contains("paused = state.isPaused"))
        assertTrue("resume only when pressed", chrome.contains("onPlay = subtitleTimingTools.onEarPlay"))
    }

    @Test fun theBarShowsOnlyTheContractCopy() {
        val code = withoutComments(bar)
        assertFalse("no literal viewer text", Regex("""Text\(\s*(text\s*=\s*)?"""").containsMatchIn(code))
        assertFalse(Regex("""contentDescription\s*=\s*"""").containsMatchIn(code))
    }

    private fun body(text: String, signature: String): String {
        val start = text.indexOf(signature)
        assertTrue("$signature is declared", start >= 0)
        val end = text.indexOf("\n}\n", start)
        return text.substring(start, if (end < 0) text.length else end)
    }

    private fun withoutComments(text: String): String =
        text.replace(Regex("""/\*.*?\*/""", RegexOption.DOT_MATCHES_ALL), "").lines()
            .joinToString("\n") { line -> line.substringBefore("//") }

    private fun source(name: String): String {
        val path = "src/main/kotlin/com/vortx/android/player/$name"
        return sequenceOf(File(path), File("app/$path"), File("android/app/$path"))
            .firstOrNull(File::isFile)?.readText() ?: error("$name is unavailable")
    }
}
