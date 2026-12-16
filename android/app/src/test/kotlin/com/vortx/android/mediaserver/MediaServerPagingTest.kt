package com.vortx.android.mediaserver

import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MediaServerPagingTest {
    private class Library(val kind: MediaServerKind) {
        val plex = kind == MediaServerKind.PLEX
        private val base = "https://example.invalid/linked"
        val config = MediaServerConfig(kind, base, "fixture-only", "user", UUID.randomUUID(), "Library", listOf(base))
        val offsets = mutableListOf<Int>()
        val remaining = mutableListOf<Long>()
        var status = 200
        var live = true
        var response: (String, Int) -> String = { _, _ -> error("Unexpected request") }
        private val http = MediaServerHttp(MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("Unexpected DNS")
        }).addInterceptor { chain ->
            val request = chain.request()
            val start = (if (plex) request.header("X-Plex-Container-Start")
                else request.url.queryParameter("StartIndex"))?.toInt() ?: 0
            offsets += start
            remaining += chain.call().timeout().timeoutNanos()
            check(offsets.size <= 14)
            val path = request.url.encodedPath
            val type = when {
                path.endsWith("/allLeaves") || request.url.queryParameter("ParentId") != null -> "leaves"
                path.endsWith("/search") || request.url.queryParameter("SearchTerm") != null -> "title"
                else -> "id"
            }
            val body = response(type, start)
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(status).message("fixture")
                .body(body.toResponseBody()).build()
        }.build())
        val source: MediaServerProvider = if (plex) PlexProvider(config, "fixture", http) else JellyfinProvider(config, http)
        fun page(start: Int, total: Int, vararg rows: JSONObject): String {
            val items = JSONArray(rows.toList())
            return if (plex) JSONObject().put("MediaContainer", JSONObject().put("Metadata", items)
                .put("offset", start).put("totalSize", total).put("size", rows.size)).toString()
            else JSONObject().put("Items", items).put("StartIndex", start).put("TotalRecordCount", total).toString()
        }
        fun item(id: Int, type: String, guid: String = "tt123", year: Int = 2024): JSONObject {
            val row = JSONObject().put(if (plex) "ratingKey" else "Id", id.toString())
                .put(if (plex) "title" else "Name", "Fixture").put(if (plex) "year" else "ProductionYear", year)
            return if (plex) {
                val part = id * 10
                row.put("type", if (type == "Series") "show" else type.lowercase())
                    .put("guid", if (guid.startsWith("tt")) "imdb://$guid" else "tmdb://$guid")
                    .put("Media", JSONArray().put(JSONObject().put("id", id).put("Part", JSONArray().put(
                        JSONObject().put("id", part).put("key", "/library/parts/$part/1/file.mkv")))))
            } else row.put("Type", type).put("ProviderIds", JSONObject().put(
                if (guid.startsWith("tt")) "Imdb" else "Tmdb", guid))
                .put("MediaSources", JSONArray().put(JSONObject().put("Id", id.toString())))
                .put("PlayAccess", "Full").put("Etag", "v").put("CanDownload", true)
        }
        fun leaf(id: Int, season: Int?, number: Int, end: Any? = null, parent: String? = "41") =
            item(id, "Episode").put(if (plex) "parentIndex" else "ParentIndexNumber", season)
                .put(if (plex) "index" else "IndexNumber", number)
                .put(if (plex) "indexEnd" else "IndexNumberEnd", end)
                .put(if (plex) "grandparentRatingKey" else "SeriesId", parent)

        suspend fun collect(season: Int? = null, episode: Int? = null): MediaServerLookup.Batch {
            val target = MediaServerLookup.Target("Library") {
                source.editionsByImdb("tt123", season, episode) {
                    source.editionsByTitle("Fixture", 2024, season, episode, "tt123")
                }.map { MediaServerSelection(config, it, { live }, {}) }
            }
            var latest: MediaServerLookup.Batch? = null
            MediaServerLookup(listOf(target), { live }).collect(admitted = { live }) { latest = it }
            return requireNotNull(latest)
        }
    }

    @Test fun everyFamilyChecksTypedIdentityAndFollowsTheReturnedCount() = runBlocking {
        var checked = 0
        for (kind in MediaServerKind.entries) for (seed in 0 until 30) {
            val lib = Library(kind)
            val requested = if (seed % 2 == 0) "tt123" else "tmdb:123"
            val id = requested.removePrefix("tmdb:")
            lib.response = { type, offset ->
                check(type == "id")
                when (offset) {
                    0 -> lib.page(0, 3, lib.item(12, "Movie", "tt999", 1999))
                    1 -> lib.page(1, 3, lib.item(13, "Movie", id), lib.item(15 + seed, "Movie", id))
                    else -> error("Expected the raw count as cursor")
                }
            }
            val hits = lib.source.editionsByImdb(requested, null, null) { error("No title fallback") }
            assertEquals("$kind / $seed", setOf("13", (15 + seed).toString()), hits.map { it.itemId }.toSet())
            assertTrue(hits.all { it.hasAlternateCuts })
            assertEquals(listOf(0, 1), lib.offsets)
            checked++
        }
        assertEquals(90, checked)
    }

    @Test fun pagedSpecialRequiresTheRightShowAndInclusiveSpanWithoutASyncOrSingleFileGrant() = runBlocking {
        for (kind in MediaServerKind.entries) for (number in listOf(3, 4, 5)) {
            val lib = Library(kind)
            lib.response = { type, start -> when {
                type == "id" -> lib.page(0, 1, lib.item(41, "Series"))
                start == 0 -> lib.page(0, 5, lib.leaf(10, 0, number, parent = "42"), lib.leaf(11, 1, number),
                    lib.leaf(12, null, number), lib.leaf(13, 0, number, number - 1))
                else -> lib.page(start, 5, lib.leaf(14, 0, 3, 5))
            } }
            val hit = lib.source.editionsByImdb("tt123", 0, number).single()
            assertEquals("14", hit.itemId)
            assertNull(hit.progressTitle)
            assertNotEquals(true, hit.canDownload)
            assertTrue(hit.editionLabel?.contains("3–5") == true)
            assertEquals(listOf(0, 0, 4), lib.offsets)
        }
    }

    @Test fun discoveryNeverConsumesOversizedBodiesOrResetsTimeoutsPerPage() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { _, start ->
                lib.page(start, 2, lib.item(13 + start, "Movie")) + if (start == 0) "" else " ".repeat(2_097_153)
            }
            val partial = lib.collect()
            assertEquals("INCOMPLETE", partial.notices.single().stage.name)
            assertEquals(1, partial.rows.size)
            assertFalse(partial.rows.single().onlyVersion)
            assertTrue(lib.remaining.first() in 1L..15_000_000_000L)
            assertTrue(lib.remaining.last() < lib.remaining.first())
            lib.response = { _, _ -> lib.page(0, 1, lib.item(11, "Movie")) + " ".repeat(2_097_153) }
            val over = lib.collect()
            assertEquals("INCOMPLETE", over.notices.single().stage.name)
            assertTrue(over.rows.isEmpty())
        }
    }

    @Test fun theSecondPageHasOnlyTheUnspentDeadlineEvenWhenBytesKeepArriving() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { _, start -> lib.page(start, 3, lib.item(13 + start, "Movie")) }
            val budget = ServerSearch(now = { lib.offsets.size * 8_000_000_000L })
            val files = withContext(budget) { lib.source.editionsByImdb("tt123", null, null) }
            assertEquals(listOf("13"), files.map { it.itemId })
            assertTrue(budget.incomplete)
            assertEquals(listOf(15_000_000_000L, 7_000_000_000L), lib.remaining)
            assertNull(files.single().progressTitle)
        }
    }

    @Test fun decodedByteAllowanceIsSharedAcrossAllPages() = runBlocking {
        val lib = Library(MediaServerKind.JELLYFIN)
        val padding = " ".repeat(1_900_000)
        lib.response = { _, start -> lib.page(start, 6, lib.item(13 + start, "Movie")) + padding }
        val batch = lib.collect()
        assertEquals(listOf(0, 1, 2, 3, 4), lib.offsets)
        assertEquals(4, batch.rows.size)
        assertEquals("INCOMPLETE", batch.notices.single().stage.name)
    }

    @Test fun cancellationInterruptsThePendingCallInsteadOfWaitingForAPage() = runBlocking {
        val entered = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        val calls = Call.Factory { request ->
            object : Call by MediaServerHttp.client.newCall(request) {
                override fun execute(): Response {
                    entered.countDown()
                    check(cancelled.await(2, TimeUnit.SECONDS))
                    throw java.io.IOException("retired")
                }
                override fun cancel() { cancelled.countDown() }
            }
        }
        val config = Library(MediaServerKind.JELLYFIN).config
        val request = async(Dispatchers.Default) {
            JellyfinProvider(config, MediaServerHttp(calls)).editionsByImdb("tt123", null, null)
        }
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        request.cancelAndJoin()
        assertEquals(0L, cancelled.count)
    }

    @Test fun explicitConflictsInvalidEndsAndUnknownSeasonsAreNotCandidates() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { type, start ->
                if (type == "id") lib.page(start, 1, lib.item(41, "Series"))
                else lib.page(start, 6, lib.leaf(10, 1, 2, parent = "42"), lib.leaf(11, null, 2),
                    lib.leaf(12, 1, 2, 1), lib.leaf(13, 1, 2, 2.1), lib.leaf(14, 1, 2, -1),
                    lib.leaf(15, 1, 2, Long.MAX_VALUE))
            }
            assertTrue("$kind", lib.source.editionsByImdb("tt123", 1, 2) { error("No fallback") }.isEmpty())
        }
    }

    @Test fun contradictorySecondaryAliasesCannotBecomeAnExactHitOrANameFallback() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            val candidate = lib.item(12, "Movie")
            if (lib.plex) candidate.put("Guid", JSONArray()
                .put(JSONObject().put("id", "tmdb://12"))
                .put(JSONObject().put("id", "com.plexapp.agents.themoviedb://13")))
            else candidate.getJSONObject("ProviderIds").put("Tmdb", "12").put("TMDB", "13")
            lib.response = { _, _ -> lib.page(0, 1, candidate) }
            assertTrue("$kind", lib.collect().rows.isEmpty())
            assertTrue(lib.source.editionsByTitle("Fixture", 2024, null, null).isEmpty())
        }
    }

    @Test fun titleNeverPicksTheFirstRemakeAndNeverIgnoresAConflictingIdentifier() = runBlocking {
        for (kind in MediaServerKind.entries) for (year in listOf(null, 2024)) {
            val lib = Library(kind)
            lib.response = { _, start ->
                if (start == 0) lib.page(0, 3, lib.item(12, "Movie", "tt123", 1999),
                    lib.item(13, "Movie", "tt999", 2024))
                else lib.page(2, 3, lib.item(14, "Movie"))
            }
            val hits = lib.source.editionsByTitle("Fixture", year, null, null, "tt123")
            if (year == null) assertTrue(hits.isEmpty()) else assertEquals("14", hits.single().itemId)
            assertEquals(listOf(0, 2), lib.offsets)
        }
    }

    @Test fun partialFailureKeepsOnlyPreviouslyVerifiedTypedResultsAndNeverSpendsATitleFallback() = runBlocking {
        for (kind in MediaServerKind.entries) for (code in listOf(200, 503, 401, 403)) {
            val lib = Library(kind)
            lib.response = { _, start ->
                if (start != 0) lib.status = code
                lib.page(0, 2, lib.item(13, "Movie"))
            }
            val batch = lib.collect()
            assertEquals(listOf(0, 1), lib.offsets)
            assertEquals(if (code == 401 || code == 403) 0 else 1, batch.rows.size)
            assertFalse(batch.rows.any { it.onlyVersion })
            assertEquals(when (code) {
                401 -> "RECONNECT"
                403 -> "DENIED"
                else -> "INCOMPLETE"
            }, batch.notices.single().stage.name)
        }
    }

    @Test fun failedIdentityAndTitlePagesDoNotLeakAFalseMatch() = runBlocking {
        for (kind in MediaServerKind.entries) for (fail in listOf("id", "title")) {
            val lib = Library(kind)
            lib.response = { type, start ->
                if (type == "id" && fail != type) lib.page(0, 0)
                else {
                    check(type == fail)
                    if (start != 0) lib.status = 503
                    lib.page(0, 2, lib.item(13, "Movie", if (type == "id") "tt999" else "tt123"))
                }
            }
            val batch = lib.collect()
            assertEquals("INCOMPLETE", batch.notices.single().stage.name)
            assertTrue(batch.rows.isEmpty())
            assertEquals(if (fail == "id") listOf(0, 1) else listOf(0, 0, 1), lib.offsets)
        }
    }

    @Test fun keepsTheScopedShowBeyondOneThousandEpisodes() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { type, start ->
                if (type == "id") lib.page(0, 1, lib.item(41, "Series"))
                else lib.page(start, 1002, *(start until minOf(start + 200, 1002)).map {
                    lib.leaf(it + 50, 0, it + 1, parent = null)
                }.toTypedArray())
            }
            val hit = lib.source.editionsByImdb("tt123", 0, 1002).single()
            assertEquals("1051", hit.itemId)
            assertNull(hit.progressTitle)
            assertEquals(listOf(0, 0, 200, 400, 600, 800, 1000), lib.offsets)
        }
    }

    @Test fun aRepeatedItemIdentityIsWithdrawnBeforeFilteringItsTypeSeasonOrYear() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { type, _ ->
                if (type == "id") lib.page(0, 1, lib.item(41, "Series"))
                else lib.page(0, 3, lib.leaf(12, 0, 3), lib.leaf(12, 1, 3), lib.leaf(15, 0, 3))
            }
            val episode = lib.source.editionsByImdb("tt123", 0, 3).single()
            assertEquals("15", episode.itemId)
            assertNull(episode.progressTitle)
            lib.response = { _, _ -> lib.page(0, 2, lib.item(12, "Movie"), lib.item(12, "Movie", year = 1999)) }
            assertTrue(lib.source.editionsByTitle("Fixture", 2024, null, null).isEmpty())
            lib.response = { _, _ -> lib.page(0, 2, lib.item(12, "Movie"), lib.item(12, "Series", "tt999")) }
            val movie = lib.collect()
            assertTrue(movie.rows.isEmpty())
            assertEquals("INCOMPLETE", movie.notices.single().stage.name)
            lib.response = { _, start ->
                lib.page(start, 2, lib.item(13, "Movie", if (start == 0) "tt123" else "tt999"))
                    .replace(Regex("\\\"(offset|StartIndex)\\\":[01],?"), "").replace(",}", "}")
            }
            val unnumbered = lib.collect()
            assertTrue(unnumbered.rows.isEmpty())
            assertEquals("INCOMPLETE", unnumbered.notices.single().stage.name)
        }
    }

    @Test fun serverIgnoredLimitCannotConcealAConflictingIdentityAfterThePrefix() = runBlocking {
        for (kind in MediaServerKind.entries) {
            val lib = Library(kind)
            lib.response = { _, _ ->
                val rows = listOf(lib.item(12, "Movie")) + (20..68).map { lib.item(it, "Movie", "tt999") } +
                    lib.item(12, "Series", "tt999")
                lib.page(0, rows.size, *rows.toTypedArray())
            }
            val batch = lib.collect()
            assertTrue("$kind", batch.rows.isEmpty())
            assertEquals("INCOMPLETE", batch.notices.single().stage.name)
            assertEquals(listOf(0), lib.offsets)
        }
    }

    @Test fun aChangedCountOrAReusedIdCannotReplaceAnAdmittedTitle() = runBlocking {
        for (kind in MediaServerKind.entries) for (changed in listOf(true, false)) {
            val lib = Library(kind)
            lib.response = { _, start -> when {
                start == 0 -> lib.page(0, 3, lib.item(13, "Movie"))
                changed -> lib.page(1, 2, lib.item(14, "Movie"))
                else -> lib.page(1, 3, lib.item(13, "Movie", "tt999"))
            } }
            val batch = lib.collect()
            assertEquals("INCOMPLETE", batch.notices.single().stage.name)
            assertEquals(if (changed) 1 else 0, batch.rows.size)
            assertEquals(listOf(0, 1), lib.offsets)
        }
    }

    @Test fun allWalksShareAFiniteBudgetAndRetiringTheOwnerStopsAtTheCurrentPage() = runBlocking {
        for (kind in MediaServerKind.entries) for (retire in listOf(false, true)) {
            val lib = Library(kind)
            lib.response = { type, start ->
                if (retire) lib.live = false
                if (type == "id") lib.page(start, 2, lib.item(20 + start, "Movie", "tt999"))
                else lib.page(start, 300_000, lib.item(40 + start, "Movie", "tt999"))
            }
            val batch = lib.collect()
            assertEquals(if (retire) 1 else 12, lib.offsets.size)
            if (!retire) assertEquals("INCOMPLETE", batch.notices.single().stage.name)
            assertTrue(batch.rows.isEmpty())
        }
    }
}
