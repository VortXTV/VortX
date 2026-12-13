package com.vortx.android.catalog

import org.json.JSONObject

/**
 * The languages TMDB lists as SPOKEN in a title: the second witness the title language chips ask before dropping
 * an audio language a release name claims (a Korean film whose release name says "English"). The Kotlin port of
 * Apple `TMDBClient.spokenLanguages(imdbID:type:)`, through the same keyless signed edge every Android TMDB read
 * uses ([CatalogTmdbEdge]), bounded in size and time.
 *
 * FAIL-SOFT, and the difference matters: null means "TMDB said nothing" (no id, no match, no list, any error), never
 * an empty set, because an empty set would contradict every claim. Codes only.
 */
object SpokenLanguagesClient {
    /** A find or details reply is a few kilobytes; a bounded read also gets the edge's short timeout. */
    private const val MAX_BODY_BYTES = 256 * 1024

    /** TMDB's code for "no linguistic content". */
    private const val NO_LANGUAGE = "xx"

    private val imdbTitle = Regex("^tt\\d+$")

    /** The spoken languages for an IMDb title, or null when TMDB gave no answer. */
    suspend fun spokenLanguages(imdbId: String?, isSeries: Boolean): Set<String>? =
        spokenLanguages(imdbId, isSeries) { path, maxBodyBytes -> CatalogTmdbEdge.getJson(path, maxBodyBytes) }

    /**
     * The lookup itself, reading each TMDB path through [read] (the edge in the app, fixtures in tests): the IMDb
     * id's find reply, then the details of its first match of the title's own kind.
     */
    internal suspend fun spokenLanguages(
        imdbId: String?,
        isSeries: Boolean,
        read: suspend (path: String, maxBodyBytes: Int) -> JSONObject?,
    ): Set<String>? {
        val id = imdbId?.trim()?.lowercase()?.takeIf(imdbTitle::matches) ?: return null
        val found = read("/find/$id?external_source=imdb_id", MAX_BODY_BYTES) ?: return null
        val first = firstResult(found, isSeries) ?: return null
        val tmdbId = first.optInt("id", 0).takeIf { it > 0 } ?: return null
        val details = read(detailsPath(isSeries, tmdbId), MAX_BODY_BYTES) ?: return null
        return spokenLanguages(first, details)
    }

    /** The first match of the find reply in the title's own kind: TV results for a series, movies otherwise. */
    internal fun firstResult(found: JSONObject, isSeries: Boolean): JSONObject? =
        found.optJSONArray(if (isSeries) "tv_results" else "movie_results")?.optJSONObject(0)

    internal fun detailsPath(isSeries: Boolean, tmdbId: Int): String =
        if (isSeries) "/tv/$tmdbId" else "/movie/$tmdbId"

    /**
     * `spoken_languages[].iso_639_1`, lower case, without TMDB's no-language code, plus the find result's
     * `original_language`, which is genuinely spoken even when the list is empty. No list at all is no answer, and
     * so is a list that ends up empty.
     */
    internal fun spokenLanguages(first: JSONObject, details: JSONObject): Set<String>? {
        val spoken = details.optJSONArray("spoken_languages") ?: return null
        val codes = HashSet<String>()
        for (index in 0 until spoken.length()) {
            val code = spoken.optJSONObject(index)?.optString("iso_639_1").orEmpty().trim().lowercase()
            if (code.isNotEmpty() && code != NO_LANGUAGE) codes += code
        }
        val original = first.optString("original_language").trim().lowercase()
        if (original.isNotEmpty() && original != NO_LANGUAGE) codes += original
        return codes.takeIf { it.isNotEmpty() }
    }
}
