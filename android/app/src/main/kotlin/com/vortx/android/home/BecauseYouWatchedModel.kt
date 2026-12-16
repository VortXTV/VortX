package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.TMDBPersonClient
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope

internal const val BECAUSE_YOU_WATCHED_CATALOG_ID = "vortx.home.becauseYouWatched"

internal data class BecauseYouWatchedRefresh(
    val rail: Catalog?,
    val changed: Boolean,
)

/** A profile-history recommendation rail named after the most recent eligible title. */
internal class BecauseYouWatchedModel(
    private val similar: (suspend (MetaItem) -> List<MetaItem>)? = null,
) {
    private data class Seed(val type: MediaType, val id: String, val name: String, val watched: Boolean, val progress: Float?)
    private data class Signature(val owner: String, val seeds: List<Seed>, val owned: Set<Pair<MediaType, String>>)
    private var signature: Signature? = null
    private var cachedRail: Catalog? = null
    @Volatile private var requestGeneration = 0L
    /** A profile UUID alone is not an ownership boundary: account/principal/history-slot changes can reuse it. */
    private var activeOwnerKey: String? = null

    suspend fun refresh(
        continueWatching: List<MetaItem>,
        library: List<MetaItem>,
        ownerKey: String = LOCAL_OWNER_KEY,
        isCurrent: () -> Boolean = { similar != null },
        onInvalidated: () -> Unit = {},
    ): BecauseYouWatchedRefresh {
        if (!isCurrent()) return clear()
        val history = continueWatching + library
        val seeds = history.asSequence()
            .filter(::hasWatchEvidence)
            .filter { it.type == MediaType.MOVIE || it.type == MediaType.SERIES }
            .filter { HomeProjection.identity(it.type.id, it.id) != null || normalizedTmdbID(it) != null }
            .distinctBy { it.type to it.id }
            .take(MAX_SEEDS)
            .toList()
        val ownerChanged = activeOwnerKey != null && activeOwnerKey != ownerKey

        // An empty history is authoritative: do not leave the previous owner's rail on screen. This path
        // also invalidates a still-running request through requestGeneration below.
        if (seeds.isEmpty()) {
            requestGeneration += 1
            activeOwnerKey = ownerKey
            val cleared = replace(null, null)
            if (ownerChanged) onInvalidated()
            return cleared
        }

        val owned = history.mapTo(linkedSetOf()) { it.type to it.id }
        val nextSignature = Signature(ownerKey, seeds.map { Seed(it.type, it.id, it.name, it.watched, it.progress) }, owned)
        if (!ownerChanged && signature == nextSignature && cachedRail != null) {
            return BecauseYouWatchedRefresh(cachedRail, changed = false)
        }

        val request = ++requestGeneration
        fun live() = requestGeneration == request && isCurrent()
        fun retire() = if (requestGeneration == request) clear() else BecauseYouWatchedRefresh(null, false)
        val visibleBefore = cachedRail

        // A changed owner or history must never display the previous owner's personalized row while the
        // replacement request is in flight. The generation check below prevents uncancellable provider work
        // from publishing after a later refresh wins.
        if (ownerChanged || (signature != null && signature != nextSignature)) {
            cachedRail = null
            if (ownerChanged) signature = null
            onInvalidated()
        }
        activeOwnerKey = ownerKey

        val resolvedSeeds = coroutineScope {
            seeds.map { seed -> async { if (live()) resolveSeed(seed, ::live) else null } }.awaitAll().filterNotNull()
        }
        if (!live()) return retire()
        if (resolvedSeeds.isEmpty()) {
            signature = null
            return BecauseYouWatchedRefresh(cachedRail, changed = visibleBefore != cachedRail)
        }

        val buckets = coroutineScope {
            resolvedSeeds.map { seed ->
                async {
                    try {
                        if (!live()) emptyList()
                        else similar?.invoke(seed) ?: TopPicksClient.similar(seed, ::live)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        emptyList()
                    }
                }
            }.awaitAll()
        }
        if (!live()) return retire()

        val seedIds = resolvedSeeds.mapTo(hashSetOf()) { it.type to it.id }
        val added = hashSetOf<Pair<MediaType, String>>()
        val merged = ArrayList<MetaItem>(MAX_ITEMS)
        var primary: MetaItem? = null
        val maxDepth = buckets.maxOfOrNull(List<MetaItem>::size) ?: 0
        outer@ for (depth in 0 until maxDepth) {
            for ((index, bucket) in buckets.withIndex()) {
                val item = bucket.getOrNull(depth) ?: continue
                val key = item.type to item.id
                if (key in owned || key in seedIds || !added.add(key)) continue
                if (primary == null) primary = resolvedSeeds[index]
                merged += item
                if (merged.size == MAX_ITEMS) break@outer
            }
        }

        if (!live()) return retire()
        if (merged.isEmpty() || primary == null) {
            signature = null
            return BecauseYouWatchedRefresh(cachedRail, changed = visibleBefore != cachedRail)
        }
        return replace(
            Catalog(
                id = BECAUSE_YOU_WATCHED_CATALOG_ID,
                title = "Because you watched ${primary.name}",
                items = merged,
            ),
            nextSignature,
        )
    }

    fun clear(): BecauseYouWatchedRefresh {
        requestGeneration += 1
        activeOwnerKey = null
        return replace(null, null)
    }

    private suspend fun resolveSeed(seed: MetaItem, current: () -> Boolean): MetaItem? {
        if (seed.id.startsWith("tt")) return seed
        val resolverID = normalizedTmdbID(seed) ?: return null
        val imdb = TMDBPersonClient.recommendationSeed(resolverID, seed.type, current) ?: return null
        if (HomeProjection.identity(seed.type.id, imdb) == null) return null
        return seed.copy(id = imdb)
    }

    private fun replace(rail: Catalog?, nextSignature: Signature?): BecauseYouWatchedRefresh {
        val nextRail = rail?.let(::preserveArtwork)
        val changed = nextRail != cachedRail
        cachedRail = nextRail
        signature = nextSignature
        return BecauseYouWatchedRefresh(nextRail, changed)
    }

    private fun preserveArtwork(rail: Catalog): Catalog {
        val previous = cachedRail ?: return rail
        val oldByID = previous.items.associateBy { it.type to it.id }
        return rail.copy(
            items = rail.items.map { item ->
                if (item.poster.isNullOrBlank()) {
                    val old = oldByID[item.type to item.id]
                    if (!old?.poster.isNullOrBlank()) item.copy(poster = old.poster) else item
                } else {
                    item
                }
            },
        )
    }

    private companion object {
        const val MAX_SEEDS = 4
        const val MAX_ITEMS = 20
        const val LOCAL_OWNER_KEY = "local"

        private fun hasWatchEvidence(item: MetaItem): Boolean =
            item.watched || (item.progress ?: 0f) > 0f

        /** Only shapes with a verified Android resolver are admitted; unknown/anime-only ids fail closed. */
        private fun normalizedTmdbID(item: MetaItem): String? {
            val id = item.id
            if (id.length > 30) return null
            val parts = id.split(':')
            if (parts.size == 2 && parts[0].equals("tmdb", ignoreCase = true)) {
                return parts[1].toIntOrNull()?.takeIf { it > 0 }?.let { "tmdb:$it" }
            }
            if (parts.size == 3 && parts[0].equals("tmdb", ignoreCase = true) &&
                (parts[1].lowercase() == item.type.id || item.type == MediaType.SERIES && parts[1].lowercase() == "tv")
            ) {
                return parts[2].toIntOrNull()?.takeIf { it > 0 }?.let { "tmdb:$it" }
            }
            return id.toIntOrNull()?.takeIf { it > 0 }?.let { "tmdb:$it" }
        }
    }
}

internal fun withBecauseYouWatchedRail(rows: List<Catalog>, rail: Catalog?): List<Catalog> {
    val base = rows.filterNot { it.id == BECAUSE_YOU_WATCHED_CATALOG_ID }
    if (rail == null || rail.items.isEmpty()) return base
    val anchor = base.indexOfFirst { it.id == TOP_PICKS_CATALOG_ID }
        .takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == "continue" }.takeIf { it >= 0 }
        ?: -1
    return base.toMutableList().apply { add(anchor + 1, rail) }
}
