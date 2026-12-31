package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.TorrentRoutePlan
import com.vortx.android.debrid.providerPlayIsCurrent
import com.vortx.android.engine.EpisodePlaybackAccess
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.requirePeerFallbackAllowed
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class EpisodePickAdmissionTest {
    private val target = Episode("show:1:5", "Friends", 1, 5)
    private val detail = MetaDetail("show", MediaType.SERIES, "Ghosts", videos = listOf(target))
    private val hash = "a".repeat(40)
    private val name = "Ghosts.S01E05.1080p.WEB-DL-Group.mkv"
    private var current = true
    private var installed = true
    private var revision = true
    private var planned = true
    private var peer = false
    private var epoch = 0
    private var planReads = 0
    private var configured = DebridService.entries.toList()
        set(value) {
            field = value
            epoch++
        }
    private val selection = AddonUsenetSelection("one", AddonUsenetRoutes(), { installed })
    private val row = StreamSource("row", "Fixture", "1080p", isTorrent = true,
        infoHash = hash, fileIdx = 2, filename = name, nativePlaybackToken = "published",
        sourceInstallation = SourceInstallation("one", selection))
    private val cloud = Playable("https://media.invalid/$name", "1080p")
    private val access = EpisodePlaybackAccess(peerPlay = { peer && current && revision && configured.isEmpty() })
    private fun pick(watchedPeer: Boolean = false) = EpisodePickAdmission(
        current = { current }, member = { WatchedRelease.permitsPickedMember(it, detail, target) },
        watchedPeer = watchedPeer, peerGrant = access::peerGrant, accountCurrent = { revision },
        plan = {
            planReads++
            val generation = epoch
            TorrentRoutePlan(configured, emptyMap(), configured, true, { null }, { planned && generation == epoch })
        },
    )
    private fun local(index: Int) = Playable("http://127.0.0.1:7654/$hash/$index", "1080p",
        viaStreamingServer = true, isTorrent = true)

    @Test fun onePlanPerLiveListStillChecksEveryInstallationAndEpoch() = runBlocking {
        val manual = pick()
        for (i in 1..48) {
            val candidate = row.copy(infoHash = i.toString(16).padStart(40, '0'))
            assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(candidate))
        }
        assertTrue(manual.resolveHash(row) { Result.success(cloud) }.isSuccess)
        assertTrue(manual.accepts(row, cloud))
        assertEquals(1, planReads)
        installed = false
        assertNull(manual.route(row))
        installed = true
        assertEquals(1, planReads)
        epoch++
        assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(row))
        assertEquals(2, planReads)
        configured = emptyList()
        assertFalse(manual.accepts(row, cloud))
        assertEquals(3, planReads)
        revision = false
        configured = DebridService.entries.toList()
        assertNull(manual.route(row))
        assertEquals(3, planReads)
    }

    @Test fun configuredServicesResolveOnlyUnderInstantTransportWithoutAProviderGrant() = runBlocking {
        val manual = pick()
        for (service in DebridService.entries) {
            configured = listOf(service)
            for (candidate in listOf(row, row.copy(fileIdx = null), row.copy(bingeGroup = "season"))) {
                assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(candidate))
                val result = manual.resolveHash(candidate) {
                    assertFalse(providerPlayIsCurrent())
                    assertTrue(runCatching { requirePeerFallbackAllowed() }.isFailure)
                    Result.success(cloud)
                }
                assertTrue(manual.accepts(candidate, result.getOrThrow()))
                assertFalse(manual.accepts(candidate, local(2)))
            }
        }
    }

    @Test fun staleOwnerInstallationOrPublicationClosesBothChecks() = runBlocking {
        val manual = pick()
        suspend fun denied(candidate: StreamSource) {
            assertNull(manual.route(candidate))
            assertTrue(manual.resolveHash(candidate) { error("Must not resolve") }.isFailure)
            assertFalse(manual.accepts(candidate, cloud))
        }
        assertNotNull(manual.route(row))
        for (bad in listOf(row.copy(fileIdx = -1), row.copy(infoHash = "broken"),
            row.copy(sourceInstallation = null), row.copy(nativePlaybackToken = null),
            row.copy(sourceInstallation = SourceInstallation("another", selection)),
            row.copy(sourceInstallation = SourceInstallation("one",
                AddonUsenetSelection("one", AddonUsenetRoutes.blocked, { true }))),
            row.copy(filename = "Other.Show.S01E05.mkv"), row.copy(filename = "Ghosts.S01E06.mkv"),
            row.copy(filename = "Ghosts.S01E05.Sample.mkv"))) denied(bad)
        current = false
        denied(row)
        current = true
        installed = false
        denied(row)
        installed = true
        planned = false
        denied(row)
        planned = true
        revision = false
        denied(row)
        revision = true
        configured = emptyList()
        denied(row)
    }

    @Test fun onlyLivePeerPicksCanUseTheExactLocalFileIndex() = runBlocking {
        configured = emptyList()
        val manual = pick(watchedPeer = true)
        assertNull(manual.route(row))
        peer = true
        assertNull(pick().route(row))
        assertNull(manual.route(row.copy(fileIdx = null)))
        for (index in listOf(0, 1, 2, 5, 6, 8, 12)) {
            val candidate = row.copy(fileIdx = index)
            val result = manual.resolveHash(candidate) {
                assertTrue(providerPlayIsCurrent())
                requirePeerFallbackAllowed()
                Result.success(local(index))
            }
            assertTrue(manual.accepts(candidate, result.getOrThrow()))
        }
        val url = local(2).url
        for (bad in listOf(url + "?file=6", url + "#id", url.replace(hash, "b".repeat(40)),
            url.replace("127.0.0.1", "other.invalid"), url.replace("127.0.0.1", "user@127.0.0.1"),
            url.replace("http:", "https:"), local(5).url, url + "/06.mkv"))
            assertFalse(manual.accepts(row, local(2).copy(url = bad)))
        assertFalse(manual.accepts(row, local(2).copy(title = "Ghosts.S01E05.Sample.mkv")))
        assertFalse(manual.accepts(row, local(2).copy(viaStreamingServer = false)))
        peer = false
        assertFalse(manual.accepts(row, local(2)))
    }

    @Test fun onlyOpaqueAccountOrUsenetResultsCanOmitTheEpisodeNumber() {
        val manual = pick()
        val usenet = row.copy(isTorrent = false, infoHash = null, fileIdx = null, nzbUrl = "https://news.invalid/$name.nzb")
        val direct = usenet.copy(nzbUrl = null, url = cloud.url)
        for (candidate in listOf(row, usenet)) {
            for (id in listOf("0", "6", "ba0cb4f6-e006-4811-91ec-4533fb777777"))
                assertTrue(id, manual.accepts(candidate, cloud.copy(url = "https://media.invalid/transfer/$id")))
            for (file in listOf("06.mkv", "S01/06", "S01E06", "E06", "Ghosts.S01E06.mkv",
                "Ghosts.S01E05.sample.mkv", "Other.Show.S01E05.mkv", "6?file=Ghosts.S01E05.Featurette.mkv",
                "6?filename=Ghosts.S01E06.mkv", "tt1234567/1/6"))
                assertFalse(file, manual.accepts(candidate, cloud.copy(url = "https://media.invalid/$file")))
        }
        assertTrue(manual.accepts(direct, cloud))
        assertFalse(manual.accepts(direct, local(2)))
        assertNull(manual.route(direct.copy(url = "https://media.invalid/6")))
        assertFalse(manual.accepts(direct, cloud.copy(url = "https://media.invalid/6")))
    }
}
