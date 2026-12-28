package com.vortx.android.ui.viewmodel

import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import com.vortx.android.sources.SourceRequestFence
import org.junit.Assert.*
import org.junit.Test

class EpisodeResolutionBudgetTest {
    @Test fun freshMissRequiresTheSameRefreshedRequestAndPublication() {
        val fence = SourceRequestFence("owner")
        val first = fence.begin("owner", "next")
        val fresh = requireNotNull(fence.beginRefresh("owner", "next"))
        val receipt = EpisodeSourceSettlement(fresh, settled = true, freshPublication = "fresh")
        assertTrue(receipt.admitsFresh(fresh, "fresh"))
        assertFalse(receipt.admitsFresh(first, "fresh"))
        assertFalse(receipt.admitsFresh(fresh, "initial"))
        assertFalse(receipt.admitsFresh(fresh, null))
        assertFalse(receipt.copy(settled = false).admitsFresh(fresh, "fresh"))
        assertFalse(receipt.copy(freshPublication = null).admitsFresh(fresh, null))
        assertFalse(receipt.admitsFresh(fence.begin("another", "next"), "fresh"))
    }

    @Test fun `cold exception runs only on a current exhausted refresh`() = runBlocking {
        for (advance in listOf(false, true)) for (hit in listOf(1, 2, 3)) {
            var attempts = 0
            var misses = 0
            val result = EpisodeResolutionBudget().collectRanked(advance, { true }, { true }, afterFreshMiss = {
                misses++
                listOf("fallback")
            }) {
                if (++attempts == hit) listOf("strict") else emptyList()
            }
            val expected = when {
                hit == 1 || advance && hit == 2 -> listOf("strict")
                advance -> listOf("fallback")
                else -> emptyList()
            }
            assertEquals(expected, result)
            assertEquals(if (advance && hit == 3) 1 else 0, misses)
        }
        var current = true
        assertNull(EpisodeResolutionBudget().collectRanked<Int>(true, { current }, { true },
            afterFreshMiss = { current = false; listOf(1) }) { emptyList() })
    }

    @Test fun `empty ranked advance gets one re-find within the original budget`() = kotlinx.coroutines.test.runTest {
        val budget = EpisodeResolutionBudget(nowMs = { testScheduler.currentTime })
        var refreshes = 0
        val windows = mutableListOf<Long>()
        val rows = budget.collectRanked(true, { true }, { refreshes++; true }) { remaining ->
            windows += remaining()
            delay(20_000)
            assertEquals(0L, remaining())
            if (refreshes == 1) listOf("eligible") else emptyList()
        }
        assertEquals(listOf("eligible"), rows)
        assertEquals(listOf(20_000L, 20_000L), windows)
        assertEquals(1, refreshes)
        assertEquals(25_000L, budget.remainingMs())
    }

    @Test fun `never re-find a good pick or manual selection or loop a second miss`() = runBlocking {
        for (advance in listOf(false, true)) for (matches in listOf(emptyList(), listOf("accepted"))) {
            var attempts = 0
            var refreshes = 0
            val result = EpisodeResolutionBudget().collectRanked(advance, { true }, { refreshes++; true }) {
                attempts++
                matches
            }
            assertEquals(matches, result)
            assertEquals(if (advance && matches.isEmpty()) 1 else 0, refreshes)
            assertEquals(refreshes + 1, attempts)
        }
    }

    @Test fun `switching viewers cancellation and late results cannot start or commit a refresh`() = runBlocking {
        var current = true
        var calls = 0
        var now = 0L
        val budget = EpisodeResolutionBudget(nowMs = { now })
        assertNull(budget.collectRanked<Int>(true, { current }, { error("stale refresh") }) {
            current = false
            emptyList()
        })
        current = true
        assertNull(budget.collectRanked(true, { current }, { true }) {
            if (++calls == 1) emptyList() else { current = false; listOf(1) }
        })
        val cancelled = launch {
            budget.collectRanked<Int>(true, { true }, { error("cancelled refresh") }) {
                cancel()
                emptyList()
            }
        }
        cancelled.join()
        assertTrue(cancelled.isCancelled)
        assertEquals(emptyList<Int>(), budget.collectRanked<Int>(true, { true }, { error("late refresh") }) {
            now = 62_000
            emptyList()
        })
    }

    @Test fun `candidate and outer timeout discard late successful resource once`() = kotlinx.coroutines.test.runTest {
        for (outer in listOf(false, true)) {
            var closes = 0
            val budget = EpisodeResolutionBudget(nowMs = { testScheduler.currentTime }, outerMs = 20, candidateMs = 10)
            val produce: suspend () -> AutoCloseable = {
                withContext(NonCancellable) { delay(30) }
                AutoCloseable { closes++ }
            }
            val result = if (outer) budget.outer(discard = { it.close() }, block = produce)
                else budget.candidate(discard = { it.close() }, block = produce)
            assertNull(result)
            assertEquals(1, closes)
        }
    }
    @Test fun `empty partial UI is not a network settlement and A B A cannot unlock old target`() = runBlocking {
        val fence = SourceRequestFence("owner")
        val a = fence.begin("owner", "opaque-a")
        val state = MutableStateFlow(EpisodeSourceSettlement(a))
        val wait = async { awaitEpisodeSourceSettlement(state, a) }
        yield(); assertFalse(wait.isCompleted)
        state.value = EpisodeSourceSettlement(fence.begin("owner", "opaque-b"), true)
        yield(); assertFalse(wait.isCompleted)
        state.value = EpisodeSourceSettlement(fence.begin("owner", "opaque-a"), true)
        yield(); assertFalse(wait.isCompleted)
        state.value = EpisodeSourceSettlement(a, true)
        assertSame(a, withTimeout(1000) { wait.await() }.request)
    }
    @Test fun `source and candidate phases share sixty five second monotonic target budget`() {
        var now = 0L; val budget = EpisodeResolutionBudget(nowMs = { now })
        assertEquals(65_000L, budget.remainingMs()); assertEquals(20_000L, budget.sourceRemainingMs())
        now = 19_000; assertEquals(1_000L, budget.sourceRemainingMs()); assertEquals(46_000L, budget.remainingMs())
        now = 21_000; assertEquals(0L, budget.sourceRemainingMs()); assertEquals(44_000L, budget.remainingMs())
        now = 66_000; assertEquals(0L, budget.remainingMs())
    }
    @Test fun `timeout cancels actual source child and candidate cannot restart elapsed outer budget`() = runBlocking {
        val budget = EpisodeResolutionBudget(outerMs = 80, sourceMs = 20, candidateMs = 200)
        var stopped = false
        assertNull(budget.source { try { awaitCancellation() } finally { stopped = true } }); assertTrue(stopped)
        val start = System.nanoTime(); assertNull(budget.candidate { delay(500); true })
        assertTrue((System.nanoTime() - start) / 1_000_000 < 150)
        assertNull(budget.outer { true })
    }
}
