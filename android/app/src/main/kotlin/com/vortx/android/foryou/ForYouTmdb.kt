package com.vortx.android.foryou

import com.vortx.android.home.CollectionsHubHttpTransport
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import org.json.JSONArray
import org.json.JSONObject

/**
 * Titles for For You rows and smart collections, through the same signed keyless catalog edge as the
 * Collections hub. Every row is resolved to its IMDb `tt` id (like Apple `TMDBClient.resolveRows`), so a
 * card opens and plays like any catalog card and library ownership can be matched. Rows with no IMDb id
 * are dropped rather than shown as a dead card. Return usable partial results, but never certify an
 * empty discovery if a required page or ID lookup failed.
 */
internal object ForYouTmdb {
    private const val IMAGE_BASE = "https://image.tmdb.org/t/p"
    private val transport = CollectionsHubHttpTransport()
    /** At most six external-id lookups in flight, so several rows never burst TMDB into rate limiting. */
    private const val MAX_LOOKUPS = 6
    private val lookups = Semaphore(MAX_LOOKUPS)
    private val imdbId = Regex("tt[0-9]{6,12}")
    private val appearanceGenres = setOf(10763, 10764, 10767)

    private data class Row(val tmdbId: Int, val series: Boolean, val name: String, val poster: String?,
                           val background: String?, val year: String?)

    /** Keep failures attached to the pool even when some matches survive initial discovery. */
    data class Discovery(val items: List<MetaItem>, val incomplete: Boolean = false)

    suspend fun ruleTitles(movieQuery: String?, tvQuery: String?, limit: Int = 20,
                           read: suspend (String) -> JSONObject = transport::getJson): Discovery = coroutineScope {
        val (movie, tv) = awaitAll(
            async { attempt { movieQuery?.let { page("movie", it, read) }.orEmpty() } },
            async { attempt { tvQuery?.let { page("tv", it, read) }.orEmpty() } },
        )
        val candidates = interleave(movie.getOrNull().orEmpty(), tv.getOrNull().orEmpty())
        val resolved = resolve(candidates, limit, read)
        Discovery(resolved.cards(limit), movie.isFailure || tv.isFailure || resolved.any { it.isFailure })
    }

    private suspend fun <T> attempt(fetch: suspend () -> T): Result<T> = try {
        Result.success(fetch())
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (error: Exception) {
        Result.failure(error)
    }

    /** A followed person's best-known work: acting plus directing and writing, most-voted first; self
     * appearances and talk, news and reality shows left out (they list every guest spot). */
    suspend fun personTopTitles(id: Int, limit: Int = 20): List<MetaItem> {
        if (id <= 0) return emptyList()
        val root = attempt { transport.getJson("/person/$id/combined_credits") }.getOrNull() ?: return emptyList()
        val crew = root.optJSONArray("crew").objects().filter { it.optString("department") in setOf("Directing", "Writing") }
        val seen = HashSet<String>()
        val ranked = (root.optJSONArray("cast").objects() + crew).mapNotNull { entry ->
            val media = entry.optString("media_type").takeIf { it == "movie" || it == "tv" } ?: return@mapNotNull null
            val tmdbId = entry.optInt("id", 0).takeIf { it > 0 } ?: return@mapNotNull null
            if (!seen.add("$media:$tmdbId")) return@mapNotNull null
            val character = entry.optString("character").lowercase()
            if (listOf("self", "himself", "herself").any(character::startsWith)) return@mapNotNull null
            val genres = entry.optJSONArray("genre_ids")?.let { array -> (0 until array.length()).map(array::optInt) }.orEmpty()
            if (genres.any(appearanceGenres::contains)) return@mapNotNull null
            row(entry, media == "tv")?.let { it to entry.optInt("vote_count", 0) }
        }
        return resolve(ranked.sortedByDescending { it.second }.map { it.first }, limit, transport::getJson).cards(limit)
    }

    private suspend fun page(media: String, query: String, read: suspend (String) -> JSONObject): List<Row> {
        val results = read("/discover/$media?$query&language=en-US&page=1").getJSONArray("results")
        val rows = results.objects().mapNotNull { row(it, media == "tv") }
        check(results.length() == 0 || rows.isNotEmpty())
        return rows
    }

    private fun row(entry: JSONObject, series: Boolean): Row? {
        val id = entry.optInt("id", 0).takeIf { it > 0 } ?: return null
        val name = entry.optString("title").ifBlank { entry.optString("name") }.takeIf { it.isNotBlank() } ?: return null
        val date = entry.optString("release_date").ifBlank { entry.optString("first_air_date") }
        return Row(id, series, name,
            entry.optString("poster_path").takeIf { it.isNotBlank() && it != "null" }?.let { "$IMAGE_BASE/w342$it" },
            entry.optString("backdrop_path").takeIf { it.isNotBlank() && it != "null" }?.let { "$IMAGE_BASE/w780$it" },
            date.take(4).takeIf { it.length == 4 })
    }

    /** Keep six requests moving, reserving a slot for every unresolved candidate. Only a miss,
     * failure or duplicate can make another lookup necessary once all open slots are covered. */
    private suspend fun resolve(rows: List<Row>, limit: Int,
                                read: suspend (String) -> JSONObject): List<Result<MetaItem?>> = coroutineScope {
        val candidates = rows.filter { it.poster != null }.take(limit * 2)
        val pending = mutableMapOf<Int, Deferred<Result<MetaItem?>>>()
        val ordered = arrayOfNulls<Result<MetaItem?>>(candidates.size)
        val distinct = mutableSetOf<String>()
        var next = 0
        while (true) {
            while (next < candidates.size && pending.size < MAX_LOOKUPS && distinct.size + pending.size < limit) {
                val slot = next++
                pending[slot] = async { lookups.withPermit { lookup(candidates[slot], read) } }
            }
            if (pending.isEmpty()) break
            val (slot, result) = select<Pair<Int, Result<MetaItem?>>> {
                pending.forEach { (index, lookup) -> lookup.onAwait { index to it } }
            }
            pending.remove(slot)
            ordered[slot] = result
            result.getOrNull()?.let { distinct.add(it.id) }
        }
        ordered.filterNotNull()
    }

    private suspend fun lookup(row: Row, read: suspend (String) -> JSONObject): Result<MetaItem?> = attempt {
        val ids = read("/${if (row.series) "tv" else "movie"}/${row.tmdbId}/external_ids")
        // Older catalogue replies omit the numeric ID. Never coerce or ignore an explicit mismatch.
        if (ids.has("id")) {
            val returned = ids.get("id")
            check(returned == row.tmdbId || returned == row.tmdbId.toLong())
        }
        if (ids.get("imdb_id") == JSONObject.NULL) return@attempt null
        val imdb = ids.getString("imdb_id")
        check(imdb.matches(imdbId) && imdb.any { it in '1'..'9' })
        MetaItem(id = imdb, type = if (row.series) MediaType.SERIES else MediaType.MOVIE, name = row.name,
            poster = row.poster, year = row.year, background = row.background)
    }

    private fun List<Result<MetaItem?>>.cards(limit: Int) =
        mapNotNull { it.getOrNull() }.distinctBy { it.id }.take(limit)

    private fun interleave(first: List<Row>, second: List<Row>): List<Row> = buildList {
        repeat(maxOf(first.size, second.size)) { index ->
            first.getOrNull(index)?.let(::add)
            second.getOrNull(index)?.let(::add)
        }
    }

    private fun JSONArray?.objects(): List<JSONObject> =
        this?.let { array -> (0 until array.length()).mapNotNull(array::optJSONObject) }.orEmpty()
}
