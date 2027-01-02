package com.vortx.android.engine

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * An automatic binge pick may lead with the watched release's hash, which only the viewer's debrid service can turn
 * into an instant link. When the binge transport refuses it, the lane plays the next ranked row instead of
 * stranding the viewer at the source list. Only that class refusal moves on, and only a bounded number of times.
 */
class BingeCandidatesTest {
    private val watchedHash = StreamSource("watched#1", "Aggregator", "Show S01E02 1080p WEB-DL", isTorrent = true,
        infoHash = "a".repeat(40), bingeGroup = "aggregator|1080p")
    private val rival = StreamSource("rival", "Other", "Show S01E02 1080p WEB-DL [RD+]", url = "https://debrid.invalid/2")
    private val third = StreamSource("third", "Third", "Show S01E02 1080p WEB-DL", url = "https://cdn.invalid/2")
    private val fourth = StreamSource("fourth", "Fourth", "Show S01E02 1080p WEB-DL", url = "https://cdn.invalid/4")
    private val refused = IllegalStateException("This episode has no matching cached link. Choose a source to continue.")

    @Test fun verifiedDirectFilesPreserveOrderRetryFailuresAndStopAtThree() = runTest {
        val rows = List(5) { rival.copy(id = "next#$it", nativePlaybackToken = "row$it", url = "https://video.invalid/$it") }
        for (success in listOf(1, 2, 3, 4)) {
            val seen = mutableListOf<StreamSource>()
            val pick = BingeCandidates.firstVerified(rows, { row, result -> row.url == result.url }) { row ->
                seen += row
                when {
                    seen.size == success -> Result.success(Playable(requireNotNull(row.url), "Next"))
                    seen.size == 1 -> Result.failure(refused)
                    else -> Result.success(Playable("https://video.invalid/wrong", "Other"))
                }
            }
            assertEquals(rows.take(minOf(success, 3)), seen)
            assertEquals(rows[success - 1].url.takeIf { success <= 3 }, pick?.second?.getOrNull()?.url)
        }
        var tries = 0
        val cancelled = BingeCandidates.firstVerified(rows, { _, _ -> true }) {
            tries++
            Result.failure(CancellationException("expired"))
        }
        assertTrue(cancelled?.second?.exceptionOrNull() is CancellationException)
        assertEquals(1, tries)
    }

    @Test
    fun theOrderIsThePickThenTheNextDistinctRankedRowsBounded() {
        val ranked = listOf(watchedHash.copy(id = "watched#2"), rival, third, fourth)
        assertEquals(listOf("watched#1", "rival", "third"), BingeCandidates.ordered(watchedHash, ranked).map { it.id })
        assertEquals(3, BingeCandidates.LIMIT)
        assertEquals(listOf("watched#1"), BingeCandidates.ordered(watchedHash, emptyList()).map { it.id })
    }

    @Test
    fun aWatchedHashTheDebridServiceCannotServeMovesOnToTheNextRow() = runTest {
        val tried = mutableListOf<String>()
        val pick = BingeCandidates.firstPlayable(listOf(watchedHash, rival, third), instantOnly = true) { source ->
            tried += source.id
            if (source.isTorrent) Result.failure(refused) else Result.success(Playable(source.url!!, source.title))
        }
        assertEquals("rival", pick?.first?.id)
        assertEquals("https://debrid.invalid/2", pick?.second?.getOrNull()?.url)
        assertEquals(listOf("watched#1", "rival"), tried)
    }

    @Test
    fun aWatchedHashTheDebridServiceServesPlaysWithoutTryingAnotherRow() = runTest {
        val tried = mutableListOf<String>()
        val pick = BingeCandidates.firstPlayable(listOf(watchedHash, rival), instantOnly = true) { source ->
            tried += source.id
            Result.success(Playable("https://debrid.invalid/${source.id}", source.title))
        }
        assertEquals("watched#1", pick?.first?.id)
        assertEquals(listOf("watched#1"), tried)
    }

    @Test
    fun aHashThatResolvedToARawSwarmIsReleasedAndSkipped() = runTest {
        var leaseCloses = 0
        val pick = BingeCandidates.firstPlayable(listOf(watchedHash, rival), instantOnly = true) { source ->
            if (source.isTorrent) Result.success(Playable("http://127.0.0.1/swarm", source.title, isTorrent = true,
                playbackLease = AutoCloseable { leaseCloses++ }))
            else Result.success(Playable(source.url!!, source.title))
        }
        assertEquals("rival", pick?.first?.id)
        assertEquals("the refused swarm's lease closes exactly once", 1, leaseCloses)
    }

    @Test
    fun onlyTheClassRefusalMovesOnAndTheLastRefusalReachesTheCaller() = runTest {
        val dead = IllegalStateException("Could not start this source.")
        val tried = mutableListOf<String>()
        val directFailure = BingeCandidates.firstPlayable(listOf(rival, third), instantOnly = true) { source ->
            tried += source.id
            Result.failure(dead)
        }
        assertEquals("a failed link is not a class refusal", "rival", directFailure?.first?.id)
        assertEquals(listOf("rival"), tried)
        val last = BingeCandidates.firstPlayable(listOf(watchedHash), instantOnly = true) { Result.failure(refused) }
        assertEquals(refused, last?.second?.exceptionOrNull())
        val outsideTheBinge = BingeCandidates.firstPlayable(listOf(watchedHash, rival), instantOnly = false) {
            Result.failure(refused)
        }
        assertEquals("a peer series never moves on from its own release", "watched#1", outsideTheBinge?.first?.id)
        assertNull(BingeCandidates.firstPlayable(emptyList(), instantOnly = true) { error("never resolved") })
    }

    @Test
    fun aCancelledResolveStopsTheLane() = runTest {
        val tried = mutableListOf<String>()
        val pick = BingeCandidates.firstPlayable(listOf(watchedHash, rival), instantOnly = true) { source ->
            tried += source.id
            Result.failure(CancellationException("Playback owner changed"))
        }
        assertTrue(pick?.second?.exceptionOrNull() is CancellationException)
        assertEquals(listOf("watched#1"), tried)
    }
}
