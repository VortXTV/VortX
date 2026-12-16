package com.vortx.android.debrid

import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.AddonUsenetSelection
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/** A restriction on a native torrent source, never a Play grant. The NZB TorBox switch
 * remains independent. A retired installation cannot adopt a replacement policy. */
internal class TorrentInstallation(val selection: AddonUsenetSelection) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<TorrentInstallation>
    fun permits(service: DebridService) = service in selection.routes.services && selection.current()
}

private fun SourceInstallation.checked() =
    serviceRoutes?.takeIf { it.slot == usenetRouteSlot && it.current() }

internal fun StreamSource.permitsDebrid(service: DebridService): Boolean {
    val installation = sourceInstallation ?: return true // Standalone sources have no add-on settings.
    return installation.checked()?.routes?.services?.contains(service) == true
}

internal suspend fun <T> withTorrentInstallation(source: StreamSource?, action: suspend () -> T): T {
    val prior = currentCoroutineContext()[TorrentInstallation]
    val installation = source?.takeIf { it.isTorrent }?.sourceInstallation ?: return action()
    val selection = installation.checked() ?: throw DebridResolver.DebridException.OwnerChanged
    if (prior != null && prior.selection !== selection) throw DebridResolver.DebridException.OwnerChanged
    return withContext(TorrentInstallation(selection)) { action() }
}

/** Account cache badges are keyed by hash. Probe only the intersection of permissions
 * when the same hash appears in multiple installations, so a badge cannot cross routes.
 * An explicit playback selection still uses that one row's own policy. */
internal class TorrentProbeBatch(
    rows: List<StreamSource>, private val attached: () -> Boolean = { true },
) {
    private val allowed = linkedMapOf<String, Set<DebridService>>()
    private val captures = mutableSetOf<AddonUsenetSelection>()

    init {
        val all = DebridService.entries.toSet()
        val permissions = mutableMapOf<SourceInstallation, Set<DebridService>>()
        for (row in rows) {
            val hash = row.torrentRouteHash() ?: continue
            val installation = row.sourceInstallation
            val services = if (installation == null) all else permissions.getOrPut(installation) {
                val selection = installation.checked()
                if (selection != null) captures.add(selection)
                selection?.routes?.services.orEmpty()
            }
            val previous = allowed[hash]
            allowed[hash] = if (previous == null || previous == services) services else previous.intersect(services)
        }
    }

    fun isEmpty() = allowed.isEmpty()
    fun current() = attached() && captures.all { it.current() }
    fun hashes(service: DebridService): List<String> =
        if (current()) allowed.filterValues { service in it }.keys.toList() else emptyList()
    val requested: List<String> get() = allowed.keys.toList()
}
