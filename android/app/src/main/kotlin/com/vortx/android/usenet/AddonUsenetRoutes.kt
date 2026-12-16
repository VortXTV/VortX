package com.vortx.android.usenet

import android.content.Context
import com.vortx.android.debrid.DebridService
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
    val services: Set<DebridService> = DebridService.entries.toSet(),
) {
    val permitsCloudNzb get() = torBox && DebridService.TOR_BOX in services

    fun encode(): String {
        val nzb = listOf(addon, saved, torBox).joinToString("") { if (it) "1" else "0" }
        if (services == DebridService.entries.toSet()) return nzb
        return "v1:" + nzb + wireOrder.joinToString("") { if (it in services) "1" else "0" }
    }

    companion object {
        val blocked = AddonUsenetRoutes(false, false, false, emptySet())
        // Fixed storage order, independent of resolver preference and enum declaration order.
        private val wireOrder = listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID,
            DebridService.PREMIUMIZE, DebridService.TOR_BOX)

        fun decode(value: String?): AddonUsenetRoutes? {
            if (value == null) return AddonUsenetRoutes()
            val bits = when {
                value.length == 3 -> value // Existing per-install NZB choices.
                value.length == 10 && value.startsWith("v1:") -> value.substring(3)
                else -> return null
            }
            if (bits.any { it != '0' && it != '1' }) return null
            val allowed = if (bits.length == 3) DebridService.entries.toSet()
                else wireOrder.filterIndexed { i, _ -> bits[i + 3] == '1' }.toSet()
            return AddonUsenetRoutes(bits[0] == '1', bits[1] == '1', bits[2] == '1', allowed)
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
    fun admitsCloud() = routes.permitsCloudNzb && current()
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
        val routes = if (slot in uncertain) AddonUsenetRoutes.blocked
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
        return AddonUsenetSelection(slot, AddonUsenetRoutes.blocked, witness(slot),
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
        // empty on Android, so read this one slot directly and replace atomically.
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
                        when (Files.size(file)) {
                            3L, 10L -> Files.readAllBytes(file).toString(Charsets.US_ASCII)
                            else -> ""
                        }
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
