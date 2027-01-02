package com.vortx.android.engine

import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.NativeAccountReadCapture
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.sync.SessionOwnerSnapshot
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

/** Opt-in REAL JNI tests. Require reviewed owner-history host cdylib; no network or device.
 * No raw-archive/credential/checkpoint authority claim: these synthetic verifiers accept checks.
 * A skipped test is NOT JNI proof. The coordinated native gate must require zero skips.
 */
class NativeOwnerHistoryJniTest {
    private val accept = NativeOwnerHistoryVerifier { bytes ->
        val kind = JSONObject(bytes.toString(Charsets.UTF_8)).getString("kind")
        check(kind == "full" || kind == "lease")
        true
    }
    private fun load() {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue("Set VORTX_JNI_LIBRARY to exact reviewed owner-history host cdylib", !path.isNullOrBlank())
        System.load(requireNotNull(path))
    }
    private fun snapshot(): ByteArray {
        val engine = VortxCore.nativeInitRuntime("""{"ownerId":"owner","ownerName":"Owner"}""")
        check(engine != 0L)
        try {
            check(JSONObject(requireNotNull(VortxCore.nativeDispatchJson(engine,
                """{"type":"bind_sync_scope","scope":"scope"}"""))).getBoolean("ok"))
            return requireNotNull(VortxCore.nativeGetStateJson(engine)).toByteArray(Charsets.UTF_8)
        } finally { VortxCore.nativeEngineFree(engine) }
    }
    private fun capture(handle: Long, verifier: NativeOwnerHistoryVerifier = accept): JSONObject =
        JSONObject(requireNotNull(VortxCore.nativeOwnerHistoryRequest(handle,
            """{"kind":"capture","profileId":"owner","authenticatedUid":"uid"}""".toByteArray(),
            7L, verifier)).toString(Charsets.UTF_8))

    @Test fun openForkRequestAndQuiescentCloseUseRealPrivateSessionProtocol() {
        load()
        val parent = VortxCore.nativeOwnerHistoryOpen(snapshot(), accept)
        assertTrue(parent > 0L)
        var child = 0L
        try {
            val before = capture(parent)
            assertEquals("capture", before.getString("kind"))
            val fence = before.getJSONObject("fence")
            child = VortxCore.nativeOwnerHistoryFork(parent, fence.toString().toByteArray(), accept)
            assertTrue(child > 0L); assertNotEquals(parent, child)
            val next = capture(child).getJSONObject("fence")
            assertNotEquals(fence.getString("instanceId"), next.getString("instanceId"))
            assertEquals(fence.getString("sourceSetWitnessId"), next.getString("sourceSetWitnessId"))
            assertEquals(before.toString(), capture(parent).toString())
            assertEquals(0L, VortxCore.nativeOwnerHistoryFork(child, fence.toString().toByteArray(), accept))
            assertNull(VortxCore.nativeOwnerHistoryRequest(parent, "{}".toByteArray(), -1, accept))
        } finally {
            if (child != 0L) assertTrue(VortxCore.nativeOwnerHistoryClose(child))
            assertTrue(VortxCore.nativeOwnerHistoryClose(parent))
        }
        assertFalse(VortxCore.nativeOwnerHistoryClose(parent))
        assertNull(VortxCore.nativeOwnerHistoryRequest(parent, "{}".toByteArray(), 7, accept))
    }

    @Test fun javaVerifierExceptionRejectsAndDoesNotRemainPendingOnThread() {
        load()
        val bytes = snapshot()
        assertEquals(0L, VortxCore.nativeOwnerHistoryOpen(bytes, NativeOwnerHistoryVerifier { false }))
        assertEquals(0L, VortxCore.nativeOwnerHistoryOpen(bytes, NativeOwnerHistoryVerifier {
            throw IllegalStateException("synthetic verifier rejection")
        }))
        val live = VortxCore.nativeOwnerHistoryOpen(bytes, accept)
        assertTrue(live > 0L)
        try {
            assertEquals("error", capture(live, NativeOwnerHistoryVerifier { false }).getString("kind"))
            assertEquals("error", capture(live, NativeOwnerHistoryVerifier {
                throw IllegalStateException("synthetic lease rejection")
            }).getString("kind"))
            assertEquals("capture", capture(live).getString("kind"))
        } finally { assertTrue(VortxCore.nativeOwnerHistoryClose(live)) }
    }

    @Test fun verifierReentryAndCloseRejectButStatelessCanonicalizerRemainsAvailable() {
        load()
        val live = VortxCore.nativeOwnerHistoryOpen(snapshot(), accept)
        assertTrue(live > 0L)
        var called = false
        try {
            val verifier = NativeOwnerHistoryVerifier {
                called = true
                assertNull(VortxCore.nativeOwnerHistoryRequest(live, "{}".toByteArray(), 7, accept))
                assertFalse(VortxCore.nativeOwnerHistoryClose(live))
                val canonical = requireNotNull(VortxCore.nativeOwnerHistoryCanonicalize("{}".toByteArray()))
                assertEquals("error", JSONObject(canonical.toString(Charsets.UTF_8)).getString("kind"))
                true
            }
            assertEquals("capture", capture(live, verifier).getString("kind"))
            assertTrue(called)
            assertEquals("capture", capture(live).getString("kind"))
        } finally { assertTrue(VortxCore.nativeOwnerHistoryClose(live)) }
    }

    @Test fun strictUtf8BoundsAndRealCanonicalReceiptAreEnforced() {
        load()
        // JNI strings use modified UTF-8. The byte-oriented verifier below uses strict UTF-8.
        val name = "Ren\u00e9e \uD83D\uDE80"
        val config = JSONObject().put("ownerId", "unicode").put("ownerName", name)
        val engine = VortxCore.nativeInitRuntime(config.toString())
        assertNotEquals(0L, engine)
        try {
            val state = JSONObject(requireNotNull(VortxCore.nativeGetStateJson(engine)))
            assertEquals(name, state.getJSONObject("roster").getJSONObject("profiles")
                .getJSONObject("unicode").getString("name"))
        } finally {
            VortxCore.nativeEngineFree(engine)
        }
        assertEquals(0L, VortxCore.nativeOwnerHistoryOpen(byteArrayOf(0xc0.toByte(), 0xaf.toByte()), accept))
        assertNull(VortxCore.nativeOwnerHistoryCanonicalize(byteArrayOf(0xed.toByte(), 0xa0.toByte(), 0x80.toByte())))
        assertNull(VortxCore.nativeOwnerHistoryCanonicalize(ByteArray(NativeOwnerHistoryRuntime.MAX_BYTES + 1) { 32 }))
        val evidence = JSONObject().put("schemaVersion", 1).put("scope", "scope")
            .put("ownerProfileId", "owner").put("profileId", "owner").put("verifiedStreamingUid", "uid")
            .put("sourceDocumentSha256", "a".repeat(64)).put("sourceArchiveSha256", "f".repeat(64))
            .put("library", JSONObject("""{"items":[],"intents":[]}"""))
            .put("watches", org.json.JSONArray()).put("identityLinks", org.json.JSONArray())
        fun canonical(json: String) = JSONObject(requireNotNull(
            VortxCore.nativeOwnerHistoryCanonicalize(json.toByteArray())).toString(Charsets.UTF_8))
        val compact = canonical(evidence.toString())
        assertEquals("owner_history_evidence", compact.getString("kind"))
        assertEquals(compact.toString(), canonical(evidence.toString(2)).toString())
        evidence.put("authKey", "synthetic-not-for-output")
        val rejected = canonical(evidence.toString())
        assertEquals("error", rejected.getString("kind"))
        assertFalse(rejected.toString().contains("synthetic-not-for-output"))
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun warmSchemaSixReceiveEncryptedColdReopenAndOrdinaryMutationUseRealJni() {
        load()
        // The test JVM must include the reviewed artifact directory in java.library.path.
        assertTrue("Production JNI loader must resolve the reviewed artifact", VortxCore.isAvailable())
        val accountId = "00000000-0000-0000-0000-000000000123"
        val owner = UserProfile.OWNER_ID
        val uid = "synthetic-owner-uid"
        val scope = VortxAccountScope("account.$accountId", owner)
        class OriginalAuthority : NativeOwnerHistoryAuthority {
            var active = true
            var checks = 0
            override fun <T> withActive(block: () -> T): T {
                check(active); checks++
                val result = block(); check(active); return result
            }
        }
        val authority = OriginalAuthority()
        val transport = object : VortxResourceTransport {
            override fun makeCancellation() = object : VortxResourceCancellation {
                override fun cancel() {}
                override fun close() {}
            }
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String =
                error("JNI integration must not load a resource or use the network")
        }
        val directory = java.nio.file.Files.createTempDirectory(java.io.File("build").toPath(),
            "owner-history-jni-session-").toFile()
        val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        val checkpointFile = java.io.File(directory, "native-state-v1-${scope.digest}.sealed")
        var notifications = 0
        fun playback(session: VortxNativeSession) = session.resolve(JSONObject()
            .put("kind", "profile_playback").put("profileId", owner))
        try {
            VortxNativeSession.open(scope, "Owner", VortxJniBindings, store, transport,
                allowNewAccount = true, ownerHistoryAuthority = authority).use {
                assertFalse(it.hasOwnerHistory())
            }
            val original = store.captureCheckpoint(scope)
            val plaintext = requireNotNull(original.plaintext)
            val ciphertext = checkpointFile.readBytes()

            // Only original upstream bytes are synthetic. Production replay/canonicalize/import
            // generate ALL evidence, receipt and wire attestations, without authored proof fields.
            val source = OHJson.Obj().set("schemaVersion", OHJson.literal("1"))
                .set("kind", OHJson.quote("vortx.owner-history.source/1"))
                .set("scope", OHJson.quote(scope.accountID)).set("ownerProfileId", OHJson.quote(owner))
                .set("profileId", OHJson.quote(owner)).set("verifiedStreamingUid", OHJson.quote(uid))
                .set("libraryResponseBase64", OHJson.quote(OHJson.b64(
                    """{"result":[{"_id":"historical","type":"movie","name":"Historical","state":{"timeOffset":1234,"duration":5000,"lastWatched":"2026-01-01T00:00:00.125Z","flaggedWatched":0}}]}""".toByteArray())))
                .set("addonsResponseBase64", OHJson.quote(OHJson.b64(
                    """{"result":{"addons":[]}}""".toByteArray()))).encoded()
            val archive = OHJson.Obj().set("schemaVersion", OHJson.literal("1"))
                .set("kind", OHJson.quote("vortx.owner-history.archive/1"))
                .set("sourceDocumentBase64", OHJson.quote(OHJson.b64(source)))
                .set("metadataEvidenceBase64", OHJson.literal("[]")).encoded()
            val replay = NativeOwnerHistorySources.replay(archive, scope, owner, uid, authority)
            val canonical = OHJson.Obj(requireNotNull(NativeOwnerHistoryJniBindings.canonicalize(replay)))
            assertEquals("owner_history_evidence", canonical.text("kind"))
            val receipt = canonical.raw("receipt")
            val sourceID = canonical.obj("receipt").text("sourceId")
            val parent = NativeOwnerHistoryRuntime.open(NativeOwnerHistoryJniBindings,
                plaintext.toByteArray(Charsets.UTF_8), accept)
            var child: NativeOwnerHistoryRuntime? = null
            lateinit var importedSnapshot: ByteArray
            lateinit var capturedBinding: ByteArray
            fun request(runtime: NativeOwnerHistoryRuntime, kind: String, fence: ByteArray? = null,
                        evidence: ByteArray? = null): OHJson.Obj {
                val body = OHJson.Obj().set("kind", OHJson.quote(kind))
                if (fence != null) body.set("fence", fence)
                if (kind == "capture") body.set("profileId", OHJson.quote(owner))
                    .set("authenticatedUid", OHJson.quote(uid))
                if (evidence != null) body.set("evidence", evidence)
                return OHJson.Obj(runtime.request(body.encoded(), 0, accept))
            }
            try {
                val parentCapture = request(parent, "capture")
                assertEquals("capture", parentCapture.text("kind"))
                val staged = parent.fork(parentCapture.raw("fence"), accept)
                child = staged
                val first = request(staged, "capture")
                capturedBinding = first.obj("fence").raw("binding")
                val imported = request(staged, "import", first.raw("fence"), canonical.raw("evidence"))
                assertEquals("source_candidate", imported.text("kind"))
                assertArrayEquals(OHJson.canonical(receipt), OHJson.canonical(imported.raw("receipt")))
                assertEquals("false", OHJson.utf8(imported.raw("durableAck")))
                val checkpoint = request(staged, "checkpoint", request(staged, "capture").raw("fence"))
                assertEquals("checkpoint", checkpoint.text("kind"))
                assertEquals("false", OHJson.utf8(checkpoint.raw("durableAck")))
                assertEquals("true", OHJson.utf8(checkpoint.raw("requiresCompleteArchiveEnvelope")))
                importedSnapshot = checkpoint.raw("state")
                assertEquals(6L, OHJson.integer(OHJson.Obj(importedSnapshot).obj("nativeSync").raw("schemaVersion")))
                assertTrue(OHJson.equal(parentCapture.encoded(), request(parent, "capture").encoded()))
            } finally {
                child?.let { assertTrue(it.close()) }
                assertTrue(parent.close())
            }

            // The journal references the actual canonical receipt and native captured binding.
            val entry = OHJson.Obj().set("archiveBase64", OHJson.quote(OHJson.b64(archive)))
                .set("receipt", receipt).set("capturedBinding", capturedBinding)
                .set("profileId", OHJson.quote(owner)).set("verifiedStreamingUid", OHJson.quote(uid))
            val journal = OHJson.Obj().set("kind", OHJson.quote(NativeOwnerHistorySources.JOURNAL))
                .set("schemaVersion", OHJson.literal("1")).set("scope", OHJson.quote(scope.accountID))
                .set("ownerProfileId", OHJson.quote(owner))
                .set("sources", OHJson.Obj().set(sourceID, entry.encoded()).encoded()).encoded()
            val local = OHJson.Obj().set("kind", OHJson.quote(NativeOwnerHistorySources.LOCAL))
                .set("journalBase64", OHJson.quote(OHJson.b64(journal)))
                .set("pending", OHJson.literal("{}")).encoded()
            NativeOwnerHistorySources.fromLocal(scope, local)
                .validate(importedSnapshot, NativeOwnerHistoryJniBindings, authority)
            val carrier = NativeOwnerHistorySources.carrier(local, scope, uid)
            val unknown = """{"wide":18446744073709551615,"zero":-0.0}""".toByteArray()
            val remote = NativeOwnerHistoryAccount(OHJson.Obj()
                .set("nativeSync", OHJson.Obj(importedSnapshot).raw("nativeSync"))
                .set(NativeOwnerHistoryAccount.ARCHIVE, carrier).set("future", unknown).encoded())
            remote.validateBudget(true)

            // A fresh coordinator must absorb a typed cold peer carrying legacy settings, then
            // send a real encrypted successor with the original settings still byte-identical.
            Dispatchers.setMain(UnconfinedTestDispatcher())
            val previousNotifications = NativeSettingsFence.queuedNotificationsForTest
            NativeSettingsFence.queuedNotificationsForTest = mutableListOf()
            try {
                runTest {
                    verifyNativeLegacyPreferenceRestore(accountId,
                        UserProfile(id = owner, name = "Owner", avatar = "star", isOwner = true), remote)
                    verifyStrandedColdPeerRecovery(accountId, scope, remote, transport)
                }
            } finally {
                NativeSettingsFence.queuedNotificationsForTest = previousNotifications
                Dispatchers.resetMain()
            }

            VortxNativeSession.openForOwnerHistoryTransfer(scope, original, VortxJniBindings, store,
                transport, onMutation = { notifications++ }, beforeOwnerChange = {},
                onProgressMutation = { notifications++ }, isAccountCurrent = { authority.active },
                authority = authority).use { warm ->
                assertEquals(plaintext, store.read(scope))
                assertFalse(warm.hasOwnerHistory())
                warm.receiveOwnerHistory(remote, authority, NativeOwnerHistoryJniBindings, remoteHost = null)
                assertTrue(warm.hasOwnerHistory()); assertFalse(warm.requiresRecovery())
                assertEquals(owner, warm.read().owner.profileID)
                assertEquals(0L, playback(warm).getJSONObject("watchedTitles").optLong("historical", 0))
                assertEquals(1234L, warm.resolve(JSONObject().put("kind", "resume_point")
                    .put("id", "historical")).getJSONObject("resume").getLong("offsetMs"))
                assertArrayEquals(unknown, NativeOwnerHistoryAccount(requireNotNull(warm.rawAccount())).raw("future"))
                assertEquals(0, notifications) // Receiving a peer must not echo a local mutation.
                assertTrue(runCatching { store.requireCurrentCheckpoint(scope, original) }.isFailure)
            }
            val typedCiphertext = checkpointFile.readBytes()
            assertFalse(ciphertext.contentEquals(typedCiphertext))
            assertFalse(typedCiphertext.toString(Charsets.UTF_8).contains(NativeOwnerHistoryCoordinator.ENVELOPE))
            assertFalse(typedCiphertext.toString(Charsets.UTF_8).contains(uid))
            assertTrue(runCatching { store.read(scope) }.isFailure) // No generic sidecar-stripping route.

            // A NEW Store decrypts the file: not a retained in-memory checkpoint shortcut.
            val coldStore = VortxEncryptedCheckpointStore(directory) { key }
            val coldRead = coldStore.captureCheckpoint(scope)
            val checkpoint = NativeOwnerHistoryCoordinator.decodeEnvelope(
                requireNotNull(coldRead.plaintext).toByteArray(Charsets.UTF_8), scope)
            assertArrayEquals(local, checkpoint.localArchive)
            VortxNativeSession.openOwnerHistory(scope, checkpoint, coldRead, VortxJniBindings,
                NativeOwnerHistoryJniBindings, coldStore, transport, authority,
                onMutation = { notifications++ }, beforeOwnerChange = {},
                onProgressMutation = { notifications++ }, isAccountCurrent = { authority.active }).use { cold ->
                assertTrue(cold.hasOwnerHistory()); assertFalse(cold.requiresRecovery())
                assertEquals(owner, cold.read().owner.profileID)
                val playlistID = "00000000-0000-0000-0000-000000000301"
                val playlistField = NativePlaylist.field(java.util.UUID.fromString(playlistID))
                val playlistValue = NativePlaylist.encodedValue(NativePlaylist.Document(playlistID, "Typed saved",
                    listOf(NativePlaylist.Entry("00000000-0000-0000-0000-000000000302",
                        "typed-history", "movie", "Typed saved title"))))
                val playlistOwner = cold.read().owner
                val receiptScope = cold.withPlaylistReceiptCapture { read, epoch -> read.owner to epoch }
                assertEquals(playlistOwner, receiptScope.first)
                assertTrue(cold.withPlaylistReceiptEpoch(receiptScope.first, receiptScope.second) { true })
                val playlistRevision = cold.playlistUpdates.value
                val beforeRejectedPlaylist = coldStore.captureCheckpoint(scope).plaintext

                // Revocation after candidate construction but before the typed commit conserves
                // both the authenticated checkpoint and the narrow playlist revision.
                val rejectedPlaylist = runCatching {
                    cold.dispatchBudgetedPlaylist(playlistOwner,
                        JSONObject().put(playlistField, playlistValue), beforeCommit = {
                            authority.active = false
                            check(authority.active) { "Synthetic original authority revoked" }
                        })
                }
                authority.active = true
                assertTrue(rejectedPlaylist.isFailure)
                assertEquals(beforeRejectedPlaylist, coldStore.captureCheckpoint(scope).plaintext)
                assertEquals(playlistRevision, cold.playlistUpdates.value)
                assertFalse(cold.requiresRecovery())

                cold.dispatchBudgetedPlaylist(playlistOwner,
                    JSONObject().put(playlistField, playlistValue), beforeCommit = {
                        check(authority.active)
                    })
                assertEquals(playlistRevision + 1, cold.playlistUpdates.value)
                assertEquals(playlistOwner, cold.read().owner) // Playlist clocks are not route authority.
                val playlistRegister = cold.read().state.getJSONObject("nativeHostPreferenceState")
                    .getJSONObject("document").getJSONObject("profiles")
                    .getJSONObject(NativeHostPreferences.canonicalProfileID(owner))
                    .getJSONObject("fields").getJSONObject(playlistField)
                assertTrue(NativeHostPreferences.equal(playlistRegister.get("value"), playlistValue))
                val playlistCheckpoint = NativeOwnerHistoryCoordinator.decodeEnvelope(
                    requireNotNull(coldStore.captureCheckpoint(scope).plaintext).toByteArray(Charsets.UTF_8), scope)
                val playlistCloudHost = JSONObject(OHJson.utf8(requireNotNull(
                    NativeOwnerHistoryAccount(playlistCheckpoint.accountBase).raw("nativeHostPreferences"))))
                val cloudRegister = playlistCloudHost.getJSONObject("profiles")
                    .getJSONObject(NativeHostPreferences.canonicalProfileID(owner))
                    .getJSONObject("fields").getJSONObject(playlistField)
                assertTrue(NativeHostPreferences.equal(cloudRegister.get("value"), playlistValue))
                assertEquals(1, notifications)

                val results = cold.dispatch(listOf(JSONObject().put("type", "mark_watched").put("metaId", "historical")),
                    verifyCandidate = { candidate ->
                        val staged = JSONObject(candidate.resolve(JSONObject().put("kind", "profile_playback")
                            .put("profileId", owner).toString()))
                        assertTrue(staged.getJSONObject("watchedTitles").getLong("historical") > 0)
                    })
                assertTrue(JSONObject(results.single()).getBoolean("ok"))
                assertTrue(playback(cold).getJSONObject("watchedTitles").getLong("historical") > 0)
                assertEquals(playlistRevision + 1, cold.playlistUpdates.value)
                assertEquals(2, notifications)
                val exported = NativeOwnerHistoryAccount(requireNotNull(cold.rawAccount()))
                assertArrayEquals(unknown, exported.raw("future"))
                assertArrayEquals(carrier, exported.raw(NativeOwnerHistoryAccount.ARCHIVE))
                NativeOwnerHistorySources.fromCarrier(scope, requireNotNull(exported.raw(NativeOwnerHistoryAccount.ARCHIVE)))
                    .validate(OHJson.Obj().set("nativeSync", requireNotNull(exported.raw("nativeSync"))).encoded(),
                        NativeOwnerHistoryJniBindings, authority)
                val persisted = NativeOwnerHistoryCoordinator.decodeEnvelope(
                    requireNotNull(coldStore.captureCheckpoint(scope).plaintext).toByteArray(Charsets.UTF_8), scope)
                assertArrayEquals(local, persisted.localArchive)
                assertArrayEquals(exported.encoded(), persisted.accountBase)
                assertTrue(runCatching { coldStore.requireCurrentCheckpoint(scope, coldRead) }.isFailure)

                // Reuse the genuine exported typed account, archive and host state. A same-profile
                // receive retires mutation revision but preserves the original read-only receipt.
                cold.receiveOwnerHistory(exported, authority, NativeOwnerHistoryJniBindings, remoteHost = playlistCloudHost)
                assertTrue(cold.hasOwnerHistory())
                assertFalse(cold.accepts(playlistOwner))
                assertFalse(cold.acceptsSourceOwner(playlistOwner))
                assertTrue(cold.acceptsMediaOwner(playlistOwner))
                assertTrue(cold.retainsPlaybackOwner(playlistOwner))
                val activeOwner = cold.read().owner
                assertTrue(cold.acceptsSourceOwner(activeOwner))
                assertTrue(cold.withPlaylistReceiptEpoch(receiptScope.first, receiptScope.second) { true })
                authority.active = false
                assertFalse(runCatching { cold.acceptsSourceOwner(activeOwner) }.getOrDefault(false))
                assertFalse(runCatching { cold.acceptsMediaOwner(playlistOwner) }.getOrDefault(false))
                assertTrue(runCatching { cold.playbackOwner() }.isFailure)
                assertTrue(runCatching {
                    cold.withPlaylistReceiptEpoch(receiptScope.first, receiptScope.second) { error("Retired account admitted") }
                }.exceptionOrNull()?.message == "Playlist receipt session unavailable")
                authority.active = true

                // An already published playlist snapshot must receive a narrow invalidation when
                // an unrelated checkpoint loses its original authority. The failed candidate is
                // not installed, its mutation callback is not acknowledged, and durable bytes are
                // conserved even though this Session now requires authenticated reopen.
                val publishedRegister = JSONObject(playlistRegister.toString())
                val beforeFailedCheckpoint = coldStore.captureCheckpoint(scope).plaintext
                val beforeFailureRevision = cold.playlistUpdates.value
                val failureOwner = cold.read().owner
                val failedCheckpoint = runCatching {
                    cold.dispatch(
                        listOf(JSONObject().put("type", "mark_watched").put("metaId", "failed-checkpoint")),
                        owner = failureOwner,
                        beforeCommit = { authority.active = false },
                    )
                }
                authority.active = true
                assertTrue(failedCheckpoint.isFailure)
                assertTrue(cold.requiresRecovery())
                assertFalse(cold.acceptsSourceOwner(failureOwner))
                assertTrue(runCatching { cold.playbackOwner() }.isFailure)
                assertEquals("Playlist receipt session unavailable", runCatching {
                    cold.withPlaylistReceiptEpoch(receiptScope.first, receiptScope.second) { error("Recovering receipt admitted") }
                }.exceptionOrNull()?.message)
                assertEquals(beforeFailureRevision + 1, cold.playlistUpdates.value)
                assertEquals(beforeFailedCheckpoint, coldStore.captureCheckpoint(scope).plaintext)
                assertEquals(2, notifications)
                assertTrue(runCatching {
                    cold.withCompleteAccountExportOwner(playlistOwner) { error("Stale target admitted") }
                }.isFailure)
                val conservedRegister = cold.read().state.getJSONObject("nativeHostPreferenceState")
                    .getJSONObject("document").getJSONObject("profiles")
                    .getJSONObject(NativeHostPreferences.canonicalProfileID(owner))
                    .getJSONObject("fields").getJSONObject(playlistField)
                assertTrue(NativeHostPreferences.equal(publishedRegister, conservedRegister))
            }
            assertTrue(authority.checks > 10)
        } finally {
            // Only this test's disposable directory is removed, never application storage.
            directory.listFiles()?.forEach { assertTrue(it.delete()) }
            assertTrue(directory.delete())
        }
    }

    private suspend fun verifyStrandedColdPeerRecovery(accountId: String, scope: VortxAccountScope,
        remote: NativeOwnerHistoryAccount, transport: VortxResourceTransport) {
        val directory = java.nio.file.Files.createTempDirectory(java.io.File("build").toPath(),
            "stranded-typed-restore-").toFile()
        val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val store = VortxEncryptedCheckpointStore(directory) { key }
        val account = SessionOwnerSnapshot.Account(accountId, 1L)
        val authority = object : NativeOwnerHistoryAuthority { override fun <T> withActive(block: () -> T): T = block() }
        val uid = NativeOwnerHistorySources.readOwnerUID(scope, requireNotNull(remote.raw(NativeOwnerHistoryAccount.ARCHIVE)))
        val rawPreferences = OHJson.literal(NativeHostPreferences.local(scope).toString())
        val prepared = NativeOwnerHistoryCoordinator.prepareColdPeer(scope,
            NativeOwnerHistoryCoordinator.Target(scope.ownerProfileID, uid), remote, rawPreferences,
            NativeOwnerHistoryJniBindings, authority, { NativeOwnerHistoryAccount(it).validateBudget(true) },
            { NativeOwnerHistorySessionAdapter.projection(scope, it) })
        val oldSnapshot = OHJson.Obj(prepared.snapshot)
        val oldLibraries = oldSnapshot.obj("libraries")
        val ownerLibrary = oldLibraries.raw(scope.ownerProfileID)
        oldLibraries.remove(scope.ownerProfileID)
        oldSnapshot.set("libraries", oldLibraries.encoded())
        val stranded = NativeOwnerHistoryCoordinator.Checkpoint(scope, oldSnapshot.encoded(),
            prepared.hostPreferences, prepared.localArchive, prepared.accountBase, uid)
        val strandedPlaintext = OHJson.utf8(stranded.envelope())
        var repairs = 0
        val trackingStore = object : VortxCheckpointStore by store {
            override fun compareAndCommitCheckpoint(scope: VortxAccountScope, expected: NativeCheckpointRead,
                snapshot: String): NativeCheckpointRead {
                if (expected.plaintext == strandedPlaintext) {
                    val next = NativeOwnerHistoryCoordinator.decodeEnvelope(snapshot.toByteArray(Charsets.UTF_8), scope)
                    assertArrayEquals(stranded.accountBase, next.accountBase)
                    assertArrayEquals(stranded.hostPreferences, next.hostPreferences)
                    assertArrayEquals(stranded.localArchive, next.localArchive)
                    assertEquals(stranded.readOwnerUID, next.readOwnerUID)
                    val nextState = OHJson.Obj(next.snapshot)
                    val nextLibraries = nextState.obj("libraries")
                    assertArrayEquals(ownerLibrary, nextLibraries.raw(scope.ownerProfileID))
                    nextLibraries.remove(scope.ownerProfileID)
                    assertArrayEquals(stranded.snapshot, nextState.set("libraries", nextLibraries.encoded()).encoded())
                    repairs++
                }
                return store.compareAndCommitCheckpoint(scope, expected, snapshot)
            }
        }
        val coordinator = NativeAccountCoordinator(VortxJniBindings, trackingStore, { transport },
            accountCurrent = { it == account }, dispose = { it() }, project = {},
            captureOwnAccountAdmission = { captured -> { action -> captured == account && action() } })
        try {
            store.compareAndCommitCheckpoint(scope, store.captureCheckpoint(scope), strandedPlaintext)
            assertNull(store.discover(scope.accountID)) // The old Beta 14 path had not published a locator.
            assertFalse(coordinator.reopenCheckpoint(account) { true })
            assertTrue(runCatching { coordinator.applyRawDocument(account, remote.encoded()) { true } }.isFailure)
            assertEquals(strandedPlaintext, store.captureCheckpoint(scope).plaintext)
            assertEquals(0, repairs)

            val read = NativeAccountReadCapture.fromAuthenticatedPull(account, 0L, account.id, account.generation,
                100L, remote.encoded())
            assertTrue(coordinator.applyRawDocument(account, read) { true })
            assertEquals(1, repairs)
            assertEquals(scope, store.discover(scope.accountID))
            assertEquals(scope.ownerProfileID, coordinator.session().read().owner.profileID)
            assertArrayEquals(remote.raw("future"), NativeOwnerHistoryAccount(requireNotNull(coordinator.session().rawAccount())).raw("future"))
            coordinator.retire()
            assertTrue(coordinator.reopenCheckpoint(account) { true })
            assertEquals(scope.ownerProfileID, coordinator.session().read().owner.profileID)
        } finally {
            coordinator.retire()
            assertTrue(directory.deleteRecursively())
        }
    }
}
