package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.TorrentRoutePlan
import com.vortx.android.debrid.torrentRouteHash
import com.vortx.android.engine.withBingeTransport
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.warm.episodeDeliveryLabels
import kotlinx.coroutines.CancellationException
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** One live panel/Previous gesture. An installed cloud route can read a held file,
 * never create a transfer or turn an instant link into a peer download. */
internal class EpisodePickAdmission(
    private val current: () -> Boolean,
    private val member: (StreamSource) -> Boolean,
    private val watchedPeer: Boolean,
    private val peerGrant: (StreamSource) -> (() -> Boolean)?,
    private val accountCurrent: (() -> Boolean)?,
    private val plan: () -> TorrentRoutePlan?,
) {
    enum class Route { DIRECT, CLOUD, PEER }

    // One gesture can rank many hashes. Reuse the account snapshot only while
    // its owner, profile, request, credentials and cache evidence are current.
    private var snapshot: TorrentRoutePlan? = null

    fun route(row: StreamSource): Route? {
        if (!current() || !member(row)) return null
        if (!row.isTorrent) return Route.DIRECT
        val hash = row.torrentRouteHash() ?: return null
        if (row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank()) return null
        if (watchedPeer && row.fileIdx != null && peerGrant(row) != null) return Route.PEER
        if (accountCurrent?.invoke() != true) return null
        val route = snapshot?.takeIf { it.isCurrent() } ?: plan()?.also { snapshot = it } ?: return null
        return Route.CLOUD.takeIf { route.isCurrent() && route.service(hash, row) != null }
    }

    suspend fun resolveHash(row: StreamSource, resolve: suspend () -> Result<Playable>): Result<Playable> {
        fun refused() = Result.failure<Playable>(CancellationException("Episode switch superseded"))
        return when (route(row)) {
            Route.PEER -> resolvePlaybackChoice(peerGrant(row) ?: return refused(), resolve)
            Route.CLOUD -> withBingeTransport(true) { resolvePlaybackChoice(null, resolve) }
            else -> refused()
        }
    }

    fun accepts(row: StreamSource, resolved: Playable): Boolean {
        val route = route(row) ?: return false
        if (resolved.isTorrent) {
            if (route != Route.PEER || !resolved.viaStreamingServer) return false
            // Only the resolver constructs these exact index routes. The add-on's own
            // row and the returned display name must still pass the episode check.
            val url = resolved.url.toHttpUrlOrNull() ?: return false
            val path = "/${row.torrentRouteHash()}/${row.fileIdx}"
            val selected = resolved.streamingServerRoute
            val indexed = if (selected != null) selected.permits(resolved.url) && resolved.url.endsWith(path)
                else url.host == "127.0.0.1" && resolved.url == "http://127.0.0.1:${url.port}$path"
            return indexed && member(row.copy(title = resolved.title))
        }
        val link = if (route == Route.CLOUD || row.isUsenet && row.url == null)
            resolved.url.toHttpUrlOrNull()?.episodeDeliveryLabels()?.toString() ?: resolved.url
        else resolved.url
        return member(row.copy(url = link, title = resolved.title))
    }
}
