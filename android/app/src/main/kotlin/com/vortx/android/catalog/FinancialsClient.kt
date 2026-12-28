package com.vortx.android.catalog

import com.vortx.android.model.MovieMoney
import com.vortx.android.model.wholeAmount
import com.vortx.android.person.TMDBPersonClient
import org.json.JSONObject
import java.text.NumberFormat

/// DET "Financials": a movie's budget + box office (revenue), the Android port of Apple
/// `TMDBClient.details` / the detail view's `financialsRow`. Resolved from an IMDb id through the keyless
/// catalogs edge in [CatalogTmdbEdge] (/find -> /movie/{id}), so a user with no TMDB key still gets the
/// figures. Movies only (TMDB carries no TV financials). Fail-soft by contract: null on a non-`tt` id, a
/// series, no match, no data, both values zero, or any transport error, so the caller simply omits the row.
object FinancialsClient {

    /// A movie's budget + box-office revenue in whole USD (TMDB reports these as integers that reach the
    /// billions, so [Long]). Mirrors Apple `TMDBClient.Financials`.
    data class Financials(val budget: Long, val revenue: Long)

    /// Budget + revenue for [imdbId]. Null with a series / a non-`tt` id / nothing found / both values zero.
    /// Mirrors Apple `TMDBClient.details(imdbID:type:)`.
    suspend fun financials(imdbId: String, isSeries: Boolean): Financials? {
        if (isSeries || !imdbId.startsWith("tt")) return null
        val found = CatalogTmdbEdge.getJson("/find/$imdbId?external_source=imdb_id") ?: return null
        val tmdbId = TMDBPersonClient.creditTitle(found, "movie") ?: return null
        val movie = CatalogTmdbEdge.getJson("/movie/$tmdbId") ?: return null
        if (movie.has("imdb_id") && movie.opt("imdb_id") != imdbId) return null
        return fromMovie(tmdbId, movie)
    }

    internal fun fromMovie(tmdbId: Int, movie: JSONObject): Financials? {
        if (movie.opt("id") != tmdbId || tmdbId <= 0 ||
            movie.has("currency") && movie.opt("currency") != "USD" ||
            movie.has("media_type") && movie.opt("media_type") != "movie") return null
        val budget = movie.wholeAmount("budget") ?: 0L
        val revenue = movie.wholeAmount("revenue") ?: 0L
        if (budget <= 0L && revenue <= 0L) return null
        return Financials(budget = budget, revenue = revenue)
    }

    /** Gross box office alone cannot establish profit. */
    fun financialsText(f: Financials) = financialsText(MovieMoney("USD", f.budget, f.revenue), "Budget", "Box Office")

    internal fun financialsText(money: MovieMoney, budget: String, revenue: String): String? {
        val numbers = NumberFormat.getIntegerInstance()
        fun amount(label: String, value: Long?) =
            value?.takeIf { it > 0 }?.let { "$label ${money.currency} ${numbers.format(it)}" }
        return listOfNotNull(amount(budget, money.budget), amount(revenue, money.revenue))
            .joinToString("  ·  ").ifEmpty { null }
    }
}
