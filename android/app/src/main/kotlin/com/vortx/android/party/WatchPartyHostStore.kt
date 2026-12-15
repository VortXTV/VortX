package com.vortx.android.party

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import com.vortx.android.sync.SessionOwnerSnapshot
import java.io.DataInputStream
import java.io.File
import java.io.FileNotFoundException
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal const val PARTY_DAY_MS = 86_400_000L

/** One host reservation per installation. It grants no membership or authority without fresh sign-in. */
internal class WatchPartyHostStore(
    private val scope: CoroutineScope,
    private val disk: Disk? = null,
    private val wallTime: () -> Long = System::currentTimeMillis,
) {
    class Ticket(val handle: String, val expiresAtMs: Long, val binding: String) {
        init {
            require(WatchPartyWire.opaque(handle, 32, 32) && WatchPartyWire.opaque(binding, 43, 43))
            require(expiresAtMs in 1..MAX_SAFE_INTEGER)
        }
        override fun toString() = "PartyHostReservation(redacted)"
    }
    interface Disk {
        fun read(scope: String): Ticket?
        fun write(scope: String, ticket: Ticket)
        fun clear()
    }

    private fun Disk.clearAfterFailure() {
        try { clear() } catch (_: Exception) { /* fail closed if private storage is unavailable */ }
    }

    private val diskLock = Mutex()
    private var initialized = false
    private var accountScope: String? = null
    private var ticket: Ticket? = null
    private var expiry: Job? = null
    @Volatile private var revision = Any()

    private fun digest(value: String): String = WatchPartyWire.encodeUrl(
        MessageDigest.getInstance("SHA-256").digest("vortx/watch-party/host/305\n$value".toByteArray()))
    private fun account(id: String, epoch: Long) = digest("account\n$id\n$epoch")
    private fun binding(viewer: WatchPartyOwnerStamp) =
        digest("viewer\n${viewer.accountId}\n${viewer.profileId}\n${viewer.titleToken}")

    /** Called by the app's account observer, including when no player is mounted. */
    @Synchronized fun follow(owner: SessionOwnerSnapshot?) {
        if (owner == null || owner is SessionOwnerSnapshot.UnknownOrUnavailable) return
        val current = (owner as? SessionOwnerSnapshot.Account)?.let { account(it.id, it.generation) }
        if (initialized && accountScope == current) return
        val first = !initialized
        initialized = true
        accountScope = current
        if (!first || current == null) {
            replace(null)
            return
        }
        val backend = disk ?: return
        val mark = revision
        scope.launch {
            diskLock.withLock {
                if (revision !== mark) return@withLock
                val loaded = try { backend.read(current) } catch (_: Exception) {
                    backend.clearAfterFailure()
                    null
                }
                synchronized(this@WatchPartyHostStore) {
                    if (mark === revision && loaded != null) {
                        if (loaded.expiresAtMs <= wallTime()) replace(null) else replace(loaded, persist = false)
                    }
                }
            }
        }
    }

    @Synchronized fun save(viewer: WatchPartyOwnerStamp, handle: String, expiresAtMs: Long): Ticket? {
        val owner = account(viewer.accountId, viewer.ownerEpoch)
        if (initialized && owner != accountScope) return null
        require(expiresAtMs > wallTime())
        val value = Ticket(handle, expiresAtMs, binding(viewer))
        initialized = true
        accountScope = owner
        replace(value)
        return value
    }

    @Synchronized fun find(viewer: WatchPartyOwnerStamp): Ticket? {
        val value = ticket ?: return null
        if (wallTime() >= value.expiresAtMs) {
            replace(null)
            return null
        }
        return value.takeIf {
            accountScope == account(viewer.accountId, viewer.ownerEpoch) && value.binding == binding(viewer)
        }
    }

    @Synchronized fun forget(expected: Ticket?) {
        if (expected != null && expected === ticket) replace(null)
    }

    private fun replace(next: Ticket?, persist: Boolean = true) {
        val mark = Any()
        revision = mark
        ticket = next
        expiry?.cancel()
        expiry = next?.let {
            scope.launch {
                delay((it.expiresAtMs - wallTime()).coerceIn(0L, PARTY_DAY_MS))
                forget(it)
            }
        }
        val backend = disk ?: return
        val owner = accountScope
        if (persist) scope.launch {
            diskLock.withLock {
                if (revision !== mark) return@withLock
                // A failed write leaves only this process's new reservation, never its old disk copy.
                try {
                    if (next == null || owner == null) backend.clear() else backend.write(owner, next)
                } catch (_: Exception) {
                    backend.clearAfterFailure()
                }
            }
        }
    }
}

/** Fixed-size payload. No room id, title, invitation, transport capability, or room key. */
internal object WatchPartyHostSeal {
    private const val CLEAR_SIZE = 8 + 32 + 43
    const val SIZE = 12 + CLEAR_SIZE + 16

    fun seal(scope: String, key: SecretKey, ticket: WatchPartyHostStore.Ticket): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        require(cipher.iv.size == 12)
        cipher.updateAAD(scope.toByteArray())
        val clear = ByteBuffer.allocate(CLEAR_SIZE).putLong(ticket.expiresAtMs)
            .put(ticket.handle.toByteArray()).put(ticket.binding.toByteArray()).array()
        return try { cipher.iv + cipher.doFinal(clear) } finally { clear.fill(0) }
    }

    fun open(scope: String, key: SecretKey, bytes: ByteArray): WatchPartyHostStore.Ticket {
        require(bytes.size == SIZE)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(scope.toByteArray())
        val clear = cipher.doFinal(bytes, 12, bytes.size - 12)
        return try {
            WatchPartyHostStore.Ticket(String(clear, 8, 32, Charsets.US_ASCII), ByteBuffer.wrap(clear).long,
                String(clear, 40, 43, Charsets.US_ASCII))
        } finally { clear.fill(0) }
    }
}

/** Same Keystore-backed GCM and no-backup boundary as native checkpoints, with a separate alias. */
internal class WatchPartyHostFile(noBackup: File) : WatchPartyHostStore.Disk {
    private val file = AtomicFile(File(noBackup, "watch-party-host-305.sealed"))
    private val alias = "vortx-watch-party-host-305"

    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (store.containsAlias(alias)) return requireNotNull(store.getKey(alias, null) as? SecretKey)
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).setKeySize(256).build())
            generateKey()
        }
    }

    override fun read(scope: String): WatchPartyHostStore.Ticket? {
        val stream = try { file.openRead() } catch (_: FileNotFoundException) { return null }
        val bytes = ByteArray(WatchPartyHostSeal.SIZE)
        DataInputStream(stream).use { it.readFully(bytes); require(it.read() == -1) }
        return WatchPartyHostSeal.open(scope, key(false), bytes)
    }

    override fun write(scope: String, ticket: WatchPartyHostStore.Ticket) {
        val bytes = WatchPartyHostSeal.seal(scope, key(true), ticket)
        val out = file.startWrite()
        try {
            out.write(bytes)
            file.finishWrite(out)
        } catch (error: Exception) {
            file.failWrite(out)
            throw error
        }
    }

    override fun clear() = file.delete()
}
