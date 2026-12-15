package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.ui.UiState

/** Only a viewer's selection on the Live surface can create this session-only route. */
internal class LiveChannelVisit(
    val vm: LiveViewModel,
    val owner: ContinueWatchingOwner,
    val generation: Long,
    val item: MetaItem,
    val board: UiState.Success<List<Catalog>>,
    val current: () -> Boolean,
)

/** An explicit navigation action. Resolution and source selection stay on the ordinary channel page. */
class LivePlayerChannel internal constructor(
    internal val forward: Boolean,
    internal val name: String,
    internal val from: MetaItem,
    internal val open: (() -> Unit) -> Unit,
)

internal fun Playable.isGuideChannel(item: MetaItem): Boolean =
    isLive && !isTrailer && playbackContext == null && downloadedPlaybackAdmission == null &&
        playbackLease == null && episodeTitle == null && item.isStation() && watchPartyVideoId == item.id

private fun MetaItem.isStation() = (type == MediaType.TV || type == MediaType.CHANNEL) &&
    id.isNotBlank() && name.isNotBlank() && preferredEpisode == null && continueWatchingAdmission == null &&
    continueWatchingUnavailableMessage == null

/** Retain guide order. A shared identifier from two providers cannot safely identify a station. */
internal fun liveNeighbours(rows: List<Catalog>, from: MetaItem): List<Pair<Boolean, MetaItem>> {
    if (!from.isStation()) return emptyList()
    val stations = linkedMapOf<Pair<MediaType, String>, Pair<String, MetaItem>>()
    val ambiguous = mutableSetOf<Pair<MediaType, String>>()
    for (row in rows) {
        val provider = LiveGuidePolicy.manifest(row)
        val stationRow = when (row.type?.lowercase()) {
            "tv", "channel", "channels", "live", "linear", "iptv" -> true
            else -> false
        }
        for (item in row.items) {
            val key = item.type to item.id
            if (!stationRow || provider == null || !item.isStation()) {
                ambiguous.add(key)
                continue
            }
            val first = stations.putIfAbsent(key, provider to item)
            if (first != null && first.first != provider) ambiguous.add(key)
        }
    }
    val keys = stations.keys.toList()
    val key = from.type to from.id
    val index = keys.indexOf(key)
    if (index < 0 || key in ambiguous) return emptyList()
    return listOf(-1, 1).mapNotNull { offset ->
        val target = keys.getOrNull(index + offset) ?: return@mapNotNull null
        if (target in ambiguous) return@mapNotNull null
        (offset > 0) to stations.getValue(target).second
    }
}
