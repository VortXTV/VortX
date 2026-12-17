package com.vortx.android.downloads

import com.vortx.android.home.ContinueWatchingAdmission
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken

/** A route into the ordinary Sources picker. It carries no previous source, position or transfer grant. */
internal class PeerReselection private constructor(
    val id: String,
    val type: MediaType,
    val episode: PreferredEpisode?,
    val stoppedId: String,
) {
    fun accepts(detail: MetaDetail?): Boolean {
        if (detail == null || detail.id != id || detail.type != type || detail.hasEpisodeChoices) return false
        val hint = episode ?: return type == MediaType.MOVIE
        val match = detail.videos.singleOrNull { it.id == hint.videoIdentity } ?: return false
        return match.season == hint.season && match.episode == hint.episode
    }

    /** Missing or changed metadata must never fall through to title recovery or a series' primary episode. */
    suspend fun resolve(routeId: String, routeType: MediaType, hint: PreferredEpisode?, current: () -> Boolean,
                        load: suspend () -> MetaDetail?): MetaDetail? {
        if (id != routeId || type != routeType || episode != hint || !current()) return null
        return load()?.takeIf { current() && accepts(it) }
    }

    companion object {
        fun supports(row: DownloadRecord): Boolean =
            row.remoteURL == PeerDownload.MARKER && row.isTorrent && row.transferGeneration == null &&
                (row.state == DownloadState.FAILED || row.state == DownloadState.PAUSED) &&
                row.serverOriginal == null && row.headers == null && row.representationETag == null &&
                row.debridOwnerIdentity == null && row.debridOwnerGeneration == null &&
                row.id.isNotBlank() && row.localFilename == "${row.id}.mp4" && DownloadReplacement.hasCatalogTarget(row)

        fun open(row: DownloadRecord, owner: PlaybackOwnerToken, viewer: DownloadedPolicyWitness): MetaItem? {
            fun current() = PlaybackOwnerEpoch.isCurrent(owner) && DownloadStore.record(row.id) === row
            if (!supports(row) || !current()) return null
            val hint = if (row.type == "series") PreferredEpisode(checkNotNull(row.season),
                checkNotNull(row.episode), row.videoId) else null
            val target = PeerReselection(row.contentId, MediaType.fromId(row.type), hint, row.id)
            val admission = ContinueWatchingAdmission(peerTarget = target) { current() && viewer.isCurrent() }
            if (!admission.isCurrent()) return null
            return MetaItem(target.id, target.type, row.name, preferredEpisode = hint, continueWatchingAdmission = admission)
        }
    }
}
