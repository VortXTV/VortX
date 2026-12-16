package com.vortx.android.imports

import com.vortx.android.home.ImportedListCatalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.ProfileStore
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Drives the My MDBList lists model with fixture responses only: no network, no Android framework. */
@OptIn(ExperimentalCoroutinesApi::class)
class MdbListMyListsModelTest {
    private val fixture by lazy { JSONObject(fixtureFile().readText()) }

    private inner class Harness(
        scope: TestScope,
        shown: List<Int> = emptyList(),
        var key: String? = "KEY",
        var kids: Boolean = false,
        responder: suspend (String) -> MdbListHttpResponse = { fixtureResponse(it) },
    ) {
        val prefs = LayoutMemoryPreferences(
            if (shown.isEmpty()) emptyMap() else mapOf(MdbListUserLists.SHOWN_LISTS_KEY to MdbListUserLists.encodeShownLists(shown)),
        )
        val requests = mutableListOf<String>()
        val published = mutableListOf<List<ImportedListCatalog>>()
        val revision = MutableStateFlow(0L)
        val roster = MutableStateFlow<String?>("owner")
        var now = 1_000_000L
        var keyGate: CompletableDeferred<Unit>? = null
        val model = MdbListMyListsModel(
            prefs = prefs,
            readKey = { keyGate?.await(); key },
            isKids = { kids },
            viewer = { prefs.getString(ProfileStore.ACTIVE_PROFILE_KEY, null) ?: roster.value },
            transport = { url -> requests += url; responder(url) },
            resolve = { entries -> entries.mapNotNull { it.imdbId }.map { MetaItem(it, MediaType.MOVIE, it) } },
            publish = { published += it },
            dispatcher = StandardTestDispatcher(scope.testScheduler),
            clock = { now },
        )
        val rows: List<ImportedListCatalog> get() = published.lastOrNull().orEmpty()
        val paths: List<String> get() = requests.map { java.net.URI(it).path }
    }

    private fun fixtureResponse(url: String): MdbListHttpResponse {
        val path = java.net.URI(url).path
        return when {
            path == "/lists/user" -> response(fixture.getJSONObject("myLists"))
            path == "/lists/101/items" -> {
                val pages = fixture.getJSONObject("items").getJSONArray("pages")
                response(pages.getJSONObject(if (url.contains("cursor=")) 1 else 0))
            }
            path.startsWith("/lists/") -> MdbListHttpResponse(200, emptyMap(), """{"movies":[{"id":1,"rank":1,"title":"Other","imdb_id":"tt1000001","mediatype":"movie"}],"shows":[]}""")
            else -> MdbListHttpResponse(404, emptyMap(), "")
        }
    }

    @Test fun `nothing chosen means no request at all`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertTrue(harness.requests.isEmpty())
    }

    @Test fun `a chosen list paints one live row named after the list`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        val row = harness.rows.single()
        assertEquals(MdbListUserLists.rowId(101), row.id)
        assertEquals("Weekend films", row.title)
        assertEquals(listOf("tt2049403", "tt20782190", "tt7654321"), row.items.map { it.id })
        assertEquals(3, harness.requests.size)
        assertTrue(harness.requests.all { it.startsWith("https://api.mdblist.com/") })
        assertEquals(871, harness.model.state.value.quota?.remaining)
    }

    @Test fun `a list another key owns is never read`() = runTest {
        val harness = Harness(this, shown = listOf(999))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(listOf("/lists/user"), harness.requests.map { java.net.URI(it).path })
        assertTrue(harness.rows.isEmpty())
    }

    @Test fun `a Kids profile reads nothing and shows nothing`() = runTest {
        val harness = Harness(this, shown = listOf(101), kids = true)
        harness.model.start(harness.revision)
        harness.model.loadForPicker()
        advanceUntilIdle()
        assertTrue(harness.requests.isEmpty())
        assertTrue(harness.rows.isEmpty())
        assertEquals(MdbListMyListsState.Phase.Kids, harness.model.state.value.phase)
    }

    @Test fun `a missing key shows the add a key message and never reaches the network`() = runTest {
        val harness = Harness(this, shown = listOf(101), key = null)
        harness.model.start(harness.revision)
        harness.model.loadForPicker()
        advanceUntilIdle()
        assertTrue(harness.requests.isEmpty())
        assertEquals(MdbListMyListsState.Phase.Failed(MdbListFailure.MISSING_KEY), harness.model.state.value.phase)
    }

    @Test fun `a new key drops every row before anything is read again`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(1, harness.rows.size)
        val publishedBefore = harness.published.size
        harness.key = "OTHER"
        harness.revision.value = 1
        advanceUntilIdle()
        assertTrue("rows read with the old key are dropped first", harness.published[publishedBefore].isEmpty())
        assertTrue("the new account must opt in before a read", harness.rows.isEmpty())
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        assertEquals(3, harness.paths.size)
    }

    @Test fun `only a current picker result can be selected`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        harness.model.loadForPicker()
        advanceUntilIdle()
        harness.model.setShown(404, true)
        advanceUntilIdle()
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        harness.model.setShown(101, true)
        advanceUntilIdle()
        assertEquals(listOf(101), harness.model.state.value.shownIds)
        assertEquals("Weekend films", harness.rows.single().title)
        val before = harness.paths
        harness.model.setShown(101, true)
        advanceUntilIdle()
        assertEquals(before, harness.paths)
        harness.kids = true
        harness.prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, true).apply()
        advanceUntilIdle()
        harness.model.setShown(102, true)
        advanceUntilIdle()
        assertEquals(emptyList<Int>(), harness.model.state.value.shownIds)
        assertTrue(harness.rows.isEmpty())
        assertEquals(before, harness.paths)
    }

    @Test fun `a refused credentials response clears private picker names and selections`() = runTest {
        var revoked = false
        val harness = Harness(this, shown = listOf(101)) { url ->
            if (revoked) MdbListHttpResponse(403, emptyMap(), "") else fixtureResponse(url)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(1, harness.rows.size)
        revoked = true
        harness.model.refreshNow()
        advanceUntilIdle()
        assertTrue(harness.model.state.value.lists.isEmpty())
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        assertTrue(harness.rows.isEmpty())
        assertEquals(MdbListMyListsState.Phase.Failed(MdbListFailure.FORBIDDEN), harness.model.state.value.phase)
    }

    @Test fun `hiding a list drops its row with no request and is remembered`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        val before = harness.requests.size
        harness.model.setShown(101, false)
        advanceUntilIdle()
        assertEquals(before, harness.requests.size)
        assertTrue(harness.rows.isEmpty())
        assertEquals("[]", harness.prefs.getString(MdbListUserLists.SHOWN_LISTS_KEY, null))
    }

    @Test fun `a partial refresh never replaces a full live row`() = runTest {
        for (failure in listOf(MdbListFailure.DAILY_LIMIT, MdbListFailure.BAD_RESPONSE, MdbListFailure.UNAVAILABLE)) {
            var partial = false
            val harness = Harness(this, shown = listOf(101)) { url ->
                val page = fixtureResponse(url)
                when {
                    !partial || !url.contains("/items") -> page
                    failure == MdbListFailure.DAILY_LIMIT -> MdbListHttpResponse(
                        200, mapOf("X-RateLimit-Remaining" to "0"), page.body)
                    failure == MdbListFailure.BAD_RESPONSE -> fixtureResponse(url.substringBefore('?'))
                    url.contains("cursor=") -> MdbListHttpResponse(503, emptyMap(), "")
                    else -> page
                }
            }
            harness.model.start(harness.revision)
            advanceUntilIdle()
            val previous = harness.rows.single().items
            partial = true
            harness.model.refreshNow()
            advanceUntilIdle()
            assertEquals(failure, harness.model.state.value.rowFailure)
            assertEquals(previous, harness.rows.single().items)
        }
    }

    @Test fun `a changed key cannot start the next cursor or publish earlier titles`() = runTest {
        lateinit var harness: Harness
        harness = Harness(this, shown = listOf(101)) { url ->
            if (url.contains("/items")) {
                harness.key = "OTHER"
                harness.revision.value = 1
            }
            fixtureResponse(url)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(listOf("/lists/user", "/lists/101/items"), harness.paths)
        assertTrue(harness.published.all { it.isEmpty() })
    }

    @Test fun `hiding a row drops its remaining pages and skips queued reads`() = runTest {
        for (hidden in listOf(101, 102)) {
            val release = CompletableDeferred<Unit>()
            val harness = Harness(this, shown = listOf(101, 102)) { url ->
                if (url.contains("/101/items")) release.await()
                fixtureResponse(url)
            }
            harness.model.start(harness.revision)
            advanceUntilIdle()
            harness.model.setShown(hidden, false)
            advanceUntilIdle()
            release.complete(Unit)
            advanceUntilIdle()
            assertEquals(if (hidden == 101) 1 else 0, harness.paths.count { it == "/lists/$hidden/items" })
            assertEquals(1, harness.rows.size)
            assertTrue(harness.model.state.value.loadingRows.isEmpty())
        }
    }

    @Test fun `an in-flight response retains account limits and revocation after hiding the row`() = runTest {
        for (error in listOf(null, 1, 7, 0, 3)) {
            val release = CompletableDeferred<Unit>()
            val harness = Harness(this, shown = listOf(101, 102)) { url ->
                if (url.contains("/101/items")) {
                    release.await()
                    if (error == null) MdbListHttpResponse(200, mapOf("X-RateLimit-Remaining" to "0"), fixtureResponse(url).body)
                    else response(fixture.getJSONArray("errors").getJSONObject(error))
                } else fixtureResponse(url)
            }
            harness.model.start(harness.revision)
            advanceUntilIdle()
            harness.model.setShown(101, false)
            advanceUntilIdle()
            release.complete(Unit)
            advanceUntilIdle()
            assertEquals(2, harness.requests.size)
            assertTrue(harness.rows.isEmpty())
            val expected = when (error) {
                7 -> MdbListFailure.RATE_LIMITED
                0 -> MdbListFailure.INVALID_KEY
                3 -> MdbListFailure.FORBIDDEN
                else -> MdbListFailure.DAILY_LIMIT
            }
            assertEquals(expected, harness.model.state.value.rowFailure)
            if (error == 0 || error == 3) assertTrue(harness.model.state.value.shownIds.isEmpty())
        }
    }

    @Test fun `a toggle waiting for the key cannot restore a revoked choice`() = runTest {
        val release = CompletableDeferred<Unit>()
        val harness = Harness(this, shown = listOf(101)) { url ->
            if (url.contains("/101/items")) {
                release.await()
                MdbListHttpResponse(403, emptyMap(), "")
            } else fixtureResponse(url)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.keyGate = CompletableDeferred()
        harness.model.setShown(102, true)
        advanceUntilIdle()
        release.complete(Unit)
        advanceUntilIdle()
        harness.keyGate?.complete(Unit)
        advanceUntilIdle()
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        assertTrue(harness.rows.isEmpty())
        assertEquals(2, harness.requests.size)
    }

    @Test fun `the daily limit stops further list reads and keeps the message`() = runTest {
        val daily = fixture.getJSONArray("errors").getJSONObject(1)
        val harness = Harness(this, shown = listOf(101, 102)) { url ->
            if (java.net.URI(url).path == "/lists/user") response(fixture.getJSONObject("myLists")) else response(daily)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(2, harness.requests.size)
        assertEquals(MdbListFailure.DAILY_LIMIT, harness.model.state.value.rowFailure)
        assertEquals(0, harness.model.state.value.quota?.remaining)
    }

    @Test fun `a terminal cursor failure stops every later list and reports quota`() = runTest {
        for ((index, expected) in listOf(1 to MdbListFailure.DAILY_LIMIT, 7 to MdbListFailure.RATE_LIMITED,
            0 to MdbListFailure.INVALID_KEY, 3 to MdbListFailure.FORBIDDEN)) {
            val harness = Harness(this, shown = listOf(101, 102)) { url ->
                if (url.contains("cursor=")) response(fixture.getJSONArray("errors").getJSONObject(index))
                else fixtureResponse(url)
            }
            harness.model.start()
            advanceUntilIdle()
            assertEquals(listOf("/lists/user", "/lists/101/items", "/lists/101/items"), harness.paths)
            assertEquals(expected, harness.model.state.value.rowFailure)
            if (expected == MdbListFailure.INVALID_KEY || expected == MdbListFailure.FORBIDDEN) {
                assertTrue(harness.rows.isEmpty())
            } else {
                assertEquals(1, harness.rows.size)
                assertEquals(if (expected == MdbListFailure.DAILY_LIMIT) 0 else 412, harness.model.state.value.quota?.remaining)
            }
        }
    }

    @Test fun `an unusable first items page can exhaust quota but never masks a refused key`() = runTest {
        for ((status, expected) in listOf(503 to MdbListFailure.DAILY_LIMIT, 200 to MdbListFailure.DAILY_LIMIT,
            401 to MdbListFailure.INVALID_KEY, 403 to MdbListFailure.FORBIDDEN)) {
            val harness = Harness(this, shown = listOf(101, 102)) { url ->
                if (java.net.URI(url).path == "/lists/101/items")
                    MdbListHttpResponse(status, mapOf("X-RateLimit-Remaining" to "0"), "{")
                else fixtureResponse(url)
            }
            harness.model.start()
            advanceUntilIdle()
            assertEquals("HTTP $status", listOf("/lists/user", "/lists/101/items"), harness.paths)
            assertEquals(expected, harness.model.state.value.rowFailure)
            assertTrue(harness.rows.isEmpty())
            if (expected == MdbListFailure.DAILY_LIMIT) assertEquals(0, harness.model.state.value.quota?.remaining)
        }
    }

    @Test fun `the last daily request may return usable lists or a partial row but cannot start another read`() = runTest {
        for (atList in listOf(true, false)) {
            val harness = Harness(this, shown = listOf(101, 102)) { url ->
                val result = fixtureResponse(url)
                if (java.net.URI(url).path == (if (atList) "/lists/user" else "/lists/101/items"))
                    MdbListHttpResponse(200, mapOf("X-RateLimit-Remaining" to "0"), result.body)
                else result
            }
            harness.model.start()
            advanceUntilIdle()
            assertEquals(if (atList) 1 else 2, harness.requests.size)
            assertEquals(if (atList) 0 else 1, harness.rows.size)
            assertEquals(MdbListFailure.DAILY_LIMIT, harness.model.state.value.rowFailure)
            assertEquals(0, harness.model.state.value.quota?.remaining)
        }
    }

    @Test fun `only a successful refresh releases stale selection slots`() = runTest {
        val stale = (901..910).toList()
        var fail = true
        val harness = Harness(this, shown = stale) { url ->
            if (fail) MdbListHttpResponse(503, emptyMap(), "") else fixtureResponse(url)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(stale, harness.model.state.value.shownIds)
        fail = false
        harness.model.loadForPicker()
        advanceUntilIdle()
        assertEquals(10, harness.model.state.value.remainingSlots)
        assertEquals("[]", harness.prefs.getString(MdbListUserLists.SHOWN_LISTS_KEY, null))
        harness.model.setShown(101, true)
        advanceUntilIdle()
        assertEquals(listOf(101), harness.model.state.value.shownIds)
        assertEquals(1, harness.rows.size)
    }

    @Test fun `a Kids switch drops live rows`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.kids = true
        harness.prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, true).apply()
        advanceUntilIdle()
        assertTrue(harness.rows.isEmpty())
        assertEquals(MdbListMyListsState.Phase.Kids, harness.model.state.value.phase)
    }

    @Test fun `a sync that bumps the revision with the same key and nothing chosen sends nothing`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.revision.value = 1
        advanceUntilIdle()
        assertEquals(emptyList<String>(), harness.paths)
    }

    @Test fun `a native roster change without a preference write retires the old owner`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision, harness.roster)
        advanceUntilIdle()
        assertEquals(1, harness.rows.size)
        val before = harness.paths
        harness.roster.value = null
        advanceUntilIdle()
        assertTrue(harness.rows.isEmpty())
        harness.roster.value = "another owner"
        advanceUntilIdle()
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        assertEquals(before, harness.paths)
        harness.roster.value = "owner"
        advanceUntilIdle()
        assertEquals(1, harness.rows.size)
    }

    @Test fun `a profile switch with the same key and nothing chosen sends nothing`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.prefs.edit().putString(ProfileStore.ACTIVE_PROFILE_KEY, "second").apply()
        advanceUntilIdle()
        assertEquals(emptyList<String>(), harness.paths)
    }

    @Test fun `syncs with the same key never read chosen lists again`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        val afterLaunch = harness.paths
        assertEquals(listOf("/lists/user", "/lists/101/items", "/lists/101/items"), afterLaunch)
        harness.revision.value = 1
        advanceUntilIdle()
        harness.revision.value = 2
        harness.prefs.edit().putString(ProfileStore.ACTIVE_PROFILE_KEY, "second").apply()
        advanceUntilIdle()
        assertEquals(afterLaunch, harness.paths)
        assertTrue(harness.rows.isEmpty())
        assertTrue(harness.model.state.value.shownIds.isEmpty())
        harness.prefs.edit().remove(ProfileStore.ACTIVE_PROFILE_KEY).apply()
        advanceUntilIdle()
        assertEquals(listOf(101), harness.model.state.value.shownIds)
        assertEquals(1, harness.rows.size)
    }

    @Test fun `a new key with nothing chosen waits for the picker`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.key = "OTHER"
        harness.revision.value = 1
        advanceUntilIdle()
        assertEquals(emptyList<String>(), harness.paths)
        harness.model.loadForPicker()
        advanceUntilIdle()
        assertEquals(listOf("/lists/user"), harness.paths)
    }

    @Test fun `a new key while the picker is open reads the lists again`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        harness.model.loadForPicker()
        advanceUntilIdle()
        harness.key = "OTHER"
        harness.revision.value = 1
        advanceUntilIdle()
        assertEquals(listOf("/lists/user", "/lists/user"), harness.paths)
        harness.model.pickerClosed()
        advanceUntilIdle()
        harness.key = "THIRD"
        harness.revision.value = 2
        advanceUntilIdle()
        assertEquals(listOf("/lists/user", "/lists/user"), harness.paths)
    }

    @Test fun `back from Kids reads the chosen lists again`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        harness.kids = true
        harness.prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, true).apply()
        advanceUntilIdle()
        assertTrue(harness.rows.isEmpty())
        val beforeReturn = harness.requests.size
        harness.kids = false
        harness.prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, false).apply()
        advanceUntilIdle()
        assertEquals(listOf("/lists/user", "/lists/101/items", "/lists/101/items"), harness.paths.drop(beforeReturn))
        assertEquals(1, harness.rows.size)
    }

    @Test fun `coming back to the app refreshes rows at most every half hour`() = runTest {
        val harness = Harness(this, shown = listOf(101))
        harness.model.start(harness.revision)
        advanceUntilIdle()
        val afterLaunch = harness.requests.size
        harness.model.appForegrounded()
        advanceUntilIdle()
        assertEquals("a return within half an hour reads nothing", afterLaunch, harness.requests.size)
        harness.now += MdbListUserLists.REFRESH_INTERVAL_MS
        harness.model.appForegrounded()
        advanceUntilIdle()
        assertEquals(listOf("/lists/user", "/lists/101/items", "/lists/101/items"), harness.paths.drop(afterLaunch))
    }

    @Test fun `coming back to the app with nothing chosen reads nothing`() = runTest {
        val harness = Harness(this)
        harness.model.start(harness.revision)
        harness.now += MdbListUserLists.REFRESH_INTERVAL_MS * 4
        harness.model.appForegrounded()
        advanceUntilIdle()
        assertTrue(harness.requests.isEmpty())
    }

    @Test fun `a failed automatic refresh is not retried on every return`() = runTest {
        var offline = true
        val harness = Harness(this, shown = listOf(101)) { url ->
            if (offline) throw java.io.IOException("offline") else fixtureResponse(url)
        }
        harness.model.start(harness.revision)
        advanceUntilIdle()
        assertEquals(1, harness.requests.size)
        offline = false
        harness.now += 60_000
        harness.model.appForegrounded()
        advanceUntilIdle()
        assertEquals(1, harness.requests.size)
        harness.model.refreshNow()
        advanceUntilIdle()
        assertEquals(1, harness.rows.size)
    }

    private fun response(spec: JSONObject): MdbListHttpResponse {
        val headers = spec.optJSONObject("headers")?.let { json -> json.keys().asSequence().associateWith { json.getString(it) } }.orEmpty()
        val body = when (val value = spec.opt("body")) {
            is String -> value
            is JSONArray, is JSONObject -> value.toString()
            else -> ""
        }
        return MdbListHttpResponse(spec.getInt("status"), headers, body)
    }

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
