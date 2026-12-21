package com.vortx.android.mediaserver

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import java.io.StringReader
import java.net.URLEncoder
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import javax.xml.parsers.DocumentBuilderFactory
import org.xml.sax.InputSource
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
        val candidates = mutableListOf<PlexServerCandidate>()
        val verified = ConcurrentHashMap.newKeySet<Endpoint>()
        suspend fun checkViewer() {
            currentCoroutineContext().ensureActive()
            if (!current()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
        }
        checkViewer()
        withTimeoutOrNull(4_000L) {
            val resp = http.request(
                method = "GET",
                urlString = "$RESOURCES_URL?includeHttps=1&includeRelay=1",
                headers = headers(clientId) + ("X-Plex-Token" to accountToken),
                plexDiscoveryLimit = 1_048_576L,
            )
            checkViewer()
            if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach plex.tv.")
            if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
            val arr = runCatching { JSONArray(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
            for (i in 0 until arr.length()) {
                checkViewer()
                val r = arr.optJSONObject(i) ?: continue
                if ("server" !in r.optString("provides").split(",").map { it.trim() }) continue
                val token = (r.opt("accessToken") as? String)?.takeIf(::validServerField) ?: continue
                fun safeLabel(value: String) = value.isNotBlank() && token !in value && accountToken !in value
                val machineId = (r.opt("clientIdentifier") as? String)?.takeIf(::safeLabel) ?: continue
                val ordered = orderedConnections(r.optJSONArray("connections")).filter { base ->
                    val path = java.net.URI(base).path.orEmpty()
                    safeLabel(base) && token !in path && accountToken !in path
                }.distinct()
                if (ordered.isEmpty()) continue
                candidates += PlexServerCandidate(machineId, (r.opt("name") as? String)?.takeIf(::safeLabel) ?: "Plex", token, ordered)
            }
            // Share four workers across servers. A slow server cannot occupy every slot with
            // its fallback addresses before the preferred addresses of other servers get a turn.
            val probes = candidates.flatMap { server ->
                server.urls.mapIndexed { rank, url -> rank to Endpoint(server.machineId, url) }
            }.sortedBy { it.first }.map { it.second }
            val next = AtomicInteger()
            List(minOf(4, probes.size)) {
                async {
                    while (true) {
                        checkViewer()
                        val probe = probes.getOrNull(next.getAndIncrement()) ?: break
                        val response = withTimeoutOrNull(1_500L) {
                            http.request("GET", "${probe.base}/identity", mapOf("Accept" to "application/json"),
                                plexDiscoveryLimit = 65_536L)
                        } ?: continue
                        checkViewer()
                        if (response.isSuccess && machineId(response.body) == probe.machine) verified.add(probe)
                    }
                }
            }.awaitAll()
        }
        checkViewer()
        return candidates.mapNotNull { server ->
            val urls = server.urls.filter { Endpoint(server.machineId, it) in verified }
            if (urls.isEmpty()) null else server.copy(urls = urls)
        }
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

    private data class Endpoint(val machine: String, val base: String)

    private fun machineId(body: String): String? = runCatching {
        if (!body.trimStart().startsWith("<")) {
            return@runCatching JSONObject(body).optJSONObject("MediaContainer")?.opt("machineIdentifier") as? String
        }
        // Some servers still return XML for /identity. Only the root can identify the machine.
        if ('\u0000' in body || body.contains("<!DOCTYPE", true) || body.contains("<!ENTITY", true)) return@runCatching null
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            isExpandEntityReferences = false
        }
        val root = factory.newDocumentBuilder().parse(InputSource(StringReader(body))).documentElement
        if (root.localName == "MediaContainer" && root.namespaceURI.isNullOrEmpty()) root.getAttribute("machineIdentifier")
        else null
    }.getOrNull()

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
        val search = ServerSearch.current()
        if (!search.accepts(season, episode)) return emptyList()
        val guid = plexGuid(providerId) ?: return search.miss(onMiss)
        val matches = getMetadata(search, "/library/all", listOf("includeGuids" to "1", "guid" to guid), 50)
            .filter { it.matches(guid, allowAbsent = false) }
        if (matches.isEmpty()) return search.miss(onMiss)
        if (season == null || episode == null) return editions(matches.filter { it.type == "movie" })
        val shows = matches.filter { it.type == "show" }
        if (shows.size > 1) return search.ambiguous()
        val key = shows.singleOrNull()?.ratingKey ?: return emptyList()
        return episode(search, key, season, episode)
    }

    override suspend fun editionsByTitle(title: String, year: Int?, season: Int?, episode: Int?,
        requestedId: String?): List<MediaServerHit> {
        val search = ServerSearch.current()
        val term = title.trim()
        if (term.isEmpty() || !search.accepts(season, episode)) return emptyList()
        val type = if (season == null || episode == null) "movie" else "show"
        val expected = requestedId?.let(::plexGuid)
        val matches = getMetadata(search, "/search", listOf("includeGuids" to "1", "query" to term), 20).filter {
            it.matches(expected, allowAbsent = true) &&
                it.type == type && it.title?.trim().equals(term, true) && (year == null || it.year == year)
        }
        if (search.incomplete || matches.isEmpty()) return emptyList()
        val match = matches.singleOrNull() ?: return search.ambiguous()
        if (season == null || episode == null) return editions(listOf(match))
        return episode(search, match.ratingKey ?: return emptyList(), season, episode)
            .takeUnless { search.incomplete }.orEmpty()
    }

    private suspend fun episode(search: ServerSearch, showKey: String, season: Int, episode: Int): List<MediaServerHit> {
        val leaves = getMetadata(search, "/library/metadata/$showKey/allLeaves", emptyList(), 200)
        return editions(leaves.filter {
            val first = it.index ?: return@filter false
            it.type == "episode" && (it.seriesId == null || it.seriesId == showKey) &&
                it.parentIndex == season && first > 0 && episode in first..(it.end ?: first)
        })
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
                else hit(item, version)?.withSpan(item.index, item.end)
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

    /** Once a server answers, later pages and its episode list must come from that same base. */
    private suspend fun getMetadata(search: ServerSearch, path: String, query: List<Pair<String, String>>,
                                    limit: Int): List<Metadatum> {
        if (urls.isEmpty()) throw MediaServerProviderException.Unsupported
        val wb = workingBase
        val ordered = if (wb != null) listOf(wb) + urls.filter { it != wb } else urls
        val params = (query + ("X-Plex-Token" to token)).joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }
        return search.read(limit, { row: Metadatum -> itemKey(row.ratingKey) }) { start ->
            for ((attempt, base) in (search.plexBase?.let { listOf(it) } ?: ordered).withIndex()) {
                if (attempt > 0 && !search.allowAlternative()) break
                search.checkOwner()
                val resp = http.request(
                    method = "GET",
                    urlString = "$base$path?$params",
                    headers = mapOf(
                        "Accept" to "application/json",
                        "X-Plex-Product" to PlexClient.PRODUCT,
                        "X-Plex-Client-Identifier" to clientId,
                        "X-Plex-Container-Start" to start.toString(),
                        "X-Plex-Container-Size" to limit.toString(),
                    ),
                )
                requireServerAccess(resp.status)
                if (resp.status == 405 || resp.status == 501) throw MediaServerProviderException.Unsupported
                if (!resp.isSuccess) continue
                search.checkOwner()
                workingBase = base
                search.plexBase = base
                return@read runCatching { parseMetadata(resp.body, base, limit) }.getOrElse {
                    throw MediaServerProviderException.Malformed
                }
            }
            throw MediaServerProviderException.ProviderError("Server lookup failed.")
        }
    }

    // MARK: Parsing

    private data class Metadatum(
        val ratingKey: String?,
        val title: String?,
        val type: String?,
        val year: Int?,
        val index: Int?,
        val parentIndex: Int?,
        val seriesId: String?,
        val end: Int?,
        val guids: List<String>,
        val base: String,
        val editionTitle: String?,
        val mediaCount: Int,
        val downloadDenied: Boolean,
        val media: List<JSONObject>,
    ) {
        fun matches(guid: String?, allowAbsent: Boolean): Boolean {
            val declared = mutableMapOf<String, String>()
            for (raw in guids) {
                val value = raw.trim()
                val key = when (val scheme = value.substringBefore(':').lowercase()) {
                    "com.plexapp.agents.imdb" -> "imdb"
                    "com.plexapp.agents.themoviedb" -> "tmdb"
                    else -> scheme
                }
                if (key != "imdb" && key != "tmdb") continue
                val canonical = key + value.dropWhile { it != ':' }
                val previous = declared.put(key, canonical)
                if (previous != null && previous != canonical) return false
            }
            if (guid == null) return allowAbsent
            return declared[guid.substringBefore("://")]?.let { it == guid } ?: allowAbsent
        }
    }

    private fun itemKey(id: String?) = id?.toLongOrNull()?.toString() ?: id

    private fun parseMetadata(body: String, base: String, limit: Int): ServerSearch.Page<Metadatum> {
        val mc = JSONObject(body).getJSONObject("MediaContainer")
        val arr = if (!mc.has("Metadata")) JSONArray() else mc.getJSONArray("Metadata")
        if (mc.has("size") && mc.serverCoordinate("size") != arr.length()) throw MediaServerProviderException.Malformed
        val items = (0 until minOf(limit, arr.length())).mapNotNull { i -> arr.optJSONObject(i)?.let { parseMetadatum(it, base) } }
        if (items.isEmpty() && arr.length() > 0) throw MediaServerProviderException.Malformed
        return ServerSearch.Page(items, arr.length(), mc.serverCoordinate("offset"), mc.serverCoordinate("totalSize"), body,
            (limit until arr.length()).asSequence().mapNotNull { itemKey(arr.optJSONObject(it)?.serverId("ratingKey")) })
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
            parentIndex = o.serverCoordinate("parentIndex"),
            end = o.serverCoordinate("indexEnd"),
            seriesId = if (o.isNull("grandparentRatingKey")) null else o.serverId("grandparentRatingKey") ?: "",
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
