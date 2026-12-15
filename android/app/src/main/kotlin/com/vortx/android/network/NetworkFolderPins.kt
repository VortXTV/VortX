package com.vortx.android.network

import com.vortx.android.security.PersistentCredentialAvailability
import com.vortx.android.security.PersistentCredentialSnapshot
import java.net.URI
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

private fun digest(vararg parts: String): String = MessageDigest.getInstance("SHA-256")
    .digest(parts.joinToString("") { "${it.length}:$it" }.toByteArray()).joinToString("") { "%02x".format(it) }

/** Stable storage scope, short-lived authority. An old tap cannot borrow a new login or picker selection. */
internal class NetworkFolderViewer private constructor(
    val tag: String,
    val current: () -> Boolean,
    val retained: () -> Boolean,
) {
    companion object {
        fun admit(owner: String?, profile: String?, kids: Boolean, pending: Boolean,
                  retained: (() -> Boolean)? = null, current: () -> Boolean): NetworkFolderViewer? {
            if (owner.isNullOrBlank() || profile.isNullOrBlank() || kids || pending || !current()) return null
            return NetworkFolderViewer(digest(owner, profile), current, retained ?: current)
        }
    }
}

/** Only an encoded relative folder path goes into the encrypted share record. No transport or login. */
internal class NetworkFolderPin private constructor(
    val viewer: NetworkFolderViewer,
    val share: NetworkShare,
    val relative: String,
    val label: String,
) {
    val url: String get() = share.url + relative

    companion object {
        fun from(viewer: NetworkFolderViewer, share: NetworkShare, url: String): NetworkFolderPin? {
            if (!share.url.endsWith('/') || !url.startsWith(share.url) || !url.endsWith('/')) return null
            val relative = url.substring(share.url.length)
            if (relative.isEmpty() || relative.length > 4096 || !NetworkSharePolicy.isInside(url, share.url)) return null
            val uri = runCatching { URI(relative) }.getOrNull() ?: return null
            if (uri.isAbsolute || uri.rawAuthority != null || uri.rawQuery != null || uri.rawFragment != null) return null
            val names = uri.path.removeSuffix("/").split('/')
            if (names.any { it.isBlank() || it.startsWith('.') }) return null
            return NetworkFolderPin(viewer, share, relative, names.last())
        }
    }
}

/** One encrypted record per saved share. Removing the share also forgets all of its viewers' pins. */
internal class NetworkFolderPins(
    private val mounted: () -> List<NetworkShare>,
    private val read: (Array<String>) -> PersistentCredentialSnapshot,
    private val replace: (Map<String, String?>, Map<String, String?>) -> Boolean,
) {
    private val edits = MutableStateFlow(0L)
    val changes = edits.asStateFlow()

    private fun live(share: NetworkShare): Boolean = mounted().singleOrNull { it.id == share.id } === share

    private class Record(val key: String, val before: String?, val data: JSONObject, val slot: String, val paths: List<String>)

    private fun record(viewer: NetworkFolderViewer, share: NetworkShare): Record? {
        if (!live(share)) return null
        val key = key(share.id)
        val snapshot = read(arrayOf(key))
        if (snapshot.availability != PersistentCredentialAvailability.AVAILABLE || key !in snapshot.values) return null
        val before = snapshot.values[key]
        val data = before?.let { runCatching { JSONObject(it) }.getOrNull() ?: return null } ?: JSONObject()
        val slot = digest(viewer.tag, share.id, share.name, share.kind.storageValue, share.url, share.username, share.addedAtMs.toString())
        val array = if (data.has(slot)) data.optJSONArray(slot) ?: return null else JSONArray()
        val paths = (0 until array.length()).map { array.opt(it) as? String ?: return null }
        return Record(key, before, data, slot, paths)
    }

    fun visible(viewer: NetworkFolderViewer): List<NetworkFolderPin> {
        if (!viewer.current()) return emptyList()
        val result = mounted().flatMap { share ->
            record(viewer, share)?.paths.orEmpty().distinct().mapNotNull {
                NetworkFolderPin.from(viewer, share, share.url + it)
            }
        }
        return result.takeIf { viewer.current() }.orEmpty()
    }

    fun permits(viewer: NetworkFolderViewer, pin: NetworkFolderPin): Boolean =
        viewer === pin.viewer && viewer.current() &&
            record(viewer, pin.share)?.paths?.contains(pin.relative) == true &&
            live(pin.share) && viewer.current()

    /** The confirmation belongs to the original viewer. Keep the share if either encrypted value is uncertain. */
    fun clearForRemoval(viewer: NetworkFolderViewer, share: NetworkShare, passwordKey: String): Boolean {
        if (!live(share) || !viewer.current()) return false
        val keys = arrayOf(key(share.id), passwordKey)
        val before = read(keys)
        if (before.availability != PersistentCredentialAvailability.AVAILABLE || before.values.keys != keys.toSet() ||
            !live(share) || !viewer.current() || !replace(before.values, keys.associateWith { null })) return false
        edits.value += 1
        return live(share) && viewer.current()
    }

    fun change(viewer: NetworkFolderViewer, share: NetworkShare, folder: String, listed: Boolean, save: Boolean): Boolean {
        if ((save && !listed) || !viewer.current()) return false
        val pin = NetworkFolderPin.from(viewer, share, folder) ?: return false
        val record = record(viewer, share) ?: return false
        if ((pin.relative in record.paths) == save) return false
        val next = if (save) listOf(pin.relative) + record.paths else record.paths - pin.relative
        if (next.isEmpty()) record.data.remove(record.slot) else record.data.put(record.slot, JSONArray(next))
        val replacement = record.data.takeIf { it.length() > 0 }?.toString()
        if (!live(share) || !viewer.current() ||
            !replace(mapOf(record.key to record.before), mapOf(record.key to replacement))) return false
        edits.value += 1
        return live(share) && viewer.current()
    }

    companion object {
        fun key(id: String) = "vortx.networkshare.${id.lowercase()}.folders"
    }
}
