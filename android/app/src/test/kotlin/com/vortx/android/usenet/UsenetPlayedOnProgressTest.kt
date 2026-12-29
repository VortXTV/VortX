package com.vortx.android.usenet

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A usenet release is remembered as played fine only after it really played. The player's close flushes one
 * last progress point (force = true) even for a source that never showed a frame, so that flush must neither
 * mark the release played nor overwrite a dead verdict. Only the progress path, after real progress, records.
 */
class UsenetPlayedOnProgressTest {
    private fun read(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first { it.isFile }
            .readText()

    private fun body(source: String, start: String): String {
        val at = source.indexOf(start)
        assertTrue("missing marker: $start", at >= 0)
        val open = source.indexOf('{', at)
        var depth = 0
        for (index in open until source.length) {
            when (source[index]) {
                '{' -> depth++
                '}' -> if (--depth == 0) return source.substring(open, index + 1)
            }
        }
        throw AssertionError("unbalanced body: $start")
    }

    private class Saved : UsenetReleaseMemory.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
        var forgetOwed: String? = null
        override fun readForgetOwed(): String? = forgetOwed
        override fun writeForgetOwed(token: String?) { forgetOwed = token }
        var bookOwner: String? = null
        override fun readBookOwner(): String? = bookOwner
        override fun writeBookOwner(owner: String) { bookOwner = owner }
    }

    private val dead = listOf("https://indexer.example.invalid/api?t=get&id=dead&apikey=KEY")
    private val other = listOf("https://indexer.example.invalid/api?t=get&id=other&apikey=KEY")

    /** What the view model does with each player progress point: remember the release once it proves it played. */
    private fun report(latch: UsenetPlayedLatch<List<String>>, memory: UsenetReleaseMemory, source: List<String>, positionMs: Long) {
        if (latch.progress(source, positionMs)) memory.recordPlayed(source, null)
    }

    @Test
    fun aCloseWithNoRealProgressKeepsADeadVerdict() {
        val memory = UsenetReleaseMemory(Saved()) { 1_800_000_000_000L }
        memory.recordDead(dead, null)
        val latch = UsenetPlayedLatch<List<String>>()
        // A resumed source that never showed a frame: the only point is the close flush at the start position.
        report(latch, memory, dead, 600_000L)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(dead))
        // The flush can repeat the same point; still no progress.
        report(latch, memory, dead, 600_000L)
        report(latch, memory, dead, 600_000L + UsenetPlayedLatch.ADVANCE_MS - 1)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(dead))
    }

    @Test
    fun realProgressRemembersTheReleaseOncePerSource() {
        val latch = UsenetPlayedLatch<List<String>>()
        assertFalse(latch.progress(other, 0L))
        assertTrue(latch.progress(other, 5_000L))
        assertFalse("a source is remembered once", latch.progress(other, 10_000L))
        // A failover to another source starts again from its own first point.
        assertFalse(latch.progress(dead, 30_000L))
        assertTrue(latch.progress(dead, 35_000L))
        val memory = UsenetReleaseMemory(Saved()) { 1_800_000_000_000L }
        val fresh = UsenetPlayedLatch<List<String>>()
        report(fresh, memory, other, 0L)
        assertNull(memory.verdict(other))
        report(fresh, memory, other, 5_000L)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(other))
    }

    @Test
    fun resolutionAloneCannotRememberAReleaseBeforeThePlayerPresentsIt() {
        val path = "src/main/kotlin/com/vortx/android/"
        val model = read(path + "ui/viewmodel/DetailViewModel.kt")
        val confirming = body(model, "fun confirmPresentedSource(")
        val outside = model.replace(confirming, "")
        assertFalse(outside.contains("lastStreamStore.saveReady("))
        assertFalse(outside.contains("sourceSticky.record("))
        assertTrue(confirming.contains("presentation.confirms(video, progressOwner)"))
        assertTrue(confirming.contains("lastStreamStore.saveReady("))
        // A missing publication is different from a confirmed empty list.
        assertTrue(confirming.contains("currentGroups(presentation.request)?.let"))
        assertFalse(confirming.contains("currentGroups(presentation.request).orEmpty()"))
        assertTrue(confirming.contains("sourceSticky.record("))
        assertTrue(confirming.contains("rememberWatchedClass("))
        for (file in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val shell = read(path + file)
            assertTrue(shell.contains("onSourcePresented ="))
            assertTrue(shell.contains("confirmPresentedSource("))
        }
    }

    @Test
    fun theCloseFlushNeverRemembersAReleaseAsPlayed() {
        val model = read("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val flush = body(model, "fun recordLastStreamProgress(")
        assertTrue("the last stream save records no release verdict", !flush.contains("UsenetReleaseMemory") && !flush.contains("Played"))

        val app = read("src/main/kotlin/com/vortx/android/ui/VortXApp.kt")
        val close = app.substringAfter("DisposableEffect(historyIdentity, advanceVm) {").substringBefore("\n            }")
        assertTrue("the close flush saves the last stream only", close.contains("recordLastStreamProgress(lastProgress.snapshot, force = true)"))
        assertTrue("the close flush never reaches the played path", !close.contains("recordPlaybackProgress("))
        val progress = app.substringAfter("onProgress = { point ->").substringBefore("\n                    },")
        assertTrue("player progress goes through the played path", progress.contains("advanceVm?.recordPlaybackProgress(point)"))
    }
}
