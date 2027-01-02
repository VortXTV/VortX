package com.vortx.android.engine

import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.data.SearchPageAction
import com.vortx.android.data.SearchPageSnapshot
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.nzb.NzbIndexerConfig
import com.vortx.android.nzb.NzbIndexerStore
import com.vortx.android.nzb.NzbSearchReport
import com.vortx.android.singularity.SourceIndexAuthorization
import com.vortx.android.singularity.SourceIndexLifecycle
import com.vortx.android.data.searchPagesForDisplay
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.Playable
import com.vortx.android.model.Episode
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.PickerLaunchSelection
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.stats.WatchStatsModel
import java.io.File
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class VortxNativeSessionTest {
    @Test fun historyRequestsTreatAPreEpochClockAsUnknown() {
        assertEquals(0L, ownerHistorySeconds(Long.MIN_VALUE))
        assertEquals(0L, ownerHistorySeconds(-1_000L))
        assertEquals(0L, ownerHistorySeconds(0L))
        assertEquals(86_400L, ownerHistorySeconds(86_400_999L))
    }

    @Test fun onlyAcceptedMergeEventsCarryAWatchClockWarning() {
        val event = JSONObject().put("event", "native_sync_merged")
        val response = JSONObject().put("ok", true).put("events", JSONArray().put(event))
        fun clock() = VortxNativeSession.watchClockWarning(response)
        assertEquals(false, clock())
        event.put("watchOrderUnresolved", "true")
        assertEquals(false, clock())
        event.put("watchOrderUnresolved", true)
        assertEquals(true, clock())
        response.put("ok", false)
        assertNull(clock())
        response.put("ok", true)
        event.put("event", "progress")
        assertNull(clock())
    }

    private val scope = VortxAccountScope("account-A", "owner")
    private class Store : VortxCheckpointStore {
        var value: String? = null
        var failRead = false
        var failWrite = false
        var mismatch = false
        override fun read(scope: VortxAccountScope): String? { check(!failRead); return if (mismatch) "{}" else value }
        override fun commit(scope: VortxAccountScope, snapshot: String) { check(!failWrite); value = snapshot }
    }
    private class Runtime : VortxRuntimeBindings {
        val values = mutableMapOf<Long, String>()
        var created = 0
        var next = 0L
        var dispatched = 0
        var receive: (JSONObject) -> Unit = {}
        var approvedMeta: String? = null
        var progressProfile: String? = null
        fun profile(id: String, owner: Boolean) = JSONObject().put("id", id).put("name", id).put("owner", owner).put("deleted", false)
            .put("account", JSONObject().put("kind", "local_only"))
            .put("addons", "share_primary").put("parental", JSONObject().put("kids", false)).put("settings", JSONObject().put("disabledAddons", JSONArray()))
        fun library() = JSONObject().put("items", JSONArray()).put("history", JSONArray()).put("resume", JSONObject()).put("watched", JSONObject()).put("cwBoard", JSONArray())
        override fun create(ownerId: String, ownerName: String): Long {
            created++
            return hydrate(JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put(ownerId, profile(ownerId, true)).put("guest", profile("guest", false))))
                .put("activeProfileId", ownerId).put("libraries", JSONObject().put(ownerId, library()).put("guest", library())).toString())
        }
        override fun hydrate(snapshot: String): Long = (++next).also { values[it] = JSONObject(snapshot).toString() }
        var stateReads = 0
        var playbackReads = 0
        var playbackSnapshot: JSONObject? = null
        override fun state(handle: Long) = values[handle].also { stateReads++ }
        override fun delta(handle: Long): String? = error("Session must checkpoint full state, not drain deltas")
        override fun resolve(handle: Long, request: String): String {
            val query = JSONObject(request)
            if (query.getString("kind") == "meta" && approvedMeta != null) {
                if (query.getJSONObject("meta").getString("id") != approvedMeta) query.put("meta", JSONObject.NULL)
                return query.toString()
            }
            if (query.getString("kind") == "resume_point") {
                val state = JSONObject(values[handle]!!)
                return JSONObject().put("kind", "resume_point").put("resume", if (query.getString("id") == state.optString("fixtureVideoId"))
                    JSONObject().put("offsetMs", state.getLong("fixtureProgress")) else JSONObject.NULL).toString()
            }
            if (query.getString("kind") == "profile_playback") {
                playbackReads++
                return (playbackSnapshot ?: JSONObject().put("kind", "profile_playback")
                    .put("profileId", query.getString("profileId")).put("continueWatching", JSONArray()).put("history", JSONArray())
                    .put("watchedVideoIdsByTitle", JSONObject()).put("watchedTitles", JSONObject())).toString()
            }
            if (query.getString("kind") != "installed_addons") return "{\"kind\":\"error\"}"
            val id = query.getString("profileId")
            val records = JSONObject(values[handle]!!).getJSONObject("nativeSync").getJSONObject("addons").optJSONObject(id)?.optJSONObject("records") ?: JSONObject()
            return JSONObject().put("kind", "installed_addons").put("profileId", id).put("addons", JSONArray(records.keys().asSequence()
                .map { records.getJSONObject(it) }.filter { it.optJSONObject("value") != null && it.getLong("addedAt") > it.getLong("removedAt") }.map { it.getJSONObject("value") }.toList())).toString()
        }
        override fun free(handle: Long) { check(values.remove(handle) != null) }
        override fun dispatch(handle: Long, action: String): String {
            dispatched++
            val state = JSONObject(requireNotNull(values[handle])); val input = JSONObject(action)
            when (input.getString("type")) {
                "bind_sync_scope" -> state.put("nativeSync", JSONObject().put("schemaVersion", 1).put("scope", input.getString("scope")).put("ownerProfileId", "owner")
                    .put("profiles", JSONObject()).put("addons", JSONObject()).put("libraries", JSONObject()).put("watches", JSONObject()))
                "switch_profile" -> state.put("activeProfileId", input.getString("id"))
                "add_library_item" -> state.getJSONObject("libraries").getJSONObject(input.getString("profileId")).getJSONArray("items").put(input.getJSONObject("item"))
                "get_state" -> Unit
                "merge_native_sync" -> receive(state)
                "report_progress" -> {
                    progressProfile = state.getString("activeProfileId")
                    state.put("fixtureProgress", input.getLong("positionMs")).put("fixtureVideoId", input.getString("videoId"))
                }
                "reorder_addons" -> state.put("fixtureReorder", input)
                "remove_addon", "install_addon" -> {
                    val records = state.getJSONObject("nativeSync").getJSONObject("addons")
                        .getJSONObject(input.getString("profileId")).getJSONObject("records")
                    val value = input.optJSONObject("addon")
                    val address = (value ?: input).getString("transportUrl")
                    val record = records.optJSONObject(address) ?: JSONObject().put("removedAt", 0)
                    if (value == null) record.put("removedAt", record.getLong("addedAt") + 1)
                    else {
                        val now = maxOf(record.optLong("addedAt"), record.getLong("removedAt")) + 1
                        if (record.optLong("addedAt") <= record.getLong("removedAt")) record.put("addedAt", now)
                        record.put("valueAt", now).put("value", value)
                    }
                    records.put(address, record)
                }
                else -> return "{\"ok\":false}"
            }
            values[handle] = state.toString()
            return "{\"ok\":true}"
        }
    }
    private class Transport : VortxResourceTransport {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val fixture = JSONObject(File("../../test/fixtures/native-resource-contract.json").readText())
        var observeRequest: ((JSONObject) -> Unit)? = null
        var suppliesResource: ((JSONObject) -> Boolean)? = null
        var emptyStreams = false
        var failedStreams = false
        var failedCatalog = ""
        var emptyCatalogGroups = false
        val catalogVisits = java.util.Collections.synchronizedList(mutableListOf<Pair<String, String?>>())
        val catalogQueries = java.util.Collections.synchronizedList(mutableListOf<String>())
        var catalogPage: ((String?) -> JSONArray)? = null
        val catalogSkips = java.util.Collections.synchronizedList(mutableListOf<String>())
        override fun makeCancellation() = object : VortxResourceCancellation { override fun cancel() {}; override fun close() {} }
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
            val input = JSONObject(requestJson); val request = input.getJSONObject("request")
            observeRequest?.invoke(input)
            if (request.getString("id") == "slow" || request.getJSONArray("extra").toString().contains("slow")) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
            val skip = request.getJSONArray("extra").let { extras -> (0 until extras.length()).map { extras.getJSONArray(it) }.find { it.getString(0) == "skip" }?.getString(1) }
            if (request.getString("resource") == "catalog") {
                catalogVisits += request.getString("id") to skip
                val extras = request.getJSONArray("extra")
                for (i in 0 until extras.length()) {
                    val extra = extras.getJSONArray(i)
                    if (extra.getString(0) == "search") catalogQueries += extra.getString(1)
                }
            }
            if (skip != null) catalogSkips += skip
            val content = when {
                request.getString("resource") != "catalog" -> fixture.getJSONObject(request.getString("resource"))
                catalogPage != null -> JSONObject().put("metas", catalogPage!!.invoke(skip))
                skip != null -> JSONObject().put("metas", JSONArray())
                else -> fixture.getJSONObject("catalog")
            }
            val addons = input.getJSONArray("addons")
            val noGroups = suppliesResource?.invoke(input) == false ||
                (emptyStreams && request.getString("resource") == "stream") ||
                (emptyCatalogGroups && request.getString("resource") == "catalog")
            return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId")).put("generation", input.getLong("generation"))
                .put("request", request).put("cancelled", false).put("groups", JSONArray((0 until if (noGroups) 0 else addons.length()).map {
                    JSONObject().put("addonId", addons.getJSONObject(it).getString("id")).put("status", if (failedStreams && request.getString("resource") == "stream" || failedCatalog == request.getString("id")) "error" else "ready").put("content", content)
                })).toString()
        }
    }
    private fun open(runtime: Runtime = Runtime(), store: Store = Store(), transport: Transport = Transport()) =
        VortxNativeSession.open(scope, "Owner", runtime, store, transport, true)
    private fun request(id: String) = VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, "series", id) to listOf(VortxResourceAddon("a", "https://fixture.invalid/manifest.json", "{}"))

    @Test fun `host-only intent comparison excludes native fields but preserves every unsupported preference`() {
        val profile = JSONObject().put("id", "owner").put("name", "Original").put("avatar", "star")
            .put("playback", JSONObject().put("audioLang", "eng")).put("future", JSONObject().put("value", 1))
        val before = JSONObject().put("owner", profile).put("modifiedSeconds", 1.0)
        val native = JSONObject(before.toString()).put("modifiedSeconds", 2.0)
        native.getJSONObject("owner").put("name", "New").put("pin", "sha256:fixture").put("isKids", true)
            .put("familyEdit", true).put("accentID", "blue").put("oled", true).put("textScale", 1.1).put("disabledAddons", JSONArray())
        assertFalse(NativeHostProfiles.hasUnexportedChanges(before, native))
        for ((field, value) in listOf("avatar" to "moon", "playback" to JSONObject().put("audioLang", "fra"),
            "discovery" to JSONObject().put("hideLiveTab", true), "future" to JSONObject().put("value", 2),
            "addonPreferences" to JSONObject().put("disabledAddonURLsOverride", JSONArray()))) {
            val changed = JSONObject(native.toString()); changed.getJSONObject("owner").put(field, value)
            assertTrue(NativeHostProfiles.hasUnexportedChanges(before, changed))
        }
    }

    @Test fun `rejected legacy reconciliation is held while the native merge commits`() {
        val runtime = Runtime(); val store = Store()
        val merge = JSONObject().put("type", "merge_native_sync").put("document", JSONObject())
        fun reconcile(tag: String) = JSONObject().put("type", NativeLegacyReconciliationPolicy.ACTION)
            .put("material", JSONObject().put("fixture", tag))
        open(runtime, store).use { session ->
            assertEquals(null, session.heldLegacyReconciliation)
            // The fixture kernel rejects reconcile_legacy_sync like a real unclocked legacy delta.
            session.dispatch(listOf(merge, reconcile("rejected"), JSONObject().put("type", "switch_profile").put("id", "guest")))
            assertEquals("guest", session.read().state.getString("activeProfileId"))
            assertEquals("unclassified", session.heldLegacyReconciliation)
            assertTrue("held material must not become the retained baseline",
                JSONObject(requireNotNull(store.value)).isNull("legacyImportMaterial"))
            val committed = store.value
            assertTrue(runCatching { session.dispatch(listOf(reconcile("a"), reconcile("b"))) }.isFailure)
            assertTrue(runCatching { session.dispatch(listOf(merge, JSONObject().put("type", "unsupported"))) }.isFailure)
            assertEquals(committed, store.value)
        }
    }

    @Test fun `legacy rejection codes keep kernel phrases and drop anything else`() {
        assertEquals("legacy_membership_descriptor/addition_lacks_newer_install_clock", NativeLegacyReconciliationPolicy.rejectionCode(
            JSONObject().put("ok", false).put("error", "legacy membership descriptor/addition lacks newer install clock").toString()))
        assertEquals("unclassified", NativeLegacyReconciliationPolicy.rejectionCode(
            JSONObject().put("ok", false).put("error", "invalid type: string \"tt1234\", expected u64").toString()))
        assertEquals("unclassified", NativeLegacyReconciliationPolicy.rejectionCode("{\"ok\":false}"))
        assertEquals("unclassified", NativeLegacyReconciliationPolicy.rejectionCode("not json"))
    }

    @Test fun `failed durable writes dispatches and readback never publish candidate`() {
        val runtime = Runtime(); val store = Store()
        open(runtime, store).use { session ->
            val original = session.read().state.toString(); val owner = session.read().owner
            store.failWrite = true
            assertTrue(runCatching { session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest"))) }.isFailure)
            assertEquals(original, session.read().state.toString()); assertEquals(owner, session.read().owner); assertEquals(1, runtime.values.size)
            store.failWrite = false
            assertTrue(runCatching { session.dispatch(listOf(JSONObject().put("type", "unsupported"))) }.isFailure)
            assertEquals(original, session.read().state.toString())
            store.mismatch = true
            assertTrue(runCatching { session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest"))) }.isFailure)
            assertEquals(owner, session.read().owner); assertEquals(1, runtime.values.size)
        }
        assertTrue(runtime.values.isEmpty())
    }
    @Test fun `unavailable malformed and cross-owner snapshots never create empty account`() {
        val runtime = Runtime(); val store = Store().also { it.failRead = true }
        assertTrue(runCatching { open(runtime, store) }.isFailure); assertEquals(0, runtime.created)
        store.failRead = false; store.value = "{}"
        assertTrue(runCatching { open(runtime, store) }.isFailure); assertEquals(0, runtime.created)
        val good = Store(); open(store = good).close()
        store.value = JSONObject(good.value!!).put("hostProfilePreferences", "invalid").toString()
        assertTrue(runCatching { open(runtime, store) }.isFailure); assertEquals(0, runtime.created)
        val foreign = JSONObject(good.value!!).put("nativeSync", JSONObject(good.value!!).getJSONObject("nativeSync").put("scope", "account-B"))
        store.value = foreign.toString()
        assertTrue(runCatching { open(runtime, store) }.isFailure); assertEquals(0, runtime.created)
        assertTrue(runCatching { VortxNativeSession.open(scope, "Owner", runtime, Store(), Transport()) }.isFailure)
    }
    @Test fun `original encrypted checkpoint read cannot cross stores or survive ABA`() {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-authority-test-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        try {
            val original = VortxNativeSession.open(scope, "Owner", Runtime(), store, Transport(), true).use { it.read().state.toString() }
            val target = directory.listFiles()!!.single()
            val ciphertextA = target.readBytes()
            val readA = store.captureCheckpoint(scope)
            store.requireCurrentCheckpoint(scope, readA)
            val readB = store.compareAndCommitCheckpoint(scope, readA, original)
            assertTrue(runCatching { store.compareAndCommitCheckpoint(scope, readA, original) }.isFailure)
            assertTrue(runCatching { VortxEncryptedCheckpointStore(directory) { key }.requireCurrentCheckpoint(scope, readB) }.isFailure)
            // Even restoring identical encrypted bytes in this synthetic directory cannot revive
            // a capability from before the intervening write in the same writer generation.
            target.writeBytes(ciphertextA)
            assertTrue(runCatching { store.requireCurrentCheckpoint(scope, readA) }.isFailure)
            assertTrue(runCatching { store.requireCurrentCheckpoint(scope, readB) }.isFailure)
            val forged = NativeCheckpointRead(original, store, scope, 2, ciphertextA)
            assertTrue(runCatching { store.requireCurrentCheckpoint(scope, forged) }.isFailure)
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }
    @Test fun `captured absence is create only and tamper never becomes absence`() {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-create-only-test-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        try {
            val absent = store.captureCheckpoint(scope)
            assertNull(absent.plaintext)
            VortxNativeSession.open(scope, "Owner", Runtime(), store, Transport(), true).use { }
            // The presentation JSON and exact persisted JSON can serialize fields differently.
            // Compare the committed plaintext and ciphertext across the rejected first-write CAS.
            val original = requireNotNull(store.captureCheckpoint(scope).plaintext)
            val target = directory.listFiles()!!.single()
            val ciphertext = target.readBytes()
            assertTrue(runCatching { store.compareAndCommitCheckpoint(scope, absent, original) }.isFailure)
            assertEquals(original, store.read(scope))
            assertArrayEquals(ciphertext, target.readBytes())
            val bytes = ciphertext.copyOf()
            bytes[bytes.lastIndex] = (bytes.last().toInt() xor 1).toByte()
            target.writeBytes(bytes)
            assertTrue(runCatching { store.captureCheckpoint(scope) }.isFailure)

            val racedDirectory = Files.createTempDirectory(directory.toPath(), "intervening-winner-").toFile()
            try {
                val contender = VortxEncryptedCheckpointStore(racedDirectory) { key }
                val winnerStore = VortxEncryptedCheckpointStore(racedDirectory) { key }
                val winner = JSONObject(original).put("activeProfileId", "guest").toString()
                val contenderRuntime = Runtime()
                var winnerBytes: ByteArray? = null
                val failed = runCatching {
                    VortxNativeSession.open(scope, "Owner", contenderRuntime, contender, Transport(),
                        allowNewAccount = true, verifyCandidate = {
                            winnerStore.commit(scope, winner)
                            winnerBytes = racedDirectory.listFiles()!!.single().readBytes()
                        }).use { }
                }.exceptionOrNull()
                assertEquals("Native checkpoint changed", failed?.message)
                assertTrue(contenderRuntime.values.isEmpty())
                assertArrayEquals(requireNotNull(winnerBytes), racedDirectory.listFiles()!!.single().readBytes())
                assertEquals(winner, contender.read(scope))
            } finally { racedDirectory.deleteRecursively() }

            val resealedDirectory = Files.createTempDirectory(directory.toPath(), "resealed-first-").toFile()
            try {
                val resealedTarget = File(resealedDirectory, "native-state-v1-${scope.digest}.sealed")
                val independent = VortxEncryptedCheckpointStore(resealedDirectory) { key }
                var keyReads = 0
                var stagedCiphertext: ByteArray? = null
                var winnerCiphertext: ByteArray? = null
                var exactPlaintext: String? = null
                val contender = VortxEncryptedCheckpointStore(resealedDirectory) {
                    keyReads++
                    if (keyReads == 2) {
                        // The first key read sealed the candidate. The second decrypts
                        // its readback after the destination bytes have been read.
                        stagedCiphertext = resealedTarget.readBytes()
                        exactPlaintext = requireNotNull(independent.read(scope))
                        independent.commit(scope, requireNotNull(exactPlaintext))
                        winnerCiphertext = resealedTarget.readBytes()
                    }
                    key
                }
                val contenderRuntime = Runtime()
                val failure = runCatching {
                    VortxNativeSession.open(scope, "Owner", contenderRuntime, contender, Transport(), allowNewAccount = true).use { }
                }.exceptionOrNull()
                assertEquals("Native checkpoint changed", failure?.message)
                assertTrue(contenderRuntime.values.isEmpty())
                assertFalse(requireNotNull(stagedCiphertext).contentEquals(requireNotNull(winnerCiphertext)))
                assertArrayEquals(requireNotNull(winnerCiphertext), resealedTarget.readBytes())
                assertEquals(exactPlaintext, independent.read(scope))
            } finally { resealedDirectory.deleteRecursively() }

            val retired = VortxEncryptedCheckpointStore(File(directory, "retired-first")) { key }
            val retiredRuntime = Runtime()
            var current = true
            val refused = runCatching {
                VortxNativeSession.open(scope, "Owner", retiredRuntime, retired, Transport(),
                    allowNewAccount = true, verifyCandidate = { current = false }, isAccountCurrent = { current }).use { }
            }.exceptionOrNull()
            assertEquals("Native account changed", refused?.message)
            assertNull(retired.captureCheckpoint(scope).plaintext)
            assertTrue(retiredRuntime.values.isEmpty())
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }
    @Test fun `AES GCM checkpoint survives cold read and rejects tamper wrong key wrong account`() {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-session-test-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        val runtime = Runtime()
        try {
            val (before, written) = VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), true).use {
                it.read().state.toString().toByteArray() to requireNotNull(store.read(scope))
            }
            // The snapshot sorts object keys. Compare the projection losslessly, then cold-read the exact plaintext.
            assertTrue(OHJson.equal(before, written.toByteArray()))
            val cold = VortxEncryptedCheckpointStore(directory) { key }
            assertTrue("Cold read must preserve every byte", written == cold.read(scope))
            val target = directory.listFiles()!!.single()
            assertFalse(target.readBytes().toString(Charsets.UTF_8).contains("account-A"))
            VortxNativeSession.open(scope, "Owner", runtime, cold, Transport()).use {
                assertTrue(OHJson.equal(before, it.read().state.toString().toByteArray()))
            }
            val wrong = VortxEncryptedCheckpointStore(directory) { KeyGenerator.getInstance("AES").apply { init(256) }.generateKey() }
            assertTrue(runCatching { wrong.read(scope) }.isFailure)
            val other = VortxAccountScope("account-B", "owner")
            target.copyTo(File(directory, "native-state-v1-${other.digest}.sealed"))
            assertTrue(runCatching { store.read(other) }.isFailure)
            val bytes = target.readBytes(); bytes[bytes.lastIndex] = (bytes.last().toInt() xor 1).toByte(); target.writeBytes(bytes)
            assertTrue(runCatching { VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), true) }.isFailure)
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }
    @Test fun `encrypted account locator preserves exact owner and rejects corruption missing state or rebind`() {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-locator-test-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        try {
            assertNull(store.discover(scope.accountID))
            assertTrue(runCatching { store.remember(scope) }.isFailure)
            VortxNativeSession.open(scope, "Owner", Runtime(), store, Transport(), true).close()
            assertTrue(runCatching { store.verifyFreshAccount(scope.copy(accountID = "new-account")) }.isFailure)
            store.remember(scope)
            store.verifyFreshAccount(scope.copy(accountID = "new-account"))
            assertEquals(scope, VortxEncryptedCheckpointStore(directory) { key }.discover(scope.accountID))
            assertTrue(runCatching { store.remember(scope.copy(ownerProfileID = "different")) }.isFailure)
            assertNull(store.discover("foreign-account"))
            val locator = directory.listFiles()!!.single { it.name.startsWith("native-account-") }
            val state = directory.listFiles()!!.single { it.name.startsWith("native-state-") }
            assertFalse(locator.readBytes().toString(Charsets.UTF_8).contains(scope.ownerProfileID))
            val sealedState = state.readBytes(); state.delete()
            assertTrue(runCatching { store.discover(scope.accountID) }.isFailure)
            state.writeBytes(sealedState)
            val sealedLocator = locator.readBytes(); sealedLocator[12] = (sealedLocator[12].toInt() xor 1).toByte(); locator.writeBytes(sealedLocator)
            assertTrue(runCatching { store.discover(scope.accountID) }.isFailure)
            assertEquals(String(sealedState, Charsets.ISO_8859_1), String(state.readBytes(), Charsets.ISO_8859_1))
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun `old encrypted adjacent encoded credentials fail before hydration without rewriting checkpoint`() {
        val directory = Files.createTempDirectory(File("build").toPath(), "native-retained-guard-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        try {
            val baseline = VortxNativeSession.open(scope, "Owner", Runtime(), store, Transport(), true).use { it.read().state.toString() }
            val encodedCases = listOf("{\"authKey\":\"fixture-only-secret\"}", "{malformed")
                .map { java.util.Base64.getEncoder().encodeToString(it.toByteArray()) }
            for (encoded in encodedCases) for (field in listOf("hostProfilePreferences", "legacyImportMaterial", "hostDocument")) {
                val state = JSONObject(baseline)
                val payload = JSONObject().put("future", encoded)
                when (field) {
                    "hostProfilePreferences" -> state.put(field, JSONObject().put("modifiedSeconds", 999.0).put("owner", payload))
                    "hostDocument" -> state.put(field, payload).put("excludedCredentialPaths", JSONArray())
                    else -> state.put(field, payload.put("schemaVersion", 1).put("roster", JSONArray()).put("deletedProfileIds", JSONArray())
                        .put("addons", JSONObject()).put("libraries", JSONObject()).put("watches", JSONObject()).put("identityLinks", JSONObject()))
                }
                // Simulate the prior experimental writer: valid AES-GCM and raw credential-key
                // validation, but a previously opaque encoded string in an adjacent host carrier.
                store.commit(scope, state.toString())
                val file = directory.listFiles()!!.single(); val sealed = file.readBytes()
                val runtime = Runtime()
                assertTrue(runCatching { VortxNativeSession.open(scope, "Owner", runtime, store, Transport(),
                    initialHostProfiles = JSONObject().put("modifiedSeconds", 1.0)) }.isFailure)
                assertEquals(0L, runtime.next); assertEquals(0, runtime.created)
                assertArrayEquals(sealed, file.readBytes()); assertEquals(state.toString(), store.read(scope))
            }
            val clean = JSONObject(baseline).put("hostDocument", JSONObject().put("future",
                java.util.Base64.getEncoder().encodeToString("{\"safe\":true}".toByteArray())))
                .put("excludedCredentialPaths", JSONArray())
            store.commit(scope, clean.toString())
            VortxNativeSession.open(scope, "Owner", Runtime(), store, Transport()).use {
                assertEquals(clean.getJSONObject("hostDocument").toString(), it.read().state.getJSONObject("hostDocument").toString())
            }
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }
    @Test fun `independent consumers load concurrently while a profile switch fences late results`() = runBlocking {
        val transport = Transport()
        open(transport = transport).use { session ->
            val owner = session.read().owner
            val old = async(Dispatchers.Default) { runCatching { session.load("board", owner, listOf(request("slow"))) } }
            assertTrue(transport.entered.await(5, TimeUnit.SECONDS))
            assertEquals(1, session.load("discover", owner, listOf(request("popular"))).size)
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), owner)
            transport.release.countDown()
            assertTrue(old.await().isFailure); assertFalse(session.accepts(owner))
            assertFalse(session.acceptsSourceOwner(owner))
            val guest = session.playbackOwner()
            assertTrue(session.acceptsSourceOwner(guest))
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", owner.profileID)), guest)
            val returned = session.playbackOwner()
            assertEquals(owner.profileID, returned.profileID)
            assertTrue(session.acceptsSourceOwner(returned))
            assertFalse(session.acceptsSourceOwner(owner))
            assertFalse(session.acceptsSourceOwner(guest))
            assertTrue(runCatching { session.dispatch(listOf(JSONObject().put("type", "get_state")), owner) }.isFailure)
        }
    }
    @Test fun switchedProfileRevokesSourceBeforeRetirementCallbacksEvenOnFailure() {
        for (failure in listOf("none", "hook", "retirement")) {
            val runtime = Runtime()
            var retired: (() -> Unit)? = null
            val bindings = object : VortxRuntimeBindings by runtime {
                override fun free(handle: Long) {
                    runtime.free(handle)
                    retired?.invoke()
                }
            }
            var notify: (() -> Unit)? = null
            VortxNativeSession.open(scope, "Owner", bindings, Store(), Transport(), true,
                beforeOwnerChange = { notify?.invoke() }).use { session ->
                val owner = session.read().owner
                val stale = mutableListOf<Boolean>()
                fun reenter() {
                    stale += session.acceptsSourceOwner(owner)
                    stale += session.retainsPlaybackOwner(owner)
                    stale += runCatching { session.playbackResumeMs(owner, "tt-fixture") }.isSuccess
                }
                retired = { reenter(); check(failure != "retirement") { "Retirement failed" } }
                notify = { reenter(); check(failure != "hook") { "Hook failed" } }
                val result = runCatching {
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), owner)
                }
                retired = null
                notify = null
                assertEquals(failure, failure == "none", result.isSuccess)
                assertTrue(failure, stale.isNotEmpty())
                assertFalse("Stale profile accepted during $failure: $stale", stale.any { it })
                assertFalse(session.acceptsSourceOwner(owner))
                assertFalse(session.retainsPlaybackOwner(owner))
            }
        }
    }

    @Test fun `authenticated account revocation fences reads even without repository reacquisition`() {
        var current = true
        VortxNativeSession.open(scope, "Owner", Runtime(), Store(), Transport(), true) { current }.use { session ->
            val owner = session.read().owner; current = false
            assertFalse(session.acceptsSourceOwner(owner))
            assertTrue(runCatching { session.playbackOwner() }.isFailure)
            assertFalse(session.accepts(owner)); assertTrue(runCatching { session.read() }.isFailure)
        }
    }
    @Test fun `reopening the same account rejects old playback tokens and series card mutations`() = runBlocking {
        val runtime = Runtime(); val store = Store(); var session = open(runtime, store)
        val repo = NativeCatalogRepository { session }
        val oldOwner = repo.continueWatchingOwner()
        val context = PlaybackContext(PlaybackContext.Owner("owner", true), "movie", "movie", "movie", null, null,
            "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
        val token = repo.beginPlaybackSession(context, oldOwner).getOrThrow()
        repo.reportProgress(token, 1000, 10000).getOrThrow()
        session.close(); session = open(runtime, store)
        try {
            assertNotEquals(oldOwner, repo.continueWatchingOwner())
            assertTrue(repo.beginPlaybackSession(context.copy(nativeSessionRevision = oldOwner.revision), repo.continueWatchingOwner()).isFailure)
            val before = session.read().state.toString(); val dispatches = runtime.dispatched
            assertTrue(repo.reportProgress(token, 2000, 10000).isFailure)
            assertTrue(repo.setCatalogWatched(MetaItem("series", MediaType.SERIES, "Series"), true).isFailure)
            assertTrue(repo.setWatched(MediaType.SERIES, "series", true).isFailure)
            assertEquals(before, session.read().state.toString()); assertEquals(dispatches, runtime.dispatched)
        } finally { session.close() }
    }
    @Test fun `completed parsing cannot publish across same screen replacement or empty clear`() = runBlocking {
        open().use { session ->
            val owner = session.read().owner
            val old = session.load("search", owner, listOf(request("popular")))
            assertEquals("old", session.publish("search", owner, old) { "old" })
            val cleared = session.load("search", owner, emptyList())
            assertEquals("empty", session.publish("search", owner, cleared) { "empty" })
            assertTrue(runCatching { session.publish("search", owner, old) { "stale" } }.isFailure)
        }
    }
    @Test fun `configured addon URLs retain percent encoded path identity`() {
        val repo = NativeCatalogRepository { error("No session required") }
        assertEquals("https://addon.example/config%2Fsecret%3Fvalue/manifest.json", repo.normalizedAddonUrl("https://ADDON.example/config%2Fsecret%3Fvalue/"))
        assertNull(repo.normalizedAddonUrl("https://addon.example/manifest.json?token=never-forward"))
    }
    private fun catalogFixture(
        transport: Transport, hidden: Set<String> = emptySet(), secondProvider: String? = null, catalogs: JSONArray? = null,
        runtime: Runtime = Runtime(),
        manifestUrl: String = "https://fixture.invalid/manifest.json",
        fixtureScope: VortxAccountScope = scope,
        configure: (JSONObject) -> Unit = {},
    ): VortxNativeSession {
        val store = Store()
        VortxNativeSession.open(fixtureScope, "Owner", runtime, store, transport, true).close()
        val state = JSONObject(store.value!!)
        val addon = JSONObject().put("transportUrl", manifestUrl).put("flags", JSONObject()).put("manifest", JSONObject()
            .put("id", "fixture").put("name", "Fixture").put("catalogs", JSONArray().put(JSONObject().put("type", "series").put("id", "popular")
                .put("extra", JSONArray().put(JSONObject().put("name", "search")).put(JSONObject().put("name", "skip"))))).put("resources", JSONArray(listOf("catalog", "meta", "stream", "subtitles"))))
        addon.getJSONObject("manifest").getJSONArray("catalogs").put(JSONObject().put("type", "series").put("id", "broken")
            .put("extra", JSONArray().put(JSONObject().put("name", "search"))))
        if (catalogs != null) addon.getJSONObject("manifest").put("catalogs", catalogs)
        state.getJSONObject("nativeSync").getJSONObject("addons").put("owner", JSONObject().put("records", JSONObject().put(addon.getString("transportUrl"), JSONObject()
            .put("addedAt", 1).put("removedAt", 0).put("valueAt", 1).put("value", addon))).put("order", JSONObject().put("ids", JSONArray())))
        if (secondProvider != null) {
            val records = state.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("owner").getJSONObject("records")
            val alternate = JSONObject(records.getJSONObject(addon.getString("transportUrl")).toString())
            alternate.getJSONObject("value").put("transportUrl", secondProvider)
            records.put(secondProvider, alternate)
        }
        // Hydration does not alter an existing sync carrier in this focused fake.
        val bindings = object : VortxRuntimeBindings by runtime {
            override fun resolve(handle: Long, request: String): String {
                val query = JSONObject(request)
                if (query.getString("kind") != "catalog") return runtime.resolve(handle, request)
                val rows = query.getJSONArray("metas")
                return query.put("metas", JSONArray((0 until rows.length()).map(rows::getJSONObject)
                    .filterNot { it.getString("id") in hidden })).toString()
            }
            override fun dispatch(handle: Long, action: String): String = if (JSONObject(action).getString("type") == "bind_sync_scope") "{\"ok\":true}" else runtime.dispatch(handle, action)
        }
        if (hidden.isNotEmpty()) state.getJSONObject("roster").getJSONObject("profiles")
            .getJSONObject("owner").getJSONObject("parental").put("kids", true)
        configure(state)
        store.value = state.toString()
        return VortxNativeSession.open(fixtureScope, "Owner", bindings, store, transport)
    }

    private fun catalogTitles(vararg ids: String) = JSONArray(ids.map { id ->
        JSONObject().put("type", if (id.startsWith("movie:")) "movie" else "series")
            .put("id", id.substringAfter(':')).put("name", id)
    })

    @Test fun `catalog pages count raw overlaps but stop at a reordered repeat and keep types separate`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { skip -> when (skip) {
                null -> catalogTitles("a", "b")
                "2" -> catalogTitles("b", "c", "movie:a")
                "5" -> catalogTitles("c", "b")
                else -> error("Requested past end")
            } }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            repo.discover().getOrThrow()
            val more = repo.discoverNextPage().getOrThrow()
            assertEquals(listOf("a", "b", "c", "movie:a"), more.items.map { it.name })
            assertTrue(more.filters.hasNextPage)
            val last = repo.discoverNextPage().getOrThrow()
            assertEquals(more.items, last.items)
            assertFalse(last.filters.hasNextPage)
            assertEquals(last.items, repo.discoverNextPage().getOrThrow().items)
            assertEquals(listOf("2", "5"), transport.catalogSkips)
        }
    }

    @Test fun `catalog page failure retries the same raw offset and a hidden page is progress`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { skip -> when (skip) {
                null -> catalogTitles("first")
                "1" -> catalogTitles("hidden", "hidden2")
                "3" -> catalogTitles("last")
                else -> catalogTitles("hidden2")
            } }
        }
        catalogFixture(transport, setOf("hidden", "hidden2")).use { session ->
            val repo = NativeCatalogRepository { session }
            val first = repo.discover().getOrThrow()
            transport.failedCatalog = "popular"
            assertTrue(repo.discoverNextPage().isFailure)
            transport.failedCatalog = ""
            val filtered = repo.discoverNextPage().getOrThrow()
            assertEquals(first.items, filtered.items)
            assertTrue(filtered.filters.hasNextPage)
            assertEquals(listOf("first", "last"), repo.discoverNextPage().getOrThrow().items.map { it.id })
            assertFalse(repo.discoverNextPage().getOrThrow().filters.hasNextPage)
            assertEquals(listOf("1", "1", "3", "4"), transport.catalogSkips)
        }
    }

    @Test fun libraryFileImportCannotAdoptAReplacementSessionOnTheIoHop() = runBlocking {
        open().use { original ->
            open().use { replacement ->
                val active = java.util.concurrent.atomic.AtomicReference(original)
                val entering = CountDownLatch(1)
                val release = CountDownLatch(1)
                val source = NativeCatalogRepository { original }.libraryTransferOwner()
                val expected = source.identity
                val repo = NativeCatalogRepository {
                    entering.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    active.get()
                }
                val item = MetaItem("tt123", MediaType.MOVIE, "Synthetic")
                val pending = async(Dispatchers.Default) { repo.addToLibrary(item, expected) { true } }
                try {
                    assertTrue(entering.await(5, TimeUnit.SECONDS))
                    active.set(replacement)
                } finally {
                    release.countDown()
                }
                assertTrue(pending.await().isFailure)
                assertTrue(repo.libraryPortableItems("fixture", expected).isFailure)
                for (session in listOf(original, replacement)) {
                    assertEquals(0, session.read().state.getJSONObject("libraries")
                        .getJSONObject("owner").getJSONArray("items").length())
                }
            }
        }
    }

    @Test fun libraryFileImportRechecksAccessAfterCandidateDispatchBeforeCheckpoint() = runBlocking {
        val runtime = Runtime()
        val store = Store()
        open(runtime, store).use { session ->
            val repo = NativeCatalogRepository { session }
            val selection = repo.libraryTransferOwner()
            val expected = selection.identity
            val prior = store.value
            val before = runtime.dispatched
            val title = MetaItem("tt123", MediaType.MOVIE, "Synthetic")
            val refused = repo.addToLibrary(title, expected) { runtime.dispatched == before }
            assertTrue(runtime.dispatched > before)
            assertTrue(refused.isFailure)
            assertEquals(prior, store.value)
            assertEquals(0, session.read().state.getJSONObject("libraries")
                .getJSONObject("owner").getJSONArray("items").length())

            val rows = listOf("tt123", "kitsu:1", "tmdb:123").map {
                com.vortx.android.model.LibraryPortability.Item(it, "series", "Synthetic", lastWatched = "")
            }
            val result = com.vortx.android.library.LibraryTransfer.importLibraryItems(repo, null, rows, selection) { true }
            assertTrue(selection.current())
            fun resume(id: String) = JSONObject().put("metaId", "tt123").put("videoId", id)
                .put("offsetMs", 42_000).put("durationMs", 60_000)
            runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
                .put("continueWatching", JSONArray().put(resume("tt123:1:3")).put(resume("tt123:1:2")))
                .put("watchedVideoIdsByTitle", JSONObject().put("tt123", JSONArray(listOf("tt123:1:1", "tt123:1:1"))))
                .put("watchedTitles", JSONObject())
            val beforeExport = runtime.playbackReads
            val exported = repo.libraryPortableItems("fixture", expected).getOrThrow()
            assertEquals(beforeExport + 1, runtime.playbackReads)
            val resumed = exported.single { it.metaId == "tt123" }
            assertEquals("tt123:1:3", resumed.videoId)
            assertEquals(42_000, resumed.timeOffsetMs)
            assertEquals(60_000, resumed.durationMs)
            assertEquals(listOf("tt123:1:1"), resumed.watchedVideoIds)
            assertEquals(setOf("tt123", "tmdb:123"), exported.map { it.metaId }.toSet())
            assertEquals(2, result.applied)
            assertEquals(1, result.skipped)
            assertEquals(2, session.read().state.getJSONObject("libraries")
                .getJSONObject("owner").getJSONArray("items").length())
        }
    }

    @Test fun episodeRemindersUseCurrentSavesWithoutHistoryOrRestrictedProfiles() = runBlocking {
        val transport = Transport()
        val runtime = Runtime()
        catalogFixture(transport, runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            repo.addToLibrary(MetaItem("tt1", MediaType.SERIES, "Synthetic")).getOrThrow()
            repo.addToLibrary(MetaItem("tt2", MediaType.MOVIE, "Example")).getOrThrow()
            val before = runtime.playbackReads
            assertEquals(listOf("tt1"), repo.episodeReminderSeries(session, "owner")?.map { it.id })
            assertTrue(runCatching { repo.episodeReminderSeries(Any(), "owner") }.isFailure)
            assertTrue(runCatching { repo.episodeReminderSeries(session, "guest") }.isFailure)
            assertEquals(before, runtime.playbackReads)
        }
        for (kids in listOf(true, false)) {
            catalogFixture(transport, runtime = runtime) { state ->
                val policy = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("parental")
                if (kids) policy.put("kids", true) else policy.put("maturityCeiling", 12)
            }.use { session ->
                assertNull(NativeCatalogRepository { session }.episodeReminderSeries(session, "owner"))
            }
        }
        assertTrue(transport.catalogVisits.isEmpty())
    }

    @Test fun libraryFilesRejectProfilesWithAMaturityCeilingEvenWithKidsModeOff() = runBlocking {
        val runtime = Runtime()
        val store = Store()
        open(runtime, store).close()
        val state = JSONObject(checkNotNull(store.value))
        state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner")
            .getJSONObject("parental").put("kids", false).put("maturityCeiling", 12)
        store.value = state.toString()
        open(runtime, store).use { session ->
            val repo = NativeCatalogRepository { session }
            val owner = repo.continueWatchingOwner()
            val before = store.value
            assertTrue(runCatching { repo.libraryTransferOwner() }.isFailure)
            assertTrue(repo.libraryPortableItems("fixture", owner).isFailure)
            val title = MetaItem("tt123", MediaType.MOVIE, "Synthetic")
            assertTrue(repo.addToLibrary(title, owner) { true }.isFailure)
            assertEquals(before, store.value)
        }
    }

    @Test fun libraryExportWritesNothingIfOnlyTheNativeRevisionChangesDuringOpen() {
        val runtime = Runtime()
        open(runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val admitted = repo.libraryTransferOwner()
            val reads = runtime.stateReads
            repeat(4) { assertTrue(admitted.current()) }
            assertEquals(reads, runtime.stateReads)
            val output = java.io.ByteArrayOutputStream()
            val write = runCatching {
                com.vortx.android.library.LibraryTransfer.writeExport(byteArrayOf(1), admitted::current) {
                    session.dispatch(listOf(JSONObject().put("type", "reorder_addons")))
                    output
                }
            }
            val after = repo.libraryTransferOwner().identity
            // An ordinary edit must retire an export, even as the playback owner stays the same.
            assertEquals(admitted.identity, after)
            assertFalse(admitted.current())
            assertTrue(write.isFailure)
            assertEquals(0, output.size())
        }
    }

    @Test fun releaseMenuRechecksViewerAndSourceBeforeSaving() = runBlocking {
        val runtime = Runtime()
        val store = Store()
        val transport = Transport().apply { observeRequest = { fail("A release preview cannot fetch resources") } }
        open(runtime, store, transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val expected = repo.continueWatchingOwner()
            val initial = runtime.playbackReads
            val admission = requireNotNull(repo.homeWatchUpdates(expected, HomeWatchOptions()) { mount, profile ->
                mount === session && profile == "owner"
            }.first())
            assertEquals(initial, runtime.playbackReads)
            val title = MetaItem("tt1000001", MediaType.MOVIE, "Synthetic")
            val previous = store.value
            val before = runtime.dispatched
            assertTrue(repo.saveLibraryCard(title, expected) { runtime.dispatched == before }.isFailure)
            assertTrue(runtime.dispatched > before)
            assertEquals(previous, store.value)
            assertTrue(repo.saveLibraryCard(title, expected) { admission.current() }.isSuccess)
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            val guest = store.value
            assertFalse(admission.current())
            assertTrue(repo.saveLibraryCard(title, expected) { true }.isFailure)
            assertTrue(repo.markLibraryCard(title, true, expected) { true }.isFailure)
            assertEquals(guest, store.value)
            assertEquals(0, session.read().state.getJSONObject("libraries").getJSONObject("guest").getJSONArray("items").length())
        }
    }

    @Test fun homeWatchUpdatesReadOnlyTheAdmittedMountAndRejectLateProfileResults() = runBlocking {
        val runtime = Runtime()
        val transport = Transport().apply { observeRequest = { fail("Home history must not load resources") } }
        val movie = JSONObject().put("type", "movie").put("metaId", "one").put("name", "A film")
            .put("updatedAt", 15).put("watched", true).put("durationMs", 100).put("offsetMs", 0)
        runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
            .put("history", JSONArray().put(movie)).put("continueWatching", JSONArray())
        open(runtime, transport = transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val original = repo.continueWatchingOwner()
            val writes = runtime.dispatched
            val options = HomeWatchOptions(recent = true)
            val initialReads = runtime.playbackReads
            assertNull(repo.homeWatchUpdates(original, options) { _, _ -> false }.first())
            assertEquals(initialReads, runtime.playbackReads)
            val caller = Thread.currentThread()
            var admittedOn: Thread? = null
            val split = repo.homeWatchUpdates(original, HomeWatchOptions(split = true)) { mount, profile ->
                admittedOn = Thread.currentThread()
                mount === session && profile == "owner"
            }.first()
            assertNotSame(caller, admittedOn)
            assertTrue(requireNotNull(split).history.recent.isEmpty())
            assertEquals(initialReads, runtime.playbackReads)
            val updates = repo.homeWatchUpdates(original, options) { mount, profile -> mount === session && profile == "owner" }
            val accepted = requireNotNull(updates.first())
            assertEquals(listOf("one"), accepted.history.recent.map { it.id })
            val stateReads = runtime.stateReads
            val before = runtime.playbackReads
            repeat(100) { assertTrue(accepted.current() && split.current()) }
            assertEquals(stateReads, runtime.stateReads)
            assertEquals(before, runtime.playbackReads)
            assertEquals(writes, runtime.dispatched)
            val revoked = repo.homeWatchUpdates(original, options) { _, _ -> runtime.playbackReads == before }
            assertNull(revoked.first())
            assertEquals(writes, runtime.dispatched)
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            assertFalse(accepted.current())
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")))
            assertFalse(accepted.current())
            assertFalse(split.current())
            assertNull(updates.first())
        }
        for (kids in listOf(true, false)) {
            catalogFixture(transport, runtime = runtime) { state ->
                val policy = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("parental")
                if (kids) policy.put("kids", true) else policy.put("maturityCeiling", 12)
            }.use { session ->
                val repo = NativeCatalogRepository { session }
                val before = runtime.playbackReads
                assertNull(repo.homeWatchUpdates(repo.continueWatchingOwner(), HomeWatchOptions(recent = true)) { _, _ -> true }.first())
                assertEquals(before, runtime.playbackReads)
            }
        }
    }

    @Test fun `Search suggests saved titles locally with folded names and the exact admitted profile policy`() = runBlocking {
        val transport = Transport()
        catalogFixture(transport, setOf("private")).use { session ->
            val repo = NativeCatalogRepository { session }
            val names = listOf("Amélie", "AMELIE", "Amelie Street", "Private Amelie")
            names.forEachIndexed { index, name ->
                repo.addToLibrary(MetaItem(if (index == 3) "private" else "item" + index, MediaType.MOVIE, name)).getOrThrow()
            }
            assertTrue(repo.searchSuggestionUpdates("a").first().isEmpty())
            val hints = repo.searchSuggestionUpdates("  AMElie ").first()
            assertEquals(listOf("Amélie", "Amelie Street"), hints.map { it.name })
            assertTrue(repo.searchSuggestionUpdates("private").first().isEmpty())
            assertTrue(transport.catalogVisits.isEmpty())
        }
    }

    @Test fun `Search caps local library hints and retires them after a different mount takes over`() = runBlocking {
        val transport = Transport()
        catalogFixture(transport).use { first ->
            catalogFixture(transport).use { replacement ->
                var active = first
                val changes = MutableStateFlow(0)
                val repo = NativeCatalogRepository(sessionChanges = changes.map { Unit }) { active }
                repeat(13) { index ->
                    repo.addToLibrary(MetaItem("item" + index, MediaType.MOVIE, "Travel " + index)).getOrThrow()
                }
                val values = Channel<List<String>>(Channel.UNLIMITED)
                val watching = launch { repo.searchSuggestionUpdates("travel").collect { rows -> values.send(rows.map { it.name }) } }
                try {
                    assertEquals((0..9).map { "Travel " + it }, withTimeout(3000) { values.receive() })
                    active = replacement
                    changes.value++
                    assertTrue(withTimeout(3000) { values.receive() }.isEmpty())
                    assertTrue(transport.catalogVisits.isEmpty())
                } finally { watching.cancel() }
            }
        }
    }

    @Test fun `Search rejects the wrong viewer before dispatching any catalogue request`() = runBlocking {
        val transport = Transport()
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val result = runCatching {
                repo.searchPagesForDisplay("bird", kotlinx.coroutines.flow.emptyFlow()) { mount, profile ->
                    assertSame(session, mount)
                    assertEquals("owner", profile)
                    false
                }.collect { fail("A retired viewer must not receive the result") }
            }
            assertEquals("Search viewer changed", result.exceptionOrNull()?.message)
            assertTrue(transport.catalogVisits.isEmpty())
        }
    }

    @Test fun `restored Discover genre must still be declared by the refreshed provider`() = runBlocking {
        fun genres(value: String) = JSONArray().put(JSONObject().put("type", "movie").put("id", "browse")
            .put("extra", JSONArray().put(JSONObject().put("name", "genre").put("options", JSONArray(listOf(value))))))
        val saved = catalogFixture(Transport(), catalogs = genres("Drama")).use { session ->
            NativeCatalogRepository { session }.discover().getOrThrow().filters.genres.single().requestJson
        }
        val transport = Transport()
        catalogFixture(transport, catalogs = genres("Comedy")).use { session ->
            val repo = NativeCatalogRepository { session }
            assertTrue(repo.discover(saved).isFailure)
            assertTrue(transport.catalogVisits.isEmpty())
            val current = repo.discover().getOrThrow().filters.genres.single()
            assertEquals("Comedy", current.label)
            assertTrue(repo.discover(current.requestJson).getOrThrow().filters.genres.single().selected)
        }
    }

    @Test fun `required only Search reaches eligible providers without inventing filters or paging`() = runBlocking {
        val file = listOf(".", "..", "../..").map { File(it, "tests/fixtures/catalog-required-search.json") }.first { it.isFile }
        val cases = JSONObject(file.readText())
        val expected = cases.getJSONArray("search").let { ids -> (0 until ids.length()).map(ids::getString) }
        val transport = Transport().apply {
            catalogPage = { skip -> if (skip == null) catalogTitles("movie:bird", "movie:owl") else catalogTitles("movie:hawk") }
        }
        catalogFixture(transport, catalogs = cases.getJSONArray("catalogs")).use { session ->
            val repo = NativeCatalogRepository { session }
            assertTrue(repo.searchUpdates("  ").toList().single().first.isEmpty())
            assertTrue(transport.catalogVisits.isEmpty())
            val requests = Channel<SearchPageAction>(Channel.UNLIMITED)
            val updates = Channel<SearchPageSnapshot>(Channel.UNLIMITED)
            val observing = launch { repo.searchPagesForDisplay(" bird ", requests.receiveAsFlow()).collect { updates.send(it) } }
            suspend fun settled() = withTimeout(3000) {
                var value = updates.receive()
                while (value.loading) value = updates.receive()
                value
            }
            try {
                val result = settled()
                assertEquals(expected.sorted(), transport.catalogVisits.map { it.first }.sorted())
                assertTrue(transport.catalogVisits.all { it.second == null })
                assertEquals(List(expected.size) { "bird" }, transport.catalogQueries)
                assertEquals(cases.getJSONArray("pageable").length(), result.actions.size)
                assertTrue(result.actions.none { it.retry })
                val bounded = result.actions.single { it.title.contains("Bounded") }
                requests.send(bounded)
                assertEquals(result.actions - bounded, settled().actions)
                assertEquals("bounded" to "2", transport.catalogVisits.last())
                assertEquals(expected.size + 1, transport.catalogVisits.size)
                assertEquals("bird", transport.catalogQueries.last())
            } finally { observing.cancel() }
        }
    }

    @Test fun `Search offers individual retries for a transport outage while one shot still fails`() = runBlocking {
        val transport = Transport().apply { catalogPage = { throw java.io.IOException("Transport unavailable") } }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            assertTrue(repo.search("bird").isFailure)
            val result = withTimeout(3000) {
                repo.searchPagesForDisplay("bird", kotlinx.coroutines.flow.emptyFlow()).first { !it.loading }
            }
            assertTrue(result.items.isEmpty())
            assertEquals(2, result.actions.size)
            assertTrue(result.actions.all { it.retry })
        }
    }

    @Test fun `Search keeps retry on a missing source receipt until it returns a ready empty result`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { catalogTitles("first") }
            failedCatalog = "broken"
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val requests = Channel<SearchPageAction>(Channel.UNLIMITED)
            val updates = Channel<SearchPageSnapshot>(Channel.UNLIMITED)
            val observing = launch { repo.searchPagesForDisplay("bird", requests.receiveAsFlow()).collect { updates.send(it) } }
            suspend fun settled() = withTimeout(3000) {
                var value = updates.receive()
                while (value.loading) value = updates.receive()
                value
            }
            try {
                val initial = settled()
                val retry = initial.actions.single { it.retry }
                transport.catalogVisits.clear()
                transport.failedCatalog = ""
                transport.emptyCatalogGroups = true
                requests.send(retry)
                val missing = settled()
                assertEquals(initial.items, missing.items)
                val again = missing.actions.single { it.retry }
                assertNotEquals(retry.generation, again.generation)
                transport.emptyCatalogGroups = false
                transport.catalogPage = { JSONArray() }
                requests.send(again)
                val empty = settled()
                assertEquals(initial.items, empty.items)
                assertEquals(initial.actions.filterNot { it.retry }, empty.actions)
                assertEquals(listOf("broken" to null, "broken" to null), transport.catalogVisits)
                assertEquals(List(4) { "bird" }, transport.catalogQueries)
            } finally { observing.cancel() }
        }
    }

    @Test fun `Search can advance a healthy source and retry an unavailable peer without replaying either page`() = runBlocking {
        val transport = Transport().apply {
            failedCatalog = "broken"
            catalogPage = { skip -> when (skip) {
                null -> catalogTitles("first", "hidden")
                "2" -> catalogTitles("hidden2", "movie:first")
                else -> catalogTitles("movie:first", "first")
            } }
        }
        catalogFixture(transport, setOf("hidden", "hidden2")).use { session ->
            val repo = NativeCatalogRepository { session }
            val requests = Channel<SearchPageAction>(Channel.UNLIMITED)
            val updates = Channel<SearchPageSnapshot>(Channel.UNLIMITED)
            val observing = launch { repo.searchPagesForDisplay(" bird ", requests.receiveAsFlow()).collect { updates.send(it) } }
            suspend fun settled() = withTimeout(3000) {
                var value = updates.receive()
                while (value.loading) value = updates.receive()
                value
            }
            try {
                val initial = settled()
                assertEquals(listOf(false, true), initial.actions.map { it.retry })
                assertEquals(2, initial.actions.map { it.title }.distinct().size)
                assertTrue(initial.actions.none { it.title.contains("fixture.invalid") })
                assertEquals(listOf("first"), initial.items.map { it.id })
                val healthy = initial.actions.first()
                val broken = initial.actions.last()
                transport.catalogVisits.clear()
                transport.failedCatalog = "popular"
                requests.send(healthy)
                val failed = settled()
                assertEquals(initial.items, failed.items)
                assertTrue(failed.actions.first().retry)
                transport.failedCatalog = "broken"
                requests.send(failed.actions.first())
                val more = settled()
                assertEquals(listOf(MediaType.SERIES, MediaType.MOVIE), more.items.map { it.type })
                assertEquals(broken, more.actions.last())
                requests.send(healthy)
                requests.send(more.actions.first())
                assertEquals(listOf(broken), settled().actions)
                transport.failedCatalog = ""
                requests.send(broken)
                assertTrue(settled().actions.isEmpty())
                assertEquals(listOf("popular" to "2", "popular" to "2", "popular" to "4", "broken" to null), transport.catalogVisits)
                assertEquals(List(6) { "bird" }, transport.catalogQueries)
            } finally { observing.cancel() }
        }
    }

    @Test fun `Search ignores a stale source action when an identical query replaces its session`() = runBlocking {
        val transport = Transport().apply { catalogPage = { catalogTitles("first") } }
        catalogFixture(transport).use { original ->
            catalogFixture(transport).use { replacement ->
                var current = original
                val repo = NativeCatalogRepository { current }
                val requests = Channel<SearchPageAction>(Channel.UNLIMITED)
                val updates = Channel<SearchPageSnapshot>(Channel.UNLIMITED)
                val observing = async {
                    runCatching {
                        repo.searchPagesForDisplay("bird", requests.receiveAsFlow()).collect { updates.send(it) }
                    }
                }
                try {
                    val old = withTimeout(3000) {
                        var value = updates.receive()
                        while (value.loading) {
                            value = updates.receive()
                        }
                        value.actions.single()
                    }
                    current = replacement
                    repo.search("bird").getOrThrow()
                    requests.send(old)
                    assertTrue(withTimeout(3000) { observing.await() }.isFailure)
                    assertTrue(transport.catalogSkips.isEmpty())
                } finally { observing.cancel() }
            }
        }
    }

    @Test fun `a Home page hidden by profile policy leaves a manual continuation after existing cards`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { skip -> when (skip) {
                null -> catalogTitles("first")
                "1" -> catalogTitles("hidden", "hidden2")
                else -> catalogTitles("later")
            } }
        }
        catalogFixture(transport, setOf("hidden", "hidden2")).use { session ->
            val repo = NativeCatalogRepository { session }
            val first = repo.home().getOrThrow().single { it.title == "popular" }
            repo.loadHomeRowNextPage(first).getOrThrow()
            val hidden = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.id == first.id }
            assertEquals(first.items, hidden.items)
            assertEquals(CatalogPagePrompt.CONTINUE, hidden.pagePrompt)
            repo.loadHomeRowNextPage(hidden).getOrThrow()
            val later = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.id == first.id }
            assertEquals(listOf("first", "later"), later.items.map { it.id })
            assertNull(later.pagePrompt)
            assertEquals(listOf("1", "3"), transport.catalogSkips)
        }
    }

    @Test fun `Home retries only its failed first source and keeps the working peer generation`() = runBlocking {
        val transport = Transport().apply {
            failedCatalog = "broken"
            catalogPage = { catalogTitles("first") }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val rows = repo.home().getOrThrow()
            val good = rows.single { it.title == "popular" }
            val failed = rows.single { it.title == "broken" }
            assertTrue(failed.items.isEmpty() && failed.hasNextPage)
            assertEquals(CatalogPagePrompt.RETRY, failed.pagePrompt)
            transport.failedCatalog = ""
            transport.catalogVisits.clear()
            repo.loadHomeRowNextPage(failed).getOrThrow()
            val after = withTimeout(3000) { repo.homeUpdates().first() }.rows
            assertEquals(good, after.single { it.id == good.id })
            assertEquals("first", after.single { it.id == failed.id }.items.single().id)
            repo.loadHomeRowNextPage(failed).getOrThrow()
            assertEquals(listOf("broken" to null), transport.catalogVisits)
        }
    }

    @Test fun `Home retry keeps raw skip and cards but refuses a duplicate end event from before the error`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { skip -> if (skip == null) catalogTitles("first", "first") else catalogTitles("second") }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val good = repo.home().getOrThrow().single { it.title == "popular" }
            transport.failedCatalog = "popular"
            assertTrue(repo.loadHomeRowNextPage(good).isFailure)
            val failed = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.id == good.id }
            assertNotEquals(good.pageGeneration, failed.pageGeneration)
            assertEquals(CatalogPagePrompt.RETRY, failed.pagePrompt)
            assertEquals(good.items, failed.items)
            transport.failedCatalog = ""
            repo.loadHomeRowNextPage(good).getOrThrow()
            assertEquals(listOf("2"), transport.catalogSkips)
            repo.loadHomeRowNextPage(failed).getOrThrow()
            assertEquals(listOf("2", "2"), transport.catalogSkips)
            val recovered = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.id == good.id }
            assertEquals(listOf("first", "second"), recovered.items.map { it.id })
            assertNull(recovered.pagePrompt)
        }
    }

    @Test fun `catalog home stale and duplicate end events never advance a replacement row`() = runBlocking {
        val transport = Transport().apply {
            failedCatalog = "broken"
            catalogPage = { skip ->
                if (skip != null) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
                catalogTitles("a", "b", "a")
            }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val old = repo.home().getOrThrow().single { it.title == "popular" }
            val current = repo.home().getOrThrow().single { it.title == "popular" }
            assertEquals(listOf("a", "b"), current.items.map { it.id })
            val held = async(Dispatchers.Default) { repo.loadHomeRowNextPage(current) }
            try {
                assertTrue(transport.entered.await(5, TimeUnit.SECONDS))
                withTimeout(2000) { repo.loadHomeRowNextPage(current) }
            } finally { transport.release.countDown() }
            held.await().getOrThrow()
            repo.loadHomeRowNextPage(current)
            assertEquals(listOf("3"), transport.catalogSkips)
            repo.home().getOrThrow()
            repo.loadHomeRowNextPage(old)
            assertEquals(listOf("3"), transport.catalogSkips)
        }
    }

    @Test fun `Live and additional Home collectors share the current owner page cursor`() = runBlocking {
        val transport = Transport().apply {
            failedCatalog = "broken"
            catalogPage = { skip -> if (skip == null) catalogTitles("first") else catalogTitles("second") }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val original = repo.home().getOrThrow().single { it.title == "popular" }
            repo.ensureLiveCatalogsLoaded().getOrThrow()
            val browse = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.title == "popular" }
            val home = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.title == "popular" }
            repo.loadHomeRowNextPage(original).getOrThrow()
            assertEquals(listOf("1"), transport.catalogSkips)
            assertEquals(original.pageGeneration, browse.pageGeneration)
            assertEquals(browse.pageGeneration, home.pageGeneration)
            val later = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.title == "popular" }
            assertEquals(listOf("first", "second"), later.items.map { it.id })
            assertNotEquals(original.pageGeneration, later.pageGeneration)
        }
    }

    @Test fun `same owner after a native session reopens loads a new Home generation`() = runBlocking {
        val transport = Transport().apply {
            failedCatalog = "broken"
            catalogPage = { catalogTitles("same") }
        }
        catalogFixture(transport).use { first ->
            catalogFixture(transport).use { second ->
                var current = first
                val repo = NativeCatalogRepository { current }
                val before = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.title == "popular" }
                current = second
                val after = withTimeout(3000) { repo.homeUpdates().first() }.rows.single { it.title == "popular" }
                assertNotEquals(before.pageGeneration, after.pageGeneration)
                repo.loadHomeRowNextPage(before).getOrThrow()
                assertTrue(transport.catalogSkips.isEmpty())
            }
        }
    }

    @Test fun `catalog selection and session changes retire pending continuations`() = runBlocking {
        val transport = Transport().apply {
            catalogPage = { skip ->
                if (skip != null) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
                catalogTitles("a", "movie:a")
            }
        }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val first = repo.discover().getOrThrow()
            assertEquals(2, first.items.size)
            val pending = async(Dispatchers.Default) { runCatching { repo.discoverNextPage().getOrThrow() } }
            try {
                assertTrue(transport.entered.await(5, TimeUnit.SECONDS))
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), session.read().owner)
            } finally { transport.release.countDown() }
            assertTrue(pending.await().isFailure)
            assertTrue(repo.discoverNextPage().isFailure)
            assertEquals(listOf("2"), transport.catalogSkips)
        }
    }

    @Test fun `a new selection and a reopened session reject the original page generation`() = runBlocking {
        val transport = Transport()
        catalogFixture(transport).use { first ->
            catalogFixture(transport).use { second ->
                var active = first
                val repo = NativeCatalogRepository { active }
                val original = repo.discover().getOrThrow()
                val replacement = repo.discover().getOrThrow()
                assertTrue(repo.discoverNextPage(requireNotNull(original.filters.pageGeneration)).isFailure)
                active = second
                assertTrue(repo.discoverNextPage(requireNotNull(replacement.filters.pageGeneration)).isFailure)
                assertTrue(transport.catalogSkips.isEmpty())
            }
        }
    }

    @Test fun onDemandCannotReadOrReplaceHistoryOfAnUnrelatedSavedTitleWithTheSameId() = runBlocking {
        val selected = "https://selected.invalid/private/manifest.json"
        val transport = Transport()
        val id = "local-film"
        transport.fixture.put("meta", JSONObject().put("meta", JSONObject().put("type", "movie").put("id", id)
            .put("name", "Playlist title")))
        transport.fixture.put("stream", JSONObject().put("streams", JSONArray().put(
            JSONObject().put("url", "https://media.invalid/film.mp4"))))
        catalogFixture(transport, secondProvider = selected).use { session ->
            val repo = NativeCatalogRepository { session }
            repo.addToLibrary(MetaItem(id, MediaType.MOVIE, "Other title")).getOrThrow()
            val original = repo.streams(MediaType.MOVIE, id, null).getOrThrow().first().streams.first()
            val context = requireNotNull(repo.resolve(original).getOrThrow().playbackContext)
            val owner = repo.continueWatchingOwner()
            val token = repo.beginPlaybackSession(context, owner).getOrThrow()
            repo.reportProgress(token, 4321, 24000).getOrThrow()
            val station = com.vortx.android.iptv.LiveGuideChannel(id, "movie", "Playlist title", null, selected)
            val scoped = com.vortx.android.iptv.LiveStationSelection(owner, station, onDemand = true) { true }
            val detail = repo.liveMeta(MediaType.MOVIE, id, scoped).getOrThrow()
            assertNull(detail.libraryItem)
            assertTrue(detail.watchedVideoIds.isEmpty())
            val source = repo.liveStationStreams(MediaType.MOVIE, id, scoped).toList().last().groups.single().streams.single()
            val video = repo.resolve(source).getOrThrow()
            assertNull(video.playbackContext)
            assertEquals(0L, video.startPositionMs)
            val other = repo.beginPlaybackSession(video.playbackContext, owner).getOrThrow()
            repo.reportProgress(other, 9999, 24000).getOrThrow()
            assertEquals(4321, session.read().state.getInt("fixtureProgress"))
            assertEquals("Other title", repo.library().getOrThrow().items.single().name)
            assertTrue(repo.meta(MediaType.MOVIE, id).getOrThrow().libraryItem?.savedToLibrary == true)
        }
    }

    @Test fun onDemandHonoursProviderWideCatalogueDenialsBeforeDisplay() = runBlocking {
        val transport = Transport()
        transport.fixture.put("catalog", JSONObject().put("metas", catalogTitles("series"))
            .put("rights", JSONObject().put("playbackAllowed", false)))
        catalogFixture(transport).use { session ->
            val rows = NativeCatalogRepository { session }.home().getOrThrow()
            val card = rows.single { it.title == "popular" }.items.single()
            assertTrue(card.groupPreview?.sensitive == true)
        }
    }

    @Test fun onDemandEpisodesUseOnlyTheSelectedInstallationAndFreshTypedMetadata() = runBlocking {
        val selected = "https://selected.invalid/private/manifest.json"
        val transport = Transport()
        val requests = java.util.Collections.synchronizedList(mutableListOf<Pair<String, String>>())
        transport.observeRequest = { input ->
            val addons = input.getJSONArray("addons")
            for (i in 0 until addons.length()) requests += input.getJSONObject("request").getString("id") to
                addons.getJSONObject(i).getString("transportUrl")
        }
        transport.fixture.put("stream", JSONObject().put("streams", JSONArray()
            .put(JSONObject().put("url", "https://media.invalid/watch.mp4"))
            .put(JSONObject().put("url", "https://media.invalid/live.m3u8").put("isLive", true))))
        catalogFixture(transport, secondProvider = selected).use { session ->
            val repo = NativeCatalogRepository { session }
            val channel = com.vortx.android.iptv.LiveGuideChannel("tt-fixture", "series", "Fixture Series", null, selected)
            val choice = com.vortx.android.iptv.LiveStationSelection(repo.continueWatchingOwner(), channel, onDemand = true) { true }
            val detail = repo.liveMeta(MediaType.SERIES, channel.id, choice).getOrThrow()
            val episode = detail.videos.single()
            fun sources() = repo.liveStationStreams(MediaType.SERIES, channel.id, choice, episode)
            val result = sources().toList().last()
            assertEquals(listOf(selected), result.groups.map { it.base }.distinct())
            assertTrue(result.groups.flatMap { it.streams }.any { it.url == "https://media.invalid/watch.mp4" })
            assertTrue(result.groups.flatMap { it.streams }.none { it.liveEvidence || it.url?.contains("live.m3u8") == true })
            assertTrue(requests.all { it.second == selected })
            assertEquals(setOf(channel.id, episode.id), requests.map { it.first }.toSet())
            val metadata = transport.fixture.getJSONObject("meta").getJSONObject("meta")
            val envelope = transport.fixture.getJSONObject("stream")
            val stream = envelope.getJSONArray("streams").getJSONObject(0)
            val episodeRow = metadata.getJSONArray("videos").getJSONObject(0)
            for (denied in listOf(envelope, stream, episodeRow, episodeRow.getJSONArray("streams").getJSONObject(0),
                metadata, transport.fixture.getJSONObject("meta"))) {
                denied.put("rights", JSONObject().put("playbackAllowed", false))
                val result = runCatching { sources().toList().flatMap { it.groups }.flatMap { it.streams } }
                assertTrue("Provider denial leaked", result.getOrNull().orEmpty().none {
                    it.url == "https://media.invalid/watch.mp4" || it.url == "https://media.example/embedded.m3u8"
                })
                denied.remove("rights")
            }
            metadata.getJSONArray("videos").getJSONObject(0).put("episode", 5)
            assertTrue(runCatching { sources().toList() }.isFailure)
            metadata.put("isLive", true)
            assertTrue(repo.liveMeta(MediaType.SERIES, channel.id, choice).isFailure)
            metadata.remove("isLive")
            metadata.put("type", "event")
            assertTrue(repo.liveMeta(MediaType.SERIES, channel.id, choice).isFailure)
            assertTrue(requests.all { it.second == selected })
        }
    }

    @Test fun overlappingStationsConstrainTheRealMetadataAndSourceRequests() = runBlocking {
        val selected = "https://second.invalid/configured/manifest.json"
        val transport = Transport()
        val requests = java.util.Collections.synchronizedList(mutableListOf<Pair<String, String>>())
        val recordRequest: (JSONObject) -> Unit = { call ->
            val addons = call.getJSONArray("addons")
            for (i in 0 until addons.length()) requests += call.getJSONObject("request").getString("resource") to
                addons.getJSONObject(i).getString("transportUrl")
        }
        transport.observeRequest = recordRequest
        transport.fixture.put("meta", JSONObject().put("meta", JSONObject().put("id", "same").put("type", "tv").put("name", "Second")))
        transport.fixture.put("stream", JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://media.invalid/live.m3u8"))))
        catalogFixture(transport, secondProvider = selected).use { session ->
            val repo = NativeCatalogRepository { session }
            val channel = com.vortx.android.iptv.LiveGuideChannel("same", "tv", "Second", null, selected, legacyAllowed = false)
            var listed = true
            val choice = com.vortx.android.iptv.LiveStationSelection(repo.continueWatchingOwner(), channel) { listed }
            assertEquals("Second", repo.liveMeta(MediaType.TV, "same", choice).getOrThrow().name)
            val last = repo.liveStationStreams(MediaType.TV, "same", choice).toList().last()
            assertEquals(listOf(selected), last.groups.map { it.base }.distinct())
            assertEquals(setOf("meta", "stream"), requests.map { it.first }.toSet())
            assertTrue(requests.all { it.second == selected })
            listed = false
            requests.clear()
            assertTrue(repo.liveMeta(MediaType.TV, "same", choice).isFailure)
            assertTrue(runCatching { repo.liveStationStreams(MediaType.TV, "same", choice).toList() }.isFailure)
            assertTrue(requests.isEmpty())
            // An unscoped lookup can finish on the first usable response. Let both fake
            // providers record their requests before either can win that race.
            val bothStarted = CountDownLatch(2)
            transport.observeRequest = { call ->
                recordRequest(call)
                repeat(call.getJSONArray("addons").length()) { bothStarted.countDown() }
                check(bothStarted.await(5, TimeUnit.SECONDS)) { "Expected both unscoped providers" }
            }
            repo.meta(MediaType.TV, "same").getOrThrow()
            assertEquals(setOf("meta" to "https://fixture.invalid/manifest.json", "meta" to selected),
                synchronized(requests) { requests.toSet() })
        }
    }

    @Test fun aCachedDetailCannotAdmitALiveOrPrivateTrailer() = runBlocking {
        val transport = Transport()
        val item = MetaItem("tt1234567", MediaType.SERIES, "Selected title")
        val raw = transport.fixture.getJSONObject("meta").getJSONObject("meta").put("id", item.id)
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val owner = repo.continueWatchingOwner()
            val token = checkNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
            for (flag in listOf("isLive", "hasScheduledVideos", "private")) {
                raw.put(flag, true)
                repo.meta(item.type, item.id).getOrThrow()
                assertNotNull(repo.peekMeta(item.type, item.id))
                assertNull(flag, repo.cardTrailerMetadata(item, owner, token))
                raw.remove(flag)
            }
        }
    }

    @Test fun selectingARelatedTrailerPreservesTheVisibleDetailAndItsOwnerTicket() = runBlocking {
        val transport = Transport()
        val item = MetaItem("tt1234567", MediaType.SERIES, "Selected title")
        transport.fixture.getJSONObject("meta").getJSONObject("meta").put("id", item.id)
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val owner = repo.continueWatchingOwner()
            val token = checkNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
            val screen = session.read().owner
            var ticket: java.util.UUID? = null
            val visible = NativeProviderLeg(VortxResourceRequest(VortxResourceRequest.Resource.META, "series", "tt7654321"),
                VortxResourceAddon("fixture", "https://fixture.invalid/manifest.json", "{}"))
            session.loadProviders("meta", screen, listOf(visible)) { _, proof -> ticket = proof }
            assertTrue(session.retainsMetaTicket(screen, checkNotNull(ticket)))
            val requests = mutableListOf<Pair<String, String>>()
            transport.observeRequest = { call ->
                val request = call.getJSONObject("request")
                requests += request.getString("resource") to request.getString("id")
            }
            assertNull(repo.cardTrailerMetadata(item, owner.copy(revision = owner.revision + 1), token))
            assertTrue(requests.isEmpty())
            assertEquals(item.id, repo.cardTrailerMetadata(item, owner, token)?.id)
            assertEquals(listOf("meta" to item.id), requests)
            transport.fixture.getJSONObject("meta").getJSONObject("meta").put("isLive", true)
            assertNull(repo.cardTrailerMetadata(item, owner, token))
            assertTrue(session.retainsMetaTicket(screen, checkNotNull(ticket)))
        }
    }

    @Test fun seriesOpeningElidesOnlyTheDuplicatePublicDescription() = runBlocking {
        suspend fun checkOpening(case: String, expectedMeta: Int) {
            val transport = Transport()
            val title = "tt1234567"
            val episode = "$title:1:2"
            val raw = transport.fixture.getJSONObject("meta").getJSONObject("meta").put("id", title)
            val row = raw.getJSONArray("videos").getJSONObject(0).put("id", episode)
            if (case != "embedded") row.remove("streams")
            if (case == "live") raw.put("isLive", true)
            if (case == "draft") row.put("isDraft", true)
            val calls = java.util.Collections.synchronizedList(mutableListOf<String>())
            transport.observeRequest = {
                val request = it.getJSONObject("request")
                calls += request.getString("resource") + "/" + request.getString("id")
            }
            val url = if (case == "configured") "https://fixture.invalid/manifest.json"
                else "https://v3-cinemeta.strem.io/manifest.json"
            val clock = kotlin.time.TestTimeSource()
            val opening = NativeCatalogRepository.SeriesOpening(clock)
            catalogFixture(transport, manifestUrl = url).use { session ->
                val repo = NativeCatalogRepository { session }
                val detail = repo.liveMeta(MediaType.SERIES, title, null, opening).getOrThrow()
                assertEquals(listOf("meta/$title"), calls.toList())
                if (case == "expired") clock += kotlin.time.Duration.parse("1s")
                if (case == "replaced") repo.meta(MediaType.SERIES, title).getOrThrow()
                if (case == "foreground") {
                    repo.streamUpdates(MediaType.SERIES, title, episode, forceRefresh = true).toList()
                    calls.clear()
                }
                if (case == "owner") {
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "owner")))
                }
                if (case == "epoch") com.vortx.android.player.PlaybackOwnerEpoch.invalidate()
                val shown = if (case == "copy") detail.copy() else detail
                val target = if (case == "mismatch") "$title:1:3" else episode
                val profile = if (case == "profile") "guest" else "owner"
                val updates = repo.initialSeriesStreams(shown, target, profile, opening,
                    forceRefresh = case == "refresh").toList()
                assertEquals(case, expectedMeta, calls.count { it == "meta/$title" })
                assertEquals(case, 1, calls.count { it == "stream/$target" })
                assertTrue(case, updates.last().terminal)
                assertTrue(case, updates.last().groups.isNotEmpty())
                assertTrue(case, updates.none { it.selectionReady && it.groups.isEmpty() })
                if (case == "regular") {
                    repo.initialSeriesStreams(detail, episode, "owner", opening).toList()
                    assertEquals(2, calls.count { it == "meta/$title" })
                    assertEquals(2, calls.count { it == "stream/$episode" })
                    repo.streamUpdates(MediaType.SERIES, title, episode, forceRefresh = true).toList()
                    assertEquals(3, calls.count { it == "meta/$title" })
                    assertEquals(3, calls.count { it == "stream/$episode" })
                }
            }
        }
        checkOpening("regular", 1)
        for (case in listOf("copy", "expired", "embedded", "live", "draft", "configured", "refresh",
                "profile", "epoch", "mismatch", "owner")) checkOpening(case, 2)
        checkOpening("foreground", 1)
        checkOpening("replaced", 3)
    }

    @Test fun seriesOpeningKeepsStreamOnlyPeerAndRequiresFreshMetadataForOtherParticipants() = runBlocking {
        val account = "00000000-0000-0000-0000-000000000001"
        val viewer = VortxAccountScope("account.$account", "owner")
        val cinema = "https://v3-cinemeta.strem.io/manifest.json"
        val peer = "https://streams.invalid/manifest.json"
        val title = "tt1234567"
        val episode = "$title:1:2"
        for (case in listOf("mixed", "competing", "profile edit", "addon edit", "pool", "indexer")) {
            val transport = Transport()
            val raw = transport.fixture.getJSONObject("meta").getJSONObject("meta").put("id", title)
            raw.getJSONArray("videos").getJSONObject(0).put("id", episode).remove("streams")
            val calls = java.util.concurrent.CopyOnWriteArrayList<Pair<String, String>>()
            transport.observeRequest = { input ->
                val request = input.getJSONObject("request")
                calls += input.getJSONArray("addons").getJSONObject(0).getString("transportUrl") to
                    request.getString("resource") + "/" + request.getString("id")
            }
            // Unsupported resource legs yield no groups. The competing metadata peer
            // also returns nothing, so Cinemeta wins the detail race deterministically.
            transport.suppliesResource = { input ->
                val resource = input.getJSONObject("request").getString("resource")
                val url = input.getJSONArray("addons").getJSONObject(0).getString("transportUrl")
                url == cinema && resource == "meta" || url == peer && resource == "stream"
            }
            catalogFixture(transport, secondProvider = peer, manifestUrl = cinema, fixtureScope = viewer,
                configure = { state ->
                    val records = state.getJSONObject("nativeSync").getJSONObject("addons")
                        .getJSONObject("owner").getJSONObject("records")
                    fun manifest(url: String) = records.getJSONObject(url).getJSONObject("value").getJSONObject("manifest")
                    manifest(cinema).put("id", "com.linvo.cinemeta").put("resources", JSONArray(listOf("catalog", "meta")))
                    val resources = JSONArray().put(JSONObject().put("name", "stream").put("types", JSONArray(listOf("series"))))
                    if (case == "competing") resources.put("meta")
                    manifest(peer).put("id", "fixture.streams").put("catalogs", JSONArray()).put("resources", resources)
                    if (case == "profile edit") state.put("websiteProfileEditPending",
                        NativeWebsiteProfileEdits.retain(viewer, JSONObject().put("events", JSONArray()),
                            JSONObject().put("eventId", "awaiting-review").put("roster",
                                JSONArray().put(JSONObject().put("id", "owner").put("name", "Pending")))))
                    if (case == "addon edit") state.put("websiteAddonEditPending",
                        NativeWebsiteAddonEdits.retain(viewer, NativeWebsiteAddonEdits.emptyPending(),
                            WebsiteAddonFixtures.event().put("scope", viewer.accountID)))
                }).use { session ->
                val queries = java.util.concurrent.CopyOnWriteArrayList<String>()
                var lease: SourceIndexAuthorization? = null
                val pool = if (case != "pool") null else NativeSourceIndexSource(this@runBlocking,
                    captureAuthorization = { original, owner ->
                        SourceIndexLifecycle.issue({ original === session && original.acceptsSourceOwner(owner) },
                            { null }).also { lease = it }
                    }, fetch = { id, _ -> queries.add(id); emptyList() }, contribute = { _, _, _ -> })
                val installed = NzbIndexerStore.Scope(DebridOwnerToken(DebridOwnerScope.Account(account), 1), "owner")
                val document = NzbIndexerStore.Document(1L, listOf(NzbIndexerConfig("one", "One", "https://one.invalid/api")))
                val indexer = if (case != "indexer") null else NzbSourceAggregator(
                    captureScope = { installed }, readScope = { NzbIndexerStore.Read.Ready(document) },
                    keyFor = { _, _, _ -> "fixture" }, scopeCurrent = { it == installed },
                    searchReleases = { _, _, query, _ ->
                        queries.add("${query.seriesImdbId}:${query.season}:${query.episode}")
                        NzbSearchReport(Result.success(emptyList()))
                    })
                try {
                    val repo = NativeCatalogRepository(nzbSourceAggregator = indexer, sourceIndexSource = pool) { session }
                    val opening = NativeCatalogRepository.SeriesOpening(kotlin.time.TestTimeSource())
                    val detail = repo.liveMeta(MediaType.SERIES, title, null, opening).getOrThrow()
                    assertEquals(case, 1, calls.count { it == (cinema to "meta/$title") })
                    assertTrue(case, calls.none { it.second.startsWith("stream/") } && queries.isEmpty())
                    val updates = repo.initialSeriesStreams(detail, episode, "owner", opening).toList()
                    assertEquals(case, if (case == "mixed") 1 else 2, calls.count { it == (cinema to "meta/$title") })
                    assertEquals(case, 1, calls.count { it == (peer to "stream/$episode") })
                    assertTrue(case, updates.last().terminal && updates.last().groups.any { it.base == peer && it.streams.isNotEmpty() })
                    assertTrue(case, updates.none { it.selectionReady && it.groups.isEmpty() })
                    assertEquals(case, if (pool != null || indexer != null) listOf(episode) else emptyList<String>(), queries.toList())
                } finally { lease?.close() }
            }
        }
    }

    @Test fun metadataUsesFreshSavedAndPlaybackStateFromTheReturningOwner() = runBlocking {
        val runtime = Runtime()
        val transport = Transport()
        catalogFixture(transport, runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val id = "tt-fixture"
            val episode = "$id:1:2"
            transport.observeRequest = {
                val handle = runtime.values.keys.single()
                val state = JSONObject(runtime.values.getValue(handle))
                state.getJSONObject("libraries").getJSONObject("owner").getJSONArray("items")
                    .put(JSONObject().put("kind", "standard").put("type", "series").put("id", id).put("name", "Saved"))
                runtime.values[handle] = state.toString()
                runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
                    .put("continueWatching", JSONArray().put(JSONObject().put("metaId", id).put("videoId", episode)
                        .put("offsetMs", 42_000).put("durationMs", 60_000)))
                    .put("watchedVideoIdsByTitle", JSONObject().put(id, JSONArray(listOf("$id:1:1"))))
                    .put("watchedTitles", JSONObject())
            }
            val before = runtime.stateReads
            val detail = repo.meta(MediaType.SERIES, id).getOrThrow()
            val saved = checkNotNull(detail.libraryItem)
            assertTrue(saved.savedToLibrary)
            assertEquals(episode, saved.videoId)
            assertEquals(42_000L, saved.timeOffsetMs)
            assertEquals(setOf("$id:1:1"), detail.watchedVideoIds)
            assertEquals("One opening read and one current presentation after the fetch", 2, runtime.stateReads - before)
        }
    }

    @Test fun metadataCannotPublishWhenTheActiveProfileChangesDuringFetch() = runBlocking {
        val runtime = Runtime()
        val transport = Transport()
        catalogFixture(transport, runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            transport.observeRequest = {
                val handle = runtime.values.keys.single()
                runtime.values[handle] = JSONObject(runtime.values.getValue(handle)).put("activeProfileId", "guest").toString()
            }
            assertTrue(repo.meta(MediaType.SERIES, "tt-fixture").isFailure)
            assertEquals(0, runtime.playbackReads)
            assertNull(repo.peekMeta(MediaType.SERIES, "tt-fixture"))
        }
    }

    @Test fun providerReceiptsDoNotRebuildTheAccountForEveryLeg() = runBlocking {
        val runtime = Runtime()
        open(runtime).use { session ->
            val owner = session.read().owner
            val stream = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "series", "tt-fixture:1:2")
            suspend fun readCount(size: Int): Int {
                val legs = List(size) { index ->
                    NativeProviderLeg(stream, VortxResourceAddon("p$index", "https://p$index.invalid/manifest.json", "{}"))
                }
                val before = runtime.stateReads
                var reports = 0
                session.loadProviders("streams", owner, legs) { update, ticket ->
                    session.publishIfLatestReceipt("streams", owner, update.pages, ticket) {
                        assertEquals(++reports, update.pages.size)
                        true
                    }
                }
                assertEquals(size, reports)
                return runtime.stateReads - before
            }
            val single = readCount(1)
            val many = readCount(22)
            assertEquals("Full account reads for 1 vs 22 providers", single, many)
            assertEquals("The batch already owns an admitted profile", 0, single)
        }
    }

    @Test fun directPicksCheckOwnershipWithoutRepeatingFullAccountReads() = runBlocking {
        val runtime = Runtime()
        catalogFixture(Transport(), runtime = runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val initial = runtime.stateReads
            val selected = repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow()
                .flatMap { it.streams }.first { it.url != null }
            val episode = Episode("tt-fixture:1:2", "Episode", 1, 2)
            val before = runtime.stateReads
            val manual = repo.resolveExplicitPick(selected, episode).getOrThrow()
            val middle = runtime.stateReads
            val auto = repo.resolve(selected, episode).getOrThrow()
            assertEquals(manual.url, auto.url)
            assertEquals("Manual play snapshots", 0, middle - before)
            assertEquals("Automatic play snapshots", 0, runtime.stateReads - middle)
            assertEquals("One admitted source context", 1, before - initial)
        }
    }

    @Test fun `repository reads native resource fixtures and durable library without legacy engine`() = runBlocking {
        val transport = Transport().also { it.failedCatalog = "broken" }
        catalogFixture(transport).use { session ->
            val repo = NativeCatalogRepository { session }
            val stats = WatchStatsModel(repo)
            stats.load(); assertNull(stats.state.value.error)
            assertEquals("Fixture Series", repo.home().getOrThrow().single { it.title == "popular" }.items.single().name)
            val homeRow = repo.home().getOrThrow().single { it.title == "popular" }
            assertTrue(homeRow.hasNextPage)
            repo.loadHomeRowNextPage(homeRow).getOrThrow()
            repo.loadHomeRowNextPage(homeRow).getOrThrow()
            assertEquals(listOf("1"), transport.catalogSkips.toList())
            assertEquals(1, repo.discover().getOrThrow().items.size)
            val next = repo.discoverNextPage().getOrThrow()
            assertEquals(1, next.items.size); assertFalse(next.filters.hasNextPage)
            assertEquals(1, repo.search("fixture").getOrThrow().size)
            assertEquals("Fixture Series", repo.meta(MediaType.SERIES, "tt-fixture").getOrThrow().name)
            assertTrue(repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow().isNotEmpty())
            transport.emptyStreams = true
            assertTrue(repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow().any { it.streams.isNotEmpty() })
            transport.emptyStreams = false; transport.failedStreams = true
            assertTrue(repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow().any { it.streams.isNotEmpty() })
            assertEquals(1, JSONArray(repo.subtitles(MediaType.SERIES, "tt-fixture:1:2").getOrThrow()).length())
            repo.addToLibrary(MetaItem("saved", MediaType.MOVIE, "Saved title")).getOrThrow()
            assertEquals("Saved title", repo.library().getOrThrow().items.single().name)
            assertTrue(repo.signIn("unused", "never-forwarded").isFailure)
            val direct = repo.resolveDirectLink("https://fixture.invalid/movie", "Fixture").getOrThrow()
            assertEquals("https://fixture.invalid/movie", direct.url); assertNull(direct.playbackContext)
            assertTrue(repo.resolveDirectLink("file:///private/file", "Invalid").isFailure)
            val selected = repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow()
                .flatMap { it.streams }.first { it.url != null }
            val playable = repo.resolve(selected, Episode("tt-fixture:1:2", "Episode", 1, 2)).getOrThrow()
            assertEquals("tt-fixture:1:2", playable.playbackContext!!.videoId)
            assertEquals("tt-fixture", playable.playbackContext!!.contentId)
            assertTrue(repo.resolve(selected, Episode("other", "Wrong", 1, 3)).isFailure)
            val token = repo.beginPlaybackSession(playable.playbackContext, repo.continueWatchingOwner()).getOrThrow()
            repo.reportProgress(token, 4321, 12345).getOrThrow()
            assertEquals(4321, session.read().state.getInt("fixtureProgress"))
            assertEquals(4321L, repo.resolve(selected).getOrThrow().startPositionMs)
            val beforeSync = session.read()
            session.dispatch(listOf(JSONObject().put("type", "merge_native_sync").put("document", beforeSync.state.getJSONObject("nativeSync"))),
                beforeSync.owner, beforeSync.state.getJSONObject("hostProfilePreferences"), notifyMutation = false)
            assertEquals(beforeSync.owner, session.read().owner)
            repo.reportProgress(token, 5000, 12345).getOrThrow()
            assertEquals(5000L, repo.resolve(selected).getOrThrow().startPositionMs)
            val resolveEntered = CountDownLatch(1); val resolveRelease = CountDownLatch(1); var disposed = false
            val slowResolver = NativeCatalogRepository(NativePlaybackResolver { source, _ ->
                resolveEntered.countDown(); check(resolveRelease.await(10, TimeUnit.SECONDS))
                Playable(source.url!!, "Slow", playbackLease = AutoCloseable { disposed = true })
            }) { session }
            val staleSource = slowResolver.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow().flatMap { it.streams }.first { it.url != null }
            val resolving = async(Dispatchers.Default) { slowResolver.resolve(staleSource) }
            assertTrue(resolveEntered.await(5, TimeUnit.SECONDS))
            slowResolver.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow()
            resolveRelease.countDown(); assertTrue(resolving.await().isFailure); assertTrue(disposed)
            val pending = async(Dispatchers.Default) { repo.search("slow") }
            assertTrue(transport.entered.await(5, TimeUnit.SECONDS))
            assertTrue(repo.searchUpdates("").toList().single().first.isEmpty())
            transport.release.countDown(); assertTrue(pending.await().isFailure)
            session.close(); stats.load()
            assertNotNull(stats.state.value.error); assertNull(stats.state.value.stats)
        }
    }

    @Test fun aReinstalledAddonCannotReopenThePreviousSelectionOrStreamSubtitles() = runBlocking {
        catalogFixture(Transport()).use { session ->
            val repo = NativeCatalogRepository { session }
            val viewer = repo.continueWatchingOwner()
            val first = session.read().owner
            val lease = requireNotNull(repo.streamSubtitleLifetime(repo.addonManagementSnapshot().getOrThrow()))
            val source = repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow()
                .flatMap { it.streams }.first { it.url != null }
            val pending = repo.resolve(source).getOrThrow()
            fun handoff() = com.vortx.android.player.PlayerSourceSwitchResolution(
                playable = pending.copy(mountIdentity = Any()), resolvedSource = source,
                commitGate = com.vortx.android.player.PlayerSourceSwitchCommitGate(),
                commitAuthorityIsCurrent = { true }, commitAccepted = {},
            )
            val held = listOf(handoff(), handoff())
            val ready = com.vortx.android.ui.viewmodel.Playback.Ready(pending)
            fun merge(disabled: Boolean) {
                val current = session.read()
                val prefs = current.state.getJSONObject("hostProfilePreferences")
                val installed = JSONArray()
                if (disabled) installed.put("https://fixture.invalid/manifest.json")
                prefs.put("owner", JSONObject().put("avatar", "new")
                    .put("addonPreferences", JSONObject().put("disabledAddonURLsOverride", installed)))
                session.dispatch(listOf(JSONObject().put("type", "merge_native_sync")
                    .put("document", current.state.getJSONObject("nativeSync"))),
                    current.owner, prefs, notifyMutation = false)
            }
            merge(false)
            assertTrue(lease())
            assertTrue(handoff().commitIfCurrent { true })
            assertTrue(ready.isAdmitted())
            assertTrue(session.acceptsSelectionOwner(first))
            for ((i, disabled) in listOf(true, false).withIndex()) {
                merge(disabled)
                assertFalse(lease())
                assertFalse(held[i].commitIfCurrent { true })
                assertFalse(ready.isAdmitted())
                assertFalse(session.acceptsSelectionOwner(first))
                assertTrue(pending.providerIsCurrent())
                assertEquals(viewer, repo.continueWatchingOwner())
                assertTrue(repo.resolve(source).isFailure)
            }
            assertTrue(requireNotNull(repo.streamSubtitleLifetime(repo.addonManagementSnapshot().getOrThrow())).invoke())
        }
    }

    @Test fun freshListingCanRecogniseTheWatchedInstallationWithoutRevivingTheOldGrant() = runBlocking {
        val address = "https://fixture.invalid/manifest.json"
        for (edit in listOf("enabled", "reinstalled", "version", "different id", "different address")) {
            catalogFixture(Transport(), secondProvider = "https://other.invalid/manifest.json").use { session ->
                val repo = NativeCatalogRepository { session }
                val viewer = repo.continueWatchingOwner()
                val start = session.read()
                val registry = start.state.getJSONObject("nativeSync").getJSONObject("addons").getJSONObject("owner")
                val original = registry.getJSONObject("records").getJSONObject(address).getJSONObject("value")
                suspend fun listed(only: String? = null) = repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2")
                    .getOrThrow().filter { only == null || it.base == only }.flatMap { it.streams }.filter { it.url != null }
                fun disabled(value: Boolean) {
                    val now = session.read()
                    val prefs = now.state.getJSONObject("hostProfilePreferences")
                    val disabled = JSONArray()
                    if (value) disabled.put(address)
                    prefs.put("owner", JSONObject().put("addonPreferences",
                        JSONObject().put("disabledAddonURLsOverride", disabled)))
                    session.dispatch(listOf(JSONObject().put("type", "merge_native_sync")
                        .put("document", now.state.getJSONObject("nativeSync"))), now.owner, prefs, notifyMutation = false)
                }
                val old = listed(address).first()
                val watched = requireNotNull(old.sourceInstallation)
                if (edit == "enabled") disabled(true)
                else if (edit != "version") session.dispatch(listOf(JSONObject().put("type", "remove_addon")
                    .put("profileId", "owner").put("transportUrl", address)))
                if (edit != "version") {
                    assertFalse(session.acceptsSelectionOwner(start.owner))
                    assertTrue(repo.resolve(old).isFailure)
                    val remaining = listed()
                    assertTrue(remaining.isNotEmpty())
                    assertFalse(remaining.any { it.sourceInstallation === watched })
                }
                if (edit == "enabled") disabled(false)
                else {
                    original.getJSONObject("manifest").put("version", "2.0.0")
                    if (edit == "different id") original.getJSONObject("manifest").put("id", "unrelated")
                    if (edit == "different address") original.put("transportUrl", "https://renewed.invalid/manifest.json")
                    session.dispatch(listOf(JSONObject().put("type", "install_addon")
                        .put("profileId", "owner").put("addon", original)))
                }
                assertEquals(viewer, repo.continueWatchingOwner())
                assertEquals(edit, edit == "version", session.acceptsSelectionOwner(start.owner))
                if (edit != "version") assertTrue(repo.resolve(old).isFailure)
                val fresh = listed()
                assertTrue(fresh.isNotEmpty())
                assertEquals(edit, if (edit.startsWith("different")) 0 else 1,
                    fresh.count { it.sourceInstallation === watched })
            }
        }
    }

    @Test fun preparedEpisodeSurvivesSameViewerSyncWithoutGrantingOldEdits() = runBlocking {
        verifyPreparedEpisode(local = false)
    }

    @Test fun preparedEpisodeSurvivesLocalAppearanceEditsWithoutGrantingOldEdits() = runBlocking {
        verifyPreparedEpisode(local = true)
    }

    @Test fun aDelayedBackupPreservesTheUnlockedSecondaryEpisodeNextAndProgress() = runBlocking {
        verifyPreparedEpisode(local = false, secondary = true)
    }

    private fun JSONObject.secondary() = getJSONObject("roster").getJSONObject("profiles").getJSONObject("guest")

    private fun JSONObject.selectSecondary() {
        put("activeProfileId", "guest")
        secondary().put("pin", "sha256:" + "a".repeat(64))
    }

    private fun VortxNativeSession.secondaryRoster() = AdmittedPickerRoster(
        this, SessionOwnerSnapshot.Account("account-A", 1L),
        listOf(UserProfile("owner", "Owner", "first", isOwner = true),
            UserProfile("guest", "Guest", "second", pin = "sha256:" + "a".repeat(64))),
        "guest", selectionPending = false, launchConfirmed = true,
    )

    @Test fun aChosenProfileKeepsOnlyItsOwnAcknowledgedPinEditAndUnchangedReopen() {
        val account = SessionOwnerSnapshot.Account("account-A", 1L)
        val runtime = Runtime()
        fun access(pin: String?, change: (JSONObject) -> Unit = {}): NativePickerAccess {
            val guest = runtime.profile("guest", false).put("pin", pin ?: JSONObject.NULL).also(change)
            val state = JSONObject().put("activeProfileId", "guest")
                .put("roster", JSONObject().put("profiles", JSONObject().put("guest", guest)))
            return requireNotNull(NativePickerAccess.capture(VortxNativeOwner(scope, "guest", 4L), state))
        }
        val profile = UserProfile("guest", "Viewer", "sun")
        val roster = AdmittedPickerRoster(Any(), account, listOf(profile), profile.id, false, true)
        val first = "sha256:" + "a".repeat(64)
        val second = "sha256:" + "b".repeat(64)
        var selected = PickerLaunchSelection(account, profile.id, access(null))
        for (pin in listOf(first, second, null)) {
            val saved = access(pin)
            assertNull(selected.renewed(account, profile.id, saved, roster, false, false, false))
            assertNull(selected.renewed(account, profile.id, saved, null, false, false, false))
            assertNull(selected.renewed(account, profile.id, saved, roster, false, true, true))
            selected = requireNotNull(selected.renewed(account, profile.id, saved, roster, false, true, false))
            val reopened = access(pin) { it.put("name", "Renamed") }
            assertNotNull(selected.renewed(account, profile.id, reopened, null, false, false, false))
            assertNull(selected.renewed(account.copy(generation = 2L), profile.id, reopened, null, false, false, false))
            assertNull(selected.renewed(account, "owner", reopened, null, false, false, false))
            assertNull(selected.renewed(account, profile.id, null, null, false, false, false))
            // Returning to the same policy on the original mount cannot revive a withdrawn grant.
            assertNull(selected.renewed(account, profile.id, reopened, roster, false, false, false))
        }
        for (change in listOf<(JSONObject) -> Unit>(
            { it.getJSONObject("parental").put("kids", true) },
            { it.getJSONObject("parental").put("maturityCeiling", 7) },
            { it.put("locked", true) },
            { it.put("account", JSONObject().put("kind", "pending_own")) },
        )) {
            assertNull(selected.renewed(account, profile.id, access(null, change), null, false, false, false))
            assertNull(selected.renewed(account, profile.id, access(first, change), roster, false, true, false))
        }
    }

    @Test fun sameChildMayUseApprovedMetadataAfterAnAccentChangeUntilTheAgeLimitChanges() = runBlocking {
        val runtime = Runtime().apply { approvedMeta = "tt-fixture" }
        val transport = Transport().apply {
            fixture.getJSONObject("stream").getJSONArray("streams").put(JSONObject().put("url", "https://fixture.invalid/2.mp4"))
        }
        catalogFixture(transport, runtime = runtime, configure = {
            it.selectSecondary()
            it.secondary().getJSONObject("parental").put("kids", true)
        }).use { session ->
            val repo = NativeCatalogRepository { session }
            val episode = "tt-fixture:1:2"
            val original = session.read()
            val merge = JSONObject().put("type", "merge_native_sync").put("document", original.state.getJSONObject("nativeSync"))
            repo.meta(MediaType.SERIES, "tt-fixture").getOrThrow()
            runtime.receive = { it.secondary().getJSONObject("settings").put("accent", "ocean") }
            session.dispatch(listOf(merge), notifyMutation = false)
            assertNotEquals(original.owner, session.read().owner)
            assertTrue(original.owner.sameViewer(session.read().owner))
            assertTrue(repo.subtitles(MediaType.SERIES, episode).isSuccess)
            assertTrue(repo.subtitles(MediaType.SERIES, "tt-unknown:1:2").isFailure)
            transport.suppliesResource = { it.getJSONObject("request").getString("resource") != "meta" }
            assertTrue(repo.streams(MediaType.SERIES, "tt-fixture", episode).getOrThrow().any { it.streams.isNotEmpty() })
            runtime.receive = { it.secondary().getJSONObject("parental").put("maturityCeiling", 7) }
            session.dispatch(listOf(merge), notifyMutation = false)
            assertTrue(repo.subtitles(MediaType.SERIES, episode).isFailure)
            assertTrue(repo.streams(MediaType.SERIES, "tt-fixture", episode).isFailure)
        }
    }

    @Test fun changingOnlySecondaryAccessRetiresThePlayerAndOldCallbacksEvenAfterRestoration() = runBlocking {
        val changes = listOf<(JSONObject) -> Unit>(
            { it.put("pin", "sha256:" + "b".repeat(64)) }, { it.put("locked", true) },
            { it.getJSONObject("parental").put("kids", true) },
            { it.getJSONObject("parental").put("maturityCeiling", 12) },
        )
        for (change in changes) {
            val runtime = Runtime()
            val transport = Transport().apply {
                fixture.getJSONObject("stream").getJSONArray("streams")
                    .put(JSONObject().put("url", "https://fixture.invalid/episode.mp4"))
            }
            catalogFixture(transport, runtime = runtime, configure = { it.selectSecondary() }).use { session ->
                val repo = NativeCatalogRepository { session }
                val viewer = repo.continueWatchingOwner()
                val episode = Episode("tt-fixture:1:2", "Episode", 1, 2)
                val source = repo.streams(MediaType.SERIES, "tt-fixture", episode.id).getOrThrow()
                    .flatMap { it.streams }.first { it.url != null }
                val playable = repo.resolve(source, episode).getOrThrow()
                val token = repo.beginPlaybackSession(playable.playbackContext, viewer).getOrThrow()
                val original = session.read()
                val roster = session.secondaryRoster()
                assertTrue(roster.sameViewer(session, roster.account, roster.profiles, "guest"))
                val epoch = requireNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
                val merge = JSONObject().put("type", "merge_native_sync").put("document", original.state.getJSONObject("nativeSync"))
                runtime.receive = { change(it.secondary()) }
                session.dispatch(listOf(merge), notifyMutation = false)
                assertFalse(epoch.isActive)
                assertFalse(session.acceptsMediaOwner(original.owner))
                assertFalse(session.acceptsSelectionOwner(original.owner))
                assertFalse(playable.selectionIsCurrent())
                assertNotEquals(viewer, repo.continueWatchingOwner())
                runtime.receive = {
                    it.getJSONObject("roster").getJSONObject("profiles").put("guest", original.state.secondary())
                }
                session.dispatch(listOf(merge), notifyMutation = false)
                assertEquals("guest", session.read().owner.profileID)
                assertFalse(roster.sameViewer(session, roster.account, roster.profiles, "guest"))
                assertFalse(epoch.isActive)
                assertFalse(session.acceptsMediaOwner(original.owner))
                assertFalse(playable.selectionIsCurrent())
                assertTrue(repo.resolve(source, episode).isFailure)
                assertTrue(repo.reportProgress(token, 7000, 12345).isFailure)
                assertNull(runtime.progressProfile)
            }
        }
    }

    private suspend fun verifyPreparedEpisode(local: Boolean, secondary: Boolean = false) {
        val runtime = Runtime()
        val profile = if (secondary) "guest" else "owner"
        val requests = AtomicInteger()
        val transport = Transport().apply {
            observeRequest = { requests.incrementAndGet() }
            fixture.getJSONObject("stream").getJSONArray("streams")
                .put(JSONObject().put("url", "https://fixture.invalid/next.mp4"))
            fixture.getJSONObject("meta").getJSONObject("meta").getJSONArray("videos")
                .put(JSONObject().put("id", "tt-fixture:1:3").put("season", 1).put("episode", 3).put("title", "Next"))
        }
        catalogFixture(transport, runtime = runtime, configure = { if (secondary) it.selectSecondary() }).use { session ->
            val repo = NativeCatalogRepository { session }
            val viewer = repo.continueWatchingOwner()
            val episode = Episode("tt-fixture:1:2", "Episode", 1, 2)
            val source = repo.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow()
                .flatMap { it.streams }.first { it.url != null }
            val playable = repo.resolve(source, episode).getOrThrow()
            val token = repo.beginPlaybackSession(playable.playbackContext, viewer).getOrThrow()
            val epoch = requireNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
            assertEquals(profile, playable.playbackContext?.owner?.profileId)
            val installation = requireNotNull(source.sourceInstallation)
            val original = session.read()
            val merge = JSONObject().put("type", "merge_native_sync").put("document", original.state.getJSONObject("nativeSync"))
            val preferences = original.state.getJSONObject("hostProfilePreferences")
            preferences.put(profile, JSONObject().put("avatar", "new"))
            val roster = if (secondary) session.secondaryRoster() else null
            if (secondary) runtime.receive = { it.secondary().put("name", "Renamed") }
            fun editPreferences() {
                if (local) session.dispatch(emptyList(), hostProfiles = preferences)
                else session.dispatch(listOf(merge), hostProfiles = preferences, notifyMutation = false)
            }
            editPreferences()
            assertEquals(viewer, repo.continueWatchingOwner())
            assertFalse(session.accepts(original.owner))
            assertTrue(session.retainsPlaybackOwner(original.owner))
            assertTrue(playable.providerIsCurrent())
            repo.reportProgress(token, 5000, 12345).getOrThrow()
            assertTrue(epoch.isActive)
            if (roster != null) assertTrue(roster.sameViewer(session, roster.account, roster.profiles, profile))
            assertEquals(profile, runtime.progressProfile)
            assertEquals(5000L, repo.resolve(source, episode).getOrThrow().startPositionMs)
            val next = Episode("tt-fixture:1:3", "Next", 1, 3)
            val preparation = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt-fixture", next, installation))
            preparation.updates().toList()
            val warm = preparation.groups.flatMap { it.streams }.first { it.url != null }
            assertSame(installation, warm.sourceInstallation)
            val calls = requests.get()
            preferences.getJSONObject(profile).put("avatar", "newer")
                .put("playback", JSONObject().put("subColor", "yellow").put("subtitleLang", "fr"))
            editPreferences()
            assertTrue(preparation.isCurrent())
            val adopted = requireNotNull(preparation.adopt())
            assertTrue(repo.resolve(warm, next).isSuccess)
            assertEquals(calls, requests.get())
            adopted.rollback()
            preparation.close()
            assertTrue(repo.resolve(source, episode).isSuccess)
            // Download captures the new edit owner while the displayed row retains the old one.
            assertTrue(repo.resolveForDownload(source, episode).isSuccess)
            val pending = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt-fixture", next, installation))
            pending.updates().toList()
            assertTrue(pending.isCurrent())
            val prior = session.read().owner
            preferences.getJSONObject(profile).put("playback", JSONObject().put("audioLang", "fr"))
            editPreferences()

            // A real change to selection retires pending links, never the same viewer's player.
            assertEquals(viewer, repo.continueWatchingOwner())
            assertTrue(session.acceptsMediaOwner(original.owner))
            assertFalse(session.acceptsSelectionOwner(prior))
            assertFalse(session.accepts(prior))
            assertFalse(pending.isCurrent())
            assertNull(pending.adopt())
            pending.close()
            assertTrue(repo.resolve(source, episode).isFailure)
            assertTrue(repo.resolveForDownload(source, episode).isFailure)
            for (position in listOf(6000L, 7000L, 7500L)) repo.reportProgress(token, position, 12345).getOrThrow()
            val refreshed = requireNotNull(repo.openSourcePreparation(MediaType.SERIES, "tt-fixture", next, installation))
            refreshed.updates().toList()
            val replacement = refreshed.groups.flatMap { it.streams }.first { it.url != null }
            assertSame(installation, replacement.sourceInstallation)
            repo.endPlaybackSession(token, 8000, 12345).getOrThrow()
            val renewed = requireNotNull(refreshed.adopt())
            assertTrue(repo.resolve(replacement, next).isSuccess)
            renewed.rollback()
            refreshed.close()
        }
    }

    @Test fun embeddedHandoffRejectsNativeRetirementWithoutAnotherStateRead() = runBlocking {
        for (uncertain in listOf(true, false)) {
            val runtime = Runtime()
            open(runtime).use { session ->
                val resolver = object : NativePlaybackResolver {
                    override suspend fun resolve(source: com.vortx.android.model.StreamSource, episode: Episode?) =
                        error("Playback lifetime required")
                    override suspend fun resolve(source: com.vortx.android.model.StreamSource, episode: Episode?,
                        isCurrent: () -> Boolean, playbackIsCurrent: () -> Boolean): Playable {
                        check(isCurrent() && playbackIsCurrent())
                        return Playable("http://127.0.0.1:37891/test/0", "Local",
                            providerAdmission = mediaAdmission(null, { true }, playbackIsCurrent))
                    }
                }
                val repo = NativeCatalogRepository(resolver) { session }
                val ready = com.vortx.android.ui.viewmodel.Playback.Ready(
                    repo.resolveMagnet("a".repeat(40), "Local", 0).getOrThrow())
                val epoch = com.vortx.android.player.PlaybackOwnerEpoch.capture()
                val owner = session.read().owner
                val reads = runtime.stateReads
                assertTrue(ready.isAdmitted())
                assertEquals(reads, runtime.stateReads)
                if (uncertain) {
                    val sent = session.rawHostPreferences()
                    // This store has no checkpoint authority, so acknowledgement must fence the mount.
                    assertTrue(runCatching { session.acknowledgeRawHostDocument(sent) { true } }.isFailure)
                    assertTrue(session.requiresRecovery())
                    assertEquals(owner, session.read().owner)
                } else {
                    session.dispatch(listOf(JSONObject().put("type", "reorder_addons")))
                    assertNotEquals(owner, session.read().owner)
                    assertTrue(ready.isAdmitted())
                    assertSame(epoch, com.vortx.android.player.PlaybackOwnerEpoch.capture())
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
                }
                assertEquals(uncertain, epoch === com.vortx.android.player.PlaybackOwnerEpoch.capture())
                assertFalse(ready.isAdmitted())
            }
        }
    }

    @Test fun `late player resolution releases its lease after a profile transition`() = runBlocking {
        val entered = CountDownLatch(1); val release = CountDownLatch(1); var closed = false
        open().use { session ->
            val repository = NativeCatalogRepository(NativePlaybackResolver { source, _ ->
                entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
                Playable(source.url!!, source.title, playbackLease = AutoCloseable { closed = true })
            }) { session }
            val pending = async(Dispatchers.Default) { repository.resolveDirectLink("https://fixture.invalid/slow", "Fixture") }
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")))
            release.countDown(); assertTrue(pending.await().isFailure); assertTrue(closed)
            assertEquals(com.vortx.android.data.PlaybackSessionToken.NOOP, repository.beginPlaybackSession(null, repository.continueWatchingOwner()).getOrThrow())
        }
    }

    @Test fun `malformed remote applied preferences never replace warm or cold checkpoint`() {
        val runtime = Runtime(); val store = Store()
        for ((field, value) in listOf("playback" to JSONObject().put("useAddonOrder", JSONObject()),
            "discovery" to JSONObject().put("selectedProviders", JSONArray().put("7")),
            "stremiox.autoSkip" to "yes")) {
            val wire = NativeHostPreferences.empty(scope)
            val fields = if (field.startsWith("stremiox")) wire.getJSONObject("globals").getJSONObject("fields") else
                JSONObject().also { wire.getJSONObject("profiles").put("owner", JSONObject().put("fields", it)) }
            fields.put(field, JSONObject().put("clock", 1).put("actor", "00000000-0000-0000-0000-000000000001").put("value", value))
            open(runtime, store).use { session ->
                val disk = store.value; val state = session.read().state.toString()
                assertTrue(runCatching { session.dispatch(emptyList(), remoteHostPreferences = wire) }.isFailure)
                assertEquals(disk, store.value); assertEquals(state, session.read().state.toString())
            }
            val disk = store.value
            assertTrue(runCatching { VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), initialHostPreferences = wire) }.isFailure)
            assertEquals(disk, store.value)
        }
    }

    @Test fun `adjacent full profile preferences commit and reopen with state or remain unchanged`() {
        val runtime = Runtime(); val store = Store()
        val preferences = JSONObject().put("owner", JSONObject().put("avatar", "fixture").put("playback", JSONObject().put("audioLang", "fr")))
        open(runtime, store).use { session ->
            session.dispatch(emptyList(), hostProfiles = preferences)
            assertEquals(preferences.toString(), session.read().state.getJSONObject("hostProfilePreferences").toString())
            store.failWrite = true
            assertTrue(runCatching { session.dispatch(emptyList(), hostProfiles = JSONObject()) }.isFailure)
            assertEquals(preferences.toString(), session.read().state.getJSONObject("hostProfilePreferences").toString())
        }
        store.failWrite = false
        open(runtime, store).use { assertEquals(preferences.toString(), it.read().state.getJSONObject("hostProfilePreferences").toString()) }
        val newer = JSONObject().put("modifiedSeconds", 20).put("owner", JSONObject().put("avatar", "newer"))
        VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), initialHostProfiles = newer).use {
            assertEquals("fixture", it.read().state.getJSONObject("hostProfilePreferences").getJSONObject("owner").getString("avatar"))
            assertTrue(it.read().state.getJSONObject("nativeHostPreferenceState").getBoolean("pending"))
        }
        VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), initialHostProfiles = JSONObject().put("modifiedSeconds", 10)).use {
            assertEquals("fixture", it.read().state.getJSONObject("hostProfilePreferences").getJSONObject("owner").getString("avatar"))
            assertTrue(it.read().state.getJSONObject("nativeHostPreferenceState").getBoolean("pending"))
        }
        store.value = JSONObject(store.value!!).also { it.remove("hostProfileSyncPending") }.toString()
        VortxNativeSession.open(scope, "Owner", runtime, store, Transport(), initialHostProfiles =
            JSONObject().put("modifiedSeconds", 10).put("owner", JSONObject().put("avatar", "older"))).use {
            assertFalse(it.read().state.getBoolean("hostProfileSyncPending"))
            assertTrue(it.read().state.getJSONObject("nativeHostPreferenceState").getBoolean("pending"))
        }
        val cleanStore = Store()
        VortxNativeSession.open(scope, "Owner", Runtime(), cleanStore, Transport(), allowNewAccount = true,
            initialHostProfiles = preferences).close()
        VortxNativeSession.open(scope, "Owner", Runtime(), cleanStore, Transport(), initialHostProfiles = newer).use {
            assertFalse(it.read().state.getBoolean("hostProfileSyncPending"))
        }
        VortxNativeSession.open(scope, "Owner", Runtime(), cleanStore, Transport(), initialHostProfiles =
            JSONObject().put("modifiedSeconds", 10)).use {
            assertFalse(it.read().state.getBoolean("hostProfileSyncPending"))
        }
    }

    @Test fun finishWithinReadsOneAdmittedSnapshotAndRetiresIt() = runBlocking {
        val runtime = Runtime()
        open(runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val token = checkNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
            fun row(offset: Long) = JSONObject().put("metaId", "tt12").put("videoId", "tt12")
                .put("name", "Film").put("type", "movie").put("durationMs", 3_600_000)
                .put("updatedAt", 100).put("watched", false).put("offsetMs", offset)
            val film = MetaItem("tt12", MediaType.MOVIE, "Film")
            repo.addToLibrary(film).getOrThrow()
            runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
                .put("history", JSONArray()).put("continueWatching", JSONArray().put(row(1_200_000L)))
            val reads = runtime.playbackReads
            val first = repo.library(null).getOrThrow()
            val facts = checkNotNull(first.finishTimes)
            assertEquals(2_400_000L, facts.current()[film.type to film.id]?.remainingMs)
            assertEquals(reads + 1, runtime.playbackReads)
            val file = com.vortx.android.model.DownloadRecord(id = "film", contentId = "tt12", videoId = "tt12",
                type = "movie", name = "Film", remoteURL = "", localFilename = "film.mp4",
                state = com.vortx.android.model.DownloadState.COMPLETED)
            val files = listOf(file) + (1..128).map { file.copy(id = "extra$it", contentId = "extra$it", videoId = "extra$it") }
            val offline = checkNotNull(repo.downloadFinishTimes(files, "owner", token))
            assertEquals(1, offline.current().size)
            assertEquals(2_400_000L, offline.current()[file]?.remainingMs)
            assertEquals(reads + 2, runtime.playbackReads)
            assertNull(repo.downloadFinishTimes(listOf(file), "guest", token))
            runtime.playbackSnapshot!!.put("continueWatching", JSONArray().put(row(2_500_000L)))
            val refreshed = checkNotNull(repo.library(null).getOrThrow().finishTimes)
            assertEquals(1_100_000L, refreshed.current()[film.type to film.id]?.remainingMs)
            session.close()
            assertTrue(refreshed.current().isEmpty())
            assertTrue(offline.current().isEmpty())
        }
    }

    @Test fun finishWithinRejectsRestrictedOfflineHistory() = runBlocking {
        for (kids in listOf(true, false)) {
            val runtime = Runtime()
            val store = Store()
            open(runtime, store).close()
            val state = JSONObject(checkNotNull(store.value))
            val policy = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("parental")
            if (kids) policy.put("kids", true) else policy.put("maturityCeiling", 12)
            store.value = state.toString()
            open(runtime, store).use { session ->
                val token = checkNotNull(com.vortx.android.player.PlaybackOwnerEpoch.capture())
                val reads = runtime.playbackReads
                val file = com.vortx.android.model.DownloadRecord(id = "film", contentId = "tt12", videoId = "tt12",
                    type = "movie", name = "Film", remoteURL = "", localFilename = "film.mp4",
                    state = com.vortx.android.model.DownloadState.COMPLETED)
                assertNull(NativeCatalogRepository { session }.downloadFinishTimes(listOf(file), "owner", token))
                assertEquals(reads, runtime.playbackReads)
            }
        }
    }

    @Test fun statsRejectRestrictedAndRetiredHistoryBeforePublication() = runBlocking {
        for (kids in listOf(true, false)) {
            val runtime = Runtime()
            val store = Store()
            open(runtime, store).close()
            val state = JSONObject(checkNotNull(store.value))
            val policy = state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("parental")
            if (kids) policy.put("kids", true) else policy.put("maturityCeiling", 12)
            store.value = state.toString()
            open(runtime, store).use { session ->
                val model = WatchStatsModel(NativeCatalogRepository { session })
                val before = runtime.playbackReads
                model.load()
                assertEquals(before, runtime.playbackReads)
                assertNull(model.state.value.stats)
                assertNotNull(model.state.value.error)
            }
        }
        open().use { original ->
            open().use { replacement ->
                var mounted = original
                val repo = NativeCatalogRepository { mounted }
                val model = WatchStatsModel(repo)
                model.load()
                assertNotNull(model.state.value.stats)
                mounted = replacement
                model.selectYear(null)
                assertNull(model.state.value.stats)
                val snapshot = repo.watchStatsSnapshot()
                replacement.dispatch(listOf(JSONObject().put("type", "report_progress")
                    .put("videoId", "other").put("positionMs", 4000)))
                assertTrue(runCatching { repo.withWatchStatsSnapshot(snapshot) { true } }.isFailure)
            }
        }
    }

    @Test fun `native stats keeps each unit date until the viewer selects a year`() = runBlocking {
        val runtime = Runtime()
        open(runtime).use { session ->
            val model = WatchStatsModel(NativeCatalogRepository { session })
            model.load()
            assertNull(model.state.value.error)
            assertTrue(model.state.value.stats!!.topTitles.isEmpty())
            val start = 1_735_689_600L
            fun unit(id: String, at: Long, watched: Boolean) = JSONObject().put("metaId", "tt1")
                .put("videoId", id).put("name", "Fixture").put("type", "series").put("durationMs", 100_000)
                .put("updatedAt", at).put("watched", watched).put("offsetMs", if (watched) 0 else 15_000)
            runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
                .put("history", JSONArray().put(unit("tt1:1:1", start - 1, true)))
                .put("continueWatching", JSONArray().put(unit("tt1:1:2", start, false)))
            model.load()
            val reads = runtime.playbackReads
            val stateReads = runtime.stateReads
            assertNull(model.state.value.error)
            assertEquals(listOf(2025, 2024), model.state.value.availableYears)
            val all = model.state.value.stats!!
            assertEquals(0.0, all.topTitles.single().seconds, 0.0)
            assertEquals(2, all.recordCount)
            assertEquals(1, all.markCount)
            assertEquals(2, model.state.value.calendar!!.activeDays(null))
            assertEquals(1, all.episodesCount)
            model.selectYear(2024)
            assertEquals(1, model.state.value.stats!!.markCount)
            assertEquals(0.0, model.state.value.stats!!.totalWatchSeconds, 0.0)
            model.selectYear(2025)
            assertEquals(0, model.state.value.stats!!.episodesCount)
            assertEquals(0, model.state.value.stats!!.markCount)
            assertEquals(1, model.state.value.stats!!.recordCount)
            assertEquals(0.0, model.state.value.stats!!.totalWatchSeconds, 0.0)
            model.selectYear(null)
            assertEquals(all, model.state.value.stats)
            assertEquals(reads, runtime.playbackReads)
            assertEquals(stateReads, runtime.stateReads)
            session.close()
            model.selectYear(2024)
            assertNull(model.state.value.stats)
            assertTrue(model.state.value.availableYears.isEmpty())
        }
    }

    @Test fun `history preview cannot revive a linked position after a newer reset`() {
        val runtime = Runtime()
        open(runtime).use { session ->
            val handle = runtime.values.keys.single()
            val state = JSONObject(runtime.values.getValue(handle))
            val library = state.getJSONObject("libraries").getJSONObject("owner")
            val before = 1_735_689_600L
            library.put("resumeVault", JSONObject().put("aliases", JSONObject()
                .put("tmdb:123", "tt123").put("kitsu:1:2", "tt123:1:1")))
            library.put("watchLog", JSONObject().put("tt123:1:1", JSONObject().put("reset_at", before)))
            runtime.values[handle] = state.toString()
            val transfer = NativeCatalogRepository { session }.watchHistoryTransfer { error("Preview must never commit") }
            fun pause(id: String, at: Long) = WatchHistoryFile.Entry(
                "series", id, "$id:1:1", "Fixture", at, false, 2500, 120_000, 0,
            )
            fun preview(vararg rows: WatchHistoryFile.Entry) = transfer.prepareImport(
                WatchHistoryFile.encode(rows.toList(), WatchHistoryFile.Format.JSON).inputStream(),
            )
            assertEquals(0, preview(pause("tmdb:123", before - 1)).count)
            val newest = pause("tt123", before + 2)
            for (entries in listOf(listOf(newest, pause("tmdb:123", before + 1)), listOf(pause("tmdb:123", before + 1), newest))) {
                val result = preview(*entries.toTypedArray())
                assertEquals(newest, result.entries.single())
                assertEquals(1, result.skipped)
            }
            runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback").put("profileId", "owner")
                .put("history", JSONArray().put(JSONObject().put("metaId", "tt123").put("videoId", "tt123:1:1")
                    .put("type", "series").put("name", "Fixture").put("watched", true).put("offsetMs", 0)
                    .put("durationMs", 120_000).put("updatedAt", before + 5).put("timesWatched", 1)))
                .put("continueWatching", JSONArray())
            val older = pause("kitsu:1", before + 3).copy(videoId = "kitsu:1:2")
            val other = pause("tt456", before + 5)
            assertEquals(other, preview(older, other).entries.single())
        }
    }

    @Test fun `stats refuses the wrong playback owner`() = runBlocking {
        val runtime = Runtime()
        open(runtime).use { session ->
            val model = WatchStatsModel(NativeCatalogRepository { session })
            runtime.playbackSnapshot = JSONObject().put("kind", "profile_playback")
                .put("history", JSONArray()).put("continueWatching", JSONArray()).put("profileId", "someone-else")
            model.load()
            assertNull(model.state.value.stats)
            assertTrue(model.state.value.availableYears.isEmpty())
        }
    }

    @Test fun `unknown host profile fields survive known edits and known optional removal`() {
        val raw = JSONObject().put("id", com.vortx.android.profile.UserProfile.OWNER_ID).put("name", "Owner").put("avatar", "star")
            .put("isOwner", true).put("pin", "sha256:" + "a".repeat(64)).put("futureAvatar", "preserved")
            .put("playback", JSONObject().put("audioLang", "en").put("futureMixer", JSONObject().put("mode", "preserved")))
        val original = com.vortx.android.profile.UserProfile.decodeProfile(raw)
        val changed = original.copy(pin = null, playback = original.playback!!.copy(audioLang = "fr"))
        val merged = NativeHostProfiles.updated(raw, changed)
        assertFalse(merged.has("pin")); assertEquals("preserved", merged.getString("futureAvatar"))
        assertEquals("preserved", merged.getJSONObject("playback").getJSONObject("futureMixer").getString("mode"))
        assertEquals("fr", merged.getJSONObject("playback").getString("audioLang"))
        val wire = com.vortx.android.backup.SettingsBackup.settingsBlobFor(null, listOf(changed), 20.0, "fixture",
            rawRosterJson = JSONArray().put(merged).toString())
        assertNotNull(wire)
        assertEquals("preserved", com.vortx.android.backup.SettingsBackup.rawRosterFromBlob(wire)!!.getJSONObject(0).getString("futureAvatar"))
    }

    @Test fun `explicit native addon reenable overrides legacy disabled values and child inherits live owner`() {
        open().use { session ->
            val read = session.read()
            val url = "https://addon.example/CaseSensitive/manifest.json"
            read.state.getJSONObject("roster").getJSONObject("profiles").getJSONObject("owner").getJSONObject("settings").put("disabledAddons", JSONArray().put(url))
            val host = read.state.getJSONObject("hostProfilePreferences")
            host.put("guest", JSONObject().put("addonPreferences", JSONObject()))
            val guest = read.copy(owner = read.owner.copy(profileID = "guest"))
            assertEquals(setOf(url), NativeAddonPreferences.disabled(guest))
            host.getJSONObject("guest").getJSONObject("addonPreferences").put("disabledAddonURLsOverride", JSONArray())
            assertTrue(NativeAddonPreferences.disabled(guest).isEmpty())
            host.getJSONObject("guest").getJSONObject("addonPreferences").remove("disabledAddonURLsOverride")
            host.put("owner", JSONObject().put("addonPreferences", JSONObject().put("disabledAddonURLsOverride", JSONArray())))
            assertTrue(NativeAddonPreferences.disabled(guest).isEmpty())
        }
    }

    @Test fun `lifecycle flows survive retired runtime update and recover the next mount`() = runBlocking {
        var current: VortxNativeSession? = open()
        val changes = MutableStateFlow(0)
        val entered = CountDownLatch(2)
        val repository = NativeCatalogRepository(sessionChanges = changes.map { Unit }) { checkNotNull(current) }
        val values = async(Dispatchers.Default) { withTimeout(10000) {
            repository.homeUpdates().filter { it.profileId == "owner" }.onEach { entered.countDown() }.take(2).toList()
        } }
        val contexts = async(Dispatchers.Default) { withTimeout(10000) {
            repository.ctxUpdates().onEach { entered.countDown() }.take(2).toList()
        } }
        assertTrue(entered.await(5, TimeUnit.SECONDS))
        current!!.close(); current = null; changes.value++
        current = open(); changes.value++
        try { assertEquals(2, values.await().size); assertEquals(2, contexts.await().size) } finally { current!!.close() }
    }

    @Test fun `removing an absent row never submits a tombstone even without an editor token`() = runBlocking {
        val runtime = Runtime()
        open(runtime).use { session ->
            val repo = NativeCatalogRepository { session }
            val main = requireNotNull(repo.addonViewers().first())
            val previous = runtime.dispatched
            val stale = com.vortx.android.model.InstalledAddon("https://example.invalid/old/manifest.json",
                "First", rawDescriptorJson = "{}")
            assertTrue(repo.removeAddon(stale).isFailure)
            assertTrue(main.repo.removeAddon(stale).isFailure)
            assertEquals(previous, runtime.dispatched)
        }
    }

    @Test fun `shared add-on viewer can read and sort locally but cannot change Main or follow a profile switch`() = runBlocking {
        open().use { session ->
            val repository = NativeCatalogRepository { session }
            val main = requireNotNull(repository.addonViewers().first())
            assertTrue(main.canEdit)
            assertEquals(session.scope.digest, main.mainOwnerDigest)
            val url = "https://example.invalid/manifest.json"
            val addon = com.vortx.android.model.InstalledAddon(url, "Example", rawDescriptorJson = "{}")
            val host = session.read().state.getJSONObject("hostProfilePreferences")
            host.put("owner", JSONObject().put("addonPreferences", JSONObject()))
            host.put("guest", JSONObject().put("addonPreferences", JSONObject()))
            session.dispatch(emptyList(), session.read().owner, host)
            repository.switchProfile("guest").getOrThrow()
            val guest = requireNotNull(repository.addonViewers().first())
            assertFalse(guest.canEdit)
            assertNull(guest.mainOwnerDigest)
            assertFalse(main.isCurrent())
            assertTrue(guest.repo.installedAddons().isSuccess)
            assertTrue(guest.repo.installAddon(url).isFailure)
            assertTrue(guest.repo.removeAddon(addon).isFailure)
            assertTrue(guest.repo.changeAddonUrl(addon, url).isFailure)
            guest.repo.applyAddonOrder(listOf(url)).getOrThrow()
            assertEquals(listOf(url), NativeAddonPreferences.order(session.read()))
            assertFalse(session.read().state.has("fixtureReorder"))
            repository.switchProfile("owner").getOrThrow()
            assertFalse(guest.isCurrent())
            assertTrue(guest.repo.installedAddons().isFailure)
            assertTrue(guest.repo.applyAddonOrder(listOf(url)).isFailure)
            assertTrue(main.repo.applyAddonOrder(listOf(url)).isFailure)
            assertFalse(session.read().state.has("fixtureReorder"))
            val fresh = requireNotNull(repository.addonViewers().first())
            fresh.repo.applyAddonOrder(listOf(url)).getOrThrow()
            assertEquals("owner", session.read().state.getJSONObject("fixtureReorder").getString("profileId"))
        }
    }

    @Test fun `addon viewer cannot migrate to another mount with the same account and profile ids`() = runBlocking {
        open().use { first ->
            open().use { second ->
                var active = first
                val repo = NativeCatalogRepository { active }
                val original = requireNotNull(repo.addonViewers().first())
                active = second
                assertFalse(original.isCurrent())
                assertTrue(original.repo.applyAddonOrder(emptyList()).isFailure)
                assertFalse(first.read().state.has("fixtureReorder"))
                assertFalse(second.read().state.has("fixtureReorder"))
            }
        }
    }

    @Test fun `addon reorder updates owner override and shared child order never mutates account`() = runBlocking {
        open().use { session ->
            val first = "https://addon.example/First/manifest.json"
            val second = "https://addon.example/Second/manifest.json"
            val read = session.read()
            val host = read.state.getJSONObject("hostProfilePreferences")
            host.put("owner", JSONObject().put("addonPreferences", JSONObject().put("rankingOverride", JSONObject()
                .put("addonOrder", JSONArray().put(first).put(second)).put("sourceTypeOrder", JSONArray().put("direct")).put("useAddonOrder", true))))
            host.put("guest", JSONObject().put("addonPreferences", JSONObject()))
            session.dispatch(emptyList(), read.owner, host)
            val repository = NativeCatalogRepository { session }
            repository.applyAddonOrder(listOf(second, first)).getOrThrow()
            assertEquals(listOf(second, first), NativeAddonPreferences.order(session.read()))
            assertEquals("owner", session.read().state.getJSONObject("fixtureReorder").getString("profileId"))
            repository.switchProfile("guest").getOrThrow()
            val previous = session.read().owner
            repository.applyAddonOrder(listOf(first, second)).getOrThrow()
            val changed = session.read()
            assertNotEquals(previous, changed.owner)
            assertEquals(listOf(first, second), NativeAddonPreferences.order(changed))
            assertEquals(second, changed.state.getJSONObject("fixtureReorder").getJSONArray("transportUrls").getString(0))
            val ranking = changed.state.getJSONObject("hostProfilePreferences").getJSONObject("guest").getJSONObject("addonPreferences").getJSONObject("rankingOverride")
            assertTrue(ranking.getBoolean("useAddonOrder")); assertEquals("direct", ranking.getJSONArray("sourceTypeOrder").getString(0))
            ranking.remove("addonOrder")
            assertNull(NativeAddonPreferences.order(changed))
        }
    }

    @Test fun `native player uses exact current resume including reset and explicit user overrides`() {
        fun start(resolved: Long, explicit: Long? = null, fromStart: Boolean = false, native: Boolean = true) =
            com.vortx.android.ui.viewmodel.selectedPlaybackStartPosition(native, resolved, 10000, explicit, fromStart)
        assertEquals(20000L, start(20000)); assertEquals(0L, start(0))
        assertEquals(0L, start(20000, explicit = 0)); assertEquals(3000L, start(20000, explicit = 3000))
        assertEquals(0L, start(20000, fromStart = true)); assertEquals(10000L, start(20000, native = false))
    }

    @Test fun `credential guard preserves configured URL identity keys but rejects secret fields`() {
        scope.rejectCredentials(JSONObject().put("https://addon.example/ConfiguredSecret", JSONObject().put("key", "movie:tt1")))
        assertTrue(runCatching { scope.rejectCredentials(JSONObject().put("access_token", "secret")) }.isFailure)
        assertTrue(runCatching { scope.rejectCredentials(JSONObject().put("apiKeys", JSONObject())) }.isFailure)
        assertTrue(runCatching { scope.rejectCredentials(JSONObject().put("data_key", "secret")) }.isFailure)
    }
}
