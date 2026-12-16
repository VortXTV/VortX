package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.TMDBPersonClient
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

internal const val TOP_PICKS_CATALOG_ID = "vortx.home.topPicks"

internal data class TopPicksRefresh(val items: List<MetaItem>, val changed: Boolean)

/** Profile-local Top Picks builder. Network work happens only when the ordered history/owned set changes. */
internal class TopPicksModel(
    private val similar: (suspend (MetaItem) -> List<MetaItem>)? = null,
) {
    private data class Signature(
        val owner: String, val seeds: List<Pair<MediaType, String>>, val owned: Set<Pair<MediaType, String>>,
    )
    private var signature: Signature? = null
    @Volatile private var generation = 0L
    private var cachedItems: List<MetaItem> = emptyList()

    suspend fun refresh(
        continueWatching: List<MetaItem>,
        library: List<MetaItem>,
        ownerKey: String = "local",
        isCurrent: () -> Boolean = { similar != null },
        onInvalidated: () -> Unit = {},
    ): TopPicksRefresh {
        if (!isCurrent()) return clear()
        val request = ++generation
        fun live() = generation == request && isCurrent()
        val visibleBeforeRequest = cachedItems
        val history = continueWatching + library
        val seeds = history.asSequence()
            .filter { HomeProjection.identity(it.type.id, it.id) != null }
            .distinctBy { it.type to it.id }
            .take(MAX_SEEDS)
            .toList()
        if (seeds.isEmpty()) return replace(emptyList(), null)

        val owned = history.mapTo(linkedSetOf()) { it.type to it.id }
        val nextSignature = Signature(ownerKey, seeds.map { it.type to it.id }, owned)
        if (nextSignature == signature && cachedItems.isNotEmpty()) {
            return TopPicksRefresh(cachedItems, changed = false)
        }

        // Never show one profile's stale suggestions while a different history is being resolved.
        if (signature != null && signature != nextSignature) {
            cachedItems = emptyList()
            onInvalidated()
        }

        val buckets = coroutineScope {
            seeds.map { seed ->
                async {
                    if (!live()) emptyList()
                    else similar?.invoke(seed) ?: TopPicksClient.similar(seed, ::live)
                }
            }.awaitAll()
        }
        if (!live()) return TopPicksRefresh(emptyList(), changed = false)
        val added = hashSetOf<Pair<MediaType, String>>()
        val merged = ArrayList<MetaItem>(MAX_ITEMS)
        val maxDepth = buckets.maxOfOrNull(List<MetaItem>::size) ?: 0
        outer@ for (depth in 0 until maxDepth) {
            for (bucket in buckets) {
                val item = bucket.getOrNull(depth) ?: continue
                val key = item.type to item.id
                if (key in owned || !added.add(key)) continue
                merged += item
                if (merged.size == MAX_ITEMS) break@outer
            }
        }
        if (merged.isEmpty()) {
            signature = null
            return TopPicksRefresh(cachedItems, changed = visibleBeforeRequest != cachedItems)
        }
        return replace(merged, nextSignature)
    }

    fun clear(): TopPicksRefresh {
        generation++
        return replace(emptyList(), null)
    }

    private fun replace(items: List<MetaItem>, nextSignature: Signature?): TopPicksRefresh {
        val changed = items != cachedItems
        cachedItems = items
        signature = nextSignature
        return TopPicksRefresh(items, changed)
    }

    private companion object {
        const val MAX_SEEDS = 5
        const val MAX_ITEMS = 20
    }
}

internal fun withTopPicksRail(rows: List<Catalog>, items: List<MetaItem>): List<Catalog> {
    val base = rows.filterNot { it.id == TOP_PICKS_CATALOG_ID }
    if (items.isEmpty()) return base
    val insertion = (base.indexOfFirst { it.id == "continue" } + 1).coerceAtLeast(0)
    return base.toMutableList().apply {
        add(insertion, Catalog(TOP_PICKS_CATALOG_ID, "Top Picks for you", items))
    }
}

/** Keyless TMDB recommendations resolved through Cinemeta into normal playable VortX cards. */
internal object TopPicksClient {
    private const val CINEMETA = "https://v3-cinemeta.strem.io"
    private const val TIMEOUT_MS = 20_000
    private val metadataSlots = Semaphore(8)

    suspend fun similar(seed: MetaItem, current: () -> Boolean): List<MetaItem> = coroutineScope {
        if (HomeProjection.identity(seed.type.id, seed.id) == null || !current()) return@coroutineScope emptyList()
        TMDBPersonClient.recommendations(seed.id, seed.type, current).map { id ->
            async {
                metadataSlots.withPermit {
                    if (HomeProjection.identity(seed.type.id, id) != null && current()) meta(seed.type, id, current) else null
                }
            }
        }.awaitAll().filterNotNull()
    }

    private suspend fun meta(type: MediaType, id: String, current: () -> Boolean): MetaItem? = withContext(Dispatchers.IO) {
        var connection: HttpURLConnection? = null
        try {
            connection = (URL("$CINEMETA/meta/${type.id}/$id.json").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                instanceFollowRedirects = false
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                useCaches = true
                setRequestProperty("accept", "application/json")
            }
            if (!current() || connection.responseCode != 200) return@withContext null
            val text = connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val meta = runCatching { JSONObject(text) }.getOrNull()?.optJSONObject("meta")
                ?: return@withContext null
            if (meta.opt("id") != id || meta.opt("type") != type.id) return@withContext null
            val name = meta.optString("name").takeIf { it.isNotBlank() } ?: return@withContext null
            MetaItem(
                id = id,
                type = type,
                name = name,
                poster = meta.optString("poster").takeIf { it.isNotBlank() },
                year = meta.optString("releaseInfo").take(4).takeIf { it.length == 4 },
                description = meta.optString("description").takeIf { it.isNotBlank() },
                background = meta.optString("background").takeIf { it.isNotBlank() },
                imdbRating = meta.optString("imdbRating").takeIf { it.isNotBlank() },
            )
        } catch (_: IOException) {
            null
        } finally {
            connection?.disconnect()
        }
    }
}
