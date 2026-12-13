package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.SourcePreparationAdoption
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.warm.TransportReceipt
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The prefetch arm reads the prepared next episode without claiming it, and only once that value can no longer
 * change before the advance: its probe has finished and it stays claimable past the end of the file.
 */
class PreparedEpisodePrefetchPeekTest {
    private class Preparation : SourcePreparation {
        override val owner = ContinueWatchingOwner("native", "account", "profile", true, 1)
        val source = StreamSource("source", "Fixture", "Prepared", url = "https://addon.example/resolve/e2")
        override val groups = listOf(StreamGroup("Fixture", listOf(source)))
        override fun isCurrent() = true
        override fun updates(): Flow<StreamLoadUpdate> = flow { emit(StreamLoadUpdate(groups, 1, 1, terminal = true)) }
        override suspend fun resolve(source: StreamSource): Result<Playable> =
            Result.success(Playable("https://addon.example/resolve/e2", "Prepared", startPositionMs = 999,
                playbackLease = AutoCloseable { }))
        override fun adopt(): SourcePreparationAdoption? = null
        override fun close() = Unit
    }

    private val final = "https://cdn.example/media/e2.mkv?token=secret"
    private val redirected = TransportReceipt(206, listOf(TransportReceipt.Hop(302, "addon.example", "cdn.example")),
        final, "video/x-matroska", 4_000L, ttfbMs = 40, totalMs = 120, byteCount = 1_024, outcome = "ok")

    @Test fun `a ready value without a probe peeks without being claimed`() = runBlocking {
        var now = 1_000L
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { now }, freshnessMs = 120_000L)
        assertNull(slot.peekSettled("e2", holdMs = 0L))
        assertTrue(slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() }))
        val peek = slot.peekSettled("e2", holdMs = 60_000L)
        assertNotNull(peek)
        assertEquals("https://addon.example/resolve/e2", peek?.playable?.url)
        assertNull(peek?.transport)
        assertNull(slot.peekSettled("e3", holdMs = 0L))
        assertNotNull("a peek never claims", slot.claim("e2"))
        assertNull("a claimed value no longer peeks", slot.peekSettled("e2", holdMs = 0L))
        Unit
    }

    @Test fun `a value that would expire before the advance does not peek`() = runBlocking {
        var now = 1_000L
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { now }, freshnessMs = 120_000L)
        assertTrue(slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() }))
        now += 30_000L
        assertNotNull(slot.peekSettled("e2", holdMs = 89_999L))
        assertNull(slot.peekSettled("e2", holdMs = 90_000L))
        assertNotNull("the value itself stays ready", slot.claim("e2"))
        Unit
    }

    @Test fun `a value whose probe is still running does not peek, then peeks with its capture`() = runBlocking {
        val probing = CountDownLatch(1)
        val release = CountDownLatch(1)
        val slot = PreparedEpisodeSlot<Long>({ true }, transportUserAgent = { "VortX-Probe" },
            probeTransport = { _, _ -> probing.countDown(); release.await(5, TimeUnit.SECONDS); redirected })
        val prepared = async(Dispatchers.Default) {
            slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() })
        }
        assertTrue(probing.await(5, TimeUnit.SECONDS))
        assertTrue("the value is ready while its probe runs", slot.hasReady("e2"))
        assertNull("but the final URL can still change", slot.peekSettled("e2", holdMs = 0L))
        release.countDown()
        assertTrue(prepared.await())
        assertEquals(final, slot.peekSettled("e2", holdMs = 0L)?.transport?.url)
    }

    @Test fun `the view model peeks the admitted value as the advance would open it, with no lease`() {
        val model = File("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt").readText()
        val peek = model.substringAfter("fun preparedNextForPrefetch(episodeId: String, holdMs: Long): Playable?")
            .substringBefore("\n    }\n")
        assertTrue(peek.contains("preparedEpisodeSlot.peekSettled(episodeId, holdMs)"))
        assertTrue(peek.contains("admitsPreparedEpisode("))
        assertTrue(peek.contains("PreparedTransportPolicy.adoptedUrl("))
        assertTrue(peek.contains("playbackLease = null"))
        assertTrue("the arm record ages an adopted final URL from its capture time",
            peek.contains("transportResolvedAtMs = peek.transport?.resolvedAtMs?.takeIf { adopted != null }"))
        val claim = model.substringAfter("private fun preparedEpisodeResolution(").substringBefore("val previousEpisode")
        assertTrue("the claim and the peek share one admission", claim.contains("admitsPreparedEpisode("))
    }
}
