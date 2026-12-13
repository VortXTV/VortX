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
        val shared by lazy { JellyfinClient() }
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
        if (secret.isBlank() || code.length !in 4..12 || code.any { it !in '0'..'9' } || secret in code)
            throw MediaServerAuthException.Decode
        return QuickConnectInit(secret = secret, code = code)
    }

    /// Poll Quick Connect until the user authorizes, then exchange for an access token. Honors cancellation
    /// (the caller's coroutine scope) and stops after [expiresIn] seconds. Mirrors `jellyfinAwaitQuickConnect`.
    suspend fun awaitQuickConnect(
        base: String,
        secret: String,
        deviceId: String,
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
                val approved = runCatching { JSONObject(resp.body).opt("Authenticated") as? Boolean }.getOrNull()
                    ?: throw MediaServerAuthException.Decode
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
                                private val http: MediaServerHttp = MediaServerHttp()) : MediaServerProvider {

    override val kind: MediaServerKind = config.kind
    private val base: String = MediaServerResolve.normalizedBase(config.baseUrl).orEmpty()
    private val apiKey: String = config.apiKey
    private val userId: String = config.userId.trim()
    private val serverId: UUID = config.id
    private val serverName: String = config.displayName

    override suspend fun findByImdb(providerId: String, season: Int?, episode: Int?): MediaServerHit? {
        val q = providerQuery(providerId) ?: return null
        if (season == null || episode == null) {
            val items = queryItems(
                "Recursive" to "true",
                "IncludeItemTypes" to "Movie,Episode",
                "Fields" to "ProviderIds,Path,MediaSources",
                "AnyProviderIdEquals" to q.equals,
                "Limit" to "50",
            )
            val match = items.firstOrNull(q.verify) ?: return null
            return hit(match)
        }
        val seriesItems = queryItems(
            "Recursive" to "true",
            "IncludeItemTypes" to "Series",
            "Fields" to "ProviderIds",
            "AnyProviderIdEquals" to q.equals,
            "Limit" to "50",
        )
        val series = seriesItems.firstOrNull(q.verify) ?: return null
        return episode(series.id, season, episode)
    }

    override suspend fun findByTitle(title: String, year: Int?, season: Int?, episode: Int?): MediaServerHit? {
        val term = title.trim()
        if (term.isEmpty()) return null
        if (season == null || episode == null) {
            val params = mutableListOf(
                "Recursive" to "true",
                "IncludeItemTypes" to "Movie",
                "Fields" to "ProviderIds,Path,MediaSources",
                "SearchTerm" to term,
                "Limit" to "20",
            )
            if (year != null) params += "Years" to year.toString()
            val items = queryItems(*params.toTypedArray())
            val match = items.firstOrNull() ?: return null // SearchTerm is server-ranked; take the top
            return hit(match)
        }
        val params = mutableListOf(
            "Recursive" to "true",
            "IncludeItemTypes" to "Series",
            "Fields" to "ProviderIds",
            "SearchTerm" to term,
            "Limit" to "20",
        )
        if (year != null) params += "Years" to year.toString()
        val seriesItems = queryItems(*params.toTypedArray())
        val series = seriesItems.firstOrNull() ?: return null
        return episode(series.id, season, episode)
    }

    private suspend fun episode(seriesId: String, season: Int, episode: Int): MediaServerHit? {
        val items = queryItems(
            "ParentId" to seriesId,
            "Recursive" to "true",
            "IncludeItemTypes" to "Episode",
            "Fields" to "ProviderIds,Path,MediaSources",
            "Limit" to "1000",
        )
        val best = items
            .mapNotNull { item ->
                val s = MediaServerResolve.episodeMatchScore(item.parentIndex, item.index, season, episode)
                if (s > 0) item to s else null
            }
            .maxByOrNull { it.second }?.first ?: return null
        return hit(best)
    }

    // MARK: Hit assembly

    private fun hit(item: Item): MediaServerHit? {
        val source = item.mediaSources.firstOrNull()
        val container = source?.container
        val resolution = source?.videoHeight
        val url = streamUrl(item.id, source?.id, container) ?: return null
        val coarseType = if (item.type.equals("episode", ignoreCase = true)) "episode" else "movie"
        val fileName = serverFileLabel(source?.path)?.takeUnless { it.contains(apiKey) }
        return MediaServerHit(
            kind = kind,
            itemId = item.id,
            name = item.name?.takeUnless { it.contains(apiKey) } ?: "Server file",
            type = coarseType,
            container = container,
            resolution = resolution,
            streamUrl = url,
            serverId = serverId,
            serverName = serverName,
            sizeBytes = source?.size,
            fileName = fileName,
            mediaSourceId = source?.id,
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

    private suspend fun queryItems(vararg extra: Pair<String, String>): List<Item> {
        if (base.isEmpty() || kind == MediaServerKind.JELLYFIN && userId.isBlank())
            throw MediaServerProviderException.AuthFailed
        val params = extra.toMutableList()
        if (userId.isNotEmpty()) params += "UserId" to userId
        params += "EnableTotalRecordCount" to "false"
        val query = params.joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }
        val resp = http.request(
            method = "GET",
            urlString = "$base/Items?$query",
            headers = authHeaders(),
        )
        requireServerAccess(resp.status)
        if (!resp.isSuccess) throw MediaServerProviderException.ProviderError("Server lookup failed.")
        val arr = runCatching { JSONObject(resp.body).getJSONArray("Items") }.getOrNull()
            ?: throw MediaServerProviderException.ProviderError("Invalid server response.")
        return (0 until arr.length()).mapNotNull { i -> arr.optJSONObject(i)?.let(::parseItem) }
    }

    private fun authHeaders(): Map<String, String> = config.accessHeaders()

    private data class Item(
        val id: String,
        val name: String?,
        val type: String?,
        val parentIndex: Int?,
        val index: Int?,
        val providerIds: Map<String, String>,
        val mediaSources: List<Source>,
    )

    private data class Source(
        val id: String?,
        val container: String?,
        val path: String?,
        val size: Long?,
        val videoHeight: Int?,
    )

    private fun parseItem(o: JSONObject): Item? {
        val id = (o.opt("Id") as? String)?.takeIf { it.isNotBlank() } ?: return null
        val providerIds = o.optJSONObject("ProviderIds")?.let { p ->
            p.keys().asSequence().associateWith { p.optString(it) }
        } ?: emptyMap()
        val sources = o.optJSONArray("MediaSources")?.let { arr ->
            (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let(::parseSource) }
        } ?: emptyList()
        return Item(
            id = id,
            name = o.optString("Name").takeIf { it.isNotEmpty() },
            type = o.optString("Type").takeIf { it.isNotEmpty() },
            parentIndex = o.optIntOrNull("ParentIndexNumber"),
            index = o.optIntOrNull("IndexNumber"),
            providerIds = providerIds,
            mediaSources = sources,
        )
    }

    private fun parseSource(o: JSONObject): Source {
        val height = o.optJSONArray("MediaStreams")?.let { streams ->
            (0 until streams.length())
                .mapNotNull { streams.optJSONObject(it) }
                .firstOrNull { it.optString("Type").equals("Video", ignoreCase = true) }
                ?.optIntOrNull("Height")
        }
        return Source(
            id = o.optString("Id").takeIf { it.isNotEmpty() },
            container = o.optString("Container").takeIf { it.isNotEmpty() },
            path = o.optString("Path").takeIf { it.isNotEmpty() },
            size = o.optLongOrNull("Size"),
            videoHeight = height,
        )
    }

    private fun providerId(item: Item, key: String): String? =
        item.providerIds.entries.firstOrNull { it.key.equals(key, ignoreCase = true) }?.value

    /// Parse a VortX detail id into the Jellyfin `AnyProviderIdEquals` value + a client-side verifier (the
    /// server filter has a known whole-library bug). Supports imdb (`tt...`) and tmdb (`tmdb:123`).
    private fun providerQuery(id: String): ProviderQuery? {
        val s = id.trim()
        if (s.startsWith("tt")) return ProviderQuery("imdb.$s") { providerId(it, "imdb") == s }
        if (s.startsWith("tmdb:")) {
            val n = s.removePrefix("tmdb:")
            if (n.isEmpty()) return null
            return ProviderQuery("tmdb.$n") { providerId(it, "tmdb") == n }
        }
        return null
    }

    private inner class ProviderQuery(val equals: String, val verify: (Item) -> Boolean)

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}
