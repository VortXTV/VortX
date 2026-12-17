package com.vortx.android.mediaserver

import com.vortx.android.sync.SessionOwnerSnapshot
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Opaque local namespace only. Never write a plain account ID or reuse a legacy key. */
internal class MediaServerAccountKeys private constructor(private val namespace: String) {
    val metadata = "$namespace."
    val plexToken = "vortx.mediaserver.$namespace.plexAccount.token"
    fun token(id: UUID) = "vortx.mediaserver.$namespace.$id.token"
    fun backup(id: UUID) = "vortx.mediaserver.$namespace.$id.addRollback.previous"

    // This envelope is persisted only inside the encrypted token store. Plain metadata
    // cannot repoint a credential, even under the same account and local server UUID.
    private fun binding(record: MediaServerRecord): String {
        val identity = JSONArray().put(namespace).put(record.id.toString()).put(record.kind.wire)
            .put(record.userId).put(record.machineId ?: JSONObject.NULL).put(JSONArray(record.urls))
        return "v1." + digest(identity.toString()) + "."
    }

    val watchPrefix = "local.jellyfin.watch.$namespace."
    fun watchKey(record: MediaServerRecord, profile: String) =
        "$watchPrefix${record.id}." + digest(binding(record) + profile)

    fun boundCredential(record: MediaServerRecord, token: String) = binding(record) + token

    fun credentialFor(record: MediaServerRecord, stored: String?): String? {
        if (stored == null) return null
        val prefix = binding(record)
        return stored.takeIf { it.startsWith(prefix) }?.substring(prefix.length)?.takeIf { it.isNotEmpty() }
    }

    companion object {
        fun forOwner(owner: SessionOwnerSnapshot?): MediaServerAccountKeys? {
            val id = (owner as? SessionOwnerSnapshot.Account)?.id ?: return null
            val canonical = runCatching { UUID.fromString(id).toString() }.getOrNull() ?: return null
            if (!canonical.equals(id, ignoreCase = true)) return null
            return MediaServerAccountKeys(digest(canonical))
        }

        private fun digest(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
            .joinToString("") { "%02x".format(it) }
    }
}
