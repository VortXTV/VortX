package com.vortx.android.debrid

import android.content.Context
import com.vortx.android.engine.nativeTorrentFallbackFileIndex
import com.vortx.android.model.StreamSource
import java.security.MessageDigest
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Device-only service ids, with no account names, keys, titles or hashes in the saved value. */
internal class TorrentCacheOrder(context: Context) {
    private val prefs by lazy { context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE) }

    fun read(owner: DebridOwnerToken, profile: String): List<DebridService> = try {
        decode(prefs.getString(slot(owner, profile), null))
    } catch (_: Exception) { standard }

    fun save(keys: DebridKeys, owner: DebridOwnerToken, profile: String, order: List<DebridService>,
             current: () -> Boolean): Boolean = try {
        val value = encode(order)
        keys.mutateCurrentOwner(owner) {
            if (!current()) return@mutateCurrentOwner false
            prefs.edit().putString(slot(owner, profile), value).apply()
            edits.value += 1
            current()
        }
    } catch (_: Exception) { false }

    companion object {
        const val PREFS_FILE = "vortx_torrent_order"
        // Real-Debrid no longer offers an instant cache probe. It remains a normal manual/default resolver.
        val standard = DebridService.entries.filterNot { it == DebridService.REAL_DEBRID }
        private val edits = MutableStateFlow(0L)
        val changes = edits.asStateFlow()

        fun slot(owner: DebridOwnerToken, profile: String): String {
            val scope = owner.scope.storageSuffix
            val bytes = (scope.length.toString() + ":" + scope + profile).toByteArray()
            return MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        }

        fun encode(order: List<DebridService>): String {
            require(order.size == standard.size && order.toSet() == standard.toSet())
            return order.joinToString(",") { it.id }
        }

        fun decode(value: String?): List<DebridService> {
            if (value == null || value.length > 96) return standard
            val ids = value.split(',')
            if (ids.size != standard.size || ids.toSet() != standard.map { it.id }.toSet()) return standard
            return ids.map { id -> standard.single { it.id == id } }
        }
    }
}

/** Merge only requested positive hashes. Never detach one service's files from its own hit. */
internal fun mergeTorrentCacheHits(
    requested: List<String>,
    replies: Map<DebridService, Map<String, List<DebridResolver.DebridFile>>>,
): Map<String, DebridCoordinator.CacheHit> {
    val wanted = requested.mapTo(hashSetOf()) { it.trim().lowercase() }
    val hits = linkedMapOf<String, DebridCoordinator.CacheHit>()
    for (service in TorrentCacheOrder.standard) {
        for ((hash, files) in replies[service].orEmpty()) {
            if (hash !in wanted || files.isEmpty()) continue
            val existing = hits[hash]
            hits[hash] = existing?.copy(confirmed = existing.confirmed + service)
                ?: DebridCoordinator.CacheHit(service, files)
        }
    }
    return hits
}

internal fun preferredTorrentService(
    configured: List<DebridService>,
    confirmed: Set<DebridService>,
    priority: List<DebridService>,
): DebridService? {
    val competing = TorrentCacheOrder.standard.filter { it in configured && it in confirmed }
    return if (competing.size < 2) null else priority.firstOrNull { it in competing }
}

private val torrentHash = Regex("[0-9a-f]{40}")
internal fun StreamSource.torrentRouteHash(): String? {
    if (!isTorrent || isUsenet || isMediaServer || isYouTubeTrailer || url != null || externalUrl != null) return null
    if (fileIdx != null && fileIdx < 0) return null
    return infoHash?.lowercase()?.takeIf(torrentHash::matches)
}

/** A route preference narrows a pre-existing deliberate Play. It carries no grant or network material. */
internal class TorrentRoutePreference(
    val service: DebridService,
    val owner: DebridOwnerToken,
    val revision: Long,
    val profile: String,
    val hash: String,
    val current: () -> Boolean,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<TorrentRoutePreference>

    fun accepts(liveOwner: DebridOwnerToken, liveRevision: Long, liveProfile: String?, liveHash: String) =
        owner == liveOwner && revision >= 0 && revision == liveRevision && profile == liveProfile &&
            hash == liveHash.lowercase() && current()
}

/** One immutable observation for the whole list. No vault read per displayed row. */
internal class TorrentRoutePlan(
    private val configured: List<DebridService>,
    private val confirmed: Map<String, Set<DebridService>>,
    private val order: List<DebridService>,
    private val isEpisode: Boolean,
    private val peerRoute: () -> PeerRoute?,
    private val current: () -> Boolean,
) {
    enum class PeerRoute(val label: String) {
        SELECTED("Selected streaming server"),
        EMBEDDED("On-device P2P"),
        DISABLED("Torrent streaming disabled"),
    }

    fun isCurrent() = current()
    private fun permitted(source: StreamSource?) = if (source?.sourceInstallation == null) configured
        else configured.filter { source.permitsDebrid(it) }
    fun preferred(hash: String, source: StreamSource? = null) =
        preferredTorrentService(permitted(source), confirmed[hash].orEmpty(), order)
    fun service(hash: String, source: StreamSource? = null): DebridService? =
        preferred(hash, source) ?: permitted(source).firstOrNull()
    fun label(source: StreamSource): String? {
        val hash = source.torrentRouteHash() ?: return null
        if (!current()) return null
        val service = service(hash, source)
        if (service != null) return "Via " + service.displayName + " account"
        if (configured.isNotEmpty()) return null
        // Match AndroidNativePlaybackResolver. A debrid service can select an episode inside a
        // season pack, whereas a streaming server must have the exact episode file index.
        if (nativeTorrentFallbackFileIndex(source.fileIdx, isEpisode) == null) return null
        return peerRoute()?.label?.takeIf { current() }
    }
}
