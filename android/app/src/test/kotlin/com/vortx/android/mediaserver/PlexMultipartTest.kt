package com.vortx.android.mediaserver

import java.io.IOException
import java.util.UUID
import kotlin.random.Random
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PlexMultipartTest {
    private val base = "https://server.invalid/prefix"
    private val secret = "credential-fixture"
    private val config = MediaServerConfig(MediaServerKind.PLEX, base, secret, "",
        UUID.randomUUID(), "Server", listOf(base))
    private var catalog = ""
    private val reads = mutableListOf<Request>()
    private var code = 200
    private var length = 17
    private var tag = "original"
    private var mounted = true
    private var refused = 0
    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No network in fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        val listing = request.url.encodedPath.endsWith("/library/all")
        val result = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("fixture")
        if (listing) result.code(200).body(catalog.toResponseBody()).build()
        else {
            reads += request
            val response = result.code(code).header("ETag", "\"" + tag + "\"")
            val body = if (code == 206) {
                response.header("Content-Range", "bytes 10-16/17")
                "y".repeat(7)
            } else "x".repeat(length)
            response.body(body.toResponseBody()).build()
        }
    }.build()
    private val provider = PlexProvider(config, "client", MediaServerHttp(calls))

    private fun part(id: Int, duration: Long) = JSONObject().put("id", id)
        .put("key", "/library/parts/$id/1700000000/file.mkv")
        .put("file", "/private/Disc $id.mkv").put("container", "mkv")
        .put("duration", duration).put("size", 17).put("exists", true).put("accessible", true)

    private fun edition(id: Int = 50, parts: List<JSONObject> = listOf(part(51, 3000), part(56, 5000), part(54, 4000))) =
        JSONObject().put("id", id).put("duration", 12000).put("container", "mkv")
            .put("partCount", parts.size).put("Part", JSONArray(parts))

    private fun single() = edition(77, listOf(part(78, 12000)))
    private suspend fun resolve(vararg media: JSONObject): List<MediaServerHit> {
        val film = JSONObject().put("type", "movie").put("ratingKey", "71").put("title", "Fixture")
            .put("Guid", JSONArray().put(JSONObject().put("id", "imdb://tt927693")))
            .put("Media", JSONArray(media.toList()))
        catalog = JSONObject().put("MediaContainer", JSONObject().put("Metadata", JSONArray().put(film))).toString()
        return provider.editionsByImdb("tt927693", null, null)
    }

    private fun selection(hit: MediaServerHit) = MediaServerSelection(config, hit, { mounted }, { refused++ }, calls)
    private fun mount(hit: MediaServerHit): MediaServerPlayback {
        val choice = selection(hit)
        return choice.resolve(choice.row.copy(nativePlaybackToken = "loaded")) { mounted }.playbackLease as MediaServerPlayback
    }

    @Test fun wholeSplitFilmSurvivesReorderingWithoutEverExposingIndependentParts() = runBlocking {
        var previous: String? = null
        repeat(100) { seed ->
            val films = resolve(*listOf(edition(), single()).shuffled(Random(seed)).toTypedArray())
            assertEquals(2, films.size)
            val film = films.single { it.editionId == "50" }
            assertEquals(3, film.partCount)
            assertEquals(12_000L, film.durationMs)
            assertEquals(51L, film.sizeBytes)
            assertNull(film.partId)
            val pick = selection(film)
            val row = pick.row
            assertTrue(pick.requiresEditionResume)
            assertNull(pick.originalDownload(row.copy(nativePlaybackToken = "ready")) { true })
            assertNull(row.measurement)
            assertNull(row.url)
            assertFalse(listOf(row.id, row.title, row.description.orEmpty(), row.toString(), film.toString()).any {
                it.contains(secret) || it.contains("server.invalid") || it.contains("/private")
            })
            val digest = checkNotNull(pick.editionDigest)
            if (previous != null) assertEquals(previous, digest)
            previous = digest
        }
        assertTrue(reads.isEmpty())
    }
    @Test fun rejectAmbiguousPartialOrOverflowingInputsWithoutLeakingAnAliasedPart() = runBlocking {
        fun first(f: (JSONObject) -> Unit) = edition().apply { f(getJSONArray("Part").getJSONObject(0)) }
        for (broken in listOf(
            edition().put("partCount", 4), edition().put("duration", 9999),
            edition(parts = listOf(part(51, 3000), part(51, 9000))),
            first { it.remove("duration") }, first { it.put("size", Long.MAX_VALUE) },
            first { it.put("duration", Long.MAX_VALUE) }, first { it.put("index", 2) },
            first { it.put("accessible", false) }, first { it.put("exists", false) },
            first { it.put("key", "/library/parts/51/1700000000/index.m3u8") },
            first { it.put("key", "/library/parts/51/1700000000/file.iso") },
            first { it.put("container", "mp4") },
            first { it.put("key", "/library/parts/51/../file.mkv") },
            first { it.put("key", "/library/parts/51/file.mkv") },
            first { it.put("key", "/library/parts/51/123/file.mkv?redirect=bad") },
            first { it.put("key", "/library/parts/59/123/file.mkv") },
            first { it.put("key", "https://example.invalid/library/parts/51/123/file.mkv") },
        )) assertEquals("77", resolve(broken, single()).single().editionId)
        val fragment = edition(42, listOf(part(56, 12000)))
        assertEquals("77", resolve(edition(), fragment, single()).single().editionId)
        val alias = edition(43, listOf(part(56, 12000).put("id", "056")
            .put("key", "/library/parts/056/1700000000/file.mkv")))
        assertEquals("77", resolve(edition(), alias, single()).single().editionId)
        val reused = edition(89, listOf(part(51, 12000)))
        assertEquals("77", resolve(first { it.remove("id") }, reused, single()).single().editionId)
        assertEquals("77", resolve(first { it.put("id", "88") }, reused, single()).single().editionId)
        assertEquals("77", resolve(first { it.remove("size") }, fragment, single()).single().editionId)
        assertTrue(reads.isEmpty())
    }

    @Test fun paddedMediaClaimRetiresTheSavedEditionButLeavesAnUnrelatedFileSelectable() = runBlocking {
        val original = resolve(edition()).single()
        val saved = selection(original)
        val digest = checkNotNull(saved.editionDigest)
        val stale = saved.row.copy(nativePlaybackToken = "loaded")
        val oldPeriod = mount(original).use { it.periods[1].handle }
        val alias = edition(43, listOf(part(59, 12000))).put("id", "050")
        val films = resolve(edition(), alias, single())
        assertEquals(listOf("77"), films.map { it.editionId })
        val remaining = selection(films.single())
        assertNotEquals(digest, remaining.editionDigest)
        assertTrue(remaining.requiresEditionResume)
        assertNull(remaining.originalDownload(stale) { true })
        assertThrows(IllegalStateException::class.java) { remaining.resolve(stale) { true } }
        mount(films.single()).use { file ->
            assertThrows(IOException::class.java) { file.open(oldPeriod, 10, -1) }
            assertTrue(reads.isEmpty())
            code = 206
            file.release(file.open(file.handle, 10, -1))
            assertEquals("78", reads.single().url.pathSegments[3])
            assertEquals("bytes=10-", reads.single().header("Range"))
        }
    }

    @Test fun duplicateMediaClaimsCountEvenWhenTheSecondDeclarationCannotPlay() = runBlocking {
        val broken = JSONObject().put("id", "00050")
        assertTrue(resolve(broken, edition()).isEmpty())
        val alias = edition(43, listOf(part(59, 12000))).put("id", "050")
        assertEquals("77", resolve(single(), alias, edition()).single().editionId)
        assertTrue(reads.isEmpty())
    }

    @Test fun sameLoginAndEntireOrderAreRequiredForResume() = runBlocking {
        val hit = resolve(edition()).single()
        val initial = checkNotNull(selection(hit).editionDigest)
        val reordered = resolve(edition(parts = listOf(part(51, 3000), part(54, 4000), part(56, 5000)))).single()
        assertNotEquals(initial, selection(reordered).editionDigest)
        val updated = resolve(edition().apply {
            getJSONArray("Part").getJSONObject(2).put("key", "/library/parts/54/1700000099/file.mkv")
        }).single()
        assertNotEquals(initial, selection(updated).editionDigest)
        val alternate = config.copy(apiKey = "relinked")
        val forged = MediaServerSelection(alternate, hit, { true }, {}, calls)
        assertNull(forged.editionDigest)
        assertThrows(IllegalStateException::class.java) { forged.resolve(forged.row.copy(nativePlaybackToken = "ready")) { true } }
        assertThrows(IllegalStateException::class.java) { mount(hit.copy(partCount = 1)) }
        assertThrows(IllegalStateException::class.java) { mount(hit.copy(editionId = "77")) }
        assertTrue(reads.isEmpty())
    }

    @Test fun oneWindowChecksEveryBoundaryAndOnlyTheFinalPartCanFinish() = runBlocking {
        val film = resolve(edition()).single()
        mount(film).use { lease ->
            val actual = listOf(3000L, 5000L, 4000L)
            assertEquals(actual, lease.periods.map { it.durationMs })
            assertTrue(lease.validTimeline(3, 0, 0L, false) { null })
            assertTrue(lease.validTimeline(3, 1, 3000L, false) { actual[it] })
            assertTrue(lease.validTimeline(3, 2, 8000L, false) { actual[it] })
            assertTrue(lease.validTimeline(3, 2, 12000L, true) { actual[it] })
        }
        mount(film).use { lease ->
            assertFalse(lease.validTimeline(3, 2, 12000, true) { null })
            assertFalse(lease.active())
        }
        mount(film).use { lease ->
            assertFalse(lease.validTimeline(2, 1, 0, false) { 3000L })
            assertFalse(lease.active())
        }
        for ((part, position) in listOf(0 to 3000L, 1 to 8000L, 2 to 9000L)) {
            mount(film).use { lease ->
                assertFalse(lease.validTimeline(3, part, position, true) { lease.periods[it].durationMs })
                assertFalse(lease.active())
            }
        }
        mount(film).use { lease ->
            assertFalse(lease.validTimeline(3, 1, 4000, false) { listOf(1000L, 7000L, 4000L)[it] })
            assertFalse(lease.active())
        }
    }

    @Test fun partsUseOpaqueHandlesWithOneSharedOwnerAndAnIndependentByteRange() = runBlocking {
        val film = resolve(edition()).single()
        mount(film).use { lease ->
            val periods = lease.periods
            assertThrows(IOException::class.java) { lease.open(lease.handle, 0, -1) }
            assertThrows(IOException::class.java) { lease.open(periods[0].handle, Long.MIN_VALUE, -1) }
            assertThrows(IOException::class.java) { lease.open(periods[0].handle, 17, -1) }
            assertThrows(IOException::class.java) { lease.open(periods[0].handle, 15, 7) }
            assertTrue(reads.isEmpty())
            for (part in periods) {
                assertFalse(part.handle.contains(secret) || part.handle.contains(base))
                val response = lease.open(part.handle, 0, -1)
                assertEquals(17L, response.body.contentLength())
                lease.release(response)
            }
            assertEquals(listOf("51", "56", "54"), reads.map { it.url.pathSegments[3] })
            assertTrue(reads.all { it.url.host == "server.invalid" && it.url.queryParameter("X-Plex-Token") == secret })
            code = 206
            val seek = lease.open(periods[1].handle, 10, -1)
            assertEquals("bytes=10-", reads.last().header("Range"))
            assertEquals(7L, seek.body.contentLength())
            mounted = false
            val bytes = ByteArray(7)
            assertThrows(IOException::class.java) { lease.read(seek.body.byteStream(), bytes, 0, 7) }
            lease.release(seek)
            mounted = true
            assertFalse(lease.active())
            assertThrows(IOException::class.java) { lease.open(periods[2].handle, 0, -1) }
            mount(film).use { fresh ->
                assertThrows(IOException::class.java) { fresh.open(periods[2].handle, 0, -1) }
            }
            assertEquals(4, reads.size)
        }
    }

    @Test fun changedPartOrDeniedLaterReadStopsTheWholeFilm() = runBlocking {
        val film = resolve(edition()).single()
        mount(film).use { lease ->
            val path = lease.periods[0].handle
            lease.release(lease.open(path, 0, -1))
            tag = "new"
            assertThrows(IOException::class.java) { lease.open(path, 0, -1) }
            assertFalse(lease.active())
        }
        mount(film).use { lease ->
            length = 16
            assertThrows(IOException::class.java) { lease.open(lease.periods[1].handle, 0, -1) }
            assertFalse(lease.active())
        }
        mount(film).use { lease ->
            length = 17
            lease.release(lease.open(lease.periods[0].handle, 0, -1))
            code = 403
            assertThrows(IOException::class.java) { lease.open(lease.periods[1].handle, 0, -1) }
            assertThrows(IOException::class.java) { lease.open(lease.periods[2].handle, 0, -1) }
            assertEquals(1, refused)
            assertFalse(lease.active())
        }
    }
}
