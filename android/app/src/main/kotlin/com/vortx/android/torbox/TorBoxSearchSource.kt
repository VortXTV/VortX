package com.vortx.android.torbox

import android.util.Log
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.ProviderCircuitBreaker
import com.vortx.android.engine.SourceContributorSettlement
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.sources.CanonicalContentIdentity
import com.vortx.android.sources.SourceLimits
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.URLEncoder
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume

/// TorBox SEARCH-as-a-source: the Kotlin port of Apple `app/SourcesShared/TorBoxSearchSource.swift`.
///
/// A lightweight client for `search-api.torbox.app` (a PUBLIC, IP-rate-limited search index, SEPARATE from
/// the account API `api.torbox.app` the [com.vortx.android.debrid.DebridResolver] talks to). For the current
/// title's imdb id it pulls both usenet and torrent results and turns them into extra [StreamSource]s that
/// MERGE into the source list the user sees, so a user with a TorBox key gets usenet AND torrent sources
/// with NO usenet/torrent add-on installed.
///
/// GATED on a TorBox key ([DebridKeys.isConfigured] for [DebridService.TOR_BOX]): with no key the whole
/// feature no-ops (no fetch, no extra sources). The key is passed as the Bearer to lift the anonymous rate
/// limit. FAIL-SOFT: any error / timeout yields no extra sources and no user-visible failure. It never blocks
/// the normal add-on stream load, mirroring the async-contribution shape of the media-server source.
///
/// NO referral / partnership code: these are the user's own search results against the public index, not a
/// VortX-curated list. `search-api.torbox.app` is NOT a [com.vortx.android.net.VortXEdgeAuth] gated host, so
/// no edge signing is involved.
object TorBoxSearch {

    private const val TAG = "torbox-search"
    private const val BASE = "https://search-api.torbox.app"

    /// The HEALTHY account host, used ONLY as the A1 resilience fallback when [BASE] never answers (its DNS
    /// went dead). Its torrent search is live and used by other clients; it returns torrent rows only (no
    /// usenet). Never the primary path: the public index at [BASE] is what this source is built around.
    /// Mirrors the Apple `fallbackBase`.
    private const val FALLBACK_BASE = "https://api.torbox.app"
    private const val TIMEOUT_MS = 12_000
    private val client = OkHttpClient.Builder()
        .connectTimeout(TIMEOUT_MS.toLong(), TimeUnit.MILLISECONDS)
        .readTimeout(TIMEOUT_MS.toLong(), TimeUnit.MILLISECONDS)
        .callTimeout(TIMEOUT_MS.toLong(), TimeUnit.MILLISECONDS)
        .followRedirects(true)
        .build()

    /// Combined usenet + torrent results plus two signal flags. [rateLimited] is true when the index answered
    /// 429 or 503 with an explicit retry delay, so the caller
    /// backs off instead of re-firing on the next title and burning more of the quota. [transportError] is
    /// true when a leg's request never completed (offline, DNS/TLS failure, timeout), so the caller keeps the
    /// empty result OUT of the session cache and re-fetches once the network is back. Mirrors the Apple tuple.
    data class Result(
        val streams: List<StreamSource>,
        val rateLimited: Boolean,
        val transportError: Boolean,
        val retryAfterMs: Long? = null,
        val cooldownStatus: Int = 429,
    )

    private fun refused(response: Response): Result? {
        if (response.code != 429 && response.code != 503) return null
        val delay = ProviderCircuitBreaker.retryAfterMillis(response.header("Retry-After"))
        if (response.code == 503 && delay == null) {
            return Result(emptyList(), rateLimited = false, transportError = true)
        }
        return Result(emptyList(), rateLimited = true, transportError = false,
            retryAfterMs = delay, cooldownStatus = response.code)
    }

    /// One usenet/torrent result parsed from the search index. Tolerant: the index wraps items under
    /// `data.nzbs` / `data.torrents` and field names vary, so every field is optional and read defensively.
    /// Mirrors Apple `TorBoxSearch.Response.Item`.
    private data class Item(
        val hash: String?,
        val rawTitle: String?,
        val title: String?,
        val magnet: String?,
        val nzb: String?,
        val link: String?,
        val size: Long?,
        val seeders: Int?,
        val measurement: SourceMeasurement.Swarm?,
        val type: String?,
        val cached: Boolean?,
    )

    /// Fetch usenet + torrent search results for an imdb id and flatten to extra streams. Returns an empty
    /// [Result] on any failure (no key handled by the caller's gate; a network error / decode failure /
    /// timeout all collapse to empty). [apiKey] lifts the anonymous rate limit (keyless requests always 429).
    /// [season]/[episode] scope a series fetch to one episode; null for movies. Mirrors Apple `streams`.
    suspend fun streams(imdbId: String, season: Int? = null, episode: Int? = null, apiKey: String): Result {
        return streams(imdbId, season, episode, apiKey) { issue ->
            issue()
            true
        }
    }

    /**
     * Credential-fenced variant. Each HTTP call is built first, then [authorizeAndIssue] atomically enqueues
     * it only if the captured credential still owns the current revision.
     */
    internal suspend fun streams(
        imdbId: String,
        season: Int? = null,
        episode: Int? = null,
        apiKey: String,
        authorizeAndIssue: (() -> Unit) -> Boolean,
    ): Result = search(client, imdbId, season, episode, apiKey, authorizeAndIssue)

    internal suspend fun search(
        calls: Call.Factory,
        imdbId: String,
        season: Int?,
        episode: Int?,
        apiKey: String,
        authorizeAndIssue: (() -> Unit) -> Boolean,
    ): Result {
        if (!imdbId.startsWith("tt")) return Result(emptyList(), rateLimited = false, transportError = false)
        return coroutineScope {
            val usenet = async { fetch(calls, "usenet", imdbId, season, episode, apiKey, authorizeAndIssue) }
            val torrents = async { fetch(calls, "torrents", imdbId, season, episode, apiKey, authorizeAndIssue) }
            val (u, t) = awaitAll(usenet, torrents)
            val combined = u.streams + t.streams
            // Both searches share the same allowance. Respect the longer wait if both are refused.
            val cooldown = listOf(u, t).filter { it.rateLimited }
                .maxByOrNull { it.retryAfterMs ?: ProviderCircuitBreaker.DEFAULT_COOLDOWN_MS }
            val transportError = u.transportError || t.transportError
            if (cooldown != null) return@coroutineScope cooldown.copy(streams = combined, transportError = transportError)
            // A1 resilience: [BASE] (search-api.torbox.app) is the DNS-dead host. When neither leg completed and
            // we have nothing to show, fall back ONCE to the HEALTHY host's torrent search so a TorBox user
            // still gets torrent sources instead of a silent nothing. A completed fallback (even an empty 200)
            // clears the transportError signal, so the caller caches it and resets its consecutive-transport
            // streak; a fallback that also fails to complete returns null and we fall through to the existing
            // transportError path (offline blip self-heals on the next open). Mirrors the Apple `streams`.
            if (transportError && combined.isEmpty()) {
                val fallback = fetchFallbackTorrents(calls, imdbId, apiKey, authorizeAndIssue)
                if (fallback != null) return@coroutineScope fallback
            }
            Result(
                streams = combined,
                rateLimited = false,
                transportError = transportError,
            )
        }
    }

    /// A1 resilience fallback. [BASE] (the public index this source normally uses) is the dead host; the
    /// ACCOUNT host [FALLBACK_BASE] is healthy and exposes a torrent search other clients use. When the index
    /// never answers, hit the healthy host ONCE for TORRENT rows (no usenet) so a TorBox user still gets
    /// sources. Bearer-auth, bounded, fail-soft, credential-fenced. Returns null ONLY when the fallback itself
    /// never completes, fails without a cooldown or decodes to a non-object body. An explicit cooldown is
    /// passed back to [streams]. A 200 with no torrents returns an empty list (a completed empty
    /// response), which the caller treats as a real "no results". Mirrors the Apple `fallbackTorrentSearch`.
    private suspend fun fetchFallbackTorrents(
        calls: Call.Factory,
        imdbId: String,
        apiKey: String,
        authorizeAndIssue: (() -> Unit) -> Boolean,
    ): Result? = suspendCancellableCoroutine { continuation ->
        if (!imdbId.startsWith("tt") || apiKey.isEmpty()) {
            continuation.resume(null)
            return@suspendCancellableCoroutine
        }
        val request = Request.Builder()
            .url("$FALLBACK_BASE/v1/api/torrents/search?query=${enc(imdbId)}")
            .header("Authorization", "Bearer $apiKey")
            .header("Accept", "application/json")
            .get()
            .build()
        val call = calls.newCall(request)
        val completed = AtomicBoolean(false)

        fun complete(result: Result?) {
            if (completed.compareAndSet(false, true)) continuation.resume(result)
        }

        continuation.invokeOnCancellation {
            completed.set(true)
            call.cancel()
        }
        val callback = object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                complete(null)
            }

            override fun onResponse(call: Call, response: Response) {
                val result = runCatching {
                    response.use {
                        refused(it)?.let { refusal -> return@use refusal }
                        if (!it.isSuccessful) return@use null
                        val mapped = parseFallbackTorrents(it.body?.string().orEmpty())
                        if (mapped != null) {
                            Log.i(TAG, "search-api unreachable; healthy-host fallback returned ${mapped.size} torrent row(s)")
                        }
                        mapped?.let { rows -> Result(rows, rateLimited = false, transportError = false) }
                    }
                }.getOrNull()
                complete(result)
            }
        }

        val issued = runCatching {
            authorizeAndIssue { call.enqueue(callback) }
        }.getOrDefault(false)
        if (!issued) complete(null)
    }

    /// Tolerant org.json decode of the healthy host's torrent search. TorBox wraps payloads under `data`,
    /// which is either a torrents array directly or an object carrying a `torrents` array. A body that is not
    /// a JSON object at all returns null (a decode failure the caller treats as "fallback unavailable"); every
    /// other shape degrades to an empty list rather than throwing. Mirrors the Apple `FallbackResponse`.
    private fun parseFallbackTorrents(body: String): List<StreamSource>? {
        val root = runCatching { JSONObject(body) }.getOrNull() ?: return null
        val items = ArrayList<Item>()
        when (val data = root.opt("data")) {
            is JSONArray -> appendArray(data, items)
            is JSONObject -> appendArray(data.optJSONArray("torrents"), items)
            else -> Unit
        }
        return items.mapNotNull { streamFrom(it) }
    }

    /// One `GET /{kind}/imdb_id:{id}` call, bounded and fail-soft. The id-type prefix must be `imdb_id:`
    /// (the index's IdType name); `imdb:` is unknown to it and returns nothing. Auth is the Bearer header ONLY
    /// (the JSON endpoints take no `apikey` query param, and the key must not ride in URLs anyway); anonymous
    /// requests are hard-429'd. `check_cache=true` asks the index to flag which results the account already has
    /// cached. Mirrors Apple `fetch`.
    private suspend fun fetch(
        calls: Call.Factory,
        kind: String,
        imdbId: String,
        season: Int?,
        episode: Int?,
        apiKey: String,
        authorizeAndIssue: (() -> Unit) -> Boolean,
    ): Result = suspendCancellableCoroutine { continuation ->
        val query = buildString {
            append("metadata=false&check_cache=true")
            if (season != null) append("&season=").append(season)
            if (episode != null) append("&episode=").append(episode)
        }
        val request = Request.Builder()
            .url("$BASE/$kind/imdb_id:${enc(imdbId)}?$query")
            .header("Authorization", "Bearer $apiKey")
            .header("Accept", "application/json")
            .get()
            .build()
        val call = calls.newCall(request)
        val completed = AtomicBoolean(false)

        fun complete(result: Result) {
            if (completed.compareAndSet(false, true)) continuation.resume(result)
        }

        continuation.invokeOnCancellation {
            completed.set(true)
            call.cancel()
        }
        val callback = object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                complete(Result(emptyList(), rateLimited = false, transportError = true))
            }

            override fun onResponse(call: Call, response: Response) {
                val result = runCatching {
                    response.use {
                        refused(it) ?: when {
                            !it.isSuccessful -> Result(emptyList(), rateLimited = false, transportError = false)
                            else -> {
                                val rows = decodeStreams(it.body?.string().orEmpty(),
                                    checkedTorrents = kind == "torrents" && checkedResponse(request, it))
                                Result(rows, rateLimited = false, transportError = false)
                            }
                        }
                    }
                }.getOrElse {
                    Result(emptyList(), rateLimited = false, transportError = false)
                }
                complete(result)
            }
        }

        val issued = runCatching {
            authorizeAndIssue { call.enqueue(callback) }
        }.getOrDefault(false)
        if (!issued) complete(Result(emptyList(), rateLimited = false, transportError = false))
    }

    // A redirect or intermediary can return displayable rows but cannot attest to an account cache miss.
    internal fun checkedResponse(issued: Request, response: Response): Boolean {
        val url = issued.url
        val auth = issued.header("Authorization") ?: return false
        return response.code == 200 && response.priorResponse == null && response.cacheResponse == null &&
            response.headers.values("Age").let { it.isEmpty() || it.singleOrNull() == "0" } &&
            issued.method == "GET" && response.request.method == issued.method && response.request.url == url &&
            url.isHttps && url.host == BASE.removePrefix("https://") && url.port == 443 &&
            url.encodedPath.startsWith("/torrents/imdb_id:") && url.queryParameterValues("check_cache") == listOf("true") &&
            auth.startsWith("Bearer ") && auth.length > 7 && response.request.header("Authorization") == auth
    }

    private fun validEnvelope(o: JSONObject): Boolean =
        (!o.has("success") || o.opt("success") == true) && (!o.has("ok") || o.opt("ok") == true) &&
            (o.isNull("error") || o.opt("error") == false) && o.isNull("errors") &&
            (!o.has("status") || o.opt("status").let { it == "success" || it == "ok" || it == 200 })

    /// Tolerant org.json decode of the `data.nzbs` + `data.torrents` arrays. One bad field must not sink the
    /// whole response, so every read is defensive and `size` rides as a number OR a numeric string.
    private fun parseItems(body: String, checkedTorrents: Boolean): List<Item> {
        val root = runCatching { JSONObject(body) }.getOrNull() ?: return emptyList()
        val data = root.optJSONObject("data") ?: return emptyList()
        val out = ArrayList<Item>()
        appendArray(data.optJSONArray("nzbs"), out)
        appendArray(data.optJSONArray("torrents"), out, checkedTorrents && validEnvelope(root) && validEnvelope(data))
        return out
    }

    internal fun decodeStreams(body: String, checkedTorrents: Boolean = false): List<StreamSource> {
        val rows = parseItems(body, checkedTorrents).mapNotNull { streamFrom(it) }
        if (!checkedTorrents || rows.size < 2) return rows
        // A merged group keeps the first hash. Conflicting answers must not become order-dependent.
        val counts = rows.mapNotNull { it.infoHash }.groupingBy { it }.eachCount()
        return rows.map { row ->
            if (row.measurement != null && counts[row.infoHash] != 1) row.copy(measurement = null) else row
        }
    }

    private fun appendArray(arr: JSONArray?, into: MutableList<Item>, checkedTorrents: Boolean = false) {
        if (arr == null) return
        val observedMs = if (checkedTorrents) android.os.SystemClock.elapsedRealtime() else null
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val knownSeeders = if (o.has("last_known_seeders") && !o.isNull("last_known_seeders")) {
                o.optInt("last_known_seeders", -1)
            } else {
                -1
            }
            into.add(
                Item(
                    hash = o.optStringOrNull("hash"),
                    rawTitle = o.optStringOrNull("raw_title"),
                    title = o.optStringOrNull("title"),
                    magnet = o.optStringOrNull("magnet"),
                    nzb = o.optStringOrNull("nzb"),
                    link = o.optStringOrNull("link"),
                    size = parseSize(o.opt("size")),
                    seeders = if (knownSeeders >= 0) knownSeeders else null,
                    measurement = observedMs?.let { waitingObservation(o, it) },
                    type = o.optStringOrNull("type"),
                    cached = if (o.has("cached") && !o.isNull("cached")) o.optBoolean("cached") else null,
                ),
            )
        }
    }

    // Only the existing authenticated torrent search asks for cache status. Neither the fallback
    // nor a missing or coerced Boolean establishes a waiting torrent.
    private fun waitingObservation(row: JSONObject, observedMs: Long): SourceMeasurement.Swarm? {
        if (!validEnvelope(row) || row.opt("cached") != false || !row.isNull("type") && row.opt("type") != "torrent") return null
        val hash = row.opt("hash") as? String ?: return null
        if (!exactHash.matches(hash) || hash.all { it == '0' } ||
            !row.isNull("nzb") || !row.isNull("url") || !row.isNull("link") || !row.isNull("fileIdx") ||
            !row.isNull("servers") || !row.isNull("fileMustInclude") || !row.isNull("vortxProvider") ||
            !row.isNull("requestHeaders") || !row.isNull("behaviorHints") ||
            !row.isNull("externalUrl") || !row.isNull("ytId") || !row.isNull("nzbUrl") || !row.isNull("nzbUrls")) return null
        if (!row.isNull("magnet")) {
            val magnet = row.opt("magnet") as? String ?: return null
            if (magnet.length > 8192 || !magnet.startsWith("magnet:?", ignoreCase = true)) return null
            val fields = magnet.substringAfter('?').split('&')
            // Reject ambiguous topic keys, including a second percent-encoded xt.
            if ('#' in magnet || fields.any { '%' in it.substringBefore('=') }) return null
            val topic = fields.singleOrNull { it.startsWith("xt=", ignoreCase = true) }
            if (!topic.equals("xt=urn:btih:$hash", ignoreCase = true)) return null
        }
        val seeds = when (val count = row.opt("last_known_seeders")) {
            is Int -> count.toLong()
            is Long -> count
            else -> null
        }?.takeIf { it in 0L..1_000_000L }
        // Accept only explicit whole-second ISO durations or exact UTC instants. Numeric ages
        // have no unit, and formatted relative labels can be rounded.
        val age = (row.opt("age") as? String)?.takeIf { it.length in 1..48 }?.let { value ->
            runCatching {
                if (value.startsWith("P")) {
                    if ('-' in value || '+' in value) null else java.time.Duration.parse(value)
                        .takeIf { !it.isNegative && it.nano == 0 && it.seconds < java.time.Instant.now().epochSecond }?.seconds
                } else {
                    val now = java.time.Instant.now().epochSecond
                    val published = java.time.Instant.parse(value)
                    if (published.nano == 0 && published.epochSecond in 1L..now) now - published.epochSecond else null
                }
            }.getOrNull()
        }
        if (seeds == null && age == null) return null
        return SourceMeasurement.Swarm(hash.lowercase(), observedMs, seeds, age)
    }

    private val exactHash = Regex("[0-9a-fA-F]{40}")

    /// `size` coerces from a JSON number OR a numeric string (the index emits both), null when absent/garbage.
    private fun parseSize(raw: Any?): Long? = when (raw) {
        is Number -> raw.toLong()
        is String -> raw.toDoubleOrNull()?.toLong()
        else -> null
    }

    /// Build a [StreamSource] from one search item. Usenet vs torrent is discriminated by the index's own
    /// `type` field / the presence of an nzb link, NEVER by hash-emptiness: EVERY item carries a non-empty
    /// `hash` (for usenet it is the NZB md5), so keying usenet on an empty hash mis-mapped every usenet result
    /// into a bogus torrent. Items with neither identity are dropped. Mirrors Apple `stream(from:)`.
    private fun streamFrom(item: Item): StreamSource? {
        val displayName = item.rawTitle ?: item.title ?: "TorBox Search"
        val sizeSuffix = item.size?.let { " · ${humanSize(it)}" }.orEmpty()
        // The index's own cache-check (`check_cache=true`): a text marker so StreamRanking.isCached lights the
        // cache badge + within-tier cache bonus with no extra provider round trip.
        val cachedSuffix = if (item.cached == true) " · ⚡ Cached" else ""

        // USENET: typed usenet by the index, or carrying an nzb link.
        if (item.type?.lowercase() == "usenet" || !item.nzb.isNullOrEmpty()) {
            val nzb = (item.nzb ?: item.link).orEmpty()
            if (nzb.isEmpty() || !nzb.lowercase().startsWith("http")) return null
            val desc = "TorBox Usenet$sizeSuffix$cachedSuffix"
            return makeUsenet(
                name = "📰 $displayName",
                description = desc,
                nzbUrl = nzb,
                knownHash = item.hash?.trim()?.lowercase()?.ifEmpty { null },
            )
        }

        // TORRENT: an infohash (or a magnet we can pull one from).
        val hash = torrentHash(item)
        if (!hash.isNullOrEmpty()) {
            val seeders = item.seeders?.let { " · 👤 $it" }.orEmpty()
            val desc = "TorBox Search$sizeSuffix$seeders$cachedSuffix"
            return makeTorrent(name = displayName, description = desc, infoHash = hash.lowercase(),
                measurement = item.measurement)
        }
        return null
    }

    /// A torrent item's infohash: the explicit `hash`, else parsed from the magnet `xt=urn:btih:`. Mirrors
    /// Apple `torrentHash`.
    private fun torrentHash(item: Item): String? {
        if (!item.hash.isNullOrEmpty()) return item.hash
        val magnet = item.magnet ?: return null
        val idx = magnet.indexOf("btih:", ignoreCase = true)
        if (idx < 0) return null
        val after = magnet.substring(idx + "btih:".length)
        val hex = after.takeWhile { it.isHexDigit() }
        return hex.ifEmpty { null }
    }

    /// A raw torrent search stream: the infohash is both the id handle (so the debrid resolve path reads it
    /// verbatim) and the [StreamSource.infoHash] the ranker tiers on. [StreamSource.isTorrent] = true so the
    /// ranker classifies it as a torrent (Android has no `sources` trackers field, so magnet trackers are
    /// dropped; the debrid resolve keys on the infohash alone).
    private fun makeTorrent(
        name: String, description: String, infoHash: String, measurement: SourceMeasurement.Swarm?,
    ): StreamSource = StreamSource(
        id = "$infoHash#$name#$description",
        addon = GROUP_ADDON,
        title = name,
        description = description,
        isTorrent = true,
        infoHash = infoHash,
        measurement = measurement,
    )

    /// A usenet search stream: a non-null [StreamSource.nzbUrl] with no [StreamSource.url] makes the ranker
    /// report `isUsenet`, so the existing TorBox usenet resolve path plays it with the user's own account.
    private fun makeUsenet(
        name: String,
        description: String,
        nzbUrl: String,
        knownHash: String?,
    ): StreamSource = StreamSource(
        id = "$nzbUrl#$name#$description",
        addon = GROUP_ADDON,
        title = name,
        description = description,
        nzbUrl = nzbUrl,
        usenetKnownHash = knownHash,
    )

    /// A binary byte size ("12.4 GB" / "850 MB") in the shape StreamRanking's size regex reads (locale-US so
    /// the decimal separator is always '.'). Mirrors Apple `ByteCountFormatter(.binary)`.
    private fun humanSize(bytes: Long): String {
        if (bytes <= 0) return ""
        val gb = bytes / 1_073_741_824.0
        if (gb >= 1.0) return String.format(java.util.Locale.US, "%.1f GB", gb)
        val mb = bytes / 1_048_576.0
        if (mb >= 1.0) return String.format(java.util.Locale.US, "%.0f MB", mb)
        val kb = bytes / 1024.0
        return String.format(java.util.Locale.US, "%.0f KB", kb)
    }

    /// The stable group label the merged TorBox search sources render under (matches Apple's
    /// `CoreStreamSourceGroup(addon: "TorBox Search")`).
    const val GROUP_ADDON = "TorBox Search"

    /// The stable group id [TorBoxSearchSource.merge] stamps, so a source-list UI can find it without a magic
    /// string.
    const val GROUP_ID = "vortx.torbox.search"

    // ---- org.json helpers (org.json returns the string "null" from optString) ----

    private fun JSONObject.optStringOrNull(key: String): String? {
        if (!has(key) || isNull(key)) return null
        return optString(key).ifBlank { null }
    }

    private fun Char.isHexDigit(): Boolean = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}

/// A per-detail-view contributor that fetches TorBox search results for the current title and publishes them
/// as an extra source group to MERGE into the list (mirrors the media-server contributor shape). Gated on a
/// TorBox key; no key = no fetch = empty group = the list is unchanged. De-dups by imdb id so a re-render of
/// the same title does not re-hit the index. The Kotlin port of Apple `TorBoxSearchSource` (the `@StateObject`
/// class): `@Published streams` becomes a [StateFlow], the SwiftUI `Task` becomes a coroutine [Job] on an
/// owned scope, and the session cache / cooldown / in-flight bookkeeping is preserved field-for-field.
class TorBoxSearchSource private constructor(
    private val viewerAccess: () -> Any?,
    private val torBoxCredential: () -> Credential,
    private val authorizeAndIssue: (Credential, () -> Unit) -> Boolean,
    private val scope: CoroutineScope,
    private val fetchStreams: suspend (String, Int?, Int?, String, (() -> Unit) -> Boolean) -> TorBoxSearch.Result,
) {
    internal data class Credential(val key: String, val revision: Long)

    constructor(
        debridKeys: DebridKeys,
        /// The scope the fetch coroutines run on. Owned + cancellable via [close]; defaults to an IO scope so
        /// a caller that never provides one still works standalone (matching Apple's self-owned `Task`).
        scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    ) : this(
        { com.vortx.android.profile.ProfileStore.sharedOrNull()?.preparedPlaybackAccess },
        {
            debridKeys.credentialSnapshot(DebridService.TOR_BOX).let {
                Credential(it.key, it.revision)
            }
        },
        { expected, issue ->
            debridKeys.authorizeAndIssue(
                DebridService.TOR_BOX,
                expected.key,
                expected.revision,
                issue,
            )
        },
        scope,
        TorBoxSearch::streams,
    )

    /// Deterministic test seam for the asynchronous fetch boundary. Production always uses the public
    /// [DebridKeys] constructor above.
    internal constructor(
        scope: CoroutineScope,
        fetchStreams: suspend (String, Int?, Int?, String) -> TorBoxSearch.Result,
        viewerAccess: () -> Any? = { null },
        torBoxCredential: () -> Credential = { Credential("test-key", 0L) },
    ) : this(
        viewerAccess,
        torBoxCredential,
        { expected, issue ->
            if (torBoxCredential() != expected) {
                false
            } else {
                issue()
                true
            }
        },
        scope,
        { imdbId, season, episode, key, issue ->
            if (issue {}) {
                fetchStreams(imdbId, season, episode, key)
            } else {
                TorBoxSearch.Result(emptyList(), rateLimited = false, transportError = false)
            }
        },
    )

    private val _streams = MutableStateFlow<List<StreamSource>>(emptyList())

    /// The extra streams from the search index, ready to merge. Empty until a fetch completes (and always with
    /// no TorBox key). One group so the source list shows a single "TorBox Search" section. Mirrors Apple's
    /// `@Published streams`.
    val streams: StateFlow<List<StreamSource>> = _streams.asStateFlow()
    private val _settlement = MutableStateFlow(SourceContributorSettlement())
    val settlement: StateFlow<SourceContributorSettlement> = _settlement.asStateFlow()

    private val epochCounter = AtomicInteger(0)
    private val stateLock = Any()

    /// Monotonic epoch bumped whenever [streams] is REPLACED. [com.vortx.android.engine.SourceListModel] folds
    /// this into its O(1) rebuild signature (a single Int compare instead of hashing the array). Mirrors the
    /// Apple `epoch`.
    val epoch: Int get() = epochCounter.get()

    private var shownKey: String? = null
    private var shownGeneration: Long = -1L
    /// Canonical title/episode identity for the currently published rows. Read through [streamsFor] so the
    /// source-list assembler can reject a contributor snapshot owned by a different detail target.
    private var publishedContentId: String? = null
    private var inFlightKey: String? = null
    private var inFlightGeneration: Long = -1L
    private val cache = HashMap<String, List<StreamSource>>()
    // The 429/transport-error backoff is NOT instance state anymore: it lives in the shared
    // [ProviderCircuitBreaker], keyed by (provider, contentId). This class is rebuilt per detail screen, so a
    // `cooldownUntilMs` kept HERE was forgotten every time a screen was torn down and rebuilt (every
    // navigation away and back), letting the next screen re-fire the request that just got rate-limited.
    // `shouldAttempt`/`recordFailure`/`recordSuccess` below are the replacement; every instance shares the
    // same breaker state. Mirrors the Apple TorBoxSearchSource circuit-breaker port.
    private var job: Job? = null
    private var activeCredentialRevision: Long? = null

    /// Fetch search results for [imdbId] if the user has a TorBox key. Fail-soft, session-cached, and backed
    /// off during a scraper cooldown. Safe to call on every meta change. Pass [season]/[episode] from an
    /// episode context so the index scopes results to that episode (null = movie level). Mirrors Apple
    /// `refresh`.
    fun refresh(
        imdbId: String?,
        season: Int? = null,
        episode: Int? = null,
        requestGeneration: Long = 0L,
    ) {
        val viewer = PlaybackOwnerEpoch.capture()
        val access = viewerAccess
        val selection = access()
        val displayRevision = DebridKeys.credentialRevision.value
        val credential = torBoxCredential()
        val key = credential.key
        if (key.isEmpty()) {
            closeGate(credential.revision, requestGeneration)
            return
        }
        val contentId = CanonicalContentIdentity.imdb(imdbId, season, episode)
        if (contentId == null) {
            closeGate(credential.revision, requestGeneration)
            return
        }
        val canonicalImdbId = contentId.substringBefore(':')
        val fetchKey = contentId
        val launched = synchronized(stateLock) {
            replaceCredentialRevisionLocked(credential.revision)
            // New title: publish its cached results (or clear), so the prior title's streams never linger.
            if (fetchKey != shownKey || requestGeneration != shownGeneration) {
                job?.cancel()
                job = null
                inFlightKey = null
                inFlightGeneration = -1L
                shownKey = fetchKey
                shownGeneration = requestGeneration
                publishedContentId = contentId
                publishLocked(cache[fetchKey] ?: emptyList())
            }
            if (cache.containsKey(fetchKey)) {
                _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
                return
            }
            if (inFlightKey == fetchKey && inFlightGeneration == requestGeneration) {
                _settlement.value = SourceContributorSettlement(requestGeneration, settled = false)
                return
            }

            job?.cancel()
            inFlightKey = fetchKey
            inFlightGeneration = requestGeneration
            _settlement.value = SourceContributorSettlement(requestGeneration, settled = false)
            scope.launch(start = CoroutineStart.LAZY) {
                val ownerJob = coroutineContext[Job]
                try {
                    // Ask the SHARED breaker, not instance state: an open circuit here means some earlier
                    // caller (possibly a now-dead screen) already saw TorBox back off for this exact content
                    // id, and that memory must survive this screen's own lifetime. `shouldAttempt` also grants
                    // at most one half-open probe once the cooldown elapses, so this refresh may be the probe
                    // owner even while the circuit was open a moment ago. On a closed circuit the `finally`
                    // block releases the in-flight slot and publishes the terminal settlement.
                    if (!ProviderCircuitBreaker.shared.shouldAttempt(DebridService.TOR_BOX.id, fetchKey)) {
                        Log.i(TAG, "circuit open for id=$canonicalImdbId, skipping fetch")
                        return@launch
                    }
                    val result = fetchStreams(canonicalImdbId, season, episode, key) { issue ->
                        authorizeAndIssue(credential, issue)
                    }
                    if (!isActive) return@launch
                    synchronized(stateLock) {
                        // A newer refresh may have canceled this fetch and claimed the slot. A late blocking
                        // response must never clear or publish over that newer request.
                        if (
                            job !== ownerJob ||
                            inFlightKey != fetchKey ||
                            inFlightGeneration != requestGeneration ||
                            shownGeneration != requestGeneration
                        ) return@synchronized
                        inFlightKey = null
                        inFlightGeneration = -1L
                        job = null
                        // A credential mutation while the request was in flight retires this result. This is
                        // the completion-side half of the gate fence; a cleared or replaced key cannot publish
                        // streams fetched under the prior credential.
                        val currentCredential = torBoxCredential()
                        if (
                            currentCredential.revision != credential.revision ||
                            currentCredential.key != key
                        ) {
                            // This request generation is retired, but it is still a completed contributor.
                            // Publish that terminal state explicitly before changing credential ownership so
                            // an assembler waiting on this generation cannot remain stuck at unsettled.
                            _settlement.value =
                                SourceContributorSettlement(requestGeneration, settled = true)
                            replaceCredentialRevisionLocked(currentCredential.revision)
                            shownKey = null
                            publishedContentId = null
                            if (_streams.value.isNotEmpty()) publishLocked(emptyList())
                            return@synchronized
                        }
                        if (result.rateLimited) {
                            // A refusal is not a completed empty search. Re-fetch after its cooldown.
                            ProviderCircuitBreaker.shared.recordFailure(
                                DebridService.TOR_BOX.id,
                                fetchKey,
                                ProviderCircuitBreaker.Phase.DISCOVER,
                                ProviderCircuitBreaker.FailureReason.HttpStatus(result.cooldownStatus),
                                retryAfterMs = result.retryAfterMs,
                            )
                            Log.i(TAG, "rate-limited (scraper cooldown)")
                        } else if (result.transportError) {
                            // At least one request failed. Do not cache an incomplete result.
                            // A single blip must self-heal immediately on the next
                            // attempt (the breaker only trips after a PERSISTENT streak for a plain transport
                            // failure), so a dead host is probed occasionally instead of firing failing lookups
                            // on every open.
                            ProviderCircuitBreaker.shared.recordFailure(
                                DebridService.TOR_BOX.id,
                                fetchKey,
                                ProviderCircuitBreaker.Phase.DISCOVER,
                                ProviderCircuitBreaker.FailureReason.Other("transport"),
                            )
                            Log.i(TAG, "transport error for id=$canonicalImdbId, not caching, will retry")
                        } else {
                            // A completed HTTP response with results (or a legit empty 200): the host is
                            // reachable, so reset the breaker before caching.
                            ProviderCircuitBreaker.shared.recordSuccess(DebridService.TOR_BOX.id, fetchKey)
                            Log.i(TAG, "fetched ${result.streams.size} stream(s) for id=$canonicalImdbId")
                        }
                        // A refused search still leaves its successful sibling usable for this selection.
                        // Only a complete response may satisfy a later refresh from cache.
                        val complete = !result.rateLimited && !result.transportError
                        if (complete || result.streams.isNotEmpty()) {
                            // Bind before caching. Revisiting a title must not reassign a prior viewer's count.
                            val currentViewer = {
                                viewer != null && PlaybackOwnerEpoch.isCurrent(viewer) &&
                                    selection != null && selection === access() &&
                                    DebridKeys.credentialRevision.value == displayRevision
                            }
                            val rows = result.streams.map { row ->
                                val fact = row.measurement as? SourceMeasurement.Swarm ?: return@map row
                                row.copy(measurement = fact.copy(currentViewer = currentViewer))
                            }
                            if (complete) cache[fetchKey] = rows
                            if (shownKey == fetchKey) publishLocked(rows)
                        }
                        _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
                    }
                } finally {
                    synchronized(stateLock) {
                        // Also release a fetch canceled before it could return (including a canceled scope).
                        // Identity checks keep an obsolete completion from clobbering a newer request.
                        if (
                            job === ownerJob &&
                            inFlightKey == fetchKey &&
                            inFlightGeneration == requestGeneration
                        ) {
                            inFlightKey = null
                            inFlightGeneration = -1L
                            job = null
                            _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
                        }
                    }
                }
            }.also { job = it }
        }
        launched.start()
    }

    /// Close the configured-key lifecycle synchronously. A detail target installs its new generation only
    /// after [refresh] returns, so clearing the prior target here prevents its streams from being relabeled as
    /// the new target when the key gate is closed. A new credential revision also retires cache and cooldown.
    private fun closeGate(credentialRevision: Long, requestGeneration: Long) {
        synchronized(stateLock) {
            replaceCredentialRevisionLocked(credentialRevision)
            job?.cancel()
            job = null
            inFlightKey = null
            inFlightGeneration = -1L
            shownKey = null
            shownGeneration = -1L
            publishedContentId = null
            if (_streams.value.isNotEmpty()) publishLocked(emptyList())
            _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
        }
    }

    /** Caller holds [stateLock]. Credential changes retire every result and cooldown from the prior key. */
    private fun replaceCredentialRevisionLocked(revision: Long) {
        if (activeCredentialRevision == revision) return
        activeCredentialRevision = revision
        job?.cancel()
        job = null
        inFlightKey = null
        inFlightGeneration = -1L
        shownKey = null
        shownGeneration = -1L
        publishedContentId = null
        cache.clear()
        if (_streams.value.isNotEmpty()) publishLocked(emptyList())
    }

    data class Snapshot(val streams: List<StreamSource>, val epoch: Int)

    /// Snapshot the epoch and only rows whose canonical title/episode identity owns [contentId]. Taking all
    /// three values under the contributor lock keeps the assembler from memoizing old rows with a new epoch.
    fun snapshotFor(contentId: String?): Snapshot = synchronized(stateLock) {
        Snapshot(
            streams = if (contentId != null && publishedContentId == contentId) _streams.value else emptyList(),
            epoch = epochCounter.get(),
        )
    }

    fun streamsFor(contentId: String?): List<StreamSource> = snapshotFor(contentId).streams

    internal fun expireWaitingEvidence(
        contentId: String, generation: Long, epoch: Int, nowMs: Long = android.os.SystemClock.elapsedRealtime(),
    ) {
        synchronized(stateLock) {
            if (contentId != shownKey || contentId != publishedContentId || generation != shownGeneration ||
                epochCounter.get() != epoch) return
            val rows = _streams.value
            val updated = rows.map { row ->
                val observation = row.measurement as? SourceMeasurement.Swarm
                if (observation != null && nowMs - observation.observedMs >= SourceLimits.SWARM_WINDOW_MS)
                    row.copy(measurement = null) else row
            }
            if (updated == rows) return
            // Expiry must not turn a visible partial response into a completed search.
            if (contentId in cache) cache[contentId] = updated
            publishLocked(updated)
        }
    }

    // A positive account result supersedes an earlier search miss. Retire only the waiting
    // observation, never reclassify this row or mint a playback or cache credential.
    internal fun retireWaitingEvidence(contentId: String?, generation: Long, revision: Long, ready: Set<String>) {
        if (contentId == null || ready.isEmpty() || revision < 0L) return
        synchronized(stateLock) {
            if (contentId != shownKey || contentId != publishedContentId || generation != shownGeneration ||
                revision != activeCredentialRevision) return
            val rows = _streams.value
            fun superseded(row: StreamSource) = (row.measurement as? SourceMeasurement.Swarm)?.hash?.let(ready::contains) == true
            if (rows.none(::superseded)) return
            val updated = rows.map { row -> if (superseded(row)) row.copy(measurement = null) else row }
            if (contentId in cache) cache[contentId] = updated
            publishLocked(updated)
        }
    }

    /// Empty the PUBLISHED results (and the shown-key, so a later refresh for the same title re-publishes from
    /// cache instead of being deduped into staying empty) WITHOUT touching the session cache, the in-flight
    /// bookkeeping, or the scraper-cooldown state (those protect the TorBox allowance for the whole session).
    /// Mirrors Apple `clearResults`. A still-in-flight fetch is left running ON PURPOSE (the shownKey guard
    /// already blocks a stale publish).
    fun clearResults() {
        synchronized(stateLock) {
            shownKey = null
            shownGeneration = -1L
            publishedContentId = null
            if (_streams.value.isNotEmpty()) publishLocked(emptyList())
        }
    }

    /** Cancel all work and clear rows when the profile/source owner changes. */
    fun reset(requestGeneration: Long, clearCache: Boolean = false) {
        synchronized(stateLock) {
            job?.cancel()
            job = null
            inFlightKey = null
            inFlightGeneration = -1L
            shownKey = null
            shownGeneration = -1L
            publishedContentId = null
            if (clearCache) cache.clear()
            if (_streams.value.isNotEmpty()) publishLocked(emptyList())
            _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
        }
    }

    /// Cancel any in-flight fetch and tear down the owned scope. Call when the owning screen goes away.
    fun close() {
        synchronized(stateLock) {
            job?.cancel()
            job = null
            inFlightKey = null
            inFlightGeneration = -1L
        }
        scope.coroutineContext[Job]?.cancel()
    }

    /// Merge the fetched search streams into [groups] as one extra group. Returns [groups] unchanged when
    /// there is nothing to add. Mirrors Apple `merged(into:)`.
    fun merged(into: List<StreamGroup>): List<StreamGroup> = merge(_streams.value, into)

    /// Caller holds [stateLock].
    private fun publishLocked(value: List<StreamSource>) {
        // A later positive cache check, expiry or withdrawal also retires already borrowed rows.
        val counter = epochCounter
        val publication = counter.incrementAndGet()
        val currentPublication = { counter.get() == publication }
        _streams.value = value.map { row ->
            val fact = row.measurement as? SourceMeasurement.Swarm ?: return@map row
            row.copy(measurement = fact.copy(currentPublication = currentPublication))
        }
    }

    companion object {
        private const val TAG = "torbox-search"

        /// The pure merge: append the fetched search streams as one extra group, deduped against the streams
        /// already present (by infoHash for torrents, nzbUrl for usenet, url otherwise). Returns [groups]
        /// unchanged when there is nothing to add, so a no-key / empty-result path is a pure pass-through.
        /// Mirrors Apple `TorBoxSearchSource.merge`.
        fun merge(extra: List<StreamSource>, groups: List<StreamGroup>): List<StreamGroup> {
            if (extra.isEmpty()) return groups
            val seenHashes = HashSet<String>()
            val seenNzb = HashSet<String>()
            val seenUrls = HashSet<String>()
            for (group in groups) {
                for (s in group.streams) {
                    s.infoHash?.lowercase()?.let { seenHashes.add(it) }
                    s.nzbUrl?.let { seenNzb.add(it) }
                    s.url?.let { seenUrls.add(it) }
                }
            }
            val fresh = extra.filter { s ->
                val h = s.infoHash?.lowercase()
                val n = s.nzbUrl
                val u = s.url
                when {
                    h != null -> h !in seenHashes
                    n != null -> n !in seenNzb
                    u != null -> u !in seenUrls
                    else -> true
                }
            }
            if (fresh.isEmpty()) return groups
            Log.d(TAG, "merged ${fresh.size} new row(s) into ${groups.size} group(s)")
            return groups + StreamGroup(addon = TorBoxSearch.GROUP_ADDON, streams = fresh,
                pinOrigin = com.vortx.android.sources.SourcePinOrigin.local(TorBoxSearch.GROUP_ID))
        }
    }
}
