package com.vortx.android.player.mpv

import com.vortx.android.player.PlayerExternalSubtitleSelectionResult
import com.vortx.android.player.SubtitleSelectionAuthority
import com.vortx.android.player.SubtitleTimingVerdict
import com.vortx.android.player.mpv.seam.MpvReferenceSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The libmpv outcome gate (design 5.5, lane 0 local gate): every automatic attempt hands exactly one report to
 * its sink when it ends. A replaced or cancelled attempt reports nothing (null, which the player drops); a
 * still-current attempt always reports a verdict, and any thrown error from the reference transport reads as
 * "could not check" (engine unavailable), so the timing page never waits in Checking for an attempt that ended.
 * The paths after the reference read need the seam module's native session; their mapping is pinned by
 * MpvSubtitleRetirementGateTest and PlayerSubtitleTimingSeamTest.
 */
class MpvAutomaticSubtitleAlignmentOutcomeTest {
    private val cleanup = CoroutineScope(Job() + Dispatchers.IO)
    private val srt = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n".toByteArray()
    private val reports = mutableListOf<SubtitleTimingVerdict?>()

    @After fun tearDown() = cleanup.cancel()

    private fun begin(alignment: MpvAutomaticSubtitleAlignment): MpvAutomaticSubtitleAlignment.Attempt {
        val selections = SubtitleSelectionAuthority()
        selections.beginSource(1L)
        val (attempt, closePrevious) = alignment.begin(requireNotNull(selections.beginChoice()))
        closePrevious()
        return attempt
    }

    private suspend fun align(
        alignment: MpvAutomaticSubtitleAlignment,
        attempt: MpvAutomaticSubtitleAlignment.Attempt,
        current: () -> Boolean = { true },
        openOriginal: () -> MpvReferenceSession?,
    ): PlayerExternalSubtitleSelectionResult = alignment.alignMounted(attempt, srt, "en", selectedNativeId = 2,
        cleanupScope = cleanup, current = current, openOriginal = openOriginal, report = { reports += it })

    @Test
    fun `no reference to read reports no reference once`() = runBlocking {
        val alignment = MpvAutomaticSubtitleAlignment()
        val result = align(alignment, begin(alignment)) { null }
        assertEquals(PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT, result)
        assertEquals(listOf<SubtitleTimingVerdict?>(SubtitleTimingVerdict.NoReference), reports)
    }

    @Test
    fun `a replaced attempt reports nothing and never opens the reference`() = runBlocking {
        val alignment = MpvAutomaticSubtitleAlignment()
        val replaced = begin(alignment)
        begin(alignment)
        val unopened: () -> MpvReferenceSession? = { throw AssertionError("a replaced attempt must not open the reference") }
        assertEquals(PlayerExternalSubtitleSelectionResult.SUPERSEDED, align(alignment, replaced, openOriginal = unopened))
        val stale = MpvAutomaticSubtitleAlignment()
        assertEquals(PlayerExternalSubtitleSelectionResult.SUPERSEDED,
            align(stale, begin(stale), current = { false }, openOriginal = unopened))
        assertEquals(listOf<SubtitleTimingVerdict?>(null, null), reports)
    }

    @Test
    fun `a cancelled attempt reports nothing`() = runBlocking {
        val alignment = MpvAutomaticSubtitleAlignment()
        val attempt = begin(alignment)
        var failure: Throwable? = null
        launch {
            coroutineContext.job.cancel()
            failure = runCatching { align(alignment, attempt) { null } }.exceptionOrNull()
        }.join()
        assertTrue("cancellation is not turned into a verdict: $failure", failure is CancellationException)
        assertEquals(listOf<SubtitleTimingVerdict?>(null), reports)
    }

    @Test
    fun `a thrown reference transport error reports could not check once and is not swallowed`() = runBlocking {
        val alignment = MpvAutomaticSubtitleAlignment()
        val broken: () -> MpvReferenceSession? = { throw IllegalStateException("native capture failed") }
        val failure = runCatching { align(alignment, begin(alignment), openOriginal = broken) }.exceptionOrNull()
        assertTrue("the error still reaches the player: $failure", failure is IllegalStateException)
        assertEquals(listOf<SubtitleTimingVerdict?>(SubtitleTimingVerdict.EngineUnavailable), reports)
        // The same error after a newer choice replaced the attempt reports nothing.
        reports.clear()
        var live = true
        val replacedMidway: () -> MpvReferenceSession? = { live = false; throw IllegalStateException("late") }
        val late = MpvAutomaticSubtitleAlignment()
        assertTrue(runCatching { align(late, begin(late), current = { live }, openOriginal = replacedMidway) }
            .exceptionOrNull() is IllegalStateException)
        assertEquals(listOf<SubtitleTimingVerdict?>(null), reports)
    }
}
