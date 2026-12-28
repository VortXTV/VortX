package com.vortx.android.downloads

import android.content.SharedPreferences
import com.vortx.android.player.PlayerAuthority
import java.util.UUID

/** Sign-out changes the generation. Relinking changes the binding. Deletion destroys the random local grant. */
internal object OfflineOwnerKeys {
    private fun prefix(account: String) = "offline.owner.v1." + ServerDownloads.digest(account) + "."
    fun slot(account: String, generation: Long, profile: String) =
        prefix(account) + ServerDownloads.digest(generation.toString(), profile)

    fun retired(keys: Set<String>, account: String, generation: Long, adults: Set<String>): Set<String> {
        val keep = adults.mapTo(hashSetOf()) { slot(account, generation, it) }
        val prefix = prefix(account)
        return keys.filterTo(hashSetOf()) { it.startsWith(prefix) && it !in keep }
    }

    fun open(slot: String, binding: String, create: Boolean, read: (String) -> String?,
             write: (String, String) -> Boolean): String? {
        val nonce = read(slot) ?: if (!create) return null else UUID.randomUUID().toString().also {
            if (!write(slot, it) || read(slot) != it) return null
        }
        if (runCatching { UUID.fromString(nonce).toString() != nonce }.getOrDefault(true)) return null
        return ServerDownloads.digest(slot, binding, nonce)
    }
}

/** Only the current adult's opaque owner can unlock a player copy. A null lookup never creates a grant. */
internal class OfflineOwner private constructor(val key: String, val current: () -> Boolean) {
    companion object {
        @Volatile private var installed: OfflineOwner? = null
        fun currentKey(): String? = installed?.takeIf { it.current() }?.key

        @Synchronized fun capture(file: SharedPreferences, authority: PlayerAuthority, profile: String,
                                  create: Boolean): OfflineOwner? = runCatching {
            if (!authority.current()) return null
            val slot = OfflineOwnerKeys.slot(authority.account, authority.generation, profile)
            val key = OfflineOwnerKeys.open(slot, authority.slot, create, { file.getString(it, null) }) { name, value ->
                authority.current() && file.edit().putString(name, value).commit().also { saved ->
                    // SharedPreferences changes its in-memory view even when the disk write fails.
                    if (!saved) file.edit().remove(name).apply()
                }
            } ?: return null
            val nonce = file.getString(slot, null) ?: return null
            OfflineOwner(key) { runCatching { authority.current() && file.getString(slot, null) == nonce }.getOrDefault(false) }
                .takeIf { it.current() }?.also { installed = it }
        }.getOrNull()
    }
}

internal fun retainOfflineOwners(file: SharedPreferences, account: String, generation: Long, adults: Set<String>) {
    synchronized(OfflineOwner) {
        val retired = OfflineOwnerKeys.retired(file.all.keys, account, generation, adults)
        if (retired.isNotEmpty()) file.edit().apply { retired.forEach(::remove) }.commit()
    }
}
