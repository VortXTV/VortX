package com.vortx.android.debrid

import com.vortx.android.engine.EngineState
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.components.SourceMenuTarget
import java.io.ByteArrayInputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CloudLibraryComparisonTest {
    private val hash = "a".repeat(40)
    private val episode = DebridResolver.Episode(1, 3)
    private val source = StreamSource("id", "Provider", "Title", isTorrent = true, infoHash = hash,
        filename = "Show.S01E03.mkv", videoSize = 1000L, fileIdx = 2, nativePlaybackToken = "fixture")
    private val file = requireNotNull(source.cloudLibraryFile())

    private fun item(id: Int = 35, infoHash: String = hash) = JSONObject()
        .put("id", id).put("hash", infoHash).put("download_present", true)
        .put("download_finished", true).put("download_state", "seeding")
        .put("files", JSONArray().put(JSONObject().put("id", 17).put("name", "Season/Show.S01E03.mkv")
            .put("short_name", "Show.S01E03.mkv").put("size", 1000L)))

    private class Store : DebridKeyValueStore {
        private val values = mutableMapOf<String, String>()
        private var claim: LegacyOwnerReservation = LegacyOwnerReservation.Missing
        override fun snapshot(vararg keys: String) = DebridStorageSnapshot(
            DebridStorageAvailability.AVAILABLE, keys.distinct().associateWith { values[it] })
        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (k, v) -> if (v == null) this.values.remove(k) else this.values[k] = v }
            return true
        }
        override fun legacyOwnerReservation() = claim
        override fun claimLegacyOwner(owner: String): Boolean {
            if (claim == LegacyOwnerReservation.Missing) claim = LegacyOwnerReservation.Claimed(owner)
            return claim == LegacyOwnerReservation.Claimed(owner)
        }
    }

    private inner class Fixture {
        var generation = 1L
        var admitted = true
        val keys = DebridKeys(Store(), DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("fixture", generation) }
        }).also { check(it.setKey(DebridService.TOR_BOX, "test-only")) }
        val owner = checkNotNull(keys.ownerToken())
        val revision = keys.currentCredentialRevision()
        val calls = mutableListOf<String>()
        var list = JSONArray().put(item())
        var detail = item()
        var afterList = {}
        var age: String? = null
        val resolver = DebridResolver(keys, connection = { address ->
            object : HttpURLConnection(URL(address)) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode(): Int {
                    assertEquals("GET", requestMethod)
                    assertEquals("api.torbox.app", url.host)
                    assertEquals("/v1/api/torrents/mylist", url.path)
                    assertEquals("no-cache, no-store", getRequestProperty("Cache-Control"))
                    assertFalse(instanceFollowRedirects || useCaches)
                    calls.add(url.query)
                    return 200
                }
                override fun getHeaderField(name: String?): String? = if (name == "Age") age else null
                override fun getInputStream(): ByteArrayInputStream {
                    val data = if (url.query.startsWith("id=")) detail else list
                    val response = JSONObject().put("success", true).put("data", data).toString()
                    if (data === list) afterList()
                    return ByteArrayInputStream(response.toByteArray())
                }
            }
        })
        suspend fun compare(request: Set<CloudLibraryFile> = setOf(file)) =
            resolver.compareTorBoxLibrary(owner, revision, "viewer", episode, request) { admitted }
    }

    @Test fun checkedMembershipUsesOnlyTheReadOnlyProviderAndTheExactFile() = runBlocking {
        val fixture = Fixture()
        assertTrue(fixture.calls.isEmpty())
        assertEquals(setOf(file), fixture.compare())
        assertEquals(listOf("bypass_cache=true", "id=35&bypass_cache=true"), fixture.calls)
        fixture.detail.put("download_present", false)
        assertTrue(fixture.compare().isEmpty())
        assertEquals(4, fixture.calls.size)
        for (other in listOf(file.copy(filename = "other.mkv"), file.copy(bytes = 2000),
            file.copy(hash = "b".repeat(40)))) {
            val declined = Fixture()
            assertTrue(declined.compare(setOf(other)).isEmpty())
            assertEquals(1, declined.calls.size)
        }
    }

    @Test fun agedLibraryReplyCannotAuthorizeAnItemRequest() = runBlocking {
        val stale = Fixture().apply { age = "90" }
        assertTrue(runCatching { stale.compare() }.isFailure)
        assertEquals(1, stale.calls.size)
    }

    @Test fun noPresenceOnDeletedChangedOrAmbiguousFilesAndEpisodes() = runBlocking {
        val wrong = item().apply {
            getJSONArray("files").getJSONObject(0).put("id", source.fileIdx)
        }
        val changed = item().apply { getJSONArray("files").getJSONObject(0).put("size", "1000") }
        val duplicate = item().apply {
            getJSONArray("files").put(JSONObject().put("id", 5).put("name", "Elsewhere/Show.S01E03.mkv").put("size", 1000))
        }
        val conflicted = item().apply { getJSONArray("files").getJSONObject(0).put("name", "Show.S01E04.mkv") }
        for (row in listOf(wrong, changed, duplicate, conflicted, item(36), item(infoHash = "b".repeat(40)),
            item().put("download_finished", false), item().put("download_state", "deleted"),
            item().put("files", JSONArray()))) {
            val fixture = Fixture()
            fixture.detail = row
            assertTrue(fixture.compare().isEmpty())
        }
        val ambiguous = Fixture()
        ambiguous.list.put(item(40))
        assertTrue(ambiguous.compare().isEmpty())
        assertEquals(1, ambiguous.calls.size)
    }

    @Test fun retiredProfileAccountOrRelinkCannotAuthorizeASecondRequest() = runBlocking {
        for (mutation in 1..3) {
            val fixture = Fixture()
            fixture.afterList = {
                when (mutation) {
                    1 -> fixture.admitted = false
                    2 -> fixture.generation++
                    else -> check(fixture.keys.setKey(DebridService.TOR_BOX, "different"))
                }
            }
            assertTrue(runCatching { fixture.compare() }.isFailure)
            assertEquals(1, fixture.calls.size)
        }
        val stale = Fixture()
        stale.admitted = false
        assertTrue(runCatching { stale.compare() }.isFailure)
        assertTrue(stale.calls.isEmpty())
    }

    @Test fun theFilterIsEphemeralAndCannotReplaceAManualRouteOrInventACacheHit() = runBlocking {
        val other = source.copy(id = "other", infoHash = "b".repeat(40))
        val copy = source.copy()
        val groups = listOf(StreamGroup("A", listOf(other)), StreamGroup("B", listOf(other, source, copy)))
        var current = true
        var checks = 0
        val comparison = LibrarySourceCheck(listOf(source, other), { current }) { _, live ->
            assertTrue(live())
            checks++
            setOf(file)
        }
        assertSame(groups, libraryMatchesOnly(groups, null))
        assertNull(comparison.matches { false })
        assertEquals(0, checks)
        val matches = comparison.matches { true }
        val filtered = libraryMatchesOnly(groups, matches)
        assertTrue(filtered.first().streams.isEmpty())
        assertSame(source, filtered.last().streams.single())
        assertNull(source.accountConfirmedCacheRevision)
        assertTrue(comparison.valid(1, 15_000))
        assertFalse(comparison.valid(1, 15_001))
        assertFalse(comparison.valid(10, 9))
        current = false
        assertFalse(comparison.valid(1, 2))
        assertNull(comparison.matches { true })
        assertEquals(1, checks)
        val during = LibrarySourceCheck(listOf(source), { current }) { _, _ -> current = false; setOf(file) }
        current = true
        assertNull(during.matches { true })
    }

    @Test fun libraryFirstPreservesEveryOccurrenceAndTheOriginalOrderWithinEachTier() {
        val cached = source.copy(id = "cached", accountConfirmedCacheRevision = 8L)
        val sibling = source.copy()
        val second = source.copy(id = "second", infoHash = "d".repeat(40))
        val ranked = listOf(cached, sibling, second, source, sibling, source)
        val order = LibrarySourceOrder(listOf(source, second))
        val result = order.promoted(ranked)
        val expected = listOf(second, source, source, cached, sibling, sibling)
        assertEquals(expected.size, result.size)
        expected.indices.forEach { assertSame(expected[it], result[it]) }
        assertSame(cached, ranked.first())
        assertNull(source.accountConfirmedCacheRevision)
        assertSame(ranked, LibrarySourceOrder(emptyList()).promoted(ranked))
        assertSame(ranked, LibrarySourceOrder(listOf(source.copy())).promoted(ranked))
        assertSame(result, order.promoted(result))
    }

    @Test fun parsedHintsDistinguishSiblingFilesWithTheSameVisibleId() {
        val rows = EngineState.parseStreamGroups("""
            {"streams":[{"request":{"base":"https://provider.invalid","path":{"id":"tt1"}},
              "content":{"type":"Ready","content":[
                {"infoHash":"$hash","fileIdx":2,"title":"Show.S01E03.mkv 1000 bytes",
                 "behaviorHints":{"filename":"Show.S01E03.mkv","videoSize":1000}},
                {"infoHash":"$hash","fileIdx":3,"description":"Show.S01E03.mkv 1000 bytes",
                 "behaviorHints":{"filename":"Show.S01E04.mkv","videoSize":1010}},
                {"infoHash":"$hash","fileIdx":2,"title":"Show.S01E03.mkv 1000 bytes"}
              ]}}]}
        """.trimIndent()).single().streams
        assertEquals(file, rows[0].cloudLibraryFile())
        assertEquals(file.copy(filename = "Show.S01E04.mkv", bytes = 1010), rows[1].cloudLibraryFile())
        assertNull(rows[2].cloudLibraryFile())
        assertEquals(rows[0].id, rows[1].id)
        val menu = SourceMenuTarget(rows[0].id, rows[0])
        assertTrue(menu.matches(rows[0].id, rows[0]))
        assertFalse(menu.matches(rows[1].id, rows[1]))
        assertFalse(menu.matches(rows[0].id, rows[0].copy()))
        assertFalse(menu.matches("other group", rows[0]))
    }

    @Test fun absentMalformedOrConflictingSourceFactsNeverQualify() {
        for (row in listOf(source.copy(videoSize = 0), source.copy(videoSize = null), source.copy(filename = null),
            source.copy(filename = "../Show.S01E03.mkv"), source.copy(infoHash = "bad"), source.copy(fileIdx = -1),
            source.copy(url = "https://invalid.invalid"), source.copy(isMediaServer = true),
            source.copy(ytId = "video"), source.copy(nzbUrl = "https://invalid.invalid"))) assertNull(row.cloudLibraryFile())
        assertFalse(file.toString().contains(hash))
        assertFalse(file.toString().contains(file.filename))
    }

    @Test fun requestsAndResponsesAreBoundedAndAmbiguousJsonIsRejected() = runBlocking {
        val fixture = Fixture()
        val requested = (1..7).mapTo(linkedSetOf()) { file.copy(hash = it.toString().repeat(40)) }
        fixture.list = JSONArray().apply { requested.forEachIndexed { i, request -> put(item(100 + i, request.hash)) } }
        fixture.compare(requested)
        assertEquals(1 + CloudLibraryComparison.MAX_ITEMS, fixture.calls.size)
        for (value in listOf("""{"success":true,"success":false}""", """{"success":"true"}""",
            """{"success":true} trailing""", " ".repeat(CloudLibraryComparison.MAX_BYTES + 1))) {
            assertTrue(runCatching { CloudLibraryComparison.envelope(value.byteInputStream()) }.isFailure)
        }
    }

    @Test fun phoneAndTvApplyTheComparisonOnlyToTheAlreadyFilteredList() {
        val root = File("src/main/kotlin/com/vortx/android/ui")
        for (caller in listOf("screens/DetailScreen.kt", "tv/TvSourceList.kt")) {
            val src = File(root, caller).readText()
            val action = src.indexOf("rememberLibrarySourceFilter(libraryModel, listed, currentCacheRevision, resolving)")
            assertTrue(action > src.indexOf("facetIndex.matchingGroups(quickFilters, currentCacheRevision)"))
            assertTrue(src.indexOf("library?.filter?.displayed(listed) ?: listed") > action)
            assertTrue("onManual = onLibraryCheck" in src)
            assertTrue(src.indexOf("library?.filter?.promote(") > src.indexOf("animeOrder?.order("))
            assertTrue("remember(quickFilterScope, listed, library, library?.filter?.isFiltering)" in src)
            assertTrue("menuOpen = pinMenuFor?.matches(" in src)
        }
        assertTrue("onLibraryCheck = onManualAction" in File(root, "tv/TvDetailScreen.kt").readText())
        val surface = File(root, "components/LibrarySourceFilter.kt").readText()
        assertTrue("check.matches(online)" in surface && "Lifecycle.Event.ON_STOP" in surface)
        assertFalse("LaunchedEffect(" in surface || "onPlay(" in surface)
    }
}
