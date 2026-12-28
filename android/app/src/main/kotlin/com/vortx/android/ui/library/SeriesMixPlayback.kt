package com.vortx.android.ui.library

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.ui.UiState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

internal fun MetaDetail?.mixEpisodes(seriesId: String, target: MixEpisode? = null): List<MixEpisode> {
    if (this == null || type != MediaType.SERIES || id != seriesId || libraryItem?.id != seriesId ||
        !libraryItem.savedToLibrary || videos.size !in 1..10_000) return emptyList()
    val now = System.currentTimeMillis()
    // Admission runs more than once during source resolution. Only examine the selected ID
    // and any rows that could make its coordinates ambiguous.
    return videos.mapNotNull {
        if (target != null && it.id != target.id &&
            (it.season != target.point.season || it.episode != target.point.number)) return@mapNotNull null
        MixEpisode(it.id, MixPoint(it.season, it.episode), it.id in watchedVideoIds,
            it.hasExplicitSeason && it.hasExplicitEpisode && it.mayAutoAdvance(now))
    }
}

/** Decoration updates watched status while preserving the original list. A replacement cache
 * entry may come from a non-mix read that did not check the raw provider's live flags. */
internal class SeriesMixInventory {
    @Volatile private var approved: List<Episode>? = null

    fun read(seriesId: String, detail: MetaDetail?): List<MixEpisode> {
        approved = detail?.videos
        return detail.mixEpisodes(seriesId)
    }

    fun confirms(pick: MixPreview, detail: MetaDetail?) = detail != null && approved === detail.videos &&
        pick.matches(detail.id, pick.episode.id, detail.mixEpisodes(pick.series.id, pick.episode))
}

internal fun MixPreview.item(): MetaItem {
    require(episode.available && episode.addresses(series.id))
    return MetaItem(series.id, MediaType.SERIES, series.title,
        preferredEpisode = PreferredEpisode(episode.point.season, episode.point.number, episode.id))
}

/** One deliberate Play. No episode hints or resolved sources are reused for another route. */
class SeriesMixLaunch internal constructor(
    private val preview: MixPreview,
    internal val owner: ContinueWatchingOwner,
    internal val gesture: () -> Boolean,
    internal val current: () -> Boolean,
    private val store: SeriesMixStore,
    private val original: List<SeriesMix>,
    private val onSaveError: () -> Unit,
) {
    internal val item = preview.item()
    @Volatile private var accepted = false

    /** Detail can recover missing metadata or fall back to its primary episode. Neither is our target. */
    internal fun acceptsMixEpisode(state: UiState<MetaDetail>, selectedId: String?, loaded: MetaDetail? = null): Boolean {
        if (!current()) return false
        if (accepted) return true
        val detail = (state as? UiState.Success)?.data ?: return false
        if (loaded != null && loaded !== detail && !preview.matches(loaded.id, selectedId, loaded.mixEpisodes(item.id, preview.episode))) return false
        return preview.matches(detail.id, selectedId, detail.mixEpisodes(item.id, preview.episode))
    }

    internal fun mounted(scope: CoroutineScope) {
        if (accepted || !current()) return
        accepted = true
        scope.launch {
            val saved = try {
                store.replace(original, original.replaceMix(preview.mix, preview.advanced()), current)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            }
            if (!saved && current()) onSaveError()
        }
    }
}
