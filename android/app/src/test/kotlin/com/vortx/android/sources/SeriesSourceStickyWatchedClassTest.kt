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
    fun anAutomaticContinuationKeepsTheWatchedFloorWhateverTheFallbackLabelSays() {
        val watched = SeriesSourceSticky.Preference("Y", "y|1080p", 1080, WatchedClass.INSTANT)
        assertEquals("a fallback's label cannot raise the floor before its picture is measured", 1080,
            floor(live = watched, addon = "Z", group = "z|2160p", label = 4000, continuation = true))
        assertEquals("an unlabelled fallback cannot drop the floor", 1080,
            floor(live = watched, addon = "Z", group = null, label = null, continuation = true))
        assertEquals(1080, floor(live = watched, addon = "Y", group = "y|1080p", label = 4000, continuation = true))
        assertEquals("a continuation with no measured floor takes its label", 720,
            floor(live = watched.copy(resolution = null), addon = "Z", group = null, label = 720, continuation = true))
    }

    @Test
    fun aStaleStoredPickNeverSteersTheAnchoredFloor() {
        val stale = SeriesSourceSticky.Preference("X", "x|2160p", 4000, WatchedClass.INSTANT)
        assertEquals("a fresh automatic start on another release takes its own label", 1080,
            floor(live = null, remembered = stale, addon = "Y", group = "y|1080p", label = 1080, continuation = false))
        assertEquals("the same release keeps its remembered floor", 4000,
            floor(live = null, remembered = stale, addon = "x", group = "x|2160p", label = 1080, continuation = false))
        val live = SeriesSourceSticky.Preference("Y", "y|1080p", 1080, WatchedClass.INSTANT)
        assertEquals("a continuation onto the stale release keeps what was being watched", 1080,
            floor(live = live, remembered = live, addon = "X", group = "x|2160p", label = 4000, continuation = true))
        assertEquals("the viewer's own pick takes its own label", 720,
            floor(live = live, remembered = live, addon = "Z", group = null, label = 720, explicit = true))
    }

    private fun floor(
        live: SeriesSourceSticky.Preference?,
        remembered: SeriesSourceSticky.Preference? = live,
        addon: String,
        group: String?,
        label: Int?,
        explicit: Boolean = false,
        continuation: Boolean = false,
    ): Int? = SeriesSourceSticky.anchoredFloor(live, remembered, addon, group, label, explicit, continuation)

    @Test
    fun theAnchoredPictureSetsTheFloorButAnAutomaticOneNeverRisesAboveItsLabel() {
        // The viewer's own pick takes its decoded picture either way.
        assertEquals(720, SeriesSourceSticky.decodedFloor(1080, tier = 720, label = 1080, explicit = true, reanchored = false))
        assertEquals(4000, SeriesSourceSticky.decodedFloor(1080, tier = 4000, label = 1080, explicit = true, reanchored = false))
        assertNull(SeriesSourceSticky.decodedFloor(1080, tier = 1080, label = 1080, explicit = true, reanchored = false))
        // A mislabelled 1080p file that decodes 2160 keeps the floor at its label, so the release's next episode,
        // labelled 1080p, is still admitted.
        assertNull(SeriesSourceSticky.decodedFloor(1080, tier = 4000, label = 1080, explicit = false, reanchored = false))
        assertNull(SeriesSourceSticky.decodedFloor(1080, tier = 4000, label = 1080, explicit = false, reanchored = true))
        assertEquals("an honest label still lets the picture raise the floor", 4000,
            SeriesSourceSticky.decodedFloor(1080, tier = 4000, label = 4000, explicit = false, reanchored = false))
        assertEquals("an unlabelled file raises it to its picture", 4000,
            SeriesSourceSticky.decodedFloor(1080, tier = 4000, label = null, explicit = false, reanchored = false))
        // A continuation of the watched release never lowers the floor it was judged against.
        assertNull(SeriesSourceSticky.decodedFloor(1080, tier = 720, label = 1080, explicit = false, reanchored = false))
        // A fresh automatic start on another add-on or release took its label as the floor; the picture actually
        // watched replaces it, so the same release passes the decoded check on its next in-player advance.
        assertEquals(1080, SeriesSourceSticky.decodedFloor(4000, tier = 1080, label = 4000, explicit = false, reanchored = true))
        assertEquals(720, SeriesSourceSticky.decodedFloor(1080, tier = 720, label = 1080, explicit = false, reanchored = true))
        assertEquals(1080, SeriesSourceSticky.decodedFloor(null, tier = 1080, label = null, explicit = false, reanchored = false))
    }

    @Test
    fun onlyAFreshAutomaticStartOnAnotherAddonOrReleaseReanchorsTheFloor() {
        val remembered = SeriesSourceSticky.Preference("Aggregator", "aggregator|1080p", 1080)
        assertFalse(SeriesSourceSticky.reanchors(remembered, "aggregator", "aggregator|1080p"))
        assertTrue(SeriesSourceSticky.reanchors(remembered, "Aggregator", "aggregator|2160p"))
        assertTrue(SeriesSourceSticky.reanchors(remembered, "Other", "aggregator|1080p"))
        assertTrue(SeriesSourceSticky.reanchors(null, "Aggregator", "aggregator|1080p"))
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
