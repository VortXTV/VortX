package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourcePin
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The owner's source-class rule for automatic binge picks. After an episode played from a non-P2P source
 * (cached or uncached debrid link, usenet, a media server, direct HTTP), the next automatic pick never takes a
 * raw P2P torrent while any non-P2P row exists, refresh included. It is a preference partition, never a
 * filter: a list of only P2P torrents still plays. Mirrors the Apple `keepInstantSource` ranking contract.
 */
class StreamRankingKeepInstantSourceTest {
    private val prefs = SourcePrefsSnapshot.DEFAULT

    // The watched add-on answers the next episode with a raw torrent row labelled 1080p first.
    private val peer = StreamSource(
        id = "peer", addon = "Aggregator", title = "Show S01E02 1080p WEB-DL", isTorrent = true,
        infoHash = "a".repeat(40), bingeGroup = "aggregator|1080p",
    )
    private val cachedHash = StreamSource(
        id = "cached-hash", addon = "Aggregator", title = "Show S01E02 1080p WEB-DL ⚡", isTorrent = true,
        infoHash = "b".repeat(40),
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
    fun addonOrderBingePickSkipsTheWatchedAddonsPeerRowWhileANonPeerRowExists() {
        val groups = listOf(StreamGroup("Aggregator", listOf(peer)), StreamGroup("Other", listOf(debrid)))
        val order = prefs.copy(useAddonOrder = true)
        assertEquals("plain add-on order keeps the first row", "peer",
            StreamRanking.best(groups, continuity = "1080p", binge = peer.bingeGroup, sticky = instantSticky, prefs = order)?.id)

        val pick = StreamRanking.best(groups, continuity = "1080p", binge = peer.bingeGroup, sticky = instantSticky,
            prefs = order, keepInstantSource = true)
        val candidates = StreamRanking.rankedCandidates(groups, continuity = "1080p", binge = peer.bingeGroup,
            sticky = instantSticky, prefs = order, keepInstantSource = true)
        assertEquals("debrid", pick?.id)
        assertEquals("the torrent stays reachable for the failure ladder", listOf("debrid", "peer"), candidates.map { it.id })
    }

    @Test
    fun torrentFirstTypeOrderStillKeepsAnInstantSeriesOnInstantRows() {
        val torrentFirst = prefs.copy(typeOrder = listOf(SourceType.TORRENT, SourceType.DEBRID, SourceType.USENET,
            SourceType.MEDIA_SERVER, SourceType.DIRECT))
        val groups = listOf(StreamGroup("Aggregator", listOf(peer)), StreamGroup("Usenet", listOf(usenet)))
        assertEquals("peer", StreamRanking.best(groups, continuity = "1080p", sticky = instantSticky, prefs = torrentFirst)?.id)

        val pick = StreamRanking.best(groups, continuity = "1080p", sticky = instantSticky, prefs = torrentFirst,
            keepInstantSource = true)
        val candidates = StreamRanking.rankedCandidates(groups, continuity = "1080p", sticky = instantSticky,
            prefs = torrentFirst, keepInstantSource = true)
        assertEquals("usenet", pick?.id)
        assertEquals("best and the ranked list stay in lockstep", pick?.id, candidates.first().id)
        assertEquals(listOf("usenet", "peer"), candidates.map { it.id })
    }

    @Test
    fun aPinDoesNotOutrankTheSourceClassRule() {
        val pin = ResolvedPin(SourcePin(addon = "Aggregator", quality = "1080p", flavor = "WEB"), SourcePinScope.ENTRY)
        val groups = listOf(StreamGroup("Aggregator", listOf(peer)), StreamGroup("Other", listOf(debrid)))
        assertEquals("peer", StreamRanking.best(groups, continuity = null, pin = pin, sticky = instantSticky, prefs = prefs)?.id)
        assertEquals("debrid", StreamRanking.best(groups, continuity = null, pin = pin, sticky = instantSticky,
            prefs = prefs, keepInstantSource = true)?.id)
        assertEquals("debrid", StreamRanking.best(groups, continuity = null, pin = pin, sticky = instantSticky,
            prefs = prefs.copy(useAddonOrder = true), keepInstantSource = true)?.id)
    }

    @Test
    fun aListOfOnlyPeerTorrentsStillPlays() {
        val other = peer.copy(id = "peer-720", title = "Show S01E02 720p WEB-DL", infoHash = "d".repeat(40))
        val groups = listOf(StreamGroup("Aggregator", listOf(other, peer)))
        val plain = StreamRanking.best(groups, continuity = "1080p", sticky = instantSticky, prefs = prefs)
        assertEquals(plain?.id, StreamRanking.best(groups, continuity = "1080p", sticky = instantSticky, prefs = prefs,
            keepInstantSource = true)?.id)
        assertEquals(setOf("peer", "peer-720"), StreamRanking.rankedCandidates(groups, continuity = "1080p",
            sticky = instantSticky, prefs = prefs, keepInstantSource = true).map { it.id }.toSet())
    }

    @Test
    fun aCachedHashFromTheWatchedAddonStaysTheBingePick() {
        val groups = listOf(StreamGroup("Aggregator", listOf(peer, cachedHash)), StreamGroup("Other", listOf(debrid)))
        val order = prefs.copy(useAddonOrder = true)
        assertEquals("cached-hash", StreamRanking.best(groups, continuity = "1080p", sticky = instantSticky, prefs = order,
            keepInstantSource = true)?.id)
        assertEquals(listOf("cached-hash", "debrid", "peer"), StreamRanking.rankedCandidates(groups, continuity = "1080p",
            sticky = instantSticky, prefs = order, keepInstantSource = true).map { it.id })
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
