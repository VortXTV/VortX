package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.SourcePreparationAdoption
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.NextEpisodePreloadPolicy.Retained
import com.vortx.android.player.warm.TransportReceipt
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The prepared next episode keeps for thirty minutes, and a re-warm only ever re-sends the warm the value already
 * got when it became ready: the same torrent through the streaming server, or the same probe of a link that is not
 * a debrid link. A re-warm never resolves again.
 */
class PreparedEpisodeSlotRewarmTest {
    private class Preparation(
        val source: StreamSource = StreamSource("source", "Fixture", "Prepared 1080p", url = DIRECT),
        private val playable: Playable = Playable(source.url ?: DIRECT, "Prepared"),
    ) : SourcePreparation {
        var resolves = 0
        override val owner = ContinueWatchingOwner("native", "account", "profile", true, 1)
        override val groups = listOf(StreamGroup("Fixture", listOf(source)))
        override fun isCurrent() = true
        override fun updates(): Flow<StreamLoadUpdate> = flow { emit(StreamLoadUpdate(groups, 1, 1, terminal = true)) }
        override suspend fun resolve(source: StreamSource): Result<Playable> {
            resolves += 1
            return Result.success(playable)
        }
        override fun adopt(): SourcePreparationAdoption? = null
        override fun close() = Unit
    }

    private fun receipt(status: Int?, final: String = "https://cdn.example/media/e2.mkv?token=one") =
        TransportReceipt(status, listOf(TransportReceipt.Hop(302, "media.example", "cdn.example")), final,
            "video/x-matroska", 4_000L, ttfbMs = 40, totalMs = 120, byteCount = 1_024, outcome = "ok")

    private class Probes(vararg answers: TransportReceipt) {
        private val queue = ArrayDeque(answers.toList())
        var calls = 0
        fun next(): TransportReceipt {
            calls += 1
            return if (queue.size > 1) queue.removeFirst() else queue.first()
        }
    }

    private fun slot(probes: Probes, userAgent: String? = "VortX-Probe", nowMs: () -> Long = { 1_000L },
                     warmTorrent: suspend (Playable) -> Boolean = { true }) =
        PreparedEpisodeSlot<Long>({ true }, nowMs = nowMs, warmTorrent = warmTorrent,
            transportUserAgent = { userAgent }, probeTransport = { _, _ -> probes.next() })

    @Test fun `the default freshness keeps a prepared value for thirty minutes`() = runBlocking {
        var now = 1_000L
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { now })
        assertTrue(slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() }))
        now += 30L * 60_000L - 1L
        assertTrue(slot.hasReady("e2"))
        now += 1L
        assertFalse("thirty minutes is the limit", slot.hasReady("e2"))
    }

    @Test fun `only a value that already got a warm can be warmed again, and never a debrid link`() = runBlocking {
        suspend fun kindOf(preparation: Preparation, userAgent: String? = "VortX-Probe",
                           probe: TransportReceipt = receipt(206)): Retained {
            val slot = slot(Probes(probe), userAgent)
            assertTrue(slot.prepare(slot.begin(1), "e2", preparation, { it.first().streams.first() }))
            return slot.retained("e2")
        }
        assertEquals(Retained.TRANSPORT, kindOf(Preparation()))
        assertEquals("no engine probes, so nothing was warmed", Retained.NONE, kindOf(Preparation(), userAgent = null))
        assertEquals(Retained.NONE, kindOf(Preparation(StreamSource("rd", "Torrent add-on", "1080p",
            url = "https://addon.example/resolve/realdebrid/key/abc/1/e2.mkv"))))
        assertEquals(Retained.NONE, kindOf(Preparation(StreamSource("tag", "Torrent add-on", "[RD+] 1080p",
            url = "https://addon.example/play/abc"))))
        assertEquals("a resolved hash went through a debrid account", Retained.NONE,
            kindOf(Preparation(StreamSource("hash", "Torrent add-on", "1080p", isTorrent = true, infoHash = "a".repeat(40)),
                Playable("https://media.example/d/abc/e2.mkv", "Prepared"))))
        assertEquals("the link lands on a debrid host", Retained.NONE,
            kindOf(Preparation(), probe = receipt(206, final = "https://cdn7.download.real-debrid.com/d/e2.mkv")))
        assertEquals(Retained.RAW_TORRENT, kindOf(Preparation(StreamSource("p2p", "Torrent add-on", "1080p",
            isTorrent = true, infoHash = "b".repeat(40)),
            Playable("http://127.0.0.1:11470/${"b".repeat(40)}/0", "Prepared", viaStreamingServer = true, isTorrent = true))))
        assertEquals("another episode", Retained.NONE, slot(Probes(receipt(206))).retained("e2"))
    }

    @Test fun `a re-warm probes the same value again and replaces its final link without resolving`() = runBlocking {
        val probes = Probes(receipt(206), receipt(206, final = "https://cdn.example/media/e2.mkv?token=two"))
        var now = 1_000L
        val slot = slot(probes, nowMs = { now })
        val preparation = Preparation()
        assertTrue(slot.prepare(slot.begin(1), "e2", preparation, { it.first().streams.first() }))
        assertEquals("https://cdn.example/media/e2.mkv?token=one", slot.peekSettled("e2", 0L)?.transport?.url)
        now += 600_000L
        assertTrue(slot.rewarm("e2"))
        assertEquals(2, probes.calls)
        assertEquals(1, preparation.resolves)
        val transport = slot.peekSettled("e2", 0L)?.transport
        assertEquals("https://cdn.example/media/e2.mkv?token=two", transport?.url)
        assertEquals("the new link is aged from its own capture", now, transport?.resolvedAtMs)
    }

    @Test fun `only a gone link drops the value, a busy or refused answer keeps it`() = runBlocking {
        for ((status, kept) in listOf(404 to false, 410 to false, 403 to true, 429 to true, 503 to true, null to true,
            200 to true)) {
            val slot = slot(Probes(receipt(206), receipt(status)))
            assertTrue(slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() }))
            assertEquals("status $status", kept, slot.rewarm("e2"))
            assertEquals("status $status", kept, slot.hasReady("e2"))
        }
    }

    @Test fun `a re-warm keeps the value unsettled for the prefetch arm while it probes`() = runBlocking {
        val probing = CountDownLatch(1)
        val release = CountDownLatch(1)
        var calls = 0
        val slot = PreparedEpisodeSlot<Long>({ true }, transportUserAgent = { "VortX-Probe" },
            probeTransport = { _, _ ->
                calls += 1
                if (calls > 1) { probing.countDown(); release.await(5, TimeUnit.SECONDS) }
                receipt(206, final = "https://cdn.example/media/e2.mkv?token=$calls")
            })
        assertTrue(slot.prepare(slot.begin(1), "e2", Preparation(), { it.first().streams.first() }))
        val rewarm = async(Dispatchers.Default) { slot.rewarm("e2") }
        assertTrue(probing.await(5, TimeUnit.SECONDS))
        assertTrue("the value stays ready", slot.hasReady("e2"))
        assertNull("but its final link can still change", slot.peekSettled("e2", 0L))
        release.countDown()
        assertTrue(rewarm.await())
        assertEquals("https://cdn.example/media/e2.mkv?token=2", slot.peekSettled("e2", 0L)?.transport?.url)
    }

    @Test fun `a raw torrent is warmed again through the streaming server and never resolved again`() = runBlocking {
        var warms = 0
        val hash = "c".repeat(40)
        val preparation = Preparation(StreamSource("p2p", "Torrent add-on", "1080p", isTorrent = true, infoHash = hash),
            Playable("http://127.0.0.1:11470/$hash/0", "Prepared", viaStreamingServer = true, isTorrent = true))
        val probes = Probes(receipt(206))
        val slot = slot(probes, warmTorrent = { warms += 1; true })
        assertTrue(slot.prepare(slot.begin(1), "e2", preparation, { it.first().streams.first() }))
        assertTrue(slot.rewarm("e2"))
        assertEquals(2, warms)
        assertEquals(1, preparation.resolves)
        assertEquals("a torrent is never probed", 0, probes.calls)
        // A failed local warm proves nothing about the torrent: the value stays.
        val failing = slot(Probes(receipt(206)), warmTorrent = { warms += 1; warms < 4 })
        assertTrue(failing.prepare(failing.begin(1), "e2", preparation, { it.first().streams.first() }))
        assertTrue(failing.rewarm("e2"))
        assertTrue(failing.hasReady("e2"))
    }

    @Test fun `a debrid value is never warmed again`() = runBlocking {
        val probes = Probes(receipt(206))
        val slot = slot(probes)
        val preparation = Preparation(StreamSource("rd", "Torrent add-on", "1080p",
            url = "https://addon.example/resolve/torbox/key/abc/1/e2.mkv"))
        assertTrue(slot.prepare(slot.begin(1), "e2", preparation, { it.first().streams.first() }))
        assertTrue(slot.rewarm("e2"))
        assertEquals("only the preparation's own probe", 1, probes.calls)
        assertFalse("nothing for an episode it does not hold", slot.rewarm("e3"))
    }

    private companion object {
        const val DIRECT = "https://media.example/play/e2"
    }
}
