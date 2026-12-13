package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource

/**
 * How the source list orders its rows: Best keeps the ranked order, Size and Seeders sort descending with
 * unknown values last (size 0, seeders -1) and ties in their ranked order. Display only: Watch still plays the
 * ranked best. The keys are the `defaultSourceSort` values every platform stores, and the shared vectors in
 * test/fixtures/source-search-v1.json pin the order on Apple and Android alike.
 */
internal enum class SourceSortMode(val key: String) {
    BEST("best"), SIZE("size"), SEEDERS("seeders");

    companion object {
        /** An unknown or missing key reads as Best, never a guess. */
        fun fromKey(key: String?): SourceSortMode = entries.firstOrNull { it.key == key } ?: BEST
    }
}

internal object SourceSortPolicy {
    /** Reads each row's key once (the readers parse release text), then a stable sort. */
    fun <T> sorted(items: List<T>, mode: SourceSortMode, size: (T) -> Double, seeders: (T) -> Int): List<T> =
        when (mode) {
            SourceSortMode.BEST -> items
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
