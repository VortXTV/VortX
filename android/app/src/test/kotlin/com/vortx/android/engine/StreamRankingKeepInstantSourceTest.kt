package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourcePin
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePrefsSnapshot
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Continuation stays on the selected release. The viewer can still choose another source. */
class StreamRankingKeepInstantSourceTest {
    private val prefs = SourcePrefsSnapshot.DEFAULT

    // The watched add-on answers the next episode with a raw torrent row labelled 1080p first.
    private val peer = StreamSource(
        id = "peer", addon = "Aggregator", title = "Show S01E02 1080p WEB-DL", isTorrent = true,
        infoHash = "a".repeat(40), bingeGroup = "aggregator|1080p",
    )
    private val cachedHash = StreamSource(
        id = "cached-hash", addon = "Aggregator", title = "Show S01E02 1080p WEB-DL ⚡", isTorrent = true,
        infoHash = "b".repeat(40), bingeGroup = peer.bingeGroup,
    )
    private val debrid = StreamSource(
        id = "debrid", addon = "Other", title = "Show S01E02 720p WEB-DL [RD+]",
        url = "https://debrid.invalid/episode-2", infoHash = "c".repeat(40),
    )
    private val usenet = StreamSource(
        id = "usenet", addon = "Usenet", title = "Show S01E02 1080p WEB-DL",
        nzbUrl = "https://indexer.invalid/api?t=get&id=episode-2",
    )
    private val direct = StreamSource(
        id = "direct", addon = "Other", title = "Show S01E02 1080p WEB-DL", url = "https://cdn.invalid/episode-2",
    )
    private val instantSticky = SeriesSourceSticky.Preference(
        addon = "Aggregator", bingeGroup = "aggregator|1080p", resolution = 1080,
        watchedClass = SeriesSourceSticky.WatchedClass.INSTANT,
    )

    @Test
    fun onlyARawUncachedTorrentPlaysPeerToPeer() {
        assertTrue(StreamRanking.isPeerToPeer(peer))
        assertFalse("a hash the debrid service holds cached resolves through debrid", StreamRanking.isPeerToPeer(cachedHash))
        assertFalse(StreamRanking.isPeerToPeer(debrid))
        assertFalse(StreamRanking.isPeerToPeer(usenet))
        assertFalse(StreamRanking.isPeerToPeer(direct))
    }

    @Test
    fun conflictingPinAddonOrderOrHigherScoreCannotChangeTheChosenFamily() {
        val other = direct.copy(title = "Show 2160p WEB-DL", bingeGroup = peer.bingeGroup)
        val wrong = cachedHash.copy(id = "wrong", bingeGroup = "different")
        val lower = cachedHash.copy(id = "low", title = "Show 720p WEB-DL ⚡")
        val groups = listOf(StreamGroup("Other", listOf(other)),
            StreamGroup("Aggregator", listOf(wrong, lower, peer, cachedHash)))
        val pin = ResolvedPin(SourcePin(addon = "Other", quality = "4K", flavor = "WEB"), SourcePinScope.ENTRY)
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            val pick = StreamRanking.best(groups, continuity = "1080p", pin = pin, sticky = instantSticky,
                prefs = settings, keepInstantSource = true)
            val ranked = StreamRanking.rankedCandidates(groups, continuity = "1080p", pin = pin,
                sticky = instantSticky, prefs = settings, keepInstantSource = true)
            assertEquals("cached-hash", pick?.id)
            assertEquals(listOf("cached-hash"), ranked.map { it.id })
        }
    }

    @Test
    fun noMatchingSourceMeansNoAutomaticPickOrRetry() {
        val groups = listOf(StreamGroup("Other", listOf(debrid)), StreamGroup("Aggregator", listOf(peer)))
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            assertNull(StreamRanking.best(groups, continuity = null, sticky = instantSticky,
                prefs = settings, keepInstantSource = true))
            assertTrue(StreamRanking.rankedCandidates(groups, continuity = null, sticky = instantSticky,
                prefs = settings, keepInstantSource = true).isEmpty())
        }
        assertNull(StreamRanking.best(listOf(StreamGroup("Aggregator", listOf(peer))), continuity = null,
            prefs = prefs, keepInstantSource = true))
        assertFalse(StreamRanking.admitsBingeSource(cachedHash.copy(bingeGroup = null), "Aggregator", instantSticky, true))
        assertFalse(StreamRanking.admitsBingeSource(cachedHash, "Other", instantSticky, true))
        assertTrue(StreamRanking.admitsBingeSource(cachedHash, "aggregator", instantSticky, true))
        assertTrue(StreamRanking.admitsBingeSource(cachedHash.copy(title = "Show ⚡"), "Aggregator", instantSticky, true))
    }

    @Test
    fun peerSeriesMayContinueOnItsOwnReleaseButNeverAnotherAddon() {
        val sticky = instantSticky.copy(watchedClass = SeriesSourceSticky.WatchedClass.PEER_TO_PEER)
        val groups = listOf(StreamGroup("Other", listOf(direct)), StreamGroup("Aggregator", listOf(peer)))
        assertEquals("peer", StreamRanking.best(groups, continuity = null, prefs = prefs,
            sticky = sticky, automaticBinge = true)?.id)
        assertNull(StreamRanking.best(groups.take(1), continuity = null, prefs = prefs,
            sticky = sticky, automaticBinge = true))
    }

    @Test
    fun aDebridMissCannotStartPeerFallbackInsideAnInstantResolve() = runTest {
        withBingeTransport(instantOnly = true) {
            assertTrue(runCatching { requirePeerFallbackAllowed() }.exceptionOrNull() is IllegalStateException)
        }
        withBingeTransport(instantOnly = false) { requirePeerFallbackAllowed() }
        requirePeerFallbackAllowed()
    }

    @Test
    fun theRuleIsOffUnlessTheCallerAsks() {
        val groups = listOf(StreamGroup("Aggregator", listOf(peer)), StreamGroup("Other", listOf(debrid)))
        val order = prefs.copy(useAddonOrder = true)
        assertEquals(
            StreamRanking.rankedCandidates(groups, continuity = null, sticky = instantSticky, prefs = order).map { it.id },
            listOf("peer", "debrid"),
        )
        assertEquals("peer", StreamRanking.best(groups, continuity = null, sticky = instantSticky, prefs = order,
            keepInstantSource = false)?.id)
    }
}
