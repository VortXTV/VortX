package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class MovieFocusPolicyTest {
    @Test fun initialFocusAutoScrollAndAlreadyConsumedNavigationAreIgnored() {
        val movement = MovieFocusMovement()
        assertFalse(movement.take(50))
        movement.direction(100)
        assertFalse(movement.take(700))
        movement.direction(730)
        assertTrue(movement.take(780))
        assertFalse(movement.take(781))
        movement.direction(920)
        assertFalse(movement.take(860))
    }

    @Test fun movieInterestHasAnExactTargetAndCannotBorrowRestrictedHistory() {
        val movie = MetaItem("tt1234567", MediaType.MOVIE, "Fixture")
        assertTrue(movie.canFocusMovie())
        for (excluded in listOf(movie.copy(id = "tt0000000"), movie.copy(id = "tmdb:12345"),
            movie.copy(type = MediaType.SERIES), movie.copy(continueWatchingPermit = "remote"),
            movie.copy(progress = 0.1f), movie.copy(resumeSeconds = 12.0), movie.copy(continueWatchingActivityAtMillis = 1L),
            movie.copy(serverTitleOnly = true), movie.copy(inferredEditorialType = true),
            movie.copy(continueWatchingUnavailableMessage = "Unavailable"))) assertFalse(excluded.canFocusMovie())
    }

    @Test fun rapidFocusAndCancellationDuringDwellNeverStartALookup() = runTest {
        var calls = 0
        var active = true
        val rapid = launch { if (settledMovieFocus { active }) calls++ }
        testScheduler.advanceTimeBy(800)
        rapid.cancel()
        val retired = launch { if (settledMovieFocus { active }) calls++ }
        testScheduler.advanceTimeBy(800)
        active = false
        retired.join()
        assertEquals(0, calls)
        active = true
        val started = testScheduler.currentTime
        if (settledMovieFocus { active }) calls++
        assertEquals(1, calls)
        assertTrue(testScheduler.currentTime - started >= 800)
    }

    @Test fun batteryDataSaverAndUnknownMeteredOrCellularNetworksPreventARead() {
        fun eligible(off: Int = -1): Boolean = movieFocusAllowed(enabled = off != 0, foreground = off != 1,
            interactive = off != 2, powerSaver = off == 3, dataSaver = off == 4,
            unmetered = off != 5, localNetwork = off != 6, cellular = off == 7, validated = off != 8)
        assertTrue(eligible())
        repeat(9) { assertFalse("constraint $it", eligible(it)) }
    }
}
