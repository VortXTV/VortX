package com.vortx.android.sources

import com.vortx.android.backup.SettingsBackup
import com.vortx.android.engine.StreamRanking
import com.vortx.android.mediaserver.MediaServerHit
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.RevisionContext
import com.vortx.android.torbox.TorBoxSearch
import com.vortx.android.torbox.TorBoxSearchSource
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import java.util.UUID
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SourceLimitsTest {
    private val hash = "a".repeat(40)
    private val size = SourceRule(SourceMeasure.SIZE, "movie", 1080)
    private val rate = SourceRule(SourceMeasure.RATE, "movie", 1080)
    private val seeds = SourceRule(SourceMeasure.SEEDS)
    private val age = SourceRule(SourceMeasure.AGE)
    private val file = MediaServerHit(
        kind = MediaServerKind.PLEX, itemId = "movie", name = "Release 2160p", type = "movie",
        container = "mkv", resolution = 2160, streamUrl = "https://example.invalid/file",
        serverId = UUID(0, 1), serverName = "Library", sizeBytes = 1L shl 30, fileName = "Movie.mkv",
        editionId = "one", partId = "part", height = 1080, durationMs = 1_000_000L,
    )
    private fun row(hit: MediaServerHit = file) = MediaServerRepository.synthetic(hit)
    private fun preferences(limits: SourceLimits) = SourcePrefsSnapshot.DEFAULT.copy(limits = limits)
    private fun torrent(extra: String, hashValue: String = hash): StreamSource = TorBoxSearch.decodeStreams(
        """{"data":{"torrents":[{"hash":"$hashValue","type":"torrent","raw_title":"1080p","cached":false,$extra}]}}""",
        checkedTorrents = true,
    ).single()

    @Test fun exactCutOnlyAndUnknownRuntimeStillChecksBytes() {
        val limits = SourceLimits.EMPTY.change(size, false, 1)
        assertTrue(limits.admits(row()))
        val over = file.copy(sizeBytes = (1L shl 30) + 1, durationMs = null)
        assertFalse(limits.admits(row(over)))
        // The catalog signs a server selection with an opaque playback token before publication.
        assertFalse(limits.admits(row(over).copy(nativePlaybackToken = "server-grant")))
        assertTrue(limits.admits(row(over.copy(height = 2160))))
        assertTrue(limits.admits(row(over.copy(height = null))))
        assertTrue(limits.admits(row(over.copy(partCount = 2))))
        assertTrue(limits.admits(row(over.copy(type = "episode"))))
        assertTrue(limits.admits(row(over.copy(editionId = null))))
        assertTrue(limits.admits(row(over).copy(id = "different-edition")))
        assertTrue(limits.admits(row(over).copy(vortxProvider = UUID(0, 9).toString())))
        assertTrue(limits.admits(StreamSource("1", "Server", "1080p 100 GB", videoSize = Long.MAX_VALUE,
            isMediaServer = true, url = "file:///local.mkv")))
    }

    @Test fun exactAverageRateBoundariesNeverRoundOrOverflow() {
        val limits = SourceLimits.EMPTY.change(rate, false, 8).change(rate, true, 8)
        val exact = file.copy(sizeBytes = 1_000_000_000L)
        assertTrue(limits.admits(row(exact)))
        assertFalse(limits.admits(row(exact.copy(sizeBytes = 1_000_000_001L))))
        assertFalse(limits.admits(row(exact.copy(sizeBytes = 999_999_999L))))
        assertTrue(limits.admits(row(exact.copy(durationMs = null))))
        assertFalse(limits.admits(row(exact.copy(sizeBytes = Long.MAX_VALUE, durationMs = Long.MAX_VALUE))))
    }

    @Test fun waitingEvidenceCannotComeFromLabelsCacheMissByOmissionOrChangedTransport() {
        val limits = SourceLimits.EMPTY.change(seeds, true, 5)
        val low = torrent(""" "last_known_seeders":0""")
        assertFalse(limits.admits(low))
        assertTrue(limits.admits(torrent(""" "last_known_seeders":5""")))
        assertTrue(limits.admits(torrent(""" "last_known_seeders":0.5""")))
        assertTrue(limits.admits(torrent(""" "last_known_seeders":0,"nzb":"https://example.invalid/a" """)))
        assertTrue(limits.admits(torrent(""" "last_known_seeders":0""", "partial")))
        assertTrue(limits.admits(low.copy(url = "https://example.invalid/direct")))
        assertTrue(limits.admits(low.copy(fileIdx = 3)))
        assertTrue(limits.admits(low.copy(nativePlaybackToken = "opaque")))
        assertTrue(limits.admits(low.copy(infoHash = "b".repeat(40))))
        val unchecked = """{"data":{"torrents":[{"hash":"$hash","cached":false,"last_known_seeders":0}]}}"""
        assertTrue(limits.admits(TorBoxSearch.decodeStreams(unchecked, checkedTorrents = false).single()))
        assertTrue(limits.admits(StreamSource("claim", "TorBox Search", "Seeders: 0", isTorrent = true, infoHash = hash)))
        for (cache in listOf("", ",\"cached\":true", ",\"cached\":\"false\"", ",\"cached\":null")) {
            val raw = """{"data":{"torrents":[{"hash":"$hash","last_known_seeders":0$cache}]}}"""
            assertTrue(limits.admits(TorBoxSearch.decodeStreams(raw, checkedTorrents = true).single()))
        }
    }

    @Test fun invalidSwarmEvidenceCannotExcludeAWaitingRoute() {
        val minimum = SourceLimits.EMPTY.change(seeds, true, 5)
        val maximum = SourceLimits.EMPTY.change(seeds, false, 5)
        assertTrue(minimum.admits(torrent(""" "last_known_seeders":0""", "0".repeat(40))))
        assertTrue(maximum.admits(torrent(""" "last_known_seeders":1000001""")))
        assertTrue(minimum.admits(torrent(""" "last_known_seeders":0,"magnet":"magnet:?xt=urn:btih:$hash&%78t=urn:btih:other" """)))
        val low = torrent(""" "last_known_seeders":0""")
        val measurement = low.measurement as com.vortx.android.model.SourceMeasurement.Swarm
        assertTrue(minimum.admits(low.copy(accountConfirmedCacheRevision = 1L)))
        assertTrue(minimum.admits(low.copy(measurement = measurement.copy(observedMs = -1)), nowMs = 0))
        assertFalse(minimum.admits(low, nowMs = measurement.observedMs + SourceLimits.SWARM_WINDOW_MS - 1))
        assertTrue(minimum.admits(low, nowMs = measurement.observedMs + SourceLimits.SWARM_WINDOW_MS))
    }

    @Test fun redirectedOrFailedResultsKeepTheirRowsWithoutGivingThemWaitingAuthority() {
        val request = Request.Builder().url("https://search-api.torbox.app/torrents/imdb_id:tt5698123?check_cache=true")
            .header("Authorization", "Bearer test").build()
        fun response(req: Request) = Response.Builder().request(req).code(200).message("fixture")
            .protocol(Protocol.HTTP_1_1).build()
        val success = response(request)
        assertTrue(TorBoxSearch.checkedResponse(request, success))
        assertFalse(TorBoxSearch.checkedResponse(request,
            success.newBuilder().priorResponse(success.newBuilder().code(302).build()).build()))
        assertFalse(TorBoxSearch.checkedResponse(request, response(request.newBuilder()
            .url("https://example.invalid/torrents/imdb_id:tt5698123?check_cache=true").build())))
        assertFalse(TorBoxSearch.checkedResponse(request, response(request.newBuilder()
            .url("https://search-api.torbox.app/torrents/imdb_id:tt5698123").build())))
        assertFalse(TorBoxSearch.checkedResponse(request, response(request.newBuilder().removeHeader("Authorization").build())))
        val data = """{"torrents":[{"hash":"$hash","cached":false,"last_known_seeders":0}]}"""
        for (flags in listOf("\"success\":false", "\"success\":null", "\"status\":500", "\"success\":\"true\"", "\"error\":\"failed\"")) {
            val row = TorBoxSearch.decodeStreams("""{$flags,"data":$data}""", checkedTorrents = true).single()
            assertNull(row.measurement)
            assertEquals(hash, row.infoHash)
        }
    }

    @Test fun anIntermediaryAgeOrFailedStatusNeverVerifiesAnUncachedSwarm() {
        val request = Request.Builder().url("https://search-api.torbox.app/torrents/imdb_id:tt5698123?check_cache=true")
            .header("Authorization", "Bearer test").build()
        val response = Response.Builder().request(request).code(200).message("fixture")
            .protocol(Protocol.HTTP_1_1).build()
        assertTrue(TorBoxSearch.checkedResponse(request, response.newBuilder().header("Age", "0").build()))
        for (age in listOf("1", "120", "-1", "invalid")) {
            assertFalse(TorBoxSearch.checkedResponse(request, response.newBuilder().header("Age", age).build()))
        }
        assertFalse(TorBoxSearch.checkedResponse(request, response.newBuilder().addHeader("Age", "4").addHeader("Age", "0").build()))
        for (status in listOf(204, 206, 304, 401, 429, 503)) {
            assertFalse(TorBoxSearch.checkedResponse(request, response.newBuilder().code(status).build()))
        }
    }

    @Test fun aSecondRowForTheHashCannotLetTheEarlierUncachedClaimWinByOrder() {
        val first = """{"hash":"$hash","cached":false,"last_known_seeders":17}"""
        val other = """{"hash":"${hash.uppercase()}","cached":true}"""
        for (pair in listOf("$first,$other", "$other,$first")) {
            val rows = TorBoxSearch.decodeStreams("""{"data":{"torrents":[$pair]}}""", checkedTorrents = true)
            assertEquals(2, rows.size)
            assertTrue(rows.all { it.measurement == null })
        }
    }

    @Test fun droppedTransportFieldsCannotLookLikeARawTorrent() {
        for (field in listOf("servers", "fileMustInclude", "vortxProvider", "requestHeaders", "behaviorHints")) {
            val mixed = torrent(""" "last_known_seeders":17,"$field":"other" """)
            assertEquals(hash, mixed.infoHash)
            assertNull(field, mixed.measurement)
        }
    }

    @Test fun ageIsInclusiveRejectsOnlyExactTimesAndIgnoresStaleObservations() {
        val limits = SourceLimits.EMPTY.change(age, true, 1).change(age, false, 7)
        assertTrue(limits.admits(torrent(""" "age":"P1D" """)))
        assertTrue(limits.admits(torrent(""" "age":"P7D" """)))
        assertFalse(limits.admits(torrent(""" "age":"PT604801S" """)))
        assertFalse(limits.admits(torrent(""" "age":"PT86399S" """)))
        assertTrue(limits.admits(torrent(""" "age":"14" """)))
        assertTrue(limits.admits(torrent(""" "age":"14 days ago" """)))
        assertTrue(limits.admits(torrent(""" "age":"2099-01-01T00:00:00Z" """)))
        val old = torrent(""" "age":"P8D" """)
        assertTrue(limits.admits(old, android.os.SystemClock.elapsedRealtime() + 600_000L))
        assertTrue(limits.admits(row()))
    }

    @Test fun listAndAutomaticPickHonorLimitsInBothOrdersAndClearRestoresEveryRow() {
        val group = StreamGroup("one", listOf(row().copy(nativePlaybackToken = "server-grant")))
        val low = torrent(""" "last_known_seeders":1""")
        val groups = listOf(group, StreamGroup("two", listOf(low)))
        val limits = SourceLimits.EMPTY.change(seeds, false, 0).change(rate, false, 8)
        for (installed in listOf(true, false)) {
            val prefs = preferences(limits).copy(useAddonOrder = installed)
            assertTrue(StreamRanking.rankedGroups(groups, prefs).isEmpty())
            assertTrue(StreamRanking.rankedFlat(groups, prefs).isEmpty())
            assertNull(StreamRanking.best(groups, prefs))
            assertNull(StreamRanking.best(groups, continuity = "first", binge = "second", prefs = prefs,
                automaticBinge = true, keepInstantSource = true))
            val unknown = StreamSource("direct", "three", "Movie", url = "https://example.invalid/file")
            val withDirect = groups + StreamGroup("three", listOf(unknown))
            assertEquals(unknown, StreamRanking.best(withDirect, prefs))
            assertEquals(2, StreamRanking.rankedGroups(groups, prefs.copy(limits = SourceLimits.EMPTY)).size)
        }
        assertTrue(SourcePrefsSnapshot.DEFAULT.noFiltersActive)
        assertFalse(preferences(limits).noFiltersActive)
        assertNotEquals(SourcePrefsSnapshot.DEFAULT.cacheTag, preferences(limits).cacheTag)
    }

    @Test fun onlyLiveCheckedSearchCanSupplyTheSpokenCountUntilViewerOrCacheChanges() = runBlocking {
        val low = torrent(""" "last_known_seeders":1402""")
        val target = "tt5698123"
        val source = TorBoxSearchSource(
            viewerAccess = { this@SourceLimitsTest },
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            fetchStreams = { _, _, _, _ -> TorBoxSearch.Result(listOf(low), false, false) },
        )
        fun spoken(row: StreamSource) = StreamRanking.spokenRowFacts(StreamRanking.badgeFacts(row))
        try {
            assertFalse(spoken(low).contains("seeder")) // decoder alone has no active publication
            source.refresh(target, requestGeneration = 2)
            withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
            val live = source.streamsFor(target).single()
            assertTrue(spoken(live), "1,402 seeders" in spoken(live))
            val sample = live.measurement as com.vortx.android.model.SourceMeasurement.Swarm
            assertFalse("seeder" in spoken(live.copy(measurement = sample.copy(observedMs = Long.MAX_VALUE))))
            assertFalse("seeder" in spoken(live.copy(measurement = sample.copy(seeders = 1_000_001))))
            assertNull(com.vortx.android.player.playerSourceChoices(listOf(live), live).single().facts.seeders)
            for (other in listOf(live.copy(infoHash = "b".repeat(40)), live.copy(fileIdx = 0),
                live.copy(url = "https://example.invalid/direct"), live.copy(accountConfirmedCacheRevision = 1),
                live.copy(description = "Cached 👤 1402"), live.copy(communityJsTransport = true))) {
                assertFalse("seeder" in spoken(other))
            }
            com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
            assertFalse("seeder" in spoken(live))
            source.clearResults()
            source.refresh(target, requestGeneration = 3)
            assertFalse("seeder" in spoken(source.streamsFor(target).single()))
        } finally {
            source.close()
        }
    }

    @Test fun pickerAndChangedProfileAccessRetireCountsEvenOnTheSameAccount() = runBlocking {
        val target = "tt5698124"
        val row = torrent(""" "last_known_seeders":7""")
        for (startsLocked in listOf(false, true)) {
            var access: Any? = if (startsLocked) null else Any()
            var calls = 0
            val source = TorBoxSearchSource(
                scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
                viewerAccess = { access },
                fetchStreams = { _, _, _, _ ->
                    calls++
                    TorBoxSearch.Result(listOf(row), false, false)
                },
            )
            try {
                source.refresh(target, requestGeneration = 2)
                withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
                val live = source.streamsFor(target).single()
                if (!startsLocked) assertEquals(7, StreamRanking.badgeFacts(live).seeders)
                access = null
                assertNull(StreamRanking.badgeFacts(live).seeders)
                access = Any() // Same account, new picker selection, PIN or kids setting.
                assertNull(StreamRanking.badgeFacts(live).seeders)
                source.clearResults()
                source.refresh(target, requestGeneration = 3)
                assertNull(StreamRanking.badgeFacts(source.streamsFor(target).single()).seeders)
                assertEquals(1, calls)
            } finally {
                source.close()
            }
        }
    }

    @Test fun mountedListRetiresTheSpokenCountAcrossCoalescedSelectionTransitions() = runBlocking {
        val type = ProfileStore::class.java
        val profiles = type.getDeclaredConstructor(android.content.Context::class.java)
            .apply { isAccessible = true }.newInstance(RevisionContext())
        val roster = type.getDeclaredMethod("setProfiles", List::class.java).apply { isAccessible = true }
        val user = UserProfile(id = "fixture", name = "Viewer", avatar = "A")
        val other = user.copy(id = "second")
        fun publish(profile: UserProfile) { roster.invoke(profiles, listOf(profile, other)) }
        publish(user)
        type.getDeclaredMethod("setActiveID", String::class.java).apply { isAccessible = true }.invoke(profiles, user.id)
        val pick = type.getDeclaredMethod("setPickedThisLaunch", Boolean::class.javaPrimitiveType).apply { isAccessible = true }
        pick.invoke(profiles, true)
        val target = "tt5698124"
        val row = torrent(""" "last_known_seeders":7""")
        for (change in listOf("pending", "picker", "kids", "pin")) {
            var calls = 0
            val source = TorBoxSearchSource(
                scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
                viewerAccess = { profiles.preparedPlaybackAccess },
                fetchStreams = { _, _, _, _ ->
                    calls++
                    TorBoxSearch.Result(listOf(row), false, false)
                },
            )
            source.refresh(target, requestGeneration = 2)
            withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
            val held = source.streamsFor(target).single()
            var displayed: Int? = null
            val listener = launch(start = CoroutineStart.UNDISPATCHED) {
                profiles.preparedPlaybackChanges.collect { displayed = StreamRanking.badgeFacts(held).seeders }
            }
            try {
                assertEquals(7, displayed)
                publish(user.copy(name = "Renamed"))
                yield()
                assertEquals(7, displayed)
                // Both changes occur before the collector can run again. The effective user ends unchanged.
                when (change) {
                    "pending" -> { profiles.selectionPending = true; profiles.selectionPending = false }
                    "picker" -> { pick.invoke(profiles, false); pick.invoke(profiles, true) }
                    "kids" -> { publish(user.copy(isKids = true)); publish(user) }
                    "pin" -> { publish(user.copy(pin = "fixture")); publish(user) }
                }
                yield()
                assertNull(change, StreamRanking.badgeFacts(held).seeders)
                assertNull(change, displayed)
                assertEquals(1, calls)
            } finally {
                listener.cancel()
                source.close()
            }
        }
    }

    @Test fun aNewProviderRevisionInvalidatesTheOldCountWithoutRebindingOnReturn() = runBlocking {
        val target = "tt5698124"
        val row = torrent(""" "last_known_seeders":1""")
        val source = TorBoxSearchSource(
            viewerAccess = { this@SourceLimitsTest },
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            fetchStreams = { _, _, _, _ -> TorBoxSearch.Result(listOf(row), false, false) },
        )
        try {
            source.refresh(target, requestGeneration = 2)
            withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
            val live = source.streamsFor(target).single()
            assertTrue("1 seeder" in StreamRanking.badgeFacts(live).facts)
            com.vortx.android.integrations.NativeProviderAccess.accountChanged()
            assertNull(StreamRanking.badgeFacts(live).seeders)
            source.clearResults()
            source.refresh(target, requestGeneration = 3)
            assertNull(StreamRanking.badgeFacts(source.streamsFor(target).single()).seeders)
        } finally {
            source.close()
        }
    }

    @Test fun readyProofRetiresWaitingFactsOnlyForTheCurrentPublicationAndItsCachedCopy() = runBlocking {
        val target = "tt5698123"
        val low = torrent(""" "last_known_seeders":1""")
        var calls = 0
        val source = TorBoxSearchSource(
            viewerAccess = { this@SourceLimitsTest },
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            fetchStreams = { _, _, _, _ ->
                calls++
                TorBoxSearch.Result(listOf(low), rateLimited = false, transportError = false)
            },
        )
        try {
            source.refresh(target, requestGeneration = 2)
            withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
            val epoch = source.epoch
            val afterExpiry = android.os.SystemClock.elapsedRealtime() + SourceLimits.SWARM_WINDOW_MS
            source.expireWaitingEvidence(target, 1, epoch, afterExpiry)
            source.expireWaitingEvidence(target, 2, epoch + 1, afterExpiry)
            source.retireWaitingEvidence("tt9999999", 2, 0, setOf(hash))
            source.retireWaitingEvidence(target, 1, 0, setOf(hash))
            source.retireWaitingEvidence(target, 2, 1, setOf(hash))
            source.retireWaitingEvidence(target, 2, 0, setOf("b".repeat(40)))
            assertEquals(epoch, source.epoch)
            val borrowed = source.streamsFor(target).single()
            assertEquals(low.copy(measurement = null), borrowed.copy(measurement = null))
            assertEquals(1, StreamRanking.badgeFacts(borrowed).seeders)
            source.retireWaitingEvidence(target, 2, 0, setOf(hash))
            assertEquals(epoch + 1, source.epoch)
            assertNull(StreamRanking.badgeFacts(borrowed).seeders)
            assertEquals(low.copy(measurement = null), source.streamsFor(target).single())
            source.clearResults()
            source.refresh(target, requestGeneration = 3)
            assertNull(source.streamsFor(target).single().measurement)
            assertEquals(1, calls)
        } finally {
            source.close()
        }
    }

    @Test fun expiryRevealsHiddenRowsWithoutASecondSearch() = runBlocking {
        val low = torrent(""" "last_known_seeders":120""")
        val observed = requireNotNull((low.measurement as? com.vortx.android.model.SourceMeasurement.Swarm)?.observedMs)
        val target = "tt5698124"
        val source = TorBoxSearchSource(
            viewerAccess = { this@SourceLimitsTest },
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
            fetchStreams = { _, _, _, _ -> TorBoxSearch.Result(listOf(low), false, false) },
        )
        try {
            source.refresh(target, requestGeneration = 1)
            withTimeout(5000L) { while (source.streamsFor(target).isEmpty()) yield() }
            val epoch = source.epoch
            val live = source.streamsFor(target).single()
            assertEquals(120, StreamRanking.badgeFacts(live).seeders)
            source.expireWaitingEvidence(target, 1, epoch, observed + SourceLimits.SWARM_WINDOW_MS - 1)
            assertEquals(epoch, source.epoch)
            source.expireWaitingEvidence(target, 1, epoch, observed + SourceLimits.SWARM_WINDOW_MS)
            assertNull(StreamRanking.badgeFacts(live).seeders)
            assertEquals(epoch + 1, source.epoch)
            assertEquals(low.copy(measurement = null), source.streamsFor(target).single())
        } finally {
            source.close()
        }
    }

    @Test fun bothSettingsRoutesFeedTheSameRankedListAndCacheCheck() {
        fun code(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        assertTrue(code("ui/VortXApp").contains("SourcesSettingsScreen(onBack ="))
        assertTrue(code("ui/tv/TvSettingsScreen").contains("SourcesSettingsScreen(onBack ="))
        assertTrue(code("ui/screens/SourcesSettingsScreen").contains("SourceLimitSettings(store)"))
        val controls = code("ui/screens/SourceLimitSettings")
        for (measure in SourceMeasure.entries) assertTrue(controls.contains("SourceRule(SourceMeasure.${measure.name}"))
        assertTrue(controls.contains("store.saveLimits(viewer, displayed, next)"))
        val prefs = code("sources/SourcePreferences")
        assertTrue(prefs.contains("limits = limits(),"))
        assertTrue(prefs.contains("previous != limits(viewer) || viewer != sourceLimitViewer()"))
        assertTrue(prefs.contains("!PlaybackOwnerEpoch.isCurrent(viewer.token)"))
        val detail = code("ui/viewmodel/DetailViewModel")
        val fold = detail.substringAfter("private fun runCacheCheck(").substringBefore("private fun decorateCached(")
        val confirm = fold.indexOf("torbox.retireWaitingEvidence(contentId, request.generation, credentialRevision, torrentServices.keys)")
        assertTrue(confirm > 0)
        val publicationGuard = fold.substring(0, confirm).substringAfterLast("if (\n")
        for (gate in listOf("sourceRequestFence.accepts(request, sourceSticky.currentProfileId())",
            "episodeId == _selectedEpisodeId.value", "hashes.current()",
            "debridKeys.isCurrent(owner)", "debridKeys.currentCredentialRevision() == credentialRevision",
            "DebridKeys.credentialRevision.value == cacheDisplayRevision", "cacheCheckGate.isCurrent(cacheGeneration)")) {
            assertTrue("Missing cache publication guard $gate", publicationGuard.contains(gate))
        }
        assertTrue(code("engine/SourceListModel").contains("StreamRanking.applyUserFilters(direct, ctx.prefs)"))
        assertTrue(code("torbox/TorBoxSearchSource").contains("checkedTorrents = kind == \"torrents\""))
        assertTrue(code("engine/NativeCatalogRepository").contains("source.copy(nativePlaybackToken = token"))
        assertFalse(code("engine/EngineState").contains("SourceMeasurement"))
    }

    @Test fun invalidBoundsAreInertAndDevicePreferencesStayIsolated() {
        val limits = SourceLimits.EMPTY.change(seeds, true, 5).change(size, false, 4)
        assertEquals(limits, SourceLimits.decode(limits.encoded))
        assertEquals(limits, limits.change(seeds, false, 0))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("garbage"))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("seeds:10:1"))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("seeds:+1:"))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("age:01:"))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("seeds:10:;seeds:1:"))
        assertEquals(SourceLimits.EMPTY, SourceLimits.decode("movie.4000.size:1:8"))
        assertEquals(SourceLimits.EMPTY.change(size, false, 4), SourceLimits.decode("movie.1080.size::4;age:-1:"))
        assertTrue(limits.hasRules("movie", 1080))
        assertFalse(limits.hasRules("episode"))
        assertEquals(SourceLimits.EMPTY, limits.change(seeds, true, null).change(size, false, null))
        assertNull(sourceLimitKey(null, "owner"))
        assertNull(sourceLimitKey("account", null))
        val key = requireNotNull(sourceLimitKey("account", "owner"))
        assertNotEquals(key, sourceLimitKey("other", "owner"))
        assertNotEquals(key, sourceLimitKey("account", "kid"))
        assertFalse(key.contains("account"))
        assertFalse(SettingsBackup.isSyncable(key))
        assertTrue(SourceSettingsRevision.affectsSourceResults(key))
    }
}
