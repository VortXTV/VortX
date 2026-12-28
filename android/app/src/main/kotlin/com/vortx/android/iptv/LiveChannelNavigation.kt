package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.PlayerState
import com.vortx.android.player.hasPlaybackReceipt
import com.vortx.android.ui.UiState

/** Only a viewer's selection on the Live surface can create this session-only route. */
internal class LiveChannelVisit(
    val vm: LiveViewModel,
    val owner: ContinueWatchingOwner,
    val generation: Long,
    val item: MetaItem,
    val board: UiState.Success<List<Catalog>>,
    val station: LiveStationSelection,
    val current: () -> Boolean,
) {
    var recorded = false
    fun forRoute(generation: Long) = LiveChannelVisit(vm, owner, generation, item, board, station, current)
    fun selectionFor(route: Long, target: MetaItem): LiveStationSelection? =
        station.takeIf { generation == route && (item.type == MediaType.TV || item.type == MediaType.CHANNEL) &&
            target.type == item.type && target.id == item.id }
}

/** A Live tap can narrow the enabled registry. It can never add a provider or outlive its board. */
class LiveStationSelection internal constructor(
    private val owner: ContinueWatchingOwner,
    internal val channel: LiveGuideChannel,
    private val onBoard: () -> Boolean,
) {
    internal val exclusive = !channel.legacyAllowed
    internal fun belongsTo(catalog: Catalog) = LiveGuidePolicy.listingBase(catalog) == channel.addonBase
    internal fun current(expected: ContinueWatchingOwner, type: MediaType, id: String) =
        expected == owner && channel.type == type.id && id == channel.id && onBoard()

    internal fun <T> providers(enabled: List<T>, expected: ContinueWatchingOwner, type: MediaType,
                               id: String, transport: (T) -> String): List<T> {
        if (!current(expected, type, id)) return emptyList()
        val selected = enabled.singleOrNull { transport(it) == channel.addonBase } ?: return emptyList()
        return if (exclusive) listOf(selected) else enabled
    }
}

/** The current station can have no neighbours. Recomposition and decoder retries share its visit. */
class LivePlayerChannels internal constructor(
    internal val visit: LiveChannelVisit,
    internal val steps: List<LivePlayerChannel>,
    private val live: LiveTVPreferences,
    private val original: LiveTVPreferences.State,
    private val mounted: () -> Boolean,
) {
    internal fun confirmPlayback(playable: Playable, state: PlayerState) {
        if (visit.recorded || !state.hasPlaybackReceipt() || !playable.isGuideChannel(visit.item, visit.owner) ||
            !live.isCurrent(original, visit.owner) || !mounted() ||
            !visit.vm.admitsChannel(visit, visit.item) || !mounted() || !visit.current()) return
        val channel = visit.station.channel
        visit.recorded = live.recordOpened(original, channel.key, channel.legacyKey)
    }
}

/** An explicit navigation action. Resolution and source selection stay on the ordinary channel page. */
class LivePlayerChannel internal constructor(
    internal val forward: Boolean,
    internal val name: String,
    internal val from: MetaItem,
    internal val open: (() -> Unit) -> Unit,
)

internal fun Playable.isGuideChannel(item: MetaItem, owner: ContinueWatchingOwner): Boolean {
    if (!isLive || isTrailer || isTorrent || downloadedPlaybackAdmission != null || playbackLease != null ||
        episodeTitle != null || !item.isStation() || watchPartyVideoId != item.id ||
        !(url.startsWith("https://", true) || url.startsWith("http://", true))) return false
    // Native streaming, unlike a saved file, carries the resolving viewer's process revision.
    val context = playbackContext ?: return true
    return owner.usesEngineHistory && context.owner.usesEngineHistory &&
        context.owner.profileId == owner.profileId && context.nativeSessionRevision == owner.revision &&
        context.type == item.type.id && context.contentId == item.id && context.videoId == item.id &&
        context.season == null && context.episode == null
}

private fun MetaItem.isStation() = (type == MediaType.TV || type == MediaType.CHANNEL) &&
    id.isNotBlank() && name.isNotBlank() && preferredEpisode == null && continueWatchingAdmission == null &&
    continueWatchingUnavailableMessage == null

/** Retain guide order. A shared identifier from two providers cannot safely identify a station. */
internal fun liveNeighbours(
    rows: List<Catalog>, from: MetaItem, visible: LiveStationBoard? = null,
): List<Pair<Boolean, MetaItem>> {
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
    // Keep ambiguity checks against the original publication even when one alias is hidden.
    val keys = visible?.channels?.mapNotNull { channel ->
        val item = visible.byKey[channel.key]?.item ?: return@mapNotNull null
        val key = item.type to item.id
        val provider = stations[key]?.first ?: return@mapNotNull null
        if (provider != channel.addonBase || !channel.legacyAllowed) ambiguous.add(key)
        stations[key] = provider to item
        key
    } ?: stations.keys.toList()
    val key = from.type to from.id
    val index = keys.indexOf(key)
    if (index < 0 || key in ambiguous) return emptyList()
    return listOf(-1, 1).mapNotNull { offset ->
        val target = keys.getOrNull(index + offset) ?: return@mapNotNull null
        if (target in ambiguous) return@mapNotNull null
        (offset > 0) to stations.getValue(target).second
    }
}
