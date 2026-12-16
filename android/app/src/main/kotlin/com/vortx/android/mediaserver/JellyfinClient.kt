package com.vortx.android.mediaserver

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.net.URLEncoder
import java.util.UUID

/// Jellyfin AUTH (Quick Connect + username/password) plus the Jellyfin-FAMILY resolver ([JellyfinProvider]).
/// The resolver shares the Items surface but applies the linked product's authentication policy.
/// The password entered for the username/password path is used only for the one AuthenticateByName exchange
/// and never stored; only the returned access token is persisted (Keychain).
internal class JellyfinClient(private val http: MediaServerHttp = MediaServerHttp()) {
    companion object {
        const val APP_VERSION = "1"
    }

    /// The pre-auth `MediaBrowser` header the QuickConnect / AuthenticateByName endpoints require to
    /// identify the client (no token: this is BEFORE sign-in). Mirrors the Apple `embyAuthHeader`.
    fun clientAuthHeader(deviceId: String): String {
        require(validServerField(deviceId)) { "Invalid server device." }
        return "MediaBrowser Client=\"VortX\", Device=\"VortX\", DeviceId=\"$deviceId\", Version=\"$APP_VERSION\""
    }

    // MARK: - Quick Connect

    /// Disabled/unsupported Quick Connect can use the password fallback. Disclose actual refusals.
    suspend fun quickConnectEnabled(base: String, deviceId: String): Boolean {
        val root = MediaServerResolve.normalizedBase(base) ?: return false
        val resp = http.request(
            method = "GET",
            urlString = "$root/QuickConnect/Enabled",
            headers = mapOf("Authorization" to clientAuthHeader(deviceId), "Accept" to "application/json"),
        )
        if (resp.status == 404 || resp.status == 405) return false
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach the server.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        return resp.body.trim().toBooleanStrictOrNull() ?: throw MediaServerAuthException.Decode
    }

    /// Initiate Quick Connect: returns the secret (polled by [awaitQuickConnect]) and the 6-digit code the
    /// user enters in their Jellyfin app/web.
    suspend fun initiateQuickConnect(base: String, deviceId: String): QuickConnectInit {
        val root = MediaServerResolve.normalizedBase(base) ?: throw MediaServerAuthException.BadUrl
        val resp = http.request(
            method = "POST",
            urlString = "$root/QuickConnect/Initiate",
            headers = mapOf("Authorization" to clientAuthHeader(deviceId), "Accept" to "application/json"),
        )
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach the server.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        val json = runCatching { JSONObject(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
        val secret = json.opt("Secret") as? String ?: throw MediaServerAuthException.Decode
        val code = json.opt("Code") as? String ?: throw MediaServerAuthException.Decode
        if (secret.isBlank() || code.length !in 4..12 || code.any { it !in '0'..'9' } || secret in code ||
            json.has("DeviceId") && json.opt("DeviceId") != deviceId)
            throw MediaServerAuthException.Decode
        return QuickConnectInit(secret = secret, code = code)
    }

    /// Poll Quick Connect until the user authorizes, then exchange for an access token. Honors cancellation
    /// (the caller's coroutine scope) and stops after [expiresIn] seconds. Mirrors `jellyfinAwaitQuickConnect`.
    suspend fun awaitQuickConnect(
        base: String,
        secret: String,
        deviceId: String,
        code: String,
        interval: Int = 3,
        expiresIn: Int = 300,
        current: () -> Boolean = { true },
        onPending: () -> Unit = {},
    ): MediaServerAuthResult {
        val root = MediaServerResolve.normalizedBase(base) ?: throw MediaServerAuthException.BadUrl
        val header = clientAuthHeader(deviceId)
        suspend fun requireCurrent() {
            currentCoroutineContext().ensureActive()
            if (!current()) throw CancellationException("Sign-in retired")
        }
        return withTimeoutOrNull(expiresIn * 1000L) {
            requireCurrent()
            while (true) {
                delay(maxOf(interval, 1) * 1000L)
                requireCurrent()
                val resp = http.request(
                    method = "GET",
                    urlString = "$root/QuickConnect/Connect?secret=${enc(secret)}",
                    headers = mapOf("Authorization" to header, "Accept" to "application/json"),
                )
                requireCurrent()
                if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach the server.")
                if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
                val poll = runCatching { JSONObject(resp.body) }.getOrNull() ?: throw MediaServerAuthException.Decode
                // Bind both pending and approved states to the exact displayed request.
                if (poll.opt("Secret") != secret || poll.opt("Code") != code || poll.opt("DeviceId") != deviceId)
                    throw MediaServerAuthException.Decode
                val approved = poll.opt("Authenticated") as? Boolean ?: throw MediaServerAuthException.Decode
                if (approved) break
                onPending()
            }
            requireCurrent()
            val result = authenticateWithQuickConnect(root, secret, deviceId)
            requireCurrent()
            result
        } ?: throw MediaServerAuthException.TimedOut
    }

    private suspend fun authenticateWithQuickConnect(root: String, secret: String, deviceId: String): MediaServerAuthResult {
        val resp = http.request(
            method = "POST",
            urlString = "$root/Users/AuthenticateWithQuickConnect",
            headers = mapOf(
                "Authorization" to clientAuthHeader(deviceId),
                "Content-Type" to "application/json",
                "Accept" to "application/json",
            ),
            body = JSONObject().put("Secret", secret).toString(),
        )
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach the server.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        return authResult(resp.body, root, deviceId)
    }

    // MARK: - Username / password (Jellyfin fallback AND Emby primary)

    /// Username/password sign-in. [headerField] is `Authorization` for Jellyfin, `X-Emby-Authorization`
    /// for Emby (both carry the same MediaBrowser value). The password is used only for this one exchange.
    /// Mirrors the Apple `authenticateByName`.
    suspend fun authenticateByName(
        base: String,
        username: String,
        password: String,
        headerField: String,
        deviceId: String,
    ): MediaServerAuthResult {
        val root = MediaServerResolve.normalizedBase(base) ?: throw MediaServerAuthException.BadUrl
        val resp = http.request(
            method = "POST",
            urlString = "$root/Users/AuthenticateByName",
            headers = mapOf(
                headerField to clientAuthHeader(deviceId),
                "Content-Type" to "application/json",
                "Accept" to "application/json",
            ),
            body = JSONObject().put("Username", username).put("Pw", password).toString(),
        )
        if (resp.status == 0) throw MediaServerAuthException.Network("Could not reach the server.")
        if (!resp.isSuccess) throw MediaServerAuthException.Http(resp.status)
        return authResult(resp.body, root, deviceId.takeIf { headerField == "Authorization" })
    }

    suspend fun authByPassword(base: String, username: String, password: String, deviceId: String): MediaServerAuthResult =
        authenticateByName(base, username, password, headerField = "Authorization", deviceId = deviceId)

    // MARK: - Response mapping

    private suspend fun authResult(body: String, base: String, device: String?): MediaServerAuthResult {
        val json = runCatching { JSONObject(body) }.getOrNull() ?: throw MediaServerAuthException.Decode
        val token = (json.opt("AccessToken") as? String)?.takeIf(::validServerField)
            ?: throw MediaServerAuthException.Decode
        val user = json.optJSONObject("User") ?: throw MediaServerAuthException.Decode
        val userId = (user.opt("Id") as? String)?.takeIf { it.isNotBlank() }
            ?: throw MediaServerAuthException.Decode
        if (device != null && deviceExcluded(user, device)) throw MediaServerAuthException.DeviceDenied
        val info = publicServerInfo(base)
        return MediaServerAuthResult(
            accessToken = token,
            userId = userId,
            serverId = json.optString("ServerId").takeIf { it.isNotEmpty() } ?: info?.first,
            serverName = info?.second?.takeUnless { it.contains(token) },
            authenticatedBase = base,
        )
    }

    /// `GET /System/Info/Public` -> (id, name). Best-effort; null on any failure. Mirrors the Apple
    /// `publicServerInfo`.
    suspend fun publicServerInfo(base: String): Pair<String?, String?>? {
        val root = MediaServerResolve.normalizedBase(base) ?: return null
        val resp = http.request(
            method = "GET",
            urlString = "$root/System/Info/Public",
            headers = mapOf("Accept" to "application/json"),
        )
        if (!resp.isSuccess) return null
        val json = runCatching { JSONObject(resp.body) }.getOrNull() ?: return null
        return json.optString("Id").takeIf { it.isNotEmpty() } to json.optString("ServerName").takeIf { it.isNotEmpty() }
    }

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}

/// Jellyfin/Emby native resolver: turn a VortX detail id (imdb `tt...` or tmdb `tmdb:123`) into a direct,
/// static direct-play URL from the user's own server. Kotlin port of the Apple `JellyfinProvider`.
///
/// Lookup: `GET /Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=ProviderIds,Path,MediaSources&
/// AnyProviderIdEquals=imdb.{tt}`. IMPORTANT: `AnyProviderIdEquals` has a known reliability bug where it can
/// return the WHOLE library, so we ALWAYS re-filter client-side on `ProviderIds.Imdb == tt` and never trust
/// the server filter alone. Series resolve the SERIES by its id, then query its episodes and pick the SxEy
/// child. Jellyfin playback credentials belong exclusively to the local static-file reader.
internal class JellyfinProvider(private val config: MediaServerConfig,
                                private val http: MediaServerHttp = MediaServerHttp(),
                                private val decoder: (JellyfinDecoder.Input) -> Boolean = JellyfinDecoder::supported) : MediaServerProvider {

    override val kind: MediaServerKind = config.kind
    private val base: String = MediaServerResolve.normalizedBase(config.baseUrl).orEmpty()
    private val apiKey: String = config.apiKey
    private val userId: String = config.userId.trim()
    private val serverId: UUID = config.id
    private val serverName: String = config.displayName
    // These capabilities and the item validator are opt-in fields on Jellyfin's item DTO.
    private val fileFields = "ProviderIds,Path,MediaSources,MediaStreams" +
        if (kind == MediaServerKind.JELLYFIN) ",Etag,PlayAccess,CanDownload" else ""

    override suspend fun editionsByImdb(providerId: String, season: Int?, episode: Int?,
        onMiss: suspend () -> List<MediaServerHit>): List<MediaServerHit> {
        val search = ServerSearch.current()
        if (!search.accepts(season, episode)) return emptyList()
        val q = providerQuery(providerId) ?: return search.miss(onMiss)
        val series = season != null && episode != null
        val matches = queryItems(search, 50,
            "Recursive" to "true",
            "IncludeItemTypes" to if (series) "Series" else "Movie",
            "Fields" to if (series) "ProviderIds" else fileFields,
            "AnyProviderIdEquals" to q.equals,
        ).filter { it.consistentIds && q.matches(it, allowAbsent = false) }
        if (matches.isEmpty()) return search.miss(onMiss)
        val exact = matches.singleOrNull()?.takeIf {
            it.progressIds?.hasProgressProvider(providerId) == true
        }
        if (season == null || episode == null) return editions(matches.filter {
            it.type == null || it.type.equals("Movie", true)
        }).map { if (exact?.type == "Movie") it.copy(progressTitle = providerId) else it }
        val shows = matches.filter { it.type.equals("Series", true) }
        if (shows.size > 1) return search.ambiguous()
        val show = shows.singleOrNull() ?: return emptyList()
        return episode(search, show.id, season, episode, providerId.takeIf { exact === show })
    }

    override suspend fun editionsByTitle(title: String, year: Int?, season: Int?, episode: Int?,
        requestedId: String?): List<MediaServerHit> {
        val search = ServerSearch.current()
        if (!search.accepts(season, episode)) return emptyList()
        val term = title.trim()
        if (term.isEmpty()) return emptyList()
        val series = season != null && episode != null
        val type = if (series) "Series" else "Movie"
        val params = mutableListOf(
            "Recursive" to "true",
            "IncludeItemTypes" to type,
            "Fields" to if (series) "ProviderIds" else fileFields,
            "SearchTerm" to term,
        )
        if (year != null) params += "Years" to year.toString()
        val expected = requestedId?.let(::providerQuery)
        val matches = queryItems(search, 20, *params.toTypedArray()).filter {
            it.consistentIds && expected?.matches(it, allowAbsent = true) != false &&
                it.name?.trim().equals(term, true) && it.type.equals(type, true) && (year == null || it.year == year)
        }
        if (search.incomplete || matches.isEmpty()) return emptyList()
        val match = matches.singleOrNull() ?: return search.ambiguous()
        return if (season == null || episode == null) editions(listOf(match))
            else episode(search, match.id, season, episode).takeUnless { search.incomplete }.orEmpty()
    }

    private suspend fun episode(search: ServerSearch, seriesId: String, season: Int, episode: Int,
                                progressTitle: String? = null): List<MediaServerHit> {
        val items = queryItems(search, 200,
            "ParentId" to seriesId,
            "Recursive" to "true",
            "IncludeItemTypes" to "Episode",
            "Fields" to fileFields,
        )
        val selected = items.filter {
            val first = it.index ?: return@filter false
            val last = it.end ?: first
            it.type.equals("Episode", true) && (it.seriesId == null || it.seriesId == seriesId) &&
                it.parentIndex == season && first > 0 && episode in first..last
        }
        val exact = selected.singleOrNull()?.takeIf {
            !search.incomplete && it.seriesId == seriesId && it.index == episode &&
                (it.end == null || it.end == episode) && it.verified
        }
        val hits = editions(selected)
        if (progressTitle == null || exact == null) return hits
        return hits.map { it.copy(progressTitle = progressTitle, progressSeries = seriesId,
            progressSeason = season, progressEpisode = episode) }
    }

    private fun editions(items: List<Item>): List<MediaServerHit> {
        val uniqueItems = items.groupBy { it.id }.values.mapNotNull { it.singleOrNull() }
        val hits = uniqueItems.flatMap { item ->
            item.mediaSources.groupBy { it.serverId("Id") }.values.mapNotNull { versions ->
                versions.singleOrNull()?.let { hit(item, it)?.withSpan(item.index, item.end) }
            }
        }
        return orderedEditions(hits, items.size > 1)
    }

    private fun hit(item: Item, source: JSONObject): MediaServerHit? {
        val id = (source.opt("Id") as? String)?.takeIf { it == source.serverId("Id") } ?: return null
        if (!source.singleServerPart() ||
            (!source.isNull("SupportsDirectPlay") && source.opt("SupportsDirectPlay") != true) ||
            (!source.isNull("RequiresOpening") && source.opt("RequiresOpening") != false)) return null
        val container = (source.opt("Container") as? String).serverText(apiKey)
        val url = streamUrl(item.id, id, container) ?: return null
        val streams = source.optJSONArray("MediaStreams")
        val video = (0 until (streams?.length() ?: 0)).mapNotNull { streams?.optJSONObject(it) }
            .singleOrNull { it.optString("Type").equals("Video", true) && it.opt("IsExternal") != true }
        val width = video?.serverDimension("Width")
        val height = video?.serverDimension("Height")
        val range = (video?.opt("VideoRangeType") as? String).serverText(apiKey)
            ?: (video?.opt("VideoRange") as? String).serverText(apiKey)
        val ticks = source.serverAmount("RunTimeTicks")?.takeIf { it > 0L }
        return MediaServerHit(
            kind = kind,
            itemId = item.id,
            name = item.name.serverText(apiKey) ?: "Server file",
            type = if (item.type.equals("episode", true)) "episode" else "movie",
            container = container,
            resolution = serverResolution(width, height),
            streamUrl = url,
            serverId = serverId,
            serverName = serverName.serverText(apiKey) ?: "My Server",
            sizeBytes = source.serverAmount("Size"),
            fileName = serverFileLabel(source.opt("Path") as? String).serverText(apiKey),
            mediaSourceId = id,
            editionId = id,
            partId = id,
            mediaSourceCount = item.sourceCount,
            editionLabel = (source.opt("Name") as? String).serverText(apiKey),
            hasAlternateCuts = id != item.id,
            width = width,
            height = height,
            videoRange = range,
            videoProfile = (video?.opt("Profile") as? String).serverText(apiKey),
            bitrate = source.serverAmount("Bitrate"),
            durationMs = ticks?.div(10_000L)?.takeIf { it > 0L },
            durationTicks = ticks,
            canDownload = if (!source.isNull("CanDownload") && source.opt("CanDownload") != true)
                false else item.canDownload,
            itemVersion = item.etag,
            decoderMatch = kind == MediaServerKind.JELLYFIN && item.canPlay && item.etag != null &&
                item.sourceCount in 1..32 && item.mediaSources.count { (it.opt("Id") as? String).equals(id, ignoreCase = true) } == 1 &&
                source.serverAmount("Size") != null && ticks != null && JellyfinDecoder.input(source)?.let(decoder) == true,
        )
    }

    internal fun streamUrl(itemId: String, mediaSourceId: String?, container: String?): String? {
        if (base.isEmpty() || itemId == "." || itemId == "..") return null
        val params = buildString {
            append("static=true")
            if (!mediaSourceId.isNullOrEmpty()) append("&mediaSourceId=").append(enc(mediaSourceId))
            if (!container.isNullOrEmpty()) append("&container=").append(enc(container))
            if (kind == MediaServerKind.EMBY) append("&api_key=").append(enc(apiKey))
        }
        return "$base/Videos/${enc(itemId)}/stream?$params"
    }

    // MARK: HTTP + parsing

    private suspend fun queryItems(search: ServerSearch, limit: Int, vararg extra: Pair<String, String>): List<Item> {
        if (base.isEmpty() || kind == MediaServerKind.JELLYFIN && userId.isBlank())
            throw MediaServerProviderException.Unsupported
        val params = extra.toMutableList()
        if (userId.isNotEmpty()) params += "UserId" to userId
        params += "EnableTotalRecordCount" to "true"
        params += "Limit" to limit.toString()
        val query = params.joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }
        val type = extra.firstOrNull { it.first == "IncludeItemTypes" }?.second
        val parent = extra.firstOrNull { it.first == "ParentId" }?.second
        var verified = kind == MediaServerKind.JELLYFIN && !search.incomplete
        val items = search.read(limit, Item::id) { start ->
            val resp = http.request(method = "GET", urlString = "$base/Items?$query&StartIndex=$start",
                headers = authHeaders())
            requireServerAccess(resp.status)
            if (resp.status == 405 || resp.status == 501) throw MediaServerProviderException.Unsupported
            if (!resp.isSuccess) throw MediaServerProviderException.ProviderError("Server lookup failed.")
            val page = runCatching { JSONObject(resp.body) }.getOrNull()
            val arr = page?.optJSONArray("Items") ?: throw MediaServerProviderException.Malformed
            if (verified) verified = page.opt("TotalRecordCount") is Int &&
                runCatching { com.vortx.android.engine.OHJson.Obj(resp.body.toByteArray()) }.isSuccess
            val rows = (0 until minOf(limit, arr.length())).mapNotNull { i ->
                arr.optJSONObject(i)?.let { parseItem(it, verified) }
            }
            if (arr.length() > 0 && rows.isEmpty()) throw MediaServerProviderException.Malformed
            if (verified) verified = rows.all { it.type == type && (type != "Episode" ||
                (it.parentIndex != null && it.index != null && it.seriesId == parent)) }
            ServerSearch.Page(rows, arr.length(), page.serverCoordinate("StartIndex"),
                page.serverCoordinate("TotalRecordCount"), resp.body,
                (limit until arr.length()).asSequence().mapNotNull { arr.optJSONObject(it)?.serverId("Id") })
        }
        return if (verified && !search.incomplete) items else items.map { it.copy(progressIds = null, verified = false) }
    }

    private fun authHeaders(): Map<String, String> = config.accessHeaders()

    private data class Item(
        val id: String,
        val name: String?,
        val type: String?,
        val parentIndex: Int?,
        val index: Int?,
        val providerIds: Map<String, String>,
        val year: Int?,
        val sourceCount: Int,
        val mediaSources: List<JSONObject>,
        val canDownload: Boolean?,
        val canPlay: Boolean,
        val etag: String?,
        val progressIds: JSONObject?,
        val verified: Boolean,
        val seriesId: String?,
        val end: Int?,
    ) {
        // If a library sends differently cased keys for either supported
        // namespace, the secondary identifier must agree with itself too.
        val consistentIds get() = listOf("imdb", "tmdb").all { namespace ->
            providerIds.filterKeys { it.equals(namespace, true) }.values.distinct().size <= 1
        }
    }

    private fun parseItem(o: JSONObject, strict: Boolean): Item? {
        val id = (o.opt("Id") as? String)?.takeIf { it == o.serverId("Id") } ?: return null
        val providerIds = o.optJSONObject("ProviderIds")?.let { p ->
            p.keys().asSequence().associateWith { p.optString(it) }
        } ?: emptyMap()
        val sources = o.optJSONArray("MediaSources")
        val direct = o.singleServerPart() && (o.isNull("PlayAccess") || o.opt("PlayAccess") == "Full") &&
            (o.isNull("SupportsDirectPlay") || o.opt("SupportsDirectPlay") == true)
        return Item(
            id = id,
            name = o.opt("Name") as? String,
            type = o.opt("Type") as? String,
            parentIndex = o.serverCoordinate("ParentIndexNumber"),
            verified = strict,
            progressIds = if (strict) o.optJSONObject("ProviderIds") else null,
            seriesId = if (o.isNull("SeriesId")) null else (o.opt("SeriesId") as? String) ?: "",
            end = o.serverCoordinate("IndexNumberEnd"),
            index = o.serverIndex("IndexNumber"),
            providerIds = providerIds,
            year = o.serverIndex("ProductionYear"),
            sourceCount = sources?.length() ?: 0,
            mediaSources = if (direct && sources != null)
                (0 until sources.length()).mapNotNull { sources.optJSONObject(it) } else emptyList(),
            canDownload = o.opt("CanDownload") as? Boolean,
            canPlay = o.opt("PlayAccess") == "Full" && (!o.has("MediaSourceCount") ||
                o.opt("MediaSourceCount") == sources?.length()),
            etag = (o.opt("Etag") as? String)?.takeIf { it.isNotBlank() },
        )
    }

    private fun providerQuery(id: String): ProviderQuery? =
        MediaServerResolve.parseImdb(id)?.let { ProviderQuery("imdb", it) }
            ?: MediaServerResolve.parseTmdb(id)?.let { ProviderQuery("tmdb", it) }

    private class ProviderQuery(val key: String, val expected: String) {
        val equals = "$key.$expected"
        fun matches(item: Item, allowAbsent: Boolean): Boolean {
            val values = item.providerIds.filterKeys { it.equals(key, ignoreCase = true) }.values
            return if (values.isEmpty()) allowAbsent else values.all { it == expected }
        }
    }

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}
