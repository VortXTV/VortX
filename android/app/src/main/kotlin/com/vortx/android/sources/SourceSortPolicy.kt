package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import java.util.IdentityHashMap

/** A local list choice. Add-on follows each installation’s response, Best the ranked feed. */
internal enum class SourceSortMode(val key: String) {
    ADDON("addon"), BEST("best"), SIZE("size"), SEEDERS("seeders");

    companion object {
        /** An unknown or missing key reads as Best, never a guess. */
        fun fromKey(key: String?): SourceSortMode = entries.firstOrNull { it.key == key } ?: BEST
    }
}

internal object SourceSortPolicy {
    /** Attach only positions to the actual ranked groups. No raw or rejected row is retained.
     *  References distinguish repeated provider IDs and identical-looking configurations. */
    fun captureOrder(
        supplied: List<StreamGroup>,
        ranked: List<StreamGroup>,
        releases: UsenetReleaseMemory.Snapshot = UsenetReleaseMemory.Snapshot.EMPTY,
        audioHint: String? = null,
    ): List<StreamGroup> {
        if (ranked.isEmpty()) return ranked
        val positions = IdentityHashMap<StreamSource, Int>()
        val fallback = mutableMapOf<String, Int>()
        supplied.forEachIndexed { slot, group ->
            fallback.putIfAbsent(group.sourceInstanceId, slot)
            // A title's temporary Audio choice is explicit. Saved profile languages still apply
            // to ranking and automatic playback, but never reorder the Add-on list on their own.
            val requested = if (audioHint.isNullOrBlank() || group.streams.size < 2) group.streams else {
                val (matches, other) = group.streams.partition { audioHint in StreamRanking.audioLanguageCodes(it) }
                matches + other
            }
            StreamRanking.knownDeadLast(requested, releases).forEachIndexed { index, stream ->
                positions[stream] = index
            }
        }
        return ranked.map { group ->
            val offsets = group.streams.map { positions[it] ?: Int.MAX_VALUE }
            val native = group.addonSlot
            // Synthetic groups have no native slot. Keep their original relative order after installations.
            val slot = if (native != Int.MAX_VALUE) native
                else fallback[group.sourceInstanceId]?.let { Int.MAX_VALUE - supplied.size + it } ?: Int.MAX_VALUE
            group.copy(addonSlot = slot, addonPositions = if (offsets.indices.all { offsets[it] == it }) emptyList() else offsets)
        }
    }

    /** Add-on playback skips the scored feed. Rank only that publication's admitted
     *  rows when the viewer explicitly asks for Best, keeping the originals for Watch. */
    fun manualBest(groups: List<StreamGroup>, prefs: SourcePrefsSnapshot, pin: ResolvedPin?,
                   releases: UsenetReleaseMemory.Snapshot): List<StreamGroup> =
        if (!prefs.useAddonOrder) groups
        else StreamRanking.rankedGroups(groups, prefs.copy(useAddonOrder = false), pin, releases)

    /** Reorder the already visible subset. A hidden row must never return from the ranking job.
     *  Installer slot and transport identity disambiguate configurations with the same display name. */
    fun bestGroups(visible: List<StreamGroup>, ranked: List<StreamGroup>): List<StreamGroup> {
        if (visible.isEmpty() || visible === ranked) return visible
        val byProvider = ranked.withIndex().associateBy { it.value.addonSlot to it.value.sourceInstanceId }
        fun rank(group: StreamGroup) = byProvider[group.addonSlot to group.sourceInstanceId]
        return visible.sortedBy { rank(it)?.index ?: Int.MAX_VALUE }.map { group ->
            val order = rank(group)?.value?.streams
            if (order == null || group.streams.size < 2) return@map group
            val positions = IdentityHashMap<StreamSource, Int>()
            order.forEachIndexed { index, row -> positions[row] = index }
            group.copy(streams = group.streams.sortedBy { positions[it] ?: Int.MAX_VALUE },
                addonPositions = emptyList())
        }
    }

    /** Apply the same installation order to the complete unfiltered tab list and the visible rows. */
    fun addonTabs(groups: List<StreamGroup>): List<StreamGroup> = groups.sortedBy { it.addonSlot }

    /** Reorder the visible subset, never replace it with another snapshot. A search, library
     *  filter or server permission change may have removed any number of rows. */
    fun addonGroups(visible: List<StreamGroup>, originals: List<StreamGroup> = visible): List<StreamGroup> {
        val positions = IdentityHashMap<StreamSource, Int>()
        for (group in originals) {
            if (group.addonPositions.size != group.streams.size) continue
            group.streams.forEachIndexed { index, stream -> positions[stream] = group.addonPositions[index] }
        }
        return addonTabs(visible).map { group ->
            if (group.addonPositions.isEmpty() || group.streams.size < 2) group
            else group.copy(streams = group.streams.sortedBy { positions[it] ?: Int.MAX_VALUE },
                addonPositions = emptyList())
        }
    }

    /** Reads each row's key once (the readers parse release text), then a stable sort. */
    fun <T> sorted(items: List<T>, mode: SourceSortMode, size: (T) -> Double, seeders: (T) -> Int): List<T> =
        when (mode) {
            SourceSortMode.ADDON, SourceSortMode.BEST -> items
            SourceSortMode.SIZE -> descending(items, size)
            SourceSortMode.SEEDERS -> descending(items, seeders)
        }

    private fun <T, K : Comparable<K>> descending(items: List<T>, key: (T) -> K): List<T> {
        if (items.size < 2) return items
        return items.map { it to key(it) }.sortedByDescending { it.second }.map { it.first }
    }
}

/** The phone and TV lists' order for one add-on group, read with the ranker's own size and seeder readings. */
internal fun sortedSources(streams: List<StreamSource>, key: String): List<StreamSource> =
    SourceSortPolicy.sorted(streams, SourceSortMode.fromKey(key), StreamRanking::sizeForSort, StreamRanking::seedersForSort)
