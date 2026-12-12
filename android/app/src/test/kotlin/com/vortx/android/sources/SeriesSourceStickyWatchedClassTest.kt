package com.vortx.android.sources

import com.vortx.android.sources.SeriesSourceSticky.WatchedClass
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The watched source class behind the binge source-class rule: stored beside the series' remembered pick in the
 * Apple JSON shape (`watchedClass`: `instant` / `peerToPeer`), preserved by a later explicit pick, and moved by an
 * automatic pick only toward instant, so one forced torrent episode never teaches the binge to leave instant rows.
 */
class SeriesSourceStickyWatchedClassTest {
    private class MemoryPersistence : SeriesSourceStickyPersistence {
        val values = mutableMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String): Boolean { values[key] = value; return true }
        override fun contains(key: String): Boolean = key in values
    }

    @Test
    fun onlyAPeerServedFileIsPeerToPeer() {
        assertEquals(WatchedClass.PEER_TO_PEER, SeriesSourceSticky.watchedClass(servedPeerToPeer = true))
        assertEquals(WatchedClass.INSTANT, SeriesSourceSticky.watchedClass(servedPeerToPeer = false))
    }

    @Test
    fun automaticPicksMoveTheClassOnlyTowardInstant() {
        assertFalse(SeriesSourceSticky.shouldRecordWatchedClass(WatchedClass.INSTANT, WatchedClass.INSTANT, explicit = true))
        assertFalse("one forced torrent episode keeps an instant series instant",
            SeriesSourceSticky.shouldRecordWatchedClass(WatchedClass.PEER_TO_PEER, WatchedClass.INSTANT, explicit = false))
        assertTrue(SeriesSourceSticky.shouldRecordWatchedClass(WatchedClass.PEER_TO_PEER, WatchedClass.INSTANT, explicit = true))
        assertTrue(SeriesSourceSticky.shouldRecordWatchedClass(WatchedClass.INSTANT, WatchedClass.PEER_TO_PEER, explicit = false))
        assertTrue(SeriesSourceSticky.shouldRecordWatchedClass(WatchedClass.PEER_TO_PEER, null, explicit = false))
    }

    @Test
    fun theClassRoundTripsInTheAppleShapeAndOlderRecordsHaveNone() {
        val choices = mapOf(
            "show-a" to SeriesSourceSticky.Choice("A", "a|1080p", 1.0, 1080, WatchedClass.INSTANT),
            "show-b" to SeriesSourceSticky.Choice("B", null, 2.0, null, WatchedClass.PEER_TO_PEER),
        )
        val encoded = SeriesSourceSticky.encode(choices)
        assertEquals("instant", JSONObject(encoded).getJSONObject("show-a").getString("watchedClass"))
        assertEquals("peerToPeer", JSONObject(encoded).getJSONObject("show-b").getString("watchedClass"))
        assertEquals(choices, SeriesSourceSticky.decode(encoded))
        assertNull(SeriesSourceSticky.decode("""{"show":{"addon":"A","ts":3.0}}""").getValue("show").watchedClass)
    }

    @Test
    fun anExplicitPickKeepsTheRecordedClassAndAnAutomaticTorrentCannotDowngradeIt() {
        val sticky = SeriesSourceSticky(MemoryPersistence(), activeProfileId = { "profile" }, nowMs = { 1_000L })
        val token = requireNotNull(sticky.capture("show"))
        assertTrue(sticky.recordWatchedClass(token, WatchedClass.INSTANT, explicit = false))
        assertTrue(sticky.preference("show")?.keepsInstantSource == true)

        assertTrue(sticky.record(token, "Aggregator", "aggregator|1080p", 1080))
        assertEquals(WatchedClass.INSTANT, sticky.preference("show")?.watchedClass)
        assertEquals("Aggregator", sticky.preference("show")?.addon)

        assertFalse(sticky.recordWatchedClass(token, WatchedClass.PEER_TO_PEER, explicit = false))
        assertTrue(sticky.preference("show")?.keepsInstantSource == true)
        assertEquals("the class write keeps the pick", 1080, sticky.preference("show")?.resolution)

        assertTrue(sticky.recordWatchedClass(token, WatchedClass.PEER_TO_PEER, explicit = true))
        assertFalse(sticky.preference("show")?.keepsInstantSource == true)
        assertEquals("Aggregator", sticky.preference("show")?.addon)
    }

    @Test
    fun decodedFloorIsCanonicalAndCannotReplaceANewerChoice() {
        assertEquals(1080, SeriesSourceSticky.decodedTier(1078))
        assertEquals(4000, SeriesSourceSticky.decodedTier(2160))
        assertEquals(480, SeriesSourceSticky.decodedTier(480))
        assertNull(SeriesSourceSticky.decodedTier(0))
        val store = SeriesSourceSticky(MemoryPersistence(), activeProfileId = { "profile" })
        val token = requireNotNull(store.capture("series"))
        assertTrue(store.record(token, "A", "release", 720))
        val first = requireNotNull(store.preference("series"))
        assertTrue(store.recordDecodedResolution(token, first, 1080))
        val measured = requireNotNull(store.preference("series"))
        assertEquals(1080, measured.resolution)
        assertTrue(store.record(token, "B", "new release", 720))
        assertFalse(store.recordDecodedResolution(token, measured, 4000))
        assertEquals("B", store.preference("series")?.addon)
        assertEquals(720, store.preference("series")?.resolution)
        store.onProfileChanged()
        assertFalse(store.recordDecodedResolution(token, requireNotNull(store.preference("series")), 4000))
    }

    @Test
    fun aClassWriteFromAnotherProfileSessionIsRejected() {
        var profile = "profile-a"
        val sticky = SeriesSourceSticky(MemoryPersistence(), activeProfileId = { profile })
        val stale = requireNotNull(sticky.capture("show"))
        profile = "profile-b"
        sticky.onProfileChanged()
        assertFalse(sticky.recordWatchedClass(stale, WatchedClass.INSTANT, explicit = true))
        assertNull(sticky.preference("show"))
    }
}
