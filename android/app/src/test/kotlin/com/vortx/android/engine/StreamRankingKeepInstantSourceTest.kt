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

/**
 * Binge continuation: the watched add-on and release lead; when they have no next episode any source that keeps
 * the watched class (never instant to raw peer to peer) and the quality floor follows; only when nothing
 * qualifies does the automatic pick come back empty so the viewer chooses.
 */
class StreamRankingKeepInstantSourceTest {
    private val otherOrigin = requireNotNull(com.vortx.android.sources.SourcePinOrigin.local("vortx.torbox.search"))
    private fun otherPin(quality: String) = ResolvedPin(
        SourcePin("Other", quality, "WEB", installation = requireNotNull(otherOrigin.token("viewer"))),
        SourcePinScope.ENTRY, "viewer",
    )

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
    fun collapseSharedHandlesOnlyAfterTheEligibleWatchedInstanceWins() {
        val same = direct.copy(id = "handle#watched", addon = "Aggregator", bingeGroup = peer.bingeGroup,
            nativePlaybackToken = "watched-row")
        val rival = direct.copy(id = "handle#other", title = "Show 2160p WEB-DL", bingeGroup = peer.bingeGroup,
            nativePlaybackToken = "other-row")
        val alternative = direct.copy(id = "alternative", url = "https://cdn.invalid/other")
        val pin = otherPin("4K")
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            fun candidates(watched: StreamSource, automatic: Boolean): List<StreamSource> {
                val groups = listOf(StreamGroup("Other", listOf(rival, alternative), pinOrigin = otherOrigin),
                    StreamGroup("Aggregator", listOf(watched)))
                return StreamRanking.rankedCandidates(groups, "1080p", pin = pin, sticky = instantSticky,
                    prefs = settings, automaticBinge = automatic)
            }
            val ranked = candidates(same, true)
            assertEquals(listOf("handle#watched", "alternative"), ranked.map { it.id })
            assertTrue(ranked.first() === same)
            assertEquals("watched-row", ranked.first().nativePlaybackToken)
            assertEquals(rival, candidates(same, false).first())
            assertEquals(rival, candidates(same.copy(title = "Show 720p"), true).first())
        }
    }

    @Test
    fun retainTheConfirmedInstantRowWhenTheSameHashAlsoNeedsResolution() {
        val raw = peer.copy(id = "hash#raw")
        val cached = cachedHash.copy(id = "hash#cached", infoHash = raw.infoHash)
        val groups = listOf(StreamGroup("Aggregator", listOf(raw, cached)))
        val ordered = prefs.copy(useAddonOrder = true)
        assertEquals(listOf(cached), StreamRanking.rankedCandidates(groups, "1080p", sticky = instantSticky,
            keepInstantSource = true, prefs = ordered))
        assertEquals(listOf(raw), StreamRanking.rankedCandidates(groups, "1080p", prefs = ordered))
    }

    @Test
    fun onlyARawUncachedTorrentPlaysPeerToPeer() {
        assertTrue(StreamRanking.isPeerToPeer(peer))
        assertFalse("a hash the debrid service holds cached resolves through debrid", StreamRanking.isPeerToPeer(cachedHash))
        assertFalse(StreamRanking.isPeerToPeer(debrid))
        assertFalse(StreamRanking.isPeerToPeer(usenet))
        assertFalse(StreamRanking.isPeerToPeer(direct))
    }

    @Test
    fun theWatchedReleaseLeadsOverPinsAddonOrderAndHigherScores() {
        val other = direct.copy(id = "other-4k", title = "Show 2160p WEB-DL", bingeGroup = peer.bingeGroup)
        val wrong = cachedHash.copy(id = "wrong", bingeGroup = "different")
        val lower = cachedHash.copy(id = "low", title = "Show 720p WEB-DL ⚡")
        val groups = listOf(StreamGroup("Other", listOf(other), pinOrigin = otherOrigin),
            StreamGroup("Aggregator", listOf(wrong, lower, peer, cachedHash)))
        val pin = otherPin("4K")
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            val pick = StreamRanking.best(groups, continuity = "1080p", pin = pin, sticky = instantSticky,
                prefs = settings, keepInstantSource = true)
            val ranked = StreamRanking.rankedCandidates(groups, continuity = "1080p", pin = pin,
                sticky = instantSticky, prefs = settings, keepInstantSource = true)
            assertEquals("cached-hash", pick?.id)
            assertEquals("the watched release first (its confirmed link, then its hash the resolver must prove), " +
                "then every source that keeps the class and floor",
                listOf("cached-hash", "peer", "other-4k", "wrong"), ranked.map { it.id })
        }
    }

    @Test
    fun aWatchedHashOfUnknownCacheStateLeadsAndTheResolverProvesIt() {
        // The next episode's hash rows reach the ranker before any cache check, so the watched release looks like
        // a raw torrent. It still leads; the binge transport resolves it through debrid or refuses it, and the lane
        // then plays the next row.
        val rival = direct.copy(id = "rival", addon = "Other", title = "Show S01E02 1080p WEB-DL [RD+]")
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            for (groups in listOf(
                listOf(StreamGroup("Other", listOf(rival), pinOrigin = otherOrigin), StreamGroup("Aggregator", listOf(peer))),
                listOf(StreamGroup("Aggregator", listOf(peer)), StreamGroup("Other", listOf(rival), pinOrigin = otherOrigin)),
            )) {
                assertEquals("the watched hash leads, the other add-on stays next, addonOrder=$order",
                    listOf("peer", "rival"), StreamRanking.rankedCandidates(groups, continuity = "1080p",
                        binge = peer.bingeGroup, sticky = instantSticky, prefs = settings, keepInstantSource = true)
                        .map { it.id })
                assertEquals("peer", StreamRanking.best(groups, continuity = "1080p", binge = peer.bingeGroup,
                    sticky = instantSticky, prefs = settings, keepInstantSource = true)?.id)
                val pin = otherPin("1080p")
                assertEquals("a pin on another add-on never pulls the binge off the watched release, addonOrder=$order",
                    "peer", StreamRanking.rankedCandidates(groups, continuity = "1080p", binge = peer.bingeGroup,
                        pin = pin, sticky = instantSticky, prefs = settings, keepInstantSource = true).first().id)
            }
            // A hash outside the watched release still follows every non-P2P row.
            val otherHash = peer.copy(id = "other-hash", addon = "Third", infoHash = "7".repeat(40), bingeGroup = "third")
            assertEquals(listOf("rival", "other-hash"), StreamRanking.rankedCandidates(
                listOf(StreamGroup("Third", listOf(otherHash)), StreamGroup("Other", listOf(rival), pinOrigin = otherOrigin)),
                continuity = "1080p", sticky = instantSticky, prefs = settings, keepInstantSource = true).map { it.id })
        }
        // The same order through the cold advance's own assembly.
        val state = SourceListModel.assemble(
            raw = listOf(StreamGroup("Other", listOf(rival), pinOrigin = otherOrigin), StreamGroup("Aggregator", listOf(peer))),
            torboxStreams = emptyList(), singularityStreams = emptyList(),
            communityJsGroups = emptyList(), mediaServerGroups = emptyList(),
            ctx = SourceListModel.Context(metaId = "show", streamId = "show:1:2", continuity = "1080p",
                binge = peer.bingeGroup, sticky = instantSticky, prefs = prefs,
                keepInstantSource = true, automaticBinge = true),
        )
        assertEquals("peer", state.best?.id)
    }

    @Test
    fun aMissingWatchedReleaseFallsBackToAQualifyingSourceInsteadOfTheSourceList() {
        // The watched add-on only has a raw torrent of another release for the next episode; another add-on has a
        // 1080p link. The link leads and the hash, which the resolver must prove, follows it.
        val otherRelease = peer.copy(id = "other-release", bingeGroup = "aggregator|720p")
        val groups = listOf(StreamGroup("Aggregator", listOf(otherRelease)), StreamGroup("Other", listOf(direct)))
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            assertEquals("direct", StreamRanking.best(groups, continuity = "1080p", binge = peer.bingeGroup,
                sticky = instantSticky, prefs = settings, keepInstantSource = true)?.id)
            assertEquals(listOf("direct", "other-release"), StreamRanking.rankedCandidates(groups, continuity = "1080p",
                binge = peer.bingeGroup, sticky = instantSticky, prefs = settings, keepInstantSource = true).map { it.id })
        }
        // The same fallback through the cold advance's own assembly.
        val state = SourceListModel.assemble(
            raw = groups, torboxStreams = emptyList(), singularityStreams = emptyList(),
            communityJsGroups = emptyList(), mediaServerGroups = emptyList(),
            ctx = SourceListModel.Context(metaId = "show", streamId = "show:1:2", continuity = "1080p",
                binge = peer.bingeGroup, sticky = instantSticky, prefs = prefs,
                keepInstantSource = true, automaticBinge = true),
        )
        assertEquals("direct", state.best?.id)
        // Usenet is instant too, and a cached hash from another add-on is not the watched release but qualifies.
        val usenetOnly = listOf(StreamGroup("Aggregator", listOf(otherRelease)), StreamGroup("Usenet", listOf(usenet)))
        assertEquals("usenet", StreamRanking.best(usenetOnly, continuity = "1080p", sticky = instantSticky,
            prefs = prefs, keepInstantSource = true)?.id)
    }

    @Test
    fun nothingThatKeepsTheClassAndFloorMeansNoAutomaticPickOrRetry() {
        // A 720p debrid link is below the 1080p floor, and so is the 720p hash.
        val lowPeer = peer.copy(id = "low-peer", title = "Show S01E02 720p WEB-DL")
        val groups = listOf(StreamGroup("Other", listOf(debrid)), StreamGroup("Aggregator", listOf(lowPeer)))
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            assertNull(StreamRanking.best(groups, continuity = null, sticky = instantSticky,
                prefs = settings, keepInstantSource = true))
            assertTrue(StreamRanking.rankedCandidates(groups, continuity = null, sticky = instantSticky,
                prefs = settings, keepInstantSource = true).isEmpty())
        }
        // A hash at the floor is a candidate the binge transport proves through debrid or refuses
        // ([aDebridMissCannotStartPeerFallbackInsideAnInstantResolve]); it never plays peer to peer.
        assertEquals("peer", StreamRanking.best(listOf(StreamGroup("Aggregator", listOf(peer))), continuity = null,
            prefs = prefs, keepInstantSource = true)?.id)
    }

    @Test
    fun admissionIsTheClassRuleAndTheFloorNotTheAddonOrRelease() {
        assertTrue("another release of the watched add-on", StreamRanking.admitsBingeSource(
            cachedHash.copy(bingeGroup = null), instantSticky, true))
        assertTrue("another add-on", StreamRanking.admitsBingeSource(cachedHash.copy(addon = "Other"), instantSticky, true))
        assertTrue("an unlabelled row is checked by the player after its first frame",
            StreamRanking.admitsBingeSource(cachedHash.copy(id = "unlabelled", title = "Show ⚡"), instantSticky, true))
        assertFalse("a synchronous hop, which cannot resolve a hash, never takes one",
            StreamRanking.admitsBingeSource(peer, instantSticky, true))
        assertTrue("an automatic resolver may prove a hash through debrid and must refuse a raw swarm",
            StreamRanking.admitsBingeSource(peer, instantSticky, true, allowDebridResolution = true))
        assertFalse("the floor holds for a hash too", StreamRanking.admitsBingeSource(
            peer.copy(id = "peer-720", title = "Show S01E02 720p WEB-DL"), instantSticky, true, allowDebridResolution = true))
        assertFalse("never below the watched resolution", StreamRanking.admitsBingeSource(debrid, instantSticky, true))
        assertTrue("a higher resolution keeps the floor", StreamRanking.admitsBingeSource(
            direct.copy(id = "direct-4k", title = "Show 2160p WEB-DL"), instantSticky, true))
    }

    @Test
    fun peerSeriesKeepsItsOwnReleaseFirstAndMayFallBackToAnyQualifyingSource() {
        val sticky = instantSticky.copy(watchedClass = SeriesSourceSticky.WatchedClass.PEER_TO_PEER)
        val groups = listOf(StreamGroup("Other", listOf(direct)), StreamGroup("Aggregator", listOf(peer)))
        assertEquals("peer", StreamRanking.best(groups, continuity = null, prefs = prefs,
            sticky = sticky, automaticBinge = true)?.id)
        assertEquals("direct", StreamRanking.best(groups.take(1), continuity = null, prefs = prefs,
            sticky = sticky, automaticBinge = true)?.id)
        val lowerPeer = peer.copy(id = "lower-peer", title = "Show S01E02 720p WEB-DL", bingeGroup = "other")
        assertNull("the floor holds for a peer series too", StreamRanking.best(
            listOf(StreamGroup("Other", listOf(lowerPeer))), continuity = null, prefs = prefs,
            sticky = sticky, automaticBinge = true))
    }

    @Test
    fun withoutABingeGroupTheWatchedAddonsMatchingReleaseSignatureLeads() {
        val watched = StreamSource(id = "watched-signature", addon = "Aggregator", title = "Show S01E01 1080p WEB-DL x265 ⚡",
            isTorrent = true, infoHash = "d".repeat(40))
        val sameRelease = watched.copy(id = "same", title = "Show S01E02 1080p WEB-DL x265 ⚡", infoHash = "e".repeat(40))
        val otherRelease = watched.copy(id = "other-release", title = "Show S01E02 2160p BluRay REMUX HDR x265 ⚡",
            infoHash = "f".repeat(40))
        val foreignSame = sameRelease.copy(id = "foreign-same", addon = "Other", infoHash = "9".repeat(40))
        val sticky = SeriesSourceSticky.Preference(addon = "Aggregator", bingeGroup = null, resolution = 1080,
            watchedClass = SeriesSourceSticky.WatchedClass.INSTANT)
        val groups = listOf(StreamGroup("Other", listOf(foreignSame)), StreamGroup("Aggregator", listOf(otherRelease, sameRelease)))
        val hint = StreamRanking.signature(watched)
        for (order in listOf(false, true)) {
            val settings = prefs.copy(useAddonOrder = order)
            assertEquals("same", StreamRanking.best(groups, continuity = hint, sticky = sticky, prefs = settings,
                keepInstantSource = true)?.id)
            assertEquals("same", StreamRanking.rankedCandidates(groups, continuity = hint, sticky = sticky,
                prefs = settings, keepInstantSource = true).first().id)
        }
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
