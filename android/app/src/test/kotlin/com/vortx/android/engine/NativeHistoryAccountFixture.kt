package com.vortx.android.engine

import com.vortx.android.sync.NativeAccountReadCapture
import com.vortx.android.sync.NativePlaylistAccountProducer
import com.vortx.android.sync.NativePlaylistAccountWrite
import com.vortx.android.sync.SessionOwnerSnapshot
import org.json.JSONObject

/** Local-only test mount, as in NativeXperienceWriteTest. No network, providers or device data. */
internal fun historyFixtureAccount(
    session: VortxNativeSession, store: VortxCheckpointStore, rawAccount: ByteArray? = null,
    provider: () -> JSONObject = { JSONObject() },
): NativeAccountCoordinator {
    val account = SessionOwnerSnapshot.Account("history-fixture", 1)
    val gateway = NativeAccountCoordinator(VortxJniBindings, store, { error("No network") },
        { it == account }, { it() }, {}, captureOwnAccountAdmission = { captured ->
            { operation -> captured == account && operation() }
        })
    val type = NativeAccountCoordinator::class.java.declaredClasses.single { it.simpleName == "Mounted" }
    val mount = type.declaredConstructors.single().apply { isAccessible = true }.newInstance(account, session)
    if (rawAccount != null) {
        val source = NativeAccountReadCapture.fromAuthenticatedPull(account, 1, account.id, account.generation, 1, rawAccount)
        type.getDeclaredMethod("retain", NativeAccountReadCapture::class.java, ByteArray::class.java)
            .apply { isAccessible = true }.invoke(mount, source, OHJson.Obj(rawAccount).raw("nativeSync"))
    }
    val field = NativeAccountCoordinator::class.java.getDeclaredField("mounted").apply { isAccessible = true }
    @Suppress("UNCHECKED_CAST")
    (field.get(gateway) as java.util.concurrent.atomic.AtomicReference<Any?>).set(mount)
    gateway.installPlaylistAccountProducer(NativePlaylistAccountProducer {
        object : NativePlaylistAccountWrite {
            override fun pendingGlobalValues() = JSONObject()
            override fun commitCandidate(raw: ByteArray, originalNativeProjection: ByteArray, candidateNative: ByteArray,
                candidateHost: ByteArray, commit: () -> Unit) {
                NativePlaylistAccountComposer.compose(raw, originalNativeProjection, candidateNative, candidateHost, provider())
                commit()
            }
            override fun commitPreparedCandidate(raw: ByteArray, prospectiveHost: ByteArray, commit: () -> Unit) {
                NativePlaylistAccountComposer.composePrepared(raw, prospectiveHost, provider())
                commit()
            }
            override fun close() {}
        }
    })
    return gateway
}
