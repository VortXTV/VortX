package com.vortx.android.communityjs

import android.content.SharedPreferences
import com.vortx.android.engine.nativeDirectPlayable
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.ui.screens.CommunityJsManifestEditor
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CommunityJsAdmissionTest {
    private val root = "https://fixtures.example/addons/manifest.json"
    private val code = "module.exports.getStreams = () => []"
    private val digest = MessageDigest.getInstance("SHA-256").digest(code.toByteArray())
        .joinToString("") { "%02x".format(it) }
    private val prefs = LayoutMemoryPreferences()
    private val adult = CommunityJsProviderStore.Owner("one", "profile", Any(), Any())
    private var viewer: CommunityJsProviderStore.Owner? = adult
    private var rollout = true
    private val requests = mutableListOf<String>()
    private var download: (String) -> String? = { if (it == root) manifest(entry()) else code }
    private fun store() = CommunityJsProviderStore({ prefs }, { requests += it; download(it) }, { rollout }, { viewer })

    private fun entry(id: String = "sample") = JSONObject()
        .put("id", id).put("filename", "$id.js").put("sha256", digest)
    private fun manifest(vararg entries: JSONObject) = JSONObject().put("scrapers", JSONArray(entries.toList())).toString()
    private fun respond(vararg entries: JSONObject) {
        requests.clear()
        download = { if (it == root) manifest(*entries) else code }
    }

    @Test fun `only omission defaults to both media types and rejected entries cannot fetch code`() = runBlocking {
        val store = store()
        for (value in listOf(JSONObject.NULL, "movie", JSONArray(), JSONArray("[0]"),
            JSONArray("[\"series\"]"), JSONArray("[\"movie\",false]"), JSONArray("[\"tv\",\"other\"]"))) {
            respond(entry().put("supportedTypes", value))
            assertTrue(store.install(root).failed)
            assertEquals(listOf(root), requests)
        }
        respond(entry("first"), entry("second").put("supportedTypes", JSONArray("[\"TV\"]")))
        assertEquals(2, store.install(root).installed)
        assertEquals(listOf(setOf("movie", "tv"), setOf("tv")), store.installedProviders().map { it.supportedTypes })
        assertFalse(store.userEnabled)
    }

    @Test fun `reject ambiguous identities and malformed grants before downloading scripts`() = runBlocking {
        val store = store()
        for (bad in listOf(entry().put("enabled", "true"), entry().put("enabled", JSONObject.NULL),
            entry().put("enabled", false), entry().put("id", 5), entry().put("sha256", "bad"),
            entry().apply { remove("sha256") }, entry().put("filename", "https://other.example/sample.js"))) {
            respond(bad)
            store.install(root)
            assertEquals(listOf(root), requests)
        }
        respond(entry(), entry())
        assertTrue(store.install(root).failed)
        assertEquals(listOf(root), requests)
    }

    @Test fun `digest failure cannot admit edited code and valid peers stay ordered`() = runBlocking {
        val store = store()
        download = { when (it) {
            root -> manifest(entry("a"), entry("b"), entry("c"))
            else -> if (it.endsWith("b.js")) "$code " else code
        } }
        assertEquals(2, store.install(root).installed)
        assertEquals(listOf("a", "c"), store.installedProviders().map { it.id })
    }

    @Test fun `cache never widens malformed permissions or accepts altered code and duplicate IDs`() = runBlocking {
        val store = store()
        assertEquals(1, store.install(root).installed)
        val key = prefs.all.keys.single { (prefs.all[it] as? String)?.startsWith("[") == true }
        val original = prefs.getString(key, null)!!
        fun altered(update: (JSONArray, JSONObject) -> Unit) {
            val value = JSONArray(original)
            update(value, value.getJSONObject(0))
            prefs.edit().putString(key, value.toString()).apply()
            assertTrue(store.installedProviders().isEmpty())
        }
        altered { _, item -> item.put("types", JSONArray("[\"unknown\"]")) }
        altered { _, item -> item.put("types", JSONObject.NULL) }
        altered { _, item -> item.put("enabled", "true") }
        altered { _, item -> item.put("code", "$code ") }
        altered { array, item -> array.put(item) }
    }

    @Test fun `removing the manifest withdraws this viewer's permission across later installs`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        val prior = requireNotNull(settings.admission())
        settings.clear()
        assertFalse(store().userEnabled)
        assertFalse(store().current(prior))
        assertEquals(1, settings.install(root).installed)
        assertTrue(store().providers().isEmpty())
        assertEquals(1, store().installedProviders().size)
    }

    @Test fun `phone and TV editor cancel or remove without restoring a late manifest`() = runBlocking {
        val editor = CommunityJsManifestEditor(store().forSettings(), this)
        editor.manifest = root
        editor.action(editor.store.changes.value).invoke()
        withTimeout(3_000) { while (editor.busy) yield() }
        assertEquals("Refresh", editor.label)
        editor.store.userEnabled = true
        for (remove in listOf(false, true)) {
            val entered = CompletableDeferred<Unit>()
            val release = CountDownLatch(1)
            requests.clear()
            download = {
                entered.complete(Unit)
                check(release.await(3, TimeUnit.SECONDS))
                manifest(entry("late"))
            }
            editor.manifest = "$root?replace=true"
            assertEquals("Replace", editor.label)
            editor.action(editor.store.changes.value).invoke()
            try {
                withTimeout(3_000) { entered.await() }
                assertEquals("Cancel download", editor.label)
                if (remove) editor.remove(editor.store.changes.value) else editor.action(editor.store.changes.value).invoke()
            } finally {
                release.countDown()
            }
            val running = coroutineContext[kotlinx.coroutines.Job]!!.children.toList()
            withTimeout(3_000) { running.forEach { it.join() } }
            assertFalse(editor.busy)
            assertEquals(null, editor.message)
            assertEquals(listOf("$root?replace=true"), requests)
            assertEquals(if (remove) "" else root, editor.store.manifestUrl)
            assertEquals(!remove, editor.store.userEnabled)
        }
    }

    @Test fun `a held settings action cannot follow replacement to a different publisher`() = runBlocking {
        val editor = CommunityJsManifestEditor(store().forSettings(), this)
        assertEquals(1, editor.store.install(root).installed)
        editor.store.userEnabled = true
        val revision = editor.store.changes.value
        val allowed = editor.store.userEnabled
        val turnOff = { editor.setAllowed(revision, !allowed) }
        val exclude = { editor.select(revision, "sample", false) }
        val remove = { editor.remove(revision) }
        editor.manifest = root
        val refresh = editor.action(revision)
        val replacement = "$root?publisher=other"
        download = { if (it == replacement) manifest(entry()) else code }
        assertEquals(1, store().install(replacement).installed)
        turnOff()
        assertFalse(editor.store.userEnabled)
        exclude()
        assertTrue(editor.store.installedProviders().single().enabled)
        remove()
        assertEquals(replacement, editor.store.manifestUrl)
        requests.clear()
        refresh()
        assertFalse(editor.busy)
        assertTrue(requests.isEmpty())
        editor.setAllowed(editor.store.changes.value, true)
        editor.awaitIdle()
        assertTrue(editor.store.userEnabled)
        turnOff()
        assertTrue(editor.store.userEnabled)
        // A click can be queued before its coroutine reserves the actual download.
        editor.action(editor.store.changes.value).invoke()
        editor.setAllowed(editor.store.changes.value, false)
        assertFalse(editor.store.userEnabled)
        withTimeout(3_000) { while (editor.busy) yield() }
        assertTrue(requests.isEmpty())
        assertEquals(replacement, editor.store.manifestUrl)
    }

    private suspend fun CommunityJsManifestEditor.awaitIdle() = withTimeout(3_000) {
        while (busy) yield()
    }

    @Test fun providerEditsAndLabelsNeverOpenEncryptedPreferencesOnTheCallerThread() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        val ui = Thread.currentThread()
        val blocked = mutableListOf<String>()
        val disk = object : SharedPreferences by prefs {
            override fun getString(key: String, defValue: String?): String? {
                if (Thread.currentThread() === ui) blocked += "read"
                return prefs.getString(key, defValue)
            }
            override fun edit(): SharedPreferences.Editor {
                if (Thread.currentThread() === ui) blocked += "edit"
                return prefs.edit()
            }
        }
        val screen = CommunityJsProviderStore({ disk }, { null }, { true }, { viewer }).forSettings()
        val editor = CommunityJsManifestEditor(screen, this)
        editor.manifest = root
        assertTrue(editor.label.isNotBlank())
        editor.setAllowed(screen.changes.value, true)
        editor.awaitIdle()
        assertTrue(reader.userEnabled)
        for (selected in listOf(false, true)) {
            editor.select(screen.changes.value, "sample", selected)
            editor.awaitIdle()
            assertEquals(selected, reader.installedProviders().single().enabled)
        }
        editor.remove(screen.changes.value)
        editor.awaitIdle()
        assertTrue(reader.manifestUrl.isEmpty())
        assertEquals(emptyList<String>(), blocked)
    }

    @Test fun withdrawingRetiresLiveAndQueuedReadsBeforeStorageAndSurvivesPageCancellation() = runBlocking {
        val reader = store()
        val ui = Thread.currentThread()
        for (action in listOf("disable", "exclude", "remove")) {
            reader.clear()
            assertEquals(1, reader.install(root).installed)
            reader.userEnabled = true
            val grant = requireNotNull(reader.admission())
            val entered = CompletableDeferred<Thread>()
            val release = CountDownLatch(1)
            val disk = object : SharedPreferences by prefs {
                override fun edit(): SharedPreferences.Editor {
                    entered.complete(Thread.currentThread())
                    if (Thread.currentThread() !== ui) check(release.await(3, TimeUnit.SECONDS))
                    return prefs.edit()
                }
            }
            val page = Job(coroutineContext[Job])
            val screen = CommunityJsProviderStore({ disk }, { null }, { true }, { viewer }).forSettings()
            val editor = CommunityJsManifestEditor(screen, CoroutineScope(coroutineContext + page))
            val revision = screen.changes.value
            try {
                when (action) {
                    "disable" -> editor.setAllowed(revision, false)
                    "exclude" -> editor.select(revision, "sample", false)
                    else -> editor.remove(revision)
                }
                assertFalse(reader.current(grant))
                assertFalse(withTimeout(3_000) { entered.await() } === ui)
                assertEquals(null, reader.admission())
                editor.setAllowed(revision, true)
                viewer = adult.copy(access = Any())
                assertTrue(store().providers().isEmpty())
            } finally {
                page.cancel()
                release.countDown()
                withTimeout(3_000) { page.join() }
                viewer = adult
            }
            assertFalse(reader.current(grant))
            assertTrue(reader.providers().isEmpty())
            assertFalse(reader.needsRemoval)
            when (action) {
                "disable" -> assertFalse(reader.userEnabled)
                "exclude" -> assertFalse(reader.installedProviders().single().enabled)
                else -> assertTrue(reader.manifestUrl.isEmpty())
            }
        }
    }

    @Test fun canceledOrReplacedViewerCannotApproveAfterSlowCacheRead() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        reader.userEnabled = true
        reader.setProviderEnabled("sample", false)
        val ui = Thread.currentThread()
        for (replace in listOf(true, false)) {
            val entered = CompletableDeferred<Thread>()
            val release = CountDownLatch(1)
            val disk = object : SharedPreferences by prefs {
                override fun getString(key: String, defValue: String?): String? {
                    if (key.startsWith("providers:")) {
                        entered.complete(Thread.currentThread())
                        if (Thread.currentThread() !== ui) check(release.await(3, TimeUnit.SECONDS))
                    }
                    return prefs.getString(key, defValue)
                }
            }
            val page = Job(coroutineContext[Job])
            val screen = CommunityJsProviderStore({ disk }, { null }, { true }, { viewer }).forSettings()
            val editor = CommunityJsManifestEditor(screen, CoroutineScope(coroutineContext + page))
            try {
                editor.select(screen.changes.value, "sample", true)
                assertFalse(withTimeout(3_000) { entered.await() } === ui)
                if (replace) viewer = adult.copy(access = Any()) else page.cancel()
                release.countDown()
                editor.awaitIdle()
                assertEquals(null, editor.message)
            } finally {
                page.cancel()
                release.countDown()
                withTimeout(3_000) { page.join() }
                viewer = adult
            }
            assertFalse(reader.needsRemoval)
            assertFalse(reader.installedProviders().single().enabled)
            assertTrue(reader.providers().isEmpty())
        }
    }

    @Test fun approvalLostDuringMarkerCommitRestoresOnlyAnUnchangedEncryptedRecord() = runBlocking {
        for (mode in listOf("page closed", "access replaced", "cleanup failed", "encrypted write started")) {
            val journal = LayoutMemoryPreferences()
            val reader = CommunityJsProviderStore({ prefs }, { download(it) }, { true }, { viewer }, { journal })
            respond(entry(), entry("peer"))
            assertEquals(2, reader.install(root).installed)
            reader.userEnabled = true
            reader.setProviderEnabled("sample", false)
            val before = prefs.all
            val page = Job(coroutineContext[Job])
            val postWrite = mode == "encrypted write started"
            val observed = if (postWrite) prefs else journal
            // The fixture notifies listeners synchronously inside commit, before it returns.
            val loseAccess = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
                if (key != null && observed.contains(key)) {
                    if (mode == "page closed") page.cancel() else viewer = adult.copy(access = Any())
                }
            }
            val markerStorage = object : SharedPreferences by journal {
                override fun edit(): SharedPreferences.Editor {
                    if (mode == "cleanup failed" && journal.all.isNotEmpty()) error("synthetic cleanup failure")
                    return journal.edit()
                }
            }
            val screen = CommunityJsProviderStore({ prefs }, { null }, { true }, { viewer }, { markerStorage }).forSettings()
            val editor = CommunityJsManifestEditor(screen, CoroutineScope(coroutineContext + page))
            try {
                observed.registerOnSharedPreferenceChangeListener(loseAccess)
                try {
                    editor.select(screen.changes.value, "sample", true)
                    editor.awaitIdle()
                    assertTrue(page.isCancelled || viewer != adult)
                } finally {
                    observed.unregisterOnSharedPreferenceChangeListener(loseAccess)
                    page.cancel()
                    withTimeout(3_000) { page.join() }
                    viewer = adult
                }
                if (!postWrite) assertEquals(before, prefs.all)
                val blocked = mode == "cleanup failed" || postWrite
                assertEquals(mode, blocked, journal.all.isNotEmpty())
                assertEquals(mode, blocked, reader.needsRemoval)
                if (blocked) {
                    assertTrue(reader.providers().isEmpty())
                } else {
                    assertTrue(reader.userEnabled)
                    assertEquals("peer", reader.providers().single().id)
                }
            } finally {
                reader.clear()
            }
        }
    }

    @Test fun failedAsyncOptOutDeniesReadmissionUntilRemoval() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        reader.userEnabled = true
        val unavailable = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor = error("synthetic write failure")
        }
        val screen = CommunityJsProviderStore({ unavailable }, { null }, { true }, { viewer }, { prefs }).forSettings()
        val editor = CommunityJsManifestEditor(screen, this)
        try {
            editor.setAllowed(screen.changes.value, false)
            editor.awaitIdle()
            assertTrue(reader.needsRemoval)
            assertEquals(null, store().admission())
            reader.userEnabled = true
            assertTrue(reader.providers().isEmpty())
        } finally {
            reader.clear()
        }
        assertFalse(reader.needsRemoval)
        assertFalse(reader.userEnabled)
    }

    @Test fun supersededDownloadFailureNeverAppearsAgainstNewSettings() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        val entered = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val screen = CommunityJsProviderStore({ prefs }, {
            entered.complete(Unit)
            check(release.await(3, TimeUnit.SECONDS))
            null
        }, { true }, { viewer }).forSettings()
        val editor = CommunityJsManifestEditor(screen, this)
        editor.manifest = root
        editor.action(screen.changes.value).invoke()
        try {
            withTimeout(3_000) { entered.await() }
            reader.clear()
        } finally {
            release.countDown()
        }
        editor.awaitIdle()
        assertEquals(null, editor.message)
        assertTrue(reader.manifestUrl.isEmpty())
    }

    @Test fun `settings distinguish saved choices from active providers without fetching`() = runBlocking {
        val settings = store().forSettings()
        fun status() = settings.managementStatus(settings.installedProviders())
        assertEquals("Install", settings.installLabel(root))
        assertTrue(status().contains("No manifest"))
        assertTrue(requests.isEmpty())
        assertEquals(1, settings.install(root).installed)
        requests.clear()
        assertEquals("Refresh", settings.installLabel("https://fixtures.example/addons"))
        assertEquals("Replace", settings.installLabel("$root?different=true"))
        assertTrue(status().contains("Off for this profile"))
        settings.userEnabled = true
        rollout = false
        assertTrue(status().contains("unavailable"))
        rollout = true
        assertTrue(status().contains("selected providers"))
        settings.setProviderEnabled("sample", false)
        assertTrue(status().contains("No providers are selected"))
        assertTrue(requests.isEmpty())
        respond()
        val removal = settings.refresh()
        assertTrue(removal.message.contains("No enabled providers"))
        assertTrue(status().contains("Refresh"))
        assertEquals("Refresh", settings.installLabel(root))
        assertTrue(settings.manifestUrl.isNotEmpty())
        viewer = null
        assertTrue(status().contains("adult profile"))
    }

    @Test fun `a different manifest with the same provider ID requires a new profile opt in`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        assertEquals(1, settings.refresh().installed)
        assertTrue(store().featureEnabled)
        val replacement = "$root?publisher=other"
        download = { null }
        assertTrue(settings.install(replacement).failed)
        assertEquals(root, settings.manifestUrl)
        assertEquals(1, store().providers().size)
        download = { if (it == replacement) manifest(entry()) else code }
        assertEquals(1, settings.install(replacement).installed)
        assertFalse(store().userEnabled)
        assertTrue(store().providers().isEmpty())
        settings.userEnabled = true
        assertEquals("sample", store().providers().single().id)
    }

    @Test fun `same manifest with new script bytes needs a fresh decision before any lookup`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        val change = "$code // second revision"
        val changedDigest = MessageDigest.getInstance("SHA-256").digest(change.toByteArray()).toHexString()
        val oldGrant = requireNotNull(settings.admission())
        download = {
            if (it == root) manifest(entry().put("sha256", changedDigest)) else {
                assertFalse(settings.current(oldGrant))
                change
            }
        }
        val result = store().refresh()
        assertEquals(1, result.installed)
        val reader = store()
        assertEquals(change, reader.installedProviders().single().code)
        var lookups = 0
        val source = CommunityJsProviderSource(reader, { _, _ -> lookups++; "12" }, {
            CommunityJsRuntime.Result.Success(listOf(stream()))
        })
        try {
            source.refresh(this, "tt1234567", "movie", null, null, 1)
            withTimeout(3_000) { source.settled.first { it } }
            assertEquals(0, lookups)
            assertTrue(source.groups.value.isEmpty())
            assertFalse(reader.userEnabled)
            assertTrue(result.message.contains("off"))
            settings.userEnabled = true
            assertEquals(change, reader.providers().single().code)
            assertFalse(reader.current(oldGrant))
        } finally { source.close() }
    }

    @Test fun `same bytes at a changed script endpoint require review even after reopening`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        val original = requireNotNull(settings.admission())
        respond(entry().put("filename", "other/sample.js"))
        assertEquals(1, store().refresh().installed)
        assertFalse(settings.current(original))
        assertFalse(store().userEnabled)
        assertTrue(store().providers().isEmpty())
        store().userEnabled = true
        assertEquals(1, store().refresh().installed)
        assertEquals("sample", settings.providers().single().id)
    }

    @Test fun `refresh cannot infer a reviewed endpoint for an older saved script`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        val key = adult.key("providers")
        val rows = JSONArray(prefs.getString(key, null)!!)
        rows.getJSONObject(0).remove("endpointDigest")
        prefs.edit().putString(key, rows.toString()).apply()
        assertEquals(1, store().refresh().installed)
        assertFalse(settings.userEnabled)
        assertTrue(settings.providers().isEmpty())
    }

    @Test fun `a failed endpoint replacement retires retained playback before the script fetch`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        val source = CommunityJsProviderSource(store(), { _, _ -> "1" }, {
            CommunityJsRuntime.Result.Success(listOf(stream()))
        })
        try {
            source.refresh(this, "tt1234567", "movie", null, null, 1)
            withTimeout(3_000) { source.settled.first { it } }
            val row = source.groups.value.single().streams.single()
            val player = requireNotNull(nativeDirectPlayable(row))
            assertTrue(player.providerIsCurrent())
            download = {
                if (it == root) manifest(entry().put("filename", "moved/sample.js")) else {
                    assertFalse(player.providerIsCurrent())
                    assertEquals(null, nativeDirectPlayable(row))
                    null
                }
            }
            assertTrue(settings.refresh().failed)
            withTimeout(3_000) { source.groups.first { it.isEmpty() } }
            respond(entry())
            assertEquals(1, settings.refresh().installed)
            assertTrue(settings.providers().isEmpty())
            settings.userEnabled = true
            assertFalse(player.providerIsCurrent())
        } finally { source.close() }
    }

    @Test fun `widening movie access to TV cannot inherit approval`() = runBlocking {
        val settings = store()
        respond(entry().put("supportedTypes", JSONArray().put("movie")))
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        assertFalse(settings.providers().single().supports("tv"))
        respond(entry())
        assertEquals(1, store().refresh().installed)
        assertFalse(settings.userEnabled)
        assertTrue(settings.providers().isEmpty())
        settings.userEnabled = true
        assertTrue(settings.providers().single().supports("tv"))
    }

    @Test fun `a new provider ID cannot inherit approval from the same list`() = runBlocking {
        val settings = store()
        assertEquals(1, settings.install(root).installed)
        settings.userEnabled = true
        respond(entry(), entry("new"))
        assertEquals(2, store().refresh().installed)
        assertFalse(settings.userEnabled)
        val editor = CommunityJsManifestEditor(settings.forSettings(), this)
        val previouslyShown = settings.changes.value
        respond(entry(), entry("new"), entry("later"))
        assertEquals(3, store().refresh().installed)
        editor.setAllowed(previouslyShown, true)
        assertFalse(settings.userEnabled)
        assertTrue(settings.providers().isEmpty())
    }

    @Test fun `equivalent grants keep live work and a narrowing retires it without new consent`() = runBlocking {
        val settings = store()
        respond(entry(), entry("peer"))
        assertEquals(2, settings.install(root).installed)
        settings.userEnabled = true
        val before = requireNotNull(settings.admission())
        respond(entry("peer"), entry().put("sha256", digest.uppercase())
            .put("supportedTypes", JSONArray().put("TV").put("movie").put("tv")))
        assertEquals(2, store().refresh().installed)
        assertTrue(settings.current(before))
        assertEquals(2, settings.providers(before).size)
        respond(entry().put("name", "Renamed provider"), entry("peer"))
        assertEquals(2, store().refresh().installed)
        assertTrue(settings.current(before))
        assertEquals("Renamed provider", settings.installedProviders().first { it.id == "sample" }.name)
        respond(entry().put("supportedTypes", JSONArray().put("movie")))
        assertEquals(1, store().refresh().installed)
        assertFalse(settings.current(before))
        assertEquals(setOf("movie"), settings.providers().single().supportedTypes)
    }

    @Test fun `refresh cannot reenable an opted out provider or download its script`() = runBlocking {
        val store = store()
        respond(entry(), entry("other"))
        store.userEnabled = true
        assertEquals(2, store.install(root).installed)
        store.setProviderEnabled("sample", false)
        respond(entry(), entry("other"))
        assertFalse(store().refresh().failed)
        assertFalse(store.installedProviders().first { it.id == "sample" }.enabled)
        assertEquals(listOf(root, "https://fixtures.example/addons/other.js"), requests)
        assertEquals(listOf("other"), store.providers().filter { it.enabled }.map { it.id })
    }

    @Test fun `temporary omission from a refresh does not undo an explicit provider opt out`() = runBlocking {
        val store = store()
        respond(entry(), entry("other"))
        store.userEnabled = true
        assertEquals(2, store.install(root).installed)
        store.setProviderEnabled("sample", false)
        respond(entry("other"))
        assertEquals(1, store.refresh().installed)
        respond(entry("sample"), entry("other"))
        store.refresh()
        assertFalse(requests.any { it.endsWith("sample.js") })
        assertTrue(store.hasMissingExclusions(store.installedProviders()))
        assertEquals(listOf("other"), store.providers().map { it.id })
    }

    @Test fun `verified removals and restrictions survive failures of every replacement script`() = runBlocking {
        val store = store()
        for (withdrawal in listOf(
            manifest(),
            manifest(entry("new")),
            manifest(entry().put("enabled", false), entry("new")),
            manifest(entry().put("supportedTypes", JSONArray("[\"movie\"]"))),
            manifest(entry().put("sha256", "a".repeat(64))),
        )) {
            respond(entry())
            assertEquals(1, store.install(root).installed)
            store.userEnabled = true
            download = { if (it == root) withdrawal else null }
            store.refresh()
            assertTrue(store().providers().isEmpty())
        }
        respond(entry())
        assertEquals(1, store.install(root).installed)
        store.userEnabled = true
        download = { if (it == root) manifest(entry()) else null }
        assertTrue(store.refresh().failed)
        assertEquals("sample", store.providers().single().id)
    }

    @Test fun `manifest denial retires playback before a replacement peer can stall`() = runBlocking {
        val store = store()
        store.userEnabled = true
        assertEquals(1, store.install(root).installed)
        val original = requireNotNull(store.admission())
        var withdrawn = false
        download = {
            if (it == root) manifest(entry().put("enabled", false), entry("peer"))
            else {
                withdrawn = !store.current(original) && store().providers().isEmpty()
                null
            }
        }
        assertTrue(store.refresh().failed)
        assertTrue(withdrawn)
        assertTrue(store.providers().isEmpty())
    }

    @Test fun `ambiguous JSON permissions cannot be used by the registry or cache`() = runBlocking {
        val store = store()
        val duplicate = """{"scrapers":[{"id":"a","filename":"a.js","sha256":"$digest","enabled":true,"enabled":false}]}"""
        download = { if (it == root) duplicate else code }
        assertTrue(store.install(root).failed)
        assertEquals(listOf(root), requests)
        respond(entry())
        assertEquals(1, store.install(root).installed)
        val key = prefs.all.keys.single { (prefs.all[it] as? String)?.startsWith("[") == true }
        val original = requireNotNull(prefs.getString(key, null))
        prefs.edit().putString(key, original.replace("\"enabled\":true", "\"enabled\":true,\"enabled\":false")).apply()
        assertTrue(store().installedProviders().isEmpty())
    }

    @Test fun `a grant read inside a permission edit cannot survive its commit`() = runBlocking {
        val reader = store()
        var captured: CommunityJsProviderStore.Admission? = null
        val intercept = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor {
                captured = reader.admission()?.takeIf { reader.providers(it).isNotEmpty() }
                return prefs.edit()
            }
        }
        val writer = CommunityJsProviderStore({ intercept }, { null }, { rollout }, { viewer })
        for (edit in listOf<() -> Unit>({ writer.userEnabled = false },
            { writer.setProviderEnabled("sample", false) }, { writer.clear() })) {
            reader.clear()
            reader.userEnabled = true
            assertEquals(1, reader.install(root).installed)
            edit()
            assertFalse(captured?.let(reader::current) == true)
            assertTrue(reader.providers().isEmpty())
        }
    }

    @Test fun `while a preference swap is being published neither the old nor a new grant is usable`() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        reader.userEnabled = true
        val before = requireNotNull(reader.admission())
        val snapshots = mutableListOf<Pair<Boolean, Boolean>>()
        val observer = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
            snapshots += reader.current(before) to (reader.admission() != null)
        }
        prefs.registerOnSharedPreferenceChangeListener(observer)
        val replacement = "$root?publisher=two"
        download = { if (it == replacement) manifest(entry("next")) else code }
        try {
            assertEquals(1, store().install(replacement).installed)
        } finally {
            prefs.unregisterOnSharedPreferenceChangeListener(observer)
        }
        assertTrue(snapshots.isNotEmpty())
        assertTrue(snapshots.none { it.first || it.second })
        assertTrue(reader.providers().isEmpty())
    }

    @Test fun anIndependentWithdrawalMarkerSurvivesEncryptedStorageFailureAndIsScopedToItsViewer() = runBlocking {
        val markers = LayoutMemoryPreferences()
        fun settings(storage: SharedPreferences, journal: SharedPreferences = markers) =
            CommunityJsProviderStore({ storage }, { download(it) }, { true }, { viewer }, { journal })
        val blockedStorage = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor = error("synthetic encrypted store failure")
        }
        val reader = settings(prefs)
        try {
            assertEquals(1, reader.install(root).installed)
            reader.userEnabled = true
            settings(blockedStorage).forSettings().userEnabled = false
            assertTrue(reader.needsRemoval)
            assertTrue(markers.all.keys.single().matches(Regex("[0-9a-f]{64}")))
            val restart = settings(LayoutMemoryPreferences(prefs.all.mapValues { it.value }),
                LayoutMemoryPreferences(markers.all.mapValues { it.value }))
            viewer = adult.copy(lifetime = Any(), access = Any())
            assertFalse(restart.userEnabled)
            assertTrue(restart.providers().isEmpty())
            viewer = adult.copy(account = "other")
            assertFalse(restart.needsRemoval)
            viewer = adult.copy(profile = "other")
            assertFalse(restart.needsRemoval)
            viewer = adult
            restart.clear()
            assertFalse(restart.needsRemoval)
            assertTrue(restart.installedProviders().isEmpty())
        } finally {
            viewer = adult
            reader.clear()
        }
    }

    @Test fun rejectedWithdrawalKeepsOldEncryptedGrantsBlockedAcrossRestart() = runBlocking {
        val targets = setOf("enabled", "disabledIds", "providers", "manifest").map(adult::key).toSet()
        val failing = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor {
                val base = prefs.edit()
                return object : SharedPreferences.Editor by base {
                    private var rejected = false
                    override fun putBoolean(key: String, value: Boolean) = apply {
                        rejected = rejected || key in targets
                        base.putBoolean(key, value)
                    }
                    override fun putStringSet(key: String, values: MutableSet<String>?) = apply {
                        rejected = rejected || key in targets
                        base.putStringSet(key, values)
                    }
                    override fun remove(key: String) = apply {
                        rejected = rejected || key in targets
                        base.remove(key)
                    }
                    override fun apply() { if (!rejected) base.apply() }
                    override fun commit(): Boolean = !rejected && base.commit()
                }
            }
        }
        val settings = CommunityJsProviderStore({ failing }, { null }, { true }, { viewer }).forSettings()
        val withdrawals = listOf<() -> Unit>({ settings.userEnabled = false },
            { settings.setProviderEnabled("sample", false) }, { settings.clear() })
        for (withdraw in withdrawals) {
            try {
                assertEquals(1, store().install(root).installed)
                store().userEnabled = true
                val grant = requireNotNull(store().admission())
                val before = prefs.all.keys.toSet()
                withdraw()
                assertFalse(store().current(grant))
                assertTrue(store().needsRemoval)
                assertFalse(store().userEnabled)
                assertTrue(prefs.getBoolean(adult.key("enabled"), false))
                val durable = prefs.all.mapValues { it.value }
                val marker = (durable.keys - before).single()
                assertTrue(marker.matches(Regex("[0-9a-f]{64}")))
                val restored = LayoutMemoryPreferences(durable)
                val fresh = adult.copy(lifetime = Any(), access = Any())
                val restarted = CommunityJsProviderStore({ restored }, { error("unexpected fetch") }, { true }, { fresh })
                assertTrue(restarted.needsRemoval)
                assertTrue(restarted.providers().isEmpty())
                assertTrue(restarted.refresh().failed)
                assertTrue(restarted.managementStatus(emptyList()).contains("until"))
                restarted.userEnabled = true
                assertFalse(restarted.userEnabled)
                restarted.clear()
                assertFalse(restarted.needsRemoval)
                assertFalse(restored.contains(marker))
                assertFalse(restarted.userEnabled)
            } finally {
                store().clear()
            }
        }
    }

    @Test fun unreadableRecoveryStorageStillAttemptsWithdrawalAndRetiresLiveReaders() = runBlocking {
        val reader = store()
        val unavailable = CommunityJsProviderStore({ prefs }, { null }, { true }, { viewer },
            { error("synthetic recovery storage failure") })
        for (withdraw in listOf<() -> Unit>({ unavailable.userEnabled = false },
            { unavailable.setProviderEnabled("sample", false) }, { unavailable.clear() })) {
            try {
                assertEquals(1, reader.install(root).installed)
                reader.userEnabled = true
                val previous = requireNotNull(reader.admission())
                withdraw()
                assertFalse(reader.current(previous))
                assertFalse(prefs.getBoolean(adult.key("enabled"), false))
                assertTrue(reader.managementStatus(emptyList()).contains("before closing"))
            } finally {
                reader.clear()
            }
        }
    }

    @Test fun `a failed local withdrawal blocks new readers until successful removal`() = runBlocking {
        val broken = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor = error("unavailable")
        }
        val settings = CommunityJsProviderStore({ broken }, { null }, { rollout }, { viewer })
        for (action in listOf<() -> Unit>({ settings.clear() }, { settings.userEnabled = false },
            { settings.setProviderEnabled("sample", false) })) {
            val reader = store()
            try {
                assertEquals(1, reader.install(root).installed)
                reader.userEnabled = true
                val grant = requireNotNull(reader.admission())
                action()
                assertFalse(reader.current(grant))
                assertFalse(store().userEnabled)
                assertTrue(store().providers().isEmpty())
                reader.userEnabled = true
                assertTrue(reader.providers().isEmpty())
            } finally {
                reader.clear()
            }
        }
    }

    @Test fun `an interrupted denial retires peer access without deleting unrelated providers`() = runBlocking {
        val screen = store()
        for (field in listOf("disabledIds", "manifest", "providers")) {
            val broken = object : SharedPreferences by prefs {
                override fun getString(key: String, defValue: String?): String? {
                    if (key == adult.key(field)) error("temporarily unavailable")
                    return prefs.getString(key, defValue)
                }
                override fun getStringSet(key: String, defValues: MutableSet<String>?): MutableSet<String>? {
                    if (key == adult.key(field)) error("temporarily unavailable")
                    return prefs.getStringSet(key, defValues)
                }
            }
            try {
                respond(entry(), entry("peer"))
                assertEquals(2, screen.install(root).installed)
                screen.userEnabled = true
                val grant = requireNotNull(screen.admission())
                val settings = CommunityJsProviderStore({ broken }, { null }, { rollout }, { viewer })
                settings.setProviderEnabled("sample", false)
                assertFalse(screen.current(grant))
                assertEquals(listOf("sample", "peer"), screen.installedProviders().map { it.id })
                if (field == "providers") {
                    assertEquals(listOf("peer"), screen.providers().map { it.id })
                } else {
                    assertTrue(screen.needsRemoval)
                    assertTrue(screen.providers().isEmpty())
                }
            } finally {
                screen.clear()
            }
        }
    }

    @Test fun `an interrupted clear remains visible and recoverable only for its own profile`() = runBlocking {
        val broken = object : SharedPreferences by prefs {
            override fun edit(): SharedPreferences.Editor {
                val base = prefs.edit()
                return object : SharedPreferences.Editor by base {
                    // Keep fluent writes on this rejecting editor for both the marker and removal.
                    override fun putBoolean(key: String, value: Boolean): SharedPreferences.Editor =
                        apply { base.putBoolean(key, value) }
                    override fun remove(key: String): SharedPreferences.Editor = apply { base.remove(key) }
                    override fun apply() = error("apply interrupted")
                    override fun commit(): Boolean = false
                }
            }
        }
        val settings = CommunityJsProviderStore({ broken }, { null }, { rollout }, { viewer })
        val reader = store()
        try {
            assertEquals(1, reader.install(root).installed)
            reader.userEnabled = true
            settings.clear()
            assertTrue(reader.needsRemoval)
            assertTrue(reader.managementStatus(emptyList()).contains("before closing"))
            assertTrue(store().providers().isEmpty())
            assertTrue(store().install(root).failed)
            viewer = adult.copy(profile = "other")
            assertFalse(reader.needsRemoval)
            assertEquals(1, reader.install(root).installed)
            reader.userEnabled = true
            assertTrue(reader.providers().isNotEmpty())
            viewer = adult.copy(lifetime = Any())
            assertTrue(reader.needsRemoval)
        } finally {
            viewer = adult
            reader.clear()
        }
        assertFalse(reader.needsRemoval)
        assertFalse(reader.userEnabled)
        assertTrue(reader.manifestUrl.isEmpty())
    }

    @Test fun `an unreadable saved origin cannot be mistaken for an approved first install`() = runBlocking {
        val reader = store()
        assertEquals(1, reader.install(root).installed)
        reader.userEnabled = true
        prefs.edit().putInt(adult.key("manifest"), 3).apply()
        assertTrue(reader.providers().isEmpty())
        val replacement = "$root?replacement=true"
        download = { if (it == replacement) manifest(entry("other")) else code }
        reader.install(replacement)
        assertTrue(reader.providers().isEmpty())
        assertFalse(reader.userEnabled)
        reader.clear()
        assertFalse(reader.install(replacement).failed)
        assertTrue(reader.providers().isEmpty())
    }

    @Test fun `an interrupted body cannot take out good peers or replace the registry after cancellation`() = runBlocking {
        val store = store()
        download = { when {
            it == root -> manifest(entry("missing"), entry("accepted"))
            it.endsWith("missing.js") -> throw IOException("interrupted")
            else -> code
        } }
        assertEquals(1, store.install(root).installed)
        val entered = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        download = {
            if (it == root) manifest(entry("late"), entry("never"), entry("accepted"))
            else {
                entered.complete(Unit)
                check(release.await(3, TimeUnit.SECONDS))
                code
            }
        }
        val job = launch { store.refresh() }
        try {
            withTimeout(3_000) { entered.await() }
            job.cancel()
        } finally { release.countDown() }
        withTimeout(3_000) { job.join() }
        assertFalse(requests.any { it.endsWith("never.js") })
        assertEquals("accepted", store.installedProviders().single().id)
    }

    @Test fun `reviewed URL retains configured query and blocks credential or cross origin scripts`() {
        assertEquals("$root?variant=small", CommunityJsUrlPolicy.manifestUrl("$root?variant=small"))
        assertEquals("$root?variant=small", CommunityJsUrlPolicy.manifestUrl("https://fixtures.example/addons?variant=small"))
        assertEquals(null, CommunityJsUrlPolicy.manifestUrl("https://user@fixtures.example/manifest.json"))
        assertEquals(null, CommunityJsUrlPolicy.providerUrl(root, "//other.example/a.js"))
        assertEquals(null, CommunityJsUrlPolicy.providerUrl(root, "%2e%2e/a.js"))
    }

    @Test fun `newest same manifest wins across store instances`() = runBlocking {
        val store = store()
        download = {
            respond(entry("newer"))
            runBlocking { assertEquals(1, store().install(root).installed) }
            manifest(entry("older"))
        }
        assertTrue(store.install(root).failed)
        assertEquals("newer", store.installedProviders().single().id)
        assertFalse(requests.any { it.endsWith("older.js") })
    }

    @Test fun `remove disable and account replacement retire in flight updates before another fetch`() = runBlocking {
        val store = store()
        val actions = listOf<() -> Unit>(
            { store().clear() }, { store().setProviderEnabled("sample", false) },
            { store().userEnabled = false }, { viewer = adult.copy(lifetime = Any()) },
            { viewer = adult.copy(account = "other") }, { viewer = null }, { rollout = false },
        )
        for (action in actions) {
            viewer = adult
            rollout = true
            store.userEnabled = true
            respond(entry())
            store.clear()
            assertEquals(1, store.install(root).installed)
            requests.clear()
            download = { if (it == root) manifest(entry("a"), entry("b")) else { action(); code } }
            assertTrue(store.refresh().failed)
            assertFalse(requests.any { it.endsWith("b.js") })
            assertFalse(store.installedProviders().any { it.id == "a" })
        }
    }

    @Test fun `a queued settings action cannot follow the user into a second account`() = runBlocking {
        val screen = store().forSettings()
        viewer = adult.copy(account = "other")
        val other = store()
        other.userEnabled = true
        assertEquals(1, other.install(root).installed)
        requests.clear()
        screen.clear()
        screen.userEnabled = false
        assertTrue(screen.install(root).failed)
        assertTrue(requests.isEmpty())
        assertTrue(other.featureEnabled)
        assertEquals("sample", other.providers().single().id)
    }

    @Test fun `an unconfirmed or different viewer cannot use or clear another grant`() = runBlocking {
        val store = store()
        store.userEnabled = true
        assertEquals(1, store.install(root).installed)
        for (other in listOf(null, adult.copy(account = "other"), adult.copy(profile = "other"))) {
            viewer = other
            assertFalse(store.featureEnabled)
            assertTrue(store.installedProviders().isEmpty())
            assertTrue(store.manifestUrl.isEmpty())
            store.clear()
        }
        viewer = null
        requests.clear()
        assertTrue(store.install(root).failed)
        assertTrue(requests.isEmpty())
        viewer = adult
        assertEquals("sample", store.providers().single().id)
    }

    private fun stream(headers: Map<String, String> = emptyMap()) = CommunityJsRuntime.ProviderStream(
        null, null, "https://media.example/movie.m3u8", null, null, headers, emptyList(),
    )

    @Test fun `one URL retains each distinct request but case and order alone do not split it`() {
        val provider = CommunityJsProviderStore.Provider("a", "A", setOf("movie"), code, true)
        val first = stream(mapOf("Referer" to "one", "Origin" to "origin"))
        val second = stream(mapOf("Referer" to "two", "Origin" to "origin"))
        val duplicate = stream(mapOf("origin" to "origin", "referer" to "two"))
        val both = stream(linkedMapOf("Origin" to "origin", "Referer" to "one", "referer" to "two"))
        val base = CommunityJsProviderSource.mapGroup(provider, listOf(first))!!
        val extra = CommunityJsProviderSource.mapGroup(provider, listOf(first, second, duplicate, both))!!
        val merged = CommunityJsProviderSource.merge(listOf(base), listOf(extra))
        assertEquals(listOf(first.headers, second.headers, both.headers), merged.flatMap { it.streams }.map { it.requestHeaders })
    }

    @Test fun `an old lookup with a reused generation cannot execute or clear the next result`() = runBlocking {
        val store = store()
        store.userEnabled = true
        assertEquals(1, store.install(root).installed)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val finished = CompletableDeferred<Unit>()
        val source = CommunityJsProviderSource(store, { id, _ ->
            if (id == "tt1234567") {
                entered.complete(Unit)
                withContext(NonCancellable) { release.await() }
                finished.complete(Unit)
                "1"
            } else "2"
        }, { invocation ->
            CommunityJsRuntime.Result.Success(listOf(stream(mapOf("Origin" to invocation.tmdbId))))
        })
        try {
            source.refresh(this, "tt1234567", "movie", null, null, 1)
            withTimeout(3_000) { entered.await() }
            source.refresh(this, "tt2345678", "movie", null, null, 1)
            withTimeout(3_000) { source.settled.first { it } }
            release.complete(Unit)
            withTimeout(3_000) { finished.await() }
            assertEquals("2", source.groups.value.single().streams.single().requestHeaders["Origin"])
            store().userEnabled = false
            assertTrue(withTimeout(3_000) { source.groups.first { it.isEmpty() } }.isEmpty())
        } finally {
            release.complete(Unit)
            source.close()
        }
    }

    @Test fun `owner retirement during execution rejects subsequent script calls and publication`() = runBlocking {
        val store = store()
        store.userEnabled = true
        respond(entry(), entry("second"))
        assertEquals(2, store.install(root).installed)
        val calls = mutableListOf<String>()
        val source = CommunityJsProviderSource(store, { _, _ -> "1" }, { invocation ->
            calls += invocation.provider.id
            assertTrue(invocation.admitted())
            viewer = adult.copy(access = Any())
            assertFalse(invocation.admitted())
            CommunityJsRuntime.Result.Success(listOf(stream()))
        })
        source.refresh(this, "tt1234567", "movie", null, null, 1)
        withTimeout(3_000) { source.settled.first { it } }
        assertEquals(listOf("sample"), calls)
        assertTrue(source.groups.value.isEmpty())
        source.close()
    }

    @Test fun `a retired account cannot tap a retained row or reuse existing playback`() = runBlocking {
        val store = store()
        store.userEnabled = true
        assertEquals(1, store.install(root).installed)
        val changes = MutableStateFlow(0)
        val source = CommunityJsProviderSource(store, { _, _ -> "1" }, {
            CommunityJsRuntime.Result.Success(listOf(stream(mapOf("Origin" to "one"))))
        }, changes)
        try {
            source.refresh(this, "tt1234567", "movie", null, null, 1)
            withTimeout(3_000) { source.settled.first { it } }
            val row = source.groups.value.single().streams.single()
            val playback = requireNotNull(nativeDirectPlayable(row))
            assertTrue(playback.providerIsCurrent())
            viewer = adult.copy(lifetime = Any())
            changes.value += 1
            withTimeout(3_000) { source.groups.first { it.isEmpty() } }
            assertEquals(null, nativeDirectPlayable(row))
            assertFalse(playback.providerIsCurrent())
        } finally { source.close() }
    }

    @Test fun `a changed transport or rollout cannot inherit a reviewed playback grant`() = runBlocking {
        val store = store()
        store.userEnabled = true
        assertEquals(1, store.install(root).installed)
        val source = CommunityJsProviderSource(store, { _, _ -> "1" }, {
            CommunityJsRuntime.Result.Success(listOf(stream(mapOf("Origin" to "one"))))
        })
        try {
            source.refresh(this, "tt1234567", "movie", null, null, 1)
            withTimeout(3_000) { source.settled.first { it } }
            val row = source.groups.value.single().streams.single()
            val playback = requireNotNull(nativeDirectPlayable(row))
            assertEquals(null, nativeDirectPlayable(row.copy(requestHeaders = mapOf("Origin" to "two"))))
            assertEquals(null, nativeDirectPlayable(row.copy(url = "https://media.example/different")))
            assertEquals(null, nativeDirectPlayable(row.copy(communityJsTransport = false)))
            rollout = false
            assertEquals(null, nativeDirectPlayable(row))
            assertFalse(playback.providerIsCurrent())
            CommunityJsProviderStore.rolloutChanged()
            withTimeout(3_000) { source.groups.first { it.isEmpty() } }
            rollout = true
            assertFalse(playback.providerIsCurrent())
        } finally { source.close() }
    }

    @Test fun `no title lookup while off or unsupported and no stale publication after revocation`() = runBlocking {
        val store = store()
        respond(entry().put("supportedTypes", JSONArray("[\"movie\"]")), entry("second").put("supportedTypes", JSONArray("[\"movie\"]")))
        assertEquals(2, store.install(root).installed)
        var lookups = 0
        val invoked = mutableListOf<String>()
        val source = CommunityJsProviderSource(store, { _, _ -> lookups++; "42" }, {
            invoked += it.provider.id
            store().clear()
            CommunityJsRuntime.Result.Success(listOf(stream()))
        })
        suspend fun refresh(generation: Long, media: String) {
            source.refresh(this, "tt1234567", media, null, null, generation)
            withTimeout(3_000) { source.settled.first { it } }
        }
        refresh(1, "movie")
        store.userEnabled = true
        refresh(2, "tv")
        assertEquals(0, lookups)
        refresh(3, "movie")
        assertEquals(listOf("sample"), invoked)
        assertTrue(source.groups.value.isEmpty())
        source.close()
    }
}
