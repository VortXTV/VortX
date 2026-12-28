package com.vortx.android.player.queue

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MetaItem

/** Native parental admission is a presentation filter, never permission to rewrite saved queue data. */
internal object PlaybackQueuePresentation {
    fun project(
        source: PlaybackQueueState,
        owner: ContinueWatchingOwner,
        currentOwner: () -> ContinueWatchingOwner,
        admit: (List<MetaItem>, ContinueWatchingOwner) -> Result<List<MetaItem>>,
    ): PlaybackQueueState {
        fun unavailable() = source.copy(ready = false, entries = emptyList(), order = PlaybackQueueOrder(),
            error = "Queue is unavailable for the current profile. Saved entries were not changed.")
        if (source.owner != owner || runCatching(currentOwner).getOrNull() != owner) return unavailable()
        val allowed = runCatching { admit(source.entries.map { it.item }, owner).getOrThrow() }.getOrNull()
            ?: return unavailable()
        if (runCatching(currentOwner).getOrNull() != owner) return unavailable()
        fun target(item: MetaItem) = Triple(item.type, item.id, item.preferredEpisode)
        val originalTargets = source.entries.map { target(it.item) }.toSet()
        val admittedTargets = allowed.map(::target).toSet()
        if (!originalTargets.containsAll(admittedTargets)) return unavailable()
        return filtered(source) { target(it.item) in admittedTargets }
    }

    /** During a mode toggle keep the dialog mounted. Reuse only exact rows from the same policy snapshot. */
    fun modeChange(before: PlaybackQueueState, visible: PlaybackQueueState, source: PlaybackQueueState): PlaybackQueueState? {
        if (!before.ready || !visible.ready || !source.ready || source.owner == null ||
            source.owner != before.owner || source.owner != visible.owner ||
            source.revision != before.revision || source.revision != visible.revision ||
            source.order.epoch == before.order.epoch || visible.order.epoch != before.order.epoch ||
            source.error != before.error || !before.entries.containsAll(source.entries)) return null
        val allowed = visible.entries.toSet()
        return filtered(source) { it in allowed }
    }

    private fun filtered(source: PlaybackQueueState, admitted: (PlaybackQueueEntry) -> Boolean): PlaybackQueueState {
        val entries = source.order.ordered(source.entries).filter(admitted)
        // The UI only needs the modes and generation. Expose no IDs outside the admitted projection.
        val mode = PlaybackQueueOrder(source.order.epoch, source.order.shuffle?.let { emptyList() }, source.order.repeatAll)
        return source.copy(entries = entries, order = mode, error = source.error ?: if (entries.size != source.entries.size) {
            "Some saved queue entries are unavailable for this profile."
        } else null)
    }
}
