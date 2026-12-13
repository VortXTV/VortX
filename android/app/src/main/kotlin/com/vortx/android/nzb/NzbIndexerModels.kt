package com.vortx.android.nzb

import java.net.URI
import java.util.UUID

enum class NzbSearchMode { AUTO, ID, TITLE, BOTH }

/** Only operations explicitly advertised by this indexer's successful connection test. */
data class NzbSearchSupport(
    val title: Boolean = false,
    val movieId: Boolean = false,
    val episodeId: Boolean = false,
) {
    fun permits(mode: NzbSearchMode): Boolean = when (mode) {
        NzbSearchMode.AUTO -> true
        NzbSearchMode.ID -> movieId || episodeId
        NzbSearchMode.TITLE -> title
        NzbSearchMode.BOTH -> title && (movieId || episodeId)
    }
}

data class NzbSearchPlan(val mode: NzbSearchMode, val support: NzbSearchSupport)

/** Public, non-secret metadata for a direct Newznab indexer. API keys never leave the secure document. */
data class NzbIndexerConfig(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val endpoint: String,
    val enabled: Boolean = true,
    // Absent in older documents. Auto retains the original typed search and 203 fallback.
    val searchPlan: NzbSearchPlan? = null,
)

/** Immutable input for Newznab's typed movie/tv endpoints. */
data class NzbSearch(
    val title: String,
    val movieImdbId: String? = null,
    val seriesImdbId: String? = null,
    val year: Int? = null,
    val season: Int? = null,
    val episode: Int? = null,
) {
    val isEpisode: Boolean get() = season != null || episode != null

    fun isValid(): Boolean = title.trim().isNotEmpty() && title.toByteArray().size <= MAX_TITLE_BYTES &&
        (year == null || year in 0..MAX_YEAR) &&
        (season == null && episode == null || season != null && episode != null && season in 0..MAX_SEASON && episode in 1..MAX_EPISODE) &&
        imdbDigits(movieImdbId) != INVALID_IMDB && imdbDigits(seriesImdbId) != INVALID_IMDB

    companion object {
        const val MAX_TITLE_BYTES = 512
        const val MAX_YEAR = 9_999
        const val MAX_SEASON = 10_000
        const val MAX_EPISODE = 100_000
        internal const val INVALID_IMDB = "!"

        /** Newznab wants an IMDb numeric id; callers may pass either tt123 or 123. */
        fun imdbDigits(raw: String?): String? {
            raw ?: return null
            val value = raw.trim().removePrefix("tt").removePrefix("TT")
            return when {
                value.isEmpty() -> null
                value.all(Char::isDigit) -> value
                else -> INVALID_IMDB
            }
        }
    }
}

data class NzbRelease(
    val title: String,
    /** Short-lived NZB download URL only; never a search request URL. */
    val enclosureUrl: String,
    val sizeBytes: Long?,
)

object NzbIndexerEndpointPolicy {
    enum class Error { MALFORMED, NOT_HTTPS, USER_INFO, FRAGMENT, MISSING_HOST, QUERY_FORBIDDEN }

    /** Accepts what an indexer's own site shows: a bare address (`drunkenslug.com`) gains `https://`. */
    fun validate(raw: String): Result<URI> = runCatching {
        val trimmed = raw.trim()
        URI(if (trimmed.contains("://")) trimmed else "https://$trimmed")
    }.fold(
        onSuccess = ::validate,
        onFailure = { Result.failure(IllegalArgumentException(Error.MALFORMED.name)) },
    )

    fun validate(uri: URI): Result<URI> {
        val error = when {
            !uri.scheme.equals("https", ignoreCase = true) -> Error.NOT_HTTPS
            uri.userInfo != null -> Error.USER_INFO
            uri.fragment != null -> Error.FRAGMENT
            uri.host.isNullOrBlank() -> Error.MISSING_HOST
            !uri.rawQuery.isNullOrEmpty() -> Error.QUERY_FORBIDDEN
            else -> null
        }
        if (error != null) return Result.failure(IllegalArgumentException(error.name))
        val normalized = uri.normalize()
        // The success value is the Newznab API URL itself: a site address with no path gets the standard
        // `/api` path every Newznab indexer serves, so `https://drunkenslug.com` no longer searches the homepage.
        val path = normalized.rawPath.orEmpty()
        return Result.success(
            if (path.isEmpty() || path == "/") URI(normalized.scheme, null, normalized.host, normalized.port, "/api", null, null)
            else normalized,
        )
    }

    /** Safe for status copy and diagnostics: it intentionally excludes path/query/credentials. */
    fun hostOnly(raw: String): String? = runCatching { URI(raw.trim()).host }.getOrNull()
}

internal fun NzbIndexerConfig.isValidMetadata(): Boolean =
    (searchPlan == null || searchPlan.support.permits(searchPlan.mode)) &&
    id.isNotBlank() && id.length <= 128 && name.trim().isNotEmpty() && name.toByteArray().size <= 100 &&
        endpoint.toByteArray().size <= 4_096 && NzbIndexerEndpointPolicy.validate(endpoint).isSuccess
