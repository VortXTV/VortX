package com.vortx.android.debrid

import com.vortx.android.model.StreamSource
import com.vortx.android.model.SourceInstallation
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class TorrentCacheOrderTest {
    private val owner = DebridOwnerToken(DebridOwnerScope.Account("account-a"), 4)
    private val hash = "a".repeat(40)
    private val torrent = StreamSource("opaque", "addon", "Cached on some other service", isTorrent = true, infoHash = hash)
    private val first = DebridService.ALL_DEBRID
    private val second = DebridService.PREMIUMIZE
    private val third = DebridService.TOR_BOX
    private val configured = DebridService.entries.toList()

    @Test fun orderIsAnExactPermutationWithStableOwnerAndProfileIsolation() {
        val order = listOf(third, first, second)
        assertEquals(order, TorrentCacheOrder.decode(TorrentCacheOrder.encode(order)))
        for (bad in listOf(null, "", "realDebrid,allDebrid,torBox", "torBox,torBox,premiumize",
            "torBox,allDebrid", "torBox,allDebrid,premiumize,unknown")) {
            assertEquals(TorrentCacheOrder.standard, TorrentCacheOrder.decode(bad))
        }
        val slot = TorrentCacheOrder.slot(owner, "viewer")
        assertFalse(slot.contains("viewer"))
        assertFalse(slot.contains("account-a"))
        assertEquals(slot, TorrentCacheOrder.slot(owner.copy(generation = 9), "viewer"))
        assertNotEquals(slot, TorrentCacheOrder.slot(owner, "another"))
        assertNotEquals(slot, TorrentCacheOrder.slot(owner.copy(scope = DebridOwnerScope.Account("account-b")), "viewer"))
        assertNotEquals(slot, TorrentCacheOrder.slot(DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 4), "viewer"))
    }

    @Test fun mergePreservesEveryPositiveAndCorrelatedFilesRegardlessOfCompletionOrder() {
        val one = DebridResolver.DebridFile(1, "a", "a", 1)
        val two = DebridResolver.DebridFile(2, "b", "b", 2)
        val replies = linkedMapOf(
            third to mapOf(hash to listOf(two), "b".repeat(40) to listOf(two)),
            second to mapOf(hash to emptyList<DebridResolver.DebridFile>()),
            first to mapOf(hash to listOf(one)),
        )
        val hit = mergeTorrentCacheHits(listOf(hash.uppercase()), replies).getValue(hash)
        assertEquals(first, hit.service)
        assertEquals(listOf(one), hit.files)
        assertEquals(setOf(first, third), hit.confirmed)
        assertEquals(setOf(hash), mergeTorrentCacheHits(listOf(hash), replies).keys)
        assertTrue(mergeTorrentCacheHits(listOf(hash), mapOf(second to mapOf(hash to emptyList<DebridResolver.DebridFile>()))).isEmpty())
        val reordered = mergeTorrentCacheHits(listOf(hash), replies.entries.reversed().associate { it.toPair() })
        assertEquals(hit, reordered.getValue(hash))
    }

    @Test fun onlyCompetingConfirmedHitsAlterTheDefaultAndNeverAuthorizeAnotherTransport() {
        val priority = listOf(second, third, first)
        fun choice(hits: Set<DebridService>, available: List<DebridService> = configured) =
            preferredTorrentService(available, hits, priority)
        assertEquals(third, choice(setOf(first, third)))
        assertEquals(second, choice(setOf(first, second, third)))
        assertNull(choice(setOf(third)))
        assertNull(choice(emptySet()))
        assertNull(choice(setOf(first, third), listOf(first)))
        assertNull(choice(setOf(first, DebridService.REAL_DEBRID)))
        assertNull(choice(setOf(first, third), emptyList()))
        assertEquals(hash, torrent.copy(infoHash = hash.uppercase()).torrentRouteHash())
        for (source in listOf(torrent.copy(isTorrent = false), torrent.copy(url = "https://example.invalid"),
            torrent.copy(nzbUrl = "nzb"), torrent.copy(isMediaServer = true), torrent.copy(infoHash = hash + ":1"))) {
            assertNull(source.torrentRouteHash())
        }
    }

    @Test fun providerQueriesAreRestrictedByInstallationEvenForEqualHashesAndLabels() {
        var live = true
        fun row(slot: String, hash: String, allowed: DebridService) = StreamSource(
            "duplicate", "Same", "Film", isTorrent = true, infoHash = hash,
            sourceInstallation = SourceInstallation(slot, AddonUsenetSelection(slot,
                AddonUsenetRoutes(services = setOf(allowed)), { live })))
        val shared = "a".repeat(40)
        val other = "b".repeat(40)
        val a = row("a", shared, first)
        val b = row("b", shared, third)
        val separate = row("c", other, third)
        val plan = TorrentRoutePlan(configured, mapOf(shared to setOf(first, third)),
            listOf(first, second, third), false, { null }) { true }
        assertEquals(first, plan.service(shared, a))
        assertEquals(third, plan.service(shared, b))
        val batch = TorrentProbeBatch(listOf(a, b, separate))
        assertTrue(batch.hashes(first).isEmpty())
        assertEquals(listOf(other), batch.hashes(third))
        assertTrue(batch.hashes(second).isEmpty())
        live = false
        assertFalse(batch.current())
        assertNull(plan.label(a))
        assertNull(plan.label(b))
    }

    @Test fun labelsAreLocalPlainRouteNamesAndRevokeWithTheirExactObservation() {
        var current = true
        val plan = TorrentRoutePlan(configured, mapOf(hash to setOf(first, third)), listOf(third, second, first),
            isEpisode = true, peerRoute = { error("A debrid route does not inspect the peer server") }) { current }
        val label = plan.label(torrent)
        assertEquals("Via TorBox account", label)
        assertEquals("Via Real-Debrid account", plan.label(torrent.copy(infoHash = "c".repeat(40))))
        assertNull(plan.label(torrent.copy(fileIdx = -1)))
        assertNull(plan.label(torrent.copy(isTorrent = false)))
        assertNull(plan.label(torrent.copy(isMediaServer = true)))
        assertNull(plan.label(torrent.copy(nzbUrl = "not-a-torrent")))
        current = false
        assertNull(plan.label(torrent))
    }

    @Test fun peerLabelsRequireTheSameFileIndexAsNativePlaybackAndReflectServerChanges() {
        var route: TorrentRoutePlan.PeerRoute? = null
        fun plan(series: Boolean) = TorrentRoutePlan(emptyList(), emptyMap(), emptyList(), series, { route }) { true }
        val movie = plan(false)
        val series = plan(true)
        for (selected in TorrentRoutePlan.PeerRoute.entries) {
            route = selected
            assertNull(movie.label(torrent))
            assertEquals(selected.label, movie.label(torrent.copy(fileIdx = 0)))
            assertEquals(selected.label, movie.label(torrent.copy(fileIdx = 3)))
            assertNull(movie.label(torrent.copy(fileIdx = -1)))
            assertNull(series.label(torrent))
            assertNull(series.label(torrent.copy(fileIdx = -1)))
            assertEquals(selected.label, series.label(torrent.copy(fileIdx = 0)))
            assertEquals(selected.label, series.label(torrent.copy(fileIdx = 3)))
        }
        route = null
        assertNull(movie.label(torrent))
    }

    @Test fun aMovieNeedsAnIndexAndTheSameOwnerBeforeAndAfterReadingAPeerRoute() {
        var live = true
        var reads = 0
        val plan = TorrentRoutePlan(emptyList(), emptyMap(), emptyList(), false, {
            reads++
            live = false
            TorrentRoutePlan.PeerRoute.EMBEDDED
        }) { live }
        assertNull(plan.label(torrent))
        assertEquals(0, reads)
        assertNull(plan.label(torrent.copy(fileIdx = 0)))
        assertEquals(1, reads)
        assertNull(plan.label(torrent.copy(fileIdx = 3)))
        assertEquals(1, reads)
    }

    @Test fun exactLiveOwnerProfileCredentialAndTorrentAreRequired() {
        var live = true
        val proof = TorrentRoutePreference(third, owner, 11L, "profile", hash) { live }
        assertTrue(proof.accepts(owner, 11L, "profile", hash.uppercase()))
        assertFalse(proof.accepts(owner.copy(generation = 5L), 11L, "profile", hash))
        assertFalse(proof.accepts(owner, 12L, "profile", hash))
        assertFalse(proof.accepts(owner, 11L, "other", hash))
        assertFalse(proof.accepts(owner, 11L, "profile", "b".repeat(40)))
        live = false
        assertFalse(proof.accepts(owner, 11L, "profile", hash))
    }

    @Test fun bothEditorsAndDetailSurfacesReachTheSameLivePlayPolicy() {
        fun source(path: String): String = File("src/main/kotlin/com/vortx/android/" + path + ".kt").readText()
        for (file in listOf("ui/screens/DebridKeysScreen", "ui/tv/TvDebridKeysScreen")) {
            assertTrue(source(file).contains("TorrentCacheOrderEditor("))
        }
        for (file in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(source(file).contains("rememberTorrentLabels(viewModel"))
        }
        val vm = source("ui/viewmodel/DetailViewModel")
        assertTrue(vm.contains("withTorrentPreference(source, owner)"))
        val held = vm.substringAfter("private suspend fun resolveHeldFile(").substringBefore("private suspend fun resolveForOwner(")
        assertTrue(held.contains("saved ?: plan.service(hash, source)"))
        assertTrue(held.contains("canDispatch() && plan.isCurrent()"))
        assertTrue(held.contains("ExistingTorrentRequest(source, route).resolve"))
        val preference = vm.substringAfter("private suspend fun <T> withTorrentPreference(").substringBefore("val preferred = plan.preferred(")
        assertTrue(preference.contains("[com.vortx.android.debrid.ExistingTorrentRequest] != null) return action()"))
        assertTrue(vm.contains("repo.resolveExplicitPick(source, episode)"))
        assertTrue(vm.contains("repo.resolve(source, episode)"))
        val resolver = source("debrid/DebridResolver")
        assertTrue(resolver.contains("currentCoroutineContext()[TorrentRoutePreference]"))
        assertTrue(resolver.contains("if (service == null)"))
        assertTrue(resolver.contains("play.spent"))
        assertTrue(source("engine/NativePlaybackResolver").contains("resolver.resolve(infoHash = target.infoHash"))
    }
}
