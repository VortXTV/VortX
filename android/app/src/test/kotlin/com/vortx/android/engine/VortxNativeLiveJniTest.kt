package com.vortx.android.engine

import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.KeyGenerator
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.CoroutineStart
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.xperience.XperienceAddonBinding
import com.vortx.android.xperience.XperienceCollections
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

/** Explicit local host artifact only. Never launches an app, player, provider or network request. */
class VortxNativeLiveJniTest {
    private fun noNetwork() = object : VortxResourceTransport {
        override fun makeCancellation(): VortxResourceCancellation = error("No resource request permitted")
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("No network permitted")
    }
    private fun bindings() = object : VortxRuntimeBindings {
        override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
        override fun hydrate(snapshot: String) = VortxCore.nativeInitFromStateJson(snapshot)
        override fun dispatch(handle: Long, action: String) = VortxCore.nativeDispatchJson(handle, action)
        override fun resolve(handle: Long, request: String) = VortxCore.nativeResolveJson(handle, request)
        override fun state(handle: Long) = VortxCore.nativeGetStateJson(handle)
        override fun delta(handle: Long) = VortxCore.nativeGetStateDeltaJson(handle)
        override fun free(handle: Long) = VortxCore.nativeEngineFree(handle)
    }
    private fun load() {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue("Set VORTX_JNI_LIBRARY to the reviewed host JNI artifact", !path.isNullOrBlank())
        System.load(requireNotNull(path))
    }
    @Test fun `host JNI exports hydrate full state and expose versioned resource host`() {
        load()
        assertEquals(1, VortxCore.nativeResourceHostAbiVersion())
        val host = VortxCore.nativeResourceHostNew(); assertTrue(host != 0L)
        VortxCore.nativeResourceHostFree(host)
        val handle = VortxCore.nativeInitRuntime("{\"ownerId\":\"jni-owner\",\"ownerName\":\"Fixture\"}")
        assertTrue(handle != 0L)
        try {
            assertTrue(JSONObject(VortxCore.nativeDispatchJson(handle, "{\"type\":\"add_profile\",\"id\":\"viewer\",\"name\":\"Viewer\"}")!!).getBoolean("ok"))
            val state = requireNotNull(VortxCore.nativeGetStateJson(handle))
            val restored = VortxCore.nativeInitFromStateJson(state); assertTrue(restored != 0L)
            try { assertEquals(state, VortxCore.nativeGetStateJson(restored)) } finally { VortxCore.nativeEngineFree(restored) }
            assertEquals(0L, VortxCore.nativeInitFromStateJson("{}"))
        } finally { VortxCore.nativeEngineFree(handle) }
    }

    @Test fun `native sync JNI session persists library profile and progress across encrypted restart`() = runBlocking {
        assumeTrue("Requires the separately reviewed native-sync JNI artifact", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        // Raw bindings deliberately avoid Android logging/library-loader stubs in the JVM runner.
        val bindings = object : VortxRuntimeBindings {
            override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
            override fun hydrate(snapshot: String) = VortxCore.nativeInitFromStateJson(snapshot)
            override fun dispatch(handle: Long, action: String) = VortxCore.nativeDispatchJson(handle, action)
            override fun resolve(handle: Long, request: String) = VortxCore.nativeResolveJson(handle, request)
            override fun state(handle: Long) = VortxCore.nativeGetStateJson(handle)
            override fun delta(handle: Long) = VortxCore.nativeGetStateDeltaJson(handle)
            override fun free(handle: Long) = VortxCore.nativeEngineFree(handle)
        }
        val fixture = JSONObject(File("../../test/fixtures/native-resource-contract.json").readText())
        val noNetwork = object : VortxResourceTransport {
            override fun makeCancellation() = object : VortxResourceCancellation { override fun cancel() {}; override fun close() {} }
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                val input = JSONObject(requestJson); val request = input.getJSONObject("request"); val addons = input.getJSONArray("addons")
                return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId")).put("generation", input.getLong("generation"))
                    .put("request", request).put("cancelled", false).put("groups", JSONArray((0 until addons.length()).map {
                        JSONObject().put("addonId", addons.getJSONObject(it).getString("id")).put("status", "ready").put("content", fixture.getJSONObject(request.getString("resource")))
                    })).toString()
            }
        }
        val directory = Files.createTempDirectory(File("build").toPath(), "native-sync-jni-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        val scope = VortxAccountScope("native-test-account", "native-owner")
        try {
            val captured = VortxNativeSession.open(scope, "Owner", bindings, store, noNetwork, true).use { session ->
                session.dispatch(listOf(JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                    JSONObject("""{"type":"add_library_item","profileId":"native-owner","item":{"kind":"standard","id":"tt-local","type":"movie","name":"Local fixture"}}"""),
                    JSONObject("""{"type":"report_progress","metaId":"tt-local","videoId":"tt-local","name":"Local fixture","positionMs":15000,"durationMs":120000}""")))
                session.dispatch(listOf(JSONObject().put("type", "install_addon").put("profileId", "native-owner").put("addon",
                    JSONObject().put("transportUrl", "https://fixture.invalid/manifest.json").put("manifest", fixture.getJSONObject("manifest"))
                        .put("flags", JSONObject().put("official", false).put("protected", false)))))
                val repository = NativeCatalogRepository { session }
                assertEquals("Local fixture", repository.library().getOrThrow().items.single().name)
                assertEquals("Fixture Series", repository.home().getOrThrow().last().items.single().name)
                assertEquals("Fixture Series", repository.meta(MediaType.SERIES, "tt-fixture").getOrThrow().name)
                val season = repository.setSeasonWatched(MediaType.SERIES, "tt-fixture", 1, true).getOrThrow()
                assertEquals(season.videos.filter { it.season == 1 }.map { it.id }.toSet(), season.watchedVideoIds)
                assertTrue(repository.setSeasonWatched(MediaType.SERIES, "tt-fixture", 1, false).getOrThrow().watchedVideoIds.isEmpty())
                val beforeInvalidSeason = session.read().state.toString()
                assertTrue(repository.setSeasonWatched(MediaType.SERIES, "tt-fixture", 99, true).isFailure)
                assertEquals(beforeInvalidSeason, session.read().state.toString())
                val source = repository.streams(MediaType.SERIES, "tt-fixture", "tt-fixture:1:2").getOrThrow().flatMap { it.streams }.first { it.url != null }
                val playable = repository.resolve(source).getOrThrow()
                val playback = repository.beginPlaybackSession(playable.playbackContext, repository.continueWatchingOwner()).getOrThrow()
                repository.reportProgress(playback, 43210, 123450).getOrThrow()
                assertEquals(43210L, repository.resolve(source).getOrThrow().startPositionMs)
                val priorSync = session.read()
                session.dispatch(listOf(JSONObject().put("type", "merge_native_sync").put("document", priorSync.state.getJSONObject("nativeSync"))),
                    priorSync.owner, priorSync.state.getJSONObject("hostProfilePreferences"), notifyMutation = false)
                assertEquals(priorSync.owner, session.read().owner)
                repository.reportProgress(playback, 44000, 123450).getOrThrow()
                val next = com.vortx.android.model.Episode("tt-fixture:1:3", "Next", 1, 3)
                fixture.getJSONObject("stream").getJSONArray("streams")
                    .put(JSONObject().put("url", "https://fixture.invalid/next.mp4"))
                fixture.getJSONObject("meta").getJSONObject("meta").getJSONArray("videos")
                    .put(JSONObject().put("id", next.id).put("season", 1).put("episode", 3).put("title", "Next"))
                val prepared = requireNotNull(repository.openSourcePreparation(MediaType.SERIES, "tt-fixture", next,
                    requireNotNull(source.sourceInstallation)))
                prepared.updates().toList()
                val warm = prepared.groups.flatMap { it.streams }.first { it.url != null }
                val remote = bindings.hydrate(session.read().state.toString())
                try {
                    assertTrue(JSONObject(bindings.dispatch(remote, """{"type":"patch_profile","id":"native-owner","edits":[{"field":"name","value":"Remote name"}]}""")!!).getBoolean("ok"))
                    session.dispatch(listOf(JSONObject().put("type", "merge_native_sync").put("document", JSONObject(bindings.state(remote)!!).getJSONObject("nativeSync"))))
                    assertNotEquals(priorSync.owner, session.read().owner)
                    assertEquals("Remote name", session.read().state.getJSONObject("roster")
                        .getJSONObject("profiles").getJSONObject("native-owner").getString("name"))
                    assertFalse(session.accepts(priorSync.owner))
                    assertTrue(session.acceptsSelectionOwner(priorSync.owner))
                    assertTrue(prepared.isCurrent())
                    repository.reportProgress(playback, 45000, 123450).getOrThrow()
                    assertEquals(45000L, repository.resolve(source).getOrThrow().startPositionMs)
                    repository.endPlaybackSession(playback, 46000, 123450).getOrThrow()
                    val adoption = requireNotNull(prepared.adopt())
                    assertTrue(repository.resolve(warm, next).isSuccess)
                    adoption.rollback()
                } finally { prepared.close(); bindings.free(remote) }
                repository.setCatalogWatched(com.vortx.android.model.MetaItem("unsaved", MediaType.MOVIE, "Unsaved movie", "https://fixture.invalid/poster"), true).getOrThrow()
                val projection = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", "native-owner"))
                val history = projection.getJSONArray("history")
                val marked = (0 until history.length()).map(history::getJSONObject).single { it.getString("metaId") == "unsaved" }
                assertEquals("Unsaved movie", marked.getString("name")); assertEquals("movie", marked.getString("type"))
                assertEquals(1, JSONArray(repository.subtitles(MediaType.SERIES, "tt-fixture:1:2").getOrThrow()).length())
                val state = session.read().state
                assertEquals(1, state.getJSONObject("libraries").getJSONObject("native-owner").getJSONArray("items").length())
                assertEquals(15L, state.getJSONObject("libraries").getJSONObject("native-owner").getJSONObject("resume").getJSONObject("tt-local").getLong("offsetSecs"))
                val before = state.toString()
                val foreign = JSONObject(state.getJSONObject("nativeSync").toString()).put("scope", "foreign")
                assertTrue(runCatching { session.dispatch(listOf(JSONObject().put("type", "merge_native_sync").put("document", foreign))) }.isFailure)
                assertEquals(before, session.read().state.toString())
                before
            }
            VortxNativeSession.open(scope, "Owner", bindings, store, noNetwork).use { restored ->
                assertEquals(captured, restored.read().state.toString())
                restored.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"guest"}""")))
                assertEquals("guest", restored.read().owner.profileID)
                assertEquals(0, restored.read().state.getJSONObject("libraries").getJSONObject("guest").getJSONArray("items").length())
            }
        } finally { directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun `native repository history includes unsaved playback excludes saved-only and fences cold profile owners`() = runBlocking {
        assumeTrue("Requires reviewed playback JNI", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        val directory = Files.createTempDirectory(File("build").toPath(), "native-history-jni-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val scope = VortxAccountScope("account.history-fixture", "owner")
        val store = VortxEncryptedCheckpointStore(directory) { key }
        var mounted: VortxNativeSession? = null
        val repository = NativeCatalogRepository { requireNotNull(mounted) }
        try {
            mounted = VortxNativeSession.open(scope, "Owner", bindings(), store, noNetwork(), true)
            mounted.dispatch(listOf(
                JSONObject("""{"type":"add_profile","id":"guest","name":"Guest"}"""),
                JSONObject("""{"type":"add_library_item","profileId":"owner","item":{"kind":"standard","id":"saved-only","type":"movie","name":"Never played"}}"""),
                JSONObject("""{"type":"report_progress","metaId":"unsaved-resume","videoId":"unsaved-resume","name":"Partial unsaved","metadata":{"type":"movie","poster":"https://fixture.invalid/partial"},"positionMs":12000,"durationMs":100000}"""),
            ))
            repository.setCatalogWatched(com.vortx.android.model.MetaItem("unsaved-watched", MediaType.MOVIE, "Finished unsaved", "https://fixture.invalid/finished"), true).getOrThrow()
            val captured = repository.continueWatchingOwner()
            val snapshot = repository.playbackHistorySnapshot(captured).getOrThrow()
            assertEquals(captured, snapshot.owner)
            assertEquals(setOf("unsaved-resume", "unsaved-watched"), snapshot.items.map { it.id }.toSet())
            val finished = snapshot.items.single { it.id == "unsaved-watched" }
            assertTrue(finished.watched); assertEquals("Finished unsaved", finished.name)
            assertEquals("https://fixture.invalid/finished", finished.poster)
            val partial = snapshot.items.single { it.id == "unsaved-resume" }
            assertFalse(partial.watched); assertEquals(12.0, requireNotNull(partial.resumeSeconds), 0.0)
            assertEquals(0.12f, requireNotNull(partial.progress), 0.0001f)
            assertEquals(listOf("unsaved-resume"), repository.continueWatchingSnapshot(captured).getOrThrow().items.map { it.id })
            mounted.close()
            mounted = VortxNativeSession.open(scope, "Owner", bindings(), store, noNetwork())
            assertTrue(repository.playbackHistorySnapshot(captured).isFailure)
            assertEquals(snapshot.items, repository.playbackHistorySnapshot(repository.continueWatchingOwner()).getOrThrow().items)
            val reopenedOwner = repository.continueWatchingOwner()
            mounted.dispatch(listOf(JSONObject("""{"type":"switch_profile","id":"guest"}""")))
            assertTrue(repository.playbackHistorySnapshot(reopenedOwner).isFailure)
            assertTrue(repository.playbackHistorySnapshot(repository.continueWatchingOwner()).getOrThrow().items.isEmpty())
        } finally { mounted?.close(); directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    /** Native facts and the retained legacy baseline. The host archive mirrors whichever authenticated
     * document last arrived, including one whose legacy delta the kernel held. */
    private fun nativeFacts(snapshot: String?): String =
        JSONObject(requireNotNull(snapshot)).apply { remove("hostDocument"); remove("excludedCredentialPaths") }.toString()

    @Test fun `authenticated legacy bootstrap native profile lifecycle and same-account reopen use real JNI`() = runBlocking {
        assumeTrue("Requires reviewed importer JNI", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        val noNetwork = object : VortxResourceTransport {
            override fun makeCancellation(): VortxResourceCancellation = error("No resource request permitted")
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("No network permitted")
        }
        val directory = Files.createTempDirectory(File("build").toPath(), "native-bootstrap-jni-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val checkpoints = VortxEncryptedCheckpointStore(directory) { key }
        val account = SessionOwnerSnapshot.Account("00000000-0000-0000-0000-000000000123", 4)
        var current: SessionOwnerSnapshot.Account? = account
        val mutations = java.util.concurrent.atomic.AtomicInteger()
        fun coordinator() = NativeAccountCoordinator(bindings(), checkpoints, { noNetwork }, { current == it }, { it() }, {}, { mutations.incrementAndGet() })
        val owner = UserProfile(id = "00000000-0000-0000-0000-000000000111", name = "Historical owner", avatar = "star", isOwner = true)
        val doc = JSONObject().put("vortx", JSONObject().put("roster", JSONArray().put(owner.encode()
            .put("auth", "never-copy-secret-profile-auth").put("dataKey", "never-copy-secret-profile-key"))).put("rosterModified", 123.5)
            .put("library", JSONArray()).put("addons", JSONArray())).put("futurePreference", JSONObject().put("mode", "preserved"))
            .put("apiKeys", JSONObject().put("fixture", "never-copy-secret"))
        var runtime = coordinator()
        try {
            assertTrue(runtime.applyDocument(account, doc) { current == account })
            val first = runtime.session().read().owner
            assertEquals("account.00000000-0000-0000-0000-000000000123", first.scope.accountID)
            assertEquals(0, mutations.get())
            val retained = runtime.session().read().state.getJSONObject("legacyImportMaterial").toString()
            assertEquals(123.5, JSONObject(retained).getDouble("rosterModifiedSeconds"), 0.0)
            assertFalse(runtime.session().read().state.toString().contains("never-copy-secret"))
            assertFalse(runtime.session().read().state.getJSONObject("hostDocument").has("apiKeys"))
            assertFalse(runtime.session().read().state.getJSONObject("hostProfilePreferences").getJSONObject(owner.id).has("auth"))
            assertFalse(runtime.session().read().state.getJSONObject("hostProfilePreferences").getJSONObject(owner.id).has("dataKey"))
            assertTrue(runtime.session().read().state.getJSONArray("excludedCredentialPaths").toString().contains("/vortx/roster/0/dataKey"))
            assertEquals("preserved", runtime.session().read().state.getJSONObject("hostDocument").getJSONObject("futurePreference").getString("mode"))
            val profiles = NativeProfileAccess { runtime.session() }
            val changed = profiles.read().profiles.single().copy(name = "Native owner", avatar = "moon")
            profiles.save(changed, adding = false)
            val guest = UserProfile(id = "00000000-0000-0000-0000-000000000456", name = "Guest", avatar = "person")
            profiles.save(guest, adding = true); profiles.select(guest.id)
            assertEquals(guest.id, runtime.session().read().owner.profileID)
            profiles.remove(guest.id)
            assertEquals(owner.id, runtime.session().read().owner.profileID)
            assertTrue(mutations.get() >= 4)
            val exported = runtime.exportDocument(account)!!
            assertEquals("moon", exported.roster.single().avatar)
            assertFalse(exported.nativeSync.has("activeProfileId"))
            assertFalse(exported.nativeSync.has("legacyImportMaterial"))
            runtime.retire(); runtime = coordinator()
            // No cloud document or global roster is supplied: the sealed account locator retains
            // this historical (non-A11C) identity and the exact locally edited account state.
            assertTrue(runtime.reopenCheckpoint(account) { current == account })
            assertEquals(owner.id, runtime.session().scope.ownerProfileID)
            assertNotEquals(first, runtime.session().read().owner)
            assertEquals("moon", NativeProfileAccess { runtime.session() }.read().profiles.single().avatar)
            runtime.retire(); runtime = coordinator()
            // Identical authenticated legacy material is a no-op receipt, not a reset of local edits.
            assertTrue(runtime.applyDocument(account, doc) { true })
            assertNotEquals(first, runtime.session().read().owner)
            assertEquals("Native owner", NativeProfileAccess { runtime.session() }.read().profiles.single().name)
            assertEquals("moon", NativeProfileAccess { runtime.session() }.read().profiles.single().avatar)
            assertEquals(retained, runtime.session().read().state.getJSONObject("legacyImportMaterial").toString())
            assertEquals("preserved", runtime.session().read().state.getJSONObject("hostDocument").getJSONObject("futurePreference").getString("mode"))
            val before = runtime.session().read().state.toString()
            val changedLegacy = JSONObject(doc.toString())
            changedLegacy.getJSONObject("vortx").getJSONArray("roster").getJSONObject(0).put("name", "Old client edit")
            // An old client's unclocked legacy edit is held, never fatal and never adopted.
            assertTrue(runtime.applyDocument(account, changedLegacy) { true })
            assertEquals("legacy_profile_edit/deletion_lacks_newer_representable_roster_clock", runtime.session().heldLegacyReconciliation)
            assertEquals(nativeFacts(before), nativeFacts(runtime.session().read().state.toString()))
            current = account.copy(generation = 5)
            assertTrue(runCatching { runtime.session() }.isFailure)
            assertNull(runtime.exportDocument(account))
        } finally { runtime.retire(); directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun `native carrier always validates current legacy material before warm cold or first adoption`() = runBlocking {
        assumeTrue("Requires reviewed importer JNI", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        val directory = Files.createTempDirectory(File("build").toPath(), "native-receipt-jni-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val checkpoints = VortxEncryptedCheckpointStore(directory) { key }
        val account = SessionOwnerSnapshot.Account("00000000-0000-0000-0000-000000000123", 4)
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Baseline owner", avatar = "star", isOwner = true)
        val doc = JSONObject().put("vortx", JSONObject().put("roster", JSONArray().put(owner.encode()))
            .put("rosterModified", 123.5).put("library", JSONArray()).put("addons", JSONArray()))
        val scope = VortxAccountScope("account.${account.id}", owner.id)
        fun coordinator() = NativeAccountCoordinator(bindings(), checkpoints, { noNetwork() }, { it == account }, { it() }, {})
        var runtime = coordinator()
        try {
            assertTrue(runtime.applyDocument(account, doc) { true })
            val originalMaterial = runtime.session().read().state.getJSONObject("legacyImportMaterial").toString()
            NativeProfileAccess { runtime.session() }.save(owner.copy(name = "Native name"), adding = false)
            val remote = VortxNativeRuntime.hydrate(bindings(), runtime.session().read().state.toString())
            val carrier = remote.use {
                assertTrue(JSONObject(it.dispatch("""{"type":"add_library_item","profileId":"${owner.id}","item":{"kind":"standard","id":"native-only","type":"movie","name":"Native film"}}""")).getBoolean("ok"))
                JSONObject(doc.toString()).put("nativeSync", JSONObject(it.stateJson()).getJSONObject("nativeSync"))
            }
            assertTrue(runtime.applyDocument(account, carrier) { true })
            assertEquals("Native name", NativeProfileAccess { runtime.session() }.read().profiles.single().name)
            assertEquals("native-only", NativeCatalogRepository { runtime.session() }.library().getOrThrow().items.single().id)
            assertEquals(originalMaterial, runtime.session().read().state.getJSONObject("legacyImportMaterial").toString())
            // Unsupported website aggregates no longer invalidate otherwise valid native data.
            // They remain exact, durable pending source rather than being applied or acknowledged.
            val nativeBeforeDeferred = JSONObject(runtime.session().read().state.getJSONObject("nativeSync").toString())
            fun assertCheckpointMatches(gateway: NativeAccountCoordinator, committed: String?) {
                // Object iteration order can differ from the sorted checkpoint encoding.
                // Preserve array order, numeric tokens and all members in the comparison.
                val presentation = gateway.session().read().state.toString().toByteArray(Charsets.UTF_8)
                assertTrue(OHJson.equal(presentation, requireNotNull(committed).toByteArray(Charsets.UTF_8)))
            }
            for (raw in listOf(
                JSONObject().put(owner.id, JSONObject().put("name", "Pending web edit")),
                JSONArray(),
            )) {
                val deferred = JSONObject(carrier.toString()).put("profileEdits", raw)
                fun assertDeferred(gateway: NativeAccountCoordinator) {
                    val state = gateway.session().read().state
                    assertTrue(NativeHostPreferences.equal(nativeBeforeDeferred, state.getJSONObject("nativeSync")))
                    assertEquals("Native name", NativeProfileAccess { gateway.session() }.read().profiles.single().name)
                    assertEquals(originalMaterial, state.getJSONObject("legacyImportMaterial").toString())
                    val pending = state.getJSONObject("websiteProfileEditPending").getJSONArray("events")
                    assertTrue((0 until pending.length()).any { index ->
                        NativeHostPreferences.equal(raw, pending.getJSONObject(index).opt("legacyAggregate"))
                    })
                }
                assertTrue(runtime.applyDocument(account, deferred) { true })
                assertDeferred(runtime)
                assertCheckpointMatches(runtime, checkpoints.read(scope))
                runtime.retire(); runtime = coordinator()
                assertTrue(runtime.applyDocument(account, deferred) { true })
                assertDeferred(runtime)
                // A new device must preserve the same unresolved source without fabricating a
                // website receipt from its first adoption of someone else's native checkpoint.
                val firstStore = object : VortxCheckpointStore {
                    var committed: String? = null
                    override fun read(scope: VortxAccountScope) = committed
                    override fun commit(scope: VortxAccountScope, snapshot: String) { committed = snapshot }
                }
                val first = NativeAccountCoordinator(bindings(), firstStore, { noNetwork() }, { true }, { it() }, {})
                try {
                    assertTrue(first.applyDocument(account, deferred) { true })
                    assertDeferred(first)
                    assertCheckpointMatches(first, firstStore.committed)
                } finally { first.retire() }
            }
            // Old-client legacy deltas are held by the kernel (never fatal, never adopted); a carrier
            // without its verified legacy baseline receipt is still rejected outright.
            val held = listOf(
                JSONObject(carrier.toString()).also { it.getJSONObject("vortx").getJSONArray("roster").getJSONObject(0).put("name", "Old client name") } to "legacy_profile_edit/deletion_lacks_newer_representable_roster_clock",
                JSONObject(carrier.toString()).also { it.getJSONObject("vortx").getJSONArray("library").put(JSONObject().put("id", "legacy-only").put("type", "movie").put("name", "Old client film")) } to "legacy_membership_descriptor/addition_lacks_newer_install_clock",
            )
            val unreceipted = JSONObject(carrier.toString()).also { it.getJSONObject("nativeSync").remove("legacyImport") }
            val before = runtime.session().read().state.toString()
            for ((bad, reason) in held) {
                assertTrue(runtime.applyDocument(account, bad) { true })
                assertEquals(reason, runtime.session().heldLegacyReconciliation)
                assertEquals(nativeFacts(before), nativeFacts(runtime.session().read().state.toString()))
                assertEquals(nativeFacts(before), nativeFacts(checkpoints.read(scope)))
            }
            assertTrue(runCatching { runtime.applyDocument(account, unreceipted) { true } }.isFailure)
            assertEquals(nativeFacts(before), nativeFacts(runtime.session().read().state.toString()))
            assertEquals(nativeFacts(before), nativeFacts(checkpoints.read(scope)))
            runtime.retire()
            for ((bad, reason) in held) {
                runtime = coordinator()
                assertTrue(runtime.applyDocument(account, bad) { true })
                assertEquals(reason, runtime.session().heldLegacyReconciliation)
                assertEquals(nativeFacts(before), nativeFacts(checkpoints.read(scope)))
                runtime.retire()
            }
            runtime = coordinator()
            assertTrue(runCatching { runtime.applyDocument(account, unreceipted) { true } }.isFailure)
            assertTrue(runCatching { runtime.session() }.isFailure)
            assertEquals(nativeFacts(before), nativeFacts(checkpoints.read(scope)))
            // A valid native-native update with unchanged old material remains usable on cold reopen.
            assertTrue(runtime.applyDocument(account, carrier) { true })
            assertEquals("Native name", NativeProfileAccess { runtime.session() }.read().profiles.single().name)
            val absent = object : VortxCheckpointStore {
                var committed: String? = null
                override fun read(scope: VortxAccountScope) = committed
                override fun commit(scope: VortxAccountScope, snapshot: String) { committed = snapshot }
            }
            val fresh = NativeAccountCoordinator(bindings(), absent, { noNetwork() }, { true }, { it() }, {})
            try {
                for ((bad, reason) in held) {
                    val adoptedStore = object : VortxCheckpointStore {
                        var committed: String? = null
                        override fun read(scope: VortxAccountScope) = committed
                        override fun commit(scope: VortxAccountScope, snapshot: String) { committed = snapshot }
                    }
                    val adopting = NativeAccountCoordinator(bindings(), adoptedStore, { noNetwork() }, { true }, { it() }, {})
                    try {
                        assertTrue(adopting.applyDocument(account, bad) { true })
                        assertEquals(reason, adopting.session().heldLegacyReconciliation)
                        assertEquals("Native name", NativeProfileAccess { adopting.session() }.read().profiles.single().name)
                        assertEquals("native-only", NativeCatalogRepository { adopting.session() }.library().getOrThrow().items.single().id)
                        // The held delta was the only legacy action: nothing becomes this device's retained baseline.
                        assertFalse(adopting.session().read().state.has("legacyImportMaterial"))
                    } finally { adopting.retire() }
                }
                assertTrue(runCatching { fresh.applyDocument(account, unreceipted) { true } }.isFailure)
                assertNull(absent.committed)
                val unsafeImport = JSONObject(doc.toString())
                unsafeImport.getJSONObject("vortx").getJSONArray("addons").put(JSONObject()
                    .put("transportUrl", "https://fixture.invalid/manifest.json").put("manifest", JSONObject()
                        .put("id", "encoded-fixture").put("name", "Fixture").put("version", "1.0.0")
                        .put("description", java.util.Base64.getEncoder().encodeToString("{\"authKey\":\"fixture-only-secret\"}".toByteArray()))))
                assertTrue(runCatching { fresh.applyDocument(account, unsafeImport) { true } }.isFailure)
                assertNull(absent.committed)
                assertTrue(fresh.applyDocument(account, carrier) { true })
                assertEquals("Native name", NativeProfileAccess { fresh.session() }.read().profiles.single().name)
            } finally { fresh.retire() }
        } finally { runtime.retire(); directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun `real JNI causal legacy reconciliation preserves native fields and survives cold ancestor replay`() = runBlocking {
        assumeTrue("Requires reviewed reconciliation JNI", System.getenv("VORTX_JNI_SYNC") == "1"); load()
        val directory = Files.createTempDirectory(File("build").toPath(), "native-reconcile-jni-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val checkpoints = VortxEncryptedCheckpointStore(directory) { key }
        val account = SessionOwnerSnapshot.Account("00000000-0000-0000-0000-000000000123", 4)
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Baseline", avatar = "🍿", isOwner = true)
        val baseline = JSONObject().put("vortx", JSONObject().put("roster", JSONArray().put(owner.encode()))
            .put("rosterModified", 100).put("library", JSONArray()).put("addons", JSONArray()))
        fun coordinator() = NativeAccountCoordinator(bindings(), checkpoints, { noNetwork() }, { it == account }, { it() }, {})
        var runtime = coordinator()
        try {
            assertTrue(runtime.applyDocument(account, baseline) { true })
            val original = runtime.session().read().state.getJSONObject("legacyImportMaterial").toString()
            val pin = UserProfile.pinHash("1234", owner.id)
            NativeProfileAccess { runtime.session() }.save(owner.copy(pin = pin), false)
            val changed = JSONObject(baseline.toString()).also {
                it.getJSONObject("vortx").put("rosterModified", System.currentTimeMillis() / 1000 + 20)
                    .getJSONArray("roster").getJSONObject(0).put("name", "Legacy edit")
            }
            assertTrue(runtime.applyDocument(account, changed) { true })
            var profile = NativeProfileAccess { runtime.session() }.read().profiles.single()
            assertEquals("Legacy edit", profile.name); assertEquals(pin, profile.pin)
            assertEquals(original, runtime.session().read().state.getJSONObject("legacyImportMaterial").toString())
            val exported = JSONObject(changed.toString()).put("nativeSync", runtime.exportDocument(account)!!.nativeSync)
            runtime.retire(); runtime = coordinator()
            assertTrue(runtime.applyDocument(account, exported) { true })
            assertTrue(runtime.applyDocument(account, baseline) { true })
            profile = NativeProfileAccess { runtime.session() }.read().profiles.single()
            assertEquals("Legacy edit", profile.name); assertEquals(pin, profile.pin)
            val before = runtime.session().read().state.toString()
            val unclocked = JSONObject(changed.toString()).also { it.getJSONObject("vortx").getJSONArray("roster").getJSONObject(0).put("name", "Unclocked") }
            assertTrue(runtime.applyDocument(account, unclocked) { true })
            assertEquals("legacy_profile_edit/deletion_lacks_newer_representable_roster_clock", runtime.session().heldLegacyReconciliation)
            assertEquals(nativeFacts(before), nativeFacts(runtime.session().read().state.toString()))
            assertEquals(nativeFacts(before), nativeFacts(checkpoints.read(runtime.session().scope)))
        } finally { runtime.retire(); directory.listFiles()?.forEach { it.delete() }; directory.delete() }
    }

    @Test fun `real JNI parental catalog metadata embedded streams and pagination fail closed on missing certification`() = runBlocking {
        assumeTrue("Requires reviewed native JNI", System.getenv("VORTX_JNI_SYNC") == "1"); load()
        val requests = mutableListOf<JSONObject>()
        var firstPageBlocked = false
        var recertified = false
        var missingMeta = false
        fun meta(id: String) = JSONObject().put("id", id).put("type", "movie").put("name", id).also {
            if (id.startsWith("g")) it.put("certification", if (recertified) "R" else "G")
            if (id == "r") it.put("certification", "R")
            it.put("streams", JSONArray().put(JSONObject().put("url", "https://fixture.invalid/$id.mp4").put("name", "1080p")))
        }
        val transport = object : VortxResourceTransport {
            override fun makeCancellation() = object : VortxResourceCancellation { override fun cancel() {}; override fun close() {} }
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                val input = JSONObject(requestJson); val request = input.getJSONObject("request"); requests += request
                val content = when (request.getString("resource")) {
                    "catalog" -> JSONObject().put("metas", if (request.getJSONArray("extra").toString().contains("skip")) JSONArray().put(meta("g2"))
                        else if (firstPageBlocked) JSONArray().put(meta("r")).put(meta("u")) else JSONArray().put(meta("g")).put(meta("r")).put(meta("u")))
                    "meta" -> JSONObject().put("meta", if (missingMeta) JSONObject.NULL else meta(request.getString("id")).also {
                        if (request.getString("type") == "series") it.put("type", "series").put("videos", JSONArray()
                            .put(JSONObject().put("id", "g-series:1:1").put("title", "Episode").put("season", 1).put("episode", 1)))
                    })
                    "stream" -> JSONObject().put("streams", JSONArray().put(JSONObject().put("url", "https://fixture.invalid/unsafe.mp4").put("name", "CAM porn XXX")))
                    "subtitles" -> JSONObject().put("subtitles", JSONArray())
                    else -> error("Unexpected request")
                }
                return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId")).put("generation", input.getLong("generation"))
                    .put("request", request).put("cancelled", false).put("groups", JSONArray().put(JSONObject()
                        .put("addonId", input.getJSONArray("addons").getJSONObject(0).getString("id")).put("status", "ready").put("content", content))).toString()
            }
        }
        val store = object : VortxCheckpointStore {
            var state: String? = null
            override fun read(scope: VortxAccountScope) = state
            override fun commit(scope: VortxAccountScope, snapshot: String) { state = snapshot }
        }
        val scope = VortxAccountScope("parental-fixture", "owner")
        VortxNativeSession.open(scope, "Owner", bindings(), store, transport, allowNewAccount = true).use { session ->
            val manifest = JSONObject().put("id", "fixture").put("name", "Fixture").put("version", "1.0.0").put("types", JSONArray().put("movie").put("series"))
                .put("resources", JSONArray().put("catalog").put("meta").put("stream").put("subtitles"))
                .put("catalogs", JSONArray().put(JSONObject().put("type", "movie").put("id", "fixture").put("extra", JSONArray()
                    .put(JSONObject().put("name", "skip")).put(JSONObject().put("name", "search")))))
            session.dispatch(listOf(JSONObject().put("type", "install_addon").put("profileId", "owner").put("addon", JSONObject()
                .put("transportUrl", "https://fixture.invalid/manifest.json").put("manifest", manifest).put("flags", JSONObject().put("official", false).put("protected", false))),
                JSONObject("""{"type":"patch_profile","id":"owner","edits":[{"field":"kids","value":true}]}""")))
            val repo = NativeCatalogRepository { session }
            val row = repo.home().getOrThrow().last()
            assertEquals(listOf("g"), row.items.map { it.id })
            val generated = listOf(com.vortx.android.model.Catalog("client", "Client", listOf("g", "r", "u").map {
                MetaItem(it, MediaType.MOVIE, it)
            }))
            assertEquals(listOf("g"), repo.admitClientHomeRows(generated, repo.continueWatchingOwner()).getOrThrow().single().items.map { it.id })
            assertTrue(repo.admitClientHomeRows(generated, repo.continueWatchingOwner().copy(revision = -1)).isFailure)
            repo.loadHomeRowNextPage(row).getOrThrow()
            assertEquals("3", requests.last().getJSONArray("extra").getJSONArray(0).getString(1))
            assertEquals(listOf("g"), repo.discover().getOrThrow().items.map { it.id })
            assertEquals(listOf("g", "g2"), repo.discoverNextPage().getOrThrow().items.map { it.id })
            assertEquals("3", requests.last().getJSONArray("extra").getJSONArray(0).getString(1))
            assertEquals(listOf("g"), repo.search("fixture").getOrThrow().map { it.id })
            assertTrue(repo.meta(MediaType.MOVIE, "r").isFailure); assertTrue(repo.meta(MediaType.MOVIE, "u").isFailure)
            assertTrue(repo.streams(MediaType.MOVIE, "r").isFailure); assertTrue(repo.streams(MediaType.MOVIE, "u").isFailure)
            assertTrue(repo.subtitles(MediaType.MOVIE, "r").isFailure)
            assertTrue(repo.streams(MediaType.SERIES, "g-series", "foreign:1:1").isFailure)
            assertTrue(repo.streams(MediaType.MOVIE, "g", "foreign").isFailure)
            val groups = repo.streams(MediaType.MOVIE, "g").getOrThrow()
            assertEquals(listOf("https://fixture.invalid/g.mp4"), groups.flatMap { it.streams }.map { it.url })
            assertTrue(repo.resolveDirectLink("https://fixture.invalid/unknown.mp4", "Uncertified").isFailure)
            assertTrue(repo.resolveMagnet("a".repeat(40), "Uncertified").isFailure)
            firstPageBlocked = true
            val blocked = repo.home().getOrThrow().last()
            assertTrue(blocked.items.isEmpty()); assertTrue(blocked.hasNextPage)
            assertTrue(com.vortx.android.ui.components.showEmptyCatalogContinuation(blocked))
            assertFalse(com.vortx.android.ui.components.showEmptyCatalogContinuation(blocked, false))
            assertFalse(com.vortx.android.ui.components.showEmptyCatalogContinuation(row))
            repo.loadHomeRowNextPage(blocked).getOrThrow()
            assertEquals("2", requests.last().getJSONArray("extra").getJSONArray(0).getString(1))
            val policy = NativeCatalogRepository::class.java.getDeclaredMethod("policyPage", VortxResourceSnapshot::class.java,
                VortxNativeRead::class.java, String::class.java, List::class.java, java.util.UUID::class.java).also { it.isAccessible = true }
            for (blockedOutcome in listOf("R", "null")) {
                recertified = false; missingMeta = false
                repo.meta(MediaType.MOVIE, "g").getOrThrow()
                val read = session.read()
                // Deterministic scheduler interleaving: A has completed its transport load but has
                // not entered policyPage. B then publishes a blocked/null result in the SAME slot.
                val old = session.load("meta", read.owner, listOf(VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "g") to
                    listOf(VortxResourceAddon("https://fixture.invalid/manifest.json", "https://fixture.invalid/manifest.json", manifest.toString()))))
                recertified = blockedOutcome == "R"; missingMeta = blockedOutcome == "null"
                assertTrue(repo.meta(MediaType.MOVIE, "g").isFailure)
                assertTrue(repo.admitClientHomeRows(generated, repo.continueWatchingOwner()).getOrThrow().single().items.isEmpty())
                val stale = runCatching { policy.invoke(repo, old.single(), read, "meta", old, null) }.exceptionOrNull()
                assertTrue(stale is java.lang.reflect.InvocationTargetException && stale.cause is IllegalStateException)
                assertTrue(repo.admitClientHomeRows(generated, repo.continueWatchingOwner()).getOrThrow().single().items.isEmpty())
                assertNull(repo.peekMeta(MediaType.MOVIE, "g"))
            }
        }
    }

    @Test fun `account retirement during suspended projection never reports a successful native install`() = runBlocking {
        assumeTrue("Requires reviewed importer JNI", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        val account = SessionOwnerSnapshot.Account("00000000-0000-0000-0000-000000000123", 4)
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Owner", avatar = "star", isOwner = true)
        val doc = JSONObject().put("vortx", JSONObject().put("roster", JSONArray().put(owner.encode()))
            .put("rosterModified", 123.5).put("library", JSONArray()).put("addons", JSONArray()))
        for (mode in listOf("warm", "cold", "offline")) {
            var current = account
            var suspendProjection = false
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            val store = object : VortxCheckpointStore {
                var checkpoint: String? = null
                override fun read(scope: VortxAccountScope) = checkpoint
                override fun commit(scope: VortxAccountScope, snapshot: String) { checkpoint = snapshot }
                override fun discover(accountID: String) = checkpoint?.let { VortxAccountScope(accountID, owner.id) }
            }
            val runtime = NativeAccountCoordinator(bindings(), store, { noNetwork() }, { it == current }, { it() }, {
                if (suspendProjection) { entered.complete(Unit); release.await() }
            })
            try {
                assertTrue(runtime.applyDocument(account, doc) { account == current })
                val carrier = JSONObject(doc.toString()).put("nativeSync", runtime.exportDocument(account)!!.nativeSync)
                if (mode != "warm") runtime.retire()
                suspendProjection = true
                val applying = async(start = CoroutineStart.UNDISPATCHED) {
                    runCatching {
                        if (mode == "offline") runtime.reopenCheckpoint(account) { account == current }
                        else runtime.applyDocument(account, carrier) { account == current }
                    }
                }
                entered.await()
                current = account.copy(generation = 5)
                runtime.retire()
                release.complete(Unit)
                assertTrue(applying.await().isFailure)
                assertNull(runtime.exportDocument(account))
                assertTrue(runCatching { runtime.session() }.isFailure)
            } finally { release.complete(Unit); runtime.retire() }
        }
    }

    @Test fun `Xperience catalog request stays on original installed addon and owner`() = runBlocking {
        assumeTrue("Requires reviewed native-sync JNI; resource transport is a local fixture", System.getenv("VORTX_JNI_SYNC") == "1")
        load()
        val fixtureURL = listOf("https://one.fixture.invalid/manifest.json", "https://two.fixture.invalid/manifest.json")
        val calls = CopyOnWriteArrayList<List<String>>()
        class RequestCancellation : VortxResourceCancellation {
            val cancelCount = AtomicInteger()
            @Volatile var releaseGate: CountDownLatch? = null
            override fun cancel() {
                cancelCount.incrementAndGet()
                releaseGate?.countDown()
            }
            override fun close() = Unit
        }
        class Gate(val entered: CountDownLatch = CountDownLatch(1), val release: CountDownLatch = CountDownLatch(1)) {
            @Volatile var cancellation: VortxResourceCancellation? = null
        }
        val nextGate = AtomicReference<Gate?>(null)
        val activeGates = CopyOnWriteArrayList<Gate>()
        val transport = object : VortxResourceTransport {
            override fun makeCancellation() = RequestCancellation()
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
                val input = JSONObject(requestJson)
                val request = input.getJSONObject("request")
                val addons = input.getJSONArray("addons")
                calls += (0 until addons.length()).map { addons.getJSONObject(it).getString("transportUrl") }
                nextGate.getAndSet(null)?.let { gate ->
                    val token = cancellation as RequestCancellation
                    token.releaseGate = gate.release
                    gate.cancellation = token
                    activeGates += gate
                    gate.entered.countDown()
                    try { check(gate.release.await(5, TimeUnit.SECONDS)) { "Fixture transport timed out" } }
                    finally { activeGates.remove(gate) }
                }
                val groups = JSONArray((0 until addons.length()).map { index ->
                    JSONObject().put("addonId", addons.getJSONObject(index).getString("id"))
                        .put("status", "ready").put("content", JSONObject().put("metas", JSONArray()))
                })
                return JSONObject().put("kind", "resource_result").put("requestId", input.getString("requestId"))
                    .put("generation", input.getLong("generation")).put("request", request).put("cancelled", false)
                    .put("groups", groups).toString()
            }
        }
        val directory = Files.createTempDirectory(File("build").toPath(), "xperience-catalog-request-").toFile()
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        val scope = VortxAccountScope("xperience-request-fixture", "owner")
        try {
            VortxNativeSession.open(scope, "Owner", bindings(), store, transport, allowNewAccount = true).use { session ->
                val manifest = JSONObject().put("id", "org.example.catalogs").put("name", "Fixture catalogs")
                    .put("version", "1.0.0").put("types", JSONArray().put("movie"))
                    .put("resources", JSONArray().put("catalog"))
                    .put("catalogs", JSONArray().put(JSONObject().put("type", "movie").put("id", "popular")
                        .put("extra", JSONArray().put(JSONObject().put("name", "genre")))))
                session.dispatch(fixtureURL.map { url -> JSONObject().put("type", "install_addon").put("profileId", "owner")
                    .put("addon", JSONObject().put("transportUrl", url).put("manifest", manifest)
                        .put("flags", JSONObject().put("official", false).put("protected", false))) })
                val repository = NativeCatalogRepository { session }
                val source = XperienceCollections.parse("""[{"id":"collection","title":"Collection","folders":[{"id":"folder","title":"Folder","sources":[{"provider":"addon","addonId":"org.example.catalogs","type":"movie","catalogId":"popular","url":"https://untrusted.fixture.invalid/manifest.json"}]}]}]""".toByteArray(Charsets.UTF_8))
                    .collections.single().folders.single().sources.single()
                val secondSource = XperienceCollections.parse("""[{"id":"collection-2","title":"Collection 2","folders":[{"id":"folder-2","title":"Folder 2","sources":[{"provider":"addon","addonId":"org.example.catalogs","type":"movie","catalogId":"popular","genre":"Drama","url":"https://also-untrusted.fixture.invalid/manifest.json"}]}]}]""".toByteArray(Charsets.UTF_8))
                    .collections.single().folders.single().sources.single()
                val original = session.read()
                val consumerA = XperienceCatalogConsumerID.create()
                val consumerB = XperienceCatalogConsumerID.create()
                assertNotEquals(consumerA, consumerB)
                val candidates = session.withCurrentRead { current -> repository.xperienceCandidates(session, current).candidates }
                assertEquals(2, candidates.size)
                val ambiguous = repository.requestXperienceCatalog(session, original, source, consumerA).getOrThrow()
                assertTrue(ambiguous is XperienceCatalogRequestOutcome.Unresolved &&
                    ambiguous.resolution is XperienceAddonBinding.Resolution.Ambiguous)
                assertTrue(calls.isEmpty())

                val selected = candidates.single { it.canonicalTransport == fixtureURL.first() }
                val loaded = repository.requestXperienceCatalog(session, original, source, consumerA, selected.mapping).getOrThrow()
                assertTrue(loaded is XperienceCatalogRequestOutcome.Loaded)
                assertEquals(listOf(fixtureURL.first()), calls.single())
                val loadedPage = (loaded as XperienceCatalogRequestOutcome.Loaded).response
                assertEquals(VortxResourceRequest.Resource.CATALOG, loadedPage.request.resource)
                assertEquals("movie", loadedPage.request.type)
                assertEquals("popular", loadedPage.request.id)

                // The latch wait is on the test thread; each request runs on a worker dispatcher.
                // Cancelling consumer A must leave consumer B's same-source request and token intact.
                val gateA = Gate()
                nextGate.set(gateA)
                val requestA = async(Dispatchers.IO) {
                    repository.requestXperienceCatalog(session, original, source, consumerA, selected.mapping)
                }
                assertTrue(gateA.entered.await(5, TimeUnit.SECONDS))
                val tokenA = requireNotNull(gateA.cancellation) as RequestCancellation
                val gateB = Gate()
                nextGate.set(gateB)
                val requestB = async(Dispatchers.IO) {
                    repository.requestXperienceCatalog(session, original, source, consumerB, selected.mapping)
                }
                assertTrue(gateB.entered.await(5, TimeUnit.SECONDS))
                val tokenB = requireNotNull(gateB.cancellation) as RequestCancellation
                requestA.cancel()
                withTimeout(5_000) { requestA.join() }
                assertTrue(requestA.isCancelled)
                assertEquals(1, tokenA.cancelCount.get())
                assertEquals(0L, gateA.release.count)
                assertEquals(0, tokenB.cancelCount.get())
                assertEquals(1L, gateB.release.count)
                gateB.release.countDown()
                assertTrue(withTimeout(5_000) { requestB.await() }.getOrThrow() is XperienceCatalogRequestOutcome.Loaded)

                // A different source that resolves successfully under the same consumer ID replaces its prior load.
                val replacedGate = Gate()
                nextGate.set(replacedGate)
                val replaced = async(Dispatchers.IO) {
                    repository.requestXperienceCatalog(session, original, source, consumerA, selected.mapping)
                }
                assertTrue(replacedGate.entered.await(5, TimeUnit.SECONDS))
                val replacedToken = requireNotNull(replacedGate.cancellation) as RequestCancellation
                val replacementGate = Gate()
                nextGate.set(replacementGate)
                val replacement = async(Dispatchers.IO) {
                    repository.requestXperienceCatalog(session, original, secondSource, consumerA, selected.mapping)
                }
                assertTrue(replacementGate.entered.await(5, TimeUnit.SECONDS))
                val replacementToken = requireNotNull(replacementGate.cancellation) as RequestCancellation
                assertEquals(1, replacedToken.cancelCount.get())
                assertEquals(0L, replacedGate.release.count)
                assertEquals(0, replacementToken.cancelCount.get())
                replacementGate.release.countDown()
                assertTrue(withTimeout(5_000) { replacement.await() }.getOrThrow() is XperienceCatalogRequestOutcome.Loaded)
                assertTrue(withTimeout(5_000) { replaced.await() }.isFailure)

                val ownerRaceGate = Gate()
                nextGate.set(ownerRaceGate)
                val ownerRace = async(Dispatchers.IO) {
                    repository.requestXperienceCatalog(session, original, source, consumerA, selected.mapping)
                }
                assertTrue(ownerRaceGate.entered.await(5, TimeUnit.SECONDS))
                val ownerRaceToken = requireNotNull(ownerRaceGate.cancellation) as RequestCancellation
                val beforeDisable = session.read()
                session.dispatch(listOf(JSONObject().put("type", "patch_profile").put("id", "owner")
                    .put("edits", JSONArray().put(JSONObject().put("field", "disabledAddons")
                        .put("value", JSONArray().put(fixtureURL.first()))))), beforeDisable.owner)
                assertTrue(withTimeout(5_000) { ownerRace.await() }.isFailure)
                assertEquals(1, ownerRaceToken.cancelCount.get())
                assertEquals(0L, ownerRaceGate.release.count)
                val current = session.read()
                val staleMap = repository.requestXperienceCatalog(session, current, source, consumerA, selected.mapping).getOrThrow()
                assertTrue(staleMap is XperienceCatalogRequestOutcome.Unresolved &&
                    staleMap.resolution == XperienceAddonBinding.Resolution.MappingUnavailable)
                assertTrue(repository.requestXperienceCatalog(session, original, source, consumerA, selected.mapping).isFailure)
                val secondMapping = candidates.single { it.canonicalTransport == fixtureURL.last() }.mapping
                session.dispatch(listOf(JSONObject().put("type", "remove_addon").put("profileId", "owner")
                    .put("transportUrl", fixtureURL.last())), current.owner)
                val afterRemoval = session.read()
                val missing = repository.requestXperienceCatalog(session, afterRemoval, source, consumerA, secondMapping).getOrThrow()
                assertTrue(missing is XperienceCatalogRequestOutcome.Unresolved &&
                    missing.resolution == XperienceAddonBinding.Resolution.MappingUnavailable)
                val replacementURL = "https://replacement.fixture.invalid/manifest.json"
                session.dispatch(listOf(JSONObject().put("type", "install_addon").put("profileId", "owner")
                    .put("addon", JSONObject().put("transportUrl", replacementURL).put("manifest", manifest)
                        .put("flags", JSONObject().put("official", false).put("protected", false)))), afterRemoval.owner)
                val afterReplacement = session.read()
                val driftedMap = repository.requestXperienceCatalog(session, afterReplacement, source, consumerA, secondMapping).getOrThrow()
                assertTrue(driftedMap is XperienceCatalogRequestOutcome.Unresolved &&
                    driftedMap.resolution == XperienceAddonBinding.Resolution.MappingUnavailable)
                assertEquals(6, calls.size)

                session.dispatch(listOf(JSONObject().put("type", "add_profile").put("id", "guest").put("name", "Guest")), afterReplacement.owner)
                val beforeProfileSwitch = session.read()
                session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", "guest")), beforeProfileSwitch.owner)
                assertTrue(repository.requestXperienceCatalog(session, beforeProfileSwitch, source, consumerA, secondMapping).isFailure)
                assertEquals(6, calls.size)
            }
        } finally {
            activeGates.forEach { it.release.countDown() }
            nextGate.get()?.release?.countDown()
            directory.listFiles()?.forEach { it.delete() }
            directory.delete()
        }
    }

}
