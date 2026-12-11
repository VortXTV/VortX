package com.vortx.android.player.subtitles

import java.io.ByteArrayInputStream
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class SubtitleAlignmentFileTest {
    @Test fun sizeCeilingRequiresActualEofAndNeverReturnsAnOversizedPrefix() {
        val exact = ByteArray(SubtitleAlignmentFile.MAX_BYTES) { 1 }
        assertArrayEquals(exact, SubtitleAlignmentFile.readBounded(ByteArrayInputStream(exact)))
        assertNull(SubtitleAlignmentFile.readBounded(ByteArrayInputStream(exact + byteArrayOf(2))))
    }

    @Test fun frozenRawFallbackUsesItsOwnedBytesAndUniqueFile() {
        val directory = Files.createTempDirectory("vortx-subtitle-owned-test").toFile()
        var first: SubtitleAlignmentFile? = null
        var second: SubtitleAlignmentFile? = null
        try {
            val bytes = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n".toByteArray()
            first = SubtitleAlignmentFile.freeze(ByteArrayInputStream(bytes), directory)!!
            second = SubtitleAlignmentFile.freeze(ByteArrayInputStream(bytes), directory)!!
            bytes.fill(0)
            assertNotEquals(first.file, second.file)
            assertArrayEquals(first.bytes, first.file.readBytes())
            assertNotEquals(0, first.bytes[0].toInt())
        } finally {
            first?.file?.delete(); second?.file?.delete(); directory.delete()
        }
    }

    private val srt = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n".toByteArray()
    private val reference = List(40) { SubtitleReferenceQuery.Timing(it * 10_000L, it * 10_000L + 2000) }

    @Test fun theQueryBudgetIsTheAttemptBudget() {
        assertEquals(SubtitleTimingContract.ATTEMPT_BUDGET_S * 1000, SubtitleAlignmentWork.DEFAULT_BUDGET_MS)
    }

    @Test fun budgetExpiryGivesEngineUnavailableAndDiscardsTheLateResult() = runBlocking {
        val release = CountDownLatch(1)
        val late = AtomicBoolean(false)
        val started = System.nanoTime()
        val outcome = SubtitleAlignmentWork.align(srt, reference, budgetMs = 100) { _, _ ->
            // A blocking engine call that cannot be interrupted: it finishes after the budget with a verdict.
            release.await(5, TimeUnit.SECONDS)
            late.set(true)
            ReferenceOutcome.Rejected(SubtitleReferenceFacts(40))
        }
        val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)
        assertEquals(ReferenceOutcome.EngineUnavailable, outcome)
        assertTrue("the budget did not bound the wait: ${elapsedMs}ms", elapsedMs < 2_000)
        assertFalse(late.get())
        release.countDown()
        // The one query lane is released once the stuck call returns; the next query is answered normally.
        val next = SubtitleAlignmentWork.align(srt, reference, budgetMs = 5_000) { _, _ ->
            ReferenceOutcome.Rejected(SubtitleReferenceFacts(40))
        }
        assertTrue(late.get())
        assertEquals(ReferenceOutcome.Rejected(SubtitleReferenceFacts(40)), next)
    }

    @Test fun anOutcomeWithinTheBudgetIsReturnedAndAThrownQueryIsUnavailable() = runBlocking {
        assertEquals(ReferenceOutcome.InvalidInput,
            SubtitleAlignmentWork.align(srt, reference, budgetMs = 5_000) { _, _ -> ReferenceOutcome.InvalidInput })
        assertEquals(ReferenceOutcome.EngineUnavailable,
            SubtitleAlignmentWork.align(srt, reference, budgetMs = 5_000) { _, _ -> error("transport") })
        assertEquals(ReferenceOutcome.EngineUnavailable,
            SubtitleAlignmentWork.align(srt, reference, budgetMs = 0) { _, _ -> ReferenceOutcome.InvalidInput })
    }
}
