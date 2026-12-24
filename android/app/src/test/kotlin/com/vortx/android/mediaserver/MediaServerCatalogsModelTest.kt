package com.vortx.android.mediaserver

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class MediaServerCatalogsModelTest {

    @Test fun pendingServerPostersReleaseAllSlotsOnCancelWithoutLeakingCredentials() = runBlocking {
        val held = CountDownLatch(1)
        val active = AtomicInteger(0)
        val ready = CompletableDeferred<Unit>()
        val cancelled = AtomicInteger(0)
        val calls = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            assertEquals("v3-cinemeta.strem.io", request.url.host)
            assertTrue(request.url.encodedPath.startsWith("/meta/movie/tt"))
            assertEquals(null, request.url.query)
            assertEquals(setOf("accept"), request.headers.names().map { it.lowercase() }.toSet())
            if (active.incrementAndGet() == 4) ready.complete(Unit)
            val stop = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
            while (!chain.call().isCanceled() && System.nanoTime() < stop && !held.await(5, TimeUnit.MILLISECONDS)) Unit
            if (chain.call().isCanceled()) cancelled.incrementAndGet()
            throw java.io.IOException("synthetic pending cover")
        }.build()
        val seeds = List(12) { com.vortx.android.home.ExternalSeed("tt1000$it", MediaType.MOVIE, "Local") }
        val task = async {
            com.vortx.android.home.ExternalMetadataResolver.resolveServer(seeds, { true }, MediaServerHttp(calls))
        }
        try {
            withTimeout(5_000) { ready.await() }
            assertEquals(4, active.get())
            task.cancel()
            withTimeout(3_000) { task.join() }
            assertEquals(4, active.get())
            assertEquals(4, cancelled.get())
        } finally {
            held.countDown()
        }
    }

    @Test fun oversizedAndRetiredServerLookupsKeepOnlyTheTitle() = runBlocking {
        val fixture = HomeFixture()
        val seeds = listOf(com.vortx.android.home.ExternalSeed("tt10001", MediaType.MOVIE, "Local"))
        for (case in listOf("normal", "retired", "oversized")) {
            var current = true
            val calls = fixture.transport {
                if (case == "retired") current = false
                val padding = if (case == "oversized") " ".repeat(1_048_576) else ""
                200 to """{"meta":{"id":"tt10001","type":"movie","poster":"https://example.invalid/art"}}$padding"""
            }
            val item = com.vortx.android.home.ExternalMetadataResolver.resolveServer(
                seeds, { current }, MediaServerHttp(calls),
            ).single()
            assertEquals("Local", item.name)
            assertEquals(case != "normal", item.serverTitleOnly)
            assertEquals(case == "normal", item.poster != null)
        }
    }

    @Test fun serverCardsAreAdmittedBeforeArtworkAndWorkWithLookupsDisabled() = runBlocking {
        for (enabled in listOf(true, false)) {
            val fixture = HomeFixture()
            val calls = fixture.transport { url ->
                if ("IncludeItemTypes=Movie" !in url) return@transport 200 to "[]"
                200 to """[{"Type":"Movie","Name":"Local","ProviderIds":{"Imdb":"tt1"}}]"""
            }
            var previews = 0
            var lookups = 0
            val result = RepositoryMediaServerCatalogSource.fetchServer(
                fixture.grant, calls, postersAllowed = { enabled }, onTitles = { rails ->
                    val preview = rails.single().items.single()
                    assertEquals("Local", preview.name)
                    assertTrue(preview.serverTitleOnly)
                    assertEquals(0, lookups)
                    previews++
                }
            ) { seeds, current ->
                assertTrue(current())
                assertEquals(1, previews)
                lookups++
                listOf(item(seeds.single().imdb).copy(poster = "https://example.invalid/cover"))
            }
            assertEquals(1, previews)
            assertEquals(if (enabled) 1 else 0, lookups)
            assertEquals(!enabled, result.rails.single().items.single().serverTitleOnly)
        }
    }

    @Test fun disabledDuringLookupIgnoresLatePosters() = runBlocking {
        val fixture = HomeFixture()
        val calls = fixture.transport { url ->
            val type = if ("IncludeItemTypes=Movie" in url) "Movie" else "Series"
            200 to """[{"Type":"$type","Name":"Local","ProviderIds":{"Imdb":"tt1"}}]"""
        }
        var allowed = true
        var lookups = 0
        val response = RepositoryMediaServerCatalogSource.fetchServer(
            fixture.grant, calls, postersAllowed = { allowed },
        ) { _, current ->
            assertTrue(current())
            allowed = false
            assertFalse(current())
            lookups++
            listOf(item("tt1").copy(poster = "https://example.invalid/stale"))
        }
        assertEquals(1, lookups)
        assertEquals(2, response.rails.size)
        assertTrue(response.rails.flatMap { it.items }.all { it.serverTitleOnly && it.poster == null })
    }

    @Test fun previewLosesAccessAndCannotReplaceTheNextGeneration() = runBlocking {
        val source = FakeSource(8L, Result.success(listOf(rail("one"), rail("two"))))
        source.active = setOf("one")
        val model = MediaServerCatalogsModel(source)
        var preview = emptyList<Catalog>()
        source.preview = listOf(rail("one"), rail("two"))
        source.afterFetch = {
            assertEquals(listOf("one"), model.visibleRails(preview).map { it.title })
            source.posters++
            assertTrue(model.visibleRails(preview).isEmpty())
        }
        assertTrue(model.refresh { preview = it }.rails.isEmpty())
        source.afterFetch = null
        source.active = setOf("two")
        val fresh = model.refresh().rails
        assertEquals(listOf("two"), model.visibleRails(fresh).map { it.title })
        assertTrue(model.visibleRails(preview).isEmpty())
        assertEquals(2, source.fetches)
    }

    @Test fun previewDoesNotTemporarilyReplaceAWarmRow() = runBlocking {
        var now = 0L
        val source = FakeSource(1L, Result.success(listOf(rail("one"))))
        val model = MediaServerCatalogsModel(source) { now }
        model.refresh()
        now = 31 * 60_000L
        source.preview = listOf(rail("one"))
        val response = model.refresh { error("Do not flash a title over existing art") }
        assertEquals(1, model.visibleRails(response.rails).size)
    }

    @Test fun fetchedServerPostersMustMatchTheRequestedItemAndType() {
        val seed = com.vortx.android.home.ExternalSeed("tt1", MediaType.MOVIE, "Local")
        fun read(key: String?, type: String?, poster: String?) =
            com.vortx.android.home.ExternalMetadataResolver.serverPoster(seed, org.json.JSONObject()
                .put("id", key).put("type", type).put("name", "External").put("poster", poster))
        val url = "https://example.invalid/art"
        assertEquals(url, read("tt1", "movie", url)?.poster)
        for (bad in listOf(read(null, "movie", url), read("tt1", null, url), read("tt2", "movie", url),
            read("tt1", "series", url), read("tt1", "movie", null), read("tt1", "movie", "file:///local"),
            read("tt1", "movie", "https://name:pass@example.invalid/cover"))) {
            assertEquals(null, bad)
        }
    }


    @Test fun serverLabelsDoNotExposeFilesOrAllowNonAsciiOrUnboundedIds() = runBlocking {
        val fixture = HomeFixture()
        val calls = fixture.transport {
            200 to """[
                {"Type":"Movie","Name":"The Apartment","ProviderIds":{"Imdb":"tt123"}},
                {"Type":"Movie","Name":"file:///private/clip.mp4","ProviderIds":{"Imdb":"tt2"}},
                {"Type":"Movie","Name":"Family cut.MKV","ProviderIds":{"Imdb":"tt3"}},
                {"Type":"Movie","Name":"Name?api_key=secret","ProviderIds":{"Imdb":"tt4"}},
                {"Type":"Movie","Name":"Private.Film.mts","ProviderIds":{"Imdb":"tt5"}},
                {"Type":"Movie","Name":"Secret.3gp?x","ProviderIds":{"Imdb":"tt6"}},
                {"Type":"Movie","Name":"authorization: private","ProviderIds":{"Imdb":"tt7"}},
                {"Type":"Movie","Name":"secret=private","ProviderIds":{"Imdb":"tt8"}},
                {"Type":"Movie","Name":"Name#key=private","ProviderIds":{"Imdb":"tt9"}},
                {"Type":"Movie","Name":"Who Framed Roger Rabbit?","ProviderIds":{"Imdb":"tt10"}},
                {"Type":"Movie","Name":"Love & Thunder","ProviderIds":{"Imdb":"tt11"}},
                {"Type":"Movie","Name":"Private link.STRM","ProviderIds":{"Imdb":"tt12"}},
                {"Type":"Movie","Name":"The Secret: Dare to Dream","ProviderIds":{"Imdb":"tt13"}},
                {"Type":"Movie","Name":"Bad digits","ProviderIds":{"Imdb":"tt१२"}},
                {"Type":"Movie","Name":"Bad length","ProviderIds":{"Imdb":"tt123456789012345678901234567890"}}
            ]"""
        }
        val seeds = RepositoryMediaServerCatalogSource.fetchJellyfin(
            fixture.config, MediaType.MOVIE, fixture.grant.http(calls),
        ).getOrThrow()
        assertEquals(listOf("The Apartment", "tt2", "tt3", "tt4", "tt5", "tt6", "tt7", "tt8", "tt9",
            "Who Framed Roger Rabbit?", "Love & Thunder", "tt12", "The Secret: Dare to Dream"), seeds.map { it.title })
    }

    @Test
    fun `enrichment cannot replace an admitted title or type or append unauthorised items`() {
        val seeds = listOf(com.vortx.android.home.ExternalSeed("tt1", MediaType.MOVIE, "Server title"))
        for (enriched in listOf(emptyList(), listOf(item("tt9")), listOf(item("tt1").copy(type = MediaType.SERIES)))) {
            assertEquals("Server title", admittedServerItems(seeds, enriched).single().name)
        }
        assertEquals(listOf(item("tt1")), admittedServerItems(seeds, listOf(item("tt1"), item("tt9"))))
        assertTrue(admittedServerItems(emptyList(), listOf(item("tt9"))).isEmpty())
    }

    @Test
    fun `disconnected model is dormant`() = runBlocking {
        val source = FakeSource(generation = null)

        assertTrue(MediaServerCatalogsModel(source).refresh().rails.isEmpty())
        assertEquals(0, source.fetches)
    }

    @Test
    fun `successful empty result is cached for thirty minutes`() = runBlocking {
        var now = 1_000L
        val source = FakeSource(3L, Result.success(emptyList()))
        val model = MediaServerCatalogsModel(source) { now }

        model.refresh()
        now += 29 * 60 * 1000L
        model.refresh()

        assertEquals(1, source.fetches)
    }

    @Test
    fun `transient failure retains rails only for the same configuration`() = runBlocking {
        var now = 0L
        val source = FakeSource(4L, Result.success(listOf(rail("a"))))
        val model = MediaServerCatalogsModel(source) { now }
        assertEquals(listOf("a"), model.refresh().rails.map(Catalog::title))

        now += 31 * 60 * 1000L
        source.batch = HomeServerBatch(emptyList(), setOf(rail("a").id))
        assertEquals(listOf("a"), model.refresh().rails.map(Catalog::title))

        source.generation = 5L
        val switched = model.refresh()
        assertTrue(switched.rails.isEmpty())
        assertTrue(switched.changed)
    }

    @Test
    fun `denied server does not keep or cache a formerly authorised library`() = runBlocking {
        var now = 0L
        val source = FakeSource(1L, Result.success(listOf(rail("private"))))
        val model = MediaServerCatalogsModel(source) { now }
        assertTrue(model.refresh().rails.isNotEmpty())
        now += 31 * 60 * 1000L
        source.response = Result.failure(MediaServerProviderException.AuthFailed)
        val denied = model.refresh()
        assertTrue(denied.rails.isEmpty())
        assertTrue(denied.changed)
        model.refresh()
        assertEquals(3, source.fetches)
    }

    @Test
    fun `configuration change during fetch discards the old servers response`() = runBlocking {
        val source = FakeSource(6L, Result.success(listOf(rail("old"))))
        source.afterFetch = { source.generation = 7L }

        val result = MediaServerCatalogsModel(source).refresh()

        assertTrue(result.rails.isEmpty())
        assertFalse(result.changed)
    }

    @Test
    fun `clear during fetch wins and cancellation propagates`() {
        val source = FakeSource(8L, Result.success(listOf(rail("old"))))
        lateinit var model: MediaServerCatalogsModel
        model = MediaServerCatalogsModel(source)
        source.afterFetch = { model.clear() }
        assertTrue(runBlocking { model.refresh() }.rails.isEmpty())

        source.afterFetch = null
        source.failure = CancellationException("stop")
        assertThrows(CancellationException::class.java) { runBlocking { model.refresh() } }
    }

    @Test
    fun `server rails follow external watchlists and replace by prefix`() {
        val rows = listOf(
            Catalog("vortx.home.simklWatchlist", "SIMKL", listOf(item("tt1"))),
            Catalog("addon", "Popular", listOf(item("tt2"))),
            Catalog("${MEDIA_SERVER_CATALOG_PREFIX}stale:movie", "Stale", listOf(item("tt3"))),
        )

        val result = withMediaServerRails(rows, listOf(rail("Fresh")))

        assertEquals(listOf("SIMKL", "Fresh", "Popular"), result.map(Catalog::title))
    }

    @Test
    fun `owner change purges warm rails and revokes a delayed response without config changes`() = runBlocking {
        val source = FakeSource(3L, Result.success(listOf(rail("old"))))
        val model = MediaServerCatalogsModel(source)
        assertEquals("old", model.refresh().rails.single().title)
        com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
        source.response = Result.success(listOf(rail("late")))
        source.afterFetch = { com.vortx.android.player.PlaybackOwnerEpoch.invalidate() }
        assertTrue(model.refresh().rails.isEmpty())
        source.afterFetch = null
        source.response = Result.success(listOf(rail("current")))
        assertEquals("current", model.refresh().rails.single().title)
        assertEquals(3, source.fetches)
    }

    @Test fun refusalDuringEnrichmentAndWarmReadsCannotRepublishOneServerWhileAnotherRemains() = runBlocking {
        val source = FakeSource(4L, Result.success(listOf(rail("A"), rail("B"))))
        source.active = setOf("A", "B")
        val model = MediaServerCatalogsModel(source)
        val started = kotlinx.coroutines.CompletableDeferred<Unit>()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        source.held = { started.complete(Unit); release.await() }
        val result = async { model.refresh() }
        started.await()
        source.active = setOf("B")
        release.complete(Unit)
        val visible = result.await().rails
        assertEquals(listOf("B"), visible.map(Catalog::title))
        assertEquals(listOf("B"), model.refresh().rails.map(Catalog::title))
        source.active = emptySet()
        assertTrue(model.visibleRails(visible).isEmpty())
        assertTrue(model.refresh().rails.isEmpty())
        assertEquals(1, source.fetches)
    }

    @Test fun boundaryKeepsOnlyLiveSiblingsAndForcesRefreshWithoutRevivingOldRows() = runBlocking {
        val source = FakeSource(1L, Result.success(listOf(rail("A"), rail("B"))))
        val model = MediaServerCatalogsModel(source) { 0L }
        val owner = checkNotNull(PlaybackOwnerEpoch.capture())
        val before = model.refresh().rails
        source.active = setOf("B")
        val retained = model.configurationChanged(owner)
        assertEquals(listOf("B"), model.visibleRails(retained).map(Catalog::title))
        assertTrue(model.visibleRails(before).isEmpty())
        source.batch = HomeServerBatch(emptyList(), setOf(rail("B").id))
        assertEquals(retained, model.refresh().rails)
        assertEquals(2, source.fetches)
        source.active = setOf("A", "B")
        assertEquals(retained, model.configurationChanged(owner))
        source.generation = 2L
        assertTrue(model.configurationChanged(owner).isEmpty())
        assertTrue(model.visibleRails(retained).isEmpty())
        source.batch = null
        source.active = setOf("new")
        source.response = Result.success(listOf(rail("new")))
        val fresh = model.refresh().rails
        assertEquals("new", fresh.single().title)
        assertTrue(model.configurationChanged(PlaybackOwnerToken()).isEmpty())
        assertTrue(model.visibleRails(fresh).isEmpty())
    }

    private class HomeFixture(kind: MediaServerKind = MediaServerKind.JELLYFIN) {
        private val bases = listOf("https://first.invalid", "https://second.invalid")
        val config = MediaServerConfig(kind, bases.first(), "fixture", "viewer", UUID.randomUUID(), "Home", bases)
        @Volatile var viewer = PlaybackOwnerToken()
        @Volatile var generation = 4L
        val refusal = CompletableDeferred<Int>()
        val grant = HomeServerGrant(config, generation, viewer, { viewer }, {
            MediaServerRepository.CatalogSnapshot(generation, if (refusal.isCompleted) emptyList() else listOf(config))
        }, { refusal.complete(it) })
        val opens = AtomicInteger()
        fun transport(reply: (String) -> Pair<Int, String>) = MediaServerHttp.client.newBuilder()
            .addInterceptor { chain ->
                opens.incrementAndGet()
                val (code, body) = reply(chain.request().url.toString())
                Response.Builder().code(code).message("fixture").request(chain.request())
                    .protocol(Protocol.HTTP_1_1).body(body.toResponseBody()).build()
            }.build()
    }

    @Test fun recentPagesBoundDecodedBytesWithoutLosingAHealthySiblingOrBorrowingStaleRows() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val fixture = HomeFixture(kind)
            val calls = MediaServerHttp.client.newBuilder().addInterceptor { chain ->
                fixture.opens.incrementAndGet()
                val movie = chain.request().url.query?.contains("IncludeItemTypes=Movie") == true
                val type = if (movie) "Movie" else "Series"
                val card = if (kind == MediaServerKind.PLEX)
                    """{"MediaContainer":{"Metadata":[{"type":"movie","guid":"imdb://tt1"}]}}"""
                else """[{"Type":"$type","ProviderIds":{"Imdb":"tt1"}}]"""
                val size = if (movie || kind == MediaServerKind.PLEX) 1_048_577 else 1_048_576
                val data = okio.Buffer().writeUtf8(card.padEnd(size))
                val body = object : okhttp3.ResponseBody() {
                    override fun contentType(): okhttp3.MediaType? = null
                    override fun contentLength() = -1L
                    override fun source() = data
                }
                Response.Builder().code(200).message("fixture").request(chain.request())
                    .protocol(Protocol.HTTP_1_1).body(body).build()
            }.build()
            if (kind == MediaServerKind.PLEX) {
                val result = RepositoryMediaServerCatalogSource.fetchPlex(
                    fixture.config, MediaType.MOVIE, fixture.grant.http(calls), "fixture")
                assertTrue(result.isFailure)
                assertEquals(1, fixture.opens.get())
            } else {
                val result = RepositoryMediaServerCatalogSource.fetchServer(
                    fixture.grant, calls, postersAllowed = { false })
                assertFalse(result.complete)
                assertTrue(result.transientIds.isEmpty())
                assertEquals(MediaType.SERIES, result.rails.single().items.single().type)
                assertEquals(2, fixture.opens.get())
            }
            assertFalse(fixture.refusal.isCompleted)
        }
    }

    @Test fun refusalRetiresHomeBeforeSiblingCompletesEvenIfRefreshIsCancelled() = runBlocking {
        for (status in listOf(401, 403)) {
            val fixture = HomeFixture()
            val started = CountDownLatch(1)
            val release = CountDownLatch(1)
            val calls = fixture.transport { url ->
                if ("IncludeItemTypes=Movie" in url) {
                    started.countDown()
                    check(release.await(10, TimeUnit.SECONDS))
                    200 to "[]"
                } else {
                    check(started.await(5, TimeUnit.SECONDS))
                    status to ""
                }
            }
            val refresh = async { RepositoryMediaServerCatalogSource.fetchServer(fixture.grant, calls) }
            try {
                assertEquals(status, withTimeout(5_000) { fixture.refusal.await() })
                assertFalse(refresh.isCompleted)
                assertFalse(fixture.grant.current())
            } finally {
                refresh.cancel()
                release.countDown()
                refresh.join()
            }
            assertTrue(refresh.isCancelled)
            assertEquals(2, fixture.opens.get())
        }
    }

    @Test fun cancellationAtResponseCannotSwallowACurrentDenial() = runBlocking {
        val fixture = HomeFixture()
        val request = async(start = CoroutineStart.LAZY) {
            val job = coroutineContext[kotlinx.coroutines.Job]!!
            val calls = fixture.transport {
                job.cancel()
                403 to ""
            }
            RepositoryMediaServerCatalogSource.fetchJellyfin(
                fixture.config, MediaType.MOVIE, fixture.grant.http(calls))
        }
        request.join()
        assertTrue(request.isCancelled)
        assertTrue(fixture.refusal.isCompleted)
        assertEquals(403, fixture.refusal.await())
    }

    @Test fun aRetiredPlexGrantCannotRetryAnotherBaseOrRetireTheNextLogin() = runBlocking {
        for (status in listOf(503, 401, 403)) {
            val fixture = HomeFixture(MediaServerKind.PLEX)
            val calls = fixture.transport {
                fixture.generation++
                status to ""
            }
            val result = RepositoryMediaServerCatalogSource.fetchPlex(
                fixture.config, MediaType.MOVIE, fixture.grant.http(calls), "fixture")
            assertTrue(result.isFailure)
            assertEquals(1, fixture.opens.get())
            assertFalse(fixture.refusal.isCompleted)
        }
        val fixture = HomeFixture()
        fixture.viewer = PlaybackOwnerToken()
        val calls = fixture.transport { 200 to "[]" }
        assertTrue(RepositoryMediaServerCatalogSource.fetchJellyfin(
            fixture.config, MediaType.MOVIE, fixture.grant.http(calls)).isFailure)
        assertEquals(0, fixture.opens.get())
    }

    @Test fun currentPlexGrantCanStillUseTheNextBaseAfterATransientFailure() = runBlocking {
        val fixture = HomeFixture(MediaServerKind.PLEX)
        val calls = fixture.transport { url ->
            if ("first.invalid" in url) 503 to ""
            else 200 to """{"MediaContainer":{"Metadata":[{"type":"movie","guid":"imdb://tt1"}]}}"""
        }
        val seeds = RepositoryMediaServerCatalogSource.fetchPlex(
            fixture.config, MediaType.MOVIE, fixture.grant.http(calls), "fixture").getOrThrow()
        assertEquals("tt1", seeds.single().imdb)
        assertEquals(2, fixture.opens.get())
        assertFalse(fixture.refusal.isCompleted)
    }

    @Test fun eachHomeEnrichmentRequiresTheOriginalGrant() = runBlocking {
        for (retire in listOf(false, true)) {
            val fixture = HomeFixture()
            val calls = fixture.transport { url ->
                val type = if ("IncludeItemTypes=Movie" in url) "Movie" else "Series"
                200 to """[{"Type":"$type","ProviderIds":{"Imdb":"tt1"}}]"""
            }
            var batches = 0
            val result = RepositoryMediaServerCatalogSource.fetchServer(fixture.grant, calls) { _, _ ->
                batches++
                if (retire) fixture.generation++
                emptyList()
            }
            assertEquals(if (retire) 1 else 2, batches)
            assertEquals(if (retire) 0 else 2, result.rails.size)
        }
    }

    @Test fun mixedRepliesKeepOnlyExactTransientRowsUntilTheirOwnGraceExpires() = runBlocking {
        var now = 0L
        val source = FakeSource(4L)
        val servers = List(3) { HomeFixture() }
        val ids = servers.map { it.config.id.toString() }
        source.active = ids.toSet()
        val model = MediaServerCatalogsModel(source) { now }
        suspend fun read(statuses: List<Pair<Int, Int>>): List<String> {
            val pages = servers.mapIndexed { index, fixture ->
                val calls = fixture.transport { url ->
                    val movie = "IncludeItemTypes=Movie" in url
                    val type = if (movie) "Movie" else "Series"
                    when (val status = if (movie) statuses[index].first else statuses[index].second) {
                        -1 -> throw java.net.SocketTimeoutException()
                        -2 -> 200 to "malformed"
                        -3 -> throw IllegalArgumentException()
                        204 -> 200 to "[]"
                        else -> status to """[{"Type":"$type","ProviderIds":{"Imdb":"tt1"}}]"""
                    }
                }
                RepositoryMediaServerCatalogSource.fetchServer(fixture.grant, calls) { _, _ -> emptyList() }
            }
            source.batch = HomeServerBatch.combine(pages)
            return model.refresh().rails.map { it.id.removePrefix(MEDIA_SERVER_CATALOG_PREFIX) }
        }
        val success = 200 to 200
        assertEquals(6, read(List(3) { success }).size)
        now = 31 * 60_000L
        val mixed = listOf(403 to 503, 200 to 204, -1 to 503)
        assertEquals(setOf("${ids[1]}:movie", "${ids[2]}:movie", "${ids[2]}:series"), read(mixed).toSet())
        now = 45 * 60_000L
        val partial = listOf(success, 503 to -2, -1 to -3)
        assertEquals(setOf("${ids[1]}:movie", "${ids[2]}:movie"), read(partial).toSet())
        now = 60 * 60_000L
        assertEquals(listOf("${ids[1]}:movie"), read(partial))
        assertEquals(4, source.fetches)
        now = 61 * 60_000L
        assertTrue(read(listOf(success, -2 to 204, -3 to -1)).isEmpty())
    }

    private class FakeSource(
        var generation: Long?,
        var response: Result<List<Catalog>> = Result.success(emptyList()),
    ) : MediaServerCatalogSource {
        var batch: HomeServerBatch? = null
        var active: Set<String>? = null
        override fun activeServerIds(expectedGeneration: Long) =
            if (generation != expectedGeneration) emptySet() else active ?: answeredIds
        private val answeredIds = mutableSetOf<String>()
        var held: (suspend () -> Unit)? = null
        var fetches = 0
        var afterFetch: (() -> Unit)? = null
        var failure: Throwable? = null

        override fun configurationGeneration(): Long? = generation

        var posters = 0L
        var preview = emptyList<Catalog>()
        override fun posterRevision() = posters
        override suspend fun fetch(expectedGeneration: Long, viewer: PlaybackOwnerToken,
                                   onTitles: (List<Catalog>) -> Unit): Result<HomeServerBatch> {
            fetches += 1
            response.getOrNull()?.mapTo(answeredIds) { it.title }
            if (preview.isNotEmpty()) onTitles(preview)
            held?.invoke()
            failure?.let { throw it }
            afterFetch?.invoke()
            return batch?.let { Result.success(it) } ?: response.map { HomeServerBatch(it) }
        }
    }

    private fun rail(title: String) =
        Catalog("${MEDIA_SERVER_CATALOG_PREFIX}$title:movie", title, listOf(item("tt9")))

    private fun item(id: String) = MetaItem(id, MediaType.MOVIE, id)
}
