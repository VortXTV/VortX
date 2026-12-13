package com.vortx.android.usenet

import android.content.Context
import com.vortx.android.engine.VortxNativeOwner
import java.io.File
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.security.MessageDigest
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/** Only restricts the existing route plan. A checked box never authorises a download. */
internal data class AddonUsenetRoutes(
    val addon: Boolean = true,
    val saved: Boolean = true,
    val torBox: Boolean = true,
) {
    fun encode() = listOf(addon, saved, torBox).joinToString("") { if (it) "1" else "0" }

    companion object {
        fun decode(value: String?): AddonUsenetRoutes? = when {
            value == null -> AddonUsenetRoutes()
            value.length != 3 || value.any { it != '0' && it != '1' } -> null
            else -> AddonUsenetRoutes(value[0] == '1', value[1] == '1', value[2] == '1')
        }
    }
}

/** Captured with the candidate, including the generation of this one profile/configuration. */
internal class AddonUsenetSelection(
    val slot: String,
    val routes: AddonUsenetRoutes,
    val current: () -> Boolean,
    val replacingDamagedRecord: Boolean = false,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<AddonUsenetSelection>
    fun admitsCloud() = routes.torBox && current()
    override fun toString() = "AddonUsenetSelection(<private>)"
}

/** Device-only. Neither configured manifests nor account names are preference keys or values. */
internal class AddonUsenetStore(
    private val read: (String) -> String?,
    private val write: (String, String) -> Boolean,
) {
    private val generations = mutableMapOf<String, Any>()

    private val uncertain = mutableSetOf<String>()

    /** Pin the tap before dispatching its disk read. A concurrent edit requires a new tap. */
    @Synchronized fun witness(slot: String): () -> Boolean {
        val generation = generations.getOrPut(slot) { Any() }
        return { synchronized(this) { generations[slot] === generation } }
    }

    @Synchronized fun capture(slot: String): AddonUsenetSelection? {
        val routes = if (slot in uncertain) AddonUsenetRoutes(false, false, false)
            else try { AddonUsenetRoutes.decode(read(slot)) } catch (_: Exception) { null }
        if (routes == null) {
            generations.remove(slot)
            return null
        }
        return AddonUsenetSelection(slot, routes, witness(slot))
    }

    // Only an explicit edit can replace malformed bytes. An I/O failure is never consent to reset.
    private fun damaged(slot: String) = try { AddonUsenetRoutes.decode(read(slot)) == null }
        catch (_: Exception) { false }

    @Synchronized fun edit(slot: String): AddonUsenetSelection? {
        capture(slot)?.let { return it }
        if (!damaged(slot)) return null
        return AddonUsenetSelection(slot, AddonUsenetRoutes(false, false, false), witness(slot),
            replacingDamagedRecord = true)
    }

    @Synchronized fun save(expected: AddonUsenetSelection, routes: AddonUsenetRoutes): Boolean {
        val slot = expected.slot
        if (!expected.current()) return false
        if (expected.replacingDamagedRecord) {
            if (!damaged(slot)) return false
        } else {
            if (capture(slot)?.routes != expected.routes) return false
            if (slot !in uncertain && expected.routes == routes) return true
        }
        // A failed write can still mutate storage. Bar this slot until an explicit, verified retry.
        generations.remove(slot)
        uncertain.add(slot)
        val verified = try { write(slot, routes.encode()) && read(slot) == routes.encode() }
            catch (_: Exception) { false }
        if (verified) uncertain.remove(slot)
        return verified
    }

    companion object {
        const val DIRECTORY = "vortx_usenet_routes"
        private var shared: AddonUsenetStore? = null

        @Synchronized fun instance(context: Context): AddonUsenetStore {
            shared?.let { return it }
            val app = context.applicationContext
            return files { app.filesDir }.also { shared = it }
        }

        // Only a known-absent record means default routes. A corrupt XML preference file can appear
        // empty on Android, so read the three bytes for this one slot directly and replace atomically.
        internal fun files(root: () -> File): AddonUsenetStore {
            fun target(slot: String): File {
                require(slot.length == 64 && slot.all { it in '0'..'9' || it in 'a'..'f' })
                return File(File(root(), DIRECTORY), slot)
            }
            return AddonUsenetStore({ slot ->
                val file = target(slot).toPath()
                when {
                    Files.notExists(file.parent, LinkOption.NOFOLLOW_LINKS) -> null
                    !Files.isDirectory(file.parent, LinkOption.NOFOLLOW_LINKS) -> error("Route directory unavailable")
                    Files.notExists(file, LinkOption.NOFOLLOW_LINKS) -> null
                    else -> {
                        check(Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS))
                        if (Files.size(file) != 3L) "" else Files.readAllBytes(file).toString(Charsets.US_ASCII)
                    }
                }
            }) { slot, value ->
                val file = target(slot).toPath()
                val directory = Files.createDirectories(file.parent)
                val pending = Files.createTempFile(directory, "route-", ".pending")
                try {
                    FileOutputStream(pending.toFile()).use { it.write(value.toByteArray(Charsets.US_ASCII)); it.fd.sync() }
                    Files.move(pending, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                    FileChannel.open(directory, StandardOpenOption.READ).use { it.force(true) }
                    true
                } finally { Files.deleteIfExists(pending) }
            }
        }

        /** installationId is the same SHA-256 of the exact configured transport as the resource bridge. */
        fun slot(owner: VortxNativeOwner, installationId: String): String {
            val bytes = (owner.scope.digest + "\u0000" + owner.profileID + "\u0000" + installationId).toByteArray()
            return MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") {
                (it.toInt() and 255).toString(16).padStart(2, '0')
            }
        }
    }
}
