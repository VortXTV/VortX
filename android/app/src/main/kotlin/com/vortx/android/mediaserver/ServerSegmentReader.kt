package com.vortx.android.mediaserver

import com.vortx.android.model.Playable
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SegmentResolver
import com.vortx.android.skip.SkipSegment
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.json.JSONArray
import org.json.JSONObject

/** Only an explicitly chosen, still-mounted original with the measured file runtime can make a read. */
internal fun Playable.serverSegmentReader(durationMs: Long): ServerSegmentReader? {
    val lease = playbackLease as? MediaServerPlayback ?: return null
    val reader = lease.segmentReader ?: return null
    return reader.takeIf { !isLive && !isTrailer && url == lease.handle && durationMs == reader.durationMs &&
        lease.active() && providerIsCurrent() }
}

/** Both APIs describe an item, not a cut. Keep this proof inside the playback lease, never a public row. */
internal class ServerSegmentReader private constructor(
    private val config: MediaServerConfig,
    private val hit: MediaServerHit,
    private val base: String,
    private val http: MediaServerHttp,
) {
    val durationMs = requireNotNull(hit.durationMs)

    companion object {
        private val guid = Regex("[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}")

        fun forSelection(config: MediaServerConfig, hit: MediaServerHit, calls: Call.Factory): ServerSegmentReader? {
            if (hit.serverId != config.id || hit.kind != config.kind || hit.hasAlternateCuts ||
                hit.mediaSourceCount != 1 || hit.partCount != 1 || hit.editionId.isNullOrBlank() ||
                hit.partId.isNullOrBlank() || (hit.sizeBytes ?: 0L) <= 0L ||
                (hit.durationMs ?: 0L) !in 1..86_400_000L || !validServerField(config.apiKey)) return null
            val base = when (config.kind) {
                MediaServerKind.EMBY -> return null
                MediaServerKind.JELLYFIN -> {
                    if (config.userId.isBlank() || !guid.matches(hit.itemId) || hit.itemVersion.isNullOrBlank() ||
                        hit.itemId != hit.mediaSourceId || hit.itemId != hit.editionId || hit.itemId != hit.partId) return null
                    MediaServerResolve.normalizedBase(config.baseUrl)
                }
                MediaServerKind.PLEX -> {
                    // Plex records have no Jellyfin UserId. Use only the authenticated part's exact route.
                    if (hit.editionLabel != null || hit.itemId.toLongOrNull()?.takeIf { it > 0 }?.toString() != hit.itemId)
                        return null
                    config.urls.ifEmpty { listOf(config.baseUrl) }.mapNotNull(MediaServerResolve::normalizedBase)
                        .distinct().singleOrNull { root ->
                            hit.streamUrl.startsWith("$root/") &&
                                validPlexPart(hit.streamUrl.removePrefix(root).substringBefore('?'), hit.partId)
                        }
                }
            } ?: return null
            return ServerSegmentReader(config, hit, base, MediaServerHttp(calls))
        }
    }

    /** Each explicit check has its own identity. A stale completion cannot satisfy a later retry. */
    class Choice private constructor(val checking: Boolean, val markers: List<SegmentCandidate>?) {
        constructor() : this(false, null)

        @Volatile private var cancelled = false

        fun picked(): Choice {
            cancelled = true
            return if (!checking && markers.isNullOrEmpty()) Choice(true, null) else Choice()
        }

        suspend fun resolve(reader: ServerSegmentReader, playable: Playable, measuredDuration: () -> Long): Choice =
            if (checking) Choice(false, reader.read(playable) { if (cancelled) 0L else measuredDuration() }) else this
    }

    private suspend fun read(playable: Playable, measuredDuration: () -> Long): List<SegmentCandidate> =
        withContext(Dispatchers.IO) {
            fun current() = playable.serverSegmentReader(measuredDuration()) === this@ServerSegmentReader
            suspend fun get(url: String, headers: Map<String, String>): JSONObject? {
                if (!current()) return null
                val response = http.request("GET", url, headers, libraryCurrent = ::current)
                return if (response.status == 200 && current()) JSONObject(response.body) else null
            }
            try {
                if (!current()) return@withContext emptyList()
                val result = if (config.kind == MediaServerKind.JELLYFIN) {
                    val headers = config.accessHeaders()
                    val markers = get("$base/MediaSegments/${hit.itemId}", headers)?.optJSONArray("Items")
                        ?: return@withContext emptyList()
                    val candidates = markers.candidates(jellyfin = true)
                    if (candidates.isEmpty()) return@withContext emptyList()
                    // The segments endpoint carries no file validator. Recheck the original after reading it.
                    val url = base.toHttpUrl().newBuilder().addPathSegment("Items")
                        .addQueryParameter("Ids", hit.itemId).addQueryParameter("UserId", config.userId)
                        .addQueryParameter("Fields", "MediaSources,Etag,PlayAccess").build()
                    val item = get(url.toString(), headers)?.single("Items") ?: return@withContext emptyList()
                    candidates.takeIf { matchesJellyfin(item) }.orEmpty()
                } else {
                    val headers = mapOf("Accept" to "application/json", "X-Plex-Token" to config.apiKey,
                        "X-Plex-Product" to PlexClient.PRODUCT, "X-Plex-Client-Identifier" to MediaServerRepository.plexClientId)
                    val item = get("$base/library/metadata/${hit.itemId}?includeMarkers=1", headers)
                        ?.optJSONObject("MediaContainer")?.single("Metadata") ?: return@withContext emptyList()
                    if (!matchesPlex(item)) return@withContext emptyList()
                    item.optJSONArray("Marker")?.candidates(jellyfin = false).orEmpty()
                }
                result.takeIf { current() }.orEmpty()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Optional metadata access is independent of permission to play the original.
                emptyList()
            }
        }

    private fun JSONObject.single(field: String) =
        optJSONArray(field)?.takeIf { it.length() == 1 }?.optJSONObject(0)

    private fun matchesJellyfin(item: JSONObject): Boolean {
        val source = item.single("MediaSources") ?: return false
        return item.opt("Id") == hit.itemId && item.opt("Etag") == hit.itemVersion &&
            item.opt("Type") == (if (hit.type == "episode") "Episode" else "Movie") &&
            item.singleServerPart() && source.singleServerPart() &&
            item.opt("PlayAccess") == "Full" &&
            (!item.has("SupportsDirectPlay") || item.opt("SupportsDirectPlay") == true) &&
            (!source.has("SupportsDirectPlay") || source.opt("SupportsDirectPlay") == true) &&
            (!source.has("RequiresOpening") || source.opt("RequiresOpening") == false) &&
            (!item.has("RunTimeTicks") || item.serverAmount("RunTimeTicks")?.div(10000) == durationMs) &&
            source.opt("Id") == hit.editionId && source.serverAmount("Size") == hit.sizeBytes &&
            source.opt("Container") == hit.container && source.serverAmount("RunTimeTicks")?.div(10000) == durationMs
    }

    private fun matchesPlex(item: JSONObject): Boolean {
        val media = item.single("Media") ?: return false
        val part = media.single("Part") ?: return false
        return item.serverId("ratingKey") == hit.itemId && item.opt("type") == hit.type &&
            item.isNull("editionTitle") && media.serverId("id") == hit.editionId &&
            (media.isNull("partCount") || media.serverAmount("partCount") == 1L) &&
            part.serverId("id") == hit.partId && part.opt("key") == hit.streamUrl.removePrefix(base).substringBefore('?') &&
            part.serverAmount("size") == hit.sizeBytes &&
            listOf("accessible", "exists").all { part.isNull(it) || part.opt(it) == true || part.opt(it)?.toString() == "1" } &&
            (item.isNull("duration") || item.serverAmount("duration") == durationMs) &&
            (media.isNull("duration") || media.serverAmount("duration") == durationMs) &&
            (if (part.isNull("duration")) media else part).serverAmount("duration") == durationMs
    }

    private fun JSONArray.candidates(jellyfin: Boolean): List<SegmentCandidate> {
        if (length() !in 1..256) return emptyList()
        val unitsPerMs = if (jellyfin) 10_000L else 1L
        return (0 until length()).mapNotNull { index ->
            val row = optJSONObject(index) ?: return@mapNotNull null
            val kind = if (jellyfin) {
                val item = row.opt("ItemId") as? String ?: return@mapNotNull null
                if (!guid.matches(item) || !item.replace("-", "").equals(hit.itemId.replace("-", ""), true))
                    return@mapNotNull null
                when (row.opt("Type")) {
                    "Intro" -> SkipSegment.Kind.INTRO
                    "Recap" -> SkipSegment.Kind.RECAP
                    "Outro" -> SkipSegment.Kind.CREDITS
                    "Preview" -> SkipSegment.Kind.PREVIEW
                    else -> return@mapNotNull null
                }
            } else when (row.opt("type")) {
                "intro" -> SkipSegment.Kind.INTRO
                "credit", "credits" -> SkipSegment.Kind.CREDITS
                else -> return@mapNotNull null
            }
            val start = row.offset(if (jellyfin) "StartTicks" else "startTimeOffset") ?: return@mapNotNull null
            val end = row.offset(if (jellyfin) "EndTicks" else "endTimeOffset") ?: return@mapNotNull null
            if (start < 0L || end <= start || end > durationMs * unitsPerMs) return@mapNotNull null
            val candidate = SegmentCandidate(kind, start / (unitsPerMs * 1000.0), end / (unitsPerMs * 1000.0),
                SegmentCandidate.Source.SERVER, 1.0)
            candidate.takeIf { SegmentResolver.resolve(listOf(it), durationMs / 1000.0).isNotEmpty() }
        }
    }

    private fun JSONObject.offset(key: String): Long? = when (val number = opt(key)) {
        is Int -> number.toLong()
        is Long -> number
        else -> null
    }
}
