package com.vortx.android.mediaserver

import androidx.compose.runtime.mutableStateOf
import com.vortx.android.integrations.FakeCredentialStore
import com.vortx.android.integrations.ResumeDecision
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.ControlSheet
import com.vortx.android.player.JellyfinProgressChoice
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerSourceSwitchCoordinator
import com.vortx.android.player.PlayerState
import com.vortx.android.player.jellyfinProgressPick
import java.util.UUID
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The real private selection, reader and player choices. The interceptor never resolves a host. */
class JellyfinProgressTest {
    private val base = "https://server.invalid/prefix"
    private val user = "11111111111111111111111111111111"
    private val other = "22222222222222222222222222222222"
    private val id = "33333333333333333333333333333333"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, "private-secret", user,
        UUID.randomUUID(), "Server", listOf(base))
    private val duration = 7200000L
    private val hit = MediaServerHit(config.kind, id, "Fixture", "movie", "mkv", 1080,
        requireNotNull(JellyfinProvider(config).streamUrl(id, id, "mkv")), config.id, config.displayName,
        8000000000L, "fixture.mkv", mediaSourceId = id, editionId = id, partId = id, mediaSourceCount = 1,
        durationMs = duration, itemVersion = "rev1")
    private var owner = true
    private var mounted = true
    private val switches = PlayerSourceSwitchCoordinator()
    private val outer = switches.replaceOuterSession()
    private var player: PlayerState? = PlayerState(positionMs = 600000L, durationMs = duration,
        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
    private val seeks = mutableListOf<Long>()
    private val requests = mutableListOf<Request>()
    private val denied = mutableListOf<Int>()
    private var code = 200
    private var response = page().toString()
    private var beforeReply: () -> Unit = {}
    private var projectRequestedFields = false
    private var serve: ((Request) -> String)? = null
    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No DNS in progress fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        requests.add(request)
        beforeReply()
        val body = serve?.invoke(request) ?: if (!projectRequestedFields) response else {
            val fields = request.url.queryParameter("Fields").orEmpty().split(',')
            page { item, _, _ ->
                item.put("Name", "Fixture").put("ProviderIds", JSONObject().put("Imdb", "tt123"))
                for (field in listOf("ProviderIds", "MediaSources", "Etag", "PlayAccess")) {
                    if (field !in fields) item.remove(field)
                }
                if (request.url.queryParameter("EnableUserData") != "true") item.remove("UserData")
            }.toString()
        }
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(code).message("fixture")
            .header("Location", "https://other.invalid/never")
            .body(body.toResponseBody()).build()
    }.build()

    private fun page(change: (JSONObject, JSONObject, JSONObject) -> Unit = { _, _, _ -> }): JSONObject {
        val data = JSONObject().put("ItemId", id).put("Played", false)
            .put("LastPlayedDate", "2021-04-05T11:00:00Z").put("PlaybackPositionTicks", 18000009999L)
        val source = JSONObject().put("Id", id).put("Size", hit.sizeBytes).put("Container", "mkv")
            .put("Path", "/private/fixture.mkv").put("RunTimeTicks", duration * 10000L)
        val item = JSONObject().put("Type", "Movie").put("Id", id).put("Etag", "rev1").put("PlayAccess", "Full")
            .put("RunTimeTicks", duration * 10000L).put("UserData", data).put("MediaSources", JSONArray().put(source))
        change(item, source, data)
        return JSONObject().put("Items", JSONArray().put(item)).put("TotalRecordCount", 1)
    }

    private fun mount(link: MediaServerConfig = config, file: MediaServerHit = hit): MediaServerPlayback {
        val selected = MediaServerSelection(link, file, { owner }, { denied.add(it) }, calls)
        return selected.resolve(selected.row.copy(nativePlaybackToken = "selected")) { mounted }
            .playbackLease as MediaServerPlayback
    }

    private fun choice(lease: MediaServerPlayback) = JellyfinProgressChoice(lease, { player },
        { switches.captureSourceWitness(outer) }, { seeks.add(it) })

    private suspend fun checkOnce(choice: JellyfinProgressChoice) = coroutineScope {
        assertTrue(choice.check(this))
        assertFalse(choice.check(this))
    }

    @Test fun queuedMorePickCannotReadProgressAfterBackOrAnotherSheetOpens() = runBlocking {
        mount().use { lease ->
            val menu = choice(lease)
            val sheet = mutableStateOf(ControlSheet.MORE)
            val opened = mutableListOf<ControlSheet>()
            fun open(target: ControlSheet) {
                opened.add(target)
                sheet.value = target
            }
            coroutineScope {
                val pick = jellyfinProgressPick(sheet, menu, this, ::open)
                for (replacement in listOf(ControlSheet.NONE, ControlSheet.JELLYFIN_TEXT, ControlSheet.SOURCES)) {
                    sheet.value = replacement
                    pick()
                    assertEquals(replacement, sheet.value)
                    assertFalse(menu.loading)
                }
            }
            assertTrue(opened.isEmpty())
            assertTrue(requests.isEmpty())
            sheet.value = ControlSheet.MORE
            coroutineScope {
                val pick = jellyfinProgressPick(sheet, menu, this, ::open)
                pick()
                pick()
            }
            assertEquals(listOf(ControlSheet.JELLYFIN_PROGRESS), opened)
            assertEquals(1, requests.size)
            assertNotNull(menu.preview())
            menu.dismiss()
        }
    }

    @Test fun oneExplicitReadAndSeparateSeekPreserveExistingStartChoices() = runBlocking {
        mount().use { lease ->
            for (start in listOf(0L, 600000L, 1200000L, 2400000L)) {
                player = player!!.copy(positionMs = start)
                val menu = choice(lease)
                val count = requests.size
                assertTrue(menu.available())
                assertEquals(count, requests.size)
                checkOnce(menu)
                assertEquals(count + 1, requests.size)
                val request = requests.last()
                assertEquals("GET", request.method)
                assertEquals("server.invalid", request.url.host)
                assertEquals("/prefix/Items", request.url.encodedPath)
                assertEquals(listOf(user), request.url.queryParameterValues("UserId"))
                assertEquals(listOf(id), request.url.queryParameterValues("Ids"))
                assertEquals("true", request.url.queryParameter("EnableUserData"))
                assertEquals("MediaSources,Etag,PlayAccess", request.url.queryParameter("Fields"))
                assertEquals(listOf(config.accessHeaders().getValue("Authorization")), request.headers.values("Authorization"))
                assertFalse(request.url.toString().contains(config.apiKey))
                assertNull(request.body)
                val receipt = requireNotNull(menu.preview())
                assertFalse(receipt.watched)
                assertEquals(1800000L, receipt.positionMs)
                assertEquals(2021, receipt.lastPlayed!!.atZone(java.time.ZoneOffset.UTC).year)
                assertEquals(start, player!!.positionMs)
                assertTrue(seeks.isEmpty())
                menu.choose(receipt, start)
                menu.choose(receipt, start)
                assertEquals(listOf(1800000L), seeks)
                seeks.clear()
                assertNull(menu.preview())
            }
        }
    }

    @Test fun playableFallbacksAndForeignEpisodesCannotBindHistoryOrTrakt() = runBlocking {
        val series = "4".repeat(32)
        val title = "tt123456"
        val provider = JellyfinProvider(config, MediaServerHttp(calls))
        val context = PlaybackContext(PlaybackContext.Owner("owner", true), title, "$title:3:2", "series", 3, 2,
            "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
        var parent: Int? = 3
        var show = series
        var seriesCount = 1
        var episodeCount = 1
        serve = { request ->
            if (request.url.queryParameter("IncludeItemTypes") == "Series") {
                val row = JSONObject().put("Type", "Series").put("Id", series)
                    .put("ProviderIds", JSONObject().put("Imdb", title))
                JSONObject().put("TotalRecordCount", seriesCount).put("Items", JSONArray().put(row)).toString()
            } else page { row, _, _ -> row.put("Type", "Episode").put("SeriesId", show)
                .put("ParentIndexNumber", parent).put("IndexNumber", 2) }
                .put("TotalRecordCount", episodeCount).toString()
        }
        suspend fun selection() = provider.editionsByImdb(title, 3, 2).single()
        seriesCount = 2
        assertNull(selection().progressTitle)
        seriesCount = 1
        episodeCount = 1001
        val unproven = selection()
        assertNull(unproven.progressTitle)
        episodeCount = 1
        val exact = selection()
        mount(file = exact).use { lease ->
            lease.bindProgress(context)
            assertTrue(lease.ownsProgress(context))
            assertTrue(checkNotNull(lease.checkProgress(duration) { true }).exactTitle)
            show = other
            assertFalse(checkNotNull(lease.checkProgress(duration) { true }).exactTitle)
        }
        // Refuse contradictory discoveries altogether. A retained partial typed file
        // from before either change still cannot bind a position or watched mark.
        for (foreignParent in listOf(true, false)) {
            show = if (foreignParent) other else series
            parent = if (foreignParent) 3 else null
            assertTrue(provider.editionsByImdb(title, 3, 2).isEmpty())
            mount(file = unproven).use { lease ->
                lease.bindProgress(context)
                assertFalse(lease.ownsProgress(context))
                assertFalse(checkNotNull(lease.checkProgress(duration) { true }).exactTitle)
            }
        }
        parent = 3
        for (wrong in listOf(context.copy(videoId = "tt111111"), context.copy(season = 2),
            context.copy(episode = 3), context.copy(contentId = "tt999999"))) {
            mount(file = exact).use { lease ->
                lease.bindProgress(wrong)
                assertFalse(lease.ownsProgress(wrong))
            }
        }
        serve = { page { row, _, _ -> row.put("Name", "Fixture") }.toString() }
        val fallback = provider.editionsByTitle("Fixture", null, null, null, title).single()
        assertNull(fallback.progressTitle)
        serve = { page { row, _, _ -> row.put("ProviderIds", JSONObject().put("Imdb", title)) }.toString() }
        val movie = provider.editionsByImdb(title, null, null).single()
        assertEquals(title, movie.progressTitle)
        mount(file = movie).use { lease ->
            assertTrue(checkNotNull(lease.checkProgress(duration) { true }).exactTitle)
            serve = { page { row, _, _ -> row.put("ProviderIds", JSONObject().put("Imdb", "tt111111")) }.toString() }
            assertFalse(checkNotNull(lease.checkProgress(duration) { true }).exactTitle)
        }
    }

    @Test fun resumedComparisonMustRecheckBothSourcesAndNeverMovesThePlayerOrPosts() = runBlocking {
        val title = "tt123456"
        val context = PlaybackContext(PlaybackContext.Owner("owner", true), title, title, "movie",
            null, null, "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
        var ticks = 18_000_000_000L
        var access = true
        serve = { req ->
            if (req.url.encodedPath == "/prefix/Users/Me") JSONObject().put("Id", user).put("Policy", JSONObject()
                .put("IsDisabled", false).put("EnableAllDevices", true).put("EnableMediaPlayback", access)).toString()
            else page { row, _, data ->
                row.put("ProviderIds", JSONObject().put("Imdb", title))
                data.put("PlaybackPositionTicks", ticks)
            }.toString()
        }
        val storage = FakeCredentialStore()
        var reads = 0
        var live = true
        var permission = true
        var playbackId = 942L
        var progress = "16.66667"
        suspend fun open(backing: FakeCredentialStore, use: suspend (JellyfinProgressChoice) -> Unit) {
            mount(file = hit.copy(progressTitle = title)).use { lease ->
                lease.bindProgress(context)
                val menu = JellyfinProgressChoice(lease, { player }, { switches.captureSourceWitness(outer) }, { seeks.add(it) }, context)
                checkOnce(menu)
                coroutineScope {
                    menu.compare(this, checkNotNull(menu.preview()), { live }, { live },
                        ResumeDecision.Access { pair, change, current ->
                            pair.resolve(backing, "account", "grant", change, current)
                        }, { live && permission }) { request, current ->
                            reads++
                            assertTrue(current())
                            assertNull(request.body)
                            request.read(200, """[{"id":$playbackId,"type":"movie","movie":{"ids":{"imdb":"tt123456"}},"progress":$progress,"paused_at":"2024-01-01T00:00:00Z"}]""")
                        }
                }
                use(menu)
                menu.dismiss()
            }
        }
        open(storage) { menu ->
            val review = checkNotNull(menu.resumeReview())
            assertNull(review.choice)
            coroutineScope { repeat(2) { menu.resolve(this, review, ResumeDecision.Source.TRAKT) } }
            assertEquals(2, reads)
            assertEquals(ResumeDecision.Source.TRAKT, menu.resumeReview()?.choice)
        }
        // Do not collapse different remote observations to the same rendered millisecond.
        ticks++
        open(storage) { assertNull(checkNotNull(it.resumeReview()).choice) }
        ticks--
        progress = "16.666671"
        open(storage) { assertNull(checkNotNull(it.resumeReview()).choice) }
        progress = "16.66667"
        open(storage.reopen()) { menu ->
            val original = checkNotNull(menu.resumeReview())
            assertEquals(ResumeDecision.Source.TRAKT, original.choice)
            playbackId++
            coroutineScope { menu.resolve(this, original, ResumeDecision.Source.JELLYFIN) }
            assertNull(menu.resumeReview())
            assertTrue(menu.changed)
            playbackId--
        }
        open(storage) { menu ->
            val original = checkNotNull(menu.resumeReview())
            assertEquals(ResumeDecision.Source.TRAKT, original.choice)
            val held = checkNotNull(menu.preview())
            ticks = 8_000_000_000L
            coroutineScope { menu.resolve(this, original, ResumeDecision.Source.JELLYFIN) }
            assertNull(menu.resumeReview())
            assertTrue(menu.changed)
            menu.choose(held, 600000L)
            menu.restart(held, 600000L)
            assertTrue(seeks.isEmpty())
        }
        open(storage) { menu ->
            val original = checkNotNull(menu.resumeReview())
            assertNull(original.choice)
            live = false
            coroutineScope { menu.resolve(this, original, ResumeDecision.Source.TRAKT) }
            assertNull(menu.resumeReview())
        }
        live = true
        ticks = 18_000_000_000L
        playbackId = 0L
        open(storage) { menu ->
            assertNull(menu.resumeReview())
            assertNotNull(menu.traktPreview())
        }
        playbackId = 942L
        access = false
        open(storage) { menu ->
            assertNull(menu.resumeReview())
            assertNull(menu.traktPreview())
            assertTrue(menu.changed)
        }
        assertTrue(seeks.isEmpty())
        assertEquals(600000L, player!!.positionMs)
        access = true
        open(storage.reopen()) { menu ->
            val memory = checkNotNull(menu.resumeReview())
            val preview = checkNotNull(menu.preview())
            val pause = checkNotNull(menu.traktPreview())
            assertTrue(seeks.isEmpty())
            permission = false
            val prior = reads
            menu.chooseSaved(memory, preview, pause, 600000L)
            menu.chooseTrakt(pause, 600000L)
            coroutineScope { menu.resolve(this, memory, ResumeDecision.Source.JELLYFIN) }
            assertEquals(prior, reads)
            assertTrue(seeks.isEmpty())
            permission = true
            repeat(2) { menu.chooseSaved(memory, preview, pause, 600000L) }
            assertEquals(listOf(1200000L), seeks)
        }
        assertTrue(requests.all { it.method == "GET" })
    }

    @Test fun tenTwentyThirtyAndRestartAreSeparateChoicesBoundToLiveViewerAndDirection() = runBlocking {
        response = page { row, _, _ -> row.put("ProviderIds", JSONObject().put("Imdb", "tt123456")) }.toString()
        mount(file = hit.copy(progressTitle = "tt123456")).use { lease ->
            val context = PlaybackContext(PlaybackContext.Owner("owner", true), "tt123456", "tt123456", "movie",
                null, null, "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
            assertFalse(lease.ownsProgress(context))
            lease.bindProgress(context)
            assertFalse(lease.ownsProgress(context.copy()))
            val menu = JellyfinProgressChoice(lease, { player }, { switches.captureSourceWitness(outer) }, { seeks.add(it) }, context)
            var admitted = true
            var reads = 0
            suspend fun compare(retire: Boolean = false) = coroutineScope {
                val server = requireNotNull(menu.preview())
                repeat(2) {
                    menu.compare(this, server, { admitted }, { admitted }) { request, current ->
                        reads++
                        assertTrue(current())
                        assertNull(request.body)
                        if (retire) admitted = false
                        request.read(200, """[{"type":"movie","movie":{"ids":{"imdb":"tt123456"}},"progress":16.66667,"paused_at":"2024-01-01T00:00:00Z"}]""")
                    }
                }
            }
            checkOnce(menu)
            assertEquals(0, reads)
            assertEquals(600000L, player!!.positionMs)
            assertEquals(1800000L, menu.preview()!!.positionMs)
            compare()
            assertEquals(1, reads)
            val trakt = requireNotNull(menu.traktPreview())
            assertEquals(1200000L, trakt.positionMs)
            assertTrue(seeks.isEmpty())
            player = player!!.copy(positionMs = 1300000)
            menu.chooseTrakt(trakt, 600000)
            assertTrue(seeks.isEmpty())
            admitted = false
            menu.chooseTrakt(trakt, 1300000)
            assertTrue(seeks.isEmpty())
            assertNull(menu.traktPreview())
            admitted = true
            assertNull(menu.traktPreview())
            menu.dismiss()
            checkOnce(menu)
            compare(retire = true)
            assertNull(menu.traktPreview())
            menu.dismiss()
            admitted = true
            checkOnce(menu)
            compare()
            val active = requireNotNull(menu.traktPreview())
            menu.chooseTrakt(trakt, 1300000)
            menu.chooseTrakt(active, 1300000)
            menu.chooseTrakt(active, 1300000)
            assertEquals(listOf(1200000L), seeks)
            checkOnce(menu)
            val offered = requireNotNull(menu.preview())
            menu.restart(offered, 1300000)
            menu.restart(offered, 1300000)
            assertEquals(listOf(1200000L, 0L), seeks)
            assertEquals(3, reads)
        }
    }

    @Test fun incompleteOrMalformedDiscoveryCanPlayButCannotBindHistory() = runBlocking {
        fun movie() = page { row, _, _ ->
            row.put("Name", "Fixture").put("ProviderIds", JSONObject().put("Imdb", "tt1234567"))
        }
        val resolver = JellyfinProvider(config, MediaServerHttp(calls))
        suspend fun discovered(payload: JSONObject): MediaServerHit {
            response = payload.toString()
            return resolver.editionsByImdb("tt1234567", null, null).single()
        }
        assertEquals("tt1234567", discovered(movie()).progressTitle)
        assertNull(discovered(movie().put("TotalRecordCount", 2)).progressTitle)
        assertNull(discovered(movie().put("StartIndex", 1)).progressTitle)
        assertNull(discovered(movie().apply { remove("TotalRecordCount") }).progressTitle)
        assertNull(discovered(movie().put("TotalRecordCount", 2).apply {
            getJSONArray("Items").put("unreadable")
        }).progressTitle)
    }

    @Test fun automaticSyncNeverUsesHttpOrRetriesRejectedAccessOnTheSameLease() = runBlocking {
        suspend fun sync(target: JellyfinProgressTarget) = target.sync("fixture", calls, false, { true },
            { JellyfinWatchMark(false) }, { _, _ -> error("No import") })
        val file = hit.copy(progressTitle = "tt1234567")
        val http = config.copy(baseUrl = "http://server.invalid/prefix")
        val plain = requireNotNull(JellyfinProgressTarget.forSelection(http, file))
        assertNull(sync(plain))
        assertTrue(requests.isEmpty())
        for (status in listOf(401, 403)) {
            val secure = requireNotNull(JellyfinProgressTarget.forSelection(config, file))
            requests.clear()
            code = status
            assertNull(sync(secure))
            assertNull(sync(secure))
            assertEquals(1, requests.size)
            assertEquals("/prefix/Users/Me", requests.single().url.encodedPath)
        }
        code = 200
        requests.clear()
        val forbidden = requireNotNull(JellyfinProgressTarget.forSelection(config, file))
        response = JSONObject().put("Id", user).put("Policy", JSONObject().put("IsDisabled", false)
            .put("EnableAllDevices", true).put("EnableMediaPlayback", false)).toString()
        assertNull(sync(forbidden))
        assertNull(sync(forbidden))
        assertEquals(1, requests.size)
    }

    @Test fun actualJellyfinDiscoveryAndCheckRequestTheirOwnAuthoritativeFields() = runBlocking {
        projectRequestedFields = true
        val selected = JellyfinProvider(config, MediaServerHttp(calls)).editionsByImdb("tt123", null, null).single()
        assertEquals(id, selected.itemId)
        assertEquals(id, selected.mediaSourceId)
        assertEquals("rev1", selected.itemVersion)
        mount(file = selected).use { lease ->
            val menu = choice(lease)
            assertEquals(1, requests.size)
            assertNull(requests.single().url.queryParameter("Ids"))
            checkOnce(menu)
            assertEquals(2, requests.size)
            assertEquals(id, requests.last().url.queryParameter("Ids"))
            assertEquals(1800000L, requireNotNull(menu.preview()).positionMs)
            assertTrue(seeks.isEmpty())
        }
    }

    @Test fun aForwardOfferCannotBecomeARewindOrTheReverseAtDispatch() = runBlocking {
        mount().use { lease ->
            val menu = choice(lease)
            checkOnce(menu)
            val result = requireNotNull(menu.preview())
            val target = result.positionMs
            assertFalse(menu.canSeek(result, target))
            for ((shown, live) in listOf(target - 1 to target, target - 1 to target + 1,
                target + 1 to target - 1, target + 1 to target)) {
                assertTrue(menu.canSeek(result, shown))
                player = player!!.copy(positionMs = live)
                menu.choose(result, shown)
                assertTrue(seeks.isEmpty())
            }
            player = player!!.copy(positionMs = target + 100L)
            menu.choose(result, target + 1)
            assertEquals(listOf(target), seeks)
        }
    }

    @Test fun watchedZeroAndDismissedPreviewsNeverSeekOrWrite() = runBlocking {
        mount().use { lease ->
            val menu = choice(lease)
            response = page { _, _, data -> data.put("Played", true) }.toString()
            checkOnce(menu)
            val watched = requireNotNull(menu.preview())
            assertTrue(watched.watched)
            assertFalse(menu.canSeek(watched, 600000L))
            menu.choose(watched, 600000L)
            menu.dismiss()
            response = page { _, _, data -> data.put("PlaybackPositionTicks", 0L) }.toString()
            checkOnce(menu)
            val zero = requireNotNull(menu.preview())
            assertEquals(0L, zero.positionMs)
            menu.choose(zero, 600000L)
            menu.dismiss()
            response = page().toString()
            checkOnce(menu)
            val old = requireNotNull(menu.preview())
            menu.dismiss()
            checkOnce(menu)
            menu.choose(old, 600000L)
            assertTrue(seeks.isEmpty())
            assertEquals(4, requests.size)
            assertTrue(requests.all { it.method == "GET" })
        }
    }

    @Test fun exactSingleFileAndServerUserAreRequiredBeforeAnyLookup() = runBlocking {
        for (file in listOf(hit.copy(hasAlternateCuts = true), hit.copy(mediaSourceCount = 2),
            hit.copy(mediaSourceCount = null), hit.copy(itemVersion = null), hit.copy(sizeBytes = null),
            hit.copy(durationMs = null), hit.copy(itemVersion = " "))) {
            mount(file = file).use { assertFalse(choice(it).check(this)) }
        }
        for (link in listOf(config.copy(userId = ""), config.copy(userId = "unsafe&other=1"),
            config.copy(userId = "0".repeat(32)))) mount(link).use { assertFalse(choice(it).check(this)) }
        for (kind in listOf(MediaServerKind.PLEX, MediaServerKind.EMBY))
            assertNull(JellyfinProgressTarget.forSelection(config.copy(kind = kind), hit.copy(kind = kind)))
        assertNull(JellyfinProgressTarget.forSelection(config, hit.copy(partCount = 2)))
        assertNull(JellyfinProgressTarget.forSelection(config, hit.copy(partId = other)))
        mount().use { lease ->
            val menu = choice(lease)
            val ready = player!!
            for (rejected in listOf(ready.copy(hasEnded = true), ready.copy(hasError = true),
                ready.copy(durationMs = 7000000L), ready.copy(startupEvidence = PlaybackStartupEvidence.AWAITING), null)) {
                player = rejected
                assertFalse(menu.check(this))
            }
            player = ready
            mounted = false
            assertFalse(menu.check(this))
        }
        assertTrue(requests.isEmpty())
    }

    @Test fun freshContradictoryOrMalformedMetadataCannotSupplyAChoice() = runBlocking {
        val wrong = listOf(
            page { item, _, _ -> item.put("Id", other) },
            page { item, _, _ -> item.put("Type", "Episode") },
            page { item, _, _ -> item.put("Etag", "rev2") },
            page { item, _, _ -> item.put("PlayAccess", "None") },
            page { item, _, _ -> item.remove("PlayAccess") },
            page { item, _, _ -> item.put("PlayAccess", JSONObject.NULL) },
            page { item, _, _ -> item.put("PlayAccess", true) },
            page { item, _, _ -> item.put("PlayAccess", "full") },
            page { item, _, _ -> item.put("MediaSourceCount", 2) },
            page { item, _, _ -> item.put("RunTimeTicks", 10000L) },
            page { item, _, _ -> item.put("RunTimeTicks", duration * 10000L + 1) },
            page { item, _, _ -> item.put("SupportsDirectPlay", false) },
            page { item, _, _ -> item.put("UserId", other) },
            page { item, source, _ -> item.getJSONArray("MediaSources").put(source) },
            page { _, source, _ -> source.put("Id", other) },
            page { _, source, _ -> source.put("Size", 4) },
            page { _, source, _ -> source.put("PartCount", 2) },
            page { _, source, _ -> source.put("RunTimeTicks", 200000L) },
            page { _, source, _ -> source.put("Path", "/private/other.mkv") },
            page { _, _, data -> data.put("ItemId", other) },
            page { _, _, data -> data.put("UserId", other) },
            page { _, _, data -> data.put("Played", "false") },
            page { _, _, data -> data.remove("PlaybackPositionTicks") },
            page().put("TotalRecordCount", 2),
        ) + listOf<Any>(-1, true, 1.5, "12345", JSONObject.NULL, duration * 10000).map { value ->
            page { _, _, data -> data.put("PlaybackPositionTicks", value) }
        }
        mount().use { lease ->
            val menu = choice(lease)
            for (body in wrong.map { it.toString() } + listOf(
                """{"Items":[],"Items":[]}""", "not JSON", "x".repeat(1048577))) {
                response = body
                checkOnce(menu)
                assertNull(menu.preview())
                menu.dismiss()
            }
        }
        assertTrue(seeks.isEmpty())
    }

    @Test fun revokedGrantBeforeDispatchAndAfterPreviewCannotSeek() = runBlocking {
        val lease = mount()
        try {
            assertNull(lease.checkProgress(duration) { false })
            assertTrue(requests.isEmpty())
            val menu = choice(lease)
            checkOnce(menu)
            val preview = requireNotNull(menu.preview())
            lease.close()
            assertNull(menu.preview())
            menu.choose(preview, 600000L)
            assertTrue(seeks.isEmpty())
            assertEquals(1, requests.size)
        } finally { lease.close() }
    }

    @Test fun missingOrRejectedLoginNoRedirectAndNoReplayedOperation() = runBlocking {
        for (status in listOf(302, 401, 403, 404, 429, 503)) {
            code = status
            val before = requests.size
            mount().use { lease ->
                val menu = choice(lease)
                checkOnce(menu)
                assertNull(menu.preview())
                assertEquals(before + 1, requests.size)
                assertTrue(lease.active())
                assertNull(lease.issue)
            }
        }
        assertTrue(denied.isEmpty())
        assertTrue(seeks.isEmpty())
    }

    @Test fun lateOwnerRetirementSourceSwitchAndRevokedPermissionDiscardProof() = runBlocking {
        for (retire in listOf<() -> Unit>(
            { owner = false }, { mounted = false }, {
                switches.finishIfCurrent(requireNotNull(switches.beginRequest(outer))) {}
            })) {
            owner = true
            mounted = true
            mount().use { lease ->
                val menu = choice(lease)
                beforeReply = retire
                checkOnce(menu)
                assertNull(menu.preview())
                menu.dismiss()
            }
            // A retired reader never becomes current again. Exercise post-preview loss on a new mount.
            owner = true
            mounted = true
            beforeReply = {}
            mount().use { lease ->
                val menu = choice(lease)
                checkOnce(menu)
                val held = requireNotNull(menu.preview())
                retire()
                assertNull(menu.preview())
                menu.choose(held, 600000L)
                assertTrue(seeks.isEmpty())
            }
        }
    }
}
