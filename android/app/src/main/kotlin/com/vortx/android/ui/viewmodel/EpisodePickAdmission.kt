package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.TorrentRoutePlan
import com.vortx.android.debrid.torrentRouteHash
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.withBingeTransport
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.warm.episodeDeliveryLabels
import com.vortx.android.player.warm.episodeFileClaim
import com.vortx.android.sources.SourcePrefsSnapshot
import kotlinx.coroutines.CancellationException
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** A route is permission to ask the resolver for an existing file, never a play gesture. */
internal class EpisodeCloudRoutes(private val plan: () -> TorrentRoutePlan?) {
    private var snapshot: TorrentRoutePlan? = null

    private fun service(hash: String, row: StreamSource): DebridService? {
        if (row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank()) return null
        val route = snapshot?.takeIf { it.isCurrent() } ?: plan()?.also { snapshot = it } ?: return null
        return if (route.isCurrent()) route.service(hash, row) else null
    }

    fun allows(row: StreamSource) = row.torrentRouteHash()?.let { service(it, row) } != null

    fun confirms(row: StreamSource, evidence: DebridCacheEvidence): Boolean {
        if (evidence.eventRevision < 0 || row.accountConfirmedCacheRevision != evidence.eventRevision) return false
        val hash = row.torrentRouteHash() ?: return false
        val selected = service(hash, row) ?: return false
        return selected == evidence.torrentServices[hash] || selected in evidence.competing[hash].orEmpty()
    }
}

// The ordinary RD and AD paths require a submission gesture even when the transfer
// already exists. A current badge can justify a lookup only, on this row's own route.
internal fun StreamSource.heldUpNextPlan(plan: (String) -> TorrentRoutePlan?): TorrentRoutePlan? {
    val hash = torrentRouteHash() ?: return null
    if (sourceInstallation == null || nativePlaybackToken.isNullOrBlank() || !StreamRanking.hasCachedBadge(this)) return null
    val current = plan(hash)?.takeIf { it.isCurrent() } ?: return null
    return when (current.service(hash, this)) {
        DebridService.REAL_DEBRID, DebridService.ALL_DEBRID -> current
        else -> null // TorBox already looks for a finished transfer before asking to submit one.
    }
}

// Two unavailable cloud copies should not hide a directly playable successor. Try at
// most one extra admitted link, without skipping over the viewer's explicit order.
internal fun continueWatchingAttempts(rows: List<StreamSource>, upNext: Boolean, keepOrder: Boolean): List<StreamSource> {
    val first = rows.take(2)
    if (!upNext || rows.size <= 2 || first.any { !it.isTorrent }) return first
    val remaining = if (keepOrder) sequenceOf(rows[2]) else rows.asSequence().drop(2)
    val direct = remaining.firstOrNull { !it.isTorrent && !it.isUsenet && !it.isMediaServer && !it.url.isNullOrBlank() }
    return if (direct == null) first else first + direct
}

/** One live panel/Previous gesture. An installed cloud route can read a held file,
 * never create a transfer or turn an instant link into a peer download. */
internal class EpisodePickAdmission(
    private val current: () -> Boolean,
    private val member: (StreamSource) -> Boolean,
    private val watchedPeer: Boolean,
    private val peerGrant: (StreamSource) -> (() -> Boolean)?,
    private val accountCurrent: (() -> Boolean)?,
    plan: () -> TorrentRoutePlan?,
) {
    enum class Route { DIRECT, CLOUD, PEER }

    private val cloud = EpisodeCloudRoutes(plan)

    fun route(row: StreamSource): Route? {
        if (!current() || !member(row)) return null
        if (!row.isTorrent) return Route.DIRECT
        if (row.torrentRouteHash() == null) return null
        if (row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank()) return null
        if (watchedPeer && row.fileIdx != null && peerGrant(row) != null) return Route.PEER
        if (accountCurrent?.invoke() != true) return null
        return Route.CLOUD.takeIf { cloud.allows(row) }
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
        if (row.isUsenet) WatchedRelease.articlePick(row, resolved)?.let { return member(it) }
        val link = if (route == Route.CLOUD || row.isUsenet && row.url == null)
            resolved.url.toHttpUrlOrNull()?.episodeDeliveryLabels()?.toString() ?: resolved.url
        else resolved.url
        return member(row.copy(url = link, title = resolved.title))
    }
}

/** A presented cloud or Usenet file supplies order and audio intent only after normal admission. */
internal class EpisodePickOrder(
    private val watched: StreamSource,
    private val target: Episode,
    private val prefs: SourcePrefsSnapshot,
    intent: PlaybackAudioIntent?,
    private val catalogue: String? = null,
) {
    private val intent = intent?.takeIf {
        !prefs.preferredAudioOnly || prefs.audioLanguages.isEmpty() ||
            it.language in prefs.audioLanguages.mapNotNull(::playbackAudioLanguage)
    }
    private val expected = DebridResolver.Episode(target.season, target.episode)
    private fun numbered(row: StreamSource) = episodeFileClaim(row.filename ?: row.title, expected) == true
    private fun sameTeam(row: StreamSource) = WatchedRelease.samePickedTeam(watched, row)
    private class Pick(val row: StreamSource, val rank: Int, val cache: Int, val extra: Boolean, val learned: Boolean) {
        val size = WatchedRelease.episodeBytes(row)
        val height = StreamRanking.episodeFile(row).height
    }

    fun ordered(admitted: List<StreamSource>, pinned: Boolean): List<StreamSource> {
        val sparse = mutableListOf<StreamSource>()
        val keepOrder = pinned || prefs.useAddonOrder
        val watchedSize = WatchedRelease.episodeBytes(watched)
        val choices = admitted.mapNotNull { row ->
            val voice = WatchedRelease.upNextAudioRank(row, intent?.language, target, prefs) ?: return@mapNotNull null
            // Even a matching team tag on an unnumbered file can belong to a film.
            if (!numbered(row)) {
                if (voice != 2 && !WatchedRelease.requiresPickedNumber(watched)) sparse.add(row)
                return@mapNotNull null
            }
            val matches = sameTeam(row)
            if (voice == 2 && (!matches || prefs.preferredAudioOnly || intent?.role != PlaybackAudioIntent.Role.MAIN))
                return@mapNotNull null
            val rank = if (keepOrder && voice != 2) 0 else WatchedRelease.releasePreference(matches, voice)
            Pick(row, rank, if (keepOrder) 0 else WatchedRelease.cacheRank(row),
                WatchedRelease.supplement(row, target.title),
                !keepOrder && catalogue != null && !WatchedRelease.catalogueMember(row, catalogue))
        }
        val largest = choices.groupBy { it.height }.mapValues { (_, copies) -> copies.maxOf { it.size ?: 0L } }
        val previous = StreamRanking.episodeFile(watched).height
        fun short(pick: Pick): Boolean {
            val size = pick.size ?: return false
            val height = pick.height ?: return false
            val prior = watchedSize?.takeIf { previous == height }
            return WatchedRelease.shortEpisode(size, prior, largest[height] ?: 0L, sameTeam(pick.row))
        }
        val ordered = choices.sortedWith(WatchedRelease.memberOrder<Pick>(
            clip = { !pinned && it.extra }, short = { !pinned && short(it) },
            // A matching release team cannot outweigh a different series name.
            preference = { if (it.learned && !WatchedRelease.sameSeriesName(watched, it.row)) Int.MAX_VALUE else it.rank },
            unavailable = { it.cache > 0 },
        ).thenBy { it.learned })
            .map { it.row }
        return StreamRanking.knownDeadLast(ordered) + sparse
    }

    fun audioFor(row: StreamSource): PlaybackAudioIntent? {
        if (intent == null || !numbered(row)) return null
        if (intent.role != PlaybackAudioIntent.Role.MAIN) return intent
        return intent.copy(requireDecodedMain = true, allowOtherMain = !prefs.preferredAudioOnly && sameTeam(row))
    }
}
