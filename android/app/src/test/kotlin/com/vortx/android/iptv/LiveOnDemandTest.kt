package com.vortx.android.iptv

import com.vortx.android.assertDiagnosticOmits
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.engine.EngineState
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

internal object LiveShelfFixture {
    const val a = "https://a.invalid/private/manifest.json"
    const val b = "https://b.invalid/secret/manifest.json"
    val owner = ContinueWatchingOwner("viewer", "slot", "account.viewer", true, 1)
    fun provider(base: String, extra: JSONObject = JSONObject()): InstalledAddon {
        val types = listOf("tv", "movie", "series")
        val manifest = extra.put("resources", JSONArray(listOf("meta", "stream")))
            .put("types", JSONArray(types)).put("catalogs", JSONArray(types.map { JSONObject().put("type", it).put("id", "main") }))
        return InstalledAddon(base, "Provider", hasCatalogs = true, providesMeta = true, providesStreams = true,
            rawDescriptorJson = JSONObject().put("transportUrl", base).put("manifest", manifest).toString())
    }
    fun row(base: String, type: String, vararg items: JSONObject): Catalog {
        val request = JSONObject().put("base", base).put("path", JSONObject().put("type", type).put("id", "main"))
        val page = JSONObject().put("request", request).put("content", JSONObject().put("type", "Ready")
            .put("content", JSONArray(items.toList())))
        return EngineState.parseCatalogs(JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page)))
            .toString()).single().copy(hasNextPage = false)
    }
    fun item(id: String, type: String = "movie", title: String = "North") =
        JSONObject().put("type", type).put("id", id).put("name", title).put("releaseInfo", "2024")
    class Storage : LiveTVStorage {
        val saved = mutableMapOf<String, String>()
        var fail = false
        override fun read(key: String) = saved[key]
        override fun keys(prefix: String) = saved.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun write(key: String, value: String?) {
            if (value == null) saved.remove(key) else saved[key] = value
        }
        override fun writeStationChanges(changes: Map<String, String?>) = !fail && super.writeStationChanges(changes)
        override fun clear() = saved.clear()
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class LiveOnDemandTest {
    private val a = LiveShelfFixture.a
    private val b = LiveShelfFixture.b
    private val owner = LiveShelfFixture.owner
    private val providers = listOf(LiveShelfFixture.provider(a), LiveShelfFixture.provider(b))
    private val films = listOf(a, b).map { base ->
        LiveShelfFixture.row(base, "movie", LiveShelfFixture.item("tt1234567"), LiveShelfFixture.item("local"))
    }
    private val shows = LiveShelfFixture.row(a, "series", LiveShelfFixture.item("tt1234567", "series", "South"))
    private val live = LiveShelfFixture.row(a, "tv", LiveShelfFixture.item("station", "tv", "Channel"))
    private fun shelf(rows: List<Catalog> = films + shows, installed: List<InstalledAddon> = providers,
                      policy: LiveLockRules = LiveLockRules()) = LiveOnDemandIndex(rows, listOf(live), installed, policy)

    @Test fun deniedHintsAndAliasesStayBlockedForAllSupportedSpellings() {
        fun visible(row: JSONObject) = shelf(listOf(LiveShelfFixture.row(a, "movie", row))).titles().isNotEmpty()
        fun movie() = LiveShelfFixture.item("tt1234567")
        assertTrue(visible(movie().put("name", "North &amp; South")))
        for (key in listOf("behaviorHints", "behavior_hints", "behaviourHints", "behaviour_hints")) {
            val denied = JSONObject().put(key, JSONObject().put("allowPlayback", false))
            assertFalse(LivePublicationAccess.permits(denied, onDemand = true))
            assertFalse(visible(movie().put(key, denied.getJSONObject(key))))
            assertFalse(visible(movie().put(key, JSONObject().put("defaultVideoId", "station"))))
        }
        for (value in listOf(JSONObject(), "North token=example", "North api_key=example",
            "North\u202E", "https&colon;&sol;&sol;example.invalid")) {
            assertFalse(visible(movie().put("name", value)))
        }
    }

    @Test fun onlyExactTypedPublicEvidenceGroupsAndSplittingPreservesAllOriginalRoutes() {
        val index = shelf()
        val titles = index.titles()
        assertEquals(4, titles.size)
        val joined = titles.single { it.offers.size == 2 }
        assertSame(films.first().items.first(), joined.offers.first().item)
        assertSame(films.last().items.first(), joined.offers.last().item)
        assertEquals(2, joined.offers.map { it.key }.distinct().size)
        assertEquals(3, index.titles(query = "nor", type = MediaType.MOVIE).size)
        assertEquals("South", index.titles(type = MediaType.SERIES).single().offers.single().item.name)
        val split = requireNotNull(joined.association)
        val separated = index.titles(setOf(split))
        assertEquals(5, separated.size)
        assertEquals(2, separated.count { it.association == split && it.separated })
        assertEquals(titles.map { it.key }, index.titles(emptySet()).map { it.key })
        val conflict = LiveShelfFixture.row(b, "movie", LiveShelfFixture.item("tt1234567").put("releaseInfo", "2001"))
        assertTrue(shelf(listOf(films.first(), conflict)).titles().all { it.offers.size == 1 })
    }

    @Test fun conflictingLabelsMissingYearsAndMalformedNamespaceIdsCannotLink() {
        fun joined(id: String, title: String = "North", year: String? = "2024") = shelf(listOf(
            LiveShelfFixture.row(a, "movie", LiveShelfFixture.item(id)),
            LiveShelfFixture.row(b, "movie", LiveShelfFixture.item(id, title = title).put("releaseInfo", year))
        )).titles().size == 1
        assertTrue(joined("tmdb:987", "NORTH"))
        assertFalse(joined("tt1234567", "Other"))
        assertFalse(joined("tt1234567", year = null))
        assertFalse(joined("tmdb:0"))
        assertFalse(joined("tmdb:987:1:1"))
        assertFalse(joined("tt0000000"))
        assertFalse(joined("tt123456"))
        assertFalse(joined("tt1234567", year = "2024 nonsense"))
    }

    @Test fun unknownMovieFallbackEventsScheduledPrivateAmbiguousAndRevokedRowsCannotEnter() {
        val doubtful = LiveShelfFixture.row(a, "movie",
            LiveShelfFixture.item("unknown", "documentary"), LiveShelfFixture.item("miss").also { it.remove("type") },
            LiveShelfFixture.item("sport", "sports"), LiveShelfFixture.item("live").put("isLive", true),
            LiveShelfFixture.item("station"), LiveShelfFixture.item("blocked").put("private", true),
            LiveShelfFixture.item("mismatch", "series"), LiveShelfFixture.item("event").put("hasScheduledVideos", true))
        assertTrue(shelf(listOf(doubtful)).titles().isEmpty())
        val first = films.first()
        val station = LiveStationBoard(listOf(live)).channels.first()
        val locks = LiveLockRules().withPlaylist(guideDigest(a),
            LivePlaylistLocks().toggleChannel(station.copy(id = "tt1234567")))
        assertEquals(listOf("local"), shelf(listOf(first), policy = locks).titles().map { it.offers.single().item.id })
        for (bad in listOf(first.copy(type = null), first.copy(id = "$b|movie|main"),
            first.copy(id = "$a|movie|absent"), first.copy(items = first.items.map { it.copy(serverTitleOnly = true) }))) {
            assertTrue(shelf(listOf(bad)).titles().isEmpty())
        }
        assertTrue(shelf(listOf(first, first)).titles().isEmpty())
        assertTrue(shelf(listOf(first), providers + providers.first()).titles().isEmpty())
        assertTrue(shelf(listOf(first), listOf(providers.first().copy(isDisabled = true))).titles().isEmpty())
        val raw = JSONObject(providers.first().rawDescriptorJson)
        raw.getJSONObject("manifest").put("resources", JSONArray().put("meta")
            .put(JSONObject().put("name", "stream").put("types", JSONArray(listOf("tv")))))
        assertTrue(shelf(listOf(first), listOf(providers.first().copy(rawDescriptorJson = raw.toString()))).titles().isEmpty())
    }

    @Test fun denialsSurviveDiscoveryPagingAndFreshProviderMetadata() {
        val choice = LiveStationSelection(owner, LiveGuideChannel("one", "movie", "North", null, a), onDemand = true) { true }
        assertTrue(choice.acceptsVodMetadata(LiveShelfFixture.item("one")))
        assertFalse(choice.acceptsVodMetadata(LiveShelfFixture.item("one", title = "Other")))
        for ((field, value) in listOf("allowPlayback" to false, "isLive" to 1, "private" to true,
            "rights" to JSONObject().put("playbackAllowed", false), "hidden" to true)) {
            val denied = LiveShelfFixture.item("one").put(field, value)
            assertFalse(field, choice.acceptsVodMetadata(denied))
            val row = LiveShelfFixture.row(a, "movie", LiveShelfFixture.item("one"), denied)
            assertTrue(field, shelf(listOf(row)).titles().isEmpty())
        }
    }

    @Test fun explicitlyOnDemandCardsInsideAChannelRowNeverBecomeGuideStations() {
        val mixed = LiveShelfFixture.row(a, "tv", LiveShelfFixture.item("1", "tv"),
            LiveShelfFixture.item("film"), LiveShelfFixture.item("series", "series"), LiveShelfFixture.item("event", "event"))
        assertEquals(listOf("1", "event"), LiveStationBoard(listOf(mixed)).channels.map { it.id })
    }

    @Test fun yearOrTitleDisagreementInAPagedReplyCannotConfirmAnAssociation() {
        val later = LiveShelfFixture.row(a, "movie", LiveShelfFixture.item("tt1234567").put("releaseInfo", "2023"))
        val paged = films.first().copy(items = com.vortx.android.home.mergeHomePreviews(films.first().items, later.items))
        assertTrue(shelf(listOf(paged, films[1])).titles().all { it.offers.size == 1 })
    }

    @Test fun providerInfoUsesOnlyReportedTypedValuesAndDropsConflictingOrPrivateFields() {
        val info = JSONObject("""{"user_info":{"max_connections":"5","active_cons":0,"reserved_connections":2,
            "status":"Active","exp_date":"1800000000","allowed_output_formats":["ts","m3u8","https://private"],
            "username":"secret","password":"secret"}}""")
        val report = requireNotNull(LiveProviderReport.read(info))
        assertEquals(5, report.maximum)
        assertEquals(0, report.active)
        assertEquals(2, report.reserved)
        assertEquals("active", report.status)
        assertEquals(setOf("TS", "HLS"), report.formats)
        assertEquals(1_800_000_000_000L, report.expiryMillis)
        assertDiagnosticOmits(report, "secret")
        val bad = JSONObject("""{"max_connections":false,"active_cons":-1,"status":"https://private",
            "reservedConnections":"-2","exp_date":0,"allowed_output_formats":["token"]}""")
        assertNull(LiveProviderReport.read(bad))
        assertNull(LiveProviderReport.read(info.put("maxConnections", 4))?.maximum)
        assertNull(LiveProviderReport.read(JSONObject()))
    }

    @Test fun accountReportRecognisesSupportedTransportAndExpiryAliasesWithoutGuessingUnits() {
        val source = JSONObject("""{"accountStatus":"trial","supportedTransports":["mpeg-ts","mpd","rtmp"],
            "expires_at":"1800000000","reservedConnections":0}""")
        val report = requireNotNull(LiveProviderReport.read(source))
        assertEquals("trial", report.status)
        assertEquals(setOf("TS", "DASH", "RTMP"), report.formats)
        assertEquals(1_800_000_000_000L, report.expiryMillis)
        assertEquals(0, report.reserved)
        assertNull(LiveProviderReport.read(source.put("expiresAt", "2020-01-01T00:00:00Z"))?.expiryMillis)
    }

    @Test fun sourceChoiceCannotFallBackAfterProviderRemovalBoardOrViewerChange() = runTest {
        val updates = MutableStateFlow(HomeUpdate(films + shows + live, profileId = owner.profileId, owner = owner))
        var current = owner
        var access = true
        var permitted = true
        var installed = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = current
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (permitted) rows else emptyList())
            override suspend fun addonManagementSnapshot() = Result.success(AddonManagementSnapshot(providers) { action ->
                if (installed) action()
                installed
            })
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val board = vm.state.value as UiState.Success
        assertEquals(listOf(live), board.data)
        val page = requireNotNull(vm.onDemandPage(board, owner) { access })
        val film = page.index.titles().first().offers.last()
        val series = page.index.titles(type = MediaType.SERIES).single().offers.single()
        assertNull(vm.channelVisit(film.item, 2))
        assertNull(vm.channelVisit(film.item.copy(), 2, film.key))
        val visit = requireNotNull(vm.channelVisit(film.item, 2, film.key))
        assertTrue(vm.admitsChannel(visit, film.item))
        val selected = requireNotNull(visit.selectionFor(2, film.item))
        assertTrue(selected.onDemand && selected.exclusive)
        assertEquals(listOf(b), selected.providers(listOf(a, b), owner, film.item.type, film.item.id) { it })
        assertTrue(selected.providers(listOf(a), owner, film.item.type, film.item.id) { it }.isEmpty())
        assertTrue(selected.providers(listOf(a, b, b), owner, film.item.type, film.item.id) { it }.isEmpty())
        assertNull(visit.selectionFor(2, films.first().items.first()))
        val show = requireNotNull(vm.channelVisit(series.item, 4, series.key))
        assertSame(show.station, show.selectionFor(4, series.item))
        assertFalse(vm.admitsChannel(visit, series.item))
        permitted = false
        assertFalse(vm.admitsChannel(visit, film.item))
        permitted = true
        installed = false
        assertNull(vm.channelVisit(film.item, 2, film.key))
        installed = true
        current = owner.copy(revision = 2)
        assertFalse(visit.current())
        current = owner
        access = false
        assertNull(vm.channelVisit(film.item, 2, film.key))
        access = true
        updates.value = updates.value.copy(rows = listOf(live), sequence = 1)
        runCurrent()
        assertFalse(visit.current())
        assertNull(vm.channelVisit(film.item, 2, film.key))
    }

    @Test fun correctionsSurviveReopeningOnlyInTheOriginalViewerScope() {
        val storage = LiveShelfFixture.Storage()
        val live = LiveTVPreferences(storage, owner.profileId, 0) { "viewer" }
        val state = live.state.value
        val split = setOf(requireNotNull(shelf().titles().first().association))
        assertFalse(live.saveVodSplits(state, owner, emptySet(), split) { false })
        assertTrue(live.saveVodSplits(state, owner, emptySet(), split) { true })
        assertFalse(live.saveVodSplits(state, owner, emptySet(), emptySet()) { true })
        assertEquals(split, live.vodSplits(state, owner) { true })
        assertFalse(storage.saved.values.any { "tt1234567" in it || "manifest" in it })
        assertTrue(live.saveVodSplits(state, owner, split, emptySet()) { true })
        live.bind("next")
        assertNull(live.vodSplits(state, owner) { true })
    }
}
