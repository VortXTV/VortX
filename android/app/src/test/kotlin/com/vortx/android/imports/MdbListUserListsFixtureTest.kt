package com.vortx.android.imports

import com.vortx.android.backup.SettingsBackup
import java.io.File
import java.io.IOException
import java.net.URI
import java.net.URLDecoder
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The shared MDBList user list vectors (test-fixtures/mdblist-user-lists.json). Apple runs the same file in
 * app/Tests/MDBListUserListsTests.swift and the web in src/lib/mdblist.lists.test.mjs, so every platform
 * parses, pages, classifies and words the viewer's own MDBList lists identically. No network.
 */
class MdbListUserListsFixtureTest {
    private val fixture by lazy { JSONObject(fixtureFile().readText()) }
    private val key = "KEY"

    @Test fun `constants match every platform`() {
        assertEquals(1, fixture.getInt("version"))
        assertEquals(fixture.getString("host"), MdbListUserLists.HOST)
        assertEquals(fixture.getString("shownListsKey"), MdbListUserLists.SHOWN_LISTS_KEY)
        assertEquals(fixture.getInt("maxShownLists"), MdbListUserLists.MAX_SHOWN_LISTS)
        assertEquals(fixture.getInt("itemCap"), MdbListUserLists.ITEM_CAP)
        assertEquals(fixture.getInt("maxPages"), MdbListUserLists.MAX_PAGES)
        assertEquals("${fixture.getString("rowIDPrefix")}101", MdbListUserLists.rowId(101))
    }

    @Test fun `my lists parse, read the quota and send only the key`() = runBlocking {
        val my = fixture.getJSONObject("myLists")
        val transport = FixtureTransport(listOf(response(my)))
        val result = MdbListUserLists.fetchMyLists(key, transport)
        val expected = my.getJSONArray("expected").objects().map { row ->
            MdbListUserList(
                id = row.getInt("id"),
                name = row.getString("name"),
                slug = row.getString("slug"),
                itemCount = row.getInt("itemCount"),
                isPrivate = row.getBoolean("isPrivate"),
                owner = row.optNullableString("owner"),
            )
        }
        val success = result as MdbListResult.Success
        assertEquals(expected, success.value.lists)
        assertEquals(quota(my.getJSONObject("expectedQuota")), success.value.quota)

        val request = my.getJSONObject("expectedRequest")
        assertEquals(1, transport.requests.size)
        val url = URI(transport.requests.single())
        assertEquals("https", url.scheme)
        assertEquals(MdbListUserLists.HOST, url.host)
        assertEquals(request.getString("path"), url.path)
        assertEquals(request.getJSONObject("query").toStringMap(), query(url))
    }

    @Test fun `list items follow the cursor in rank order and drop adult, season and empty entries`() = runBlocking {
        val items = fixture.getJSONObject("items")
        val pages = items.getJSONArray("pages").objects().map(::response)
        val transport = FixtureTransport(pages)
        val result = MdbListUserLists.fetchItems(items.getInt("listID"), key, items.getInt("cap"), transport)
        val success = result as MdbListResult.Success
        val expected = items.getJSONArray("expectedEntries").objects().map { row ->
            MdbListItemEntry(
                imdbId = row.optNullableString("imdb"),
                tmdbId = if (row.isNull("tmdb")) null else row.getInt("tmdb"),
                isSeries = row.getString("type") == "series",
                title = row.optNullableString("title"),
                year = if (row.isNull("year")) null else row.getInt("year"),
            )
        }
        assertEquals(expected, success.value.entries)
        assertEquals(2, success.value.requestCount)
        assertEquals(quota(items.getJSONObject("expectedQuota")), success.value.quota)

        val expectedRequests = items.getJSONArray("expectedRequests").objects()
        assertEquals(expectedRequests.size, transport.requests.size)
        transport.requests.forEachIndexed { index, raw ->
            val url = URI(raw)
            assertEquals(MdbListUserLists.HOST, url.host)
            assertEquals("https", url.scheme)
            assertEquals(expectedRequests[index].getString("path"), url.path)
            assertEquals(expectedRequests[index].getJSONObject("query").toStringMap(), query(url))
        }
    }

    @Test fun `a huge list stops at the cap and saves the next request`() = runBlocking {
        val items = fixture.getJSONObject("items")
        val capCase = items.getJSONObject("capCase")
        val transport = FixtureTransport(items.getJSONArray("pages").objects().map(::response))
        val result = MdbListUserLists.fetchItems(items.getInt("listID"), key, capCase.getInt("cap"), transport)
        assertEquals(capCase.getInt("expectedCount"), (result as MdbListResult.Success).value.entries.size)
        assertEquals(capCase.getInt("expectedRequestCount"), transport.requests.size)
    }

    @Test fun `a flat item array is read in rank order`() = runBlocking {
        val items = fixture.getJSONObject("items")
        val unified = items.getJSONObject("unifiedArrayPage")
        val result = MdbListUserLists.fetchItems(items.getInt("listID"), key, items.getInt("cap"), FixtureTransport(listOf(response(unified))))
        val ids = (result as MdbListResult.Success).value.entries.mapNotNull { it.imdbId }
        assertEquals(unified.getJSONArray("expectedImdbOrder").strings(), ids)
    }

    @Test fun `endless paging stops at the page guard and a repeated cursor ends paging`() = runBlocking {
        var count = 0
        val endless = MdbListTransport { _ ->
            count += 1
            val body = JSONObject()
                .put("movies", JSONArray().put(JSONObject().put("id", 900_000 + count).put("rank", count).put("title", "Page $count").put("imdb_id", "tt9$count").put("mediatype", "movie")))
                .put("shows", JSONArray())
                .put("pagination", JSONObject().put("has_more", true).put("next_cursor", "cursor-$count"))
            MdbListHttpResponse(200, mapOf("X-Has-More" to "true"), body.toString())
        }
        val result = MdbListUserLists.fetchItems(101, key, 10_000, endless)
        assertEquals(MdbListUserLists.MAX_PAGES, count)
        assertEquals(MdbListUserLists.MAX_PAGES, (result as MdbListResult.Success).value.entries.size)

        val repeat = JSONObject()
            .put("movies", JSONArray().put(JSONObject().put("id", 1).put("rank", 1).put("title", "Loop").put("imdb_id", "tt1").put("mediatype", "movie")))
            .put("pagination", JSONObject().put("has_more", true).put("next_cursor", "same"))
        val transport = FixtureTransport(List(4) { MdbListHttpResponse(200, emptyMap(), repeat.toString()) })
        MdbListUserLists.fetchItems(101, key, 10_000, transport)
        assertEquals(2, transport.requests.size)
    }

    @Test fun `failures are classified and a redirect is never followed`() = runBlocking {
        for (vector in fixture.getJSONArray("errors").objects()) {
            val transport = FixtureTransport(listOf(response(vector)))
            val result = MdbListUserLists.fetchMyLists(key, transport)
            val failure = (result as MdbListResult.Failure).failure
            assertEquals(vector.getString("name"), vector.getString("expected"), failure.fixtureName)
            assertEquals(1, transport.requests.size)
            assertTrue(transport.requests.all { URI(it).host == MdbListUserLists.HOST })
        }
        val offline = MdbListUserLists.fetchMyLists(key, MdbListTransport { throw IOException("offline") })
        assertEquals(MdbListFailure.NETWORK, (offline as MdbListResult.Failure).failure)

        val noKeyTransport = FixtureTransport(emptyList())
        assertEquals(MdbListFailure.MISSING_KEY, (MdbListUserLists.fetchMyLists("   ", noKeyTransport) as MdbListResult.Failure).failure)
        assertTrue(noKeyTransport.requests.isEmpty())
        val badKeyTransport = FixtureTransport(emptyList())
        assertEquals(MdbListFailure.INVALID_KEY, (MdbListUserLists.fetchMyLists("abc def\n", badKeyTransport) as MdbListResult.Failure).failure)
        assertTrue(badKeyTransport.requests.isEmpty())

        val daily = fixture.getJSONArray("errors").getJSONObject(1)
        val items = MdbListUserLists.fetchItems(101, key, 150, FixtureTransport(listOf(response(daily))))
        assertEquals(MdbListFailure.DAILY_LIMIT, (items as MdbListResult.Failure).failure)
    }

    @Test fun `the key only ever goes to the MDBList API host`() {
        assertTrue(MdbListUserLists.isMdbListApi("https://api.mdblist.com/lists/user"))
        assertFalse(MdbListUserLists.isMdbListApi("http://api.mdblist.com/lists/user"))
        assertFalse(MdbListUserLists.isMdbListApi("https://api.mdblist.com.example/lists/user"))
        assertFalse(MdbListUserLists.isMdbListApi("https://user@api.mdblist.com/lists/user"))
        assertFalse(MdbListUserLists.isMdbListApi("https://api.mdblist.com:8443/lists/user"))
        val url = MdbListUserLists.myListsUrl("a+b/c&d")!!
        assertEquals("a+b/c&d", query(URI(url))["apikey"])
    }

    @Test fun `selection keeps only lists this key owns, in MDBList order, capped`() {
        for (vector in fixture.getJSONArray("selection").objects()) {
            assertEquals(
                vector.getString("name"),
                vector.getJSONArray("expected").ints(),
                MdbListUserLists.effectiveShown(vector.getJSONArray("stored").ints(), vector.getJSONArray("available").ints()),
            )
        }
        for (vector in fixture.getJSONArray("storedSelection").objects()) {
            assertEquals(vector.getString("raw"), vector.getJSONArray("expected").ints(), MdbListUserLists.decodeShownLists(vector.getString("raw")))
        }
        assertEquals(emptyList<Int>(), MdbListUserLists.decodeShownLists(null))
        assertEquals(listOf(7, 3), MdbListUserLists.decodeShownLists(MdbListUserLists.encodeShownLists(listOf(7, 3, 7))))
    }

    @Test fun `copy is shared word for word and has no em or en dashes`() {
        val copy = fixture.getJSONObject("copy")
        for (failure in MdbListFailure.entries) {
            assertEquals(failure.name, copy.getString(failure.fixtureName), failure.message)
        }
        assertEquals(copy.getString("kids"), MdbListUserLists.KIDS_MESSAGE)
        assertEquals(copy.getString("noLists"), MdbListUserLists.NO_LISTS_MESSAGE)
        for (vector in fixture.getJSONArray("quotaText").objects()) {
            val quota = MdbListQuota(if (vector.isNull("limit")) null else vector.getInt("limit"), vector.getInt("remaining"), null)
            assertEquals(vector.getString("expected"), MdbListUserLists.quotaText(quota))
        }
        for (vector in fixture.getJSONArray("itemCountText").objects()) {
            assertEquals(vector.getString("expected"), MdbListUserLists.itemCountText(vector.getInt("count")))
        }
        val all = MdbListFailure.entries.map { it.message } + MdbListUserLists.KIDS_MESSAGE + MdbListUserLists.NO_LISTS_MESSAGE
        assertFalse(all.any { it.contains('\u2013') || it.contains('\u2014') })
    }

    @Test fun `only a real key change drops rows, and only something to show sends a request`() {
        for (vector in fixture.getJSONArray("credentialChanges").objects()) {
            val change = MdbListUserLists.credentialChange(
                previous = vector.optNullableString("previous"),
                current = vector.optNullableString("current"),
                isKids = vector.getBoolean("kids"),
                hasShownLists = vector.getBoolean("shownLists"),
                pickerOpen = vector.getBoolean("pickerOpen"),
            )
            val name = vector.getString("name")
            assertEquals("$name drops rows", vector.getBoolean("dropRows"), change.dropRows)
            assertEquals("$name reloads", vector.getBoolean("reload"), change.reload)
        }
    }

    @Test fun `rows refresh by themselves at most every half hour`() {
        assertEquals(fixture.getLong("refreshIntervalMs"), MdbListUserLists.REFRESH_INTERVAL_MS)
        for (vector in fixture.getJSONArray("autoRefresh").objects()) {
            assertEquals(
                vector.getString("name"),
                vector.getBoolean("expected"),
                MdbListUserLists.shouldAutoRefresh(
                    lastRefreshMs = if (vector.isNull("lastRefreshMs")) null else vector.getLong("lastRefreshMs"),
                    nowMs = vector.getLong("nowMs"),
                    hasShownLists = vector.getBoolean("shownLists"),
                ),
            )
        }
    }

    @Test fun `the chosen lists stay on this device and never sync or ride a backup`() {
        assertTrue(SettingsBackup.DEVICE_LOCAL_KEYS.contains(fixture.getString("shownListsKey")))
        assertFalse(SettingsBackup.isSyncable(MdbListUserLists.SHOWN_LISTS_KEY))
    }

    @Test fun `the key fingerprint is short, stable and not the key`() {
        val fingerprint = MdbListUserLists.keyFingerprint("KEY")
        assertEquals(16, fingerprint.length)
        assertFalse(fingerprint.contains("KEY"))
        assertEquals(fingerprint, MdbListUserLists.keyFingerprint("KEY"))
        assertNotEquals(fingerprint, MdbListUserLists.keyFingerprint("OTHER"))
    }

    private class FixtureTransport(responses: List<MdbListHttpResponse>) : MdbListTransport {
        private val queue = ArrayDeque(responses)
        val requests = mutableListOf<String>()
        override suspend fun get(url: String): MdbListHttpResponse {
            requests += url
            return queue.removeFirstOrNull() ?: throw IOException("no more fixture responses")
        }
    }

    private fun response(spec: JSONObject): MdbListHttpResponse {
        val headers = spec.optJSONObject("headers")?.toStringMap().orEmpty()
        val body = when (val value = spec.opt("body")) {
            is String -> value
            null, JSONObject.NULL -> ""
            else -> value.toString()
        }
        return MdbListHttpResponse(spec.getInt("status"), headers, body)
    }

    private fun quota(json: JSONObject) = MdbListQuota(
        limit = if (json.isNull("limit")) null else json.getInt("limit"),
        remaining = json.getInt("remaining"),
        resetEpochSeconds = if (json.isNull("resetEpochSeconds")) null else json.getLong("resetEpochSeconds"),
    )

    private fun query(url: URI): Map<String, String> = (url.rawQuery ?: "").split("&").filter { it.isNotEmpty() }.associate { pair ->
        val name = pair.substringBefore("=")
        val value = pair.substringAfter("=", "")
        URLDecoder.decode(name, "UTF-8") to URLDecoder.decode(value, "UTF-8")
    }

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }
    private fun JSONArray.ints(): List<Int> = (0 until length()).map { getInt(it) }
    private fun JSONArray.strings(): List<String> = (0 until length()).map { getString(it) }
    private fun JSONObject.toStringMap(): Map<String, String> = keys().asSequence().associateWith { getString(it) }
    private fun JSONObject.optNullableString(name: String): String? = if (isNull(name)) null else getString(name)

    private fun fixtureFile(): File {
        val start = System.getProperty("user.dir") ?: "."
        var directory = File(start).canonicalFile
        repeat(6) {
            val candidate = File(directory, "test-fixtures/mdblist-user-lists.json")
            if (candidate.isFile) return candidate
            directory.parentFile?.let { directory = it }
        }
        error("test-fixtures/mdblist-user-lists.json was not found from $start")
    }
}
