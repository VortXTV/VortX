package com.vortx.android.skip

import android.content.Context
import android.util.Log
import com.vortx.android.engine.OHJson
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import java.io.File
import java.math.BigDecimal
import java.net.URL
import java.security.MessageDigest
import kotlin.math.roundToLong

/// Layer 2: crowd-sourced skip timestamps merging our own keyless skip.vortx.tv worker (primary, VortX
/// edge-signed) with TheIntroDB (theintrodb.org), SkipDB (skipdb.tv), the user's optional custom mirror,
/// and AniSkip (anime). The mounted title and episode determine which providers can be queried.
/// Tracking and submission identities remain separate from these anonymous timestamp reads.
///
/// [init] wires the disk cache + config (idempotent). The player calls it before [candidates]; the store is
/// consulted through nullable guards, so an un-inited call still works (network only, no caching).
object SkipTimestampService {

    private const val TAG = "skiptimes"

    @Volatile private var store: SkipTimestampStore? = null

    /// Idempotent init: wire the disk cache (a JSON file in the app cache dir, mirroring Apple's caches-dir
    /// `skip-timestamps.json`) + the provider config. Safe to call from every entry point.
    fun init(context: Context) {
        if (store == null) {
            synchronized(this) {
                if (store == null) {
                    store = SkipTimestampStore(File(context.applicationContext.cacheDir, "skip-timestamps.json"))
                }
            }
        }
        SkipConfig.init(context)
    }

    /// The store, for [SkipDBClient.invalidateCache] to purge the VortX entry after a submit.
    internal fun storeOrNull(): SkipTimestampStore? = store

    /** A qualifier can confirm mounted coordinates. It can never supply missing episode metadata. */
    internal fun title(raw: String, season: Int?, episode: Int?): String? {
        if (raw.length > 48) return null
        val id = if (raw.startsWith("tt")) raw.substringBefore(':') else raw.split(':').take(2).joinToString(":")
        if (!supports(id)) return null
        // AniSkip has no season parameter. A special or later season needs a separate mapping
        // before its local number can identify the same timeline as a MAL episode.
        if (AniSkipService.supports(id) && season != null && season != 1) return null
        if (raw == id) return id
        if (episode == null || episode <= 0) return null
        if (season != null && raw == "$id:$season:$episode") return id
        return id.takeIf { AniSkipService.supports(it) && raw == "$id:$episode" }
    }

    /// All skip candidates for a title, merging skip.vortx.tv (primary, keyless) with the chosen crowd
    /// source(s), the user's optional custom provider, and AniSkip. The VortX worker already aggregates
    /// SkipDB plus capture-on-miss server-side, so it leads; the others stay as fallback. [metaId] is the
    /// current title id. Anime titles bypass every IMDb-only provider, including the configured mirror.
    suspend fun candidates(
        metaId: String,
        season: Int?,
        episode: Int?,
        durationSeconds: Double,
        confirmedSpecial: Boolean = false,
    ): List<SegmentCandidate> = coroutineScope {
        if (metaId.startsWith("mal:") || metaId.startsWith("kitsu:")) {
            val id = title(metaId, season, episode) ?: return@coroutineScope emptyList()
            return@coroutineScope AniSkipService.candidates(id, episode, durationSeconds)
        }
        if (!metaId.startsWith("tt")) {
            if (SkipConfig.provider == "skipdb") return@coroutineScope emptyList()
            return@coroutineScope theIntroDB(metaId, season, episode, durationSeconds)
        }
        // The mounted ID can prove an omitted season zero. Correct only the existing SkipDB query.
        val communitySeason = season ?: 0.takeIf { confirmedSpecial && episode != null }
        val vortx = async { vortxSkip(metaId, season, episode, durationSeconds) }
        val custom = async { customSkip(metaId, season, episode, durationSeconds) }
        val aniskip = async { AniSkipService.candidates(metaId, episode, durationSeconds) }
        val crowd = when (SkipConfig.provider) {
            "skipdb" -> async { skipDB(metaId, communitySeason, episode, durationSeconds) }
            "both" -> async {
                val introdb = async { theIntroDB(metaId, season, episode, durationSeconds) }
                val skipdb = async { skipDB(metaId, communitySeason, episode, durationSeconds) }
                introdb.await() + skipdb.await()
            }
            else -> async { theIntroDB(metaId, season, episode, durationSeconds) } // "theintrodb"
        }
        vortx.await() + crowd.await() + custom.await() + aniskip.await()
    }

    // Preserve the original millisecond clock after round-tripping through seconds.
    private fun cutKey(durationSeconds: Double): String {
        val ms = durationSeconds * 1000
        return if (ms.isFinite() && ms >= 1 && ms < Long.MAX_VALUE.toDouble()) ms.roundToLong().toString() else "none"
    }

    /// The worker accepts a title key only. Keep local hits and misses separate for every cut.
    fun vortxCacheKey(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double): String {
        val coordinates = if (season != null && episode != null) "$season:$episode" else "none:none"
        return "vortx:v2:$imdbId:$coordinates:${cutKey(durationSeconds)}"
    }

    fun supports(metaId: String): Boolean = TheIntroDBV4.supports(metaId) || AniSkipService.supports(metaId)

    // MARK: - Providers

    // Distinguish a failed scene parse from an absent scene until the read has been assessed.
    private val unreadableStory = StoredSpan("post_credit", null, null)
    private fun StoredSpan.invalidStory(): Boolean {
        if (kind != "post_credit") return false
        val start = startMs ?: return true
        return start < 0 || (endMs?.let { it <= start } == true)
    }

    // Earlier parsers discarded post-credit scenes, even when the same entry retained credits.
    // Refresh only that exact row on use. Offline, preserve the old buttons but never automate the tail.
    private suspend inline fun cached(
        key: String, duration: Double, confidence: Double = 0.9, direct: Boolean = false,
        fetch: () -> SkipTimestampStore.Entry?,
    ): List<SegmentCandidate> {
        val cache = store
        val revision = cache?.revision(key) ?: 0L
        val prior = cache?.entry(key)
        if (prior?.storyAware == true && prior.spans.none { it.invalidStory() }) {
            if (!direct) Log.i(TAG, "Skip cache hit: ${prior.spans.size} spans")
            return candidatesFrom(prior.spans, duration, confidence, direct)
        }
        val entry = fetch()
        currentCoroutineContext().ensureActive()
        if (entry != null) {
            // An uncertain tail leaves unrelated, verified opening cues available.
            if (entry.spans.any { it.invalidStory() }) {
                if (cache != null && (cache.entry(key) != prior || cache.revision(key) != revision)) return emptyList()
                val valid = entry.spans.filterNot { it.invalidStory() }
                val spans = valid.ifEmpty { prior?.spans.orEmpty() }
                return candidatesFrom(spans, duration, confidence, direct && valid.isNotEmpty()) +
                    SegmentCandidate.incompleteCache
            }
            if (cache?.store(entry, key, revision) == false) return emptyList()
            return candidatesFrom(entry.spans, duration, confidence, direct)
        }
        if (prior == null || cache.entry(key) != prior || cache.revision(key) != revision) return emptyList()
        return candidatesFrom(prior.spans, duration, confidence) + SegmentCandidate.incompleteCache
    }

    /// Layer 2 (primary): our self-hosted, keyless skip.vortx.tv worker (edge-signed).
    private suspend fun vortxSkip(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double): List<SegmentCandidate> {
        if (!IMDB_REGEX.matches(imdbId) || !durationSeconds.isFinite() ||
            kotlin.math.abs(durationSeconds * 1000) >= Long.MAX_VALUE.toDouble()) return emptyList()
        val key = vortxCacheKey(imdbId, season, episode, durationSeconds)
        return cached(key, durationSeconds, confidence = 0.95) {
            val lookup = if (season != null && episode != null) "imdb:$imdbId:$season:$episode" else "imdb:$imdbId"
            val res = SkipHttp.request("GET", "https://skip.vortx.tv/skip?key=$lookup")
            if (res.status != 200) {
                Log.i(TAG, "VortX skip non-200 (${res.status})")
                return@cached null
            }
            val spans = parseVortXSkip(res.body) ?: return@cached null
            Log.i(TAG, "${spans.size} spans from VortX")
            SkipTimestampStore.Entry(System.currentTimeMillis(), spans)
        }
    }

    /// Layer 2a: TheIntroDB crowd spans (any media, keyed by imdb/tmdb/tvdb id). Mirrors Apple theIntroDB.
    private suspend fun theIntroDB(metaId: String, season: Int?, episode: Int?, durationSeconds: Double): List<SegmentCandidate> {
        val lookup = TheIntroDBV4.lookup(metaId, season, episode, durationSeconds) ?: return emptyList()
        return cached(lookup.cacheKey, durationSeconds) {
            val res = SkipHttp.request("GET", lookup.url)
            when (val result = TheIntroDBV4.read(res.status, res.body)) {
                TheIntroDBV4.ReadResult.NotFound -> SkipTimestampStore.Entry.miss()
                is TheIntroDBV4.ReadResult.Media -> {
                    val spans = result.spans.map { StoredSpan(it.kind, it.startMs, it.endMs) }
                    SkipTimestampStore.Entry(System.currentTimeMillis(), spans)
                }
                TheIntroDBV4.ReadResult.EpisodeList, TheIntroDBV4.ReadResult.Versions,
                TheIntroDBV4.ReadResult.InvalidResponse, is TheIntroDBV4.ReadResult.HttpFailure -> {
                    // Invalid requests, throttling and outages are not missing media. Never retry on v3.
                    Log.i(TAG, "TheIntroDB v4 timestamp response unavailable")
                    null
                }
            }
        }
    }

    private const val COMMUNITY_CACHE = "skipdb:v3"

    // Keep the wire identity and original runtime, even when two cuts send the same whole second.
    private data class DirectLookup(val key: String, val query: String)

    private fun directLookup(
        cachePrefix: String, imdbId: String, season: Int?, episode: Int?, durationSeconds: Double,
    ): DirectLookup? {
        if (!IMDB_REGEX.matches(imdbId) || !durationSeconds.isFinite() || durationSeconds >= Int.MAX_VALUE + 1.0) return null
        val seconds = durationSeconds.takeIf { it > 0 }?.toInt()
        val coordinates = if (season != null && episode != null) "$season:$episode" else "none:none"
        val query = buildString {
            append("imdb_id=$imdbId")
            if (season != null && episode != null) append("&season=$season&episode=$episode")
            if (seconds != null) append("&duration=$seconds")
        }
        return DirectLookup("$cachePrefix:$imdbId:$coordinates:${seconds ?: "none"}:${cutKey(durationSeconds)}", query)
    }

    /** Editor hints only reuse the public result for this cut. A miss never starts a request. */
    internal suspend fun cachedIntroEnd(imdbId: String, season: Int?, episode: Int?, durationMs: Long): Int? {
        val provider = SkipConfig.provider
        if (provider != "both" && provider != "skipdb") return null
        if (durationMs !in 1L..Int.MAX_VALUE.toLong() || (season == null) != (episode == null)) return null
        val lookup = directLookup(COMMUNITY_CACHE, imdbId, season, episode, durationMs / 1000.0) ?: return null
        // A season median is neither an episode timestamp nor a substitute for a missing marker.
        val opening = store?.entry(lookup.key)?.spans?.singleOrNull { it.kind == "intro" } ?: return null
        val start = opening.startMs ?: return null
        val end = opening.endMs ?: return null
        if (start < 0 || end <= start || end > durationMs || end - start !in 5_000..300_000) return null
        return end.takeIf { SkipConfig.provider == provider }
    }

    /// Layer 2b: SkipDB crowd spans (any media, keyed by IMDB id only). Mirrors Apple `skipDB`.
    private suspend fun skipDB(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double): List<SegmentCandidate> =
        skipDBCompatible(
            base = "https://api.skipdb.tv", apiKey = SkipConfig.skipDBKey(),
            cachePrefix = COMMUNITY_CACHE,
            imdbId = imdbId, season = season, episode = episode, durationSeconds = durationSeconds,
        )

    /// Layer 2c: the user's optional custom SkipDB-compatible provider. Reuses the SkipDB read path,
    /// parameterized by base URL + key. Partition mirrors by endpoint without storing the URL.
    private suspend fun customSkip(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double): List<SegmentCandidate> {
        val base = CustomSkipProvider.baseURL() ?: return emptyList()
        return skipDBCompatible(
            base = base, apiKey = SkipConfig.customSkipKey(),
            cachePrefix = customPrefix(base) ?: return emptyList(),
            imdbId = imdbId, season = season, episode = episode, durationSeconds = durationSeconds,
        )
    }

    internal fun directCacheKey(
        imdbId: String, season: Int?, episode: Int?, durationSeconds: Double, customBase: String?,
    ): String? {
        val prefix = if (customBase == null) COMMUNITY_CACHE else customPrefix(customBase) ?: return null
        return directLookup(prefix, imdbId, season, episode, durationSeconds)?.key
    }

    private fun customPrefix(base: String): String? {
        val endpoint = runCatching { URL(base) }.getOrNull() ?: return null
        val normalized = buildString {
            append(endpoint.protocol.lowercase()).append("://")
            endpoint.userInfo?.let { append(it).append('@') }
            append(endpoint.host.lowercase())
            if (endpoint.port != -1 && endpoint.port != endpoint.defaultPort) append(':').append(endpoint.port)
            append(endpoint.file)
            endpoint.ref?.let { append('#').append(it) }
        }
        val digest = MessageDigest.getInstance("SHA-256").digest(normalized.toByteArray())
            .joinToString("") { "%02x".format(it) }
        return "customskip:v3:$digest"
    }

    /// Shared read path for any SkipDB-compatible `<base>/api/segments` endpoint. Keyed by IMDB id only.
    /// Mirrors Apple `skipDBCompatible`.
    private suspend fun skipDBCompatible(
        base: String, apiKey: String?, cachePrefix: String,
        imdbId: String, season: Int?, episode: Int?, durationSeconds: Double,
    ): List<SegmentCandidate> {
        val (key, query) = directLookup(cachePrefix, imdbId, season, episode, durationSeconds) ?: return emptyList()
        return cached(key, durationSeconds, direct = true) {
            val headers = if (apiKey != null) mapOf("Authorization" to "Bearer $apiKey") else emptyMap()
            // SkipHttp only signs VortX hosts. Both direct providers are third parties.
            val res = SkipHttp.request("GET", "$base/api/segments?$query", headers = headers)
            if (res.status == 404) return@cached SkipTimestampStore.Entry.miss()
            if (res.status != 200) return@cached null
            val parsed = parseSkipDB(res.body, imdbId, season, episode) ?: return@cached null
            SkipTimestampStore.Entry(System.currentTimeMillis(), parsed.first, parsed.second)
        }
    }

    /// null intro start = from 0; null credits end = to end of file. Mirrors Apple `candidates(from:...)`.
    internal fun candidatesFrom(spans: List<StoredSpan>, duration: Double, confidence: Double = 0.9,
                               direct: Boolean = false): List<SegmentCandidate> =
        spans.mapNotNull { span ->
            if (span.kind == "post_credit") {
                val start = span.startMs?.takeIf { it >= 0 } ?: return@mapNotNull null
                return@mapNotNull SegmentCandidate.story(start / 1000.0, span.endMs?.let { it / 1000.0 },
                    SegmentCandidate.Source.CROWD_API)
            }
            val kind = SkipSegment.Kind.fromRaw(span.kind) ?: return@mapNotNull null
            val start = span.startMs?.let { it / 1000.0 } ?: 0.0
            val end = span.endMs?.let { it / 1000.0 } ?: duration
            SegmentCandidate(kind, start, end, SegmentCandidate.Source.CROWD_API,
                span.confidence?.coerceAtMost(confidence) ?: confidence,
                releaseMatched = direct && span.releaseMatched && duration > 0 && start >= 0 && end <= duration && span.endMs != null,
                identityMatched = direct && span.identityMatched && span.startMs != null,
                boundedTiming = span.startMs != null && span.endMs != null)
        }

    // MARK: - Response parsing (org.json equivalents of the Apple Decodable structs)

    /// SkipDB `/api/segments`: one object per type (or null / excluded). `outro` maps to "credits". Returns
    /// (spans, intro_length_estimate_ms). Include a span only when start_ms is present (Apple's guard).
    internal fun parseSkipDB(body: String, imdbId: String, season: Int?, episode: Int?): Pair<List<StoredSpan>, Int?>? {
        // Preserve raw number tokens. Android's JSONObject rounds decimals and can reject the
        // entire body for a single overflowing exponent, taking valid neighbouring spans with it.
        val root = runCatching { OHJson.Obj(body.toByteArray()) }.getOrNull() ?: return null
        // A legacy mirror may omit identity. Never store an explicit mismatch as a hit or a miss.
        if (root["imdb_id"] != null && runCatching { root.text("imdb_id") }.getOrNull() != imdbId) return null
        if (root["season"] != null || root["episode"] != null) {
            fun matches(field: String, value: Int?) = root[field] != null &&
                if (value == null) root.isNull(field) else root.exactInt(field) == value
            if (!matches("season", season) || !matches("episode", episode)) return null
        }
        // A legacy response may still supply a button. Only an explicit echo can confirm a second clock.
        val confirmed = root["imdb_id"] != null && (season == null && episode == null ||
            season != null && episode != null && root["season"] != null && root["episode"] != null)
        val segments = runCatching { root.obj("segments") }.getOrNull() ?: return null
        val out = mutableListOf<StoredSpan>()
        val estimate = root.exactInt("intro_length_estimate_ms")?.takeIf { it >= 0 }
        var malformed = !root.isNull("intro_length_estimate_ms") && estimate == null
        for (wire in listOf("intro", "recap", "outro", "preview", "post_credit")) {
            if (segments.isNull(wire)) continue
            val span = runCatching { segments.obj(wire) }.getOrNull()
            if (wire == "post_credit" && runCatching { span?.text("match") }.getOrNull() == "out-of-range") continue
            val start = span?.exactInt("start_ms")
            val end = span?.exactInt("end_ms")
            if (span == null || start == null || (end == null && !span.isNull("end_ms"))) {
                if (wire == "post_credit") out.add(unreadableStory)
                malformed = true
                continue
            }
            // Only absent evidence is legacy. Explicit null and wrong types invalidate that span.
            val match = if (span["match"] == null) "agnostic" else runCatching { span.text("match") }.getOrNull()
            val confidence = if (span["confidence"] != null) {
                // Check decimal bounds before a Double conversion can round out-of-range values to 0 or 1.
                span.number("confidence")?.takeIf { it in BigDecimal.ZERO..BigDecimal.ONE }?.toDouble()
            } else 0.9
            if (confidence == null || match !in SKIP_DB_MATCHES) {
                if (wire == "post_credit") out.add(unreadableStory)
                malformed = true
                continue
            }
            if (match == "out-of-range") continue
            val kind = if (wire == "outro") "credits" else wire
            out.add(StoredSpan(kind, start, end, confidence.coerceAtMost(0.9), releaseMatched = match == "exact",
                identityMatched = confirmed && match == "exact"))
        }
        if (out.isEmpty() && malformed) return null
        return Pair(out, estimate)
    }

    private val SKIP_DB_MATCHES = setOf("exact", "shifted", "agnostic", "out-of-range")

    private fun OHJson.Obj.isNull(field: String) = this[field]?.contentEquals(OHJson.literal("null")) != false

    private fun OHJson.Obj.number(field: String) = this[field]?.let { OHJson.utf8(it).toBigDecimalOrNull() }

    private fun OHJson.Obj.exactInt(field: String) = runCatching { number(field)?.intValueExact() }.getOrNull()

    /// skip.vortx.tv `/skip`: `{ "segments": { "<type>": { "start_ms", "end_ms", ... }, ... } }`. Types are
    /// intro / recap / outro / preview / post_credit; `outro` maps to "credits" and `post_credit` only protects playback.
    private fun parseVortXSkip(body: String): List<StoredSpan>? {
        val root = runCatching { JSONObject(body) }.getOrNull() ?: return null
        // A genuine miss returns `{"segments": {}}` (present, empty -> optJSONObject is a non-null empty
        // object, parsed to []), which the caller caches. A response with NO `segments` key is malformed
        // (Apple's `VortXSkipResponse.segments` is non-optional), so return null (no cache).
        val segments = root.optJSONObject("segments") ?: return null
        val out = mutableListOf<StoredSpan>()
        addSpan(out, segments, wire = "intro", kind = "intro")
        addSpan(out, segments, wire = "recap", kind = "recap")
        addSpan(out, segments, wire = "outro", kind = "credits")
        addSpan(out, segments, wire = "preview", kind = "preview")
        addSpan(out, segments, wire = "post_credit", kind = "post_credit")
        if (!segments.isNull("post_credit") && out.none { it.kind == "post_credit" }) out.add(unreadableStory)
        // Malformed-only replies do not confirm that this title has no story.
        if (out.isEmpty() && listOf("intro", "recap", "outro", "preview", "post_credit").any { !segments.isNull(it) }) {
            return null
        }
        return out
    }

    /// Append the [wire]-named segment under [kind] IFF present and it carries a start_ms (Apple's
    /// `guard let s = span, s.start_ms != nil`).
    private fun addSpan(out: MutableList<StoredSpan>, segments: JSONObject, wire: String, kind: String) {
        val span = segments.optJSONObject(wire) ?: return
        fun milliseconds(field: String): Int? = (span.opt(field) as? Number)?.let {
            runCatching { it.toString().toBigDecimal().intValueExact() }.getOrNull()
        }
        val startMs = milliseconds("start_ms") ?: return
        val endMs = milliseconds("end_ms")
        if (endMs == null && !span.isNull("end_ms")) return
        out.add(StoredSpan(kind, startMs, endMs))
    }

    private val IMDB_REGEX = Regex("^tt\\d{7,8}$")
}
