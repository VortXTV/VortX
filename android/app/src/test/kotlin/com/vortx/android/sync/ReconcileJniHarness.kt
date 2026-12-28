package com.vortx.android.sync

import com.vortx.android.engine.AccountFileLocalPresence
import com.vortx.android.engine.NativeAccountCoordinator
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxCheckpointStore
import com.vortx.android.engine.VortxCore
import com.vortx.android.engine.VortxEncryptedCheckpointStore
import com.vortx.android.engine.VortxResourceCancellation
import com.vortx.android.engine.VortxResourceTransport
import com.vortx.android.engine.VortxRuntimeBindings
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.integrations.NativeProviderTestStore
import java.nio.file.Files
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue

/** The deployed reviewed JNI library, or a skipped test when the local gate is not enabled. */
internal fun reconcileJniBindings(): VortxRuntimeBindings {
    assumeTrue("Requires reviewed local JNI", System.getenv("VORTX_JNI_SYNC") == "1")
    System.load(requireNotNull(System.getenv("VORTX_JNI_LIBRARY")))
    return object : VortxRuntimeBindings {
        override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
        override fun hydrate(snapshot: String) = VortxCore.nativeInitFromStateJson(snapshot)
        override fun dispatch(handle: Long, action: String) = VortxCore.nativeDispatchJson(handle, action)
        override fun resolve(handle: Long, request: String) = VortxCore.nativeResolveJson(handle, request)
        override fun state(handle: Long) = VortxCore.nativeGetStateJson(handle)
        override fun delta(handle: Long) = VortxCore.nativeGetStateDeltaJson(handle)
        override fun free(handle: Long) = VortxCore.nativeEngineFree(handle)
    }
}

internal fun playedReconcileLibrary(count: Int): org.json.JSONArray {
    val rows = org.json.JSONArray()
    repeat(count) { index ->
        val id = "tt" + (1_000_000 + index)
        rows.put(JSONObject().put("id", id).put("type", "movie").put("name", "Film $index")
            .put("poster", "").put("v", id).put("t", 60)
            .put("d", 300).put("lastWatched", "2026-01-01T00:00:00.123Z"))
    }
    return rows
}

/**
 * One synthetic account backup. Like the deployed worker, an accepted PUT's ciphertext is stored and
 * served verbatim, so dashboard and peer bytes reach a device exactly as their writer produced them.
 */
internal class ReconcileBackupServer(original: ByteArray) {
    val key = ByteArray(32) { 31 }
    val account = VortXSyncManager.Account("00000000-0000-0000-0000-000000000123", "fixture@example.invalid", "Fixture", false)
    var revision = 40L
        private set
    private var stored: String = requireNotNull(VortXCrypto.sealDocument(key, original, account.id, revision, true))
    val accepted = mutableListOf<Long>()

    @Synchronized fun handle(method: String, body: JSONObject?): Pair<Int, JSONObject?> =
        if (method == "GET") 200 to JSONObject().put("version", revision).put("document", stored)
        else {
            val request = requireNotNull(body)
            val version = request.getLong("version")
            val base = if (request.isNull("baseRevision")) null else request.getLong("baseRevision")
            if (base == revision && version == BackupRevisionPolicy.next(base)) {
                requireNotNull(VortXCrypto.openDocument(key, request.getString("document"), account.id, version))
                revision = version
                stored = request.getString("document")
                accepted += version
                200 to JSONObject().put("accepted", true)
            } else 200 to JSONObject().put("accepted", false).put("version", revision)
        }

    @Synchronized fun plaintext(): ByteArray = requireNotNull(VortXCrypto.openDocument(key, stored, account.id, revision))
}

/**
 * A fresh, signed-out device with the real manager, coordinator and JNI kernel, talking to [server].
 * [lookup] is the direct named checkpoint key lookup this device's keystore answers with.
 */
@OptIn(ExperimentalCoroutinesApi::class)
internal class ReconcileJniDevice(private val server: ReconcileBackupServer,
                                  lookup: (VortxAccountScope) -> SecretKey?) : AutoCloseable {
    private val directory = Files.createTempDirectory("reconcile-device-").toFile()
    private val abi = reconcileJniBindings()
    private val disk = VortxEncryptedCheckpointStore(directory.resolve("local")) { SecretKeySpec(server.key, "AES") }
    private val store: VortxCheckpointStore = object : VortxCheckpointStore by disk {
        override fun inspectWebsiteRosterAbsence(scope: VortxAccountScope,
            readExistingKey: (VortxAccountScope) -> SecretKey?): AccountFileLocalPresence =
            disk.inspectWebsiteRosterAbsence(scope, lookup)
    }
    private val local = NativeAccountCoordinator(abi, store, { object : VortxResourceTransport {
        override fun makeCancellation(): VortxResourceCancellation = error("No provider network")
        override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("No provider network")
    } }, { it.id == server.account.id }, { it() }, {}, captureOwnAccountAdmission = { captured ->
        manager.captureLocalLibraryMutationAdmission()?.let { admission -> { action ->
            admission { manager.sessionOwnerSnapshot() == captured && action() }
        } }
    })
    val manager = VortXSyncManager(RevisionContext(), CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher()))
    private val providers = NativeProviderTestStore()
    private val password = "fixture-password"
    private val salt = ByteArray(16) { 23 }

    init {
        val master = VortXCrypto.masterKey(password, salt, VortXCrypto.MIN_ITERS)
        val wrapped = try { requireNotNull(VortXCrypto.seal(master, server.key)) } finally { master.fill(0) }
        val account = server.account
        manager.installSyncTestSeam(VortXSyncManager.Session("fixture-a", account, server.key), 0, transport = { method, path, body, _ ->
            when (path) {
                "/v1/auth/prelogin" -> 200 to JSONObject()
                    .put("kdfSalt", VortXCrypto.b64(salt)).put("kdfIters", VortXCrypto.MIN_ITERS)
                "/v1/auth/login" -> 200 to JSONObject().put("token", "fixture-b").put("wrappedKeyPassword", wrapped)
                    .put("account", JSONObject().put("id", account.id).put("email", account.email).put("username", account.username))
                "/v1/backup" -> server.handle(method, body)
                else -> error("Unexpected account path $path")
            }
        })
        manager.installSessionRestoreTestSeam(manager.currentSession())
        manager.installNativeGatewayTestSeam(local, providers)
        val durable = manager.javaClass.getDeclaredField("sessionState").apply { isAccessible = true }.get(manager)
        val persist: (VortXSyncManager.Session, Long) -> Boolean = { session, epoch ->
            manager.installSessionRestoreTestSeam(session, epoch); true
        }
        durable.javaClass.getDeclaredField("persist").apply { isAccessible = true }.set(durable, persist)
        val clear: (Long) -> Boolean = { epoch -> manager.installSessionRestoreTestSeam(null, epoch); true }
        durable.javaClass.getDeclaredField("clearDurably").apply { isAccessible = true }.set(durable, clear)
    }

    fun persistedAccount(scope: VortxAccountScope): JSONObject =
        JSONObject(requireNotNull(disk.captureCheckpoint(scope).plaintext))

    /** Sign out, then the real interactive sign-in and first-backup probe, as the reconcile card runs it. */
    suspend fun signInToExistingBackup(): PickerAccountSnapshot {
        assertTrue(manager.signOut())
        val completion = PickerAuthCompletion()
        assertEquals(VortXSyncManager.AuthResult.Ok, manager.signIn("fixture", password, totp = null, completion = completion))
        val signedIn = requireNotNull(completion.owner)
        assertEquals(VortXSyncManager.SignInReconcile.HAS_ACCOUNT_DATA, manager.reconcileAfterSignIn(signedIn))
        return signedIn
    }

    override fun close() {
        try { runBlocking { manager.cancelSyncTestWork() } } finally {
            try { local.retire() } finally { NativeProviderAccess.unbindForTest(); directory.deleteRecursively() }
        }
    }
}
