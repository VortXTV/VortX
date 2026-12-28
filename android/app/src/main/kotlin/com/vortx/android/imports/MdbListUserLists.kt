package com.vortx.android.imports

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import com.vortx.android.diagnostics.DeviceServiceHealth
import com.vortx.android.diagnostics.HealthService
import com.vortx.android.diagnostics.ServiceHealthHistory
import com.vortx.android.diagnostics.healthReply
import com.vortx.android.diagnostics.healthTransportFailure
import java.net.URI
import java.net.URLEncoder
import java.security.MessageDigest
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import org.json.JSONArray
import org.json.JSONObject

/*
 * Key-only MDBList lists: the viewer's own lists, read with the MDBList key they saved for ratings. The Kotlin
 * twin of Apple `app/SourcesShared/MDBListUserLists.swift`; both (and the web's `src/lib/mdblist.ts`) run the
 * shared vectors in `test-fixtures/mdblist-user-lists.json`.
 *
 * Endpoints and shapes follow MDBList's public API reference (api.mdblist.com/docs, OpenAPI schema at
 * `/schema/?format=json`), read on 2026-12-13:
 *   - `GET /lists/user?apikey=KEY` returns an array of `{ id, name, slug, items, likes, ... }`.
 *   - `GET /lists/{listid}/items?apikey=KEY&limit=N&cursor=C` returns `{ movies, shows, pagination }` with
 *     cursor paging (`pagination.next_cursor`, `pagination.has_more`, the `X-Has-More` header).
 *   - Successful responses carry `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`.
 *   - Errors are `{ error }`: 401 for a missing or invalid key, 429 for the daily or five minute limit.
 */

/** One of the viewer's own MDBList lists. Missing privacy is treated as private, the safe end. */
internal data class MdbListUserList(
    val id: Int,
    val name: String,
    val slug: String,
    val itemCount: Int,
    val isPrivate: Boolean,
    val owner: String?,
) {
    val rowId: String get() = MdbListUserLists.rowId(id)

    /** The list's MDBList page when the owner is known, else its API address (only identifies the row here). */
    val sourceUrl: String
        get() = if (owner != null && MdbListUserLists.isSafeSegment(owner) && MdbListUserLists.isSafeSegment(slug)) {
            "https://mdblist.com/lists/$owner/$slug".lowercase()
        } else {
            "https://${MdbListUserLists.HOST}/lists/$id"
        }
}

/** The daily request quota MDBList reports on every successful response. */
internal data class MdbListQuota(val limit: Int?, val remaining: Int, val resetEpochSeconds: Long?)

/** Why the viewer's lists could not be read. [message] is the copy every platform shows verbatim. */
internal enum class MdbListFailure(val fixtureName: String, val message: String) {
    MISSING_KEY("missingKey", "Add your MDBList API key in Settings to see your lists here."),
    INVALID_KEY("invalidKey", "MDBList did not accept your API key. Check it in Settings and try again."),
    DAILY_LIMIT("dailyLimit", "Your MDBList requests for today are used up. Your lists load again after midnight UTC."),
    RATE_LIMITED("rateLimited", "MDBList is busy right now. Try again in a few minutes."),
    FORBIDDEN("forbidden", "MDBList would not share these lists with this key."),
    UNAVAILABLE("unavailable", "MDBList is not responding right now. Try again later."),
    NETWORK("network", "Could not reach MDBList. Check your connection and try again."),
    BAD_RESPONSE("badResponse", "MDBList sent something VortX could not read. Try again later."),
}

/** One title from a list page, before it is resolved to an engine id. */
internal data class MdbListItemEntry(
    val imdbId: String?,
    val tmdbId: Int?,
    val isSeries: Boolean,
    val title: String?,
    val year: Int?,
)

/** A raw answer from the MDBList API. Header names are matched case-insensitively. */
internal class MdbListHttpResponse(val status: Int, headers: Map<String, String>, val body: String) {
    private val lowered = headers.mapKeys { it.key.lowercase() }
    fun header(name: String): String? = lowered[name.lowercase()]
}

/** One anonymous observation lifetime covers the whole scheduled refresh and every row and page. */
internal class MdbListRefreshHealth(
    val permit: ServiceHealthHistory.Permit? = DeviceServiceHealth.history.permit(HealthService.MDBLIST),
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<MdbListRefreshHealth>
}

/** The one seam between this file and the network. A transport failure throws an IOException. */
internal fun interface MdbListTransport {
    suspend fun get(url: String): MdbListHttpResponse
}

internal sealed interface MdbListResult<out T> {
    data class Success<T>(val value: T) : MdbListResult<T>
    data class Failure(val failure: MdbListFailure) : MdbListResult<Nothing>
}

internal data class MdbListMyLists(val lists: List<MdbListUserList>, val quota: MdbListQuota?)
internal data class MdbListItemsResult(
    val entries: List<MdbListItemEntry>,
    val quota: MdbListQuota?,
    val requestCount: Int,
    val partialFailure: MdbListFailure?,
)
internal data class MdbListItemsPage(val entries: List<MdbListItemEntry>, val nextCursor: String?, val hasMore: Boolean?)

/** What a key or profile change does to the rows: drop them, and whether to read them again. */
internal data class MdbListCredentialChange(val dropRows: Boolean, val reload: Boolean)

internal object MdbListUserLists {
    const val HOST = "api.mdblist.com"
    /** Device-local setting on every platform: the list ids the viewer chose to show, as a JSON array. */
    const val SHOWN_LISTS_KEY = "vortx.mdblist.shownLists"
    const val MAX_SHOWN_LISTS = 10
    const val ITEM_CAP = 150
    const val MAX_PAGES = 10
    const val MAX_PAGE_LIMIT = 1000
    const val MAX_RESPONSE_CHARS = 4 * 1024 * 1024
    const val ROW_ID_PREFIX = "imported:mdblist:list:"

    const val KIDS_MESSAGE = "MDBList lists are not shown on Kids profiles."
    const val NO_LISTS_MESSAGE = "Your MDBList account has no lists yet. Lists you make on MDBList show up here."

    fun rowId(id: Int): String = "$ROW_ID_PREFIX$id"

    // URLs: the key only ever goes to the MDBList API.

    /** True only for `https://api.mdblist.com` with no user info and the default port. */
    fun isMdbListApi(url: String): Boolean {
        val uri = runCatching { URI(url) }.getOrNull() ?: return false
        return uri.scheme.equals("https", ignoreCase = true) &&
            uri.host?.lowercase() == HOST &&
            uri.rawUserInfo == null &&
            (uri.port == -1 || uri.port == 443)
    }

    fun myListsUrl(key: String): String? = apiUrl("/lists/user", listOf("apikey" to key))

    fun itemsUrl(listId: Int, key: String, limit: Int, cursor: String?): String? {
        if (listId <= 0) return null
        val query = mutableListOf("apikey" to key, "limit" to limit.toString())
        if (cursor != null) query += "cursor" to cursor
        return apiUrl("/lists/$listId/items", query)
    }

    private fun apiUrl(path: String, query: List<Pair<String, String>>): String? {
        val encoded = query.joinToString("&") { (name, value) -> "${encode(name)}=${encode(value)}" }
        return "https://$HOST$path?$encoded".takeIf(::isMdbListApi)
    }

    /** Form encoding writes a space as "+", which some servers keep as a plus; send it as %20 instead. */
    private fun encode(value: String): String = URLEncoder.encode(value, "UTF-8").replace("+", "%20")

    /** A trimmed key, or the failure that keeps a missing or obviously broken key off the network. */
    fun usableKey(raw: String?): MdbListResult<String> {
        val key = raw.orEmpty().trim()
        if (key.isEmpty()) return MdbListResult.Failure(MdbListFailure.MISSING_KEY)
        val broken = key.length > 512 || key.any { it.isWhitespace() || it.isISOControl() }
        return if (broken) MdbListResult.Failure(MdbListFailure.INVALID_KEY) else MdbListResult.Success(key)
    }

    // Network

    suspend fun fetchMyLists(rawKey: String?, transport: MdbListTransport): MdbListResult<MdbListMyLists> {
        val key = when (val usable = usableKey(rawKey)) {
            is MdbListResult.Success -> usable.value
            is MdbListResult.Failure -> return usable
        }
        val url = myListsUrl(key) ?: return MdbListResult.Failure(MdbListFailure.INVALID_KEY)
        val (response, failure) = getOrNull(url, transport) ?: return MdbListResult.Failure(MdbListFailure.NETWORK)
        failure?.let { return MdbListResult.Failure(it) }
        val lists = parseMyLists(response.body) ?: return MdbListResult.Failure(MdbListFailure.BAD_RESPONSE)
        return MdbListResult.Success(MdbListMyLists(lists, quotaFrom(response)))
    }

    /**
     * Report a failed cursor alongside any usable earlier titles. A refused key or list invalidates them.
     */
    suspend fun fetchItems(
        listId: Int, rawKey: String?, cap: Int, transport: MdbListTransport, isSelected: () -> Boolean = { true },
    ): MdbListResult<MdbListItemsResult> {
        val key = when (val usable = usableKey(rawKey)) {
            is MdbListResult.Success -> usable.value
            is MdbListResult.Failure -> return usable
        }
        val bounded = cap.coerceAtLeast(1)
        val limit = bounded.coerceAtMost(MAX_PAGE_LIMIT)
        val entries = mutableListOf<MdbListItemEntry>()
        val seenCursors = hashSetOf<String>()
        var cursor: String? = null
        var quota: MdbListQuota? = null
        var requests = 0
        var partialFailure: MdbListFailure? = null
        for (pageNumber in 1..MAX_PAGES) {
            if (!isSelected()) break
            val url = itemsUrl(listId, key, limit, cursor) ?: return MdbListResult.Failure(MdbListFailure.BAD_RESPONSE)
            val result = getOrNull(url, transport)
            if (result == null) {
                if (entries.isEmpty()) return MdbListResult.Failure(MdbListFailure.NETWORK)
                partialFailure = MdbListFailure.NETWORK
                break
            }
            val (response, failure) = result
            requests = pageNumber
            quota = quotaFrom(response) ?: quota
            if (failure != null) {
                if (failure == MdbListFailure.INVALID_KEY || failure == MdbListFailure.FORBIDDEN) {
                    return MdbListResult.Failure(failure)
                }
                if (entries.isEmpty()) return MdbListResult.Failure(if (quota?.remaining == 0) MdbListFailure.DAILY_LIMIT else failure)
                partialFailure = failure
                break
            }
            val page = parseItemsPage(response.body, response)
            if (page == null) {
                if (entries.isEmpty()) return MdbListResult.Failure(
                    if (quota?.remaining == 0) MdbListFailure.DAILY_LIMIT else MdbListFailure.BAD_RESPONSE,
                )
                partialFailure = MdbListFailure.BAD_RESPONSE
                break
            }
            entries += page.entries
            if (entries.size >= bounded || page.hasMore == false) break
            val next = page.nextCursor
            if (next == null && page.hasMore != true) break
            if (quota?.remaining == 0) {
                partialFailure = MdbListFailure.DAILY_LIMIT
                break
            }
            if (next == null || !seenCursors.add(next) || requests == MAX_PAGES) {
                partialFailure = MdbListFailure.BAD_RESPONSE
                break
            }
            cursor = next
        }
        return MdbListResult.Success(MdbListItemsResult(entries.take(bounded), quota, requests, partialFailure))
    }

    private suspend fun getOrNull(
        url: String, transport: MdbListTransport,
    ): Pair<MdbListHttpResponse, MdbListFailure?>? {
        val observation = currentCoroutineContext()[MdbListRefreshHealth]?.permit?.begin()
        return try {
            val response = transport.get(url)
            val failure = failureFor(response)
            if (observation != null && currentCoroutineContext().isActive) {
                val spent = failure == MdbListFailure.DAILY_LIMIT ||
                    (failure == null && response.header("X-RateLimit-Remaining")?.let(::headerLong) == 0L)
                observation.finish(healthReply(response.status, dailyLimit = spent))
            }
            response to failure
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (currentCoroutineContext().isActive) observation?.finish(healthTransportFailure(error))
            null
        }
    }

    // Classification

    /** Null for a success. Redirects are never followed, so a 3xx lands here and the key goes nowhere else. */
    fun failureFor(response: MdbListHttpResponse): MdbListFailure? = when (response.status) {
        in 200..299 -> null
        401 -> MdbListFailure.INVALID_KEY
        403 -> MdbListFailure.FORBIDDEN
        // The daily and five minute limits share a status. The error text tells them apart, and the daily
        // quota header reads 0 only when the day is used up; the reset header rides on every answer.
        429 -> {
            val text = errorText(response.body).orEmpty().lowercase()
            val dailyQuotaSpent = response.header("X-RateLimit-Remaining")?.let(::headerLong) == 0L
            if (text.contains("daily") || dailyQuotaSpent) MdbListFailure.DAILY_LIMIT else MdbListFailure.RATE_LIMITED
        }
        else -> MdbListFailure.UNAVAILABLE
    }

    private fun errorText(body: String): String? =
        runCatching { JSONObject(body).opt("error") as? String }.getOrNull()

    fun quotaFrom(response: MdbListHttpResponse): MdbListQuota? {
        val remaining = response.header("X-RateLimit-Remaining")?.let(::headerInt) ?: return null
        return MdbListQuota(
            limit = response.header("X-RateLimit-Limit")?.let(::headerInt),
            remaining = remaining,
            resetEpochSeconds = response.header("X-RateLimit-Reset")?.let(::headerLong),
        )
    }

    private fun headerLong(raw: String): Long? = raw.trim().toLongOrNull()?.takeIf { it >= 0 }

    private fun headerInt(raw: String): Int? = headerLong(raw)?.takeIf { it <= Int.MAX_VALUE }?.toInt()

    // Parsing

    /** Null when the body is not a JSON array (MDBList answered with something else). */
    fun parseMyLists(body: String): List<MdbListUserList>? {
        if (body.length > MAX_RESPONSE_CHARS) return null
        val array = runCatching { JSONArray(body.trim()) }.getOrNull() ?: return null
        val seen = hashSetOf<Int>()
        return (0 until array.length()).mapNotNull { index ->
            val obj = array.opt(index) as? JSONObject ?: return@mapNotNull null
            val id = integer(obj.opt("id"))?.takeIf { it > 0 && seen.add(it) } ?: return@mapNotNull null
            val name = (obj.opt("name") as? String).orEmpty().trim().takeIf(String::isNotEmpty) ?: return@mapNotNull null
            val owner = (obj.opt("user_name") as? String)?.trim()?.takeIf(String::isNotEmpty)
            MdbListUserList(
                id = id,
                name = name,
                slug = (obj.opt("slug") as? String).orEmpty().trim(),
                itemCount = (integer(obj.opt("items")) ?: 0).coerceAtLeast(0),
                isPrivate = boolean(obj.opt("private")) ?: true,
                owner = owner,
            )
        }
    }

    /**
     * One list items page: `{ movies, shows, pagination }`, or a flat array when MDBList unifies the list. Adult
     * titles, seasons and episodes are left out; titles keep the list's rank order.
     */
    fun parseItemsPage(body: String, response: MdbListHttpResponse? = null): MdbListItemsPage? {
        if (body.length > MAX_RESPONSE_CHARS) return null
        val trimmed = body.trim()
        val ranked = mutableListOf<Triple<Int, Int, MdbListItemEntry>>()
        var order = 0
        fun collect(value: Any?, defaultSeries: Boolean) {
            val array = value as? JSONArray ?: return
            for (index in 0 until array.length()) {
                val position = order++
                val obj = array.opt(index) as? JSONObject ?: continue
                val entry = entry(obj, defaultSeries) ?: continue
                ranked += Triple(integer(obj.opt("rank")) ?: Int.MAX_VALUE, position, entry)
            }
        }
        var nextCursor: String? = null
        var hasMore: Boolean? = null
        when {
            trimmed.startsWith("[") -> collect(runCatching { JSONArray(trimmed) }.getOrNull() ?: return null, false)
            trimmed.startsWith("{") -> {
                val obj = runCatching { JSONObject(trimmed) }.getOrNull() ?: return null
                if (!obj.has("movies") && !obj.has("shows") && !obj.has("items")) return null
                collect(obj.opt("movies"), false)
                collect(obj.opt("shows"), true)
                collect(obj.opt("items"), false)
                val pagination = obj.opt("pagination") as? JSONObject
                nextCursor = nonEmpty(pagination?.opt("next_cursor")) ?: nonEmpty(obj.opt("next_cursor"))
                hasMore = boolean(pagination?.opt("has_more"))
            }
            else -> return null
        }
        nextCursor = nextCursor ?: nonEmpty(response?.header("X-Next-Cursor"))
        if (hasMore == null) {
            response?.header("X-Has-More")?.lowercase()?.let { hasMore = it == "true" || it == "1" }
        }
        val entries = ranked.sortedWith(compareBy({ it.first }, { it.second })).map { it.third }
        return MdbListItemsPage(entries, nextCursor, hasMore)
    }

    private fun entry(obj: JSONObject, defaultSeries: Boolean): MdbListItemEntry? {
        if (boolean(obj.opt("adult")) == true) return null
        val isSeries = when ((obj.opt("mediatype") as? String)?.lowercase()) {
            null, "" -> defaultSeries
            "movie" -> false
            "show" -> true
            else -> return null // seasons and episodes are not titles a row can open
        }
        val ids = obj.opt("ids") as? JSONObject
        val imdb = normalizedTt(obj.opt("imdb_id") as? String) ?: normalizedTt(ids?.opt("imdb") as? String)
        val tmdb = (integer(ids?.opt("tmdb")) ?: integer(obj.opt("id")))?.takeIf { it > 0 }
        val title = nonEmpty(obj.opt("title"))
        if (imdb == null && tmdb == null && title == null) return null
        return MdbListItemEntry(imdb, tmdb, isSeries, title, integer(obj.opt("release_year")))
    }

    /** "tt" followed by ASCII digits, or null. */
    fun normalizedTt(raw: String?): String? {
        val value = raw?.trim() ?: return null
        if (!value.startsWith("tt")) return null
        val digits = value.drop(2)
        return value.takeIf { digits.isNotEmpty() && digits.all { it in '0'..'9' } }
    }

    fun isSafeSegment(segment: String): Boolean =
        segment.isNotEmpty() && segment.length <= 120 && segment != "." && segment != ".." &&
            segment.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' || it == '.' }

    /** An integral JSON number (or numeric string), never a boolean. */
    private fun integer(value: Any?): Int? = when (value) {
        is Boolean -> null
        is Int -> value
        is Long -> value.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt()
        is Number -> value.toDouble().takeIf { it.isFinite() && it == Math.rint(it) && it >= Int.MIN_VALUE && it <= Int.MAX_VALUE }?.toInt()
        is String -> value.trim().toIntOrNull()
        else -> null
    }

    /** A JSON boolean, or 0 and 1 as MDBList sometimes sends flags. */
    private fun boolean(value: Any?): Boolean? = when (value) {
        is Boolean -> value
        is Number -> when (value.toDouble()) {
            0.0 -> false
            1.0 -> true
            else -> null
        }
        else -> null
    }

    private fun nonEmpty(value: Any?): String? = (value as? String)?.trim()?.takeIf(String::isNotEmpty)

    // Selection (device-local, SHOWN_LISTS_KEY)

    /** The stored choice: a JSON array of positive list ids, first occurrence kept, anything else ignored. */
    fun decodeShownLists(raw: String?): List<Int> {
        val array = raw?.let { runCatching { JSONArray(it.trim()) }.getOrNull() } ?: return emptyList()
        val seen = hashSetOf<Int>()
        return (0 until array.length()).mapNotNull { index ->
            val value = array.opt(index)
            if (value is String) return@mapNotNull null
            integer(value)?.takeIf { it > 0 && seen.add(it) }
        }
    }

    fun encodeShownLists(ids: List<Int>): String {
        val seen = hashSetOf<Int>()
        return ids.filter { it > 0 && seen.add(it) }.joinToString(",", "[", "]")
    }

    /**
     * The lists to show: chosen ones this key can still see, in the viewer's MDBList order, capped. A list id
     * chosen under another account's key never matches, so one account's choice cannot read another's lists.
     */
    fun effectiveShown(stored: List<Int>, available: List<Int>): List<Int> {
        val chosen = stored.toSet()
        val seen = hashSetOf<Int>()
        return available.filter { it in chosen && seen.add(it) }.take(MAX_SHOWN_LISTS)
    }

    fun viewerScope(account: String, profile: String): String =
        MessageDigest.getInstance("SHA-256").digest("viewer:$account:$profile".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }

    /** One device-local map. The scope contains only the account and profile, never a provider credential. */
    fun choices(raw: String?, viewer: String?): List<Int> {
        if (viewer == null) return emptyList()
        if (raw?.trim()?.startsWith("[") == true) return decodeShownLists(raw)
        return decodeShownLists(runCatching { JSONObject(raw.orEmpty()).optJSONArray(viewer)?.toString() }.getOrNull())
    }

    fun updatingChoices(raw: String?, viewer: String, ids: List<Int>): String {
        val scopes = runCatching { JSONObject(raw.orEmpty()) }.getOrElse { JSONObject() }
        if (ids.isEmpty()) scopes.remove(viewer) else scopes.put(viewer, JSONArray(encodeShownLists(ids)))
        return if (scopes.length() == 0) "[]" else scopes.toString()
    }

    // Copy

    fun quotaText(quota: MdbListQuota): String = when {
        quota.limit != null -> "${quota.remaining} of ${quota.limit} MDBList requests left today"
        quota.remaining == 1 -> "1 MDBList request left today"
        else -> "${quota.remaining} MDBList requests left today"
    }

    fun itemCountText(count: Int): String = when {
        count == 1 -> "1 title"
        count > ITEM_CAP -> "$count titles, the first $ITEM_CAP show here"
        else -> "$count titles"
    }

    /** A short digest that tells keys apart in memory. Never persisted and never sent anywhere. */
    // Refresh rules, shared with Apple through test-fixtures/mdblist-user-lists.json

    /** Rows are read again by themselves at most this often. Refresh lists is never held back. */
    const val REFRESH_INTERVAL_MS = 30L * 60L * 1000L

    /**
     * What a key or profile change does. Syncs and profile switches fire often with the same key, and the
     * viewer's MDBList requests are a small daily allowance shared with ratings, so only a real change of key
     * (or a Kids profile) drops rows, and only a change with something to show (a chosen list or the open
     * picker) sends a request. [previous] and [current] are key fingerprints, null when there is no usable key.
     */
    fun credentialChange(
        previous: String?,
        current: String?,
        isKids: Boolean,
        hasShownLists: Boolean,
        pickerOpen: Boolean,
    ): MdbListCredentialChange {
        if (isKids) return MdbListCredentialChange(dropRows = true, reload = false)
        val changed = previous != current
        return MdbListCredentialChange(dropRows = changed, reload = changed && (hasShownLists || pickerOpen))
    }

    /** Whether chosen rows may be read again without the viewer asking. A clock moved backwards counts as stale. */
    fun shouldAutoRefresh(lastRefreshMs: Long?, nowMs: Long, hasShownLists: Boolean): Boolean {
        if (!hasShownLists) return false
        val last = lastRefreshMs ?: return true
        val elapsed = nowMs - last
        return elapsed < 0 || elapsed >= REFRESH_INTERVAL_MS
    }

    fun keyFingerprint(key: String): String =
        MessageDigest.getInstance("SHA-256").digest(key.toByteArray(Charsets.UTF_8))
            .take(8).joinToString("") { "%02x".format(it) }
}
