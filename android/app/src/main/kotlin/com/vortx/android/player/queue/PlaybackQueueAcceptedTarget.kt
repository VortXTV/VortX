package com.vortx.android.player.queue

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode

/** The accepted catalog/episode must still be the entry the viewer queued, never a nested title. */
internal object PlaybackQueueAcceptedTarget {
    fun fromDetail(metadata: MetaDetail, episode: Episode?, selectedID: String?): MetaItem? {
        if (selectedID != null && selectedID != episode?.id) return null
        if (episode != null && metadata.videos.singleOrNull { it.id == episode.id } != episode) return null
        val item = MetaItem(metadata.id, metadata.type, metadata.name,
            preferredEpisode = episode?.let { PreferredEpisode(it.season, it.episode, it.id) },
            liveAliases = metadata.liveAliases, liveSource = metadata.liveSource)
        return item.takeIf { canOpen(it, metadata) }
    }

    /** Check the loaded catalogue before Detail can substitute its primary episode or load sources. */
    fun canOpen(item: MetaItem, metadata: MetaDetail): Boolean {
        if (metadata.id != item.id || metadata.type != item.type || metadata.hasEpisodeChoices ||
            metadata.liveEvidence || metadata.queueBlocked) return false
        val hint = item.preferredEpisode ?: return item.type == MediaType.MOVIE || item.type == MediaType.SERIES
        if (item.type != MediaType.SERIES || hint.upNext) return false
        val row = metadata.videos.singleOrNull {
            it.season == hint.season && it.episode == hint.episode &&
                (hint.videoIdentity == null || it.id == hint.videoIdentity)
        } ?: return false
        return row.hasExplicitSeason && row.hasExplicitEpisode && row.id.isNotBlank() &&
            !row.queueBlocked && !row.shuffleBlocked && row.mayAutoAdvance() && metadata.videos.count { it.id == row.id } == 1
    }

    fun matches(entry: PlaybackQueueEntry, metadata: MetaDetail, selectedEpisodeId: String?, isTrailer: Boolean): Boolean {
        val item = entry.item
        if (isTrailer || !canOpen(item, metadata)) return false
        if (item.type == MediaType.MOVIE) return true
        if (selectedEpisodeId.isNullOrBlank()) return false
        val selected = metadata.videos.singleOrNull { it.id == selectedEpisodeId } ?: return false
        val hint = item.preferredEpisode ?: return fromDetail(metadata, selected, selectedEpisodeId) != null
        return selected.season == hint.season && selected.episode == hint.episode &&
            (hint.videoIdentity == null || selected.id == hint.videoIdentity)
    }
}
