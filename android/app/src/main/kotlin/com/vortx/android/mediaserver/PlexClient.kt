package com.vortx.android.mediaserver

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.UUID

/// Plex AUTH (PIN link against plex.tv) plus the Plex resolver ([PlexProvider]). Kotlin port of the Plex
/// halves of `app/SourcesShared/MediaServerAuth.swift` + `app/SourcesShared/PlexProvider.swift`.
///
/// AUTH: request a short PIN, show its code (the user enters it on plex.tv/link), poll the PIN until it
/// carries an account authToken, then discover the account's Plex Media Servers (each with its OWN per-server
/// access token + ordered, reachability-probed connection URLs). Every call carries the stable
/// `X-Plex-Client-Identifier` so the granted token stays anchored across discovery re-runs.
object PlexClient {

    const val PRODUCT = "VortX"
    private const val PINS_URL = "https://plex.tv/api/v2/pins"
    private const val RESOURCES_URL = "https://plex.tv/api/v2/resources"

    private fun headers(clientId: String): Map<String, String> = mapOf(
        "X-Plex-Product" to PRODUCT,
        "X-Plex-Client-Identifier" to clientId,
        "Accept" to "application/json",
    )

    /// Step 1: request the short code accepted by plex.tv/link, not the long browser-auth code.
    internal suspend fun requestPin(clientId: String, current: () -> Boolean,
                                    http: MediaServerHttp = MediaServerHttp(signInCurrent = current)): PlexPin {
        val resp = http.request(
            method = "POST",
            urlString = "$PINS_URL?strong=false",
            headers = headers(clientId),
        )
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach plex.tv.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        val json = runCatching { JSONObject(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
        val id = pinId(json)
        val code = json.opt("code") as? String ?: throw MediaServerAuthException.Decode
        if (code.isBlank() || json.has("clientIdentifier") && json.opt("clientIdentifier") != clientId ||
            !json.isNull("authToken")) throw MediaServerAuthException.Decode
        return PlexPin(id = id, code = code)
    }

    private fun pinId(json: JSONObject): Long {
        val id = json.opt("id")
        if (id !is Int && id !is Long) throw MediaServerAuthException.Decode
        return (id as Number).toLong().takeIf { it > 0 } ?: throw MediaServerAuthException.Decode
    }

    /// Step 2: poll the PIN until it carries an `authToken` (the user entered the code) or it expires.
    /// Returns the plex.tv ACCOUNT token. Honors cancellation (the caller's coroutine scope).
    internal suspend fun pollForToken(pin: PlexPin, clientId: String, intervalSec: Int = 2, expiresInSec: Int = 900,
                                      current: () -> Boolean = { true },
                                      http: MediaServerHttp = MediaServerHttp(signInCurrent = current)): String {
        val deadline = nowSeconds() + expiresInSec
        while (nowSeconds() < deadline) {
            delay(maxOf(intervalSec, 1) * 1000L)
            if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
            if (nowSeconds() >= deadline) break
            val resp = http.request(
                method = "GET",
                urlString = "$PINS_URL/${pin.id}",
                headers = headers(clientId),
            )
            if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
            if (nowSeconds() >= deadline) break
            if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach plex.tv.")
            if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
            val poll = runCatching { JSONObject(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
            if (pinId(poll) != pin.id || poll.has("code") && poll.opt("code") != pin.code ||
                poll.has("clientIdentifier") && poll.opt("clientIdentifier") != clientId)
                throw MediaServerAuthException.Decode
            if (poll.opt("authToken") === JSONObject.NULL) continue
            return (poll.opt("authToken") as? String)?.takeIf(::validServerField) ?: throw MediaServerAuthException.Decode
        }
        throw MediaServerAuthException.TimedOut
    }

    /// Step 3: discover the account's Plex Media Servers, each with its own access token + reachability-probed
    /// connections (local -> remote -> relay). Mirrors the Apple `plexDiscoverServers`.
    internal suspend fun discoverServers(accountToken: String, clientId: String, current: () -> Boolean,
                                         http: MediaServerHttp = MediaServerHttp(signInCurrent = current)): List<PlexServerCandidate> {
        if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
        val resp = http.request(
            method = "GET",
            urlString = "$RESOURCES_URL?includeHttps=1&includeRelay=1",
            headers = headers(clientId) + ("X-Plex-Token" to accountToken),
        )
        if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach plex.tv.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        val arr = runCatching { JSONArray(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
        val out = mutableListOf<PlexServerCandidate>()
        for (i in 0 until arr.length()) {
            val r = arr.optJSONObject(i) ?: continue
            val provides = r.optString("provides").split(",").map { it.trim() }
            if (!provides.contains("server")) continue
            val token = (r.opt("accessToken") as? String)?.takeIf(::validServerField) ?: continue
            fun safeLabel(value: String) = value.isNotBlank() && token !in value && accountToken !in value
            val machineId = (r.opt("clientIdentifier") as? String)?.takeIf(::safeLabel) ?: continue
            val conns = r.optJSONArray("connections")
            val ordered = orderedConnections(conns).filter(::safeLabel)
            if (ordered.isEmpty()) continue
            val reachable = probeReachable(ordered, token, current, http)
            if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
            val urls = reachable.ifEmpty { ordered }
            out += PlexServerCandidate(
                machineId = machineId,
                name = (r.opt("name") as? String)?.takeIf(::safeLabel) ?: "Plex",
                accessToken = token,
                urls = urls,
            )
        }
        return out
    }

    /// Order connections local first, then non-relay remote, then relay (matching the Apple sort).
    private fun orderedConnections(conns: JSONArray?): List<String> {
        if (conns == null) return emptyList()
        data class Conn(val uri: String, val rank: Int)
        val list = (0 until conns.length()).mapNotNull { idx ->
            val c = conns.optJSONObject(idx) ?: return@mapNotNull null
            val uri = MediaServerResolve.normalizedBase(c.opt("uri") as? String) ?: return@mapNotNull null
            val rank = when {
                c.optBoolean("local", false) -> 0
                c.optBoolean("relay", false) -> 2
                else -> 1
            }
            Conn(uri, rank)
        }
        return list.sortedBy { it.rank }.map { it.uri }
    }

    /// Probe each `{uri}/identity` concurrently with a short read; keep the reachable ones in input order.
    /// Fail-soft: an all-unreachable list yields empty and the caller keeps the unprobed order.
    private suspend fun probeReachable(uris: List<String>, token: String, current: () -> Boolean,
                                       http: MediaServerHttp): List<String> = coroutineScope {
        uris.map { uri ->
            async {
                if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
                val resp = http.request(
                    method = "GET",
                    urlString = "$uri/identity",
                    headers = mapOf("X-Plex-Token" to token, "Accept" to "application/json"),
                )
                if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
                uri to resp.isSuccess
            }
        }.awaitAll().filter { it.second }.map { it.first }
    }

    private fun nowSeconds(): Long = System.currentTimeMillis() / 1000L
}

/// Plex Media Server native resolver: turn a VortX detail id (imdb `tt...` or tmdb `tmdb:123`) into a direct
/// file URL from the user's own PMS. Kotlin port of the Apple `PlexProvider`.
///
/// Auth: the per-server access token is sent as `X-Plex-Token`. Matching: the GUID filter
/// `GET {server}/library/all?includeGuids=1&guid=imdb://{tt}`, with every returned item re-verified
/// client-side on its own `Guid[]` (legacy-agent libraries + loose filters can return non-matches). Episodes
/// resolve the show, then `/library/metadata/{ratingKey}/allLeaves` scored on parentIndex/index. A title+year
/// `/search` is the fallback. Direct play: `{serverUrl}{Media.Part.key}?X-Plex-Token=<token>` (original file).
/// URLs are tried in discovered order; the first that answers is remembered for the actor's lifetime.
class PlexProvider internal constructor(private val config: MediaServerConfig, private val clientId: String,
    private val http: MediaServerHttp) : MediaServerProvider {
    constructor(config: MediaServerConfig, clientId: String) : this(config, clientId, MediaServerHttp())

    override val kind: MediaServerKind = MediaServerKind.PLEX
    private val token: String = config.apiKey
    private val serverId: UUID = config.id
    private val serverName: String = config.displayName
    private val urls: List<String> = (config.urls.ifEmpty { listOf(config.baseUrl) })
        .mapNotNull { MediaServerResolve.normalizedBase(it) }
    @Volatile private var workingBase: String? = null

    override suspend fun editionsByImdb(providerId: String, season: Int?, episode: Int?,
        onMiss: suspend () -> List<MediaServerHit>): List<MediaServerHit> {
        val guid = plexGuid(providerId) ?: return onMiss()
        val matches = libraryAll(guid).filter { it.matches(guid, allowAbsent = false) }
        if (matches.isEmpty()) return onMiss()
        if (season == null || episode == null) return editions(matches.filter { it.type == "movie" })
        val key = matches.singleOrNull { it.type == "show" }?.ratingKey ?: return emptyList()
        return episode(key, season, episode)
    }

    override suspend fun editionsByTitle(title: String, year: Int?, season: Int?, episode: Int?,
        requestedId: String?): List<MediaServerHit> {
        val term = title.trim()
        if (term.isEmpty()) return emptyList()
        val type = if (season == null || episode == null) "movie" else "show"
        val expected = requestedId?.let(::plexGuid)
        val match = search(term).singleOrNull {
            (expected == null || it.matches(expected, allowAbsent = true)) &&
                it.type == type && it.title?.trim().equals(term, true) && (year == null || it.year == year)
        } ?: return emptyList()
        if (season == null || episode == null) return editions(listOf(match))
        return episode(match.ratingKey ?: return emptyList(), season, episode)
    }

    private suspend fun episode(showRatingKey: String, season: Int, episode: Int): List<MediaServerHit> {
        val scores = allLeaves(showRatingKey).filter { it.type == "episode" }.groupBy {
            MediaServerResolve.episodeMatchScore(it.parentIndex, it.index, season, episode)
        }
        return editions(scores[2] ?: listOfNotNull(scores[1]?.singleOrNull()))
    }

    private fun editions(items: List<Metadatum>): List<MediaServerHit> {
        // Count even unusable declarations. A fragment of a rejected stack is never a standalone film.
        fun claim(id: String?) = id?.toLongOrNull()?.toString() ?: id
        val claims = mutableMapOf<String, Int>()
        for (item in items) for (version in item.media) {
            val parts = version.optJSONArray("Part") ?: continue
            for (index in 0 until parts.length()) {
                val part = parts.optJSONObject(index) ?: continue
                val id = part.serverId("id")
                // A corrupt declaration can still identify a file by its key.
                val pathId = (part.opt("key") as? String)?.takeIf { it.startsWith("/library/parts/") }
                    ?.removePrefix("/library/parts/")?.substringBefore('/')
                for (claimed in setOfNotNull(claim(id), claim(pathId))) claims[claimed] = (claims[claimed] ?: 0) + 1
            }
        }
        val uniqueItems = items.groupBy { it.ratingKey }.values.mapNotNull { it.singleOrNull() }
        val hits = uniqueItems.flatMap { item ->
            item.media.groupBy { claim(it.serverId("id")) }.values.mapNotNull { versions ->
                val version = versions.singleOrNull() ?: return@mapNotNull null
                val parts = version.optJSONArray("Part") ?: return@mapNotNull null
                if ((0 until parts.length()).any { claims[claim(parts.optJSONObject(it)?.serverId("id"))] != 1 }) null
                else hit(item, version)
            }
        }
        return orderedEditions(hits, items.size > 1)
    }

    private fun hit(m: Metadatum, media: JSONObject): MediaServerHit? {
        val editionId = media.serverId("id") ?: return null
        val parts = media.optJSONArray("Part") ?: return null
        val stack = if (parts.length() > 1) {
            PlexStack.parse(config, m.base, m.ratingKey ?: return null, editionId, media) ?: return null
        } else {
            if (!media.isNull("partCount") && media.serverAmount("partCount") != 1L) return null
            null
        }
        val part = parts.optJSONObject(0) ?: return null
        val partId = part.serverId("id") ?: return null
        val key = (part.opt("key") as? String)?.takeIf { validPlexPart(it, partId) } ?: return null
        if (listOf("accessible", "exists").any {
                !part.isNull(it) && part.opt(it) != true && part.opt(it)?.toString() != "1"
            }) return null
        val url = if (stack == null) m.base + key + "?X-Plex-Token=" + enc(token) else ""
        val width = media.serverDimension("width")
        val height = media.serverDimension("height")
        val streams = if (stack == null) part.optJSONArray("Stream") else null
        val video = (0 until (streams?.length() ?: 0)).mapNotNull { streams?.optJSONObject(it) }
            .singleOrNull { it.optIntOrNull("streamType") == 1 }
        return MediaServerHit(
            kind = kind,
            itemId = m.ratingKey ?: return null,
            name = m.title.serverText(token) ?: "Plex",
            type = if (m.type == "episode") "episode" else "movie",
            container = (part.opt("container") as? String).serverText(token)
                ?: (media.opt("container") as? String).serverText(token),
            resolution = serverResolution(width, height) ?: plexHeight(media.opt("videoResolution") as? String),
            streamUrl = url,
            serverId = serverId,
            serverName = serverName.serverText(token) ?: "My Server",
            sizeBytes = stack?.sizeBytes ?: part.serverAmount("size"),
            fileName = if (stack == null) serverFileLabel(part.opt("file") as? String).serverText(token) else null,
            editionId = editionId,
            partId = partId.takeIf { stack == null },
            partCount = stack?.count ?: 1,
            plexStack = stack,
            mediaSourceCount = m.mediaCount,
            // A denial is binding. An affirmative metadata hint alone never grants a download.
            canDownload = if (m.downloadDenied || media.plexDownloadDenied() || part.plexDownloadDenied()) false else null,
            editionLabel = m.editionTitle,
            hasAlternateCuts = stack != null || m.editionTitle != null,
            width = width,
            height = height,
            videoRange = (video?.opt("videoRange") as? String).serverText(token)
                ?: (media.opt("videoRange") as? String).serverText(token),
            videoProfile = (video?.opt("profile") as? String).serverText(token)
                ?: (media.opt("videoProfile") as? String).serverText(token),
            bitrate = media.serverAmount("bitrate")?.takeIf { it <= Long.MAX_VALUE / 1000 }?.times(1000),
            durationMs = stack?.durationMs ?: part.serverAmount("duration") ?: media.serverAmount("duration"),
        )
    }

    // MARK: HTTP

    private suspend fun libraryAll(guid: String): List<Metadatum> =
        getMetadata("/library/all", listOf("includeGuids" to "1", "guid" to guid))

    private suspend fun search(query: String): List<Metadatum> =
        getMetadata("/search", listOf("includeGuids" to "1", "query" to query))

    private suspend fun allLeaves(showRatingKey: String): List<Metadatum> =
        getMetadata("/library/metadata/$showRatingKey/allLeaves", emptyList())

    /// Run a Plex GET across the ordered URLs (first success wins, remembered as [workingBase]) and decode the
    /// `MediaContainer.Metadata` array. Auth via `X-Plex-Token`.
    private suspend fun getMetadata(path: String, query: List<Pair<String, String>>): List<Metadatum> {
        if (urls.isEmpty()) return emptyList()
        val wb = workingBase
        val ordered = if (wb != null) listOf(wb) + urls.filter { it != wb } else urls
        for (base in ordered) {
            val params = (query + ("X-Plex-Token" to token)).joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }
            val resp = http.request(
                method = "GET",
                urlString = "$base$path?$params",
                headers = mapOf(
                    "Accept" to "application/json",
                    "X-Plex-Product" to PlexClient.PRODUCT,
                    "X-Plex-Client-Identifier" to clientId,
                ),
            )
            requireServerAccess(resp.status)
            if (resp.status == 405 || resp.status == 501) throw MediaServerProviderException.Unsupported
            if (!resp.isSuccess) continue
            workingBase = base
            return runCatching { parseMetadata(resp.body, base) }.getOrElse {
                throw MediaServerProviderException.Malformed
            }
        }
        throw MediaServerProviderException.ProviderError("Server lookup failed.")
    }

    // MARK: Parsing

    private data class Metadatum(
        val ratingKey: String?,
        val title: String?,
        val type: String?,
        val year: Int?,
        val index: Int?,
        val parentIndex: Int?,
        val guids: List<String>,
        val base: String,
        val editionTitle: String?,
        val mediaCount: Int,
        val downloadDenied: Boolean,
        val media: List<JSONObject>,
    ) {
        fun matches(guid: String, allowAbsent: Boolean): Boolean {
            val namespace = guid.substringBefore("://") + "://"
            val declared = guids.filter { it.startsWith(namespace, ignoreCase = true) }
            return if (declared.isEmpty()) allowAbsent else declared.all { it == guid }
        }
    }

    private fun parseMetadata(body: String, base: String): List<Metadatum> {
        val mc = JSONObject(body).getJSONObject("MediaContainer")
        if (!mc.has("Metadata") && mc.optInt("size", 0) == 0) return emptyList()
        val arr = mc.getJSONArray("Metadata")
        val items = (0 until arr.length()).mapNotNull { i -> arr.optJSONObject(i)?.let { parseMetadatum(it, base) } }
        if (items.isEmpty() && (arr.length() > 0 || mc.optInt("size", 0) > 0)) throw MediaServerProviderException.Malformed
        return items
    }

    private fun parseMetadatum(o: JSONObject, base: String): Metadatum {
        val guids = o.optJSONArray("Guid")?.let { g ->
            (0 until g.length()).mapNotNull { g.optJSONObject(it)?.optString("id")?.takeIf { s -> s.isNotEmpty() } }
        } ?: emptyList()
        val media = o.optJSONArray("Media")
        return Metadatum(
            ratingKey = o.serverId("ratingKey"),
            title = o.opt("title") as? String,
            type = o.opt("type") as? String,
            year = o.serverIndex("year"),
            index = o.serverIndex("index"),
            parentIndex = o.serverIndex("parentIndex"),
            guids = guids + listOfNotNull(o.opt("guid") as? String),
            base = base,
            editionTitle = (o.opt("editionTitle") as? String).serverText(token),
            mediaCount = media?.length() ?: 0,
            downloadDenied = o.plexDownloadDenied(),
            media = if (media == null) emptyList() else (0 until media.length()).mapNotNull { media.optJSONObject(it) },
        )
    }

    // MARK: Helpers

    /// The Plex GUID string for a VortX detail id: `imdb://tt...` or `tmdb://123`.
    private fun plexGuid(id: String): String? {
        val s = id.trim()
        if (s.startsWith("tt")) return "imdb://$s"
        if (s.startsWith("tmdb:")) {
            val n = s.removePrefix("tmdb:")
            return if (n.isEmpty()) null else "tmdb://$n"
        }
        return null
    }

    /// Map Plex's `videoResolution` string ("4k"/"1080"/"720"/"sd") to a vertical pixel height.
    private fun plexHeight(s: String?): Int? {
        val v = s?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
        return when (v) {
            "4k" -> 2160
            "1080" -> 1080
            "720" -> 720
            "480", "sd" -> 480
            else -> v.toIntOrNull()?.takeIf { it in 1..65535 }
        }
    }

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}
