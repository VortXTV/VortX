package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.SourcePreparationAdoption
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.NextEpisodePreloadPolicy
import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Android selects a prepared pick only once every installed add-on's stream leg settles, so an aggregator that
 * answers in 16 to 36 s failed every 15 s preparation attempt and the advance resolved cold. With a remembered
 * (wanted) add-on the attempt takes the Apple bound: 50 s in all, source selection until 10 s before the end,
 * the rest to resolve the pick. Without one the attempt keeps its 15 s. The whole set still settles before any
 * pick; a partial set is never selected.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class WantedAddonPreparationBudgetTest {
    private class SlowPreparation(private val selectionAfterMs: Long, private val resolveMs: Long = 0L) : SourcePreparation {
        override val owner = ContinueWatchingOwner("native", "account", "profile", true, 1)
        private val source = StreamSource("prepared", "Aggregator", "Prepared 1080p", url = "https://fixture.invalid/next")
        override val groups = listOf(StreamGroup("Aggregator", listOf(source)))
        var closes = 0
        private var current = true
        override fun isCurrent() = current
        override fun updates(): Flow<StreamLoadUpdate> = flow {
            emit(StreamLoadUpdate(emptyList(), 0, 2, terminal = false, selectionReady = false))
            delay(selectionAfterMs)
            emit(StreamLoadUpdate(groups, 2, 2, terminal = true))
        }
        override suspend fun resolve(source: StreamSource): Result<Playable> {
            delay(resolveMs)
            return Result.success(Playable("https://fixture.invalid/next", "Prepared"))
        }
        override fun adopt(): SourcePreparationAdoption? = null
        override fun close() { if (current) { current = false; closes++ } }
    }

    @Test
    fun aWantedAddonGetsTheLongerAttemptAndAResolutionReserve() {
        assertEquals(15_000L, NextEpisodePreloadPolicy.attemptTimeoutMs(hasWantedAddon = false))
        assertEquals(50_000L, NextEpisodePreloadPolicy.attemptTimeoutMs(hasWantedAddon = true))
        assertEquals(15_000L, NextEpisodePreloadPolicy.selectionWindowMs(15_000L))
        assertEquals(40_000L, NextEpisodePreloadPolicy.selectionWindowMs(50_000L))
    }

    @Test
    fun aColdAdvanceWaitsForTheWantedAddonAtMostTwentyFiveSecondsAndKeepsThirtyFiveToStart() {
        var now = 0L
        val budget = EpisodeResolutionBudget(nowMs = { now }, sourceMs = EpisodeResolutionBudget.WANTED_ADDON_SOURCE_MS)
        assertEquals(25_000L, budget.sourceRemainingMs())
        now = 25_000L
        assertEquals("the wanted add-on wait is over", 0L, budget.sourceRemainingMs())
        assertTrue("at least 35 s of the 65 s stay for resolving and starting", budget.remainingMs() >= 35_000L)
        assertEquals("the outer bound is unchanged", 65_000L, EpisodeResolutionBudget.OUTER_MS)
        assertEquals("the candidate bound is unchanged", 35_000L, EpisodeResolutionBudget.CANDIDATE_MS)
        // Background preparation keeps its longer wanted-add-on window and attempt timeout.
        assertEquals(50_000L, NextEpisodePreloadPolicy.attemptTimeoutMs(hasWantedAddon = true))
        assertEquals(40_000L, NextEpisodePreloadPolicy.selectionWindowMs(50_000L))
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val cold = vm.substringAfter("private fun episodeBudget(): EpisodeResolutionBudget =").substringBefore("private fun ")
        assertTrue(cold.contains("EpisodeResolutionBudget(sourceMs = EpisodeResolutionBudget.WANTED_ADDON_SOURCE_MS)"))
        assertFalse("the foreground wait never borrows the background window", cold.contains("selectionWindowMs"))
    }

    @Test
    fun theAttemptDeadlineFollowsTheAdmittedBudget() {
        val target = NextEpisodePreloadPolicy.Target("episode-2", 1L)
        val plain = requireNotNull(NextEpisodePreloadPolicy().evaluate(target, 200_000L, 400_000L, nowMs = 1_000L))
        assertEquals(16_000L, plain.deadlineMs)
        val wanted = NextEpisodePreloadPolicy()
        val attempt = requireNotNull(wanted.evaluate(target, 200_000L, 400_000L, nowMs = 1_000L, attemptTimeoutMs = 50_000L))
        assertEquals(51_000L, attempt.deadlineMs)
        assertNull("no second attempt while the long one runs", wanted.evaluate(target, 210_000L, 400_000L, nowMs = 50_999L,
            attemptTimeoutMs = 50_000L))
    }

    @Test
    fun anAggregatorAnsweringAtThirtySixSecondsIsPreparedInsideTheWantedWindow() = runTest {
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { testScheduler.currentTime })
        val slow = SlowPreparation(selectionAfterMs = 36_000L, resolveMs = 9_000L)
        var prepared: Boolean? = null
        launch {
            prepared = slot.prepare(slot.begin(1), "episode-2", slow, { it.first().streams.first() },
                timeoutMs = 50_000L, selectionTimeoutMs = 40_000L)
        }
        runCurrent(); advanceTimeBy(45_001L); runCurrent()
        assertEquals(true, prepared)
        assertTrue(slot.hasReady("episode-2"))
    }

    @Test
    fun theSameAggregatorFailsTheUnchangedFifteenSecondAttempt() = runTest {
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { testScheduler.currentTime })
        val slow = SlowPreparation(selectionAfterMs = 20_000L)
        var prepared: Boolean? = null
        launch { prepared = slot.prepare(slot.begin(1), "episode-2", slow, { it.first().streams.first() }) }
        runCurrent(); advanceTimeBy(15_001L); runCurrent()
        assertEquals(false, prepared)
        assertEquals(1, slow.closes)
    }

    @Test
    fun selectionStopsAtTheWindowSoTheReserveStaysForResolution() = runTest {
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { testScheduler.currentTime })
        val late = SlowPreparation(selectionAfterMs = 41_000L)
        var prepared: Boolean? = null
        launch {
            prepared = slot.prepare(slot.begin(1), "episode-2", late, { it.first().streams.first() },
                timeoutMs = 50_000L, selectionTimeoutMs = 40_000L)
        }
        runCurrent(); advanceTimeBy(40_001L); runCurrent()
        assertEquals(false, prepared)
        assertFalse(slot.hasReady("episode-2"))
        assertEquals(1, late.closes)
    }

    @Test
    fun bothShellsAdmitTheViewModelBudgetAndPreparationLogsTheWantedAddonRedacted() {
        val vm = source("ui/viewmodel/DetailViewModel.kt")
        val warm = vm.substringAfter("suspend fun warmNextEpisode(").substringBefore("fun playNextEpisode()")
        assertTrue(warm.contains("timeoutMs = attemptTimeoutMs"))
        assertTrue(warm.contains("selectionTimeoutMs = NextEpisodePreloadPolicy.selectionWindowMs(attemptTimeoutMs)"))
        assertTrue(warm.contains("\"episode sources wanted target="))
        assertTrue(warm.contains("DiagnosticRedaction.identityToken(target.id)"))
        assertTrue(warm.contains("DiagnosticRedaction.identityToken(wanted)"))
        assertTrue(vm.contains("fun nextEpisodePreparationTimeoutMs(): Long"))
        for (shell in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val app = source(shell)
            val tick = app.substringAfter("onWarmNext = onWarmNext@").substringBefore("onBack =")
            assertTrue(shell, tick.contains("attemptTimeoutMs = vm.nextEpisodePreparationTimeoutMs()"))
            assertTrue(shell, tick.contains("timeoutMs = (attempt.deadlineMs - "))
        }
    }

    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Missing $relative")
    }
}
